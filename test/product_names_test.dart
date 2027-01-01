import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:prosperflow/src/data/memory_store.dart';
import 'package:prosperflow/src/data/models.dart';
import 'package:prosperflow/src/screens/products/products_screen.dart';
import 'package:prosperflow/src/screens/record_sale/record_sale_screen.dart';
import 'package:prosperflow/src/utils/product_names.dart';
import 'package:prosperflow/src/widgets/primary_button.dart';

import 'helpers.dart';

Product _product(String id, String name, String unit) => Product(
  id: id,
  name: name,
  unit: unit,
  stock: 20,
  buyPrice: 3100,
  sellPrice: 3600,
);

final _name = find.byKey(const Key('product-name'));
final _size = find.byKey(const Key('product-size'));
final _unit = find.byKey(const Key('product-unit'));

String _textIn(WidgetTester tester, Finder field) => tester
    .widget<TextField>(
      find.descendant(of: field, matching: find.byType(TextField)),
    )
    .controller!
    .text;

Future<MemoryStore> _openAdd(
  WidgetTester tester, {
  List<Product> products = const [],
}) async {
  usePhoneSurface(tester);
  final store = MemoryStore(products: products);
  await pumpWithStore(tester, const ProductsScreen(), store: store);
  await tester.pump();
  await tester.tap(find.byIcon(Icons.add));
  await tester.pumpAndSettle();
  await tester.enterText(find.widgetWithText(TextField, '6,800'), '3100');
  await tester.enterText(find.widgetWithText(TextField, '9,200'), '3600');
  await tester.enterText(find.widgetWithText(TextField, '42'), '20');
  return store;
}

Future<MemoryStore> _openEdit(WidgetTester tester, Product product) async {
  usePhoneSurface(tester);
  final store = MemoryStore(products: [product]);
  await pumpWithStore(tester, const ProductsScreen(), store: store);
  await tester.pump();
  await tester.tap(find.byIcon(Icons.more_vert));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Edit'));
  await tester.pumpAndSettle();
  return store;
}

Future<void> _save(WidgetTester tester) async {
  await tester.ensureVisible(find.byType(PrimaryButton));
  await tester.tap(find.byType(PrimaryButton));
  await tester.pumpAndSettle();
}

