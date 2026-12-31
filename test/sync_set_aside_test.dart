import 'dart:async';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

import 'package:prosperflow/src/data/db/app_database.dart';
import 'package:prosperflow/src/data/drift_store.dart';
import 'package:prosperflow/src/data/models.dart';
import 'package:prosperflow/src/sync/sync_backend.dart';
import 'package:prosperflow/src/sync/sync_engine.dart';
import 'package:prosperflow/src/telemetry/error_reporter.dart';

import 'helpers.dart';

import 'seed_data.dart';

/// Decides, per row, whether this fake server accepts it.
typedef Verdict = Object? Function(String entity, Map<String, dynamic> payload);

class _ScriptedBackend implements SyncBackend {
  _ScriptedBackend(this.verdict);

  Verdict verdict;
  final applied = <(String, String, Map<String, dynamic>)>[];
  int attempts = 0;
  int pulls = 0;

  /// Rows the server hands back on the next pull, per entity.
  final serverRows = <String, List<Map<String, dynamic>>>{};

  @override
  bool get canPush => true;

  @override
  Future<void> apply(
    String entity,
    String op,
    Map<String, dynamic> payload, {
    required String trader,
  }) async {
    // Every sale is printed on a receipt that is pushed just ahead of it.
    // These tests are about sales, credits and their ordering, so the
    // receipts go through uncounted; receipt_data_test covers them.
    if (entity == 'receipt') return;
    attempts++;
    final error = verdict(entity, payload);
    if (error != null) throw error;
    applied.add((entity, op, payload));
  }

  @override
  Future<PullPage> fetchSince(
    String entity,
    PullCursor? cursor, {
    required String trader,
    int limit = 200,
  }) async {
    if (entity == 'product') pulls++;
    return PullPage(rows: serverRows.remove(entity) ?? const [], cursor: null);
  }
}

/// Holds the push on its first expense until [release] is completed, so a
/// test can act while a sync is in the middle of a run.
class _PausingBackend extends _ScriptedBackend {
  _PausingBackend(super.verdict);

  final paused = Completer<void>();
  final release = Completer<void>();

  @override
  Future<void> apply(
    String entity,
    String op,
    Map<String, dynamic> payload, {
    required String trader,
  }) async {
    if (entity == 'expense' && !paused.isCompleted) {
      paused.complete();
      await release.future;
    }
    return super.apply(entity, op, payload, trader: trader);
  }
}

class _FailingPullBackend extends _ScriptedBackend {
  _FailingPullBackend() : super((e, p) => null);

  @override
  Future<PullPage> fetchSince(
    String entity,
    PullCursor? cursor, {
    required String trader,
    int limit = 200,
  }) async => throw http.ClientException('connection reset');
}

class _Reporter implements ErrorReporter {
  @override
  bool get isOn => true;

  final issues = <(String, Map<String, String>)>[];

  @override
  Future<void> reportIssue(
    String kind, {
    Object? error,
    StackTrace? stackTrace,
    Map<String, String> tags = const {},
  }) async => issues.add((kind, tags));

  @override
  Future<void> reportCrash(Object error, StackTrace stackTrace) async {}

  @override
  Future<void> setTrader(String? traderId) async {}
}

PostgrestException pg(String code) =>
    PostgrestException(message: 'server said $code', code: code);

