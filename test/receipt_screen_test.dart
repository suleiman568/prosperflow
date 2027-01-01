import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:prosperflow/src/auth/auth_service.dart';
import 'package:prosperflow/src/data/app_scope.dart';
import 'package:prosperflow/src/data/memory_store.dart';
import 'package:prosperflow/src/data/models.dart';
import 'package:prosperflow/src/export/share_export.dart';
import 'package:prosperflow/src/receipts/receipt_view.dart';
import 'package:prosperflow/src/screens/business_profile/business_profile_screen.dart';
import 'package:prosperflow/src/screens/receipt/receipt_screen.dart';
import 'package:prosperflow/src/screens/reports/reports_screen.dart';
import 'package:prosperflow/src/sync/sync_engine.dart';
import 'package:prosperflow/src/telemetry/error_reporter.dart';
import 'package:prosperflow/src/utils/dates.dart';

import 'helpers.dart';

/// Real faces, so goldens show the receipt as it ships rather than boxes.
Future<void> _loadFonts() async {
  Future<ByteData> read(String file) async =>
      ByteData.view(File('assets/fonts/$file').readAsBytesSync().buffer);
  await (FontLoader(
    'FamiljenGrotesk',
  )..addFont(read('FamiljenGrotesk-SemiBold.ttf'))).load();
  final inter = FontLoader('Inter');
  for (final file in [
    'Inter-Regular.ttf',
    'Inter-Medium.ttf',
    'Inter-SemiBold.ttf',
    'Inter-Bold.ttf',
    'Inter-ExtraBold.ttf',
  ]) {
    inter.addFont(read(file));
  }
  await inter.load();
}

final _soldAt = lagosMoment(2026, 12, 21, 14, 5);

ReceiptLine _line(String name, double qty, int price, {int? listPrice}) =>
    ReceiptLine(
      name: name,
      qty: qty,
      unitPrice: price,
      listPrice: listPrice,
      total: (qty * price).round(),
    );

Receipt _receipt(
  List<ReceiptLine> lines, {
  PaymentMethod method = PaymentMethod.cash,
  String? customer,
  int? amountPaid,
  int paidLater = 0,
}) {
  final total = lines.fold(0, (sum, l) => sum + l.total);
  return Receipt(
    id: 'r1',
    number: '7K3F-0042',
    soldAt: _soldAt,
    method: method,
    customerName: customer,
    amountPaid: amountPaid ?? (method == PaymentMethod.credit ? 0 : total),
    paidLater: paidLater,
    paidBy: method == PaymentMethod.credit ? const {} : {method: total},
    lines: lines,
  );
}

final _cash = _receipt([
  _line('Mangyada 75cl', 2, 1600),
  _line('Mangyada 75cl (half)', 0.5, 1600),
  _line('Coke 50cl', 3, 400),
]);

final _discounted = _receipt([
  _line('Mangyada 75cl', 2, 1500, listPrice: 1600),
  _line('Coke 50cl', 3, 400),
], method: PaymentMethod.transfer);

final _credit = _receipt(
  [_line('Palm Oil (25L)', 1, 9200)],
  method: PaymentMethod.credit,
  customer: 'Iya Bisi',
);

final _twentyFive = _receipt([
  for (var i = 1; i <= 25; i++) _line('Item number $i', 1, 100 * i),
], method: PaymentMethod.pos);

Widget _paper(Receipt receipt, {String name = 'Mama Ngozi Drinks'}) =>
    MaterialApp(
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        backgroundColor: const Color(0xFFDDDDDD),
        body: SingleChildScrollView(
          child: Center(
            child: RepaintBoundary(
              child: ReceiptView(
                receipt: receipt,
                businessName: name,
                phone: '0803 412 7781',
              ),
            ),
          ),
        ),
      ),
    );

/// A tiny store with one product, so every receipt starts from a real sale.
MemoryStore _store() => MemoryStore(
  products: const [
    Product(
      id: 'm1',
      name: 'Mangyada 75cl',
      unit: 'bottles',
      stock: 50,
      buyPrice: 1200,
      sellPrice: 1600,
    ),
  ],
);

Future<void> _pumpReceipt(
  WidgetTester tester,
  MemoryStore store, {
  String? receiptId,
  String? saleId,
}) async {
  await tester.pumpWidget(
    AppScope(
      store: store,
      auth: FakeAuthService(signedIn: true),
      sync: NoopSyncEngine(),
      reporter: const NoopErrorReporter(),
      child: MaterialApp(
        home: ReceiptScreen(receiptId: receiptId, saleId: saleId),
        routes: {
          BusinessProfileScreen.route: (_) => const BusinessProfileScreen(),
        },
      ),
    ),
  );
  await tester.pumpAndSettle();
}

