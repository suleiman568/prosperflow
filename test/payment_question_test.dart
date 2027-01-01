import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:prosperflow/src/data/customers.dart';
import 'package:prosperflow/src/data/memory_store.dart';
import 'package:prosperflow/src/data/models.dart';
import 'package:prosperflow/src/screens/credits/credits_screen.dart';
import 'package:prosperflow/src/screens/receipt/receipt_screen.dart';
import 'package:prosperflow/src/screens/record_sale/record_sale_screen.dart';

import 'helpers.dart';

Credit _debt(String id, String name, {String? phone}) => Credit(
  saleId: id,
  customerName: name,
  customerPhone: phone,
  amount: 5000,
  product: 'Yam (per tuber) × 2',
  status: CreditStatus.owed,
  soldAt: DateTime.now().subtract(const Duration(days: 2)),
);

class _SlowCredits extends MemoryStore {
  _SlowCredits() : super(products: fixtureProducts);

  @override
  Stream<List<Credit>> watchCredits() =>
      Stream.fromFuture(Completer<List<Credit>>().future);
}

/// Can't read what is left once a payment is saved.
class _UnreadableBalance extends MemoryStore {
  _UnreadableBalance()
    : super(products: fixtureProducts, credits: fixtureCredits);

  @override
  Stream<List<Credit>> watchOwedCredits() =>
      Stream.error(Exception('read failed'));
}

/// What a sale would have changed: stock, sales, and what is owed.
Future<(double, int, int)> _figures(MemoryStore store) async => (
  (await store.watchProducts().first).firstWhere((p) => p.id == palm.id).stock,
  (await store.watchTodayStats().first).count,
  (await store.watchOwedCredits().first).fold<int>(0, (s, c) => s + c.balance),
);

