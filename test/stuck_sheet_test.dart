import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:prosperflow/src/sync/sync_engine.dart';
import 'package:prosperflow/src/theme/tokens.dart';
import 'package:prosperflow/src/widgets/stuck_sheet.dart';
import 'package:prosperflow/src/widgets/sync_widgets.dart';

import 'helpers.dart';

/// A sync engine with stuck items to show, recording what the UI asks of it.
class _StuckEngine implements SyncEngine {
  _StuckEngine(
    this.items, {
    this.restoring = false,
    this.retryResult,
    this.online = true,
    this.pendingAfterRetry = 0,
    this.syncResult = const SyncResult(pushedSales: 0),
  });

  /// What a manual sync returns.
  final SyncResult syncResult;

  List<StuckItem> items;
  final bool restoring;
  final SyncResult? retryResult;
  final bool online;

  /// Rows still in the outbox once a retry returns (it did not send them).
  final int pendingAfterRetry;
  int _pending = 0;
  final retried = <int?>[];
  final _items = StreamController<List<StuckItem>>.broadcast();

  @override
  SyncState get state => SyncState(
    online: online,
    pendingSales: _pending,
    pendingTotal: _pending,
    restoring: restoring,
    stuckSales: items.where((i) => i.entity == 'sale').length,
    stuckTotal: items.length + items.fold(0, (n, i) => n + i.blockedCount),
  );

  @override
  Stream<SyncState> watchState() => Stream.value(state);

  @override
  Future<void> catchUp() async {}

  @override
  Future<void> checkManagerPin() async {}

  @override
  Future<void> replaceManagerPin({
    required String? from,
    required String? to,
  }) async {}

  @override
  Stream<List<StuckItem>> watchStuck() async* {
    yield items;
    yield* _items.stream;
  }

  @override
  Future<SyncResult> retryStuck({int? seq}) async {
    retried.add(seq);
    _pending = pendingAfterRetry;
    final result = retryResult ?? const SyncResult(pushedSales: 1);
    if (result.setAside == 0) {
      items = seq == null ? [] : items.where((i) => i.seq != seq).toList();
      _items.add(items);
    }
    return result;
  }

  @override
  Future<SyncResult> syncNow() async => syncResult;

  @override
  Future<void> refreshRestoreState({bool nothingToRestore = false}) async {}

  @override
  void dispose() => _items.close();
}

StuckItem sale(int seq, {String code = '42501', int blocked = 0}) => StuckItem(
  seq: seq,
  entity: 'sale',
  title: 'Palm Oil (25L) × 2',
  amount: 18400,
  at: DateTime.now().subtract(const Duration(hours: 3)),
  errorCode: code,
  blocked: [
    for (var i = 1; i <= blocked; i++)
      StuckItem(
        seq: seq + i,
        entity: 'credit',
        title: 'Credit: Customer $i',
        amount: 5000,
        at: DateTime.now().subtract(const Duration(hours: 3)),
        errorCode: '',
      ),
  ],
);

Future<_StuckEngine> _pumpRow(WidgetTester tester, _StuckEngine engine) async {
  usePhoneSurface(tester);
  await pumpWithStore(
    tester,
    Scaffold(body: SyncStatusRow(state: engine.state)),
    sync: engine,
  );
  await tester.pumpAndSettle();
  return engine;
}