/// Lets the real (non-fake-async) image encoder run until the share lands.
Future<void> _waitFor(WidgetTester tester, Future<void> done) async {
  var finished = false;
  unawaited(done.then((_) => finished = true));
  for (var i = 0; i < 100 && !finished; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump();
  }
  expect(finished, isTrue, reason: 'share never completed');
}

void main() {
  setUpAll(_loadFonts);
  tearDown(() => debugExportHandler = null);

  group('the receipt itself', () {
    testWidgets('a plain cash sale: no discount rows, no balance', (
      tester,
    ) async {
      usePhoneSurface(tester);
      await tester.pumpWidget(_paper(_cash));

      expect(find.text('Mama Ngozi Drinks'), findsOneWidget);
      expect(find.text('0803 412 7781'), findsOneWidget);
      expect(find.text('MN'), findsOneWidget); // initials, not our P
      expect(find.text('7K3F-0042'), findsOneWidget);
      expect(find.text('21 December 2026'), findsOneWidget);
      expect(find.text('2:05 PM'), findsOneWidget);
      expect(find.text('0.5'), findsOneWidget);
      expect(find.text('₦800'), findsOneWidget); // half a ₦1,600 bottle
      expect(find.text('₦5,200'), findsNWidgets(2)); // TOTAL + paid
      expect(find.text('Paid · Cash'), findsOneWidget);
      expect(find.text('Subtotal'), findsNothing);
      expect(find.text('Discount'), findsNothing);
      expect(find.text('BALANCE OWED'), findsNothing);
      expect(find.text('Customer'), findsNothing);
      expect(find.text('Thank you for your patronage!'), findsOneWidget);
      expect(find.text('Powered by ProsperFlow'), findsOneWidget);
    });

    testWidgets('a discount shows the normal price, then one Discount line', (
      tester,
    ) async {
      usePhoneSurface(tester);
      await tester.pumpWidget(_paper(_discounted));

      expect(find.text('@ ₦1,600'), findsOneWidget); // normal price shown
      expect(find.text('₦3,200'), findsOneWidget); // 2 × normal
      expect(find.text('Subtotal'), findsOneWidget);
      expect(find.text('₦4,400'), findsOneWidget); // 3,200 + 1,200
      expect(find.text('Discount'), findsOneWidget);
      expect(find.text('-₦200'), findsOneWidget);
      expect(find.text('₦4,200'), findsNWidgets(2)); // TOTAL + paid
      expect(find.text('Paid · Transfer'), findsOneWidget);
    });

    testWidgets('a line sold above its normal price is not a discount', (
      tester,
    ) async {
      usePhoneSurface(tester);
      await tester.pumpWidget(
        _paper(_receipt([_line('Coke 50cl', 2, 500, listPrice: 400)])),
      );

      expect(find.text('@ ₦500'), findsOneWidget);
      expect(find.text('Discount'), findsNothing);
      expect(find.text('Subtotal'), findsNothing);
      expect(find.text('₦1,000'), findsNWidgets(3)); // line, TOTAL, paid
    });

    testWidgets('a credit sale names the customer and boxes what is owed', (
      tester,
    ) async {
      usePhoneSurface(tester);
      await tester.pumpWidget(_paper(_credit));

      expect(find.text('Customer'), findsOneWidget);
      expect(find.text('Iya Bisi'), findsOneWidget);
      expect(find.text('Paid now'), findsOneWidget);
      expect(find.text('Paid since'), findsNothing);
      expect(find.text('₦0'), findsOneWidget);
      expect(find.text('BALANCE OWED'), findsOneWidget);
      expect(find.text('₦9,200'), findsNWidgets(3)); // line, TOTAL, balance
    });

    testWidgets(
      'a part-paid credit sale shows what was paid and what is left',
      (tester) async {
        usePhoneSurface(tester);
        await tester.pumpWidget(
          _paper(
            _receipt(
              [_line('Mangyada 25ltr', 1, 55000)],
              method: PaymentMethod.credit,
              customer: 'Musa',
              amountPaid: 20000,
              paidLater: 3000,
            ),
          ),
        );
        expect(find.text('₦20,000'), findsOneWidget);
        expect(find.text('Paid since'), findsOneWidget);
        expect(find.text('₦3,000'), findsOneWidget);
        expect(find.text('₦32,000'), findsOneWidget);
      },
    );

    testWidgets('ignores the phone text size so the image never reflows', (
      tester,
    ) async {
      usePhoneSurface(tester);
      tester.platformDispatcher.textScaleFactorTestValue = 2.0;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpWidget(_paper(_cash));

      expect(tester.takeException(), isNull);
      expect(tester.getSize(find.byType(ReceiptView)).width, 360);
    });

    for (final (name, receipt) in [
      ('cash', _cash),
      ('discount', _discounted),
      ('credit', _credit),
      ('25_items', _twentyFive),
    ]) {
      testWidgets('golden: $name', (tester) async {
        usePhoneSurface(tester, height: 2000);
        await tester.pumpWidget(_paper(receipt));
        await expectLater(
          find.byType(ReceiptView),
          matchesGoldenFile('goldens/receipt_$name.png'),
        );
      });
    }
  });

  group('the receipt screen', () {
    testWidgets('fits a small 320×568 phone with a very long item name', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final store = MemoryStore(
        products: const [
          Product(
            id: 'long',
            name:
                'Peak Full Cream Milk Powder Refill Sachet 400g Family Pack '
                '(carton of 24)',
            unit: 'cartons',
            stock: 10,
            buyPrice: 40000,
            sellPrice: 48500,
          ),
        ],
      );
      final id = await store.recordSale(
        productId: 'long',
        qty: 2,
        method: PaymentMethod.cash,
        fulfilment: Fulfilment.walkIn,
      );
      await store.saveBusinessProfile(
        name: 'Chukwuemeka & Sons Provisions Ltd, Ariaria',
        phone: '0803 412 7781',
      );

      await _pumpReceipt(tester, store, receiptId: id);

      expect(tester.takeException(), isNull);
      expect(find.textContaining('Peak Full Cream'), findsOneWidget);
      // The full receipt is shown shrunk, never cut: its width fits.
      final paper = tester.getRect(find.byType(ReceiptView));
      expect(paper.width, lessThanOrEqualTo(320));
      // Both actions stay on screen, above the fold.
      for (final label in ['Share receipt', 'Done']) {
        final rect = tester.getRect(find.text(label));
        expect(rect.bottom, lessThanOrEqualTo(568));
      }
    });

    testWidgets('25 items: every line is laid out and the total adds up', (
      tester,
    ) async {
      usePhoneSurface(tester, height: 2000);
      await tester.pumpWidget(_paper(_twentyFive));
      expect(tester.takeException(), isNull);
      expect(find.textContaining('Item number'), findsNWidgets(25));
      // 100 + 200 + … + 2,500
      expect(find.text('₦32,500'), findsNWidgets(2)); // TOTAL + paid
      expect(find.text('Paid · POS'), findsOneWidget);
    });

    testWidgets('Share sends a 1080 px wide PNG named after the receipt', (
      tester,
    ) async {
      usePhoneSurface(tester);
      final store = _store();
      await store.saveBusinessProfile(name: 'Mama Ngozi Drinks');
      final id = await store.recordSale(
        productId: 'm1',
        qty: 0.5,
        method: PaymentMethod.cash,
        fulfilment: Fulfilment.walkIn,
      );
      final shared = Completer<(Uint8List, String, String)>();
      debugExportHandler = (bytes, filename, mime) async =>
          shared.complete((bytes, filename, mime));

      await _pumpReceipt(tester, store, receiptId: id);
      await tester.tap(find.text('Share receipt'));
      await _waitFor(tester, shared.future);

      final (bytes, filename, mime) = await shared.future;
      expect(filename, 'receipt-MEM0-0001.png');
      expect(mime, 'image/png');
      // PNG signature, then the IHDR width as a big-endian int.
      expect(bytes.sublist(0, 8), [137, 80, 78, 71, 13, 10, 26, 10]);
      final width = ByteData.sublistView(bytes, 16, 20).getUint32(0);
      expect(width, 1080);
    });

    testWidgets('Share with no business set up asks for it first', (
      tester,
    ) async {
      usePhoneSurface(tester);
      final store = _store();
      final id = await store.recordSale(
        productId: 'm1',
        qty: 1,
        method: PaymentMethod.cash,
        fulfilment: Fulfilment.walkIn,
      );
      var shares = 0;
      final shared = Completer<void>();
      debugExportHandler = (_, _, _) async {
        shares++;
        shared.complete();
      };

      await _pumpReceipt(tester, store, receiptId: id);
      expect(find.text('Your business name'), findsOneWidget);
      expect(
        find.text('Add your business name so customers know who sold to them'),
        findsOneWidget,
      );

      await tester.tap(find.text('Share receipt'));
      await tester.pumpAndSettle();
      expect(find.byType(BusinessProfileScreen), findsOneWidget);

      // Backing out shares nothing.
      await tester.tap(find.byIcon(Icons.arrow_back));
      await tester.pumpAndSettle();
      expect(find.byType(ReceiptScreen), findsOneWidget);
      expect(shares, 0);

      // Filling it in carries straight on to the share, with the new name.
      await tester.tap(find.text('Share receipt'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, 'Mama Ngozi');
      await tester.tap(find.text('Save'));
      // Not pumpAndSettle: the share button spins until the image is made.
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.byType(BusinessProfileScreen), findsNothing);
      await _waitFor(tester, shared.future);
      expect(shares, 1);
      expect(find.text('Mama Ngozi'), findsOneWidget);
    });

    testWidgets('a receipt not on this phone yet says so', (tester) async {
      usePhoneSurface(tester);
      await _pumpReceipt(tester, _store(), receiptId: 'from-another-phone');
      expect(find.text('This receipt is still coming'), findsOneWidget);
      expect(find.text('Share receipt'), findsNothing);
    });

    testWidgets('a receipt that arrives with the next sync appears by itself', (
      tester,
    ) async {
      usePhoneSurface(tester);
      final store = _LateReceiptStore();
      final id = await store.recordSale(
        productId: 'm1',
        qty: 1,
        method: PaymentMethod.cash,
        fulfilment: Fulfilment.walkIn,
      );
      final sync = _SteppedSync();
      addTearDown(sync.close);
      await tester.pumpWidget(
        AppScope(
          store: store,
          auth: FakeAuthService(signedIn: true),
          sync: sync,
          reporter: const NoopErrorReporter(),
          child: MaterialApp(home: ReceiptScreen(receiptId: id)),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('This receipt is still coming'), findsOneWidget);

      // A sync finishes and brings the receipt down.
      store.arrived = true;
      sync.finish(lagosMoment(2026, 12, 21, 15));
      await tester.pumpAndSettle();
      expect(find.text('This receipt is still coming'), findsNothing);
      expect(find.text('Share receipt'), findsOneWidget);
      expect(find.text('MEM0-0001'), findsOneWidget);
    });

    testWidgets('a payment another phone took shows after the next sync', (
      tester,
    ) async {
      usePhoneSurface(tester);
      final store = fixtureStore();
      final id = await store.recordSale(
        productId: fixtureProducts.first.id,
        qty: 1,
        unitPrice: 9200,
        method: PaymentMethod.credit,
        fulfilment: Fulfilment.walkIn,
        customerName: 'Musa',
      );
      final sync = _SteppedSync();
      addTearDown(sync.close);
      await tester.pumpWidget(
        AppScope(
          store: store,
          auth: FakeAuthService(signedIn: true),
          sync: sync,
          reporter: const NoopErrorReporter(),
          child: MaterialApp(home: ReceiptScreen(receiptId: id)),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Paid since'), findsNothing);

      final credit = (await store.watchCredits().first).firstWhere(
        (c) => c.customerName == 'Musa',
      );
      await store.recordPayment([credit.saleId], 3200);
      sync.finish(lagosMoment(2026, 12, 21, 15));
      await tester.pumpAndSettle();
      expect(find.text('Paid since'), findsOneWidget);
      expect(find.text('₦6,000'), findsOneWidget);
    });

    testWidgets('a sale from before receipts opens with an R- number', (
      tester,
    ) async {
      usePhoneSurface(tester);
      await _pumpReceipt(tester, fixtureStore(), saleId: fixtureSales.first.id);
      expect(find.textContaining('R-'), findsOneWidget);
      expect(find.text('Share receipt'), findsOneWidget);
    });
  });

  testWidgets('tapping a sale in Sales History opens its receipt', (
    tester,
  ) async {
    usePhoneSurface(tester);
    await pumpWithStore(tester, const ReportsScreen());
    await tester.pump();
    await tester.pump();

    await tester.tap(find.text('+₦4,800 profit'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('2 × ₦9,200'));
    await tester.pumpAndSettle();

    expect(find.byType(ReceiptScreen), findsOneWidget);
    expect(find.text('Palm Oil (25L)'), findsOneWidget);
    expect(find.text('₦18,400'), findsWidgets);

    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(find.byType(ReportsScreen), findsOneWidget);
  });
}

/// A store whose receipt has not synced down until [arrived] is set.
class _LateReceiptStore extends MemoryStore {
  _LateReceiptStore()
    : super(
        products: const [
          Product(
            id: 'm1',
            name: 'Mangyada 75cl',
            unit: 'bottles',
            stock: 50,
            buyPrice: 1200,
            sellPrice: 1600,
          ),
        ],
      );

  bool arrived = false;

  @override
  Future<Receipt?> receipt(String receiptId) async =>
      arrived ? super.receipt(receiptId) : null;
}

/// A sync engine whose finished syncs the test announces by hand.
class _SteppedSync extends NoopSyncEngine {
  final _states = StreamController<SyncState>.broadcast();

  @override
  Stream<SyncState> watchState() => _states.stream;

  void finish(DateTime at) => _states.add(
    SyncState(online: true, pendingSales: 0, pendingTotal: 0, lastSyncAt: at),
  );

  void close() => _states.close();
}