void main() {
  late AppDatabase db;
  late DriftStore store;
  late StreamController<bool> connectivity;
  late _Reporter reporter;
  DriftSyncEngine? engine;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    store = DriftStore(db);
    connectivity = StreamController<bool>.broadcast();
    reporter = _Reporter();
    await seedDatabase(db);
    await store.bindToTrader('trader-a');
  });

  tearDown(() async {
    engine?.dispose();
    engine = null;
    await connectivity.close();
    await db.close();
  });

  DriftSyncEngine start(
    _ScriptedBackend backend, {
    Duration debounce = const Duration(hours: 1),
  }) => engine = DriftSyncEngine(
    db,
    backend,
    connectivity: connectivity.stream,
    writeDebounce: debounce,
    reporter: reporter,
  );

  Future<String> productId() async =>
      (await store.watchProducts().first).first.id;

  Future<String> sell({bool credit = false}) async {
    await store.recordSale(
      productId: await productId(),
      qty: 1,
      method: credit ? PaymentMethod.credit : PaymentMethod.cash,
      fulfilment: Fulfilment.walkIn,
      customerName: credit ? 'Ada' : null,
    );
    return (await (db.select(db.outbox)
              ..where((o) => o.entity.equals('sale'))
              ..orderBy([(o) => OrderingTerm.desc(o.seq)])
              ..limit(1))
            .getSingle())
        .entityId;
  }

  /// Server-wide detection is about every row a run tried being refused.
  /// The fake server waves receipts through, so those tests queue expenses,
  /// which carry no receipt.
  Future<void> spend() => store.addExpense(
    description: 'Transport',
    amount: 500,
    category: ExpenseCategory.transport,
    spentOn: DateTime.now(),
  );

  Future<List<OutboxRow>> outbox() =>
      (db.select(db.outbox)..orderBy([(o) => OrderingTerm.asc(o.seq)])).get();

  Set<Object?> pushedSaleIds(_ScriptedBackend b) =>
      b.applied.where((a) => a.$1 == 'sale').map((a) => a.$3['id']).toSet();

  group('a row the server refuses for its own reasons', () {
    test('is set aside as stuck with its error; the rest go through', () async {
      final refused = await sell();
      final fine = await sell();
      final backend = _ScriptedBackend(
        (e, p) => p['id'] == refused ? pg('23514') : null,
      );

      final result = await start(backend).syncNow();

      expect(pushedSaleIds(backend), {fine});
      expect(result.failed, isFalse);
      expect(result.setAside, 1);
      final row = (await outbox()).single;
      expect(row.entityId, refused);
      expect(row.status, OutboxStatus.stuck);
      expect(row.lastErrorCode, '23514');
      expect(row.lastError, contains('23514'));
      expect(row.attempts, 1);
      expect(backend.pulls, 1);
      expect(engine!.state.stuckSales, 1);
      expect(engine!.state.pendingSales, 0);
      expect(reporter.issues.map((i) => i.$1), ['write_rejected']);
    });

    test('blocks what depends on it, but not unrelated rows', () async {
      final refused = await sell(credit: true); // sale + its credit
      final other = await sell();
      final backend = _ScriptedBackend(
        (e, p) => e == 'sale' && p['id'] == refused ? pg('42501') : null,
      );

      await start(backend).syncNow();

      expect(pushedSaleIds(backend), {other});
      expect(backend.applied.where((a) => a.$1 == 'credit'), isEmpty);
      final rows = await outbox();
      final sale = rows.firstWhere((r) => r.entity == 'sale');
      final credit = rows.firstWhere((r) => r.entity == 'credit');
      expect(sale.status, OutboxStatus.stuck);
      expect(credit.status, OutboxStatus.blocked);
      expect(credit.blockedBySeq, sale.seq);
      expect(engine!.state.stuckTotal, 2);
    });

    test('holds back the history entry of a payment or expense', () async {
      final sale = await sell(credit: true);
      await store.payInFull(sale);
      await spend();
      var refuse = true;
      final backend = _ScriptedBackend(
        (e, p) => refuse && (e == 'expense' || e == 'credit_payment')
            ? pg('23514')
            : null,
      );
      final engine = start(backend);
      await engine.syncNow();

      expect(backend.applied.map((a) => a.$1), isNot(contains('activity')));
      final rows = await outbox();
      expect(rows.map((r) => (r.entity, r.status)), [
        ('credit_payment', OutboxStatus.stuck),
        ('credit', OutboxStatus.blocked),
        ('activity', OutboxStatus.blocked),
        ('expense', OutboxStatus.stuck),
        ('activity', OutboxStatus.blocked),
      ]);

      // Retried together, change first.
      refuse = false;
      backend.applied.clear();
      await engine.retryStuck();
      await engine.syncNow();
      expect(backend.applied.map((a) => a.$1), [
        'credit_payment',
        'credit',
        'activity',
        'expense',
        'activity',
      ]);
    });

    test('is not retried by later syncs, and is reported only once', () async {
      final refused = await sell();
      final backend = _ScriptedBackend(
        (e, p) => p['id'] == refused ? WriteRefused('sales', refused) : null,
      );
      final sync = start(backend);

      await sync.syncNow();
      await sync.syncNow();
      final later = await sell();
      await sync.syncNow();

      expect(backend.attempts, 2, reason: 'the stuck row was tried once');
      expect(pushedSaleIds(backend), {later});
      expect(
        reporter.issues.where((i) => i.$1 == 'write_refused'),
        hasLength(1),
      );
    });

    test('and a later edit of the same row waits behind it', () async {
      final product = await productId();
      final backend = _ScriptedBackend(
        (e, p) => e == 'product' && p['id'] == product ? pg('42501') : null,
      );
      final p = (await store.watchProducts().first).first;
      for (final name in ['Renamed', 'Again']) {
        await store.updateProduct(
          id: p.id,
          name: name,
          unit: p.unit,
          buyPrice: p.buyPrice,
          sellPrice: p.sellPrice,
          lowStockThreshold: p.lowStockThreshold,
        );
      }
      await sell(); // a sale of the stuck product

      await start(backend).syncNow();

      final rows = await outbox();
      expect(rows.first.status, OutboxStatus.stuck);
      expect(
        rows.skip(1).map((r) => r.status),
        everyElement(OutboxStatus.blocked),
      );
      expect(
        rows.skip(1).map((r) => r.blockedBySeq),
        everyElement(rows.first.seq),
      );
      expect(backend.attempts, 1);
    });
  });

  group('a newer edit queued behind a refused one', () {
    test('survives a pull of the older server copy', () async {
      final p = (await store.watchProducts().first).first;
      final backend = _ScriptedBackend(
        (e, payload) => e == 'product' && payload['name'] == 'Latest edit'
            ? pg('42501')
            : null,
      );
      // Two offline edits of the same product: the server takes the first and
      // refuses the second.
      for (final name in ['First edit', 'Latest edit']) {
        await store.updateProduct(
          id: p.id,
          name: name,
          unit: p.unit,
          buyPrice: p.buyPrice,
          sellPrice: p.sellPrice,
          lowStockThreshold: p.lowStockThreshold,
        );
      }
      // What the server holds is older than the trader's latest edit.
      backend.serverRows['product'] = [
        {
          'id': p.id,
          'name': 'First edit',
          'unit': p.unit,
          'buy_price': p.buyPrice,
          'sell_price': p.sellPrice,
          'low_stock_threshold': p.lowStockThreshold,
          'updated_at': DateTime.now().toUtc().toIso8601String(),
          'server_updated_at': DateTime.now().toUtc().toIso8601String(),
          'deleted': false,
        },
      ];

      await start(backend).syncNow();

      expect(backend.pulls, 1);
      expect(backend.serverRows, isEmpty, reason: 'the pull saw the row');
      final row = (await outbox()).single;
      expect(row.status, OutboxStatus.stuck);
      final local = await (db.select(
        db.products,
      )..where((x) => x.id.equals(p.id))).getSingle();
      expect(local.name, 'Latest edit');
      expect(local.synced, isFalse);
    });
  });

  group('a server-wide failure', () {
    for (final code in ['42703', 'PGRST204', '42P01', 'PGRST205']) {
      test('$code sets nothing aside, even on a single row', () async {
        final only = await sell();
        final backend = _ScriptedBackend((e, p) => pg(code));

        final result = await start(backend).syncNow();

        expect(result.failed, isTrue);
        final row = (await outbox()).single;
        expect(row.entityId, only);
        expect(row.status, OutboxStatus.pending);
        expect(row.attempts, 0);
        expect(engine!.state.stuckTotal, 0);
        expect(backend.pulls, 1, reason: 'the pull still runs');
        expect(reporter.issues.single.$1, 'sync_server_wide');
        expect(reporter.issues.single.$2['code'], code);
      });
    }

    test('stops the push at the first such row', () async {
      await sell();
      await sell();
      final backend = _ScriptedBackend((e, p) => pg('42703'));

      await start(backend).syncNow();

      expect(backend.attempts, 1);
    });

    test('is detected when the same refusal hits three rows in a row, and '
        'undoes what that run set aside', () async {
      for (var i = 0; i < 4; i++) {
        await spend();
      }
      final backend = _ScriptedBackend((e, p) => pg('42501'));

      final result = await start(backend).syncNow();

      expect(result.failed, isTrue);
      expect(backend.attempts, 3);
      expect(
        (await outbox()).map((r) => r.status),
        everyElement(OutboxStatus.pending),
      );
      expect(reporter.issues.map((i) => i.$1), ['sync_server_wide']);
    });

    test('applies to unknown errors too, before any attempt counts', () async {
      for (var i = 0; i < 3; i++) {
        await spend();
      }
      final backend = _ScriptedBackend((e, p) => StateError('mystery'));

      await start(backend).syncNow();

      final rows = await outbox();
      expect(rows.map((r) => r.status), everyElement(OutboxStatus.pending));
      expect(rows.map((r) => r.attempts), everyElement(0));
      expect(reporter.issues.map((i) => i.$1), ['sync_server_wide']);
    });

    test('is detected when every row tried was refused', () async {
      await spend();
      await spend();
      await spend();
      var n = 0;
      // Three different refusals, so no run of three: but nothing got in.
      final backend = _ScriptedBackend(
        (e, p) => pg(['42501', '23514', '22P02'][n++ % 3]),
      );

      await start(backend).syncNow();

      expect(
        (await outbox()).map((r) => r.status),
        everyElement(OutboxStatus.pending),
      );
      expect(reporter.issues.map((i) => i.$1), ['sync_server_wide']);
    });
  });

  group('an unknown error', () {
    test(
      'leaves the row pending, counts it, and lets the rest through',
      () async {
        final odd = await sell();
        final fine = await sell();
        final backend = _ScriptedBackend(
          (e, p) => p['id'] == odd ? StateError('mystery') : null,
        );

        final result = await start(backend).syncNow();

        expect(result.failed, isTrue, reason: 'a retry is scheduled');
        expect(pushedSaleIds(backend), {fine});
        final row = (await outbox()).single;
        expect(row.status, OutboxStatus.pending);
        expect(row.attempts, 1);
        expect(row.lastErrorCode, 'StateError');
        expect(row.lastAttemptAt, isNotNull);
        expect(reporter.issues.map((i) => i.$1), ['sync_failed']);
      },
    );

    test('holds back the rows that depend on it, for that run only', () async {
      final odd = await sell(credit: true);
      final backend = _ScriptedBackend(
        (e, p) => e == 'sale' && p['id'] == odd ? StateError('mystery') : null,
      );

      await start(backend).syncNow();

      expect(backend.applied, isEmpty);
      final credit = (await outbox()).firstWhere((r) => r.entity == 'credit');
      expect(credit.status, OutboxStatus.pending);
      expect(credit.attempts, 0);
    });

    test('counts attempts close together only once', () async {
      await sell();
      final backend = _ScriptedBackend((e, p) => StateError('mystery'));
      final sync = start(backend);

      await sync.syncNow();
      await sync.syncNow();
      await sync.syncNow();

      expect(backend.attempts, 3);
      expect((await outbox()).single.attempts, 1);
    });

    test('sets the row aside once the attempt limit is reached', () async {
      await sell();
      // Four counted attempts already, the last one long enough ago.
      await db
          .update(db.outbox)
          .write(
            OutboxCompanion(
              attempts: const Value(4),
              lastAttemptAt: Value(
                DateTime.now().subtract(const Duration(hours: 7)),
              ),
            ),
          );
      final backend = _ScriptedBackend((e, p) => StateError('mystery'));

      final result = await start(backend).syncNow();

      final row = (await outbox()).single;
      expect(row.status, OutboxStatus.stuck);
      expect(row.attempts, 5);
      expect(result.failed, isFalse);
      expect(reporter.issues.map((i) => i.$1), ['write_rejected']);
    });
  });

  group('a temporary error', () {
    test('stops the push without setting anything aside, skips the pull, '
        'and is reported once', () async {
      await sell();
      await sell();
      final backend = _ScriptedBackend(
        (e, p) => http.ClientException('connection reset'),
      );

      final result = await start(backend).syncNow();

      expect(result.failed, isTrue);
      expect(backend.attempts, 1);
      expect(
        (await outbox()).map((r) => (r.status, r.attempts)),
        everyElement((OutboxStatus.pending, 0)),
      );
      expect(backend.pulls, 0, reason: 'the pull would only fail the same way');
      expect(reporter.issues.map((i) => i.$1), ['sync_failed']);
    });

    test('a network failure while pulling is still reported, once', () async {
      // Nothing to push: the push cannot have stopped, so the pull runs and
      // its own failure is the one report.
      final backend = _FailingPullBackend();

      final result = await start(backend).syncNow();

      expect(result.failed, isTrue);
      expect(reporter.issues.map((i) => i.$1), ['sync_failed']);
    });
  });

  group('retrying stuck rows', () {
    test('puts a stuck row and what it blocks back, and syncs them', () async {
      final refused = await sell(credit: true);
      var serverFixed = false;
      final backend = _ScriptedBackend(
        (e, p) => !serverFixed && e == 'sale' && p['id'] == refused
            ? pg('42501')
            : null,
      );
      final sync = start(backend);
      await sync.syncNow();
      final stuck = (await outbox()).firstWhere((r) => r.entity == 'sale');
      expect(sync.state.stuckTotal, 2);

      serverFixed = true;
      final result = await sync.retryStuck(seq: stuck.seq);

      expect(result.failed, isFalse);
      expect(await outbox(), isEmpty);
      expect(backend.applied.map((a) => a.$1), ['sale', 'credit']);
      expect(sync.state.stuckTotal, 0);
      final sale = await (db.select(
        db.sales,
      )..where((s) => s.id.equals(refused))).getSingle();
      expect(sale.synced, isTrue);
    });

    test('during a running push does not strand a later sale', () async {
      final p = (await store.watchProducts().first).first;
      var serverFixed = false;
      final backend = _PausingBackend(
        (e, payload) => !serverFixed && e == 'product' ? pg('42501') : null,
      );
      await store.updateProduct(
        id: p.id,
        name: 'Renamed',
        unit: p.unit,
        buyPrice: p.buyPrice,
        sellPrice: p.sellPrice,
        lowStockThreshold: p.lowStockThreshold,
      );
      final sync = start(backend);
      await sync.syncNow();
      final stuck = (await outbox()).single;
      expect(stuck.status, OutboxStatus.stuck);

      // Queued behind the stuck product: an unrelated expense, then a sale of
      // that product.
      await store.addExpense(
        description: 'Transport',
        amount: 500,
        category: ExpenseCategory.transport,
        spentOn: DateTime.now(),
      );
      final sale = await sell();

      // A push starts and pauses on the expense; the trader retries the
      // product meanwhile.
      final running = sync.syncNow();
      await backend.paused.future;
      serverFixed = true;
      final retry = sync.retryStuck(seq: stuck.seq);
      backend.release.complete();
      await running;
      await retry;
      // The retry's sync was queued behind the running one; let it finish.
      for (var i = 0; i < 20 && (await outbox()).isNotEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      expect(await outbox(), isEmpty);
      expect(pushedSaleIds(backend), {sale});
      expect(sync.state.stuckTotal, 0);
    });

    test(
      'a blocked row whose stuck root is gone goes out on the next sync',
      () async {
        final sale = await sell();
        final row = (await outbox()).singleWhere((r) => r.entity == 'sale');
        // Left behind by an earlier run: blocked by a row that no longer exists.
        await (db.update(db.outbox)..where((o) => o.seq.equals(row.seq))).write(
          const OutboxCompanion(
            status: Value(OutboxStatus.blocked),
            blockedBySeq: Value(9999),
          ),
        );
        final backend = _ScriptedBackend((e, p) => null);

        await start(backend).syncNow();

        expect(await outbox(), isEmpty);
        expect(pushedSaleIds(backend), {sale});
      },
    );

    test('with no seq, releases every set-aside row', () async {
      final a = await sell();
      final b = await sell();
      var refuse = true;
      final backend = _ScriptedBackend(
        (e, p) => refuse && (p['id'] == a || p['id'] == b)
            ? WriteRefused('sales', p['id'] as String)
            : null,
      );
      final sync = start(backend);
      await sync.syncNow();
      expect(sync.state.stuckSales, 2);

      refuse = false;
      await sync.retryStuck();

      expect(await outbox(), isEmpty);
      expect(pushedSaleIds(backend), {a, b});
    });
  });

  test('recording a failure does not wake the engine up again', () async {
    await sell();
    final backend = _ScriptedBackend((e, p) => StateError('mystery'));
    final sync = start(backend, debounce: const Duration(milliseconds: 10));
    // Let the start-up event go by.
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final before = backend.attempts;

    await sync.syncNow();
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(
      backend.attempts,
      before + 1,
      reason:
          'the failure written to the outbox must not trigger a sync; '
          'the backoff decides when to try again',
    );
  });

  test('watchStuck lists stuck rows the trader can recognise', () async {
    final refused = await sell(credit: true);
    final backend = _ScriptedBackend(
      (e, p) => e == 'sale' && p['id'] == refused ? pg('42501') : null,
    );
    final sync = start(backend);
    await sync.syncNow();

    final items = await sync.watchStuck().first;

    final product = (await store.watchProducts().first).first;
    final sale = await (db.select(
      db.sales,
    )..where((s) => s.id.equals(refused))).getSingle();
    expect(items, hasLength(1), reason: 'the blocked credit is folded in');
    final item = items.single;
    expect(item.entity, 'sale');
    expect(item.title, '${product.name} × 1');
    expect(item.amount, sale.total);
    expect(item.errorCode, '42501');
    expect(item.blockedCount, 1);
    // What it blocks is listed under it, so nothing set aside is hidden.
    final credit = item.blocked.single;
    expect(credit.entity, 'credit');
    expect(credit.title, 'Credit: Ada');
    expect(credit.seq, isNot(item.seq));
    // The payload keeps the exact sale time; the table stores whole seconds.
    expect(item.at.difference(sale.soldAt).inSeconds, 0);
  });

  test(
    'watchStuck lists a blocked row whose root is gone on its own',
    () async {
      await sell();
      final row = (await outbox()).singleWhere((r) => r.entity == 'sale');
      await (db.update(db.outbox)..where((o) => o.seq.equals(row.seq))).write(
        const OutboxCompanion(
          status: Value(OutboxStatus.blocked),
          blockedBySeq: Value(9999),
        ),
      );
      final sync = start(_ScriptedBackend((e, p) => null));

      final items = await sync.watchStuck().first;

      expect(items.single.seq, row.seq);
      expect(items.single.entity, 'sale');
      expect(items.single.blocked, isEmpty);
    },
  );
}