void main() {
  group('units and sizes', () {
    test('what traders typed in the Unit box gives the size', () {
      // Name, what was in Unit, the name it should end up with.
      for (final (name, unit, full) in const [
        ('SOSA', 'SOSA 35CL', 'SOSA 35CL'),
        ('SOSA', 'SOSA 1LTR', 'SOSA 1LTR'),
        ('POP COLA', 'BERRIES', 'POP COLA BERRIES'),
        ('BLU LUCK WATER', 'BLU LUCK 75CL', 'BLU LUCK WATER 75CL'),
        ('MR.V WATER', 'MR.V 75CL', 'MR.V WATER 75CL'),
        ('CWAY PEACH', 'CWAY JUICE 500ML', 'CWAY PEACH JUICE 500ML'),
        ('FEARLESS', 'ENERGY DRINK', 'FEARLESS ENERGY DRINK'),
        ('PREDATOR ENERGY', 'PREDATOR ENERGY', 'PREDATOR ENERGY'),
        ('POP FEZZY', 'FEZZY', 'POP FEZZY'),
      ]) {
        expect(isCountingUnit(unit), isFalse, reason: unit);
        expect(joinNameAndSize(name, sizeInUnit(unit, name: name)), full);
      }
    });

    test('real units are left alone', () {
      for (final unit in const [
        'cartons', 'Bottles', 'pcs', 'jarka', 'kg', 'boxes', '25kg bags', //
        'pack of 12', 'tubers', 'litres', 'paints',
      ]) {
        expect(isCountingUnit(unit), isTrue, reason: unit);
        expect(looksLikeSize(unit, name: 'Rice'), isFalse, reason: unit);
      }
    });

    test('a size, or the name again, is not a unit; a new word may be', () {
      expect(looksLikeSize('50CL', name: 'Fanta'), isTrue);
      expect(looksLikeSize('50kg', name: 'Rice'), isTrue);
      expect(looksLikeSize('fanta', name: 'FANTA'), isTrue);
      expect(looksLikeSize('dozzen', name: 'Eggs'), isFalse);
      expect(looksLikeSize('', name: 'Eggs'), isFalse);
    });

    test('a size the name already has is not repeated', () {
      expect(joinNameAndSize(' SOSA ', ' 35cl '), 'SOSA 35cl');
      expect(joinNameAndSize('SOSA 35cl', '35CL'), 'SOSA 35cl');
      expect(joinNameAndSize('Palm Oil (25L)', '25l'), 'Palm Oil (25L)');
      expect(joinNameAndSize('Oil 25L', '5L'), 'Oil 25L 5L');
      expect(joinNameAndSize('Yam', ''), 'Yam');
    });

    test('the same name typed another way is the same', () {
      expect(productNameKey('Sosa  35 CL'), productNameKey('SOSA 35cl'));
      expect(productNameKey('SOSA 1.5L'), isNot(productNameKey('SOSA 15L')));
    });
  });

  group('add product', () {
    testWidgets('the size joins the name and the unit is a choice', (
      tester,
    ) async {
      final store = await _openAdd(tester);
      await tester.enterText(_name, 'SOSA');
      await tester.enterText(_size, '35cl');
      await tester.pump();
      expect(find.text('Will show as: SOSA 35cl'), findsOneWidget);
      await tester.tap(find.text('Cartons'));
      await _save(tester);

      final saved = (await store.watchProducts().first).single;
      expect((saved.name, saved.unit), ('SOSA 35cl', 'cartons'));
      expect(find.text('SOSA 35cl'), findsOneWidget);
      expect(find.text('20 cartons'), findsOneWidget);
    });

    testWidgets('needs a unit, and says so', (tester) async {
      final store = await _openAdd(tester);
      await tester.enterText(_name, 'SOSA');
      await _save(tester);
      expect(find.text('⚠ Choose how you count it'), findsOneWidget);
      expect(find.textContaining('Not saved'), findsOneWidget);
      expect(await store.watchProducts().first, isEmpty);

      await tester.tap(find.text('Cartons'));
      await tester.pump();
      expect(find.textContaining('Not saved'), findsNothing);
    });

    testWidgets('a size typed as the unit is not saved, and can be moved', (
      tester,
    ) async {
      final store = await _openAdd(tester);
      await tester.enterText(_name, 'FANTA');
      await tester.tap(find.text('Other'));
      await tester.pump();
      await tester.enterText(_unit, 'FANTA 50CL');
      await _save(tester);
      expect(await store.watchProducts().first, isEmpty);

      await tester.tap(find.text('Move it to Size or type'));
      await tester.pump();
      expect(_textIn(tester, _size), '50CL');
      await tester.tap(find.text('Cartons'));
      await _save(tester);
      final saved = (await store.watchProducts().first).single;
      expect((saved.name, saved.unit), ('FANTA 50CL', 'cartons'));
    });

    testWidgets('a name already in the shop asks first', (tester) async {
      final store = await _openAdd(
        tester,
        products: [_product('a', 'SOSA 35cl', 'cartons')],
      );
      await tester.enterText(_name, 'Sosa');
      await tester.enterText(_size, '35 CL');
      await tester.tap(find.text('Cartons'));
      await _save(tester);
      expect(find.text('You already have SOSA 35cl'), findsOneWidget);
      await tester.tap(find.text('Go back'));
      await tester.pumpAndSettle();
      expect(await store.watchProducts().first, hasLength(1));

      // Nothing typed is lost, and another size goes straight in.
      await tester.enterText(_size, '1 litre');
      await _save(tester);
      expect(
        (await store.watchProducts().first).map((p) => p.name),
        contains('Sosa 1 litre'),
      );
    });
  });

  group('edit product', () {
    testWidgets('a size in the Unit box is suggested, the unit is asked', (
      tester,
    ) async {
      final store = await _openEdit(
        tester,
        _product('a', 'POP COLA', 'BERRIES'),
      );
      expect(_textIn(tester, _size), 'BERRIES');
      expect(find.textContaining('was typed as the unit'), findsOneWidget);
      await _save(tester);
      expect((await store.watchProducts().first).single.unit, 'BERRIES');

      await tester.tap(find.text('Cartons'));
      await _save(tester);
      final saved = (await store.watchProducts().first).single;
      expect((saved.name, saved.unit), ('POP COLA BERRIES', 'cartons'));
      expect(saved.stock, 20);
    });

    testWidgets('a word that was a unit after all goes back', (tester) async {
      final store = await _openEdit(tester, _product('a', 'Zogale', 'curi'));
      await tester.tap(find.text('Other'));
      await tester.pump();
      expect(_textIn(tester, _unit), 'curi');
      expect(_textIn(tester, _size), '');
      await _save(tester);
      final saved = (await store.watchProducts().first).single;
      expect((saved.name, saved.unit), ('Zogale', 'curi'));
    });

    testWidgets('looking at one and closing it asks nothing', (tester) async {
      await _openEdit(tester, _product('a', 'FANTA', 'FANTA 50CL'));
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
      expect(find.text('Edit Product'), findsNothing);
    });

    testWidgets('a unit typed with a capital stays as it was', (tester) async {
      final store = await _openEdit(tester, _product('a', 'Rice', 'Bottles'));
      await tester.enterText(_name, 'Rice 50kg');
      await _save(tester);
      final saved = (await store.watchProducts().first).single;
      expect((saved.name, saved.unit), ('Rice 50kg', 'Bottles'));
    });
  });

  group('nothing typed is lost or hidden', () {
    testWidgets('Other, then Cartons, keeps the suggested size', (
      tester,
    ) async {
      final store = await _openEdit(tester, _product('a', 'SOSA', '35CL'));
      await tester.tap(find.text('Other'));
      await tester.pump();
      await tester.tap(find.text('Cartons'));
      await _save(tester);
      final saved = (await store.watchProducts().first).single;
      expect((saved.name, saved.unit), ('SOSA 35CL', 'cartons'));
    });

    testWidgets('a size typed under Other is kept by tapping Cartons', (
      tester,
    ) async {
      final store = await _openAdd(tester);
      await tester.enterText(_name, 'FANTA');
      await tester.enterText(_size, 'Orange');
      await tester.tap(find.text('Other'));
      await tester.pump();
      await tester.enterText(_unit, '50CL');
      await tester.pump();
      await tester.tap(find.text('Cartons'));
      await _save(tester);
      final saved = (await store.watchProducts().first).single;
      expect((saved.name, saved.unit), ('FANTA Orange 50CL', 'cartons'));
    });

    testWidgets('Move it adds to a size already typed', (tester) async {
      await _openAdd(tester);
      await tester.enterText(_name, 'FANTA');
      await tester.enterText(_size, 'Orange');
      await tester.tap(find.text('Other'));
      await tester.pump();
      await tester.enterText(_unit, '50CL');
      await tester.pump();
      await tester.tap(find.text('Move it to Size or type'));
      await tester.pump();
      expect(_textIn(tester, _size), 'Orange 50CL');
    });

    testWidgets('a price edit with a wrong unit says why it did not save, '
        'above the keyboard', (tester) async {
      await _openEdit(tester, _product('a', 'SOSA', '35CL'));
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1;
      tester.view.viewInsets = const FakeViewPadding(bottom: 260);
      addTearDown(tester.view.reset);
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byType(PrimaryButton));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(PrimaryButton));
      await tester.pumpAndSettle();
      expect(
        find
            .text('⚠ Not saved. Scroll up and choose how you count it')
            .hitTestable(),
        findsOneWidget,
      );
    });

    testWidgets('a missing price is named in the sheet', (tester) async {
      await _openAdd(tester);
      await tester.enterText(_name, 'SOSA');
      await tester.tap(find.text('Cartons'));
      await tester.enterText(find.widgetWithText(TextField, '9,200'), '');
      await _save(tester);
      expect(find.text('⚠ Not saved. Type the sell price'), findsOneWidget);
      await tester.enterText(find.widgetWithText(TextField, '9,200'), '3600');
      await tester.pump();
      expect(find.textContaining('Not saved'), findsNothing);
    });

    testWidgets('a unit that matches the name can be kept', (tester) async {
      final store = await _openEdit(tester, _product('a', 'Blocks', 'blocks'));
      await tester.tap(find.text('Other'));
      await tester.pump();
      await tester.tap(find.text('No, I count it this way'));
      await _save(tester);
      expect(find.text('Edit Product'), findsNothing);
      expect((await store.watchProducts().first).single.unit, 'blocks');
    });

    testWidgets('tapping Other and closing asks nothing', (tester) async {
      await _openEdit(tester, _product('a', 'POP COLA', 'BERRIES'));
      await tester.tap(find.text('Other'));
      await tester.pump();
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
      expect(find.text('Edit Product'), findsNothing);
      expect(find.text('Discard changes?'), findsNothing);
    });

    testWidgets('a second size on a name that has one is pointed out', (
      tester,
    ) async {
      await _openEdit(tester, _product('a', 'SOSA 35cl', 'cartons'));
      await tester.enterText(_size, '50cl');
      await tester.pump();
      expect(find.textContaining('name already has a size'), findsOneWidget);
      await tester.enterText(_size, '35 CL');
      await tester.pump();
      expect(find.textContaining('name already has a size'), findsNothing);
      expect(find.text('Will show as: SOSA 35cl'), findsOneWidget);
    });
  });

  testWidgets('a long name keeps its size in Record Sale', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const long = 'Extra Refined Vegetable Cooking Oil Family Size 25 litres';
    await pumpWithStore(
      tester,
      const RecordSaleScreen(),
      store: MemoryStore(products: [_product('a', long, 'cartons')]),
    );
    await tester.pump();
    final text = tester.renderObject<RenderBox>(find.text(long));
    expect(text.size.height, greaterThan(30)); // wrapped, not cut off
    expect(tester.takeException(), isNull);
  });
}
