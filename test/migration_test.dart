import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

import 'package:prosperflow/src/data/db/app_database.dart';
import 'package:prosperflow/src/data/drift_store.dart';
import 'package:prosperflow/src/data/models.dart';
import 'package:prosperflow/src/sync/sync_backend.dart';
import 'package:prosperflow/src/sync/sync_engine.dart';
import 'package:prosperflow/src/telemetry/error_reporter.dart';

/// Hand-written copy of the v2 schema (before sales.unit_cost existed),
/// matching drift's generated DDL: snake_case columns, dateTimes as INTEGER.
const _v2Schema = '''
CREATE TABLE products (
  id TEXT NOT NULL PRIMARY KEY,
  name TEXT NOT NULL,
  unit TEXT NOT NULL,
  stock INTEGER NOT NULL,
  buy_price INTEGER NOT NULL,
  sell_price INTEGER NOT NULL,
  low_stock_threshold INTEGER NOT NULL DEFAULT 10,
  updated_at INTEGER NOT NULL,
  deleted INTEGER NOT NULL DEFAULT 0,
  synced INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE sales (
  id TEXT NOT NULL PRIMARY KEY,
  product_id TEXT NOT NULL,
  qty INTEGER NOT NULL,
  unit_price INTEGER NOT NULL,
  total INTEGER NOT NULL,
  method TEXT NOT NULL,
  fulfilment TEXT NOT NULL,
  customer_name TEXT,
  location TEXT,
  sold_at INTEGER NOT NULL,
  synced INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE expenses (
  id TEXT NOT NULL PRIMARY KEY,
  description TEXT NOT NULL,
  amount INTEGER NOT NULL,
  category TEXT NOT NULL,
  spent_on INTEGER NOT NULL,
  updated_at INTEGER NOT NULL,
  deleted INTEGER NOT NULL DEFAULT 0,
  synced INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE credits (
  sale_id TEXT NOT NULL PRIMARY KEY,
  customer_name TEXT NOT NULL,
  amount INTEGER NOT NULL,
  product TEXT NOT NULL,
  status TEXT NOT NULL,
  sold_at INTEGER NOT NULL,
  paid_at INTEGER,
  updated_at INTEGER NOT NULL,
  synced INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE outbox (
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  entity TEXT NOT NULL,
  entity_id TEXT NOT NULL,
  op TEXT NOT NULL,
  payload_json TEXT NOT NULL,
  created_at INTEGER NOT NULL
);
''';

/// The v6 schema exactly as drift generated it (dumped from a v6 database),
/// before the outbox gained its v7 bookkeeping columns.
const _v6Schema = '''
CREATE TABLE "products" ("id" TEXT NOT NULL, "name" TEXT NOT NULL, "unit" TEXT NOT NULL, "stock" INTEGER NOT NULL, "buy_price" INTEGER NOT NULL, "sell_price" INTEGER NOT NULL, "low_stock_threshold" INTEGER NOT NULL DEFAULT 10, "updated_at" INTEGER NOT NULL, "deleted" INTEGER NOT NULL DEFAULT 0 CHECK ("deleted" IN (0, 1)), "synced" INTEGER NOT NULL DEFAULT 0 CHECK ("synced" IN (0, 1)), PRIMARY KEY ("id"));
CREATE TABLE "sales" ("id" TEXT NOT NULL, "product_id" TEXT NOT NULL, "qty" INTEGER NOT NULL, "unit_price" INTEGER NOT NULL, "unit_cost" INTEGER NULL, "list_price" INTEGER NULL, "total" INTEGER NOT NULL, "method" TEXT NOT NULL, "fulfilment" TEXT NOT NULL, "customer_name" TEXT NULL, "location" TEXT NULL, "sold_at" INTEGER NOT NULL, "synced" INTEGER NOT NULL DEFAULT 0 CHECK ("synced" IN (0, 1)), PRIMARY KEY ("id"));
CREATE TABLE "expenses" ("id" TEXT NOT NULL, "description" TEXT NOT NULL, "amount" INTEGER NOT NULL, "category" TEXT NOT NULL, "spent_on" INTEGER NOT NULL, "updated_at" INTEGER NOT NULL, "deleted" INTEGER NOT NULL DEFAULT 0 CHECK ("deleted" IN (0, 1)), "synced" INTEGER NOT NULL DEFAULT 0 CHECK ("synced" IN (0, 1)), PRIMARY KEY ("id"));
CREATE TABLE "credits" ("sale_id" TEXT NOT NULL, "customer_name" TEXT NOT NULL, "amount" INTEGER NOT NULL, "product" TEXT NOT NULL, "status" TEXT NOT NULL, "sold_at" INTEGER NOT NULL, "paid_at" INTEGER NULL, "updated_at" INTEGER NOT NULL, "synced" INTEGER NOT NULL DEFAULT 0 CHECK ("synced" IN (0, 1)), PRIMARY KEY ("sale_id"));
CREATE TABLE "outbox" ("seq" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, "entity" TEXT NOT NULL, "entity_id" TEXT NOT NULL, "op" TEXT NOT NULL, "payload_json" TEXT NOT NULL, "created_at" INTEGER NOT NULL);
CREATE TABLE "meta" ("key" TEXT NOT NULL, "value" TEXT NOT NULL, PRIMARY KEY ("key"));
CREATE TABLE "stock_adjustments" ("id" TEXT NOT NULL, "product_id" TEXT NOT NULL, "delta" INTEGER NOT NULL, "reason" TEXT NOT NULL, "created_at" INTEGER NOT NULL, "synced" INTEGER NOT NULL DEFAULT 0 CHECK ("synced" IN (0, 1)), PRIMARY KEY ("id"));
''';

