import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:prosperflow/src/auth/auth_service.dart';
import 'package:prosperflow/src/data/app_scope.dart';
import 'package:prosperflow/src/data/data_store.dart';
import 'package:prosperflow/src/data/memory_store.dart';
import 'package:prosperflow/src/data/models.dart';
import 'package:prosperflow/src/screens/history/history_screen.dart';
import 'package:prosperflow/src/screens/record_sale/record_sale_screen.dart';
import 'package:prosperflow/src/screens/reports/reports_screen.dart';
import 'package:prosperflow/src/sync/sync_engine.dart';
import 'package:prosperflow/src/telemetry/error_reporter.dart';
import 'package:prosperflow/src/theme/tokens.dart';
import 'package:prosperflow/src/utils/dates.dart';

import 'first_sync_restore_test.dart' show StubSyncEngine;
import 'helpers.dart';

final _today = startOfToday(DateTime.now());
final _yesterday = DateTime(_today.year, _today.month, _today.day - 1);
final _fiveDaysAgo = DateTime(_today.year, _today.month, _today.day - 5);

DateTime _at(DateTime day, int h, [int m = 0]) =>
    DateTime(day.year, day.month, day.day, h, m);

Sale _sale(
  String id,
  Product product,
  int total,
  PaymentMethod method,
  DateTime at, {
  String? customer,
}) => Sale(
  id: id,
  productId: product.id,
  productName: product.name,
  qty: 1,
  unitPrice: total,
  unitCost: product.buyPrice,
  total: total,
  method: method,
  fulfilment: Fulfilment.walkIn,
  customerName: customer,
  soldAt: at,
);

MemoryStore _ledger() => MemoryStore(
  products: [palm, yam, water],
  sales: [
    _sale('s-today-cash', palm, 9200, PaymentMethod.cash, _at(_today, 0, 20)),
    _sale(
      's-today-owed',
      yam,
      18400,
      PaymentMethod.credit,
      _at(_today, 0, 10),
      customer: 'Chioma',
    ),
    _sale(
      's-yday-collected',
      water,
      30000,
      PaymentMethod.credit,
      _at(_yesterday, 10),
      customer: 'Abike',
    ),
    _sale(
      's-yday-transfer',
      palm,
      10000,
      PaymentMethod.transfer,
      _at(_yesterday, 9),
    ),
    _sale('s-old-pos', water, 6000, PaymentMethod.pos, _at(_fiveDaysAgo, 11)),
  ],
  expenses: [
    Expense(
      id: 'e-today',
      description: 'Delivery Cost',
      amount: 8500,
      category: ExpenseCategory.delivery,
      spentOn: _today,
    ),
    Expense(
      id: 'e-old',
      description: 'Stall Rent',
      amount: 10000,
      category: ExpenseCategory.rent,
      spentOn: _at(_fiveDaysAgo, 12),
    ),
  ],
  credits: [
    Credit(
      saleId: 's-today-owed',
      customerName: 'Chioma',
      amount: 18400,
      product: 'Yam (per tuber) × 1',
      status: CreditStatus.owed,
      soldAt: _at(_today, 0, 10),
    ),
    Credit(
      saleId: 's-yday-collected',
      customerName: 'Abike',
      amount: 30000,
      product: 'Bottled Water (500ml) × 1',
      status: CreditStatus.paid,
      soldAt: _at(_yesterday, 10),
      paidAt: _today,
    ),
  ],
);

/// Marks the named rows unsynced. The in-memory store has no sync, so the
/// device's sync flag is stood in for here.
class _UnsyncedStore extends MemoryStore {
  _UnsyncedStore(this._source, this.unsynced);

  final MemoryStore _source;
  final Set<String> unsynced;

  @override
  Stream<HistoryPage> watchHistory(
    HistoryFilter filter, {
    required int limit,
  }) => _source
      .watchHistory(filter, limit: limit)
      .map(
        (page) => HistoryPage(
          days: page.days,
          hasMore: page.hasMore,
          items: [
            for (final item in page.items)
              switch (item) {
                HistorySale() => HistorySale(
                  sale: item.sale,
                  creditCollected: item.creditCollected,
                  synced: !unsynced.contains(item.id),
                ),
                HistoryExpense() => HistoryExpense(
                  expense: item.expense,
                  synced: !unsynced.contains(item.id),
                ),
              },
          ],
        ),
      );
}

