import 'dart:async';
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:prosperflow/src/data/data_store.dart';
import 'package:prosperflow/src/data/db/app_database.dart';
import 'package:prosperflow/src/data/drift_store.dart';
import 'package:prosperflow/src/data/memory_store.dart';
import 'package:prosperflow/src/data/models.dart';
import 'package:prosperflow/src/screens/products/products_screen.dart';
import 'package:prosperflow/src/utils/units.dart';
import 'package:prosperflow/src/widgets/primary_button.dart';

import 'helpers.dart';
import 'pull_test.dart' show Device, FakeServer;
import 'seed_data.dart';

/// Add stock: a restock recorded as a stock event (like a product's opening
/// stock), the product's stock re-derived from its events, synced like any
/// other row — and nothing else in the books moves.
void main() {
  group('DriftStore.addStock', () {
    late AppDatabase db;
    late DriftStore store;

    setUp(() async {
      db = AppDatabase(NativeDatabase.memory());
      store = DriftStore(db);
      await seedDatabase(db);
      await store.bindToTrader('trader-a');
    });

    tearDown(() => db.close());

    Future<Product> palmRow() async => (await store.watchProducts().first)
        .firstWhere((p) => p.name.startsWith('Palm Oil'));

    test('records a restock event, re-derives stock, and returns it', () async {
      final before = await palmRow();

      final now = await store.addStock(before.id, 12);

      expect(now, before.stock + 12);
      expect((await palmRow()).stock, before.stock + 12);

      final restocks = await (db.select(
        db.stockAdjustments,
      )..where((a) => a.reason.equals('restock'))).get();
      expect(restocks, hasLength(1));
      expect(restocks.single.productId, before.id);
      expect(restocks.single.delta, 12);
      expect(restocks.single.synced, isFalse);
    });

    test(
      'queues the restock for sync, as an event and never a total',
      () async {
        final palm = await palmRow();
        await db.delete(db.outbox).go();

        await store.addStock(palm.id, 12);

        final outbox = await db.select(db.outbox).get();
        // Only the event goes out. The product row — and so its stock — is
        // never pushed: a total is what can't merge across devices.
        expect(outbox.map((o) => o.entity), ['stock_adjustment']);
        expect(outbox.single.op, 'create');
        final payload = jsonDecode(outbox.single.payloadJson) as Map;
        expect(payload['product_id'], palm.id);
        expect(payload['delta'], 12);
        expect(payload['reason'], 'restock');
        expect(payload['id'], outbox.single.entityId);
        expect(payload['created_at'], isA<String>());
      },
    );

    test('stacks with sales: stock is opening + restocks − sales', () async {
      final palm = await palmRow();
      await store.recordSale(
        productId: palm.id,
        qty: 5,
        method: PaymentMethod.cash,
        fulfilment: Fulfilment.walkIn,
      );
      await store.addStock(palm.id, 12);
      await store.addStock(palm.id, 3);
      expect((await palmRow()).stock, palm.stock - 5 + 12 + 3);
    });

    test('keeps the half when stock is not a whole number', () async {
      final palm = await palmRow();
      await store.recordSale(
        productId: palm.id,
        qty: 0.5,
        method: PaymentMethod.cash,
        fulfilment: Fulfilment.walkIn,
      );
      expect(await store.addStock(palm.id, 12), palm.stock - 0.5 + 12);
      expect((await palmRow()).stock, palm.stock - 0.5 + 12);
    });

    test('a sold-out product can be sold again once restocked', () async {
      final palm = await palmRow();
      Future<void> sell(double qty) => store.recordSale(
        productId: palm.id,
        qty: qty,
        method: PaymentMethod.cash,
        fulfilment: Fulfilment.walkIn,
      );
      await sell(palm.stock);
      expect((await palmRow()).stock, 0);
      expect(await store.addStock(palm.id, 6), 6);
      await sell(1.5);
      expect((await palmRow()).stock, 4.5);
    });

    test('refuses less than 1, and records nothing', () async {
      final palm = await palmRow();
      final before = await db.select(db.stockAdjustments).get();
      for (final bad in [0, -4]) {
        await expectLater(store.addStock(palm.id, bad), throwsArgumentError);
      }
      expect(await db.select(db.stockAdjustments).get(), before);
      expect((await palmRow()).stock, palm.stock);
    });

    test('refuses an unknown or deleted product', () async {
      await expectLater(store.addStock('no-such-id', 5), throwsStateError);
      final palm = await palmRow();
      await store.deleteProduct(palm.id);
      await expectLater(store.addStock(palm.id, 5), throwsStateError);
    });

    test('leaves Reports, its exports and today\'s takings exactly as '
        'they were', () async {
      final before = await _books(store);
      final palm = await palmRow();
      await store.addStock(palm.id, 12);
      expect(await _books(store), before);
    });
  });

  group('MemoryStore.addStock', () {
    test('matches DriftStore', () async {
      final store = fixtureStore();
      final now = await store.addStock(palm.id, 12);
      expect(now, 54);
      final row = (await store.watchProducts().first).firstWhere(
        (p) => p.id == palm.id,
      );
      expect(row.stock, 54);
      await expectLater(store.addStock(palm.id, 0), throwsArgumentError);
      await expectLater(store.addStock('no-such-id', 1), throwsStateError);
      await store.deleteProduct(palm.id);
      await expectLater(store.addStock(palm.id, 1), throwsStateError);
    });

    test('leaves Reports, its exports and today\'s takings as they '
        'were', () async {
      final store = fixtureStore();
      final before = await _books(store);
      await store.addStock(palm.id, 12);
      expect(await _books(store), before);
    });
  });

  test('a restock reaches the server and the trader\'s other phone', () async {
    final server = FakeServer();
    final tablet = Device(server);
    addTearDown(tablet.dispose);
    await tablet.claimed;
    await tablet.store.addProduct(
      name: 'Mangyada',
      unit: 'jarka',
      stock: 4,
      buyPrice: 1000,
      sellPrice: 1500,
    );
    final id = (await tablet.products()).single.id;
    await tablet.store.addStock(id, 12);
    await tablet.sync();

    final restock = server.tables['stock_adjustment']!.values.singleWhere(
      (r) => r['reason'] == 'restock',
    );
    expect(restock['delta'], 12);
    expect((await tablet.products()).single.stock, 16, reason: 'after pull');

    final phone = Device(server);
    addTearDown(phone.dispose);
    await phone.sync();
    expect((await phone.products()).single.stock, 16);
  });

  group('unitFor: singular for 1, the unit as typed otherwise', () {
    const cases = {
      'bottles': 'bottle',
      'bags': 'bag',
      'tubers': 'tuber',
      'packs': 'pack',
      'pieces': 'piece',
      'boxes': 'box',
      'dishes': 'dish',
      'batteries': 'battery',
      'Bottles': 'Bottle',
      // Not English plurals, or not plurals at all: left as typed.
      'jarka': 'jarka',
      'kg': 'kg',
      'glass': 'glass',
      'bus': 'bus',
      'litres (25L)': 'litres (25L)',
      '': '',
    };
    for (final MapEntry(key: unit, value: one) in cases.entries) {
      test('"$unit"', () {
        expect(unitFor(1, unit), one);
        for (final n in [0, 2, 12, 100]) {
          expect(unitFor(n, unit), unit, reason: '$n keeps it as typed');
        }
      });
    }
  });

  group('Add stock UI', () {
    Finder inSheet(Finder f) =>
        find.descendant(of: find.byType(BottomSheet), matching: f);

    Future<void> openAddStock(WidgetTester tester) async {
      await tester.tap(find.byIcon(Icons.more_vert).first); // Palm Oil
      await tester.pumpAndSettle();
      await tester.tap(find.text('Add stock'));
      await tester.pumpAndSettle();
    }

    Future<MemoryStore> pump(WidgetTester tester, [MemoryStore? store]) async {
      usePhoneSurface(tester);
      final s = store ?? fixtureStore();
      await pumpWithStore(tester, const ProductsScreen(), store: s);
      await tester.pump();
      return s;
    }

    testWidgets('the ⋮ menu offers Add stock, above Edit and Delete', (
      tester,
    ) async {
      await pump(tester);
      await tester.tap(find.byIcon(Icons.more_vert).first);
      await tester.pumpAndSettle();

      final items = ['Add stock', 'Edit', 'Delete'];
      final ys = [for (final t in items) tester.getCenter(find.text(t)).dy];
      expect(ys, orderedEquals([...ys]..sort()), reason: '$items in order');
    });

    testWidgets('the sheet shows the product, its stock, and one field', (
      tester,
    ) async {
      await pump(tester);
      await openAddStock(tester);

      expect(inSheet(find.text('Add stock')), findsOneWidget);
      expect(inSheet(find.text('Palm Oil (25L)')), findsOneWidget);
      expect(inSheet(find.text('Current stock: 42 bottles')), findsOneWidget);
      expect(inSheet(find.text('How many are you adding?')), findsOneWidget);
      expect(inSheet(find.byType(TextField)), findsOneWidget);
      expect(
        inSheet(find.widgetWithText(PrimaryButton, 'Save')),
        findsOneWidget,
      );
    });

    testWidgets('saving adds the stock, confirms it, and the card follows', (
      tester,
    ) async {
      final store = await pump(tester);
      await openAddStock(tester);

      await tester.enterText(inSheet(find.byType(TextField)), '12');
      await tester.tap(find.widgetWithText(PrimaryButton, 'Save'));
      await tester.pumpAndSettle();

      expect(find.byType(BottomSheet), findsNothing, reason: 'sheet closed');
      expect(find.text('✅ Added 12 bottles. Stock is now 54.'), findsOneWidget);
      expect(find.text('54 bottles'), findsOneWidget, reason: 'card updated');
      final row = (await store.watchProducts().first).firstWhere(
        (p) => p.id == palm.id,
      );
      expect(row.stock, 54);
    });

    testWidgets('half stock reads as 41.5, before and after adding', (
      tester,
    ) async {
      final store = fixtureStore();
      await store.recordSale(
        productId: palm.id,
        qty: 0.5,
        method: PaymentMethod.cash,
        fulfilment: Fulfilment.walkIn,
      );
      await pump(tester, store);
      await openAddStock(tester);
      expect(inSheet(find.text('Current stock: 41.5 bottles')), findsOneWidget);

      await tester.enterText(inSheet(find.byType(TextField)), '12');
      await tester.tap(find.widgetWithText(PrimaryButton, 'Save'));
      await tester.pumpAndSettle();

      expect(
        find.text('✅ Added 12 bottles. Stock is now 53.5.'),
        findsOneWidget,
      );
      expect(find.text('53.5 bottles'), findsOneWidget);
    });

    testWidgets('adding 1 says "1 bottle"', (tester) async {
      await pump(tester);
      await openAddStock(tester);

      await tester.enterText(inSheet(find.byType(TextField)), '1');
      await tester.tap(find.widgetWithText(PrimaryButton, 'Save'));
      await tester.pumpAndSettle();

      expect(find.text('✅ Added 1 bottle. Stock is now 43.'), findsOneWidget);
    });

    testWidgets('adding stock clears LOW on the card', (tester) async {
      // Vegetable Oil sits at 3 against an alert of 10: LOW.
      final store = await pump(tester);
      final vegCard = find.ancestor(
        of: find.text('Vegetable Oil (20L)'),
        matching: find.byType(Row),
      );
      expect(
        find.descendant(of: vegCard.first, matching: find.text('LOW')),
        findsOneWidget,
      );

      await tester.tap(find.byIcon(Icons.more_vert).at(1));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Add stock'));
      await tester.pumpAndSettle();
      await tester.enterText(inSheet(find.byType(TextField)), '20');
      await tester.tap(find.widgetWithText(PrimaryButton, 'Save'));
      await tester.pumpAndSettle();

      expect(find.text('23 bottles'), findsOneWidget);
      expect(
        find.descendant(of: vegCard.first, matching: find.text('LOW')),
        findsNothing,
      );
      expect(
        (await store.watchProducts().first)
            .firstWhere((p) => p.id == veg.id)
            .isLow,
        isFalse,
      );
    });

    testWidgets('nothing, or 0, is refused and the sheet stays open', (
      tester,
    ) async {
      final store = await pump(tester);
      await openAddStock(tester);

      for (final typed in ['', '0', '000']) {
        await tester.enterText(inSheet(find.byType(TextField)), typed);
        await tester.tap(find.widgetWithText(PrimaryButton, 'Save'));
        await tester.pumpAndSettle();
        expect(find.byType(BottomSheet), findsOneWidget, reason: '"$typed"');
        expect(
          find.text('⚠ Enter a whole number, 1 or more'),
          findsOneWidget,
          reason: '"$typed"',
        );
      }
      final row = (await store.watchProducts().first).firstWhere(
        (p) => p.id == palm.id,
      );
      expect(row.stock, 42);
    });

    testWidgets('a decimal is refused, never read as a bigger number', (
      tester,
    ) async {
      // Dropping the point would turn 1.5 into 15 and book 15 bottles.
      final store = await pump(tester);
      await openAddStock(tester);
      final field = inSheet(find.byType(TextField));

      for (final typed in ['0.5', '1.5', '1,5', '-3.5', '-3']) {
        await tester.enterText(field, typed);
        await tester.tap(find.widgetWithText(PrimaryButton, 'Save'));
        await tester.pumpAndSettle();
        expect(find.byType(BottomSheet), findsOneWidget, reason: typed);
        expect(tester.widget<TextField>(field).controller!.text, typed);
        expect(
          find.text('⚠ Enter a whole number, 1 or more'),
          findsOneWidget,
          reason: typed,
        );
      }
      final row = (await store.watchProducts().first).firstWhere(
        (p) => p.id == palm.id,
      );
      expect(row.stock, 42);
    });

    testWidgets('a double tap on Save adds the stock once', (tester) async {
      final store = _SlowStore(products: fixtureProducts);
      await pump(tester, store);
      await openAddStock(tester);

      await tester.enterText(inSheet(find.byType(TextField)), '12');
      final save = find.widgetWithText(PrimaryButton, 'Save');
      // The second tap lands where the button was: once saving starts it
      // shows a spinner instead of its label.
      final at = tester.getCenter(save);
      await tester.tap(save);
      await tester.pump();
      await tester.tapAt(at);
      await tester.pumpAndSettle(const Duration(milliseconds: 100));

      expect(store.calls, 1);
      expect(
        (await store.watchProducts().first)
            .firstWhere((p) => p.id == palm.id)
            .stock,
        54,
      );
    });

    group('Back pressed while saving', () {
      // Back during a save must not open the discard dialog: the save's own
      // close would shut that dialog instead of the sheet, leaving the sheet
      // stuck with its button spinning though the save went through.
      Future<void> pressBackMidSave(
        WidgetTester tester,
        _GatedStore store, {
        String button = 'Save',
      }) async {
        await tester.tap(find.widgetWithText(PrimaryButton, button));
        await tester.pump();
        await tester.binding.handlePopRoute();
        await tester.pump();
        expect(
          find.text('Discard changes?'),
          findsNothing,
          reason: 'nothing to discard while a save is in flight',
        );
        store.gate.complete();
        await tester.pumpAndSettle();
        expect(find.byType(BottomSheet), findsNothing, reason: 'sheet closed');
        expect(find.byType(AlertDialog), findsNothing);
      }

      testWidgets('Add stock closes once saved, nothing left behind', (
        tester,
      ) async {
        final store = _GatedStore(products: fixtureProducts);
        await pump(tester, store);
        await openAddStock(tester);
        await tester.enterText(inSheet(find.byType(TextField)), '12');

        await pressBackMidSave(tester, store);

        expect(
          find.text('✅ Added 12 bottles. Stock is now 54.'),
          findsOneWidget,
        );
      });

      testWidgets('Edit Product closes once saved, nothing left behind', (
        tester,
      ) async {
        final store = _GatedStore(products: fixtureProducts);
        await pump(tester, store);
        await tester.tap(find.byIcon(Icons.more_vert).first);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Edit'));
        await tester.pumpAndSettle();
        await tester.enterText(inSheet(find.byType(TextField)).at(3), '9500');

        await pressBackMidSave(tester, store, button: 'Save Changes');

        expect(find.text('✅ Palm Oil (25L) updated'), findsOneWidget);
      });

      testWidgets('Back still asks before discarding when not saving', (
        tester,
      ) async {
        await pump(tester);
        await openAddStock(tester);
        await tester.enterText(inSheet(find.byType(TextField)), '12');
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(find.text('Discard changes?'), findsOneWidget);
      });
    });

    testWidgets('a failed save keeps the sheet and what was typed', (
      tester,
    ) async {
      await pump(tester, _FailingStore(products: fixtureProducts));
      await openAddStock(tester);

      await tester.enterText(inSheet(find.byType(TextField)), '12');
      await tester.tap(find.widgetWithText(PrimaryButton, 'Save'));
      await tester.pumpAndSettle();

      expect(find.byType(BottomSheet), findsOneWidget);
      expect(
        find.text('⚠ Could not add stock — please try again'),
        findsOneWidget,
      );
      expect(
        tester
            .widget<TextField>(inSheet(find.byType(TextField)))
            .controller!
            .text,
        '12',
      );
    });
  });
}

