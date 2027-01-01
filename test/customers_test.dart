import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:prosperflow/src/data/customers.dart';
import 'package:prosperflow/src/data/data_store.dart';
import 'package:prosperflow/src/data/memory_store.dart';
import 'package:prosperflow/src/data/models.dart';
import 'package:prosperflow/src/manager/manager_pin.dart';
import 'package:prosperflow/src/screens/credits/credits_screen.dart';
import 'package:prosperflow/src/screens/record_sale/record_sale_screen.dart';

import 'helpers.dart';

Credit _credit(
  String id,
  String name, {
  String? phone,
  int amount = 10000,
  int daysAgo = 1,
  CreditStatus status = CreditStatus.owed,
}) => Credit(
  saleId: id,
  customerName: name,
  customerPhone: phone,
  amount: amount,
  product: 'Goods $id × 1',
  status: status,
  soldAt: DateTime.now().subtract(Duration(days: daysAgo)),
  paidAt: status == CreditStatus.paid ? DateTime.now() : null,
);

List<List<String>> _groups(List<Credit> credits) => [
  for (final c in groupCustomers(credits))
    [for (final d in c.credits) d.saleId],
];

void main() {
  setUpAll(() async {
    final inter = FontLoader('Inter');
    for (final weight in ['Medium', 'SemiBold', 'Bold', 'ExtraBold', 'Black']) {
      inter.addFont(rootBundle.load('assets/fonts/Inter-$weight.ttf'));
    }
    await inter.load();
  });

  group('who is the same customer', () {
    test('the name, whatever the capitals and spaces', () {
      expect(
        _groups([
          _credit('1', 'Hajiya Rabi'),
          _credit('2', 'hajiya  rabi '),
          _credit('3', 'Aisha'),
        ]),
        [
          ['1', '2'],
          ['3'],
        ],
      );
    });

    test('the phone number, however either is written', () {
      expect(
        _groups([
          _credit('1', 'Hajiya Rabi', phone: '0803 412 7781'),
          _credit('2', 'Haj. Rabi', phone: '+234 803 412 7781'),
          _credit('3', 'hajiya rabi'),
        ]),
        [
          ['1', '2', '3'],
        ],
      );
    });

    test('two numbers under one name are two people, and a debt with no '
        'number is not guessed onto either', () {
      expect(
        _groups([
          _credit('1', 'Aisha', phone: '08034127781'),
          _credit('2', 'Aisha', phone: '08099998888'),
          _credit('3', 'Aisha'),
        ]),
        [
          ['1'],
          ['2'],
          ['3'],
        ],
      );
    });

    test('phone numbers read the same however they are typed', () {
      for (final typed in [
        '08034127781',
        '0803-412-7781',
        '+2348034127781',
        '234 0803 412 7781',
        '8034127781',
      ]) {
        expect(normalPhone(typed), '08034127781', reason: typed);
      }
      expect(normalPhone('+227 96 12 34 56'), normalPhone('96123456'));
      for (final not in [null, '', '12345', '1234567890123456']) {
        expect(normalPhone(not), isNull);
      }
    });
  });

  testWidgets('one card per customer, with the total owed; paying goes to the '
      'oldest debt', (tester) async {
    usePhoneSurface(tester);
    final store = await pumpWithStore(
      tester,
      const CreditsScreen(),
      store: MemoryStore(
        credits: [
          _credit('new', 'Hajiya Rabi', amount: 30000),
          _credit('old', 'hajiya rabi', amount: 4500, daysAgo: 9),
        ],
      ),
    );
    await tester.pump();
    expect(find.text('Record payment'), findsOneWidget);
    expect(find.text('2 debts'), findsOneWidget);
    expect(find.text('Owed for 1 week'), findsOneWidget);
    expect(find.text('₦34,500'), findsNWidgets(2)); // the total and the card

    await recordPaymentOnFirst(tester, amount: '10000');
    final left = {
      for (final c in await store.watchCredits().first) c.saleId: c.balance,
    };
    expect(left, {'old': 0, 'new': 24500});
  });

  group('customer screen', () {
    const pin = '4821';

    Future<DataStore> open(WidgetTester tester, List<Credit> credits) async {
      usePhoneSurface(tester);
      final store = MemoryStore(credits: credits);
      await store.saveManagerPinHash(hashManagerPin(pin));
      await store.savePhoneName('Front counter');
      await pumpWithStore(tester, const CreditsScreen(), store: store);
      await tester.pump();
      await tester.tap(find.text(credits.first.customerName));
      await tester.pumpAndSettle();
      return store;
    }

    Future<void> menu(WidgetTester tester, String item) async {
      await tester.tap(find.byTooltip('More').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text(item));
      await tester.pumpAndSettle();
    }

    Future<void> typePin(WidgetTester tester) async {
      await tester.enterText(find.byType(TextField).last, pin);
      await tester.pumpAndSettle();
    }

    testWidgets('shows each payment with its amount and phone, and can pay one '
        'debt on its own', (tester) async {
      final store = await open(tester, [
        _credit('new', 'Rabi', amount: 30000),
        _credit('old', 'Rabi', amount: 4500, daysAgo: 9),
      ]);
      expect(find.text('OWES ON 2 DEBTS'), findsOneWidget);
      expect(find.text('Nothing paid yet.'), findsOneWidget);

      await tester.tap(find.text('Pay this one').first);
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('payment-amount')), '10000');
      await tester.tap(find.text('Save payment'));
      await tester.pumpAndSettle();

      expect(find.text('₦10,000 paid of ₦30,000'), findsOneWidget);
      expect(find.text('Front counter · Goods new × 1'), findsOneWidget);
      final credits = await store.watchCredits().first;
      expect(credits.map((c) => c.balance), [20000, 4500]);
    });

    testWidgets('changing or deleting a payment needs the PIN', (tester) async {
      final store = await open(tester, [_credit('s', 'Rabi')]);
      await store.recordPayment(['s'], 10000);
      await tester.pumpAndSettle();
      expect(find.text('Fully paid. Nothing owed.'), findsOneWidget);
      final pinDialog = find.widgetWithText(AlertDialog, 'Manager PIN');

      await menu(tester, 'Edit');
      expect(pinDialog, findsOneWidget);
      await typePin(tester);
      await tester.enterText(find.byKey(const Key('payment-amount')), '10001');
      await tester.pump();
      expect(find.textContaining('Only ₦10,000 is owed'), findsOneWidget);
      await tester.enterText(find.byKey(const Key('payment-amount')), '1000');
      await tester.tap(find.text('Save change'));
      await tester.pumpAndSettle();
      expect((await store.watchCredits().first).single.balance, 9000);

      await menu(tester, 'Delete');
      await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
      await tester.pumpAndSettle();
      expect((await store.watchCredits().first).single.balance, 10000);
      expect(find.text('Nothing paid yet.'), findsOneWidget);
    });

    testWidgets('a paid customer moves to Paid, history and all', (
      tester,
    ) async {
      usePhoneSurface(tester);
      await pumpWithStore(
        tester,
        const CreditsScreen(),
        store: MemoryStore(
          credits: [
            _credit('1', 'Aisha', status: CreditStatus.paid),
            _credit('2', 'Musa'),
          ],
        ),
      );
      await tester.pump();
      expect(find.text('Aisha'), findsNothing);
      await tester.tap(find.text('Paid'));
      await tester.pumpAndSettle();
      expect(find.text('Musa'), findsNothing);
      await tester.tap(find.text('Aisha'));
      await tester.pumpAndSettle();
      expect(find.text('Phone not recorded · Goods 1 × 1'), findsOneWidget);
    });

    testWidgets('large text on a small phone fits a long name and big sums', (
      tester,
    ) async {
      await open(tester, [
        _credit(
          '1',
          'Alhaji Musa Abdullahi Danladi Provision Store',
          phone: '0803 412 7781',
          amount: 12500000,
        ),
        _credit(
          '2',
          'Alhaji Musa Abdullahi Danladi Provision Store',
          amount: 98765432,
        ),
      ]);
      tester.view.physicalSize = const Size(320, 568);
      tester.platformDispatcher.textScaleFactorTestValue = 1.3;
      addTearDown(tester.platformDispatcher.clearAllTestValues);
      await tester.pumpAndSettle();
      await tester.drag(find.byType(ListView), const Offset(0, -600));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byTooltip('Back').evaluate().isEmpty
            ? find.bySemanticsLabel('Back')
            : find.byTooltip('Back'),
      );
      await tester.pumpAndSettle();
      expect(find.byType(CreditsScreen), findsOneWidget);
    });
  });

  group('typing a customer on a credit sale', () {
    final name = find.byWidgetPredicate(
      (w) => w is TextField && w.decoration?.hintText == 'Chioma Ojo',
    );
    String text(WidgetTester tester, Finder field) =>
        tester.widget<TextField>(field).controller!.text;
    final phone = find.descendant(
      of: find.byKey(const Key('customer-phone')),
      matching: find.byType(TextField),
    );

    Future<DataStore> open(WidgetTester tester) async {
      usePhoneSurface(tester, height: 1700);
      final store = await pumpWithStore(
        tester,
        const RecordSaleScreen(),
        store: MemoryStore(
          products: fixtureProducts,
          credits: [
            _credit('1', 'Hajiya Rabi', phone: '0803 412 7781', amount: 4500),
          ],
        ),
      );
      await tester.pump();
      await tester.tap(find.text('Credit'));
      await tester.pumpAndSettle();
      return store;
    }

    testWidgets('a known one is offered by name or number and fills both in', (
      tester,
    ) async {
      final store = await open(tester);
      for (final (field, typed) in [
        (name, 'rab'),
        (phone, '4127'),
        (phone, '0803'),
        (phone, '+234 803 4'),
        (phone, '2348034127781'),
      ]) {
        await tester.enterText(field, typed);
        await tester.pump();
        expect(find.text('Owes ₦4,500'), findsOneWidget, reason: typed);
      }
      await tester.tap(find.text('Hajiya Rabi'));
      await tester.pump();
      expect(text(tester, name), 'Hajiya Rabi');
      expect(text(tester, phone), '0803 412 7781');
      expect(find.text('Owes ₦4,500'), findsNothing);

      await tester.tap(find.text('Record Sale').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('No, a new credit sale'));
      await tester.pumpAndSettle();
      final customer = groupCustomers(await store.watchCredits().first).single;
      expect((customer.credits.length, customer.owed), (2, 4500 + 9200));
    });

    testWidgets('half a phone number is not saved', (tester) async {
      final store = await open(tester);
      await tester.enterText(name, 'Musa');
      await tester.enterText(phone, '0803');
      await tester.tap(find.text('Record Sale').last);
      await tester.pumpAndSettle();
      expect(find.textContaining('Check the phone number'), findsOneWidget);
      expect(await store.watchCredits().first, hasLength(1));
    });
  });
}
