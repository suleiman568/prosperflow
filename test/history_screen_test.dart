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
import 'package:prosperflow/src/widgets/pressable.dart';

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
  int qty = 1,
  int? listPrice,
}) => Sale(
  id: id,
  productId: product.id,
  productName: product.name,
  qty: qty,
  unitPrice: total ~/ qty,
  unitCost: product.buyPrice,
  listPrice: listPrice,
  total: total,
  method: method,
  fulfilment: Fulfilment.walkIn,
  customerName: customer,
  soldAt: at,
);

MemoryStore _ledger() => MemoryStore(
  products: [palm, yam, water],
  sales: [
    _sale(
      's-today-cash',
      palm,
      9200,
      PaymentMethod.cash,
      _at(_today, 0, 20),
      qty: 2,
    ),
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
    // Sold below its normal ₦12,000.
    _sale(
      's-yday-transfer',
      palm,
      10000,
      PaymentMethod.transfer,
      _at(_yesterday, 9),
      listPrice: 12000,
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
  _UnsyncedStore(this.source, this.unsynced);

  final MemoryStore source;
  final Set<String> unsynced;

  @override
  Stream<HistoryPage> watchHistory(
    HistoryFilter filter, {
    required int limit,
  }) => source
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
  // Set here rather than before calling: setting it first was silently
  // overwritten, which let a "narrow phone" test run at full phone width.
  Size surface = const Size(390, 1400),
}) async {
  tester.view.physicalSize = surface;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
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

const _chipLabels = [
  'All', 'Sales', 'Expenses', 'Cash', 'Transfer', 'POS', 'Credit owed', //
];

/// A filter chip's tappable area — measured on the chip, not its text, so a
/// chip stretched to the full line can't pass.
Rect _chip(WidgetTester tester, String label) => tester.getRect(
  find.ancestor(of: find.text(label), matching: find.byType(Pressable)).first,
);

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

    testWidgets("carry the day's Sales and Expenses", (tester) async {
      await _pump(tester, _ledger());

      expect(_rich('Sales ₦27,600'), findsOneWidget); // today: 9,200 + 18,400
      expect(_rich('Expenses ₦8,500'), findsOneWidget);
      expect(_rich('Sales ₦40,000'), findsOneWidget); // yesterday
      expect(_rich('Expenses ₦0'), findsOneWidget);
      expect(_rich('Sales ₦6,000'), findsOneWidget); // five days ago
      expect(_rich('Expenses ₦10,000'), findsOneWidget);
    });

    testWidgets('note the credit still owed inside a day of sales', (
      tester,
    ) async {
      await _pump(tester, _ledger());

      // Today's ₦27,600 includes Chioma's ₦18,400 on credit. Yesterday's
      // credit was collected, so yesterday has no note.
      expect(find.text('₦18,400 on credit'), findsOneWidget);
      expect(find.textContaining('on credit'), findsOneWidget);
      // Under today's header, not some other day's.
      final note = tester.getTopLeft(find.text('₦18,400 on credit')).dy;
      expect(note, greaterThan(tester.getTopLeft(find.text('Today')).dy));
      expect(note, lessThan(tester.getTopLeft(find.text('Yesterday')).dy));
    });

    testWidgets('no credit note when the filter has no credit owed', (
      tester,
    ) async {
      await _pump(tester, _ledger());

      await tester.tap(find.text('Cash'));
      await tester.pumpAndSettle();
      expect(find.textContaining('on credit'), findsNothing);

      await tester.tap(find.text('Expenses'));
      await tester.pumpAndSettle();
      expect(find.textContaining('on credit'), findsNothing);
    });

    testWidgets('are dark and heavy enough to read outdoors', (tester) async {
      await _pump(tester, _ledger());

      final title = tester.widget<Text>(find.text('Today')).style!;
      expect(title.color, AppColors.textPrimary);
      expect(title.fontWeight, FontWeight.w900);

      final total = tester.widget<Text>(find.text('Expenses ₦8,500'));
      final [label, amount] = (total.textSpan! as TextSpan).children!
          .cast<TextSpan>();
      expect(label.style!.color, AppColors.textPrimary, reason: 'not grey');
      expect(label.style!.fontWeight!.index, greaterThanOrEqualTo(6));
      expect(amount.style!.fontWeight, FontWeight.w900);
      expect(amount.style!.color, AppColors.negativeDeep);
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
      expect(find.textContaining('Sales ₦', findRichText: true), findsNothing);
      expect(find.textContaining('on credit'), findsNothing);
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
    testWidgets('chips sit side by side, each as wide as its label', (
      tester,
    ) async {
      await _pump(tester, _ledger());

      // A chip that fills its line pushes every other chip to a line of its
      // own: seven rows of filters before the history starts. On a phone
      // the four payment chips need two lines; never more.
      Set<double> lines(List<String> chips) => {
        for (final l in chips) _chip(tester, l).top,
      };
      expect(lines(['All', 'Sales', 'Expenses']), hasLength(1));
      expect(lines(['Cash', 'Transfer', 'POS']), hasLength(1));
      expect(
        lines(['Cash', 'Transfer', 'POS', 'Credit owed']).length,
        lessThanOrEqualTo(2),
      );
      for (final label in _chipLabels) {
        // Hugs its label: the text plus 14px padding either side. Measured
        // against the text rather than a fixed width, because test fonts
        // draw every letter as a full square and are far wider than Inter.
        final text = tester.getRect(find.text(label).first).width;
        expect(
          _chip(tester, label).width,
          closeTo(text + 28, 0.5),
          reason: label,
        );
        expect(_chip(tester, label).height, 44, reason: 'touch target');
      }
    });

    testWidgets('on a tablet-width screen each filter row is one line', (
      tester,
    ) async {
      await _pump(tester, _ledger(), surface: const Size(600, 1000));

      Set<double> lines(List<String> chips) => {
        for (final l in chips) _chip(tester, l).top,
      };
      expect(lines(['All', 'Sales', 'Expenses']), hasLength(1));
      expect(lines(['Cash', 'Transfer', 'POS', 'Credit owed']), hasLength(1));
    });

    testWidgets('every chip fits on a 320-wide phone', (tester) async {
      await _pump(tester, _ledger(), surface: const Size(320, 1400));

      for (final label in _chipLabels) {
        final chip = _chip(tester, label);
        expect(chip.left, greaterThanOrEqualTo(0), reason: label);
        expect(chip.right, lessThanOrEqualTo(320), reason: label);
      }
      expect(tester.takeException(), isNull, reason: 'no overflow');
    });

    testWidgets('a short landscape screen still has room for the history', (
      tester,
    ) async {
      await _pump(tester, _ledger(), surface: const Size(640, 360));

      expect(tester.takeException(), isNull, reason: 'no overflow');
      // Filters open, and the first day is still on screen below them.
      expect(find.text('All'), findsOneWidget);
      expect(tester.getRect(find.text('Today')).bottom, lessThan(360));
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
      expect(
        find.textContaining('Expenses ₦', findRichText: true),
        findsNothing,
      );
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
      expect(find.textContaining('Sales ₦', findRichText: true), findsNothing);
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

  group('dates', () {
    Finder inSheet(Finder f) =>
        find.descendant(of: find.byType(BottomSheet), matching: f);

    Future<void> choose(WidgetTester tester, String choice) async {
      await tester.tap(find.byTooltip('Choose dates'));
      await tester.pumpAndSettle();
      await tester.tap(inSheet(find.text(choice)));
      await tester.pumpAndSettle();
    }

    testWidgets('the calendar offers quick choices and a custom range', (
      tester,
    ) async {
      await _pump(tester, _ledger());

      await tester.tap(find.byTooltip('Choose dates'));
      await tester.pumpAndSettle();

      for (final choice in [
        'Today',
        'Yesterday',
        'This week',
        'This month',
        'All time',
        'Custom range…',
      ]) {
        expect(inSheet(find.text(choice)), findsOneWidget, reason: choice);
      }
      // This week and This month are Reports' periods, and say so.
      expect(inSheet(find.text('Last 7 days, as on Reports')), findsOneWidget);
      // All time is what History opens on.
      expect(inSheet(find.byIcon(Icons.check_rounded)), findsOneWidget);
    });

    testWidgets('Yesterday shows only yesterday, under a chip that says so', (
      tester,
    ) async {
      await _pump(tester, _ledger());
      await choose(tester, 'Yesterday');

      expect(find.text('+₦30,000'), findsOneWidget);
      expect(find.text('+₦10,000'), findsOneWidget);
      expect(find.text('+₦9,200'), findsNothing, reason: "today's");
      expect(find.text('-₦10,000'), findsNothing, reason: 'five days ago');
      expect(find.byTooltip('Clear dates'), findsOneWidget);
      // The chip and the day header.
      expect(find.text('Yesterday'), findsNWidgets(2));
      expect(_rich('Sales ₦40,000'), findsOneWidget);
    });

    testWidgets('clearing the dates shows everything again', (tester) async {
      await _pump(tester, _ledger());
      await choose(tester, 'Yesterday');

      await tester.tap(find.byTooltip('Clear dates'));
      await tester.pumpAndSettle();

      expect(find.byTooltip('Clear dates'), findsNothing);
      expect(find.text('+₦9,200'), findsOneWidget);
      expect(find.text('-₦10,000'), findsOneWidget);
    });

    testWidgets('dates and filters combine, and a filter change keeps the '
        'dates', (tester) async {
      await _pump(tester, _ledger());
      await choose(tester, 'Yesterday');

      await tester.tap(find.text('Cash'));
      await tester.pumpAndSettle();
      // Yesterday's cash: the collected credit, as Reports counts it.
      expect(find.text('+₦30,000'), findsOneWidget);
      expect(find.text('+₦10,000'), findsNothing, reason: 'transfer');
      expect(find.byTooltip('Clear dates'), findsOneWidget);

      await tester.tap(find.text('Expenses'));
      await tester.pumpAndSettle();
      // Yesterday had no expenses.
      expect(find.text('Nothing matches'), findsOneWidget);
      expect(
        find.text('No expenses for these dates.\nTry other dates or filters.'),
        findsOneWidget,
      );
      expect(find.byTooltip('Clear dates'), findsOneWidget);

      await tester.tap(find.text('Clear filters'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('Clear dates'), findsNothing);
      expect(find.text('+₦9,200'), findsOneWidget);
    });

    testWidgets('a custom range picked in the date picker', (tester) async {
      // Days are found by their screen-reader label, which carries the full
      // date: the number alone repeats across the months on show.
      final semantics = tester.ensureSemantics();
      // Tablet size: Flutter's own picker header ("Start date – End date",
      // in large type) overflows a phone width in the test font, where every
      // letter is a full square. History and its date sheet are checked at
      // phone width without it.
      await _pump(tester, _ledger(), surface: const Size(800, 1280));

      await tester.tap(find.byTooltip('Choose dates'));
      await tester.pumpAndSettle();
      await tester.tap(inSheet(find.text('Custom range…')));
      await tester.pumpAndSettle();
      expect(find.byType(DateRangePickerDialog), findsOneWidget);

      final loc = MaterialLocalizations.of(
        tester.element(find.byType(DateRangePickerDialog)),
      );
      // Not anchored: once tapped, the day is relabelled "Start date …".
      final label = RegExp(
        '\\d+, ${RegExp.escape(loc.formatFullDate(_fiveDaysAgo))}',
      );
      // The day may be in last month, above the visible one: find it off
      // screen, scroll to it, then tap it where it now is.
      await tester.ensureVisible(
        find.bySemanticsLabel(label, skipOffstage: false),
      );
      await tester.pumpAndSettle();
      final day = find.bySemanticsLabel(label);
      // First and last day the same: tapped twice.
      await tester.tap(day);
      await tester.pumpAndSettle();
      await tester.tap(day);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Show'));
      await tester.pumpAndSettle();

      expect(find.byType(DateRangePickerDialog), findsNothing);
      expect(find.text(formatShortDate(_fiveDaysAgo)), findsOneWidget);
      expect(find.text('+₦6,000'), findsOneWidget);
      expect(find.text('-₦10,000'), findsOneWidget);
      expect(find.text('+₦9,200'), findsNothing);
      semantics.dispose();
    });

    testWidgets('a span of days is named by its first and last', (
      tester,
    ) async {
      await _pump(
        tester,
        _ledger(),
        home: HistoryScreen(
          initialFilter: HistoryFilter(
            range: CustomRange(_fiveDaysAgo, _yesterday),
          ),
        ),
      );

      expect(
        find.text(
          '${formatShortDate(_fiveDaysAgo)} – ${formatShortDate(_yesterday)}',
        ),
        findsOneWidget,
      );
      expect(find.text('+₦9,200'), findsNothing);
      expect(find.text('+₦6,000'), findsOneWidget);
    });

    group('keeps relative dates current', () {
      // A reload works the range out again from the clock — every load does
      // (see resolveHistoryRange) — so these check that the screen reloads
      // when the day can have changed under it.
      _RecordingStore oneSaleToday() => _RecordingStore(
        products: [palm],
        sales: [_sale('s', palm, 1200, PaymentMethod.cash, _at(_today, 0, 5))],
      );

      testWidgets('choosing the same range again reloads it', (tester) async {
        final store = oneSaleToday();
        await _pump(tester, store);
        await choose(tester, 'Today');
        final loads = store.limits.length;

        await choose(tester, 'Today');

        expect(store.limits.length, loads + 1);
        // Reloaded in place: the row never left the screen.
        expect(find.text('+₦1,200'), findsOneWidget);
      });

      testWidgets('it reloads just after midnight', (tester) async {
        final store = oneSaleToday();
        await _pump(tester, store);
        await choose(tester, 'Today');
        final loads = store.limits.length;

        // Further than any midnight can be from now.
        await tester.pump(const Duration(hours: 24, minutes: 1));
        await tester.pump();

        expect(store.limits.length, greaterThan(loads));
      });

      testWidgets('it reloads when the app comes back to the front', (
        tester,
      ) async {
        final store = oneSaleToday();
        await _pump(tester, store);
        final loads = store.limits.length;

        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();
        expect(store.limits.length, loads, reason: 'nothing while away');
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();

        expect(store.limits.length, loads + 1);
      });
    });

    testWidgets("This week's oldest day says it starts part-way through", (
      tester,
    ) async {
      final cut = periodStart(ReportPeriod.week, DateTime.now())!;
      await _pump(
        tester,
        MemoryStore(
          products: [palm],
          sales: [
            _sale(
              'inside',
              palm,
              1500,
              PaymentMethod.cash,
              cut.add(const Duration(seconds: 5)),
            ),
            _sale(
              'outside',
              palm,
              2500,
              PaymentMethod.cash,
              cut.subtract(const Duration(seconds: 5)),
            ),
          ],
        ),
      );
      await choose(tester, 'This week');

      expect(find.text('+₦1,500'), findsOneWidget);
      expect(find.text('+₦2,500'), findsNothing);
      expect(find.textContaining('From '), findsOneWidget);
      expect(_rich('Sales ₦1,500'), findsOneWidget, reason: 'not ₦4,000');
    });
  });

  group('details sheet', () {
    Finder inSheet(Finder f) =>
        find.descendant(of: find.byType(BottomSheet), matching: f);

    Future<void> open(WidgetTester tester, String amount) async {
      await tester.ensureVisible(find.text(amount));
      await tester.pumpAndSettle();
      await tester.tap(find.text(amount));
      await tester.pumpAndSettle();
      expect(find.byType(BottomSheet), findsOneWidget);
    }

    testWidgets('a sale: product, quantity, price, method, date and time', (
      tester,
    ) async {
      await _pump(tester, _ledger());
      await open(tester, '+₦9,200');

      expect(inSheet(find.text('SALE')), findsOneWidget);
      expect(inSheet(find.text('Palm Oil (25L)')), findsNWidgets(2));
      expect(inSheet(find.text('+₦9,200')), findsOneWidget);
      expect(inSheet(find.text('2')), findsOneWidget, reason: 'quantity');
      expect(inSheet(find.text('₦4,600 each')), findsOneWidget);
      expect(inSheet(find.text('Cash')), findsOneWidget);
      expect(inSheet(find.text(formatFullDate(_today))), findsOneWidget);
      expect(
        inSheet(find.text(formatTime(_at(_today, 0, 20)))),
        findsOneWidget,
      );
      expect(inSheet(find.text('Synced')), findsOneWidget);
      // Customer is for credit sales only.
      expect(inSheet(find.text('Customer')), findsNothing);
    });

    testWidgets('a credit sale owed: the customer, and that it is owed', (
      tester,
    ) async {
      await _pump(tester, _ledger());
      await open(tester, '+₦18,400');

      expect(inSheet(find.text('Credit, owed')), findsOneWidget);
      expect(inSheet(find.text('Customer')), findsOneWidget);
      expect(inSheet(find.text('Chioma')), findsOneWidget);
    });

    testWidgets('a collected credit says so', (tester) async {
      await _pump(tester, _ledger());
      await open(tester, '+₦30,000');

      expect(inSheet(find.text('Credit, collected')), findsOneWidget);
      expect(inSheet(find.text('Abike')), findsOneWidget);
    });

    testWidgets('a discounted sale shows the normal price struck through', (
      tester,
    ) async {
      await _pump(tester, _ledger());
      await open(tester, '+₦10,000');

      expect(inSheet(find.text('₦10,000 each')), findsOneWidget);
      final normal = tester.widget<Text>(inSheet(find.text('₦12,000')));
      expect(normal.style!.decoration, TextDecoration.lineThrough);
    });

    testWidgets('an expense: description, category, amount, date, no time', (
      tester,
    ) async {
      await _pump(tester, _ledger());
      await open(tester, '-₦8,500');

      expect(inSheet(find.text('EXPENSE')), findsOneWidget);
      expect(inSheet(find.text('Delivery Cost')), findsOneWidget);
      expect(inSheet(find.text('-₦8,500')), findsOneWidget);
      expect(inSheet(find.text('Delivery')), findsOneWidget);
      expect(inSheet(find.text(formatFullDate(_today))), findsOneWidget);
      expect(inSheet(find.text('Time')), findsNothing);
      expect(inSheet(find.text('Quantity')), findsNothing);
    });

    testWidgets('an unsynced row says it is not synced yet', (tester) async {
      await _pump(tester, _UnsyncedStore(_ledger(), {'s-today-cash'}));
      await open(tester, '+₦9,200');

      expect(inSheet(find.text('Not synced yet')), findsOneWidget);
      expect(inSheet(find.text('Synced')), findsNothing);
    });

    testWidgets('a row that finishes syncing updates in the open sheet', (
      tester,
    ) async {
      final store = _UnsyncedStore(_ledger(), {'s-today-cash'});
      await _pump(tester, store);
      await open(tester, '+₦9,200');
      expect(inSheet(find.text('Not synced yet')), findsOneWidget);

      // The upload lands while the sheet is open. Any write makes the store
      // emit again; this one is unrelated to the row being watched.
      store.unsynced.remove('s-today-cash');
      await store.source.addExpense(
        description: 'Fuel',
        amount: 700,
        category: ExpenseCategory.transport,
        spentOn: _today,
      );
      await tester.pumpAndSettle();

      expect(inSheet(find.text('Synced')), findsOneWidget);
      expect(inSheet(find.text('Not synced yet')), findsNothing);
    });

    testWidgets('a credit collected while the sheet is open shows as '
        'collected', (tester) async {
      final store = _ledger();
      await _pump(tester, store);
      await open(tester, '+₦18,400');
      expect(inSheet(find.text('Credit, owed')), findsOneWidget);

      // As if collected on another device and synced down.
      await store.markCreditPaid('s-today-owed');
      await tester.pumpAndSettle();

      expect(inSheet(find.text('Credit, collected')), findsOneWidget);
    });

    testWidgets('it is read-only: nothing in it changes the ledger', (
      tester,
    ) async {
      await _pump(tester, _ledger());
      await open(tester, '+₦18,400');

      for (final action in ['Delete', 'Mark as paid', 'Edit', 'Save']) {
        expect(
          inSheet(find.textContaining(action)),
          findsNothing,
          reason: action,
        );
      }
      expect(inSheet(find.byType(TextField)), findsNothing);
      expect(
        inSheet(find.byType(TextButton)),
        findsOneWidget,
        reason: 'Close is the only button',
      );
    });

    testWidgets('Close dismisses it', (tester) async {
      await _pump(tester, _ledger());
      await open(tester, '+₦9,200');

      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
      expect(find.byType(BottomSheet), findsNothing);
    });

    testWidgets('fits a short landscape screen without overflowing', (
      tester,
    ) async {
      await _pump(tester, _ledger(), surface: const Size(640, 360));
      await open(tester, '+₦18,400');

      expect(tester.takeException(), isNull);
      await tester.scrollUntilVisible(
        find.text('Close'),
        100,
        scrollable: find.descendant(
          of: find.byType(BottomSheet),
          matching: find.byType(Scrollable),
        ),
      );
      expect(find.text('Close'), findsOneWidget);
    });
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
