import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:prosperflow/src/data/data_store.dart';
import 'package:prosperflow/src/data/memory_store.dart';
import 'package:prosperflow/src/data/models.dart';
import 'package:prosperflow/src/export/csv_export.dart';
import 'package:prosperflow/src/screens/reports/reports_screen.dart';

import 'helpers.dart';

/// Net profit is what is left after paying for the goods sold, not just after
/// expenses.
void main() {
  Sale sale(
    String id, {
    double qty = 1,
    int price = 1600,
    int? cost = 1500,
    PaymentMethod method = PaymentMethod.cash,
  }) => Sale(
    id: id,
    productId: palm.id,
    productName: palm.name,
    qty: qty,
    unitPrice: price,
    unitCost: cost,
    total: (qty * price).round(),
    method: method,
    fulfilment: Fulfilment.walkIn,
    customerName: method == PaymentMethod.credit ? 'Isah' : null,
    soldAt: DateTime.now(),
  );

  Expense expense(int amount, [ExpenseCategory? category]) => Expense(
    id: 'e$amount',
    description: 'Expense',
    amount: amount,
    category: category ?? ExpenseCategory.transport,
    spentOn: DateTime.now(),
  );

  ReportData report(List<Sale> sales, [List<Expense> expenses = const []]) =>
      buildReport(
        sales: sales,
        expenses: expenses,
        credits: const [],
        since: null,
      );

  test('a bottle bought at 1,500 and sold at 1,600 makes 100', () {
    final r = report([sale('a')]);
    expect(r.salesTotal, 1600);
    expect(r.goodsCost, 1500);
    expect(r.profit, 100);
  });

  test('expenses come off after the cost of goods, and can make a loss', () {
    expect(report([sale('a', qty: 10)], [expense(400)]).profit, 600);
    expect(report([sale('a')], [expense(500)]).profit, -400);
    expect(report([], [expense(500)]).profit, -500);
    expect(report([]).profit, 0);
  });

  test('stock bought is not taken off a second time', () {
    final r = report(
      [sale('a', qty: 10)],
      [expense(36000, ExpenseCategory.stock), expense(400)],
    );
    expect(r.expensesTotal, 36400);
    expect(r.stockExpensesTotal, 36000);
    expect(r.profit, 600);
  });

  test('sales with no buying cost are left out, not counted as profit', () {
    final r = report([sale('a'), sale('old', price: 60000, cost: null)]);
    expect(r.salesTotal, 61600);
    expect(r.costedSalesTotal, 1600);
    expect(r.missingCostCount, 1);
    expect(r.profit, 100);

    expect(report([sale('old', cost: null)], [expense(500)]).profit, isNull);
  });

  test('half bottles and unpaid credit count, to the naira', () {
    final sales = [
      sale('half', qty: 0.5, price: 1601, cost: 1500),
      sale('credit', qty: 3, method: PaymentMethod.credit),
    ];
    final r = report(sales);
    expect(r.profit, sales.fold<int>(0, (sum, s) => sum + s.profit!));
    expect(r.costedSalesTotal - r.goodsCost, r.profit);
  });

  testWidgets('the card shows the sum, and what it leaves out', (tester) async {
    usePhoneSurface(tester, height: 1700);
    final store = MemoryStore(
      products: fixtureProducts,
      sales: [sale('a', qty: 10), sale('old', price: 60000, cost: null)],
      expenses: [expense(36000, ExpenseCategory.stock), expense(400)],
    );
    await pumpWithStore(tester, const ReportsScreen(), store: store);
    await tester.pump();

    expect(find.text('₦600*'), findsOneWidget);
    expect(find.text('Sales with a buying cost'), findsOneWidget);
    expect(find.text('− ₦15,000'), findsOneWidget);
    expect(find.text('Expenses, without Stock'), findsOneWidget);
    expect(find.text('− ₦400'), findsOneWidget);
    expect(
      find.text('* profit leaves out 1 sale with no buying cost saved'),
      findsOneWidget,
    );
    expect(find.textContaining('Stock expenses (₦36,000)'), findsOneWidget);

    final csv = buildReportCsv(await store.exportBundle(ReportPeriod.week));
    expect(csv, contains('Cost of goods sold (₦),15000'));
    expect(
      csv,
      contains('"Net profit (₦, sales − cost of goods − other expenses)",600'),
    );
  });

  testWidgets('a small phone with large text fits the whole sum', (
    tester,
  ) async {
    // The real font: the test one is far wider and would overflow anywhere.
    await tester.runAsync(() async {
      final inter = FontLoader('Inter');
      for (final weight in ['Medium', 'SemiBold', 'Bold', 'Black']) {
        final bytes = File('assets/fonts/Inter-$weight.ttf').readAsBytesSync();
        inter.addFont(Future.value(ByteData.sublistView(bytes)));
      }
      await inter.load();
    });
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 1.3;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await pumpWithStore(
      tester,
      const ReportsScreen(),
      store: MemoryStore(
        products: fixtureProducts,
        sales: [
          sale('a', qty: 9999, price: 60000, cost: 58000),
          sale('old', cost: null),
        ],
        expenses: [expense(400), expense(9000000, ExpenseCategory.stock)],
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('₦19,997,600*'), findsOneWidget);
  });
}
