import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:prosperflow/src/screens/receipt/receipt_screen.dart';

import 'package:prosperflow/src/auth/auth_service.dart';
import 'package:prosperflow/src/data/app_scope.dart';
import 'package:prosperflow/src/data/memory_store.dart';
import 'package:prosperflow/src/data/models.dart';
import 'package:prosperflow/src/sync/sync_engine.dart';
import 'package:prosperflow/src/screens/dashboard/dashboard_screen.dart';
import 'package:prosperflow/src/screens/record_sale/record_sale_screen.dart';
import 'package:prosperflow/src/widgets/primary_button.dart';
import 'package:prosperflow/src/telemetry/error_reporter.dart';

import 'helpers.dart';

/// What the qty field shows.
String typedQty(WidgetTester tester) =>
    tester.widget<TextField>(find.byType(TextField).first).controller!.text;

void main() {
  testWidgets('total recomputes live from the qty stepper', (tester) async {
    usePhoneSurface(tester);
    await pumpWithStore(tester, const RecordSaleScreen());
    await tester.pump();

    // Palm Oil (25L) at ₦9,200, qty 1.
    expect(find.text('₦9,200'), findsNWidgets(2)); // price/unit + total

    await tester.tap(find.byIcon(Icons.add));
    await tester.pump();
    expect(find.text('₦18,400'), findsOneWidget);

    // Stepping down from 1 lands on a half bottle, and stops there.
    await tester.tap(find.byIcon(Icons.remove));
    await tester.pump();
    await tester.tap(find.byIcon(Icons.remove));
    await tester.pump();
    expect(typedQty(tester), '0.5');
    expect(find.text('₦4,600'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.remove));
    await tester.pump();
    expect(typedQty(tester), '0.5');
  });

  testWidgets('qty can be typed, including halves', (tester) async {
    usePhoneSurface(tester);
    await pumpWithStore(tester, const RecordSaleScreen());
    await tester.pump();

    await tester.enterText(find.byType(TextField).first, '0.5');
    await tester.pump();
    expect(find.text('₦4,600'), findsOneWidget);

    await tester.enterText(find.byType(TextField).first, '3');
    await tester.pump();
    expect(find.text('₦27,600'), findsOneWidget);

    // More than the stock on hand is flagged rather than silently capped.
    await tester.enterText(find.byType(TextField).first, '99999');
    await tester.pump();
    expect(find.textContaining('in stock'), findsWidgets);
    expect(find.textContaining('⚠ Only'), findsOneWidget);
  });

  testWidgets(
    'credit payment shows the customer-name warning and blocks save',
    (tester) async {
      usePhoneSurface(tester);
      await pumpWithStore(tester, const RecordSaleScreen());
      await tester.pump();

      expect(
        find.text('⚠ Customer name is required for credit sales'),
        findsNothing,
      );

      await tester.tap(find.text('Credit'));
      await tester.pump();
      expect(
        find.text('⚠ Customer name is required for credit sales'),
        findsOneWidget,
      );

      await tester.tap(find.byType(PrimaryButton));
      await tester.pump();
      expect(find.byType(RecordSaleScreen), findsOneWidget);
      expect(find.byType(SnackBar), findsOneWidget);
    },
  );

  testWidgets('delivery toggle reveals the location field', (tester) async {
    usePhoneSurface(tester);
    await pumpWithStore(tester, const RecordSaleScreen());
    await tester.pump();

    expect(find.text('DELIVERY LOCATION'), findsNothing);
    await tester.tap(find.text('Delivery'));
    await tester.pump();
    expect(find.text('DELIVERY LOCATION'), findsOneWidget);
  });

  testWidgets('product picker changes product and stock label', (tester) async {
    usePhoneSurface(tester);
    await pumpWithStore(tester, const RecordSaleScreen());
    await tester.pump();

    await tester.tap(find.text('Palm Oil (25L)'));
    await tester.pumpAndSettle();
    expect(find.text('Choose product'), findsOneWidget);

    await tester.tap(find.text('Yam (per tuber)'));
    await tester.pumpAndSettle();
    expect(find.text('Yam (per tuber)'), findsOneWidget);
    expect(find.text('28 in stock'), findsOneWidget);
    expect(find.text('₦2,500'), findsNWidgets(2));
  });

  testWidgets('product picker scrolls and searches a long product list', (
    tester,
  ) async {
    // A real phone height: 20 products cannot all fit, so the last one must
    // be reachable by scrolling or by search (it used to be cut off).
    usePhoneSurface(tester, height: 800);
    final store = MemoryStore(
      products: [
        for (var i = 1; i <= 20; i++)
          Product(
            id: '00000000-0000-4000-8000-0000000001${i.toString().padLeft(2, '0')}',
            name: 'Item $i',
            unit: 'cartons',
            stock: i.toDouble(),
            buyPrice: 100,
            sellPrice: 150,
          ),
      ],
    );
    await pumpWithStore(tester, const RecordSaleScreen(), store: store);
    await tester.pump();

    await tester.tap(find.text('Item 1'));
    await tester.pumpAndSettle();
    expect(find.text('Choose product'), findsOneWidget);
    expect(tester.takeException(), isNull); // no overflow

    await tester.scrollUntilVisible(
      find.text('Item 20'),
      200,
      scrollable: find.byType(Scrollable).last,
    );
    expect(find.text('20 cartons in stock'), findsOneWidget);

    await tester.enterText(find.byType(TextField).last, 'item 19');
    await tester.pump();
    expect(find.text('Item 19'), findsOneWidget);
    expect(find.text('Item 2'), findsNothing);

    await tester.tap(find.text('Item 19'));
    await tester.pumpAndSettle();
    expect(find.text('Choose product'), findsNothing);
    expect(find.text('19 in stock'), findsOneWidget);
  });

  testWidgets('saving a sale writes to the store and decrements stock', (
    tester,
  ) async {
    usePhoneSurface(tester);
    final store = fixtureStore();
    await tester.pumpWidget(
      AppScope(
        store: store,
        auth: FakeAuthService(signedIn: true),
        sync: NoopSyncEngine(),
        reporter: const NoopErrorReporter(),
        child: MaterialApp(
          home: const RecordSaleScreen(),
          routes: {'/dashboard': (_) => const DashboardScreen()},
        ),
      ),
    );
    await tester.pump();

    await tester.tap(find.byIcon(Icons.add)); // qty 2
    await tester.pump();
    await tester.tap(find.byType(PrimaryButton));
    await tester.pumpAndSettle();

    // The receipt opens in place of the form; Done returns to the dashboard
    // (Record Sale was the first screen here, so there is nothing to pop to).
    expect(find.byType(ReceiptScreen), findsOneWidget);
    expect(find.text('Share receipt'), findsOneWidget);
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(find.text('Welcome back, Prosper 👋'), findsOneWidget);

    final products = await store.watchProducts().first;
    expect(products.firstWhere((p) => p.id == 'p1').stock, 40); // 42 − 2

    final today = await store.watchTodayStats().first;
    expect(today.total, 28400 + 2 * 9200);
    expect(today.count, 3);
  });
}