void main() {
  group('stuckReason', () {
    test('permission refusals', () {
      for (final code in ['write_refused', '42501']) {
        expect(stuckReason(code), contains("doesn't have permission"));
      }
    });

    test('rejected values', () {
      for (final code in ['23514', '23502', '22P02']) {
        expect(stuckReason(code), 'The server rejected this value.');
      }
    });

    test('anything else', () {
      expect(stuckReason('StateError'), contains("didn't say why"));
      expect(stuckReason(''), contains("didn't say why"));
    });
  });

  group('the sync row', () {
    testWidgets('warns about stuck sales and offers to review them', (
      tester,
    ) async {
      await _pumpRow(tester, _StuckEngine([sale(7)]));

      final text = find.text(
        "⚠ 1 sale couldn't be saved to your account. Tap to review.",
      );
      expect(text, findsOneWidget);
      expect(
        tester.widget<Text>(text).style?.color,
        AppColors.credit,
        reason: 'a warning colour, not the calm gray of "waiting"',
      );
    });

    testWidgets('a restore still comes first', (tester) async {
      await _pumpRow(tester, _StuckEngine([sale(7)], restoring: true));

      expect(find.textContaining("couldn't be saved"), findsNothing);
      expect(find.textContaining('Restoring your data'), findsOneWidget);
    });

    testWidgets('tapping it opens the review sheet', (tester) async {
      await _pumpRow(tester, _StuckEngine([sale(7, blocked: 1)]));

      await tester.tap(find.textContaining("couldn't be saved"));
      await tester.pumpAndSettle();

      expect(find.text("Couldn't save to your account"), findsOneWidget);
      expect(find.text('Palm Oil (25L) × 2'), findsOneWidget);
      expect(find.textContaining('₦18,400'), findsOneWidget);
      expect(find.textContaining("doesn't have permission"), findsOneWidget);
      expect(find.text('+ 1 change waiting on it'), findsOneWidget);
      // Listed under the item that blocks it, not just counted.
      final blocked = find.text('Credit: Customer 1 · ₦5,000');
      expect(blocked, findsOneWidget);
      expect(
        tester.getTopLeft(blocked).dy,
        greaterThan(tester.getTopLeft(find.text('Palm Oil (25L) × 2')).dy),
      );
    });
  });

  group('the review sheet', () {
    Future<_StuckEngine> openSheet(
      WidgetTester tester,
      _StuckEngine engine,
    ) async {
      usePhoneSurface(tester);
      await pumpWithStore(
        tester,
        Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showStuckSheet(context),
              child: const Text('open'),
            ),
          ),
        ),
        sync: engine,
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      return engine;
    }

    testWidgets('offers Retry only — nothing that discards a change', (
      tester,
    ) async {
      await openSheet(tester, _StuckEngine([sale(7)]));

      expect(find.text('Retry'), findsOneWidget);
      expect(find.textContaining('Keep'), findsNothing);
      expect(find.textContaining('Delete'), findsNothing);
      expect(find.textContaining('Discard'), findsNothing);
      expect(find.text('Retry all'), findsNothing, reason: 'only one item');
    });

    testWidgets('Retry sends that item back and confirms', (tester) async {
      final engine = await openSheet(tester, _StuckEngine([sale(7)]));

      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();

      expect(engine.retried, [7]);
      expect(find.text('✅ Saved to your account'), findsOneWidget);
      // Says only what it knows: nothing is stuck. Whether everything is
      // saved is the status row's job.
      expect(find.text('Nothing stuck right now.'), findsOneWidget);
      expect(find.textContaining('everything is saved'), findsNothing);
    });

    testWidgets('a retry while offline does not claim it was saved', (
      tester,
    ) async {
      final engine = await openSheet(
        tester,
        _StuckEngine([sale(7)], online: false, pendingAfterRetry: 1),
      );

      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();

      expect(engine.retried, [7]);
      expect(
        find.text("📴 Offline — will save once you're back online"),
        findsOneWidget,
      );
      expect(find.textContaining('Saved to your account'), findsNothing);
      expect(find.textContaining('everything is saved'), findsNothing);
    });

    testWidgets('a retry that left the changes queued says so', (tester) async {
      // Online, but the retry's sync was queued behind one already running,
      // so the changes have not left the phone yet.
      final engine = await openSheet(
        tester,
        _StuckEngine([sale(7)], pendingAfterRetry: 1),
      );

      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();

      expect(engine.retried, [7]);
      expect(find.text('🕓 Queued — will save shortly'), findsOneWidget);
      expect(find.textContaining('Saved to your account'), findsNothing);
    });

    testWidgets('a retry the server refuses again says so', (tester) async {
      final engine = await openSheet(
        tester,
        _StuckEngine([
          sale(7),
        ], retryResult: const SyncResult(pushedSales: 0, setAside: 1)),
      );

      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();

      expect(engine.retried, [7]);
      expect(
        find.text("⚠ Still couldn't save — the server refused it"),
        findsOneWidget,
      );
      expect(find.text('Palm Oil (25L) × 2'), findsOneWidget);
    });

    testWidgets('Retry all releases every item', (tester) async {
      final engine = await openSheet(
        tester,
        _StuckEngine([sale(7), sale(9, code: '23514')]),
      );

      expect(find.text('The server rejected this value.'), findsOneWidget);
      await tester.tap(find.text('Retry all'));
      await tester.pumpAndSettle();

      expect(engine.retried, [null]);
    });
  });

  group('a manual sync', () {
    Future<void> syncByHand(WidgetTester tester, _StuckEngine engine) async {
      usePhoneSurface(tester);
      await pumpWithStore(
        tester,
        Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => runManualSync(context),
              child: const Text('sync'),
            ),
          ),
        ),
        sync: engine,
      );
      await tester.tap(find.text('sync'));
      await tester.pump();
    }

    testWidgets('that set a sale aside does not say all is backed up', (
      tester,
    ) async {
      // The only queued sale was refused and set aside during this sync.
      await syncByHand(
        tester,
        _StuckEngine([
          sale(7),
        ], syncResult: const SyncResult(pushedSales: 0, setAside: 1)),
      );

      expect(
        find.text("⚠ 1 change couldn't be saved — tap the warning to review"),
        findsOneWidget,
      );
      expect(find.textContaining('backed up'), findsNothing);
      await tester.pumpAndSettle(const Duration(seconds: 5));
    });

    testWidgets('with changes still stuck from before says so too', (
      tester,
    ) async {
      // Nothing new set aside, two sales pushed, but one stuck from earlier.
      await syncByHand(
        tester,
        _StuckEngine([
          sale(7, blocked: 1),
        ], syncResult: const SyncResult(pushedSales: 2)),
      );

      expect(
        find.text("⚠ 2 changes couldn't be saved — tap the warning to review"),
        findsOneWidget,
      );
      expect(find.textContaining('backed up'), findsNothing);
      await tester.pumpAndSettle(const Duration(seconds: 5));
    });

    testWidgets('with nothing stuck still confirms the backup', (tester) async {
      await syncByHand(tester, _StuckEngine(const []));

      expect(find.text('✅ Everything is backed up'), findsOneWidget);
      await tester.pumpAndSettle(const Duration(seconds: 5));
    });
  });
}
