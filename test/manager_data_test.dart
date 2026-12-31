import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

import 'package:prosperflow/src/data/data_store.dart';
import 'package:prosperflow/src/data/db/app_database.dart';
import 'package:prosperflow/src/data/drift_store.dart';
import 'package:prosperflow/src/data/memory_store.dart';
import 'package:prosperflow/src/data/models.dart';
import 'package:prosperflow/src/manager/manager_lock.dart';
import 'package:prosperflow/src/manager/manager_pin.dart';
import 'package:prosperflow/src/sync/pull_ingest.dart';
import 'package:prosperflow/src/sync/sync_backend.dart';
import 'package:prosperflow/src/sync/sync_engine.dart';
import 'package:prosperflow/src/telemetry/error_reporter.dart';

import 'helpers.dart';

Future<String> _addProduct(DataStore store, {int stock = 10}) async {
  await store.addProduct(
    name: 'Mangyada 75cl',
    unit: 'bottles',
    stock: stock,
    buyPrice: 1200,
    sellPrice: 1600,
  );
  return (await store.watchProducts().first).last.id;
}

Future<String> _sell(
  DataStore store,
  String product, {
  double qty = 2,
  PaymentMethod method = PaymentMethod.cash,
  String? customer,
}) async {
  await store.recordSale(
    productId: product,
    qty: qty,
    method: method,
    fulfilment: Fulfilment.walkIn,
    customerName: customer,
  );
  final history = await store
      .watchStockHistory(productId: product, limit: 50)
      .first;
  return history.firstWhere((e) => e.kind == StockEventKind.sale).saleId!;
}

Future<double> _stock(DataStore store) async =>
    (await store.watchProducts().first).last.stock;

class _EmptyServer implements SyncBackend {
  @override
  bool get canPush => true;

  @override
  Future<void> apply(
    String entity,
    String op,
    Map<String, dynamic> payload, {
    required String trader,
  }) async {}

  @override
  Future<PullPage> fetchSince(
    String entity,
    PullCursor? cursor, {
    required String trader,
    int limit = 200,
  }) async => const PullPage(rows: [], cursor: null);
}

