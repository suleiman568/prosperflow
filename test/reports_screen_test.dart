import 'package:flutter_test/flutter_test.dart';

import 'package:prosperflow/src/data/memory_store.dart';
import 'package:prosperflow/src/data/models.dart';
import 'package:prosperflow/src/screens/reports/reports_screen.dart';

import 'helpers.dart';

void main() {
  testWidgets('single counts read in the singular across the report', (
    tester,
  ) async {
    usePhoneSurface(tester, height: 1700);
    final now = DateTime.now();
    final store = MemoryStore(
      products: fixtureProducts,
      sales: [
        Sale(
          id: 's1',
          productId: palm.id,
          productName: palm.name,
          qty: 1,
          unitPrice: palm.sellPrice,
          unitCost: palm.buyPrice,
          total: palm.sellPrice,
          method: PaymentMethod.cash,
          fulfilment: Fulfilment.walkIn,
          soldAt: now,
        ),
      ],
      expenses: [
        Expense(
          id: 'e1',
          description: 'Delivery Cost',
          amount: 500,
          category: ExpenseCategory.delivery,
          spentOn: now,
        ),
      ],
    );
    await pumpWithStore(tester, const ReportsScreen(), store: store);
    await tester.pump();
    await tester.pump();

    // Not "1 transactions" / "1 items" / "1 sales".
    expect(find.text('1 transaction'), findsOneWidget);
    expect(find.text('1 item'), findsOneWidget);
    expect(find.textContaining('1 sold · 1 sale'), findsOneWidget);
  });

  testWidgets('week report computes profit, totals, and breakdowns', (
    tester,
  ) async {
    usePhoneSurface(tester, height: 1700);
    await pumpWithStore(tester, const ReportsScreen());
    await tester.pump();

    // Sales ₦103,800 − cost of goods ₦66,000 − expenses ₦24,300 (₦42,300
    // without the ₦18,000 stock purchase).
    expect(find.text('NET PROFIT'), findsOneWidget);
    expect(find.text('₦13,500'), findsOneWidget);
    expect(find.text("📈 You're on track! Great week."), findsOneWidget);

    expect(find.text('− ₦66,000'), findsOneWidget);
    expect(find.text('− ₦24,300'), findsOneWidget);
    // In the profit sum, and on the SALES card.
    expect(find.text('₦103,800'), findsNWidgets(2));
    expect(find.text('6 transactions'), findsOneWidget);
    expect(find.text('₦42,300'), findsOneWidget);
    expect(find.text('4 items'), findsOneWidget);

    // Top products by revenue: Yam ₦40,000 (39%), Palm Oil ₦36,800 (35%).
    expect(find.text('39% of sales'), findsOneWidget);
    expect(find.text('35% of sales'), findsOneWidget);

    // Payment breakdown: credit sales still owed count as credit.
    expect(find.text('₦18,400'), findsOneWidget); // cash
    expect(find.text('₦10,000'), findsOneWidget); // transfer
    expect(find.text('₦6,000'), findsOneWidget); // POS
    expect(find.text('₦69,400'), findsOneWidget); // credit
  });

  testWidgets('collected credits count as cash in the breakdown', (
    tester,
  ) async {
    usePhoneSurface(tester, height: 1700);
    final store = fixtureStore();
    await store.markCreditPaid('c1'); // ₦18,400 collected
    await pumpWithStore(tester, const ReportsScreen(), store: store);
    await tester.pump();

    // Cash 18,400 + 18,400; credit 69,400 − 18,400.
    expect(find.text('₦36,800'), findsOneWidget);
    expect(find.text('₦51,000'), findsOneWidget);
  });

  testWidgets('switching period changes the window', (tester) async {
    usePhoneSurface(tester, height: 1700);
    await pumpWithStore(tester, const ReportsScreen());
    await tester.pump();

    await tester.tap(find.text('All'));
    await tester.pump();
    await tester.pump(); // stream delivers the new period's report

    // All-time expenses include the 40-day-old ₦6,400: total ₦48,700.
    expect(find.text('₦48,700'), findsOneWidget);
    expect(find.text('5 items'), findsOneWidget);
    expect(find.text("📈 You're on track! Great run."), findsOneWidget);
  });
}
