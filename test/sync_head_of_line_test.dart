import 'dart:async';

import 'package:drift/drift.dart' show OrderingTerm;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:prosperflow/src/data/db/app_database.dart';
import 'package:prosperflow/src/data/drift_store.dart';
import 'package:prosperflow/src/data/models.dart';
import 'package:prosperflow/src/sync/sync_backend.dart';
import 'package:prosperflow/src/sync/sync_engine.dart';
import 'package:prosperflow/src/telemetry/error_reporter.dart';

import 'seed_data.dart';

/// A server that refuses one particular row on every attempt and accepts
/// everything else.
class _OneRowRefusedBackend implements SyncBackend {
  _OneRowRefusedBackend(this.refusedId);

  /// The `id` of the payload this server will never accept.
  final String refusedId;

  final applied = <(String, String, Map<String, dynamic>)>[];
  final pulledEntities = <String>[];

  @override
  bool get canPush => true;

  @override
  Future<void> apply(
    String entity,
    String op,
    Map<String, dynamic> payload, {
    required String trader,
  }) async {
    if (payload['id'] == refusedId) {
      throw WriteRefused('sales', refusedId);
    }
    applied.add((entity, op, payload));
  }

  @override
  Future<PullPage> fetchSince(
    String entity,
    PullCursor? cursor, {
    required String trader,
    int limit = 200,
  }) async {
    pulledEntities.add(entity);
    return PullPage(rows: const [], cursor: null);
  }
}

void main() {
  late AppDatabase db;
  late DriftStore store;
  late StreamController<bool> connectivity;
  DriftSyncEngine? engine;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    store = DriftStore(db);
    connectivity = StreamController<bool>.broadcast();
    await seedDatabase(db);
    await store.bindToTrader('trader-a');
  });

  tearDown(() async {
    engine?.dispose();
    engine = null;
    await connectivity.close();
    await db.close();
  });

  Future<void> recordCashSale(String productId) => store.recordSale(
    productId: productId,
    qty: 1,
    method: PaymentMethod.cash,
    fulfilment: Fulfilment.walkIn,
  );

  test('one permanently refused row does not block the rows queued after it, '
      'and the pull still runs', () async {
    final productId = (await store.watchProducts().first).first.id;

    // Three independent cash sales, queued while offline, in this order.
    await recordCashSale(productId);
    await recordCashSale(productId);
    await recordCashSale(productId);

    // Each sale is queued just behind its receipt.
    final queued =
        (await (db.select(
          db.outbox,
        )..orderBy([(o) => OrderingTerm.asc(o.seq)])).get()).where(
          (r) => r.entity != 'receipt',
        );
    expect(queued.map((r) => r.entity), ['sale', 'sale', 'sale']);
    final refusedId = queued.first.entityId;
    final laterIds = queued.skip(1).map((r) => r.entityId).toSet();

    final backend = _OneRowRefusedBackend(refusedId);
    engine = DriftSyncEngine(
      db,
      backend,
      connectivity: connectivity.stream,
      // Long enough that the outbox watcher cannot start a sync of its own
      // during the test; only the explicit syncNow() calls below run.
      writeDebounce: const Duration(hours: 1),
      reporter: const NoopErrorReporter(),
    );

    // Retrying cannot fix a refusal, so a second attempt must not change the
    // outcome either way.
    await engine!.syncNow();
    await engine!.syncNow();

    // The two sales behind the refused one reached the server…
    final pushedIds = backend.applied
        .where((a) => a.$1 == 'sale')
        .map((a) => a.$3['id'])
        .toSet();
    expect(
      pushedIds,
      laterIds,
      reason: 'sales queued after a refused row must still be sent',
    );

    // …and are marked synced locally.
    final sales = {for (final s in await db.select(db.sales).get()) s.id: s};
    for (final id in laterIds) {
      expect(sales[id]!.synced, isTrue, reason: 'sale $id should be synced');
    }

    // The refused sale is kept, not silently dropped.
    expect(sales[refusedId]!.synced, isFalse);

    // The pull ran, so this device still receives other devices' changes.
    expect(
      backend.pulledEntities,
      isNotEmpty,
      reason: 'a refused push must not stop the pull',
    );
  });
}
