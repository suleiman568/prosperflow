import 'dart:io';

import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:prosperflow/src/data/data_store.dart';
import 'package:prosperflow/src/data/db/app_database.dart';
import 'package:prosperflow/src/data/drift_store.dart';
import 'package:prosperflow/src/data/memory_store.dart';
import 'package:prosperflow/src/data/models.dart';
import 'package:prosperflow/src/screens/dashboard/dashboard_screen.dart';
import 'package:prosperflow/src/screens/day/all_days_screen.dart';
import 'package:prosperflow/src/screens/day/day_screen.dart';
import 'package:prosperflow/src/screens/receipt/receipt_screen.dart';
import 'package:prosperflow/src/screens/stock_history/stock_history_screen.dart';
import 'package:prosperflow/src/utils/dates.dart';
import 'package:prosperflow/src/widgets/day_row.dart';
import 'package:prosperflow/src/widgets/money_text.dart';

import 'helpers.dart';

final _monday = lagosMoment(2026, 12, 21);
final _tuesday = lagosMoment(2026, 12, 22);

Sale _sale(
  String id,
  DateTime at, {
  double qty = 1,
  PaymentMethod method = PaymentMethod.cash,
  int? cost = 6800,
  int paidNow = 0,
}) => Sale(
  id: id,
  productId: palm.id,
  productName: palm.name,
  qty: qty,
  unitPrice: 9200,
  unitCost: cost,
  total: (qty * 9200).round(),
  method: method,
  fulfilment: Fulfilment.walkIn,
  paidNow: paidNow,
  soldAt: at,
);

Credit _credit(
  Sale sale, [
  List<(int, DateTime, PaymentMethod)> paid = const [],
]) => Credit(
  saleId: sale.id,
  customerName: 'Musa',
  amount: sale.total - sale.paidNow,
  paidNow: sale.paidNow,
  product: sale.productName,
  status: CreditStatus.owed,
  soldAt: sale.soldAt,
  recorded: [
    for (final (i, (amount, at, method)) in paid.indexed)
      CreditPayment(
        id: '${sale.id}-$i',
        saleId: sale.id,
        amount: amount,
        method: method,
        phone: 'Phone',
        paidAt: at,
      ),
  ],
);

/// What must never move on a past day, however customers pay later.
List<Object?> _fixed(DayHistory d) => [
  d.sales.revenue,
  d.sales.profit,
  d.soldOnCredit,
  d.received(PaymentMethod.cash),
  d.received(PaymentMethod.transfer),
  d.received(PaymentMethod.pos),
  d.report.expensesTotal,
  d.report.profit,
];

