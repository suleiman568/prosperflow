import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

import 'package:prosperflow/src/data/data_store.dart';
import 'package:prosperflow/src/data/db/app_database.dart';
import 'package:prosperflow/src/data/drift_store.dart';
import 'package:prosperflow/src/data/memory_store.dart';
import 'package:prosperflow/src/data/models.dart';
import 'package:prosperflow/src/receipts/receipt_number.dart';
import 'package:prosperflow/src/sync/pull_ingest.dart';
import 'package:prosperflow/src/sync/sync_backend.dart';
import 'package:prosperflow/src/sync/sync_engine.dart';
import 'package:prosperflow/src/telemetry/error_reporter.dart';
import 'package:prosperflow/src/utils/dates.dart';

import 'helpers.dart';

/// Shape of a receipt number: 4-character code, dash, at least 4 digits.
final _numberPattern = RegExp(
  '^[$receiptCodeAlphabet]{$receiptCodeLength}-[0-9]{4,}\$',
);

Future<String> _addProduct(
  DriftStore store, {
  String name = 'Mangyada 75cl',
  int sellPrice = 1600,
}) async {
  await store.addProduct(
    name: name,
    unit: 'bottles',
    stock: 20,
    buyPrice: 1200,
    sellPrice: sellPrice,
  );
  return (await store.watchProducts().first)
      .firstWhere((p) => p.name == name)
      .id;
}

class _Backend implements SyncBackend {
  _Backend(this.refuse);

  final bool Function(String entity, Map<String, dynamic> payload) refuse;
  final applied = <String>[];

  @override
  bool get canPush => true;

  @override
  Future<void> apply(
    String entity,
    String op,
    Map<String, dynamic> payload, {
    required String trader,
  }) async {
    if (refuse(entity, payload)) throw WriteRefused('${entity}s', '?');
    applied.add(entity);
  }

  @override
  Future<PullPage> fetchSince(
    String entity,
    PullCursor? cursor, {
    required String trader,
    int limit = 200,
  }) async => const PullPage(rows: [], cursor: null);
}

