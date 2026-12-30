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
  testWidgets('quick quantities fill the box and put the keyboard away', (
    tester,
  ) async {
    usePhoneSurface(tester);
    await pumpWithStore(tester, const RecordSaleScreen());
    await tester.pump();

    for (final (label, typed, total) in [
      ('2', '2', '₦18,400'),
      ('3', '3', '₦27,600'),
      ('½', '0.5', '₦4,600'),
    ]) {
      await tester.tap(find.byType(TextField).first);
      await tester.pump(const Duration(seconds: 1));
      expect(tester.testTextInput.isVisible, isTrue);
      await tester.tap(find.text(label));
      await tester.pump();
      expect(typedQty(tester), typed);
      expect(find.text(total), findsOneWidget);
      expect(tester.testTextInput.isVisible, isFalse);
    }
  });

  testWidgets('a quick quantity above the stock left cannot be picked', (
    tester,
  ) async {
    usePhoneSurface(tester);
    await pumpWithStore(
      tester,
      const RecordSaleScreen(),
      store: MemoryStore(
        products: const [
          Product(
            id: 'p1',
            name: 'Mangyada 75cl',
            unit: 'bottles',
            stock: 1.5,
            buyPrice: 1500,
            sellPrice: 1600,
          ),
        ],
      ),
    );
    await tester.pump();
    await tester.tap(find.text('2'));
    await tester.pump();
    expect(typedQty(tester), '1');
    await tester.tap(find.text('½'));
    await tester.pump();
    expect(typedQty(tester), '0.5');
  });

  group('a quantity of 10 or more', () {
    Future<MemoryStore> sell(
      WidgetTester tester,
      String qty, {
      double stock = 17,
    }) async {
      usePhoneSurface(tester);
      final store = MemoryStore(
        products: [
          Product(
            id: 'p1',
            name: 'Mangyada 75cl',
            unit: 'bottles',
            stock: stock,
            buyPrice: 1500,
            sellPrice: 1600,
          ),
        ],
      );
      await pumpWithStore(tester, const RecordSaleScreen(), store: store);
      await tester.pump();
      await tester.enterText(find.byType(TextField).first, qty);
      await tester.pump();
      await tester.tap(find.byType(PrimaryButton));
      await tester.pumpAndSettle();
      return store;
    }

    Future<double> stockOf(MemoryStore store) async =>
        (await store.watchProducts().first).single.stock;

    testWidgets('is asked about, and Go back saves nothing', (tester) async {
      final store = await sell(tester, '10.5');
      expect(find.text('Sell 10.5 Mangyada 75cl?'), findsOneWidget);
      expect(find.textContaining('₦16,800. Is the'), findsOneWidget);

      await tester.tap(find.text('Go back'));
      await tester.pumpAndSettle();
      expect(await stockOf(store), 17);
      expect(find.byType(RecordSaleScreen), findsOneWidget);
      expect(typedQty(tester), '10.5');

      // The button still works once the slip is corrected.
      await tester.enterText(find.byType(TextField).first, '0.5');
      await tester.pump();
      await tester.tap(find.byType(PrimaryButton));
      await tester.pumpAndSettle();
      expect(await stockOf(store), 16.5);
      expect(find.byType(ReceiptScreen), findsOneWidget);
    });

    testWidgets('is saved once after Yes, sell', (tester) async {
      final store = await sell(tester, '10');
      await tester.tap(find.text('Yes, sell'));
      await tester.pumpAndSettle();
      expect(await stockOf(store), 7);
      expect((await store.watchTodayStats().first).total, 16000);
    });

    testWidgets('is refused if the stock drops while it is asked about', (
      tester,
    ) async {
      final store = await sell(tester, '10');
      // Another phone's sale arrives.
      await store.recordSale(
        productId: 'p1',
        qty: 10,
        method: PaymentMethod.cash,
        fulfilment: Fulfilment.walkIn,
      );
      await tester.tap(find.text('Yes, sell'));
      await tester.pumpAndSettle();
      expect(await stockOf(store), 7);
      expect((await store.watchTodayStats().first).count, 1);
      expect(find.text('⚠ Only 7 Mangyada 75cl in stock'), findsOneWidget);
      expect(find.byType(RecordSaleScreen), findsOneWidget);
    });

    testWidgets('is saved at the total shown, even if the price changes', (
      tester,
    ) async {
      final store = await sell(tester, '10');
      await store.updateProduct(
        id: 'p1',
        name: 'Mangyada 75cl',
        unit: 'bottles',
        buyPrice: 1500,
        sellPrice: 1700,
        lowStockThreshold: 5,
      );
      await tester.tap(find.text('Yes, sell'));
      await tester.pumpAndSettle();
      expect((await store.watchTodayStats().first).total, 16000);
    });

    testWidgets('is not asked about just below 10', (tester) async {
      final store = await sell(tester, '9.99');
      expect(find.text('Yes, sell'), findsNothing);
      expect(await stockOf(store), 7.01);
    });

    testWidgets('above the stock is refused, not asked about', (tester) async {
      final store = await sell(tester, '17.5');
      expect(find.text('Yes, sell'), findsNothing);
      expect(find.byType(SnackBar), findsOneWidget);
      expect(await stockOf(store), 17);
    });
  });

  testWidgets('tapping the qty box selects it, so typing replaces the 1', (
    tester,
  ) async {
    usePhoneSurface(tester);
    await pumpWithStore(tester, const RecordSaleScreen());
    await tester.pump();

    final box = find.byType(TextField).first;
    for (final corner in [tester.getTopLeft(box), tester.getBottomRight(box)]) {
      // Anywhere in the box, not only on the digit.
      await tester.tapAt(Offset.lerp(corner, tester.getCenter(box), 0.2)!);
      await tester.pump(const Duration(seconds: 1));
      final qty = tester.widget<TextField>(box).controller!;
      expect(qty.selection.textInside(qty.text), '1');
      expect(tester.testTextInput.isVisible, isTrue);
    }
  });

  testWidgets('a half typed one key at a time reaches the total', (
    tester,
  ) async {
    usePhoneSurface(tester);
    await pumpWithStore(tester, const RecordSaleScreen());
    await tester.pump();

    for (final (keys, shown) in [
      ('0.5', ['0', '0.', '0.5']),
      ('0,5', ['0', '0,', '0,5']),
      ('.5', ['.', '.5']),
    ]) {
      await tester.tap(find.byType(TextField).first);
      await tester.pump(const Duration(seconds: 1));
      // As a phone keyboard does: each key lands at the cursor, over whatever
      // is selected.
      for (final (index, key) in keys.split('').indexed) {
        final qty = tester
            .widget<TextField>(find.byType(TextField).first)
            .controller!;
        final at = qty.selection;
        tester.testTextInput.updateEditingValue(
          TextEditingValue(
            text: qty.text.replaceRange(at.start, at.end, key),
            selection: TextSelection.collapsed(offset: at.start + 1),
          ),
        );
        await tester.pump();
        expect(typedQty(tester), shown[index]);
      }
      expect(find.text('₦4,600'), findsOneWidget);
    }
  });

  testWidgets('an empty qty says so, looks empty and is not saved', (
    tester,
  ) async {
    usePhoneSurface(tester);
    await pumpWithStore(tester, const RecordSaleScreen());
    await tester.pump();
    expect(find.byIcon(Icons.add), findsNothing);
    expect(find.byIcon(Icons.remove), findsNothing);
    expect(find.text('⚠ Type how many, like 1 or 0.5'), findsNothing);

    await tester.enterText(find.byType(TextField).first, '');
    await tester.pump();
    // No grey example number that could be taken for a typed one.
    expect(find.text('0.5'), findsNothing);
    expect(find.text('⚠ Type how many, like 1 or 0.5'), findsOneWidget);

    await tester.tap(find.byType(PrimaryButton));
    await tester.pump();
    expect(find.text('⚠ Enter a quantity, like 1 or 0.5'), findsOneWidget);
    expect(find.byType(RecordSaleScreen), findsOneWidget);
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

  testWidgets('a credit sale without a customer name is not saved', (
    tester,
  ) async {
    usePhoneSurface(tester);
    await pumpWithStore(tester, const RecordSaleScreen());
    await tester.pump();

    expect(
      find.text('⚠ Customer name is required for credit sales'),
      findsNothing,
    );

    await tester.tap(find.text('Credit'));
    await tester.pump();
    expect(find.text('CUSTOMER NAME'), findsOneWidget);

    await tester.tap(find.byType(PrimaryButton));
    await tester.pump();
    expect(
      find.text('⚠ Customer name is required for credit sales'),
      findsOneWidget,
    );
    expect(find.byType(RecordSaleScreen), findsOneWidget);
    expect(find.byType(SnackBar), findsOneWidget);
  });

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

  group('product picker with many products on a small phone', () {
    // 35 products on a 360x640 screen (a small Android phone): nowhere near
    // all fit, so the sheet must scroll, say there is more, and search.
    Future<void> openPicker(WidgetTester tester) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final store = MemoryStore(
        products: [
          for (var i = 1; i <= 35; i++)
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
    }

    Finder list() => find
        .descendant(
          of: find.byType(BottomSheet),
          matching: find.byType(Scrollable),
        )
        .last;

    testWidgets('shows the count, a scrollbar and a "more" hint', (
      tester,
    ) async {
      await openPicker(tester);
      expect(find.text('35 products'), findsOneWidget);
      expect(find.text('More products'), findsOneWidget);
      final bar = tester.widget<Scrollbar>(
        find.descendant(
          of: find.byType(BottomSheet),
          matching: find.byType(Scrollbar),
        ),
      );
      expect(bar.thumbVisibility, isTrue);
      expect(find.text('Item 35'), findsNothing); // off-screen at first
    });

    testWidgets('scrolls to the last product and the hint goes away', (
      tester,
    ) async {
      await openPicker(tester);
      await tester.scrollUntilVisible(
        find.text('Item 35'),
        300,
        scrollable: list(),
      );
      await tester.pumpAndSettle();
      expect(find.text('35 cartons in stock'), findsOneWidget);
      expect(find.text('More products'), findsNothing);

      await tester.tap(find.text('Item 35'));
      await tester.pumpAndSettle();
      expect(find.text('Choose product'), findsNothing);
      expect(find.text('35 in stock'), findsOneWidget);
    });

    testWidgets('tapping the hint scrolls the list down', (tester) async {
      await openPicker(tester);
      final before = tester.state<ScrollableState>(list()).position.pixels;
      await tester.tap(find.text('More products'));
      await tester.pumpAndSettle();
      final after = tester.state<ScrollableState>(list()).position.pixels;
      expect(after, greaterThan(before));
    });

    testWidgets('search narrows the list and picks from it', (tester) async {
      await openPicker(tester);
      await tester.enterText(
        find.descendant(
          of: find.byType(BottomSheet),
          matching: find.byType(TextField),
        ),
        'item 3',
      );
      await tester.pumpAndSettle();
      // Item 3 and Item 30-35.
      expect(find.text('7 of 35'), findsOneWidget);
      expect(find.text('Item 2'), findsNothing);

      await tester.enterText(
        find.descendant(
          of: find.byType(BottomSheet),
          matching: find.byType(TextField),
        ),
        'zzz',
      );
      await tester.pumpAndSettle();
      expect(find.text('No product matches "zzz"'), findsOneWidget);

      await tester.enterText(
        find.descendant(
          of: find.byType(BottomSheet),
          matching: find.byType(TextField),
        ),
        'item 34',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Item 34'));
      await tester.pumpAndSettle();
      expect(find.text('34 in stock'), findsOneWidget);
    });
  });

  testWidgets('short product list has no search box or "more" hint', (
    tester,
  ) async {
    usePhoneSurface(tester);
    await pumpWithStore(tester, const RecordSaleScreen());
    await tester.pump();
    await tester.tap(find.text('Palm Oil (25L)'));
    await tester.pumpAndSettle();
    expect(find.text('4 products'), findsOneWidget);
    expect(find.text('Search products'), findsNothing);
    expect(find.text('More products'), findsNothing);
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

    await tester.enterText(find.byType(TextField).first, '2'); // qty 2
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
