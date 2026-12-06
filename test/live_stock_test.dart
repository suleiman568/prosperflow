import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' show LazyDatabase;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:prosperflow/src/data/db/app_database.dart';
import 'package:prosperflow/src/data/drift_store.dart';
import 'package:prosperflow/src/data/models.dart';
import 'package:prosperflow/src/sync/pull_ingest.dart';
import 'package:prosperflow/src/sync/sync_engine.dart';
import 'package:prosperflow/src/telemetry/error_reporter.dart';

import 'pull_test.dart' show FakeBackend, FakeServer;

/// The Products list must show a product's stock and LOW badge as they change,
/// while it stays open — after a sale, a restock, or a new alert level —
/// without the app being restarted.
///
/// Stock is a column on the product row, kept by recomputeStock /
/// reconcileStock, and the LOW badge is worked out from that row. These hold
/// one live watchProducts subscription open throughout and check what it
/// emits after each change.
void main() {
  // The database opened as the app opens it on a phone: lazily, in a
  // background isolate, on a file — and in memory, as most tests do.
  final openers = <String, AppDatabase Function(Directory)>{
    'on-device setup': (dir) => AppDatabase(
      LazyDatabase(
        () async => NativeDatabase.createInBackground(
          File('${dir.path}/prosperflow.sqlite'),
        ),
      ),
    ),
    'in memory': (_) => AppDatabase(NativeDatabase.memory()),
  };

  for (final MapEntry(key: name, value: open) in openers.entries) {
    test('the open list follows a sale, a restock and a new alert level '
        '($name)', () async {
      final dir = Directory.systemTemp.createTempSync('live_stock');
      final db = open(dir);
      final store = DriftStore(db);
      final server = FakeServer();
      final engine = DriftSyncEngine(
        db,
        FakeBackend(server),
        connectivity: const Stream<bool>.empty(),
        // Syncs only when the test says so. The automatic sync after a local
        // write ends by re-deriving every product's stock, which refreshes the
        // list on its own — enough to hide a local write that failed to.
        writeDebounce: const Duration(hours: 1),
        ingest: PullIngest(db, store),
        reporter: const NoopErrorReporter(),
      );
      addTearDown(() async {
        engine.dispose();
        await db.close();
        dir.deleteSync(recursive: true);
      });
      await store.bindToTrader('trader-a');

      // One subscription, opened before anything changes, as the screen's is.
      final live = _Latest(store.watchProducts());
      addTearDown(live.cancel);

      await store.addProduct(
        name: 'Rice (50kg)',
        unit: 'bags',
        stock: 5,
        buyPrice: 60000,
        sellPrice: 68000,
      );
      final rice = await live.until((p) => p.length == 1);
      final id = rice.single.id;
      expect(rice.single.stock, 5);
      expect(rice.single.isLow, isFalse); // 5 > 3

      // A sale on this phone takes it to the alert level.
      await store.recordSale(
        productId: id,
        qty: 2,
        method: PaymentMethod.cash,
        fulfilment: Fulfilment.walkIn,
      );
      var now = await live.until((p) => p.single.stock == 3);
      expect(now.single.isLow, isTrue, reason: '3 is at the alert of 3');

      // A restock made on another device arrives by sync.
      await engine.syncNow(); // push what's queued first
      server.put('stock_adjustment', {
        'id': 'restock-1',
        'product_id': id,
        'delta': 10,
        'reason': 'restock',
        'created_at': DateTime.now().toIso8601String(),
      });
      await engine.syncNow();
      now = await live.until((p) => p.single.stock == 13);
      expect(now.single.isLow, isFalse);

      // Raising the alert level above the stock flips the badge.
      await store.updateProduct(
        id: id,
        name: 'Rice (50kg)',
        unit: 'bags',
        buyPrice: 60000,
        sellPrice: 68000,
        lowStockThreshold: 15,
      );
      now = await live.until((p) => p.single.lowStockThreshold == 15);
      expect(now.single.stock, 13);
      expect(now.single.isLow, isTrue);

      // Stock added on this phone, from the Add stock sheet, clears it…
      final total = await store.addStock(id, 12);
      expect(total, 25);
      now = await live.until((p) => p.single.stock == 25);
      expect(now.single.isLow, isFalse);

      // …and the next sale counts down from the new total.
      await store.recordSale(
        productId: id,
        qty: 11,
        method: PaymentMethod.cash,
        fulfilment: Fulfilment.walkIn,
      );
      now = await live.until((p) => p.single.stock == 14);
      expect(now.single.isLow, isTrue, reason: '14 is under the alert of 15');
    });
  }
}

/// Holds the latest value of a stream, and waits for one that matches.
class _Latest {
  _Latest(Stream<List<Product>> stream) {
    _sub = stream.listen((value) {
      _value = value;
      _changes.add(null);
    });
  }

  late final StreamSubscription<List<Product>> _sub;
  final _changes = StreamController<void>.broadcast();
  List<Product>? _value;

  /// The first emission that satisfies [test]. Fails if none arrives within a
  /// couple of seconds — i.e. if the list only catches up on a restart.
  Future<List<Product>> until(bool Function(List<Product>) test) async {
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while (true) {
      final value = _value;
      if (value != null && test(value)) return value;
      final left = deadline.difference(DateTime.now());
      if (left.isNegative) {
        fail(
          'the open list never caught up; last emitted: ${_describe(value)}',
        );
      }
      await _changes.stream.first.timeout(left, onTimeout: () {});
    }
  }

  String _describe(List<Product>? value) => value == null
      ? 'nothing'
      : value
            .map(
              (p) =>
                  '${p.name} stock=${p.stock} alert=${p.lowStockThreshold} '
                  'low=${p.isLow}',
            )
            .join(', ');

  Future<void> cancel() async {
    await _sub.cancel();
    await _changes.close();
  }
}