void main() {
  group('a day', () {
    test('runs from midnight to midnight in Lagos', () {
      final sales = [
        _sale('before', _monday.subtract(const Duration(seconds: 1))),
        _sale('first', _monday),
        _sale('last', _tuesday.subtract(const Duration(seconds: 1))),
        _sale('after', _tuesday),
      ];
      // Any moment on the day opens it.
      final day = buildDayHistory(
        day: _monday.add(const Duration(hours: 15)),
        sales: sales,
        expenses: const [],
        credits: const [],
      );
      expect(day.day, _monday);
      expect(day.sales.groups.single.entries.map((e) => e.saleId), [
        'last',
        'first',
      ]);
      expect(startOfNextDay(_monday), _tuesday);
      expect(startOfPreviousDay(_tuesday), _monday);
      expect(startOfNextDay(lagosMoment(2026, 12, 31, 23)), lagosMoment(2027));
    });

    test('says what cash to expect, and does not change when credit is paid '
        'later', () {
      final cash = _sale('cash', _monday.add(const Duration(hours: 9)));
      final half = _sale(
        'half',
        _monday.add(const Duration(hours: 10)),
        qty: 0.5,
        method: PaymentMethod.pos,
      );
      final onCredit = _sale(
        'credit',
        _monday.add(const Duration(hours: 11)),
        qty: 2,
        method: PaymentMethod.credit,
        paidNow: 5000,
      );
      final older = _sale(
        'older',
        _monday.subtract(const Duration(days: 9)),
        method: PaymentMethod.credit,
      );
      final expenses = [
        Expense(
          id: 'fuel',
          description: 'Fuel',
          amount: 1500,
          category: ExpenseCategory.transport,
          spentOn: _monday,
        ),
        Expense(
          id: 'goods',
          description: 'Goods',
          amount: 40000,
          category: ExpenseCategory.stock,
          spentOn: _monday,
        ),
        Expense(
          id: 'later',
          description: 'Rent',
          amount: 9999,
          category: ExpenseCategory.rent,
          spentOn: _tuesday,
        ),
      ];
      DayHistory monday(List<Credit> credits) => buildDayHistory(
        day: _monday,
        sales: [older, cash, half, onCredit],
        expenses: expenses,
        credits: credits,
      );

      final noon = _monday.add(const Duration(hours: 12));
      final olderPaid = _credit(older, [
        (2000, noon, PaymentMethod.cash),
        (3000, noon, PaymentMethod.transfer),
      ]);
      final day = monday([olderPaid, _credit(onCredit)]);

      expect(day.sales.revenue, 9200 + 4600 + 18400);
      expect(day.received(PaymentMethod.cash), 9200 + 5000 + 2000);
      expect(day.received(PaymentMethod.transfer), 3000);
      expect(day.received(PaymentMethod.pos), 4600);
      expect((day.soldOnCredit, day.stillOwed), (13400, 13400));
      expect(day.sales.creditPaid, {
        PaymentMethod.cash: 2000,
        PaymentMethod.transfer: 3000,
      });
      // 2,400 a bottle on 3.5 bottles, then the fuel. Stock is not taken off.
      expect(day.sales.profit, 8400);
      expect(day.report.expensesTotal, 41500);
      expect(day.report.profit, 6900);

      // Paid in full on Tuesday: Monday keeps every number but what is owed.
      final paid = _credit(onCredit, [(13400, _tuesday, PaymentMethod.cash)]);
      final after = monday([olderPaid, paid]);
      expect(_fixed(after), _fixed(day));
      expect((after.soldOnCredit, after.stillOwed), (13400, 0));
      final tuesday = buildDayHistory(
        day: _tuesday,
        sales: [onCredit],
        expenses: expenses,
        credits: [paid],
      );
      expect(tuesday.sales.revenue, 0);
      expect(tuesday.received(PaymentMethod.cash), 13400);
    });

    test('totals count a payment on the day it was made', () {
      final sale = _sale('c', _monday, method: PaymentMethod.credit);
      final noCost = _sale('n', _monday, qty: 0.5, cost: null);
      final totals = buildDayTotals(
        sales: [
          for (final s in [sale, noCost])
            (key: s.id, soldAt: s.soldAt, total: s.total, profit: s.profit),
        ],
        credits: [
          _credit(sale, [
            (1000, _tuesday, PaymentMethod.cash),
            (200, _tuesday, PaymentMethod.pos),
          ]),
        ],
      );
      expect(totals.keys, [_monday, _tuesday]);
      final monday = totals[_monday]!;
      expect((monday.sales, monday.salesCount, monday.paidBack), (13800, 2, 0));
      expect((monday.profit, monday.profitIsPartial), (2400, true));
      final tuesday = totals[_tuesday]!;
      expect((tuesday.salesCount, tuesday.paidBack), (0, 1200));
      expect(tuesday.profit, isNull);
    });
  });

  group('days and Reports agree', () {
    Future<void> check(DataStore store) async {
      final all = await store.watchReport(ReportPeriod.all).first;
      final totals = await store.watchDayTotals().first;
      final expenseDays = (await store.watchExpenses().first).map(
        (e) => startOfToday(e.spentOn),
      );
      final days = [
        for (final day in {...totals.keys, ...expenseDays})
          await store.watchDay(day).first,
      ];
      int sum(int Function(DayHistory) of) =>
          days.fold(0, (total, day) => total + of(day));

      expect(sum((d) => d.sales.revenue), all.salesTotal);
      for (final bucket in all.paymentBuckets) {
        expect(sum((d) => d.received(bucket.method)), bucket.amount);
      }
      expect(sum((d) => d.report.expensesTotal), all.expensesTotal);
      expect(sum((d) => d.report.profit!), all.profit);
      for (final day in days) {
        final heading = totals[day.day] ?? DayTotals();
        expect(heading.sales, day.sales.revenue);
        expect(heading.profit, day.sales.profit);
        expect(
          heading.paidBack,
          day.sales.creditPaid.values.fold(0, (a, b) => a + b),
        );
      }
    }

    test('in the web preview', () async {
      final store = fixtureStore();
      await store.recordPayment(['c1'], 5000, method: PaymentMethod.transfer);
      await check(store);
    });

    test('on a phone, with old, deleted and part-paid sales', () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      final store = DriftStore(db);
      await store.addProduct(
        name: 'Palm Oil',
        unit: 'bottles',
        stock: 50,
        buyPrice: 6800,
        sellPrice: 9200,
      );
      final product = (await store.watchProducts().first).single.id;
      Future<String> sell(
        DateTime at, {
        double qty = 1,
        PaymentMethod method = PaymentMethod.cash,
        int paidNow = 0,
      }) async {
        final receipt = await store.recordSale(
          productId: product,
          qty: qty,
          method: method,
          fulfilment: Fulfilment.walkIn,
          paidNow: paidNow,
          customerName: 'Musa',
        );
        final row = await (db.select(
          db.sales,
        )..where((s) => s.receiptId.equals(receipt))).getSingle();
        await (db.update(db.sales)..where((s) => s.id.equals(row.id))).write(
          SalesCompanion(soldAt: Value(at)),
        );
        return row.id;
      }

      await sell(_monday);
      await sell(_tuesday.subtract(const Duration(seconds: 1)), qty: 0.5);
      final deleted = await sell(_monday, qty: 3);
      await store.deleteSale(deleted);
      final credit = await sell(
        _tuesday,
        qty: 2,
        method: PaymentMethod.credit,
        paidNow: 1000,
      );
      await store.recordPayment([credit], 700);
      await store.addExpense(
        description: 'Fuel',
        amount: 500,
        category: ExpenseCategory.transport,
        spentOn: _monday,
      );
      await store.addExpense(
        description: 'Fuel',
        amount: 800,
        category: ExpenseCategory.transport,
        spentOn: _tuesday,
      );

      final monday = await store.watchDay(_monday).first;
      expect(monday.sales.revenue, 9200 + 4600);
      expect(monday.report.expensesTotal, 500);
      final tuesday = await store.watchDay(_tuesday).first;
      expect((tuesday.soldOnCredit, tuesday.stillOwed), (17400, 16700));
      expect(tuesday.received(PaymentMethod.cash), 1000);
      await check(store);
    });
  });

  group('screens', () {
    final today = startOfToday(DateTime.now());
    DateTime daysAgo(int days) => today.subtract(Duration(days: days));

    testWidgets('a History heading has the day\'s total and opens it', (
      tester,
    ) async {
      usePhoneSurface(tester);
      final store = fixtureStore();
      await store.recordPayment(['c1'], 5000);
      await pumpWithStore(tester, const StockHistoryScreen(), store: store);
      await tester.pumpAndSettle();

      final heading = find.text(
        'Today · Sales ₦28,400 · Paid back ₦5,000',
        findRichText: true,
      );
      expect(heading, findsOneWidget);
      await tester.tap(heading);
      await tester.pumpAndSettle();
      expect(find.byType(DayScreen), findsOneWidget);
      expect(find.text('Today'), findsOneWidget);
      expect(find.text('₦23,400'), findsOneWidget); // 18,400 + 5,000 cash
      expect(find.text('Credit paid back'), findsOneWidget);
    });

    testWidgets('shows sold on credit, and moves with the arrows', (
      tester,
    ) async {
      usePhoneSurface(tester, height: 2400);
      final store = fixtureStore();
      await store.recordPayment(['c1'], 5000);
      await pumpWithStore(tester, DayScreen(day: daysAgo(3)), store: store);
      await tester.pumpAndSettle();
      expect(find.text(formatFullDate(daysAgo(3))), findsOneWidget);
      expect(find.text('₦24,400'), findsOneWidget); // 6,000 + 18,400
      expect(find.text('Sold on credit'), findsOneWidget);
      expect(find.text('₦13,400 still owed now'), findsOneWidget);
      expect(find.textContaining('Stock expenses (₦18,000)'), findsOneWidget);

      await tester.tap(find.byTooltip('Next day'));
      await tester.pumpAndSettle();
      expect(find.text('No sales on this day'), findsOneWidget);
      expect(find.text('-₦8,500'), findsOneWidget); // only the delivery cost

      await tester.tap(find.byTooltip('Next day'));
      await tester.pumpAndSettle();
      expect(find.text('Yesterday'), findsOneWidget);
      expect(find.text('Nothing was recorded on this day'), findsOneWidget);

      await tester.tap(find.byTooltip('Next day'));
      await tester.pumpAndSettle();
      expect(find.text('Today'), findsOneWidget);
      final next = tester.widget<IconButton>(
        find.ancestor(
          of: find.byIcon(Icons.chevron_right_rounded),
          matching: find.byType(IconButton),
        ),
      );
      expect(next.onPressed, isNull);

      await tester.tap(find.byTooltip('Previous day'));
      await tester.pumpAndSettle();
      expect(find.text('Yesterday'), findsOneWidget);
    });

    testWidgets('the date picker jumps to a day, and its sales open receipts', (
      tester,
    ) async {
      usePhoneSurface(tester, height: 2400);
      await pumpWithStore(tester, DayScreen(day: today));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Today'));
      await tester.pumpAndSettle();
      final picker = tester.widget<CalendarDatePicker>(
        find.byType(CalendarDatePicker),
      );
      expect(picker.lastDate, calendarDay(DateTime.now()));
      picker.onDateChanged(calendarDay(daysAgo(5)));
      await tester.pumpAndSettle();
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      expect(find.text(formatFullDate(daysAgo(5))), findsOneWidget);

      await tester.tap(find.text('Yam (per tuber)'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('12 × ₦2,500'));
      await tester.pumpAndSettle();
      expect(find.byType(ReceiptScreen), findsOneWidget);
    });

    testWidgets('Home shows the last three days and leads to them all', (
      tester,
    ) async {
      usePhoneSurface(tester, height: 2400);
      await pumpWithStore(tester, const DashboardScreen());
      await tester.pumpAndSettle();
      expect(find.text('Daily history'), findsOneWidget);
      expect(find.byType(DayRow), findsNWidgets(3));
      expect(find.text('Yesterday'), findsOneWidget);
      expect(find.text('No sales'), findsNWidgets(2));
      // Three days ago: palm 18,400 and water 6,000.
      expect(find.text('₦24,400'), findsOneWidget);
      expect(find.textContaining(RegExp(r'^\+₦.* profit$')), findsOneWidget);

      await tester.tap(find.text('See all days'));
      await tester.pumpAndSettle();
      expect(find.byType(AllDaysScreen), findsOneWidget);
      // Only days with something on them, newest first.
      expect(
        tester.widgetList<DayRow>(find.byType(DayRow)).map((row) => row.day),
        [daysAgo(0), daysAgo(3), daysAgo(5), daysAgo(6)],
      );
      await tester.tap(find.byType(DayRow).at(2));
      await tester.pumpAndSettle();
      expect(find.byType(DayScreen), findsOneWidget);
      expect(find.text('Sold on credit'), findsOneWidget);
    });

    testWidgets('Home moves to the new day at midnight while left open', (
      tester,
    ) async {
      usePhoneSurface(tester, height: 2400);
      // Its only sales are from today, so there is no past day to show yet.
      final store = MemoryStore(
        products: fixtureProducts,
        sales: [_sale('s', today.add(const Duration(hours: 9)))],
      );
      var now = today.add(const Duration(hours: 23, minutes: 59));
      await pumpWithStore(
        tester,
        DashboardScreen(clock: () => now),
        store: store,
      );
      await tester.pumpAndSettle();
      expect(find.text('Daily history'), findsNothing);

      now = startOfNextDay(today).add(const Duration(seconds: 1));
      await tester.pump(const Duration(minutes: 1));
      await tester.pumpAndSettle();
      expect(find.text('Yesterday'), findsOneWidget);
      expect(find.text(formatFullDate(now)), findsOneWidget);

      // Asleep past the next midnight: coming back to the app catches up.
      now = now.add(const Duration(days: 1));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(find.text(formatFullDate(now)), findsOneWidget);
    });

    testWidgets('a very large day does not squeeze out its date', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final day = daysAgo(1);
      final totals = buildDayTotals(
        sales: [(key: 'a', soldAt: day, total: 9876543210, profit: 1234567890)],
        credits: const [],
      );
      await pumpWithStore(
        tester,
        Scaffold(
          body: DayRow(day: day, today: today, totals: totals[day]),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final money = tester.getSize(find.byType(MoneyText).first).width;
      expect(money, lessThan(320 / 2));
    });

    testWidgets('Home has no daily history before there is any', (
      tester,
    ) async {
      usePhoneSurface(tester, height: 2400);
      final store = MemoryStore(products: fixtureProducts);
      await pumpWithStore(tester, const DashboardScreen(), store: store);
      await tester.pumpAndSettle();
      expect(find.text('Daily history'), findsNothing);
    });

    testWidgets('Home names the three emptiest products and counts the rest', (
      tester,
    ) async {
      usePhoneSurface(tester, height: 2400);
      final store = MemoryStore(
        products: [
          for (var i = 0; i < 8; i++)
            Product(
              id: 'p$i',
              name: 'Item $i',
              unit: 'packs',
              stock: 8.0 - i,
              buyPrice: 1,
              sellPrice: 2,
            ),
        ],
      );
      await pumpWithStore(tester, const DashboardScreen(), store: store);
      await tester.pumpAndSettle();
      expect(find.textContaining('left'), findsNWidgets(3));
      expect(find.textContaining('Item 7'), findsOneWidget);
      expect(find.text('and 5 more →'), findsOneWidget);
    });

    testWidgets('the back arrow stops where the date picker starts', (
      tester,
    ) async {
      usePhoneSurface(tester);
      await pumpWithStore(tester, DayScreen(day: lagosMoment(2020, 1, 2)));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Previous day'));
      await tester.pumpAndSettle();
      expect(find.text('Wednesday, 1 January 2020'), findsOneWidget);
      await tester.tap(find.byTooltip('Previous day'));
      await tester.pumpAndSettle();
      expect(find.text('Wednesday, 1 January 2020'), findsOneWidget);
    });

    testWidgets('fits a small phone with large text', (tester) async {
      // The real font: the test one draws every letter as a full square, twice
      // the width a trader would see.
      final inter = FontLoader('Inter');
      for (final file in Directory('assets/fonts').listSync().cast<File>()) {
        if (!file.path.contains('Inter-')) continue;
        inter.addFont(
          Future.value(ByteData.sublistView(file.readAsBytesSync())),
        );
      }
      await inter.load();
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = 1.3;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearAllTestValues);
      const longName = Product(
        id: 'p1',
        name: 'Premium Red Palm Oil Extra Large Family Bottle (25 litres)',
        unit: 'bottles',
        stock: 999999,
        buyPrice: 6800,
        sellPrice: 123456,
      );
      final store = MemoryStore(products: [longName]);
      final receipt = await store.recordSale(
        productId: 'p1',
        qty: 10.5,
        method: PaymentMethod.credit,
        fulfilment: Fulfilment.walkIn,
        paidNow: 100000,
        customerName: 'Musa',
      );
      expect(receipt, isNotEmpty);
      await store.recordPayment([
        (await store.watchCredits().first).single.saleId,
      ], 200000);
      for (final screen in [
        DayScreen(day: today),
        const StockHistoryScreen(),
        const AllDaysScreen(),
        const DashboardScreen(),
      ]) {
        await pumpWithStore(tester, screen, store: store);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        await tester.drag(find.byType(ListView), const Offset(0, -900));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }
    });
  });
}