void main() {
  const question = 'Is this a payment?';

  Future<void> sayPayment(WidgetTester tester) async {
    await tester.tap(find.text('Yes, a payment'));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
  }

  /// Record Sale opened from another screen, as it always is.
  Future<MemoryStore> open(
    WidgetTester tester, {
    String customer = 'chioma  OJO',
    bool credit = false,
    Future<void> Function()? fill,
    MemoryStore? using,
  }) async {
    usePhoneSurface(tester);
    final store = using ?? fixtureStore();
    await pumpWithStore(
      tester,
      Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(builder: (_) => const RecordSaleScreen()),
            ),
            child: const Text('Open'),
          ),
        ),
      ),
      store: store,
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    if (credit) {
      await tester.tap(find.text('Credit'));
      await tester.pumpAndSettle();
    }
    await tester.enterText(
      find.byWidgetPredicate(
        (w) => w is TextField && w.decoration?.hintText == 'Chioma Ojo',
      ),
      customer,
    );
    await tester.pumpAndSettle();
    await fill?.call();
    await tester.ensureVisible(find.text('Record Sale').last);
    await tester.tap(find.text('Record Sale').last);
    await tester.pumpAndSettle();
    return store;
  }

  for (final credit in [true, false]) {
    final kind = credit ? 'credit' : 'cash';

    testWidgets('a $kind sale: a payment pays the debt and saves no sale', (
      tester,
    ) async {
      final store = fixtureStore();
      final (stock, sales, owed) = await _figures(store);
      await open(tester, credit: credit, using: store);
      expect(find.text(question), findsOneWidget);
      expect(find.textContaining('already owes ₦18,400'), findsOneWidget);

      await sayPayment(tester);
      await tester.enterText(find.byKey(const Key('payment-amount')), '8000');
      await tester.pump();
      await tester.tap(find.text('Save payment'));
      await tester.pumpAndSettle();

      expect(await _figures(store), (stock, sales, owed - 8000));
      expect(find.byType(RecordSaleScreen), findsNothing);
    });

    testWidgets('a $kind sale: new goods are saved as a sale', (tester) async {
      final store = fixtureStore();
      final (stock, sales, owed) = await _figures(store);
      await open(tester, credit: credit, using: store);
      await tester.tap(
        find.text(credit ? 'No, a new credit sale' : 'No, a new sale'),
      );
      await tester.pumpAndSettle();
      expect(find.byType(ReceiptScreen), findsOneWidget);
      expect(await _figures(store), (
        stock - 1,
        sales + 1,
        owed + (credit ? palm.sellPrice : 0),
      ));
    });
  }

  testWidgets('closing the question or the payment saves nothing', (
    tester,
  ) async {
    final store = fixtureStore();
    final before = await _figures(store);
    await open(tester, using: store);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(find.text(question), findsNothing);
    expect(await _figures(store), before);

    await tester.tap(find.text('Record Sale').last);
    await tester.pumpAndSettle();
    await sayPayment(tester);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(await _figures(store), before);
    // Still there, as typed.
    expect(find.text('chioma  OJO'), findsOneWidget);
  });

  testWidgets('the method chosen goes along to the payment', (tester) async {
    final store = fixtureStore();
    await open(
      tester,
      using: store,
      fill: () async => tester.tap(find.text('Transfer')),
    );
    await sayPayment(tester);
    await tester.enterText(find.byKey(const Key('payment-amount')), '8000');
    await tester.pump();
    await tester.tap(find.text('Save payment'));
    await tester.pumpAndSettle();
    final paid = (await store.watchCredits().first)
        .expand((c) => c.payments)
        .single;
    expect((paid.amount, paid.method), (8000, PaymentMethod.transfer));
    expect(find.textContaining('No sale was saved'), findsOneWidget);
  });

  testWidgets('Paid now above the price is a payment too, amount kept', (
    tester,
  ) async {
    await open(
      tester,
      credit: true,
      fill: () async {
        await tester.enterText(find.byKey(const Key('paid-now')), '12000');
        await tester.pumpAndSettle();
      },
    );
    expect(find.text(question), findsOneWidget);
    await sayPayment(tester);
    final amount = tester.widget<TextField>(
      find.descendant(
        of: find.byKey(const Key('payment-amount')),
        matching: find.byType(TextField),
      ),
    );
    expect(amount.controller!.text, '12,000');
  });

  testWidgets('a double tap on Yes leaves the payment open', (tester) async {
    await open(tester);
    final yes = tester.getCenter(find.text('Yes, a payment'));
    await tester.tapAt(yes);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tapAt(yes);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('payment-amount')), findsOneWidget);
  });

  testWidgets('closing the question right after Yes keeps the sale form', (
    tester,
  ) async {
    await open(tester);
    await tester.tap(find.text('Yes, a payment'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tapAt(const Offset(5, 5));
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pumpAndSettle();
    expect(find.text(question), findsNothing);
    expect(find.text('chioma  OJO'), findsOneWidget);
  });

  testWidgets('a payment arriving from another phone is counted', (
    tester,
  ) async {
    final store = fixtureStore();
    await open(tester, using: store);
    await store.recordPayment(['c1'], 8400);
    await tester.pump();
    await sayPayment(tester);
    expect(
      find.descendant(
        of: find.byType(BottomSheet),
        matching: find.text('₦10,000'),
      ),
      findsOneWidget,
    );
  });

  testWidgets('a slow look at the debts never loses the sale', (tester) async {
    final store = _SlowCredits();
    await open(tester, using: store);
    expect(find.byType(ReceiptScreen), findsOneWidget);
    expect((await store.watchTodayStats().first).count, 1);
  });

  testWidgets('a saved payment closes the sale though the balance is unread', (
    tester,
  ) async {
    final store = _UnreadableBalance();
    await open(tester, using: store);
    await sayPayment(tester);
    await tester.tap(find.text('All of it'));
    await tester.pump();
    await tester.tap(find.text('Save payment'));
    await tester.pumpAndSettle();
    expect(find.byType(RecordSaleScreen), findsNothing);
    expect(
      find.text('✅ ₦18,400 received from Chioma Ojo. No sale was saved'),
      findsOneWidget,
    );
  });

  testWidgets('nobody is asked who owes nothing', (tester) async {
    await open(tester, customer: 'New Person');
    expect(find.text(question), findsNothing);
    expect(find.byType(ReceiptScreen), findsOneWidget);
  });

  testWidgets('two with one name: staff choose on Credits', (tester) async {
    final store = MemoryStore(
      products: fixtureProducts,
      credits: [
        _debt('a', 'Musa Bello', phone: '08034127781'),
        _debt('b', 'Musa Bello', phone: '08060000000'),
      ],
    );
    await open(tester, customer: 'Musa Bello', using: store);
    expect(find.textContaining('2 customers who owe you'), findsOneWidget);
    await sayPayment(tester);
    expect(find.byType(CreditsScreen), findsOneWidget);
    expect((await _figures(store)).$2, 0);
  });

  test('who could be the one typed', () {
    final customers = groupCustomers([
      _debt('a', 'Musa Bello', phone: '08034127781'),
      _debt('b', 'Hauwa'),
    ]);
    List<String> typed(String name, [String phone = '']) => [
      for (final c in owingCustomers(customers, name: name, phone: phone))
        c.name,
    ];
    expect(typed(' musa  bello'), ['Musa Bello']);
    expect(typed('Malam Musa', '+234 803 412 7781'), ['Musa Bello']);
    // Somebody else with the same name.
    expect(typed('Musa Bello', '08060000000'), isEmpty);
    expect(typed('Hauwa', '08060000000'), ['Hauwa']);
    expect(typed('Musa'), isEmpty);
    expect(typed(''), isEmpty);
  });
}
