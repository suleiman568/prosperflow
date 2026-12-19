import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:prosperflow/src/data/db/app_database.dart';
import 'package:prosperflow/src/data/drift_store.dart';
import 'package:prosperflow/src/data/models.dart';
import 'package:prosperflow/src/utils/qty.dart';

import 'seed_data.dart';

void main() {
  group('formatQty', () {
    test('whole quantities print without decimals', () {
      expect(formatQty(1), '1');
      expect(formatQty(12.0), '12');
    });
    test('halves and quarters print as typed', () {
      expect(formatQty(0.5), '0.5');
      expect(formatQty(1.25), '1.25');
      expect(formatQty(0.1 + 0.2), '0.3');
    });
  });

  group('parseQty', () {
    test('accepts decimals with a dot or a comma', () {
      expect(parseQty('0.5'), 0.5);
      expect(parseQty('.5'), 0.5);
      expect(parseQty('1,5'), 1.5);
      expect(parseQty(' 2 '), 2);
    });
    test('rejects empty, zero and junk', () {
      expect(parseQty(''), isNull);
      expect(parseQty('0'), isNull);
      expect(parseQty('abc'), isNull);
    });
  });

  test('qtyJson sends whole quantities as ints', () {
    expect(qtyJson(2.0), isA<int>());
    expect(qtyJson(0.5), 0.5);
  });

  group('half-bottle sale in the local store', () {
    late AppDatabase db;
    late DriftStore store;
    setUp(() {
      db = AppDatabase(NativeDatabase.memory());
      store = DriftStore(db);
    });
    tearDown(() => db.close());

    test(
      'charges half the price, takes half off stock, and queues 0.5',
      () async {
        await seedDatabase(db);
        final product = (await store.watchProducts().first).first;

        await store.recordSale(
          productId: product.id,
          qty: 0.5,
          method: PaymentMethod.credit,
          fulfilment: Fulfilment.walkIn,
          customerName: 'Aisha',
        );

        final after = (await store.watchProducts().first).firstWhere(
          (p) => p.id == product.id,
        );
        expect(after.stock, product.stock - 0.5);

        final queued = await (db.select(
          db.outbox,
        )..where((o) => o.entity.equals('sale'))).get();
        final payload =
            jsonDecode(queued.last.payloadJson) as Map<String, dynamic>;
        expect(payload['qty'], 0.5);

        final sale = await (db.select(
          db.sales,
        )..where((s) => s.id.equals(payload['id'] as String))).getSingle();
        expect(sale.qty, 0.5);
        expect(sale.total, (product.sellPrice * 0.5).round());

        final credit = (await store.watchOwedCredits().first).firstWhere(
          (c) => c.customerName == 'Aisha',
        );
        expect(credit.product, endsWith('× 0.5'));
      },
    );

    test('a whole-number sale still queues an int qty', () async {
      await seedDatabase(db);
      final product = (await store.watchProducts().first).first;
      await store.recordSale(
        productId: product.id,
        qty: 2,
        method: PaymentMethod.cash,
        fulfilment: Fulfilment.walkIn,
      );
      final queued = await (db.select(
        db.outbox,
      )..where((o) => o.entity.equals('sale'))).get();
      expect(queued.last.payloadJson, contains('"qty":2,'));
    });
  });
}
