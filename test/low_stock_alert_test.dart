import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:prosperflow/src/data/db/app_database.dart';
import 'package:prosperflow/src/data/drift_store.dart';
import 'package:prosperflow/src/data/memory_store.dart';
import 'package:prosperflow/src/data/models.dart';
import 'package:prosperflow/src/screens/products/products_screen.dart';
import 'package:prosperflow/src/widgets/primary_button.dart';

import 'helpers.dart';
import 'pull_test.dart' show Device, FakeServer;
import 'seed_data.dart';

/// New products start with a low-stock alert of 3. Products that already
/// exist keep whatever alert they have stored — nothing rewrites them.
void main() {
  test('the default is 3', () {
    expect(Product.defaultLowStockAlert, 3);
  });

  group('DriftStore', () {
    late AppDatabase db;
    late DriftStore store;

    setUp(() async {
      db = AppDatabase(NativeDatabase.memory());
      store = DriftStore(db);
      await seedDatabase(db);
      await store.bindToTrader('trader-a');
    });

    tearDown(() => db.close());

    test('a new product starts at 3, and the push carries it', () async {
      await store.addProduct(
        name: 'Rice (50kg)',
        unit: 'bags',
        stock: 12,
        buyPrice: 60000,
        sellPrice: 68000,
      );

      final rice = (await store.watchProducts().first).firstWhere(
        (p) => p.name == 'Rice (50kg)',
      );
      expect(rice.lowStockThreshold, 3);

      // Sent explicitly: the server's column default is 10, and the pull
      // after the push would bring that back over the 3.
      final create = (await db.select(db.outbox).get()).singleWhere(
        (o) => o.entity == 'product' && o.op == 'create',
      );
      expect((jsonDecode(create.payloadJson) as Map)['low_stock_threshold'], 3);
    });

    test('products that already exist keep their stored alert', () async {
      // One row exactly as an older version wrote it, leaning on the column
      // default rather than naming the alert.
      await db.customStatement(
        'INSERT INTO products (id, name, unit, stock, buy_price, sell_price, '
        "updated_at) VALUES ('old', 'Old Stock', 'cartons', 4, 100, 150, 0)",
      );
      final before = {
        for (final p in await store.watchProducts().first)
          p.id: p.lowStockThreshold,
      };
      expect(before['old'], 10);
      expect(before.values.toSet(), {10}, reason: 'seeded at the old default');

      await store.addProduct(
        name: 'Rice (50kg)',
        unit: 'bags',
        stock: 12,
        buyPrice: 60000,
        sellPrice: 68000,
      );

      final after = await store.watchProducts().first;
      for (final p in after) {
        expect(
          p.lowStockThreshold,
          before[p.id] ?? 3,
          reason: '${p.name} keeps what it had; only the new one is 3',
        );
      }
      expect(after.length, before.length + 1);
    });
  });

  test('MemoryStore matches: new at 3, existing untouched', () async {
    final store = fixtureStore();
    await store.addProduct(
      name: 'Rice (50kg)',
      unit: 'bags',
      stock: 12,
      buyPrice: 60000,
      sellPrice: 68000,
    );
    final products = await store.watchProducts().first;
    expect(
      products.firstWhere((p) => p.name == 'Rice (50kg)').lowStockThreshold,
      3,
    );
    for (final p in fixtureProducts) {
      expect(
        products.firstWhere((x) => x.id == p.id).lowStockThreshold,
        p.lowStockThreshold,
      );
    }
  });

  test(
    'the 3 survives a sync round trip, on this phone and the next',
    () async {
      final server = FakeServer();
      final phone = Device(server);
      addTearDown(phone.dispose);
      await phone.claimed;
      await phone.store.addProduct(
        name: 'Rice (50kg)',
        unit: 'bags',
        stock: 12,
        buyPrice: 60000,
        sellPrice: 68000,
      );

      await phone.sync(); // push, then pull it straight back
      await phone.sync();
      expect((await phone.products()).single.lowStockThreshold, 3);

      final second = Device(server);
      addTearDown(second.dispose);
      await second.sync();
      expect((await second.products()).single.lowStockThreshold, 3);
    },
  );

  group('Products UI', () {
    Future<void> openEdit(WidgetTester tester) async {
      await tester.tap(find.byIcon(Icons.more_vert).first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Edit'));
      await tester.pumpAndSettle();
    }

    Finder sheetFields() => find.descendant(
      of: find.byType(BottomSheet),
      matching: find.byType(TextField),
    );

    testWidgets('Edit shows current stock as text, not a field', (
      tester,
    ) async {
      usePhoneSurface(tester);
      await pumpWithStore(tester, const ProductsScreen());
      await tester.pump();
      await openEdit(tester);

      expect(
        tester.widget<Text>(find.byKey(const Key('edit-current-stock'))).data,
        'Current stock: 42 bottles',
      );
      expect(
        find.text(
          'Sales take it down. Use Add stock or Reduce stock to change it.',
        ),
        findsOneWidget,
      );
      // Name, size, buy, sell, alert — nothing to type a stock into.
      expect(sheetFields(), findsNWidgets(5));
      for (final field in sheetFields().evaluate()) {
        expect(
          (field.widget as TextField).controller!.text,
          isNot('42'),
          reason: 'no field holds the stock',
        );
      }
    });

    testWidgets('the alert field is relabelled, explained, and prefilled '
        'with the stored value', (tester) async {
      usePhoneSurface(tester);
      final store = fixtureStore();
      await pumpWithStore(tester, const ProductsScreen(), store: store);
      await tester.pump();
      await openEdit(tester);

      expect(find.text('LOW-STOCK ALERT AT'), findsNothing);
      expect(find.text('Alert me when stock falls to'), findsOneWidget);
      expect(
        find.text(
          'Marked LOW on Products and Home once stock is at or below '
          'this number.',
        ),
        findsOneWidget,
      );
      // An existing product shows its own alert (10), not the new default.
      expect(
        tester.widget<TextField>(sheetFields().at(4)).controller!.text,
        '10',
      );

      // Saving without touching it leaves it, and the stock, as they were.
      await tester.tap(find.byType(PrimaryButton));
      await tester.pumpAndSettle();
      final saved = (await store.watchProducts().first).firstWhere(
        (p) => p.id == palm.id,
      );
      expect(saved.lowStockThreshold, 10);
      expect(saved.stock, 42);
    });

    testWidgets('a product added from the sheet starts at 3', (tester) async {
      usePhoneSurface(tester);
      final store = MemoryStore();
      await pumpWithStore(tester, const ProductsScreen(), store: store);
      await tester.pump();

      await tester.tap(find.bySemanticsLabel('Add product').first);
      await tester.pumpAndSettle();
      await tester.enterText(sheetFields().at(0), 'Rice (50kg)');
      await tester.tap(find.text('Other'));
      await tester.pump();
      await tester.enterText(find.byKey(const Key('product-unit')), 'bags');
      await tester.enterText(sheetFields().at(3), '60000');
      await tester.enterText(sheetFields().at(4), '68000');
      await tester.enterText(sheetFields().at(5), '12');
      await tester.tap(find.widgetWithText(PrimaryButton, 'Add Product'));
      await tester.pumpAndSettle();

      final rice = (await store.watchProducts().first).single;
      expect(rice.name, 'Rice (50kg)');
      expect(rice.lowStockThreshold, 3);
    });
  });
}
