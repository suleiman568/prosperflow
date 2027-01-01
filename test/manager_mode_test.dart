import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:prosperflow/src/data/memory_store.dart';
import 'package:prosperflow/src/data/models.dart';
import 'package:prosperflow/src/manager/manager_lock.dart';
import 'package:prosperflow/src/manager/manager_pin.dart';
import 'package:prosperflow/src/widgets/filled_input.dart';
import 'package:prosperflow/src/widgets/sale_menu.dart';
import 'package:prosperflow/src/screens/credits/credits_screen.dart';
import 'package:prosperflow/src/screens/expenses/expenses_screen.dart';
import 'package:prosperflow/src/screens/manager/manager_screen.dart';
import 'package:prosperflow/src/screens/products/products_screen.dart';
import 'package:prosperflow/src/screens/receipt/receipt_screen.dart';
import 'package:prosperflow/src/screens/reports/reports_screen.dart';
import 'package:prosperflow/src/screens/stock_history/stock_history_screen.dart';

import 'helpers.dart';
import 'telemetry_test.dart' show RecordingErrorReporter;

/// A phone that has not reached the server since manager mode was installed.
class _UncheckedStore extends MemoryStore {
  _UncheckedStore() : super(products: fixtureProducts);

  @override
  Future<bool> managerPinKnown() async => false;
}