/// Every figure Reports, report exports and today's takings show, as one
/// comparable string.
Future<String> _books(DataStore store) async {
  final out = StringBuffer();
  for (final period in ReportPeriod.values) {
    final r = await store.watchReport(period).first;
    out.writeln(
      '$period sales=${r.salesTotal}/${r.salesCount} '
      'expenses=${r.expensesTotal}/${r.expensesCount} profit=${r.profit} '
      'top=${[for (final t in r.topProducts) '${t.name}:${t.share}']} '
      'pay=${[for (final b in r.paymentBuckets) '${b.method}:${b.amount}']}',
    );
    final bundle = await store.exportBundle(period);
    out.writeln(
      'export $period sales=${bundle.sales.length} '
      'expenses=${bundle.expenses.length}',
    );
  }
  final today = await store.watchTodayHistory().first;
  out.writeln('today revenue=${today.revenue} profit=${today.profit}');
  final stats = await store.watchTodayStats().first;
  out.writeln('stats ${stats.total}/${stats.count}');
  return out.toString();
}

/// Takes a moment to save, so a second tap can land while the first is
/// still in flight.
class _SlowStore extends MemoryStore {
  _SlowStore({super.products});

  var calls = 0;

  @override
  Future<double> addStock(String productId, int quantity) async {
    calls++;
    await Future<void>.delayed(const Duration(milliseconds: 50));
    return super.addStock(productId, quantity);
  }
}

/// Saves only when the test opens [gate], so something can happen mid-save.
class _GatedStore extends MemoryStore {
  _GatedStore({super.products});

  final gate = Completer<void>();

  @override
  Future<double> addStock(String productId, int quantity) async {
    await gate.future;
    return super.addStock(productId, quantity);
  }

  @override
  Future<void> updateProduct({
    required String id,
    required String name,
    required String unit,
    required int? buyPrice,
    required int? sellPrice,
    required int lowStockThreshold,
  }) async {
    await gate.future;
    return super.updateProduct(
      id: id,
      name: name,
      unit: unit,
      buyPrice: buyPrice,
      sellPrice: sellPrice,
      lowStockThreshold: lowStockThreshold,
    );
  }
}

class _FailingStore extends MemoryStore {
  _FailingStore({super.products});

  @override
  Future<double> addStock(String productId, int quantity) async {
    throw StateError('simulated storage failure');
  }
}
