import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:prosperflow/src/data/data_store.dart';
import 'package:prosperflow/src/data/memory_store.dart';
import 'package:prosperflow/src/data/models.dart';
import 'package:prosperflow/src/screens/credits/credits_screen.dart';
import 'package:prosperflow/src/screens/credits/payment_sheet.dart';
import 'package:prosperflow/src/screens/record_sale/record_sale_screen.dart';

import 'helpers.dart';

final _amount = find.byKey(const Key('payment-amount'));
final _paidNow = find.byKey(const Key('paid-now'));

/// The real debt this was built for.
MemoryStore _underBridge() => MemoryStore(
  credits: [
    Credit(
      saleId: 's',
      customerName: 'under bridge',
      amount: 55000,
      product: 'mangyada 25ltr × 1',
      status: CreditStatus.owed,
      soldAt: DateTime(2026, 12, 14, 10),
    ),
  ],
);

void main() {
  // The real font, or the test one's extra width would decide what fits.
  setUpAll(() async {
    final inter = FontLoader('Inter');
    for (final weight in ['Medium', 'SemiBold', 'Bold', 'ExtraBold', 'Black']) {
      inter.addFont(rootBundle.load('assets/fonts/Inter-$weight.ttf'));
    }
    await inter.load();
  });

  group('record payment', () {
    testWidgets('part of a debt leaves the rest on the card', (tester) async {
      usePhoneSurface(tester);
      final store = await pumpWithStore(
        tester,
        const CreditsScreen(),
        store: _underBridge(),
      );
      await tester.pump();
      await tester.tap(find.text('Record payment'));
      await tester.pumpAndSettle();
      await tester.enterText(_amount, '23000');
      await tester.pump();
      expect(find.text('₦32,000 left to pay'), findsOneWidget);
      await tester.tap(find.text('Save payment'));
      await tester.pumpAndSettle();

      expect(
        find.textContaining('₦23,000 received from under bridge. ₦32,000 left'),
        findsOneWidget,
      );
      expect(find.text('₦32,000'), findsNWidgets(2)); // the total and the card
      expect(find.textContaining('₦23,000 paid of ₦55,000'), findsOneWidget);
      expect((await store.watchCredits().first).single.balance, 32000);
    });

    testWidgets('by transfer is saved as one, and can be corrected', (
      tester,
    ) async {
      usePhoneSurface(tester);
      final store = await pumpWithStore(
        tester,
        const CreditsScreen(),
        store: _underBridge(),
      );
      await tester.pump();
      await tester.tap(find.text('Record payment'));
      await tester.pumpAndSettle();
      await tester.enterText(_amount, '23000');
      await tester.tap(find.text('Transfer'));
      await tester.tap(find.text('Save payment'));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('received from under bridge by Transfer.'),
        findsOneWidget,
      );
      Future<CreditPayment> payment() async =>
          (await store.watchCredits().first).single.payments.single;
      expect((await payment()).method, PaymentMethod.transfer);

      await tester.tap(find.text('under bridge'));
      await tester.pumpAndSettle();
      expect(find.textContaining('₦23,000  Transfer'), findsOneWidget);
      final edit = showEditPayment(
        tester.element(find.textContaining('₦23,000  Transfer')),
        (await store.watchCredits().first).single,
        await payment(),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('POS'));
      await tester.tap(find.text('Save change'));
      await tester.pumpAndSettle();
      await edit;
      final saved = await payment();
      expect((saved.amount, saved.method), (23000, PaymentMethod.pos));
    });

    testWidgets('more than is owed is refused, and so is nothing', (
      tester,
    ) async {
      usePhoneSurface(tester);
      final store = await pumpWithStore(
        tester,
        const CreditsScreen(),
        store: _underBridge(),
      );
      await tester.pump();
      await tester.tap(find.text('Record payment'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save payment'));
      await tester.pumpAndSettle();
      expect(find.text('⚠ Type how much was paid'), findsOneWidget);

      await tester.enterText(_amount, '55001');
      await tester.pump();
      expect(find.text('⚠ Too much. Only ₦55,000 is owed'), findsOneWidget);
      await tester.tap(find.text('Save payment'));
      await tester.pumpAndSettle();
      expect((await store.watchCredits().first).single.payments, isEmpty);

      await tester.tap(find.text('All of it'));
      await tester.pump();
      expect(find.text('Fully paid'), findsOneWidget);
      await tester.tap(find.text('Save payment'));
      await tester.pumpAndSettle();
      expect(find.text('All credits collected!'), findsOneWidget);
    });

    testWidgets('a payment that arrives from another phone meanwhile is '
        'taken into account', (tester) async {
      usePhoneSurface(tester);
      final store = await pumpWithStore(
        tester,
        const CreditsScreen(),
        store: _underBridge(),
      );
      await tester.pump();
      await tester.tap(find.text('Record payment'));
      await tester.pumpAndSettle();
      await tester.enterText(_amount, '40000');
      await store.recordPayment(['s'], 20000);
      await tester.tap(find.text('Save payment'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Only ₦35,000 is left now'), findsOneWidget);
      expect((await store.watchCredits().first).single.balance, 35000);

      await tester.enterText(_amount, '35000');
      await tester.tap(find.text('Save payment'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Fully paid'), findsOneWidget);
    });

    testWidgets('a double tap records one payment', (tester) async {
      usePhoneSurface(tester);
      final store = await pumpWithStore(
        tester,
        const CreditsScreen(),
        store: _underBridge(),
      );
      await tester.pump();
      await tester.tap(find.text('Record payment'));
      await tester.pumpAndSettle();
      await tester.enterText(_amount, '10000');
      await tester.tap(find.text('Save payment'));
      await tester.tap(find.text('Save payment'), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect((await store.watchCredits().first).single.balance, 45000);
    });
  });

  testWidgets('on a small phone with large text and the keyboard up, the '
      'warning and Save stay in view', (tester) async {
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 1.3;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearAllTestValues);
    await pumpWithStore(tester, const CreditsScreen(), store: _underBridge());
    await tester.pump();
    await tester.tap(find.text('Record payment'));
    await tester.pumpAndSettle();
    tester.view.viewInsets = const FakeViewPadding(bottom: 230);
    await tester.enterText(_amount, '60000');
    await tester.pumpAndSettle();
    expect(find.textContaining('Too much').hitTestable(), findsOneWidget);
    expect(find.text('Save payment').hitTestable(), findsOneWidget);
    expect(_amount.hitTestable(), findsOneWidget);
    for (final method in ['Cash', 'Transfer', 'POS']) {
      expect(find.text(method).hitTestable(), findsOneWidget);
    }
  });

  group('paid now', () {
    Future<DataStore> openForm(WidgetTester tester) async {
      usePhoneSurface(tester, height: 1600);
      final store = await pumpWithStore(tester, const RecordSaleScreen());
      await tester.pump();
      return store;
    }

    Finder field(String hint) => find.byWidgetPredicate(
      (w) => w is TextField && w.decoration?.hintText == hint,
    );

    testWidgets('is offered for credit only, and leaves the rest owed', (
      tester,
    ) async {
      final store = await openForm(tester);
      expect(_paidNow, findsNothing);
      await tester.tap(find.text('Credit'));
      await tester.pump();
      expect(find.text('Balance owed'), findsOneWidget);
      expect(find.text('POS'), findsOneWidget); // for the sale only
      await tester.enterText(_paidNow, '4000'); // of ₦9,200
      await tester.pump();
      await tester.tap(find.text('POS').last);
      await tester.pump();
      expect(find.text('₦5,200'), findsOneWidget);
      await tester.enterText(field('Chioma Ojo'), 'Musa');
      await tester.tap(find.text('Record Sale').last);
      await tester.pumpAndSettle();

      final credit = (await store.watchCredits().first).firstWhere(
        (c) => c.customerName == 'Musa',
      );
      expect((credit.paidNow, credit.balance), (4000, 5200));
      expect(credit.paidNowMethod, PaymentMethod.pos);
    });

    testWidgets('the full price or more is refused', (tester) async {
      final store = await openForm(tester);
      final before = (await store.watchCredits().first).length;
      await tester.tap(find.text('Credit'));
      await tester.pump();
      await tester.enterText(field('Chioma Ojo'), 'Musa');
      for (final (typed, says) in [
        ('9200', 'Choose Cash, Transfer or POS'),
        ('9201', 'more than the total, ₦9,200'),
      ]) {
        await tester.enterText(_paidNow, typed);
        await tester.pump();
        expect(find.textContaining(says), findsOneWidget);
        await tester.tap(find.text('Record Sale').last);
        await tester.pumpAndSettle();
      }
      expect(await store.watchCredits().first, hasLength(before));
    });

    testWidgets('is dropped when the sale turns out not to be on credit', (
      tester,
    ) async {
      final store = await openForm(tester);
      final before = (await store.watchCredits().first).length;
      await tester.tap(find.text('Credit'));
      await tester.pump();
      await tester.enterText(_paidNow, '4000');
      await tester.tap(find.text('Cash'));
      await tester.pump();
      await tester.tap(find.text('Record Sale').last);
      await tester.pumpAndSettle();
      expect(await store.watchCredits().first, hasLength(before));
    });
  });
}