/// Accepts every write and records it, in order; the server holds nothing
/// to pull.
class _RecordingBackend implements SyncBackend {
  final applied = <(String, String, Map<String, dynamic>)>[];

  @override
  bool get canPush => true;

  @override
  Future<void> apply(
    String entity,
    String op,
    Map<String, dynamic> payload, {
    required String trader,
  }) async => applied.add((entity, op, payload));

  @override
  Future<PullPage> fetchSince(
    String entity,
    PullCursor? cursor, {
    required String trader,
    int limit = 200,
  }) async => const PullPage(rows: [], cursor: null);
}

class _RecordingReporter implements ErrorReporter {
  @override
  bool get isOn => true;

  final issues = <String>[];

  @override
  Future<void> reportIssue(
    String kind, {
    Object? error,
    StackTrace? stackTrace,
    Map<String, String> tags = const {},
  }) async => issues.add(kind);

  @override
  Future<void> reportCrash(Object error, StackTrace stackTrace) async =>
      issues.add('crash');

  @override
  Future<void> setTrader(String? traderId) async {}
}

void main() {
  test(
    'v2 → v3 migration adds sales.unit_cost and keeps old rows readable',
    () async {
      final dir = await Directory.systemTemp.createTemp(
        'prosperflow_migration',
      );
      final file = File('${dir.path}/app.db');
      addTearDown(() => dir.delete(recursive: true));

      // Build a real v2 database with one pre-migration sale in it.
      final raw = sqlite.sqlite3.open(file.path);
      raw.execute(_v2Schema);
      final soldAt =
          DateTime.now().millisecondsSinceEpoch ~/ 1000; // drift stores seconds
      raw.execute('''
      INSERT INTO products
        (id, name, unit, stock, buy_price, sell_price, updated_at, synced)
      VALUES ('p-legacy', 'Palm Oil (25L)', 'bottles', 10, 6800, 9200,
              $soldAt, 1);
    ''');
      raw.execute('''
      INSERT INTO sales
        (id, product_id, qty, unit_price, total, method, fulfilment,
         sold_at, synced)
      VALUES ('s-legacy', 'p-legacy', 2, 9200, 18400, 'cash', 'walkIn',
              $soldAt, 1);
    ''');
      raw.execute('PRAGMA user_version = 2;');
      raw.dispose();

      // Opening the app database runs onUpgrade 2 → 3.
      final db = AppDatabase(NativeDatabase(file));
      addTearDown(db.close);

      final columns = await db
          .customSelect('PRAGMA table_info(sales)')
          .get()
          .then((rows) => rows.map((r) => r.data['name']).toList());
      expect(columns, contains('unit_cost'));

      // The pre-migration sale survives, with no cost (profit unknowable).
      final legacy = await (db.select(
        db.sales,
      )..where((s) => s.id.equals('s-legacy'))).getSingle();
      expect(legacy.unitCost, isNull);
      expect(legacy.total, 18400);

      // New sales written after the upgrade snapshot the cost.
      final store = DriftStore(db);
      await store.recordSale(
        productId: 'p-legacy',
        qty: 1,
        method: PaymentMethod.cash,
        fulfilment: Fulfilment.walkIn,
      );
      final rows = await (db.select(
        db.sales,
      )..where((s) => s.id.equals('s-legacy').not())).get();
      expect(rows.single.unitCost, 6800);
    },
  );

  test(
    'v3 → v4 migration adds sales.list_price and keeps old rows readable',
    () async {
      final dir = await Directory.systemTemp.createTemp('prosperflow_v4');
      final file = File('${dir.path}/app.db');
      addTearDown(() => dir.delete(recursive: true));

      // A v3 database: the v2 schema plus unit_cost, at user_version 3.
      final v3Schema = _v2Schema.replaceFirst(
        'unit_price INTEGER NOT NULL,',
        'unit_price INTEGER NOT NULL,\n  unit_cost INTEGER,',
      );
      final raw = sqlite.sqlite3.open(file.path);
      raw.execute(v3Schema);
      final soldAt = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      raw.execute('''
      INSERT INTO products
        (id, name, unit, stock, buy_price, sell_price, updated_at, synced)
      VALUES ('p-v3', 'Palm Oil (25L)', 'bottles', 10, 6800, 9200,
              $soldAt, 1);
    ''');
      raw.execute('''
      INSERT INTO sales
        (id, product_id, qty, unit_price, unit_cost, total, method,
         fulfilment, sold_at, synced)
      VALUES ('s-v3', 'p-v3', 1, 9200, 6800, 9200, 'cash', 'walkIn',
              $soldAt, 1);
    ''');
      raw.execute('PRAGMA user_version = 3;');
      raw.dispose();

      final db = AppDatabase(NativeDatabase(file));
      addTearDown(db.close);

      final columns = await db
          .customSelect('PRAGMA table_info(sales)')
          .get()
          .then((rows) => rows.map((r) => r.data['name']).toList());
      expect(columns, contains('list_price'));

      // Pre-v4 sales read back with no list price (sold at normal price).
      final legacy = await (db.select(
        db.sales,
      )..where((s) => s.id.equals('s-v3'))).getSingle();
      expect(legacy.listPrice, isNull);
      expect(legacy.unitCost, 6800);

      // Discounted sales recorded after the upgrade keep the normal price.
      final store = DriftStore(db);
      await store.recordSale(
        productId: 'p-v3',
        qty: 1,
        method: PaymentMethod.cash,
        fulfilment: Fulfilment.walkIn,
        unitPrice: 8700,
      );
      final discounted = await (db.select(
        db.sales,
      )..where((s) => s.id.equals('s-v3').not())).get();
      expect(discounted.single.listPrice, 9200);
      expect(discounted.single.unitPrice, 8700);
    },
  );

  test('v6 → v7 migration adds outbox status columns; queued rows stay '
      'pending', () async {
    final dir = await Directory.systemTemp.createTemp('prosperflow_v7');
    final file = File('${dir.path}/app.db');
    addTearDown(() => dir.delete(recursive: true));

    final raw = sqlite.sqlite3.open(file.path);
    raw.execute(_v6Schema);
    final at = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    raw.execute('''
      INSERT INTO outbox (entity, entity_id, op, payload_json, created_at)
      VALUES ('sale', 's-v6', 'create', '{"id":"s-v6"}', $at);
    ''');
    raw.execute('PRAGMA user_version = 6;');
    raw.dispose();

    final db = AppDatabase(NativeDatabase(file));
    addTearDown(db.close);

    final columns = await db
        .customSelect('PRAGMA table_info(outbox)')
        .get()
        .then((rows) => rows.map((r) => r.data['name']).toSet());
    expect(
      columns,
      containsAll([
        'status',
        'attempts',
        'last_error_code',
        'last_error',
        'last_attempt_at',
        'blocked_by_seq',
      ]),
    );

    final indexes = await db
        .customSelect('PRAGMA index_list(outbox)')
        .get()
        .then((rows) => rows.map((r) => r.data['name']).toSet());
    expect(indexes, contains('outbox_status_seq'));

    // The row queued before the upgrade is untouched and still pending.
    final legacy = await db.select(db.outbox).getSingle();
    expect(legacy.entityId, 's-v6');
    expect(legacy.status, OutboxStatus.pending);
    expect(legacy.attempts, 0);
    expect(legacy.lastErrorCode, isNull);
    expect(legacy.lastError, isNull);
    expect(legacy.lastAttemptAt, isNull);
    expect(legacy.blockedBySeq, isNull);

    // Rows queued after the upgrade start pending too.
    await db
        .into(db.outbox)
        .insert(
          OutboxCompanion.insert(
            entity: 'expense',
            entityId: 'e-v7',
            op: 'create',
            payloadJson: '{}',
            createdAt: DateTime.now(),
          ),
        );
    final statuses = await db
        .select(db.outbox)
        .get()
        .then((rows) => rows.map((r) => r.status).toList());
    expect(statuses, [OutboxStatus.pending, OutboxStatus.pending]);
  });

  test('v6 → v7 on a phone with real data: every sale and credit survives, '
      'and queued work goes out', () async {
    final dir = await Directory.systemTemp.createTemp('prosperflow_v7_data');
    final file = File('${dir.path}/app.db');
    addTearDown(() => dir.delete(recursive: true));

    // A v6 phone mid-day: one sale and one paid credit sale already backed
    // up, then — offline — a cash sale and a credit sale still in the outbox.
    // Rows are written the way the v6 app wrote them: dates as whole seconds
    // in the tables, ISO strings in the outbox payloads.
    final now = DateTime.now();
    final at = now.millisecondsSinceEpoch ~/ 1000;
    final iso = now.toIso8601String();
    String q(Object? v) => v == null
        ? 'NULL'
        : v is String
        ? "'${v.replaceAll("'", "''")}'"
        : '$v';

    final raw = sqlite.sqlite3.open(file.path);
    raw.execute(_v6Schema);
    raw.execute('''
      INSERT INTO meta (key, value) VALUES ('${DriftStore.traderKey}', 'trader-v6');
      INSERT INTO products
        (id, name, unit, stock, buy_price, sell_price, updated_at, synced)
      VALUES ('p-oil', 'Palm Oil (25L)', 'bottles', 10, 6800, 9200, $at, 1);
    ''');

    void sale(
      String id, {
      required int qty,
      required String method,
      String? customer,
      required bool synced,
    }) => raw.execute('''
      INSERT INTO sales
        (id, product_id, qty, unit_price, unit_cost, list_price, total,
         method, fulfilment, customer_name, location, sold_at, synced)
      VALUES (${q(id)}, 'p-oil', $qty, 9200, 6800, NULL, ${9200 * qty},
              ${q(method)}, 'walkIn', ${q(customer)}, NULL, $at,
              ${synced ? 1 : 0});
    ''');

    void credit(
      String saleId, {
      required String customer,
      required int amount,
      required String status,
      required bool synced,
    }) => raw.execute('''
      INSERT INTO credits
        (sale_id, customer_name, amount, product, status, sold_at, paid_at,
         updated_at, synced)
      VALUES (${q(saleId)}, ${q(customer)}, $amount, 'Palm Oil (25L) × 1',
              ${q(status)}, $at, ${status == 'paid' ? at : 'NULL'}, $at,
              ${synced ? 1 : 0});
    ''');

    void queue(String entity, String id, Map<String, Object?> payload) =>
        raw.execute('''
          INSERT INTO outbox (entity, entity_id, op, payload_json, created_at)
          VALUES (${q(entity)}, ${q(id)}, 'create', ${q(jsonEncode(payload))},
                  $at);
        ''');

    Map<String, Object?> salePayload(
      String id, {
      required int qty,
      required String method,
      String? customer,
    }) => {
      'id': id,
      'product_id': 'p-oil',
      'qty': qty,
      'unit_price': 9200,
      'unit_cost': 6800,
      'list_price': null,
      'total': 9200 * qty,
      'method': method,
      'fulfilment': 'walkIn',
      'customer_name': customer,
      'location': null,
      'sold_at': iso,
    };

    // Backed up before the upgrade.
    sale('s-synced', qty: 1, method: 'cash', synced: true);
    sale('s-paid', qty: 1, method: 'credit', customer: 'Bola', synced: true);
    credit(
      's-paid',
      customer: 'Bola',
      amount: 9200,
      status: 'paid',
      synced: true,
    );

    // Recorded offline, still queued.
    sale('s-cash', qty: 2, method: 'cash', synced: false);
    queue('sale', 's-cash', salePayload('s-cash', qty: 2, method: 'cash'));
    sale('s-owed', qty: 1, method: 'credit', customer: 'Ada', synced: false);
    credit(
      's-owed',
      customer: 'Ada',
      amount: 9200,
      status: 'owed',
      synced: false,
    );
    queue(
      'sale',
      's-owed',
      salePayload('s-owed', qty: 1, method: 'credit', customer: 'Ada'),
    );
    queue('credit', 's-owed', {
      'sale_id': 's-owed',
      'customer_name': 'Ada',
      'amount': 9200,
      'product': 'Palm Oil (25L) × 1',
      'status': 'owed',
      'sold_at': iso,
      'updated_at': iso,
    });

    raw.execute('PRAGMA user_version = 6;');
    raw.dispose();

    // Opening the app database runs onUpgrade 6 → 7 (and on to current).
    final db = AppDatabase(NativeDatabase(file));
    addTearDown(db.close);
    expect(
      await db
          .customSelect('PRAGMA user_version')
          .getSingle()
          .then((r) => r.data['user_version']),
      db.schemaVersion,
    );

    Future<void> expectLedgerIntact() async {
      final sales = {for (final s in await db.select(db.sales).get()) s.id: s};
      expect(
        sales.keys,
        unorderedEquals(['s-synced', 's-paid', 's-cash', 's-owed']),
      );
      expect(sales['s-cash']!.total, 18400);
      expect(sales['s-cash']!.qty, 2);
      expect(sales['s-owed']!.customerName, 'Ada');
      expect(sales['s-owed']!.unitCost, 6800);

      final credits = {
        for (final c in await db.select(db.credits).get()) c.saleId: c,
      };
      expect(credits.keys, unorderedEquals(['s-paid', 's-owed']));
      expect(credits['s-paid']!.status, CreditStatus.paid);
      expect(credits['s-paid']!.paidAt, isNotNull);
      expect(credits['s-owed']!.status, CreditStatus.owed);
      expect(credits['s-owed']!.customerName, 'Ada');
      expect(credits['s-owed']!.amount, 9200);
    }

    // (a) Every sale and credit is still there after the upgrade.
    await expectLedgerIntact();

    // (b) The queued rows are pending, in their original order.
    final queued = await (db.select(
      db.outbox,
    )..orderBy([(o) => OrderingTerm.asc(o.seq)])).get();
    expect(queued.map((r) => (r.entity, r.entityId)), [
      ('sale', 's-cash'),
      ('sale', 's-owed'),
      ('credit', 's-owed'),
    ]);
    for (final row in queued) {
      expect(row.status, OutboxStatus.pending);
      expect(row.attempts, 0);
      expect(row.blockedBySeq, isNull);
      expect(row.lastErrorCode, isNull);
    }

    // ...and they go out with the v7 sync engine.
    final backend = _RecordingBackend();
    final reporter = _RecordingReporter();
    final connectivity = StreamController<bool>.broadcast();
    final engine = DriftSyncEngine(
      db,
      backend,
      connectivity: connectivity.stream,
      writeDebounce: const Duration(hours: 1),
      reporter: reporter,
    );
    addTearDown(connectivity.close);
    addTearDown(engine.dispose);

    final result = await engine.syncNow();

    expect(result.failed, isFalse);
    expect(result.setAside, 0);
    expect(result.pushedSales, 2);
    expect(reporter.issues, isEmpty);
    expect(backend.applied.map((a) => (a.$1, a.$2)), [
      ('sale', 'create'),
      ('sale', 'create'),
      ('credit', 'create'),
    ]);
    expect(backend.applied[0].$3['id'], 's-cash');
    expect(backend.applied[0].$3['total'], 18400);
    expect(backend.applied[1].$3['id'], 's-owed');
    expect(backend.applied[2].$3['sale_id'], 's-owed');
    expect(backend.applied[2].$3['customer_name'], 'Ada');

    expect(await db.select(db.outbox).get(), isEmpty);
    expect(engine.state.hasPending, isFalse);
    expect(engine.state.hasStuck, isFalse);
    final unsynced = await db
        .customSelect(
          'SELECT id FROM sales WHERE synced = 0 '
          'UNION ALL SELECT sale_id FROM credits WHERE synced = 0',
        )
        .get();
    expect(unsynced, isEmpty, reason: 'everything pushed is marked synced');

    // Syncing changed nothing in the ledger itself.
    await expectLedgerIntact();
  });

  test('v6 → v8: whole-number sales and stock survive, and half sales then '
      'record as 0.5', () async {
    final dir = await Directory.systemTemp.createTemp('prosperflow_v8');
    final file = File('${dir.path}/app.db');
    addTearDown(() => dir.delete(recursive: true));

    final raw = sqlite.sqlite3.open(file.path);
    raw.execute(_v6Schema);
    final at = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    raw.execute('''
      INSERT INTO products (id, name, unit, stock, buy_price, sell_price,
                            updated_at, synced)
      VALUES ('p', 'Mangyada 75cl', 'bottles', 7, 1200, 1600, $at, 1);
      INSERT INTO stock_adjustments (id, product_id, delta, reason,
                                     created_at, synced)
      VALUES ('a', 'p', 10, 'opening', $at, 1);
      INSERT INTO sales (id, product_id, qty, unit_price, unit_cost, total,
                         method, fulfilment, sold_at, synced)
      VALUES ('s', 'p', 3, 1600, 1200, 4800, 'cash', 'walkIn', $at, 1);
    ''');
    raw.execute('PRAGMA user_version = 6;');
    raw.dispose();

    final db = AppDatabase(NativeDatabase(file));
    addTearDown(db.close);
    final store = DriftStore(db);

    final types = await db
        .customSelect('PRAGMA table_info(sales)')
        .get()
        .then((rows) => {for (final r in rows) r.data['name']: r.data['type']});
    expect(types['qty'], 'REAL');

    final sale = await db.select(db.sales).getSingle();
    expect(sale.qty, 3);
    expect(sale.total, 4800);
    // The rebuild uses today's columns; receipt_id must come out empty, not
    // copied (SQLite would read the missing "receipt_id" as a string).
    expect(sale.receiptId, isNull);
    expect((await store.receiptForSale('s'))!.number, startsWith('R-'));
    final product = await db.select(db.products).getSingle();
    expect(product.stock, 7);

    await store.recordSale(
      productId: 'p',
      qty: 0.5,
      method: PaymentMethod.cash,
      fulfilment: Fulfilment.walkIn,
    );
    final mangyada = (await store.watchProducts().first).single;
    expect(mangyada.stock, 6.5);
    final half = await (db.select(
      db.sales,
    )..where((s) => s.id.isNotValue('s'))).getSingle();
    expect(half.qty, 0.5);
    expect(half.total, 800);
  });

  test('v14 → v15 keeps every sale and unsent change, and fetches sales and '
      'receipts again, for a signed-out account too', () async {
    final dir = await Directory.systemTemp.createTemp('prosperflow_v14');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/app.db');
    final old = AppDatabase(NativeDatabase(file));
    final before = DriftStore(old);
    // One account leaves a sale behind, another is signed in.
    for (final trader in ['trader-a', 'trader-b']) {
      await before.bindToTrader(trader);
      await before.addProduct(
        name: 'SOSA 35cl',
        unit: 'bottles',
        stock: 10,
        buyPrice: 300,
        sellPrice: 500,
      );
      await before.recordSale(
        productId: (await old.select(old.products).getSingle()).id,
        qty: 0.5,
        method: PaymentMethod.credit,
        fulfilment: Fulfilment.walkIn,
        customerName: 'Musa',
        paidNow: 50,
      );
      for (final entity in ['product', 'sale', 'receipt']) {
        await old
            .into(old.meta)
            .insert(
              MetaCompanion.insert(key: 'cursor:$trader:$entity', value: 'x'),
            );
      }
    }
    await old.close();

    final raw = sqlite.sqlite3.open(file.path);
    raw.execute('''
      ALTER TABLE sales DROP COLUMN second_method;
      ALTER TABLE sales DROP COLUMN second_amount;
      ALTER TABLE receipts DROP COLUMN item_count;
      PRAGMA user_version = 14;
    ''');
    // What the old build set aside has none of the new columns either.
    final held = jsonDecode(
      raw
              .select("SELECT value FROM meta WHERE key = 'held:trader-a'")
              .single['value']
          as String,
    );
    for (final row in held['tables']['sales'] as List) {
      (row as Map)
        ..remove('second_method')
        ..remove('second_amount');
    }
    for (final row in held['tables']['receipts'] as List) {
      (row as Map).remove('item_count');
    }
    raw.execute("UPDATE meta SET value = ? WHERE key = 'held:trader-a'", [
      jsonEncode(held),
    ]);
    raw.dispose();

    final db = AppDatabase(NativeDatabase(file));
    addTearDown(db.close);
    final store = DriftStore(db);
    for (final trader in ['trader-b', 'trader-a']) {
      await store.bindToTrader(trader);
      final sale = await db.select(db.sales).getSingle();
      expect((sale.qty, sale.total, sale.paidNow), (0.5, 250, 50));
      expect((sale.secondMethod, sale.secondAmount), (null, null));
      expect((await db.select(db.receipts).getSingle()).itemCount, isNull);
      expect((await store.watchOwedCredits().first).single.balance, 200);
      expect(
        (await db.select(db.outbox).get()).map((o) => o.entity),
        containsAll(['product', 'receipt', 'sale', 'credit']),
      );
      final cursors = await (db.select(
        db.meta,
      )..where((m) => m.key.like('cursor:%'))).get();
      expect(cursors.map((m) => m.key), ['cursor:$trader:product']);
      expect(await store.watchArriving().first, 0);
    }
  });

  group('an upgrade that stopped half way', () {
    /// A phone on v12 with a sale, a debt and unsent changes. Built by taking
    /// today's schema back to what v12 had.
    Future<File> v12Phone() async {
      final dir = await Directory.systemTemp.createTemp('prosperflow_v12');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/app.db');

      final db = AppDatabase(NativeDatabase(file));
      final store = DriftStore(db);
      await store.bindToTrader('trader-1');
      await store.addProduct(
        name: 'Palm Oil (25L)',
        unit: 'bottles',
        stock: 10,
        buyPrice: 6800,
        sellPrice: 9200,
      );
      final product = await db.select(db.products).getSingle();
      await store.recordSale(
        productId: product.id,
        qty: 2,
        method: PaymentMethod.credit,
        fulfilment: Fulfilment.walkIn,
        customerName: 'Musa',
      );
      await db.close();

      final raw = sqlite.sqlite3.open(file.path);
      raw.execute('''
        DROP TABLE credit_payments;
        ALTER TABLE credits DROP COLUMN customer_phone;
        ALTER TABLE sales DROP COLUMN paid_now;
        ALTER TABLE sales DROP COLUMN paid_now_method;
        INSERT INTO meta (key, value) VALUES ('cursor:trader-1:sale', 'x');
        PRAGMA user_version = 12;
      ''');
      raw.dispose();
      return file;
    }

    int versionOf(File file) {
      final raw = sqlite.sqlite3.open(file.path);
      final version = raw.select('PRAGMA user_version').first.values.first;
      raw.dispose();
      return version! as int;
    }

    /// Opens [file] the way startup does and checks nothing was lost.
    Future<void> expectOpens(File file) async {
      final db = AppDatabase(NativeDatabase(file));
      addTearDown(db.close);
      await DriftStore(db).bindToTrader('trader-1');

      final sale = await db.select(db.sales).getSingle();
      expect(sale.total, 18400);
      expect(sale.synced, isFalse);
      final credit = await db.select(db.credits).getSingle();
      expect(credit.amount, 18400);
      expect(credit.customerName, 'Musa');
      final queued = await db.select(db.outbox).get();
      expect(queued.map((o) => o.entity), containsAll(['sale', 'credit']));
      expect(await db.select(db.creditPayments).get(), isEmpty);
      final cursors = await (db.select(
        db.meta,
      )..where((m) => m.key.like('cursor:%'))).get();
      expect(cursors, isEmpty);
      expect(versionOf(file), 15);
    }

    // What the 27 Dec build ran from v12, in its order, each step kept as soon
    // as it finished.
    const steps = [
      'CREATE TABLE credit_payments (id TEXT NOT NULL, '
          'sale_id TEXT NOT NULL, amount INTEGER NOT NULL, '
          "method TEXT NOT NULL DEFAULT 'cash', phone TEXT NOT NULL, "
          'paid_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, '
          'deleted INTEGER NOT NULL DEFAULT 0, '
          'synced INTEGER NOT NULL DEFAULT 0, PRIMARY KEY (id))',
      'ALTER TABLE credits ADD COLUMN customer_phone TEXT NULL',
      'ALTER TABLE sales ADD COLUMN paid_now INTEGER NULL',
      "DELETE FROM meta WHERE key LIKE 'cursor:%'",
      'ALTER TABLE sales ADD COLUMN paid_now_method TEXT NULL',
    ];

    for (var done = 0; done <= steps.length; done++) {
      test('opens after $done of ${steps.length} steps', () async {
        final file = await v12Phone();
        final raw = sqlite.sqlite3.open(file.path);
        steps.take(done).forEach(raw.execute);
        raw.dispose();

        await expectOpens(file);
      });
    }

    test('opens after an older build was put back over it, and keeps what '
        'the newer one had saved', () async {
      final file = await v12Phone();
      final upgraded = AppDatabase(NativeDatabase(file));
      await upgraded.customStatement("UPDATE sales SET paid_now = 5000");
      await upgraded.close();
      // An older build finds nothing to upgrade and writes its own version.
      final raw = sqlite.sqlite3.open(file.path);
      raw.execute('PRAGMA user_version = 12');
      raw.dispose();

      await expectOpens(file);
      final db = AppDatabase(NativeDatabase(file));
      addTearDown(db.close);
      expect((await db.select(db.sales).getSingle()).paidNow, 5000);
    });

    for (final version in [7, 8, 9]) {
      test('a receipts table left behind gains its product count, from '
          'v$version', () async {
        final file = await v12Phone();
        final raw = sqlite.sqlite3.open(file.path);
        raw.execute('''
          ALTER TABLE receipts DROP COLUMN item_count;
          PRAGMA user_version = $version;
        ''');
        raw.dispose();

        final db = AppDatabase(NativeDatabase(file));
        addTearDown(db.close);
        expect((await db.select(db.receipts).getSingle()).itemCount, isNull);
      });
    }

    test('a v13 payments table left behind gains its method', () async {
      final file = await v12Phone();
      final raw = sqlite.sqlite3.open(file.path);
      raw.execute(
        steps.first.replaceFirst("method TEXT NOT NULL DEFAULT 'cash', ", ''),
      );
      raw.dispose();

      await expectOpens(file);
    });

    test('a step that fails undoes the ones before it', () async {
      final file = await v12Phone();
      final raw = sqlite.sqlite3.open(file.path);
      // Stops v13 at its last step, after its table and columns.
      raw.execute('''
        CREATE TRIGGER stop BEFORE DELETE ON meta
        BEGIN SELECT RAISE(ABORT, 'storage full'); END;
      ''');
      raw.dispose();

      final db = AppDatabase(NativeDatabase(file));
      await expectLater(
        DriftStore(db).bindToTrader('trader-1'),
        throwsA(anything),
      );
      await db.close();

      final after = sqlite.sqlite3.open(file.path);
      expect(
        after.select(
          "SELECT 1 FROM sqlite_master WHERE name = "
          "'credit_payments'",
        ),
        isEmpty,
      );
      expect(
        after.select(
          "SELECT 1 FROM pragma_table_info('credits') "
          "WHERE name = 'customer_phone'",
        ),
        isEmpty,
      );
      after.execute('DROP TRIGGER stop');
      after.dispose();
      expect(versionOf(file), 12);

      await expectOpens(file);
    });
  });
}