void main() {
  // Everything a trader can see must behave the same on a phone and in the
  // web preview, so both stores run the same tests.
  for (final (name, create) in <(String, Future<DataStore> Function())>[
    (
      'DriftStore',
      () async {
        final db = AppDatabase(NativeDatabase.memory());
        addTearDown(db.close);
        final store = DriftStore(db);
        await store.bindToTrader('trader-a');
        return store;
      },
    ),
    (
      'MemoryStore',
      () async {
        final store = MemoryStore();
        await store.bindToTrader('trader-a');
        return store;
      },
    ),
  ]) {
    group(name, () {
      late DataStore store;
      late String product;

      setUp(() async {
        store = await create();
        product = await _addProduct(store);
      });

      test('reducing stock takes halves and never goes below zero', () async {
        await store.reduceStock(
          productId: product,
          quantity: 0.5,
          reason: StockReduction.damaged,
        );
        expect(await _stock(store), 9.5);

        await expectLater(
          store.reduceStock(
            productId: product,
            quantity: 10,
            reason: StockReduction.missing,
          ),
          throwsA(
            isA<NotEnoughStock>().having((e) => e.available, 'available', 9.5),
          ),
        );
        expect(await _stock(store), 9.5);
      });

      test(
        'editing a sale moves stock, reports, and the receipt with it',
        () async {
          final sale = await _sell(store, product);
          expect(await _stock(store), 8);

          await store.updateSale(
            saleId: sale,
            qty: 3,
            unitPrice: 1500,
            method: PaymentMethod.transfer,
          );

          expect(await _stock(store), 7);
          final report = await store.watchReport(ReportPeriod.all).first;
          expect(report.salesTotal, 4500);
          final receipt = (await store.receiptForSale(sale))!;
          expect(receipt.total, 4500);
          expect(receipt.amountPaid, 4500);
          expect(receipt.method, PaymentMethod.transfer);
          // Still a discount off the price it normally sold for.
          final edited = (await store.sale(sale))!;
          expect(edited.listPrice, 1600);
          expect(edited.profit, 900);

          await store.updateSale(
            saleId: sale,
            qty: 3,
            unitPrice: 1600,
            method: PaymentMethod.transfer,
          );
          expect((await store.sale(sale))!.listPrice, isNull);
        },
      );

      test('an edit cannot sell more than there is', () async {
        final sale = await _sell(store, product);
        await expectLater(
          store.updateSale(
            saleId: sale,
            qty: 11,
            unitPrice: 1600,
            method: PaymentMethod.cash,
          ),
          throwsA(
            isA<NotEnoughStock>().having((e) => e.available, 'available', 10),
          ),
        );
        await store.updateSale(
          saleId: sale,
          qty: 10,
          unitPrice: 1600,
          method: PaymentMethod.cash,
        );
        expect(await _stock(store), 0);
      });

      test(
        'cash to credit and back closes the debt and keeps its payments',
        () async {
          final sale = await _sell(store, product);
          Future<void> pay(PaymentMethod method) => store.updateSale(
            saleId: sale,
            qty: 2,
            unitPrice: 1600,
            method: method,
            customerName: method == PaymentMethod.credit ? 'Chioma' : null,
          );

          await pay(PaymentMethod.credit);
          final owed = (await store.watchOwedCredits().first).single;
          expect((owed.customerName, owed.amount), ('Chioma', 3200));
          expect((await store.receiptForSale(sale))!.amountPaid, 0);

          await store.payInFull(sale);
          await pay(PaymentMethod.cash);
          expect(await store.watchOwedCredits().first, isEmpty);
          expect((await store.receiptForSale(sale))!.amountPaid, 3200);

          // What was already collected still counts.
          await pay(PaymentMethod.credit);
          final again = (await store.watchCredits().first).single;
          expect((again.paid, again.balance), (3200, 0));
        },
      );

      test(
        'a collected credit is corrected payment first, then sale',
        () async {
          final sale = await _sell(
            store,
            product,
            method: PaymentMethod.credit,
            customer: 'Chioma',
          );
          await store.payInFull(sale);
          Future<void> correct() => store.updateSale(
            saleId: sale,
            qty: 1,
            unitPrice: 1600,
            method: PaymentMethod.credit,
          );
          await expectLater(correct(), throwsA(isA<LessThanPaid>()));
          final paid = (await store.watchCredits().first).single;
          await store.editPayment(paid.payments.single, 1600);
          await correct();
          expect(await store.watchOwedCredits().first, isEmpty);
          final report = await store.watchReport(ReportPeriod.all).first;
          expect(
            report.paymentBuckets
                .firstWhere((b) => b.method == PaymentMethod.cash)
                .amount,
            1600,
          );
        },
      );

      test('a deleted sale leaves every figure and gives stock back', () async {
        final sale = await _sell(
          store,
          product,
          method: PaymentMethod.credit,
          customer: 'Chioma',
        );
        await store.deleteSale(sale);
        await store.deleteSale(sale); // a second tap changes nothing

        expect(await _stock(store), 10);
        expect((await store.watchTodayStats().first).count, 0);
        expect((await store.watchWeekStats().first).total, 0);
        expect((await store.watchTodayHistory().first).isEmpty, isTrue);
        expect(
          (await store.watchReport(ReportPeriod.week).first).salesCount,
          0,
        );
        expect((await store.exportBundle(ReportPeriod.all)).sales, isEmpty);
        expect(await store.watchOwedCredits().first, isEmpty);
        expect(await store.receiptForSale(sale), isNull);
        expect(await store.sale(sale), isNull);
      });

      test('history tells the whole story and adds up to the stock', () async {
        await store.addStock(product, 5);
        await store.reduceStock(
          productId: product,
          quantity: 1.5,
          reason: StockReduction.expired,
        );
        final kept = await _sell(store, product);
        await store.updateSale(
          saleId: kept,
          qty: 1,
          unitPrice: 1600,
          method: PaymentMethod.cash,
        );
        await store.recordSale(
          productId: product,
          qty: 4,
          method: PaymentMethod.cash,
          fulfilment: Fulfilment.walkIn,
        );
        final before = await store.watchStockHistory(limit: 50).first;
        final gone = before
            .firstWhere((e) => e.saleId != null && e.saleId != kept)
            .saleId!;
        await store.deleteSale(gone);

        final events = await store.watchStockHistory(limit: 50).first;
        expect(
          events.map((e) => e.kind).toSet(),
          StockEventKind.values.toSet(),
        );
        expect(events.fold(0.0, (sum, e) => sum + e.delta), 12.5);
        expect(await _stock(store), 12.5);

        StockEvent only(StockEventKind kind) =>
            events.singleWhere((e) => e.kind == kind);
        expect(only(StockEventKind.reduced).reduction, StockReduction.expired);
        final edited = events.singleWhere((e) => e.saleId == kept);
        expect(edited.delta, -1);
        expect(edited.editedAt, isNotNull);
        expect(edited.saleTotal, 1600);
        // The deletion says what the sale was; the sale itself no longer
        // shows an amount that doesn't count.
        expect(only(StockEventKind.saleDeleted).saleTotal, 6400);
        expect(
          events
              .where((e) => e.kind == StockEventKind.sale && e.saleId == null)
              .single
              .saleTotal,
          isNull,
        );
        // Nothing left to open or edit on either row of the deleted sale.
        expect(events.where((e) => e.saleId == gone), isEmpty);

        expect(
          await store.watchStockHistory(productId: 'other', limit: 50).first,
          isEmpty,
        );
        expect(await store.watchStockHistory(limit: 2).first, hasLength(2));
      });

      test('credit payments and expenses are logged once, with date, amount '
          'and phone, and stay logged', () async {
        final sale = await _sell(
          store,
          product,
          method: PaymentMethod.credit,
          customer: 'Chioma',
        );
        await store.payInFull(sale);
        await store.savePhoneName('Front counter');
        final now = DateTime.now();
        for (final (what, day) in [
          ('Fuel', now),
          ('Rent', DateTime(2026, 1, 5)),
        ]) {
          await store.addExpense(
            description: what,
            amount: 5000,
            category: ExpenseCategory.other,
            spentOn: day,
          );
        }
        final fuel = (await store.watchExpenses().first).first.id;
        await store.deleteExpense(fuel);
        await store.deleteExpense(fuel);
        await store.deleteSale(sale);

        final log = await store.watchMoneyHistory(limit: 50).first;
        MoneyEvent only(MoneyEventKind kind, String title) =>
            log.singleWhere((e) => e.kind == kind && e.title == title);
        expect(log, hasLength(4));
        final paid = only(MoneyEventKind.creditPaid, 'Chioma');
        expect(paid.amount, 3200);
        expect(paid.phone, startsWith('Phone '));
        expect(paid.at.difference(now).inMinutes.abs(), 0);
        expect(
          only(MoneyEventKind.expenseAdded, 'Fuel').phone,
          'Front counter',
        );
        only(MoneyEventKind.expenseAdded, 'Rent (for 5 January 2026)');
        only(MoneyEventKind.expenseDeleted, 'Fuel');

        final all = await store.watchHistory(limit: 50).first;
        expect(all.whereType<MoneyEvent>(), hasLength(4));
        expect(all.whereType<StockEvent>(), hasLength(3));
        expect(await store.watchHistory(limit: 2).first, hasLength(2));

        await store.bindToTrader('trader-b');
        expect(await store.watchMoneyHistory(limit: 50).first, isEmpty);
      });

      test('the PIN and wrong tries go when another trader signs in', () async {
        await store.saveManagerPinHash('hash');
        await store.savePinAttempts(
          PinAttempts(wrong: 6, lastWrongAt: DateTime(2026, 12, 23)),
        );
        expect(await store.watchManagerPinHash().first, 'hash');
        expect((await store.pinAttempts()).wrong, 6);
        expect((await store.pinAttempts()).lastWrongAt, DateTime(2026, 12, 23));

        await store.bindToTrader('trader-b');
        expect(await store.watchManagerPinHash().first, isNull);
        expect((await store.pinAttempts()).wrong, 0);
      });
    });
  }

  group('between phones', () {
    late AppDatabase db;
    late DriftStore store;
    late PullIngest ingest;

    setUp(() async {
      db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      store = DriftStore(db);
      await store.bindToTrader('trader-a');
      ingest = PullIngest(db, store);
    });

    Future<List<(String, Map<String, dynamic>)>> queued() async => [
      for (final row in await db.select(db.outbox).get())
        (
          '${row.entity}.${row.op}',
          jsonDecode(row.payloadJson) as Map<String, dynamic>,
        ),
    ];

    test('renaming a product does not send its prices', () async {
      final product = await _addProduct(store);
      await db.delete(db.outbox).go();
      Future<void> save(String name, int sell) => store.updateProduct(
        id: product,
        name: name,
        unit: 'bottles',
        buyPrice: 1200,
        sellPrice: sell,
        lowStockThreshold: 3,
      );
      await save('Mangyada', 1600);
      await save('Mangyada', 1700);

      final updates = await queued();
      expect(updates[0].$2.keys, isNot(contains('sell_price')));
      expect(updates[0].$2.keys, isNot(contains('buy_price')));
      expect(updates[1].$2['sell_price'], 1700);
      expect(updates[1].$2.keys, isNot(contains('buy_price')));
    });

    test('edits and deletions queue as updates to the same sale', () async {
      final product = await _addProduct(store);
      final sale = await _sell(store, product);
      await db.delete(db.outbox).go();

      await store.updateSale(
        saleId: sale,
        qty: 0.5,
        unitPrice: 1600,
        method: PaymentMethod.credit,
        customerName: 'Chioma',
      );
      await store.deleteSale(sale);

      final rows = await queued();
      expect(rows.map((r) => r.$1), [
        'sale.update',
        'credit.create',
        'sale.update',
      ]);
      expect(rows.first.$2, containsPair('qty', 0.5));
      expect(rows.last.$2, containsPair('deleted', true));
    });

    test('a deletion, half a stock cut, and the PIN arrive by pull', () async {
      final product = await _addProduct(store);
      final sale = await _sell(store, product);
      // Agreed with the server, so the pull may replace it.
      await db.customStatement('UPDATE sales SET synced = 1');
      final at = DateTime.now().toIso8601String();

      await ingest.apply('sale', [
        {
          'id': sale,
          'product_id': product,
          'qty': 2,
          'unit_price': 1600,
          'unit_cost': 1200,
          'list_price': null,
          'total': 3200,
          'method': 'cash',
          'fulfilment': 'walkIn',
          'customer_name': null,
          'location': null,
          'sold_at': at,
          'receipt_id': null,
          'deleted': true,
          'updated_at': at,
        },
      ], trader: 'trader-a');
      await ingest.apply('stock_adjustment', [
        {
          'id': 'cut',
          'product_id': product,
          'delta': -0.5,
          'reason': 'damaged',
          'created_at': at,
        },
      ], trader: 'trader-a');
      final hash = hashManagerPin('4821');
      await ingest.apply('manager_settings', [
        {'id': 'trader-a', 'pin_hash': hash, 'updated_at': at},
      ], trader: 'trader-a');
      await ingest.apply('activity', [
        {
          'id': 'log-1',
          'kind': 'creditPaid',
          'amount': 3200,
          'title': 'Chioma',
          'phone': 'Back store',
          'ref_id': sale,
          'created_at': at,
        },
        // From a newer version: kept, but not shown by this one.
        {
          'id': 'log-2',
          'kind': 'somethingNew',
          'amount': 1,
          'title': '',
          'phone': 'Back store',
          'ref_id': sale,
          'created_at': at,
        },
      ], trader: 'trader-a');
      await ingest.settleStock();

      expect(
        (await store.watchMoneyHistory(limit: 9).first).single.phone,
        'Back store',
      );
      expect(await _stock(store), 9.5);
      expect(await store.sale(sale), isNull);
      expect(
        checkManagerPin('4821', (await store.watchManagerPinHash().first)!),
        isTrue,
      );
    });

    test('a receipt adds up whichever phone wrote its sale last', () async {
      final product = await _addProduct(store);
      final sale = await _sell(store, product);
      // Another phone's edit lands; the receipt row still says 3,200.
      await db.customStatement(
        'UPDATE sales SET qty = 3, total = 4800, synced = 1',
      );
      final receipt = (await store.receiptForSale(sale))!;
      expect((receipt.total, receipt.amountPaid), (4800, 4800));
    });

    test('"no PIN" is only believed once the server has been asked', () async {
      // An updated phone: fully restored long ago, never asked about a PIN.
      await db
          .into(db.meta)
          .insert(
            MetaCompanion.insert(
              key: '${DriftStore.restoreKeyPrefix}trader-a',
              value: 'yes',
            ),
          );
      expect(await store.managerPinKnown(), isFalse);

      final engine = DriftSyncEngine(
        db,
        _EmptyServer(),
        connectivity: const Stream.empty(),
        reporter: const NoopErrorReporter(),
      );
      addTearDown(engine.dispose);
      await engine.syncNow();
      expect(await store.managerPinKnown(), isTrue);

      await store.bindToTrader('trader-b');
      expect(await store.managerPinKnown(), isFalse);
      // A brand new account has no PIN to wait for.
      await engine.refreshRestoreState(nothingToRestore: true);
      expect(await store.managerPinKnown(), isTrue);
    });

    test('a debt disappears even when only its sale was deleted', () async {
      final product = await _addProduct(store);
      await _sell(
        store,
        product,
        method: PaymentMethod.credit,
        customer: 'Chioma',
      );
      final owed = store.watchOwedCredits().map((c) => c.length);
      final seen = expectLater(owed, emitsThrough(0));
      await Future<void>.delayed(Duration.zero);
      final sale = (await db.select(db.sales).getSingle()).id;
      await store.deleteSale(sale);
      await seen;
    });
  });

  test('v10 → v11 on a phone in use keeps stock, sales and restocks', () async {
    final dir = await Directory.systemTemp.createTemp('prosperflow_v11');
    final file = File('${dir.path}/app.db');
    addTearDown(() => dir.delete(recursive: true));

    final setup = AppDatabase(NativeDatabase(file));
    final old = DriftStore(setup);
    await old.bindToTrader('trader-a');
    final product = await _addProduct(old);
    await old.addStock(product, 5);
    final sale = await _sell(old, product, qty: 0.5);
    await setup.close();
    // Take v11 back out: what a phone on the Add stock build has.
    final raw = sqlite.sqlite3.open(file.path);
    raw.execute('''
      $undoV13
      DROP TABLE manager_settings;
      DROP TABLE activity_log;
      ALTER TABLE sales DROP COLUMN deleted;
      ALTER TABLE sales DROP COLUMN updated_at;
      CREATE TABLE old_adjustments ("id" TEXT NOT NULL, "product_id" TEXT NOT NULL, "delta" INTEGER NOT NULL, "reason" TEXT NOT NULL, "created_at" INTEGER NOT NULL, "synced" INTEGER NOT NULL DEFAULT 0 CHECK ("synced" IN (0, 1)), PRIMARY KEY ("id"));
      INSERT INTO old_adjustments SELECT * FROM stock_adjustments;
      DROP TABLE stock_adjustments;
      ALTER TABLE old_adjustments RENAME TO stock_adjustments;
      PRAGMA user_version = 10;
    ''');
    raw.dispose();

    final db = AppDatabase(NativeDatabase(file));
    addTearDown(db.close);
    final store = DriftStore(db);
    expect(await _stock(store), 14.5);
    expect((await store.sale(sale))!.total, 800);
    await store.reduceStock(
      productId: product,
      quantity: 0.5,
      reason: StockReduction.damaged,
    );
    expect(await _stock(store), 14);
    await store.deleteSale(sale);
    expect(await _stock(store), 14.5);
    await store.saveManagerPinHash('hash');
    expect(await store.watchManagerPinHash().first, 'hash');
  });

  test('v11 → v12 adds the log to a phone already on manager mode', () async {
    final dir = await Directory.systemTemp.createTemp('prosperflow_v12');
    final file = File('${dir.path}/app.db');
    addTearDown(() => dir.delete(recursive: true));

    final setup = AppDatabase(NativeDatabase(file));
    final old = DriftStore(setup);
    await old.bindToTrader('trader-a');
    final product = await _addProduct(old);
    final sale = await _sell(
      old,
      product,
      method: PaymentMethod.credit,
      customer: 'Chioma',
    );
    await old.saveManagerPinHash('hash');
    await setup.close();
    final raw = sqlite.sqlite3.open(file.path);
    raw.execute('$undoV13 DROP TABLE activity_log; PRAGMA user_version = 11;');
    raw.dispose();

    final db = AppDatabase(NativeDatabase(file));
    addTearDown(db.close);
    final store = DriftStore(db);
    expect(await store.watchManagerPinHash().first, 'hash');
    await store.payInFull(sale);
    final log = await store.watchMoneyHistory(limit: 9).first;
    expect(log.single.title, 'Chioma');
    final sent = await (db.select(
      db.outbox,
    )..where((o) => o.entity.equals('activity'))).get();
    expect(sent.single.op, 'create');
  });

  group('PIN', () {
    test('only the right PIN matches, and the PIN is not in the hash', () {
      final hash = hashManagerPin('4821');
      expect(checkManagerPin('4821', hash), isTrue);
      expect(checkManagerPin('4822', hash), isFalse);
      expect(hash, isNot(contains('4821')));
      expect(hashManagerPin('4821'), isNot(hash));
    });

    test('a hash it cannot read locks rather than opens', () {
      for (final bad in ['', 'x', r'v2$1$AA==$AA==', r'v1$1$???$AA==']) {
        expect(checkManagerPin('4821', bad), isFalse, reason: bad);
      }
    });

    test('waits get longer, stop at 15 minutes, and survive a clock '
        'put back', () {
      final now = DateTime(2026, 12, 23, 12);
      Duration wait(int wrong, {DateTime? at}) =>
          pinWait(PinAttempts(wrong: wrong, lastWrongAt: at ?? now), now);
      expect(wait(4), Duration.zero);
      expect(wait(5), const Duration(minutes: 1));
      expect(wait(7), const Duration(minutes: 4));
      expect(wait(50), const Duration(minutes: 15));
      expect(
        wait(5, at: now.subtract(const Duration(seconds: 61))),
        Duration.zero,
      );
      expect(
        wait(5, at: now.add(const Duration(days: 1))),
        const Duration(minutes: 1),
      );
    });

    test(
      'the lock closes 3 minutes after the PIN, whatever the timer does',
      () {
        var now = DateTime(2026, 12, 23, 12);
        final lock = ManagerLock(now: () => now);
        addTearDown(lock.dispose);
        expect(lock.isUnlocked, isFalse);
        lock.unlock('hash');
        now = now.add(const Duration(minutes: 2, seconds: 59));
        expect(lock.isUnlocked, isTrue);
        now = now.add(const Duration(seconds: 1));
        expect(lock.isUnlocked, isFalse);
        lock.unlock('hash');
        now = now.subtract(const Duration(hours: 1));
        expect(lock.isUnlocked, isFalse);
      },
    );
  });
}