/// Records every limit the screen asks for.
class _RecordingStore extends MemoryStore {
  _RecordingStore({super.products, super.sales});

  final limits = <int>[];

  @override
  Stream<HistoryPage> watchHistory(HistoryFilter filter, {required int limit}) {
    limits.add(limit);
    return super.watchHistory(filter, limit: limit);
  }
}

class _FailingStore extends MemoryStore {
  bool fail = true;

  @override
  Stream<HistoryPage> watchHistory(HistoryFilter filter, {required int limit}) {
    if (fail) return Stream.error(StateError('disk unreadable'));
    return super.watchHistory(filter, limit: limit);
  }
}

Future<void> _pump(
  WidgetTester tester,
  DataStore store, {
  SyncEngine? sync,
  Widget home = const HistoryScreen(),
  bool settle = true,
}) async {
  usePhoneSurface(tester);
  await tester.pumpWidget(
    AppScope(
      store: store,
      auth: FakeAuthService(signedIn: true),
      sync: sync ?? NoopSyncEngine(),
      reporter: const NoopErrorReporter(),
      child: MaterialApp(
        routes: {
          HistoryScreen.route: (_) => const HistoryScreen(),
          RecordSaleScreen.route: (_) =>
              const Scaffold(body: Text('record sale stub')),
        },
        home: home,
      ),
    ),
  );
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Finder _rich(String text) => find.text(text, findRichText: true);

Color? _colorOf(String text) =>
    (find.text(text).evaluate().single.widget as Text).style?.color;

void main() {
  group('day headers', () {
    testWidgets('read Today, Yesterday, then the date', (tester) async {
      await _pump(tester, _ledger());

      expect(find.text('Today'), findsOneWidget);
      expect(find.text('Yesterday'), findsOneWidget);
      expect(find.text(formatHistoryDay(_fiveDaysAgo)), findsOneWidget);

      // Newest first.
      double top(String t) => tester.getTopLeft(find.text(t)).dy;
      expect(top('Today'), lessThan(top('Yesterday')));
      expect(top('Yesterday'), lessThan(top(formatHistoryDay(_fiveDaysAgo))));
    });

    testWidgets("carry the day's In and Out", (tester) async {
      await _pump(tester, _ledger());

      expect(_rich('In ₦27,600'), findsOneWidget); // today: 9,200 + 18,400
      expect(_rich('Out ₦8,500'), findsOneWidget);
      expect(_rich('In ₦40,000'), findsOneWidget); // yesterday
      expect(_rich('Out ₦0'), findsOneWidget);
      expect(_rich('In ₦6,000'), findsOneWidget); // five days ago
      expect(_rich('Out ₦10,000'), findsOneWidget);
    });

    testWidgets('hold their totals back while the ledger is still '
        'restoring', (tester) async {
      // Mid-restore a day's total is only what has arrived so far — the
      // reason Reports holds its totals back too.
      await _pump(
        tester,
        _ledger(),
        sync: StubSyncEngine(restoring: true),
        settle: false,
      );

      expect(find.text('Today'), findsOneWidget);
      expect(find.textContaining('In ₦', findRichText: true), findsNothing);
      expect(find.text('+₦9,200'), findsOneWidget, reason: 'rows still show');
    });
  });

  group('rows', () {
    testWidgets('a sale: product, time and method, a green +₦ amount', (
      tester,
    ) async {
      await _pump(tester, _ledger());

      expect(find.text('Palm Oil (25L)'), findsWidgets);
      expect(
        find.text('${formatTime(_at(_today, 0, 20))} · Cash'),
        findsOneWidget,
      );
      expect(find.text('+₦9,200'), findsOneWidget);
      expect(_colorOf('+₦9,200'), AppColors.positive);
    });

    testWidgets('an expense: description, category, a -₦ amount', (
      tester,
    ) async {
      await _pump(tester, _ledger());

      expect(find.text('Delivery Cost'), findsOneWidget);
      expect(find.text('Expense · Delivery'), findsOneWidget);
      expect(find.text('-₦8,500'), findsOneWidget);
      expect(_colorOf('-₦8,500'), isNot(AppColors.positive));
    });

    testWidgets('a credit sale shows its customer and one credit label', (
      tester,
    ) async {
      await _pump(tester, _ledger());

      expect(
        find.text('${formatTime(_at(_today, 0, 10))} · Credit · Chioma'),
        findsOneWidget,
      );
      expect(find.text('Credit owed'), findsWidgets); // the row and the chip
      expect(find.text('Credit collected'), findsOneWidget);
      // One label per row: the cash and transfer sales carry none.
      expect(find.text('Credit owed'), findsNWidgets(2));
    });

    testWidgets('an unsynced row is marked, and only that row', (tester) async {
      await _pump(tester, _UnsyncedStore(_ledger(), {'s-today-cash', 'e-old'}));

      expect(find.byTooltip('Not synced yet'), findsNWidgets(2));
    });
  });

  group('filters', () {
    testWidgets('every chip is on screen, even on a narrow phone', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(320, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await _pump(tester, _ledger());

      for (final label in [
        'All', 'Sales', 'Expenses', 'Cash', 'Transfer', 'POS', //
      ]) {
        expect(tester.getRect(find.text(label)).right, lessThanOrEqualTo(320));
      }
      expect(
        tester.getRect(find.text('Credit owed').first).right,
        lessThanOrEqualTo(320),
      );
    });

    testWidgets('the credit chip is labelled Credit owed', (tester) async {
      await _pump(tester, _ledger());

      expect(find.text('Credit'), findsNothing);
      expect(find.text('Cash'), findsOneWidget);
      expect(find.text('Transfer'), findsOneWidget);
      expect(find.text('POS'), findsOneWidget);
    });

    testWidgets('Credit owed shows only credit still owed, with no Out', (
      tester,
    ) async {
      await _pump(tester, _ledger());

      // The chip, not the row label: the chips sit above the list.
      await tester.tap(find.text('Credit owed').first);
      await tester.pumpAndSettle();

      expect(find.text('+₦18,400'), findsOneWidget);
      expect(find.text('+₦30,000'), findsNothing, reason: 'collected');
      expect(find.text('+₦9,200'), findsNothing);
      expect(find.text('-₦8,500'), findsNothing, reason: 'expenses hidden');
      expect(find.textContaining('Out ₦', findRichText: true), findsNothing);
    });

    testWidgets('Cash includes a collected credit, as Reports counts it', (
      tester,
    ) async {
      await _pump(tester, _ledger());

      await tester.tap(find.text('Cash'));
      await tester.pumpAndSettle();

      expect(find.text('+₦9,200'), findsOneWidget);
      expect(find.text('+₦30,000'), findsOneWidget);
      expect(find.text('+₦18,400'), findsNothing);
    });

    testWidgets('tapping the selected method again clears it', (tester) async {
      await _pump(tester, _ledger());

      await tester.tap(find.text('POS'));
      await tester.pumpAndSettle();
      expect(find.text('+₦9,200'), findsNothing);

      await tester.tap(find.text('POS'));
      await tester.pumpAndSettle();
      expect(find.text('+₦9,200'), findsOneWidget);
      expect(find.text('-₦8,500'), findsOneWidget);
    });

    testWidgets('Expenses shows only expenses and hides the method chips', (
      tester,
    ) async {
      await _pump(tester, _ledger());

      await tester.tap(find.text('Expenses'));
      await tester.pumpAndSettle();

      expect(find.text('-₦8,500'), findsOneWidget);
      expect(find.text('-₦10,000'), findsOneWidget);
      expect(find.textContaining('+₦'), findsNothing);
      expect(find.text('Cash'), findsNothing);
      expect(find.textContaining('In ₦', findRichText: true), findsNothing);
    });

    testWidgets('the filter icon hides and shows the chips', (tester) async {
      await _pump(tester, _ledger());

      await tester.tap(find.byTooltip('Hide filters'));
      await tester.pumpAndSettle();
      expect(find.text('Expenses'), findsNothing);

      await tester.tap(find.byTooltip('Show filters'));
      await tester.pumpAndSettle();
      expect(find.text('Expenses'), findsOneWidget);
    });
  });

  group('loading as you scroll', () {
    MemoryStore busyStall() {
      // 130 sales over 13 days: more than two pages.
      return _RecordingStore(
        products: [palm],
        sales: [
          for (var i = 0; i < 130; i++)
            _sale(
              's-${i.toString().padLeft(3, '0')}',
              palm,
              100 + i,
              PaymentMethod.cash,
              _at(
                DateTime(_today.year, _today.month, _today.day - i ~/ 10),
                23,
                59 - (i % 10),
              ),
            ),
        ],
      );
    }

    testWidgets('loads one page first, the next on the way down', (
      tester,
    ) async {
      final store = busyStall() as _RecordingStore;
      await _pump(tester, store);

      expect(store.limits, [HistoryScreen.pageSize]);
      expect(find.text('+₦229'), findsNothing, reason: 'the 130th row');

      await tester.scrollUntilVisible(
        find.text('+₦229'),
        600,
        scrollable: find.byType(Scrollable).last,
        maxScrolls: 200,
      );

      expect(store.limits, [50, 100, 150]);
      expect(find.text('+₦229'), findsOneWidget);
    });

    testWidgets('a filter change starts again from the first page', (
      tester,
    ) async {
      final store = busyStall() as _RecordingStore;
      await _pump(tester, store);
      await tester.drag(find.byType(Scrollable).last, const Offset(0, -4000));
      await tester.pumpAndSettle();
      expect(store.limits.last, greaterThan(HistoryScreen.pageSize));

      await tester.tap(find.text('Sales'));
      await tester.pumpAndSettle();

      expect(store.limits.last, HistoryScreen.pageSize);
      expect(find.text('Today'), findsOneWidget, reason: 'back at the top');
    });
  });

  group('empty', () {
    testWidgets('a new ledger says what will appear, and offers a sale', (
      tester,
    ) async {
      await _pump(tester, MemoryStore());

      expect(find.text('No transactions yet'), findsOneWidget);
      await tester.tap(find.text('Record a sale'));
      await tester.pumpAndSettle();
      expect(find.text('record sale stub'), findsOneWidget);
    });

    testWidgets('a filter with no matches offers to clear it', (tester) async {
      await _pump(
        tester,
        MemoryStore(
          expenses: [
            Expense(
              id: 'e1',
              description: 'Stall Rent',
              amount: 10000,
              category: ExpenseCategory.rent,
              spentOn: _today,
            ),
          ],
        ),
      );

      await tester.tap(find.text('Sales'));
      await tester.pumpAndSettle();
      expect(find.text('Nothing matches'), findsOneWidget);
      expect(
        find.text('No sales yet.\nTry a different filter.'),
        findsOneWidget,
      );

      await tester.tap(find.text('Clear filters'));
      await tester.pumpAndSettle();
      expect(find.text('-₦10,000'), findsOneWidget);
    });

    testWidgets('a phone still restoring says so instead', (tester) async {
      await _pump(
        tester,
        MemoryStore(),
        sync: StubSyncEngine(restoring: true),
        settle: false,
      );

      expect(find.text('No transactions yet'), findsNothing);
      expect(find.text('Restoring your data'), findsOneWidget);
    });
  });

  testWidgets('a load failure shows the error and can be retried', (
    tester,
  ) async {
    final store = _FailingStore();
    await _pump(tester, store);
    expect(find.text('Try again'), findsOneWidget);

    store.fail = false;
    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    expect(find.text('No transactions yet'), findsOneWidget);
  });

  testWidgets("Reports' See all opens History", (tester) async {
    await _pump(tester, _ledger(), home: const ReportsScreen());

    await tester.scrollUntilVisible(
      find.text('See all'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('See all'));
    await tester.pumpAndSettle();

    expect(find.text('History'), findsOneWidget);
    expect(find.text('Today'), findsOneWidget);
  });

  group('formatHistoryDay', () {
    final now = DateTime(2026, 12, 3, 15, 30);

    test('today and yesterday by name', () {
      expect(formatHistoryDay(DateTime(2026, 12, 3, 0, 0), now: now), 'Today');
      expect(
        formatHistoryDay(DateTime(2026, 12, 2, 23, 59), now: now),
        'Yesterday',
      );
    });

    test('earlier this year as weekday, day and month', () {
      expect(formatHistoryDay(DateTime(2026, 11, 30), now: now), 'Mon, 30 Nov');
    });

    test('an earlier year carries the year', () {
      expect(
        formatHistoryDay(DateTime(2025, 12, 30), now: now),
        'Tue, 30 Dec 2025',
      );
    });

    test('yesterday across a month and a year boundary', () {
      expect(
        formatHistoryDay(DateTime(2026, 11, 30), now: DateTime(2026, 12, 1, 8)),
        'Yesterday',
      );
      expect(
        formatHistoryDay(DateTime(2025, 12, 31), now: DateTime(2026, 1, 1, 8)),
        'Yesterday',
      );
    });
  });
}