void main() {
  group('receipt numbers', () {
    test('format as CODE-0001 and grow past 9999 without wrapping', () {
      expect(formatReceiptNumber('7K3F', 1), '7K3F-0001');
      expect(formatReceiptNumber('7K3F', 42), '7K3F-0042');
      expect(formatReceiptNumber('7K3F', 12345), '7K3F-12345');
    });

    test('device codes avoid look-alike characters', () {
      final rng = Random(7);
      for (var i = 0; i < 500; i++) {
        final code = newReceiptDeviceCode(rng);
        expect(code, hasLength(receiptCodeLength));
        expect(code, isNot(matches(RegExp('[01OIL]'))));
      }
    });

    test('old sales get the same number on every phone', () {
      const saleId = '3f9a21c4-0000-4000-8000-000000000001';
      expect(legacyReceiptNumber(saleId), 'R-3F9A21');
      expect(legacyReceiptNumber(saleId), legacyReceiptNumber(saleId));
    });
  });

  group('receipt totals', () {
    Receipt receipt(List<ReceiptLine> lines, {int paid = 0}) => Receipt(
      id: 'r',
      number: 'AAAA-0001',
      soldAt: lagosMoment(2026, 12, 19, 16, 12),
      method: PaymentMethod.cash,
      amountPaid: paid,
      paidBy: {PaymentMethod.cash: paid},
      lines: lines,
    );

    test('half quantities, a discount, subtotal and total add up', () {
      final r = receipt([
        const ReceiptLine(
          name: 'Mangyada 75cl',
          qty: 0.5,
          unitPrice: 1600,
          total: 800,
        ),
        // Sold at ₦1,500 instead of ₦1,600.
        const ReceiptLine(
          name: 'Mangyada 75cl',
          qty: 2,
          unitPrice: 1500,
          listPrice: 1600,
          total: 3000,
        ),
      ], paid: 3800);
      expect(r.subtotal, 800 + 3200);
      expect(r.discount, 200);
      expect(r.total, 3800);
      expect(r.balance, 0);
    });

    test('a credit sale owes the whole total', () {
      final r = receipt([
        const ReceiptLine(name: 'Oil', qty: 1, unitPrice: 14500, total: 14500),
      ]);
      expect(r.balance, 14500);
    });
  });

  group('DriftStore', () {
    late AppDatabase db;
    late DriftStore store;

    setUp(() async {
      db = AppDatabase(NativeDatabase.memory());
      store = DriftStore(db);
      await store.bindToTrader('trader-a');
    });

    tearDown(() => db.close());

    Future<String> sell(
      String productId, {
      double qty = 1,
      PaymentMethod method = PaymentMethod.cash,
      int? unitPrice,
    }) => store.recordSale(
      productId: productId,
      qty: qty,
      method: method,
      fulfilment: Fulfilment.walkIn,
      unitPrice: unitPrice,
      customerName: method == PaymentMethod.credit ? 'Ada' : null,
    );

    test(
      'every sale gets a numbered receipt, counting up on this phone',
      () async {
        final product = await _addProduct(store);

        final first = await store.receipt(await sell(product));
        final second = await store.receipt(await sell(product, qty: 0.5));

        expect(first!.number, matches(_numberPattern));
        expect(first.number, endsWith('-0001'));
        expect(second!.number, endsWith('-0002'));
        // Same phone, same code.
        expect(second.number.split('-').first, first.number.split('-').first);

        expect(second.lines.single.qty, 0.5);
        expect(second.lines.single.total, 800);
        expect(second.total, 800);
        expect(second.amountPaid, 800);
        expect(second.balance, 0);
      },
    );

    Future<void> giveCode(AppDatabase on, String code) => on
        .into(on.meta)
        .insert(
          MetaCompanion.insert(key: DriftStore.receiptCodeKey, value: code),
        );

    Future<String> firstNumberOn(DriftStore on) async {
      final id = await on.recordSale(
        productId: await _addProduct(on),
        qty: 1,
        method: PaymentMethod.cash,
        fulfilment: Fulfilment.walkIn,
      );
      return (await on.receipt(id))!.number;
    }

    test('a phone picks a code once and keeps it', () async {
      final product = await _addProduct(store);
      final a = await store.receipt(await sell(product));
      final code = await (db.select(
        db.meta,
      )..where((m) => m.key.equals(DriftStore.receiptCodeKey))).getSingle();
      expect(code.value, matches(RegExp('^[$receiptCodeAlphabet]{4}\$')));
      expect(a!.number, '${code.value}-0001');
    });

    test(
      'two phones with different codes never issue the same number',
      () async {
        final otherDb = AppDatabase(NativeDatabase.memory());
        addTearDown(otherDb.close);
        final other = DriftStore(otherDb);
        await other.bindToTrader('trader-a');
        await giveCode(db, 'AAAA');
        await giveCode(otherDb, 'BBBB');

        // Both are the first receipt on their phone, and still differ.
        expect(await firstNumberOn(store), 'AAAA-0001');
        expect(await firstNumberOn(other), 'BBBB-0001');
      },
    );

    test('two phones that drew the same code still both save their sales: '
        'the rare duplicate number is allowed, never refused', () async {
      final otherDb = AppDatabase(NativeDatabase.memory());
      addTearDown(otherDb.close);
      final other = DriftStore(otherDb);
      await other.bindToTrader('trader-a');
      await giveCode(db, 'CCCC');
      await giveCode(otherDb, 'CCCC');

      expect(await firstNumberOn(store), 'CCCC-0001');
      expect(await firstNumberOn(other), 'CCCC-0001');
      expect(await db.select(db.sales).get(), hasLength(1));
      expect(await otherDb.select(otherDb.sales).get(), hasLength(1));
    });

    test(
      'a discounted sale shows the normal price and one discount line',
      () async {
        final product = await _addProduct(store);
        final r = await store.receipt(
          await sell(product, qty: 2, unitPrice: 1500),
        );

        expect(r!.lines.single.shownPrice, 1600);
        expect(r.subtotal, 3200);
        expect(r.discount, 200);
        expect(r.total, 3000);
      },
    );

    test(
      'a credit receipt records nothing paid and the whole balance owed',
      () async {
        final product = await _addProduct(store);
        final r = await store.receipt(
          await sell(product, method: PaymentMethod.credit),
        );

        expect(r!.isCredit, isTrue);
        expect(r.customerName, 'Ada');
        expect(r.amountPaid, 0);
        expect(r.balance, 1600);
      },
    );

    test(
      'the receipt is queued before its sale, and the sale names it',
      () async {
        final product = await _addProduct(store);
        final receiptId = await sell(product);

        final rows = await (db.select(
          db.outbox,
        )..orderBy([(o) => OrderingTerm.asc(o.seq)])).get();
        final receiptRow = rows.indexWhere((r) => r.entity == 'receipt');
        final saleRow = rows.indexWhere((r) => r.entity == 'sale');
        expect(receiptRow, lessThan(saleRow));

        final receiptPayload =
            jsonDecode(rows[receiptRow].payloadJson) as Map<String, dynamic>;
        expect(receiptPayload['id'], receiptId);
        expect(receiptPayload['receipt_no'], matches(_numberPattern));
        expect(receiptPayload['amount_paid'], 1600);
        final salePayload =
            jsonDecode(rows[saleRow].payloadJson) as Map<String, dynamic>;
        expect(salePayload['receipt_id'], receiptId);
      },
    );

    test('receiptForSale finds the receipt a sale is printed on', () async {
      final product = await _addProduct(store);
      final receiptId = await sell(product);
      final sale = await db.select(db.sales).getSingle();

      final r = await store.receiptForSale(sale.id);
      expect(r!.id, receiptId);
      expect(await store.receiptForSale('no-such-sale'), isNull);
    });

    test('a sale from before receipts gets a number from its own id', () async {
      final product = await _addProduct(store);
      const saleId = '3f9a21c4-0000-4000-8000-000000000009';
      await db
          .into(db.sales)
          .insert(
            SalesCompanion.insert(
              id: saleId,
              productId: product,
              qty: 1,
              unitPrice: 1600,
              total: 1600,
              method: PaymentMethod.credit,
              fulfilment: Fulfilment.walkIn,
              customerName: const Value('Ngozi'),
              soldAt: lagosMoment(2026, 12, 1),
            ),
          );

      final r = await store.receiptForSale(saleId);
      expect(r!.number, 'R-3F9A21');
      expect(r.lines.single.name, 'Mangyada 75cl');
      expect(r.amountPaid, 0);
      expect(r.balance, 1600);
    });

    test('a different trader signing in wipes receipts but keeps the '
        "phone's code and counter", () async {
      final product = await _addProduct(store);
      final before = await store.receipt(await sell(product));

      await store.bindToTrader('trader-b');
      expect(await db.select(db.receipts).get(), isEmpty);

      final after = await store.receipt(await sell(await _addProduct(store)));
      expect(after!.number.split('-').first, before!.number.split('-').first);
      expect(after.number, endsWith('-0002'));
    });

    test(
      "a pulled sale prints with the other phone's receipt number",
      () async {
        final product = await _addProduct(store);
        final ingest = PullIngest(db, store);
        const receiptId = '00000000-0000-4000-8000-00000000aaaa';
        const saleId = '00000000-0000-4000-8000-00000000bbbb';

        await ingest.apply('receipt', [
          {
            'id': receiptId,
            'receipt_no': 'ZZ9Q-0007',
            'amount_paid': 3200,
            'sold_at': '2026-12-19T15:12:00.000Z',
          },
        ], trader: 'trader-a');
        await ingest.apply('sale', [
          {
            'id': saleId,
            'product_id': product,
            'qty': 2,
            'unit_price': 1600,
            'total': 3200,
            'method': 'transfer',
            'fulfilment': 'walkIn',
            'sold_at': '2026-12-19T15:12:00.000Z',
            'receipt_id': receiptId,
          },
        ], trader: 'trader-a');

        final r = await store.receiptForSale(saleId);
        expect(r!.number, 'ZZ9Q-0007');
        expect(r.method, PaymentMethod.transfer);
        expect(r.total, 3200);
        final row = await db.select(db.receipts).getSingle();
        expect(row.synced, isTrue);
      },
    );

    test('a sale whose receipt has not arrived yet shows no receipt, not a '
        'made-up number', () async {
      final product = await _addProduct(store);
      final ingest = PullIngest(db, store);
      const saleId = '00000000-0000-4000-8000-00000000cccc';
      await ingest.apply('sale', [
        {
          'id': saleId,
          'product_id': product,
          'qty': 1,
          'unit_price': 1600,
          'total': 1600,
          'method': 'cash',
          'fulfilment': 'walkIn',
          'sold_at': '2026-12-19T15:12:00.000Z',
          'receipt_id': '00000000-0000-4000-8000-00000000dddd',
        },
      ], trader: 'trader-a');

      expect(await store.receiptForSale(saleId), isNull);
    });

    test(
      'a sale waits behind its receipt if the server refuses the receipt',
      () async {
        final product = await _addProduct(store);
        await sell(product);
        final connectivity = StreamController<bool>.broadcast();
        addTearDown(connectivity.close);
        final backend = _Backend((entity, _) => entity == 'receipt');
        final engine = DriftSyncEngine(
          db,
          backend,
          connectivity: connectivity.stream,
          writeDebounce: const Duration(hours: 1),
          reporter: const NoopErrorReporter(),
        );
        addTearDown(engine.dispose);

        await engine.syncNow();

        expect(backend.applied, isNot(contains('sale')));
        final rows = await db.select(db.outbox).get();
        final receipt = rows.firstWhere((r) => r.entity == 'receipt');
        final sale = rows.firstWhere((r) => r.entity == 'sale');
        expect(receipt.status, OutboxStatus.stuck);
        expect(sale.status, OutboxStatus.blocked);
        expect(sale.blockedBySeq, receipt.seq);
      },
    );
  });

  test('v8 → v9 on a phone with sales: old sales keep working and get an '
      'R- number, new sales get a real receipt', () async {
    final dir = await Directory.systemTemp.createTemp('prosperflow_v9');
    final file = File('${dir.path}/app.db');
    addTearDown(() => dir.delete(recursive: true));

    // Build today's schema, then take v9 back out: what a phone on the
    // half-bottle build has.
    final setup = AppDatabase(NativeDatabase(file));
    final store = DriftStore(setup);
    await store.bindToTrader('trader-a');
    final product = await _addProduct(store);
    await setup.close();
    const oldSaleId = 'abc12300-0000-4000-8000-000000000001';
    final raw = sqlite.sqlite3.open(file.path);
    final at = lagosMoment(2026, 12, 18).millisecondsSinceEpoch ~/ 1000;
    raw.execute('''
      $undoV13
      DROP TABLE receipts;
      DROP TABLE business_profiles;
      DROP TABLE manager_settings;
      DROP TABLE activity_log;
      ALTER TABLE sales DROP COLUMN receipt_id;
      ALTER TABLE sales DROP COLUMN deleted;
      ALTER TABLE sales DROP COLUMN updated_at;
      INSERT INTO sales (id, product_id, qty, unit_price, unit_cost, total,
                         method, fulfilment, sold_at, synced)
      VALUES ('$oldSaleId', '$product', 0.5, 1600, 1200, 800, 'cash',
              'walkIn', $at, 1);
      PRAGMA user_version = 8;
    ''');
    raw.dispose();

    final db = AppDatabase(NativeDatabase(file));
    addTearDown(db.close);
    final upgraded = DriftStore(db);

    final old = await upgraded.receiptForSale(oldSaleId);
    expect(old!.number, 'R-ABC123');
    expect(old.total, 800);
    expect(old.lines.single.qty, 0.5);

    final fresh = await upgraded.receipt(
      await upgraded.recordSale(
        productId: product,
        qty: 1,
        method: PaymentMethod.cash,
        fulfilment: Fulfilment.walkIn,
      ),
    );
    expect(fresh!.number, endsWith('-0001'));
  });

  test('a refusal hitting every sale is server-wide even though each '
      "sale's receipt goes through", () async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final store = DriftStore(db);
    await store.bindToTrader('trader-a');
    final product = await _addProduct(store);
    await (db.delete(db.outbox)).go(); // only the sales matter here
    for (var i = 0; i < 3; i++) {
      await store.recordSale(
        productId: product,
        qty: 1,
        method: PaymentMethod.cash,
        fulfilment: Fulfilment.walkIn,
      );
    }
    final connectivity = StreamController<bool>.broadcast();
    addTearDown(connectivity.close);
    // e.g. a broken policy on sales: receipts get in, every sale is refused.
    final backend = _Backend((entity, _) => entity == 'sale');
    final engine = DriftSyncEngine(
      db,
      backend,
      connectivity: connectivity.stream,
      writeDebounce: const Duration(hours: 1),
      reporter: const NoopErrorReporter(),
    );
    addTearDown(engine.dispose);

    final result = await engine.syncNow();

    expect(result.failed, isTrue);
    // Nothing set aside: once the server is fixed, every sale goes out.
    final sales = (await db.select(db.outbox).get()).where(
      (r) => r.entity == 'sale',
    );
    expect(sales, hasLength(3));
    expect(sales.map((r) => r.status), everyElement(OutboxStatus.pending));
  });

  group('MemoryStore', () {
    test('prints the same receipt shape as the device store', () async {
      final store = MemoryStore(
        products: const [
          Product(
            id: 'p',
            name: 'Mangyada 75cl',
            unit: 'bottles',
            stock: 10,
            buyPrice: 1200,
            sellPrice: 1600,
          ),
        ],
      );
      final id = await store.recordSale(
        productId: 'p',
        qty: 0.5,
        method: PaymentMethod.cash,
        fulfilment: Fulfilment.walkIn,
      );
      final r = await store.receipt(id);
      expect(r!.number, endsWith('-0001'));
      expect(r.total, 800);
      expect(r.amountPaid, 800);

      final saleId = (await store.exportBundle(
        ReportPeriod.all,
      )).sales.single.id;
      expect((await store.receiptForSale(saleId))!.id, id);
    });
  });
}