void main() {
  const pin = '4821';
  final pinHash = hashManagerPin(pin);

  Future<MemoryStore> pump(
    WidgetTester tester,
    Widget screen, {
    bool withPin = true,
    MemoryStore? using,
  }) async {
    usePhoneSurface(tester);
    final store = using ?? fixtureStore();
    if (withPin) await store.saveManagerPinHash(pinHash);
    await pumpWithStore(tester, screen, store: store);
    await tester.pumpAndSettle();
    return store;
  }

  Future<void> typePin(WidgetTester tester, String digits) async {
    await tester.enterText(find.byType(TextField).last, digits);
    await tester.pumpAndSettle();
  }

  Future<void> chooseFromFirstCard(WidgetTester tester, String item) async {
    await tester.tap(find.byTooltip('More').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text(item));
    await tester.pumpAndSettle();
  }

  Future<double> palmStock(MemoryStore store) async =>
      (await store.watchProducts().first).first.stock;

  final pinDialog = find.widgetWithText(AlertDialog, 'Manager PIN');

  group('Products', () {
    testWidgets('reducing stock asks for the PIN, then a reason', (
      tester,
    ) async {
      final store = await pump(tester, const ProductsScreen());
      await chooseFromFirstCard(tester, 'Reduce stock');
      expect(pinDialog, findsOneWidget);

      await typePin(tester, '1111');
      expect(find.text('Wrong PIN'), findsOneWidget);
      await typePin(tester, pin);
      expect(find.text('Manager unlocked'), findsOneWidget);

      await tester.enterText(find.byType(TextField), '1.5');
      final save = find.widgetWithText(FilledButton, 'Reduce stock');
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(find.text('⚠ Choose a reason'), findsOneWidget);
      expect(await palmStock(store), 42);

      await tester.tap(find.text('Damaged or broken'));
      await tester.pump();
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(await palmStock(store), 40.5);
      expect(find.textContaining('stock is now 40.5'), findsOneWidget);
    });

    testWidgets('taking out more than there is says how many there are', (
      tester,
    ) async {
      final store = await pump(tester, const ProductsScreen(), withPin: false);
      await chooseFromFirstCard(tester, 'Reduce stock');
      await tester.enterText(find.byType(TextField), '43');
      await tester.tap(find.text('Lost or stolen'));
      await tester.tap(find.widgetWithText(FilledButton, 'Reduce stock'));
      await tester.pumpAndSettle();
      expect(find.text('⚠ Only 42 in stock'), findsOneWidget);
      expect(await palmStock(store), 42);
    });

    testWidgets('staff can add stock and rename without the PIN', (
      tester,
    ) async {
      final store = await pump(tester, const ProductsScreen());
      await chooseFromFirstCard(tester, 'Add stock');
      expect(pinDialog, findsNothing);
      await tester.enterText(find.byType(TextField), '5');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(await palmStock(store), 47);

      await chooseFromFirstCard(tester, 'Edit');
      await tester.enterText(find.byType(TextField).first, 'Palm Oil');
      await tester.tap(find.text('Save Changes'));
      await tester.pumpAndSettle();
      expect(pinDialog, findsNothing);
      expect((await store.watchProducts().first).first.name, 'Palm Oil');
    });

    testWidgets('a price change needs the PIN, and Cancel keeps the sheet', (
      tester,
    ) async {
      final store = await pump(tester, const ProductsScreen());
      await chooseFromFirstCard(tester, 'Edit');
      await tester.enterText(find.byType(TextField).at(3), '9500');
      await tester.tap(find.text('Save Changes'));
      await tester.pumpAndSettle();
      expect(pinDialog, findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect((await store.watchProducts().first).first.sellPrice, 9200);
      expect(find.text('9,500'), findsOneWidget);

      await tester.tap(find.text('Save Changes'));
      await tester.pumpAndSettle();
      await typePin(tester, pin);
      expect((await store.watchProducts().first).first.sellPrice, 9500);
      expect(find.text('Edit Product'), findsNothing);
    });

    testWidgets('every way to delete a product needs the PIN', (tester) async {
      final store = await pump(tester, const ProductsScreen());
      await chooseFromFirstCard(tester, 'Delete');
      expect(pinDialog, findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();

      await tester.longPress(find.text('Palm Oil (25L)'));
      await tester.pumpAndSettle();
      expect(pinDialog, findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();

      await tester.drag(find.text('Palm Oil (25L)'), const Offset(-380, 0));
      await tester.pumpAndSettle();
      expect(pinDialog, findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(await store.watchProducts().first, hasLength(4));
    });

    testWidgets(
      'a phone that never asked the server does not assume "no PIN"',
      (tester) async {
        await pump(
          tester,
          const ProductsScreen(),
          withPin: false,
          using: _UncheckedStore(),
        );
        await chooseFromFirstCard(tester, 'Reduce stock');
        expect(find.textContaining('Connect to the internet'), findsOneWidget);
        expect(find.widgetWithText(FilledButton, 'Reduce stock'), findsNothing);
      },
    );

    testWidgets('a confirmation left open past the lock asks again', (
      tester,
    ) async {
      final store = await pump(tester, const ProductsScreen());
      await chooseFromFirstCard(tester, 'Delete');
      await typePin(tester, pin);
      await tester.pump(ManagerLock.unlockedFor);
      await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
      await tester.pumpAndSettle();
      expect(pinDialog, findsOneWidget);
      expect(await store.watchProducts().first, hasLength(4));
      await typePin(tester, pin);
      expect(await store.watchProducts().first, hasLength(3));
    });

    testWidgets('a name question left open past the lock asks again', (
      tester,
    ) async {
      final store = await pump(tester, const ProductsScreen());
      await chooseFromFirstCard(tester, 'Delete');
      await typePin(tester, pin);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();

      await chooseFromFirstCard(tester, 'Edit');
      await tester.enterText(
        find.byType(TextField).first,
        'Vegetable Oil (20L)',
      );
      await tester.enterText(find.byType(TextField).at(3), '9500');
      await tester.tap(find.text('Save Changes'));
      await tester.pumpAndSettle();
      await tester.pump(ManagerLock.unlockedFor);
      await tester.tap(find.text('Save anyway'));
      await tester.pumpAndSettle();
      expect(pinDialog, findsOneWidget);
      expect((await store.watchProducts().first).first.sellPrice, 9200);
      await typePin(tester, pin);
      expect((await store.watchProducts().first).first.sellPrice, 9500);
    });

    testWidgets(
      'renaming keeps a price that changed while the sheet was open',
      (tester) async {
        final store = await pump(tester, const ProductsScreen());
        await chooseFromFirstCard(tester, 'Edit');
        await store.updateProduct(
          id: 'p1',
          name: 'Palm Oil (25L)',
          unit: 'bottles',
          buyPrice: null,
          sellPrice: 9900,
          lowStockThreshold: 10,
        );
        await tester.enterText(find.byType(TextField).first, 'Palm Oil');
        await tester.tap(find.text('Save Changes'));
        await tester.pumpAndSettle();
        final saved = (await store.watchProducts().first).first;
        expect((saved.name, saved.sellPrice), ('Palm Oil', 9900));
      },
    );

    testWidgets('locks itself after 3 minutes, and by hand', (tester) async {
      await pump(tester, const ProductsScreen());
      await chooseFromFirstCard(tester, 'Delete');
      await typePin(tester, pin);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.text('Manager unlocked'), findsOneWidget);

      await tester.pump(ManagerLock.unlockedFor);
      await tester.pumpAndSettle();
      expect(find.text('Manager unlocked'), findsNothing);

      await chooseFromFirstCard(tester, 'Delete');
      await typePin(tester, pin);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Lock now'));
      await tester.pumpAndSettle();
      await chooseFromFirstCard(tester, 'Delete');
      expect(pinDialog, findsOneWidget);
    });

    testWidgets('five wrong PINs start a wait that the right one cannot skip', (
      tester,
    ) async {
      await pump(tester, const ProductsScreen());
      await chooseFromFirstCard(tester, 'Reduce stock');
      for (var i = 0; i < 5; i++) {
        await typePin(tester, '000$i');
      }
      expect(find.textContaining('Try again in 1 minute'), findsOneWidget);
      await typePin(tester, pin);
      expect(pinDialog, findsOneWidget);
      expect(find.text('Manager unlocked'), findsNothing);
    });
  });

  testWidgets('deleting an expense needs the PIN; adding one does not', (
    tester,
  ) async {
    final store = await pump(tester, const ExpensesScreen());
    final before = (await store.watchExpenses().first).length;
    await chooseFromFirstCard(tester, 'Delete');
    expect(pinDialog, findsOneWidget);
    await typePin(tester, pin);
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await tester.pumpAndSettle();
    expect(await store.watchExpenses().first, hasLength(before - 1));
    expect(
      (await store.watchMoneyHistory(limit: 9).first).single.kind,
      MoneyEventKind.expenseDeleted,
    );
  });

  testWidgets('recording a payment needs no PIN and shows in the history', (
    tester,
  ) async {
    final store = await pump(tester, const CreditsScreen());
    await store.savePhoneName('Front counter');
    await recordPaymentOnFirst(tester);
    expect(pinDialog, findsNothing);

    await pumpWithStore(
      tester,
      const StockHistoryScreen(key: Key('fresh')),
      store: store,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Money'));
    await tester.pumpAndSettle();
    expect(find.text('Chioma Ojo'), findsOneWidget);
    expect(find.text('+₦18,400'), findsOneWidget);
    expect(find.textContaining('Front counter'), findsOneWidget);
    expect(find.text('Bottled Water (500ml)'), findsNothing);
  });

  testWidgets('naming the phone needs the PIN', (tester) async {
    final store = await pump(tester, const ManagerScreen());
    await tester.tap(find.text('Rename'));
    await tester.pumpAndSettle();
    await typePin(tester, pin);
    await tester.enterText(find.byType(TextField), 'Back store');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(await store.phoneName(), 'Back store');
    expect(find.text('Back store'), findsOneWidget);
  });

  group('Sales', () {
    Future<void> openSaleMenu(WidgetTester tester, String item) async {
      await tester.tap(find.byTooltip('Receipt, edit or delete').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text(item));
      await tester.pumpAndSettle();
    }

    testWidgets('a credit sale can have what was paid when sold corrected, but '
        'not come to less than was paid', (tester) async {
      final store = await pump(tester, const ReportsScreen());
      await store.recordSale(
        productId: 'p1',
        qty: 1,
        method: PaymentMethod.credit,
        fulfilment: Fulfilment.walkIn,
        paidNow: 2000,
        customerName: 'Musa',
      );
      Future<Credit> credit() async => (await store.watchCredits().first)
          .firstWhere((c) => c.customerName == 'Musa');
      await store.recordPayment([(await credit()).saleId], 3000);
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('Palm Oil (25L)').last,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(find.text('Palm Oil (25L)').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Palm Oil (25L)').last);
      await tester.pumpAndSettle();
      final id = (await credit()).saleId;
      final menu = find.byWidgetPredicate(
        (w) => w is SaleMenu && w.saleId == id,
      );
      await tester.ensureVisible(menu);
      await tester.tap(menu);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Edit sale'));
      await tester.pumpAndSettle();
      await typePin(tester, pin);
      final paidNow = find.byKey(const Key('edit-sale-paid-now'));
      expect(tester.widget<FilledInput>(paidNow).controller!.text, '2,000');

      await tester.enterText(paidNow, '1000');
      await tester.enterText(find.byKey(const Key('edit-sale-price')), '3500');
      await tester.tap(find.text('Save Changes'));
      await tester.pumpAndSettle();
      expect(find.textContaining('already paid ₦4,000'), findsOneWidget);

      await tester.enterText(find.byKey(const Key('edit-sale-price')), '9000');
      await tester.tap(find.text('Save Changes'));
      await tester.pumpAndSettle();
      expect(
        ((await credit()).paidNow, (await credit()).balance),
        (1000, 5000),
      );
    });

    testWidgets(
      'a sale put back on credit does not take up the phone number of '
      'whoever had it before',
      (tester) async {
        final store = await pump(tester, const ReportsScreen());
        await store.recordSale(
          productId: 'p1',
          qty: 1,
          method: PaymentMethod.credit,
          fulfilment: Fulfilment.walkIn,
          customerName: 'Musa',
          customerPhone: '0803 412 7781',
        );
        final id = (await store.watchCredits().first)
            .firstWhere((c) => c.customerName == 'Musa')
            .saleId;
        await store.updateSale(
          saleId: id,
          qty: 1,
          unitPrice: 9200,
          method: PaymentMethod.cash,
        );
        await tester.pumpAndSettle();
        final product = find.text('Palm Oil (25L)').last;
        await tester.scrollUntilVisible(
          product,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.ensureVisible(product);
        await tester.pumpAndSettle();
        await tester.tap(product);
        await tester.pumpAndSettle();
        final menu = find.byWidgetPredicate(
          (w) => w is SaleMenu && w.saleId == id,
        );
        await tester.ensureVisible(menu);
        await tester.tap(menu);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Edit sale'));
        await tester.pumpAndSettle();
        await typePin(tester, pin);
        await tester.tap(find.text('Credit').last);
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const Key('edit-sale-customer')),
          'Aisha',
        );
        await tester.tap(find.text('Save Changes'));
        await tester.pumpAndSettle();
        final credit = (await store.watchCredits().first).firstWhere(
          (c) => c.saleId == id,
        );
        expect((credit.customerName, credit.customerPhone), ('Aisha', null));
      },
    );

    testWidgets('editing from Reports corrects the sale', (tester) async {
      final store = await pump(tester, const ReportsScreen());
      await tester.scrollUntilVisible(
        find.text('Palm Oil (25L)').last,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.text('Palm Oil (25L)').last);
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byTooltip('Receipt, edit or delete').first,
      );
      await openSaleMenu(tester, 'Edit sale');
      await typePin(tester, pin);

      // Tapping the box selects it, so what's typed replaces the old number.
      await tester.tap(find.byKey(const Key('edit-sale-qty')));
      await tester.pump();
      final qty = tester
          .widget<TextField>(
            find.descendant(
              of: find.byKey(const Key('edit-sale-qty')),
              matching: find.byType(TextField),
            ),
          )
          .controller!;
      expect(qty.selection.textInside(qty.text), qty.text);

      await tester.enterText(find.byKey(const Key('edit-sale-qty')), '1.5');
      await tester.tap(find.text('Credit').last);
      await tester.pumpAndSettle();
      expect(find.text('Total: ₦13,800'), findsOneWidget);
      await tester.tap(find.text('Save Changes'));
      await tester.pumpAndSettle();
      expect(find.textContaining("Type the customer's name"), findsOneWidget);
      await tester.enterText(
        find.byKey(const Key('edit-sale-customer')),
        'Bola',
      );
      await tester.tap(find.text('Save Changes'));
      await tester.pumpAndSettle();

      final sale = (await store.sale('s1'))!;
      expect((sale.qty, sale.total), (1.5, 13800));
      expect(
        (await store.watchOwedCredits().first).map((c) => c.customerName),
        contains('Bola'),
      );
    });

    testWidgets('staff can open a receipt from the history without the PIN', (
      tester,
    ) async {
      await pump(tester, const StockHistoryScreen());
      expect(find.byIcon(Icons.receipt_long_outlined), findsWidgets);
      await openSaleMenu(tester, 'View receipt');

      expect(pinDialog, findsNothing);
      expect(find.byType(ReceiptScreen), findsOneWidget);
      expect(find.text('Share receipt'), findsOneWidget);
    });

    testWidgets('a history sale says who bought and for how much', (
      tester,
    ) async {
      final store = fixtureStore();
      final id = await store.recordSale(
        productId: 'p1',
        qty: 0.5,
        method: PaymentMethod.credit,
        fulfilment: Fulfilment.walkIn,
        customerName: 'Musa Ibrahim',
      );
      expect((await store.receipt(id))!.total, 4600);
      await pump(tester, const StockHistoryScreen(), using: store);
      expect(find.text('₦4,600 · Musa Ibrahim'), findsOneWidget);

      // Deleted, the amount moves to the row that says so, and only there.
      final sale = (await store.watchStockHistory(limit: 50).first).firstWhere(
        (e) => e.customerName == 'Musa Ibrahim',
      );
      await store.deleteSale(sale.saleId!);
      await tester.pumpAndSettle();
      expect(find.text('₦4,600 · Musa Ibrahim'), findsOneWidget);
      expect(find.text('Musa Ibrahim'), findsOneWidget);
    });

    testWidgets('a correction to 10 or more is asked about first', (
      tester,
    ) async {
      final store = await pump(tester, const ReportsScreen());
      await tester.scrollUntilVisible(
        find.text('Palm Oil (25L)').last,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.text('Palm Oil (25L)').last);
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byTooltip('Receipt, edit or delete').first,
      );
      await openSaleMenu(tester, 'Edit sale');
      await typePin(tester, pin);
      final before = (await store.sale('s1'))!;

      await tester.enterText(find.byKey(const Key('edit-sale-qty')), '10.5');
      await tester.tap(find.text('Save Changes'));
      await tester.pumpAndSettle();
      expect(find.text('Sell 10.5 Palm Oil (25L)?'), findsOneWidget);
      await tester.tap(find.text('Go back'));
      await tester.pumpAndSettle();
      expect((await store.sale('s1'))!.qty, before.qty);

      await tester.tap(find.text('Save Changes'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Yes, save'));
      await tester.pumpAndSettle();
      expect((await store.sale('s1'))!.qty, 10.5);
    });

    testWidgets('stock history reaches an old sale and shows its deletion', (
      tester,
    ) async {
      final store = await pump(tester, const StockHistoryScreen());
      expect(
        find.textContaining('Today · Sales', findRichText: true),
        findsOneWidget,
      );
      expect(find.text('Bottled Water (500ml)'), findsOneWidget);
      await tester.tap(find.byTooltip('Receipt, edit or delete').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete sale'));
      await tester.pumpAndSettle();
      await typePin(tester, pin);
      await tester.tap(find.text('Delete'));
      await tester.pumpAndSettle();

      expect(await store.sale('c3'), isNull);
      expect(find.textContaining('Sale deleted, stock put back'), findsOne);
      expect(tester.takeException(), isNull);
    });
  });

  group('Manager PIN screen', () {
    testWidgets('sets a PIN once both entries match', (tester) async {
      final store = await pump(tester, const ManagerScreen(), withPin: false);
      expect(find.text('PIN is off'), findsOneWidget);
      await tester.tap(find.text('Set a PIN'));
      await tester.pumpAndSettle();
      await typePin(tester, pin);
      await typePin(tester, '9999');
      expect(find.textContaining("didn't match"), findsOneWidget);
      await typePin(tester, pin);
      await typePin(tester, pin);
      expect(find.text('PIN is on'), findsOneWidget);
      final saved = (await store.watchManagerPinHash().first)!;
      expect(checkManagerPin(pin, saved), isTrue);
    });

    testWidgets('turning it off needs the PIN', (tester) async {
      final store = await pump(tester, const ManagerScreen());
      await tester.tap(find.text('Turn off PIN'));
      await tester.pumpAndSettle();
      await typePin(tester, pin);
      await tester.tap(find.text('Turn off'));
      await tester.pumpAndSettle();
      expect(await store.watchManagerPinHash().first, isNull);
    });

    testWidgets('turning it off asks again once the lock has closed', (
      tester,
    ) async {
      final store = await pump(tester, const ManagerScreen());
      await tester.tap(find.text('Turn off PIN'));
      await tester.pumpAndSettle();
      await typePin(tester, pin);
      await tester.pump(ManagerLock.unlockedFor);
      await tester.tap(find.text('Turn off'));
      await tester.pumpAndSettle();
      expect(pinDialog, findsOneWidget);
      expect(await store.watchManagerPinHash().first, pinHash);
    });

    testWidgets('a forgotten PIN is replaced with the account password', (
      tester,
    ) async {
      final store = await pump(tester, const ManagerScreen());
      await tester.tap(find.text('Forgot PIN?'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'nope');
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      expect(find.text('Wrong password'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'password');
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      await typePin(tester, '7070');
      await typePin(tester, '7070');
      final saved = (await store.watchManagerPinHash().first)!;
      expect(checkManagerPin('7070', saved), isTrue);
    });
  });

  group('Crash reports', () {
    testWidgets('a test report needs the PIN', (tester) async {
      usePhoneSurface(tester);
      final reporter = RecordingErrorReporter();
      final store = fixtureStore();
      await store.saveManagerPinHash(pinHash);
      await pumpWithStore(
        tester,
        const ManagerScreen(),
        store: store,
        reporter: reporter,
      );
      await tester.pumpAndSettle();
      expect(find.text('Crash reports are on'), findsOneWidget);

      await tester.tap(find.text('Send test report'));
      await tester.pumpAndSettle();
      expect(pinDialog, findsOneWidget);
      expect(reporter.issues, isEmpty);

      await typePin(tester, pin);
      expect(reporter.issues.single.kind, 'test_report');
      expect(find.textContaining('Test report on its way'), findsOneWidget);
    });

    testWidgets('a build without the key says they are off', (tester) async {
      await pump(tester, const ManagerScreen());
      expect(find.text('Crash reports are off'), findsOneWidget);
      expect(find.text('Send test report'), findsNothing);
    });
  });

  testWidgets('fits a small phone with large text', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 1.3;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearAllTestValues);
    final store = fixtureStore();
    await store.saveManagerPinHash(pinHash);
    await store.reduceStock(
      productId: 'p1',
      quantity: 0.5,
      reason: StockReduction.correction,
    );
    await store.recordSale(
      productId: 'p1',
      qty: 10.5,
      method: PaymentMethod.credit,
      fulfilment: Fulfilment.walkIn,
      customerName: 'Alhaji Muhammadu Sani Abubakar Provision Stores',
    );
    for (final screen in const [ManagerScreen(), StockHistoryScreen()]) {
      await pumpWithStore(
        tester,
        screen,
        store: store,
        reporter: RecordingErrorReporter(),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      if (screen is ManagerScreen) {
        await tester.scrollUntilVisible(find.text('Send test report'), 200);
        expect(tester.takeException(), isNull);
      }
    }
    // Which sale is on top depends on the time of day the test runs.
    await tester.ensureVisible(find.byTooltip('Receipt, edit or delete').first);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Receipt, edit or delete').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit sale'));
    await tester.pumpAndSettle();
    await typePin(tester, pin);
    expect(find.text('Save Changes'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
