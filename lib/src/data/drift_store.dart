import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import 'baskets.dart';
import 'data_store.dart';
import 'db/app_database.dart';
import 'models.dart';
import '../receipts/receipt_builder.dart';
import '../receipts/receipt_number.dart';
import '../utils/qty.dart';
import '../utils/dates.dart';

/// Drift/SQLite-backed [DataStore] — the production implementation.
/// Every mutation runs in a transaction and appends to the outbox so the
/// sync engine can push it later (Backend Plan §5).
class DriftStore implements DataStore {
  DriftStore(this.db);

  final AppDatabase db;
  final _uuid = const Uuid();

  /// Meta key holding the trader this database belongs to.
  static const traderKey = 'trader_id';

  /// Prefix of the per-entity pull cursors the sync engine keeps in `meta`.
  /// Named here rather than in the engine because binding a new trader has to
  /// clear them, and the two must agree on what to look for.
  static const cursorKeyPrefix = 'cursor:';

  /// Prefix of the per-trader marker saying this device has finished bringing
  /// that trader's ledger down at least once.
  ///
  /// Absence is what the app reads as "still restoring", so it must survive a
  /// restart: a trader who closes the app mid-restore and reopens it should be
  /// told their data is still coming, not that they have none.
  static const restoreKeyPrefix = 'restored:';

  /// Meta key holding this phone's receipt code ("7K3F"). Picked once and
  /// kept for the life of the install; it is about the phone, not the
  /// trader, so binding a new trader leaves it alone.
  static const receiptCodeKey = 'receipt_device_code';

  /// Meta key holding the last receipt sequence number this phone issued.
  static const receiptSeqKey = 'receipt_seq';

  /// Meta key holding this phone's name in the history. About the phone, not
  /// the trader, like [receiptCodeKey].
  static const phoneNameKey = 'phone_name';

  /// Prefix of the ledgers set aside for traders who signed out, or were
  /// replaced, with records still unsent. See [_setAside].
  static const heldKeyPrefix = 'held:';

  /// Meta key holding wrong manager PIN entries, as "count|time".
  static const pinAttemptsKey = 'pin_attempts';

  /// The trader this database currently belongs to, or null while it is
  /// unclaimed.
  ///
  /// Static, and taking the database, because the sync engine needs it as
  /// much as the store does: every write the engine makes has to be
  /// attributed to the trader it started under. Read it inside the same
  /// transaction as the write it guards — checking first and writing after
  /// leaves a gap for a sign-in to land in.
  static Future<String?> ownerOf(AppDatabase db) async {
    final row = await (db.select(
      db.meta,
    )..where((m) => m.key.equals(traderKey))).getSingleOrNull();
    return row?.value;
  }

  /// Recomputes a product's stock from its events: everything put in, minus
  /// everything sold.
  ///
  /// products.stock is a cache, not a fact. Keeping exactly one writer means
  /// it cannot drift from the events, and it stays a local read convenience —
  /// it is never pushed and never pulled, because an absolute total is the
  /// thing that cannot merge across devices.
  ///
  /// Public because the sync layer calls it too: pulling a sale or an
  /// adjustment made on another device changes the events this derives from.
  Future<void> recomputeStock(String productId) async {
    // Clamped at zero: overselling means the books are already wrong, and the
    // trader is better served by a floor than by a negative count. The events
    // still record what actually happened.
    final row = await db
        .customSelect(
          'SELECT MAX(0, '
          '(SELECT COALESCE(SUM(delta), 0) FROM stock_adjustments '
          ' WHERE product_id = ?1) - '
          '(SELECT COALESCE(SUM(qty), 0) FROM sales '
          ' WHERE product_id = ?1 AND deleted = 0)'
          ') AS n',
          variables: [Variable<String>(productId)],
          readsFrom: {db.stockAdjustments, db.sales},
        )
        .getSingle();
    await (db.update(db.products)..where((p) => p.id.equals(productId))).write(
      ProductsCompanion(stock: Value(roundQty(row.read<double>('n')))),
    );
  }

  /// Re-derives every product's cached stock from its events, in one
  /// statement.
  ///
  /// The cache is a function of rows this device already holds, so this can
  /// always be recomputed from scratch and never needs to know what changed.
  /// That is what makes it safe to run after a sync that died half-way: a
  /// repair which has to be told what to repair is one that can be skipped,
  /// and a skipped repair leaves a product reading zero with no later event
  /// to rescue it.
  Future<void> reconcileStock() async {
    await db.customUpdate(
      'UPDATE products SET stock = MAX(0, '
      '(SELECT COALESCE(SUM(delta), 0) FROM stock_adjustments '
      ' WHERE product_id = products.id) - '
      '(SELECT COALESCE(SUM(qty), 0) FROM sales '
      ' WHERE product_id = products.id AND deleted = 0)'
      ')',
      updates: {db.products},
      updateKind: UpdateKind.update,
    );
  }

  @override
  Future<void> bindToTrader(String traderId) async {
    final owner = await ownerOf(db);
    if (owner == traderId) return;

    await db.transaction(() async {
      if (owner != null) {
        // A different trader. Their ledger must not be readable here, and
        // their queued mutations must never be pushed under the new session:
        // row-level security would refuse them, and a refused update is
        // indistinguishable from a successful one over the wire. So whatever
        // they never backed up is set aside until they sign in here again.
        await _setAside(owner);
        await db.delete(db.outbox).go();
        await db.delete(db.credits).go();
        await db.delete(db.creditPayments).go();
        await db.delete(db.sales).go();
        await db.delete(db.expenses).go();
        await db.delete(db.stockAdjustments).go();
        await db.delete(db.products).go();
        await db.delete(db.receipts).go();
        await db.delete(db.businessProfiles).go();
        await db.delete(db.managerSettings).go();
        await db.delete(db.activityLog).go();
        await (db.delete(
          db.meta,
        )..where((m) => m.key.equals(pinAttemptsKey))).go();
        // The pull cursors have to go with the data they describe. They say
        // "this device has everything up to here", which was true of the
        // previous trader's ledger and says nothing about this one's. Left in
        // place, the first pull resumes from a watermark it never reached and
        // skips every row the new trader wrote before it — on a stall that has
        // been trading a while, that is most of their history, silently.
        await (db.delete(
          db.meta,
        )..where((m) => m.key.like('$cursorKeyPrefix%'))).go();
        // The restore markers go with them, for the same reason and one more:
        // a trader whose ledger was just wiped from this phone is owed a fresh
        // restore if they ever sign back in. Their old marker would say the
        // device already has their data and leave them looking at an empty
        // ledger described as empty.
        await (db.delete(
          db.meta,
        )..where((m) => m.key.like('$restoreKeyPrefix%'))).go();
      }
      await db
          .into(db.meta)
          .insertOnConflictUpdate(
            MetaCompanion.insert(key: traderKey, value: traderId),
          );
      await _bringBack(traderId);
    });
  }

  /// The tables that hold a trader's ledger, all of them cleared when the
  /// phone changes hands.
  List<TableInfo<Table, dynamic>> get _ledgerTables => [
    db.outbox,
    db.credits,
    db.creditPayments,
    db.sales,
    db.expenses,
    db.stockAdjustments,
    db.products,
    db.receipts,
    db.businessProfiles,
    db.managerSettings,
    db.activityLog,
  ];

  /// The rows of `meta` that belong with [owner]'s ledger. The rest is about
  /// the phone, or is [managerCheckedKey]: a PIN may be set on another phone
  /// while this one is away, so "there is none" has to be asked again.
  static bool _isLedgerMeta(String key, String owner) =>
      key != managerCheckedKey(owner) &&
      (key == pinAttemptsKey ||
          key.startsWith(cursorKeyPrefix) ||
          key.startsWith(restoreKeyPrefix));

  /// Keeps [owner]'s ledger in one `meta` row if any of it is still unsent.
  ///
  /// The whole ledger rather than only the queue, so that what comes back is
  /// exactly what they left: a sale the server refused still shows as a sale,
  /// and the pull cursors still describe the rows beside them. With nothing
  /// unsent the server has it all, and the next sign-in pulls it down.
  ///
  /// Rows are kept as SQLite holds them, by column name, so they still fit
  /// after an update that adds columns. An update that rewrites existing
  /// values has to rewrite them here as well.
  Future<void> _setAside(String owner) async {
    final unsent = await _unsentOf(owner);
    if (unsent == null) return;
    final meta = await db.select(db.meta).get();
    final kept = {
      'sales': unsent.sales,
      'changes': unsent.changes,
      'shop': unsent.shopName,
      'schema': db.schemaVersion,
      'meta': {
        for (final row in meta)
          if (_isLedgerMeta(row.key, owner)) row.key: row.value,
      },
      'tables': {
        for (final table in _ledgerTables)
          table.actualTableName: [
            for (final row
                in await db
                    .customSelect('SELECT * FROM "${table.actualTableName}"')
                    .get())
              {
                for (final MapEntry(:key, :value) in row.data.entries)
                  key: value is Uint8List
                      ? {'base64': base64Encode(value)}
                      : value,
              },
          ],
      },
    };
    await db
        .into(db.meta)
        .insertOnConflictUpdate(
          MetaCompanion.insert(
            key: '$heldKeyPrefix$owner',
            value: jsonEncode(kept),
          ),
        );
  }

  /// Puts back what [_setAside] kept for [trader], into tables the caller has
  /// just emptied.
  Future<void> _bringBack(String trader) async {
    final key = '$heldKeyPrefix$trader';
    final row = await (db.select(
      db.meta,
    )..where((m) => m.key.equals(key))).getSingleOrNull();
    if (row == null) return;
    final kept = jsonDecode(row.value) as Map<String, dynamic>;
    final tables = kept['tables'] as Map<String, dynamic>;
    // In one batch: row by row, a big ledger takes seconds even on a computer.
    await db.batch((batch) {
      for (final table in _ledgerTables) {
        final name = table.actualTableName;
        final known = {for (final column in table.$columns) column.$name};
        for (final record in (tables[name] as List? ?? const [])) {
          final values = {
            for (final MapEntry(:key, :value) in (record as Map).entries)
              if (known.contains(key)) key as String: value,
          };
          batch.customStatement(
            'INSERT INTO "$name" '
            '(${values.keys.map((c) => '"$c"').join(', ')}) '
            'VALUES (${List.filled(values.length, '?').join(', ')})',
            [
              for (final value in values.values)
                value is Map ? base64Decode(value['base64'] as String) : value,
            ],
            [TableUpdate.onTable(table, kind: UpdateKind.insert)],
          );
        }
      }
    });
    for (final MapEntry(:key, :value)
        in (kept['meta'] as Map<String, dynamic>).entries) {
      await db
          .into(db.meta)
          .insertOnConflictUpdate(
            MetaCompanion.insert(key: key, value: value as String),
          );
    }
    await (db.delete(db.meta)..where((m) => m.key.equals(key))).go();
  }

  /// What [owner], whose ledger is the one in the tables, has not backed up.
  Future<UnsentRecords?> _unsentOf(String owner) async {
    final queued = await db.select(db.outbox).get();
    if (queued.isEmpty) return null;
    final profile = await (db.select(
      db.businessProfiles,
    )..where((b) => b.id.equals(owner))).getSingleOrNull();
    return UnsentRecords(
      traderId: owner,
      sales: countSales(queued),
      changes: queued.length,
      shopName: profile?.name,
    );
  }

  /// How many sales [queued] is about. A sale recorded and then corrected
  /// offline is two changes, but one sale to whoever is counting.
  static int countSales(Iterable<OutboxRow> queued) => {
    for (final row in queued)
      if (row.entity == 'sale') row.entityId,
  }.length;

  @override
  Future<List<UnsentRecords>> unsentOnPhone() => db.transaction(() async {
    final owner = await ownerOf(db);
    final here = owner == null ? null : await _unsentOf(owner);
    final held = await (db.select(
      db.meta,
    )..where((m) => m.key.like('$heldKeyPrefix%'))).get();
    return [
      ?here,
      for (final row in held)
        if (jsonDecode(row.value) case {
          'sales': final int sales,
          'changes': final int changes,
          'shop': final String? shop,
        })
          UnsentRecords(
            traderId: row.key.substring(heldKeyPrefix.length),
            sales: sales,
            changes: changes,
            shopName: shop,
            setAside: true,
          ),
    ];
  });

  // ---------------------------------------------------------------- mapping

  Product _product(ProductRow row) => Product(
    id: row.id,
    name: row.name,
    unit: row.unit,
    stock: row.stock,
    buyPrice: row.buyPrice,
    sellPrice: row.sellPrice,
    lowStockThreshold: row.lowStockThreshold,
  );

  Sale _sale(SaleRow row, Map<String, String> productNames) => Sale(
    id: row.id,
    productId: row.productId,
    productName: productNames[row.productId] ?? 'Unknown product',
    qty: row.qty,
    unitPrice: row.unitPrice,
    unitCost: row.unitCost,
    listPrice: row.listPrice,
    total: row.total,
    method: row.method,
    fulfilment: row.fulfilment,
    customerName: row.customerName,
    location: row.location,
    soldAt: row.soldAt,
    receiptId: row.receiptId,
    paidNow: row.method == PaymentMethod.credit ? row.paidNow ?? 0 : 0,
    paidNowMethod: row.paidNowMethod ?? PaymentMethod.cash,
    secondMethod: row.secondMethod,
    secondAmount: row.secondAmount ?? 0,
  );

  Expense _expense(ExpenseRow row) => Expense(
    id: row.id,
    description: row.description,
    amount: row.amount,
    category: row.category,
    spentOn: row.spentOn,
  );

  CreditPayment _payment(CreditPaymentRow row) => CreditPayment(
    id: row.id,
    saleId: row.saleId,
    amount: row.amount,
    method: row.method,
    phone: row.phone,
    paidAt: row.paidAt,
  );

  Future<void> _appendOutbox(
    String entity,
    String entityId,
    String op,
    Map<String, Object?> payload,
  ) {
    return db
        .into(db.outbox)
        .insert(
          OutboxCompanion.insert(
            entity: entity,
            entityId: entityId,
            op: op,
            payloadJson: jsonEncode(payload),
            createdAt: DateTime.now(),
          ),
        );
  }

  // -------------------------------------------------------------- products

  @override
  Stream<List<Product>> watchProducts() {
    final query = db.select(db.products)..where((p) => p.deleted.equals(false));
    return query.watch().map((rows) => rows.map(_product).toList());
  }

  @override
  Future<void> addProduct({
    required String name,
    required String unit,
    required int stock,
    required int buyPrice,
    required int sellPrice,
  }) async {
    final id = _uuid.v4();
    final now = DateTime.now();
    await db.transaction(() async {
      await db
          .into(db.products)
          .insert(
            ProductsCompanion.insert(
              id: id,
              name: name,
              unit: unit,
              stock: 0,
              buyPrice: buyPrice,
              sellPrice: sellPrice,
              lowStockThreshold: const Value(Product.defaultLowStockAlert),
              updatedAt: now,
            ),
          );
      // The opening level is an event like any other, so a second device
      // learns it by pulling the adjustment rather than by trusting a total.
      final openingId = _uuid.v4();
      await db
          .into(db.stockAdjustments)
          .insert(
            StockAdjustmentsCompanion.insert(
              id: openingId,
              productId: id,
              delta: stock.toDouble(),
              reason: 'opening',
              createdAt: now,
            ),
          );
      await _appendOutbox('stock_adjustment', openingId, 'create', {
        'id': openingId,
        'product_id': id,
        'delta': stock,
        'reason': 'opening',
        'created_at': wireTime(now),
      });
      // products no longer carries stock over the wire: an absolute total is
      // exactly what cannot merge.
      await _appendOutbox('product', id, 'create', {
        'id': id,
        'name': name,
        'unit': unit,
        'buy_price': buyPrice,
        'sell_price': sellPrice,
        // Sent, not left to the server's column default (10): the pull that
        // follows the push would otherwise bring 10 back over the 3 set here.
        'low_stock_threshold': Product.defaultLowStockAlert,
        'updated_at': wireTime(now),
      });
      await recomputeStock(id);
    });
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
    final now = DateTime.now();
    await db.transaction(() async {
      final before = await (db.select(
        db.products,
      )..where((p) => p.id.equals(id))).getSingleOrNull();
      await (db.update(db.products)..where((p) => p.id.equals(id))).write(
        ProductsCompanion(
          name: Value(name),
          unit: Value(unit),
          buyPrice: Value.absentIfNull(buyPrice),
          sellPrice: Value.absentIfNull(sellPrice),
          lowStockThreshold: Value(lowStockThreshold),
          updatedAt: Value(now),
          synced: const Value(false),
        ),
      );
      await _appendOutbox('product', id, 'update', {
        'id': id,
        'name': name,
        'unit': unit,
        // Prices only when they changed. A staff phone renaming a product
        // must not push the old price it still holds over the new one the
        // manager set on another phone.
        if (buyPrice != null && buyPrice != before?.buyPrice)
          'buy_price': buyPrice,
        if (sellPrice != null && sellPrice != before?.sellPrice)
          'sell_price': sellPrice,
        'low_stock_threshold': lowStockThreshold,
        'updated_at': wireTime(now),
      });
    });
  }

  @override
  Future<void> deleteProduct(String id) async {
    final now = DateTime.now();
    await db.transaction(() async {
      await (db.update(db.products)..where((p) => p.id.equals(id))).write(
        ProductsCompanion(
          deleted: const Value(true),
          updatedAt: Value(now),
          synced: const Value(false),
        ),
      );
      await _appendOutbox('product', id, 'update', {
        'id': id,
        'deleted': true,
        'updated_at': wireTime(now),
      });
    });
  }

  @override
  Future<double> addStock(String productId, int quantity) async {
    if (quantity < 1) {
      throw ArgumentError.value(quantity, 'quantity', 'must be 1 or more');
    }
    return db.transaction(() async {
      final product =
          await (db.select(
                db.products,
              )..where((p) => p.id.equals(productId) & p.deleted.equals(false)))
              .getSingleOrNull();
      if (product == null) {
        throw StateError('No product $productId to add stock to');
      }
      final id = _uuid.v4();
      final now = DateTime.now();
      // Stored exactly as a product's opening stock is — an event — and
      // pushed as one. The total it leaves behind stays on this device.
      await db
          .into(db.stockAdjustments)
          .insert(
            StockAdjustmentsCompanion.insert(
              id: id,
              productId: productId,
              delta: quantity.toDouble(),
              reason: 'restock',
              createdAt: now,
            ),
          );
      await _appendOutbox('stock_adjustment', id, 'create', {
        'id': id,
        'product_id': productId,
        'delta': quantity,
        'reason': 'restock',
        'created_at': wireTime(now),
      });
      await recomputeStock(productId);
      final after = await (db.select(
        db.products,
      )..where((p) => p.id.equals(productId))).getSingle();
      return after.stock;
    });
  }

  // ----------------------------------------------------------------- sales

  Stream<SalesStats> _watchStatsSince(DateTime Function() start) {
    final query = db.select(db.sales)..where((s) => s.deleted.equals(false));
    return query.watch().map((rows) {
      final since = start();
      var total = 0;
      final sales = <String>{};
      for (final row in rows) {
        if (!row.soldAt.isBefore(since)) {
          total += row.total;
          sales.add(saleKey(saleId: row.id, receiptId: row.receiptId));
        }
      }
      return SalesStats(total: total, count: sales.length);
    });
  }

  @override
  Stream<SalesStats> watchTodayStats() =>
      _watchStatsSince(() => startOfToday(DateTime.now()));

  @override
  Stream<SalesStats> watchWeekStats() =>
      _watchStatsSince(() => DateTime.now().subtract(const Duration(days: 7)));

  /// Issues this phone's next receipt number. Call inside the transaction
  /// that saves the receipt, so a failed save gives its number back.
  Future<String> _nextReceiptNumber() async {
    final code = await _deviceCode();
    final seq = (int.tryParse(await _readMeta(receiptSeqKey) ?? '') ?? 0) + 1;
    await _writeMeta(receiptSeqKey, '$seq');
    return formatReceiptNumber(code, seq);
  }

  Future<String?> _readMeta(String key) async => (await (db.select(
    db.meta,
  )..where((m) => m.key.equals(key))).getSingleOrNull())?.value;

  Future<void> _writeMeta(String key, String value) => db
      .into(db.meta)
      .insertOnConflictUpdate(MetaCompanion.insert(key: key, value: value));

  /// This phone's code, picked on first use.
  Future<String> _deviceCode() => db.transaction(() async {
    final saved = await _readMeta(receiptCodeKey);
    if (saved != null) return saved;
    final code = newReceiptDeviceCode();
    await _writeMeta(receiptCodeKey, code);
    return code;
  });

  @override
  Future<String> phoneName() async =>
      await _readMeta(phoneNameKey) ?? 'Phone ${await _deviceCode()}';

  @override
  Future<void> savePhoneName(String name) => _writeMeta(phoneNameKey, name);

  /// Logs a credit payment or an expense. Call inside the transaction that
  /// makes the change, so neither is ever saved without the other.
  Future<void> _logMoney(
    MoneyEventKind kind, {
    required int amount,
    required String title,
    required String refId,
    required DateTime now,
  }) async {
    final id = _uuid.v4();
    final phone = await phoneName();
    await db
        .into(db.activityLog)
        .insert(
          ActivityLogCompanion.insert(
            id: id,
            kind: kind.name,
            amount: amount,
            title: title,
            phone: phone,
            refId: refId,
            createdAt: now,
          ),
        );
    await _appendOutbox('activity', id, 'create', {
      'id': id,
      'kind': kind.name,
      'amount': amount,
      'title': title,
      'phone': phone,
      'ref_id': refId,
      'created_at': wireTime(now),
    });
  }

  @override
  Stream<List<MoneyEvent>> watchMoneyHistory({required int limit}) => db
      .customSelect('SELECT 1', readsFrom: {db.activityLog})
      .watch()
      .asyncMap((_) => _moneyHistory(limit));

  @override
  Stream<List<HistoryEvent>> watchHistory({required int limit}) => db
      .customSelect(
        'SELECT 1',
        readsFrom: {db.activityLog, db.stockAdjustments, db.sales, db.products},
      )
      .watch()
      .asyncMap(
        (_) async => latestEvents<HistoryEvent>([
          ...await _stockHistory(null, limit),
          ...await _moneyHistory(limit),
        ], limit),
      );

  Future<List<MoneyEvent>> _moneyHistory(int limit) async {
    final rows =
        await (db.select(db.activityLog)
              // A kind only a newer version knows is left for that version.
              ..where(
                (a) => a.kind.isIn(MoneyEventKind.values.map((k) => k.name)),
              )
              ..orderBy([(a) => OrderingTerm.desc(a.createdAt)])
              ..limit(limit))
            .get();
    return latestEvents([
      for (final row in rows)
        MoneyEvent(
          id: row.id,
          kind: MoneyEventKind.values.byName(row.kind),
          amount: row.amount,
          title: row.title,
          phone: row.phone,
          at: row.createdAt,
        ),
    ], limit);
  }

  @override
  Future<String> recordSale({
    required String productId,
    required double qty,
    required PaymentMethod method,
    required Fulfilment fulfilment,
    int? unitPrice,
    int paidNow = 0,
    PaymentMethod paidNowMethod = PaymentMethod.cash,
    String? customerName,
    String? customerPhone,
    String? location,
  }) async {
    return db.transaction(() async {
      final product = await (db.select(
        db.products,
      )..where((p) => p.id.equals(productId))).getSingle();
      if (qty > product.stock) throw NotEnoughStock(product.stock);
      final saleId = _uuid.v4();
      final receiptId = _uuid.v4();
      final now = DateTime.now();
      final price = unitPrice ?? product.sellPrice;
      // Keep the normal price only when this sale deviates from it.
      final listPrice = price == product.sellPrice ? null : product.sellPrice;
      // Rounded to whole Naira: half a ₦1,600 bottle is ₦800, and money
      // stays integer everywhere.
      final total = (qty * price).round();
      final onCredit = method == PaymentMethod.credit;
      final owed = onCredit ? creditAmount(total: total, paidNow: paidNow) : 0;
      final amountPaid = total - owed;
      final upFront = onCredit && paidNow > 0 ? paidNow : null;
      if (upFront != null) checkPaidBy(paidNowMethod);
      final upFrontBy = upFront == null ? null : paidNowMethod;

      // The receipt goes out first, so the server never holds a sale that
      // points at a receipt it hasn't heard of.
      final receiptNo = await _nextReceiptNumber();
      await db
          .into(db.receipts)
          .insert(
            ReceiptsCompanion.insert(
              id: receiptId,
              receiptNo: receiptNo,
              amountPaid: amountPaid,
              soldAt: now,
            ),
          );
      await _appendOutbox('receipt', receiptId, 'create', {
        'id': receiptId,
        'receipt_no': receiptNo,
        'amount_paid': amountPaid,
        'sold_at': wireTime(now),
      });

      await db
          .into(db.sales)
          .insert(
            SalesCompanion.insert(
              id: saleId,
              productId: productId,
              qty: qty,
              unitPrice: price,
              unitCost: Value(product.buyPrice),
              listPrice: Value(listPrice),
              total: total,
              method: method,
              fulfilment: fulfilment,
              customerName: Value(customerName),
              location: Value(location),
              soldAt: now,
              receiptId: Value(receiptId),
              paidNow: Value(upFront),
              paidNowMethod: Value(upFrontBy),
            ),
          );
      await _appendOutbox('sale', saleId, 'create', {
        'id': saleId,
        'product_id': productId,
        'qty': qtyJson(qty),
        'unit_price': price,
        'unit_cost': product.buyPrice,
        'list_price': listPrice,
        'total': total,
        'method': method.name,
        'fulfilment': fulfilment.name,
        'customer_name': customerName,
        'location': location,
        'sold_at': wireTime(now),
        'receipt_id': receiptId,
        'paid_now': ?upFront,
        'paid_now_method': ?upFrontBy?.name,
      });

      // No stock write goes to the server here. The sale itself is the event;
      // pushing the absolute total it left behind is what used to lose a
      // concurrent sale made on another device. The local total is a cache,
      // recomputed from the events that now include this sale.
      await recomputeStock(productId);

      if (onCredit) {
        await db
            .into(db.credits)
            .insert(
              CreditsCompanion.insert(
                saleId: saleId,
                customerName: customerName ?? '',
                customerPhone: Value(customerPhone),
                amount: owed,
                product: '${product.name} × ${formatQty(qty)}',
                status: CreditStatus.owed,
                soldAt: now,
                updatedAt: now,
              ),
            );
        await _appendOutbox('credit', saleId, 'create', {
          'sale_id': saleId,
          'customer_name': customerName,
          'customer_phone': ?customerPhone,
          'amount': owed,
          'product': '${product.name} × ${formatQty(qty)}',
          'status': 'owed',
          'sold_at': wireTime(now),
          'updated_at': wireTime(now),
        });
      }
      return receiptId;
    });
  }

  /// The sale row for [saleId], unless it has been deleted.
  Future<SaleRow?> _liveSale(String saleId) =>
      (db.select(db.sales)
            ..where((s) => s.id.equals(saleId) & s.deleted.equals(false)))
          .getSingleOrNull();

  @override
  Future<Sale?> sale(String saleId) async {
    final row = await _liveSale(saleId);
    return row == null ? null : (await _named([row])).single;
  }

  @override
  Future<void> updateSale({
    required String saleId,
    required double qty,
    required int unitPrice,
    required PaymentMethod method,
    int? paidNow,
    PaymentMethod? paidNowMethod,
    String? customerName,
    String? customerPhone,
  }) async {
    await db.transaction(() async {
      final before = await sale(saleId);
      if (before == null) throw StateError('No sale $saleId to edit');
      final product = await (db.select(
        db.products,
      )..where((p) => p.id.equals(before.productId))).getSingleOrNull();
      final available = roundQty((product?.stock ?? 0) + before.qty);
      if (qty > before.qty && qty > available) throw NotEnoughStock(available);

      final now = DateTime.now();
      final total = (qty * unitPrice).round();
      final customer = customerName ?? before.customerName;
      final upFront = method == PaymentMethod.credit
          ? paidNow ?? before.paidNow
          : 0;
      final upFrontBy = paidNowMethod ?? before.paidNowMethod;
      checkPaidBy(upFrontBy);
      final normal = before.normalPrice;
      final listPrice = unitPrice == normal ? null : normal;
      await (db.update(db.sales)..where((s) => s.id.equals(saleId))).write(
        SalesCompanion(
          qty: Value(qty),
          unitPrice: Value(unitPrice),
          listPrice: Value(listPrice),
          total: Value(total),
          method: Value(method),
          customerName: Value(customer),
          updatedAt: Value(now),
          paidNow: Value(upFront > 0 ? upFront : null),
          paidNowMethod: Value(upFront > 0 ? upFrontBy : null),
          synced: const Value(false),
        ),
      );
      await _appendOutbox('sale', saleId, 'update', {
        'id': saleId,
        // Unchanged, but what the review sheet names a refused change by.
        'product_id': before.productId,
        'sold_at': wireTime(before.soldAt),
        'qty': qtyJson(qty),
        'unit_price': unitPrice,
        'list_price': listPrice,
        'total': total,
        'method': method.name,
        'customer_name': customer,
        if (upFront != before.paidNow) 'paid_now': upFront,
        if (upFront > 0 &&
            (before.paidNow == 0 || upFrontBy != before.paidNowMethod))
          'paid_now_method': upFrontBy.name,
        'updated_at': wireTime(now),
      });
      await recomputeStock(before.productId);

      if (method == PaymentMethod.credit) {
        await _creditForEditedSale(
          before,
          customer: customer ?? '',
          customerPhone: customerPhone,
          amount: creditAmount(total: total, paidNow: upFront),
          paidNow: upFront,
          product: '${before.productName} × ${formatQty(qty)}',
          now: now,
        );
      }
    });
  }

  /// Opens or corrects the credit behind an edited sale. [before] is the sale
  /// as it was. Payments already recorded stay on it.
  Future<void> _creditForEditedSale(
    Sale before, {
    required String customer,
    required String? customerPhone,
    required int amount,
    required int paidNow,
    required String product,
    required DateTime now,
  }) async {
    final existing = await (db.select(
      db.credits,
    )..where((c) => c.saleId.equals(before.id))).getSingleOrNull();
    if (existing != null) {
      final sale = await (db.select(
        db.sales,
      )..where((s) => s.id.equals(before.id))).getSingle();
      final old = _credit(existing, sale, await _paymentsOn(before.id))
          .copyWith(
            // The sale's row already holds the edit.
            amount: before.method == PaymentMethod.credit
                ? before.total - before.paidNow
                : existing.amount,
          );
      checkCreditCut(before, amount: amount, paidNow: paidNow, paid: old.paid);
      if (amount != old.amount) await _writeDownMark(old, now);
    }
    final phone = customerPhone ?? existing?.customerPhone;
    final stored = await (db.select(
      db.credits,
    )..where((c) => c.saleId.equals(before.id))).getSingleOrNull();
    final credit = Credit(
      saleId: before.id,
      customerName: customer,
      customerPhone: phone == null || phone.isEmpty ? null : phone,
      amount: amount,
      product: product,
      status: stored?.status ?? CreditStatus.owed,
      soldAt: before.soldAt,
      paidAt: stored?.paidAt,
      recorded: await _paymentsOn(before.id),
    );
    final status = credit.markedPaid ? CreditStatus.paid : storedStatus(credit);
    await db
        .into(db.credits)
        .insertOnConflictUpdate(
          CreditsCompanion.insert(
            saleId: before.id,
            customerName: customer,
            customerPhone: Value(credit.customerPhone),
            amount: amount,
            product: product,
            status: status,
            soldAt: before.soldAt,
            paidAt: Value(credit.paidAt),
            updatedAt: now,
            synced: const Value(false),
          ),
        );
    final paidAt = credit.paidAt;
    await _appendOutbox(
      'credit',
      before.id,
      existing == null ? 'create' : 'update',
      {
        'sale_id': before.id,
        'customer_name': customer,
        if (credit.customerPhone != existing?.customerPhone)
          'customer_phone': credit.customerPhone,
        'amount': amount,
        'product': product,
        'status': status.name,
        'sold_at': wireTime(before.soldAt),
        'paid_at': paidAt == null ? null : wireTime(paidAt),
        'updated_at': wireTime(now),
      },
    );
  }

  @override
  Future<void> deleteSale(String saleId) async {
    await db.transaction(() async {
      final row = await _liveSale(saleId);
      if (row == null) return;
      final now = DateTime.now();
      await (db.update(db.sales)..where((s) => s.id.equals(saleId))).write(
        SalesCompanion(
          deleted: const Value(true),
          updatedAt: Value(now),
          synced: const Value(false),
        ),
      );
      await _appendOutbox('sale', saleId, 'update', {
        'id': saleId,
        'product_id': row.productId,
        'sold_at': wireTime(row.soldAt),
        'qty': qtyJson(row.qty),
        'total': row.total,
        'deleted': true,
        'updated_at': wireTime(now),
      });
      await recomputeStock(row.productId);
    });
  }

  // --------------------------------------------------------------- stock

  @override
  Future<void> reduceStock({
    required String productId,
    required double quantity,
    required StockReduction reason,
  }) async {
    if (quantity <= 0) {
      throw ArgumentError.value(quantity, 'quantity', 'must be above 0');
    }
    await db.transaction(() async {
      final product = await (db.select(
        db.products,
      )..where((p) => p.id.equals(productId))).getSingle();
      if (quantity > product.stock) throw NotEnoughStock(product.stock);
      final id = _uuid.v4();
      final now = DateTime.now();
      await db
          .into(db.stockAdjustments)
          .insert(
            StockAdjustmentsCompanion.insert(
              id: id,
              productId: productId,
              delta: -quantity,
              reason: reason.name,
              createdAt: now,
            ),
          );
      await _appendOutbox('stock_adjustment', id, 'create', {
        'id': id,
        'product_id': productId,
        'delta': qtyJson(-quantity),
        'reason': reason.name,
        'created_at': wireTime(now),
      });
      await recomputeStock(productId);
    });
  }

  @override
  Stream<List<StockEvent>> watchStockHistory({
    String? productId,
    required int limit,
  }) => db
      .customSelect(
        'SELECT 1',
        readsFrom: {db.stockAdjustments, db.sales, db.products},
      )
      .watch()
      .asyncMap((_) => _stockHistory(productId, limit));

  Future<List<StockEvent>> _stockHistory(String? productId, int limit) async {
    // Each source gives its own newest [limit]; the newest [limit] overall
    // can only come from those.
    final adjustments = db.select(db.stockAdjustments)
      ..orderBy([(a) => OrderingTerm.desc(a.createdAt)])
      ..limit(limit);
    final sold = db.select(db.sales)
      ..orderBy([(s) => OrderingTerm.desc(s.soldAt)])
      ..limit(limit);
    final deleted = db.select(db.sales)
      ..where((s) => s.deleted.equals(true))
      ..orderBy([(s) => OrderingTerm.desc(s.updatedAt)])
      ..limit(limit);
    if (productId != null) {
      adjustments.where((a) => a.productId.equals(productId));
      sold.where((s) => s.productId.equals(productId));
      deleted.where((s) => s.productId.equals(productId));
    }
    final products = {
      for (final p in await db.select(db.products).get()) p.id: p,
    };
    final names = products.map((id, p) => MapEntry(id, p.name));
    // By id: a recently deleted sale is in both lists.
    final sales = {
      for (final row in [...await sold.get(), ...await deleted.get()])
        row.id: row,
    };
    return latestEvents([
      for (final a in await adjustments.get())
        _adjustmentEvent(a, products[a.productId]),
      for (final row in sales.values)
        ...stockEventsOfSale(
          _sale(row, names),
          unit: products[row.productId]?.unit ?? '',
          changedAt: row.updatedAt,
          deleted: row.deleted,
        ),
    ], limit);
  }

  StockEvent _adjustmentEvent(StockAdjustmentRow a, ProductRow? product) =>
      stockEventOfAdjustment(
        id: a.id,
        productId: a.productId,
        productName: product?.name ?? 'Unknown product',
        unit: product?.unit ?? '',
        delta: a.delta,
        reason: a.reason,
        at: a.createdAt,
      );

  // ------------------------------------------------------------- manager

  @override
  Stream<String?> watchManagerPinHash() => db
      .select(db.managerSettings)
      .watch()
      .map((rows) => rows.firstOrNull?.pinHash);

  @override
  Future<void> saveManagerPinHash(String? hash) async {
    await db.transaction(() async {
      final trader = await ownerOf(db);
      if (trader == null) throw StateError('No trader bound to this device');
      await db
          .into(db.managerSettings)
          .insertOnConflictUpdate(
            ManagerSettingsCompanion.insert(
              id: trader,
              pinHash: Value(hash),
              updatedAt: DateTime.now(),
              synced: const Value(true),
            ),
          );
    });
  }

  /// Meta key saying this device has asked the server for [trader]'s manager
  /// settings at least once. Under [restoreKeyPrefix], so it is cleared with
  /// the restore markers when the phone changes hands.
  static String managerCheckedKey(String trader) =>
      '${restoreKeyPrefix}manager:$trader';

  @override
  Future<bool> managerPinKnown() async {
    final trader = await ownerOf(db);
    if (trader == null) return false;
    final row = await (db.select(
      db.meta,
    )..where((m) => m.key.equals(managerCheckedKey(trader)))).getSingleOrNull();
    return row != null;
  }

  @override
  Future<PinAttempts> pinAttempts() async {
    final row = await (db.select(
      db.meta,
    )..where((m) => m.key.equals(pinAttemptsKey))).getSingleOrNull();
    final parts = row?.value.split('|');
    if (parts == null || parts.length != 2) return PinAttempts.none;
    return PinAttempts(
      wrong: int.tryParse(parts[0]) ?? 0,
      lastWrongAt: DateTime.tryParse(parts[1]),
    );
  }

  @override
  Future<void> savePinAttempts(PinAttempts attempts) => db
      .into(db.meta)
      .insertOnConflictUpdate(
        MetaCompanion.insert(
          key: pinAttemptsKey,
          value:
              '${attempts.wrong}|'
              '${attempts.lastWrongAt?.toIso8601String() ?? ''}',
        ),
      );

  /// Sales on [receiptId], named with their products' current names.
  Future<List<Sale>> _salesOn(String receiptId) async {
    final rows =
        await (db.select(db.sales)..where(
              (s) => s.receiptId.equals(receiptId) & s.deleted.equals(false),
            ))
            .get();
    return _named(rows);
  }

  Future<List<Sale>> _named(List<SaleRow> rows) async {
    if (rows.isEmpty) return const [];
    final ids = {for (final r in rows) r.productId};
    final products = await (db.select(
      db.products,
    )..where((p) => p.id.isIn(ids))).get();
    final names = {for (final p in products) p.id: p.name};
    return [for (final r in rows) _sale(r, names)];
  }

  @override
  Future<Receipt?> receipt(String receiptId) => db.transaction(() async {
    final row = await (db.select(
      db.receipts,
    )..where((r) => r.id.equals(receiptId))).getSingleOrNull();
    if (row == null) return null;
    // A receipt pulled ahead of its sales has nothing to print yet.
    final sales = await _salesOn(receiptId);
    if (sales.isEmpty) return null;
    final debts = await _loadDebts(receiptId: receiptId);
    final arriving = await _arriving(receiptId: receiptId);
    return receiptFromSales(
      id: row.id,
      number: row.receiptNo,
      sales: keepPaidNow(sales, debts.deleted),
      paidLater: debts.credits.fold(0, (sum, c) => sum + c.paid),
      arriving: arriving.firstOrNull,
    );
  });

  @override
  Future<Receipt?> receiptForSale(String saleId) async {
    final row = await _liveSale(saleId);
    if (row == null) return null;
    final receiptId = row.receiptId;
    // A sale naming a receipt this phone hasn't pulled yet gets null, not a
    // stand-in: a made-up number sent to a customer would never match the
    // one on the receipt they were given.
    if (receiptId != null) return receipt(receiptId);
    return legacyReceipt(
      (await _named([row])).single,
      paidLater: (await _loadCredits(saleId: saleId)).firstOrNull?.paid ?? 0,
    );
  }

  @override
  Stream<int> watchArriving() => db
      .customSelect('SELECT 1', readsFrom: {db.receipts, db.sales, db.credits})
      .watch()
      .asyncMap((_) async => (await _arriving()).length)
      .distinct();

  /// Baskets that are not all here, or just [receiptId] if it is one.
  ///
  /// A product counts as here once its sale is, and on credit its debt too. A
  /// deleted one counts: it stays as a row, so a basket can't look unfinished
  /// for good because something was taken off it.
  Future<List<ArrivingBasket>> _arriving({String? receiptId}) async {
    final rows = await db
        .customSelect(
          'WITH lines AS ('
          ' SELECT receipt_id AS id, COUNT(*) AS n,'
          " SUM(deleted = 0 AND method = 'credit' AND NOT EXISTS"
          ' (SELECT 1 FROM credits WHERE credits.sale_id = sales.id)) AS short'
          ' FROM sales WHERE receipt_id IS NOT NULL'
          '${receiptId == null ? '' : ' AND receipt_id = ?1'}'
          ' GROUP BY receipt_id)'
          ' SELECT COALESCE(l.n - l.short, 0) AS here, r.item_count AS total'
          ' FROM receipts r LEFT JOIN lines l ON l.id = r.id'
          ' WHERE r.item_count > 1'
          '${receiptId == null ? '' : ' AND r.id = ?1'}'
          ' AND COALESCE(l.n - l.short, 0) < r.item_count'
          ' UNION ALL'
          ' SELECT l.n - l.short, l.n FROM lines l WHERE l.n > 1'
          ' AND NOT EXISTS (SELECT 1 FROM receipts r WHERE r.id = l.id)',
          variables: [if (receiptId != null) Variable<String>(receiptId)],
        )
        .get();
    return [
      for (final row in rows)
        (here: row.read<int>('here'), of: row.read<int>('total')),
    ];
  }

  // -------------------------------------------------------------- expenses

  // ------------------------------------------------------ business profile

  @override
  Stream<BusinessProfile?> watchBusinessProfile() =>
      db.select(db.businessProfiles).watch().map(_profile);

  /// Only this trader's row: the table is wiped when another trader binds,
  /// and the row's id is the trader's id.
  static BusinessProfile? _profile(List<BusinessProfileRow> rows) =>
      switch (rows.firstOrNull) {
        null => null,
        final row => BusinessProfile(
          name: row.name,
          phone: row.phone,
          logo: row.logo,
        ),
      };

  @override
  Future<void> saveBusinessProfile({
    required String name,
    String? phone,
    Uint8List? logo,
  }) async {
    await db.transaction(() async {
      final trader = await ownerOf(db);
      // The profile is keyed by the trader; with nobody bound there is no
      // row to write and nothing the server would accept.
      if (trader == null) throw StateError('No trader bound to this device');
      final existing = await (db.select(
        db.businessProfiles,
      )..where((b) => b.id.equals(trader))).getSingleOrNull();
      final now = DateTime.now();
      await db
          .into(db.businessProfiles)
          .insertOnConflictUpdate(
            BusinessProfilesCompanion.insert(
              id: trader,
              name: name,
              phone: Value(phone),
              logo: Value(logo),
              updatedAt: now,
              synced: const Value(false),
            ),
          );
      final fields = {
        'name': name,
        'phone': phone,
        'updated_at': wireTime(now),
      };
      // A create on the server is first-writer-wins, so on its own it would
      // drop this phone's values whenever another phone set the profile up
      // first. The update that follows it applies them either way — last
      // save wins, which is what a trader editing their name expects.
      if (existing == null) {
        await _appendOutbox('business_profile', trader, 'create', {
          'id': trader,
          ...fields,
        });
      }
      await _appendOutbox('business_profile', trader, 'update', {
        'id': trader,
        ...fields,
      });
    });
  }

  @override
  Stream<List<Expense>> watchExpenses() {
    final query = db.select(db.expenses)
      ..where((e) => e.deleted.equals(false))
      ..orderBy([(e) => OrderingTerm.desc(e.spentOn)]);
    return query.watch().map((rows) => rows.map(_expense).toList());
  }

  @override
  Future<void> addExpense({
    required String description,
    required int amount,
    required ExpenseCategory category,
    required DateTime spentOn,
  }) async {
    final id = _uuid.v4();
    final now = DateTime.now();
    await db.transaction(() async {
      await db
          .into(db.expenses)
          .insert(
            ExpensesCompanion.insert(
              id: id,
              description: description,
              amount: amount,
              category: category,
              spentOn: spentOn,
              updatedAt: now,
            ),
          );
      await _appendOutbox('expense', id, 'create', {
        'id': id,
        'description': description,
        'amount': amount,
        'category': category.name,
        'spent_on': wireTime(spentOn),
        'updated_at': wireTime(now),
      });
      await _logMoney(
        MoneyEventKind.expenseAdded,
        amount: amount,
        title: expenseLogTitle(
          Expense(
            id: id,
            description: description,
            amount: amount,
            category: category,
            spentOn: spentOn,
          ),
          now,
        ),
        refId: id,
        now: now,
      );
    });
  }

  @override
  Future<void> deleteExpense(String id) async {
    final now = DateTime.now();
    await db.transaction(() async {
      final row =
          await (db.select(db.expenses)
                ..where((e) => e.id.equals(id) & e.deleted.equals(false)))
              .getSingleOrNull();
      if (row == null) return; // already deleted: nothing more to log
      await (db.update(db.expenses)..where((e) => e.id.equals(id))).write(
        ExpensesCompanion(
          deleted: const Value(true),
          updatedAt: Value(now),
          synced: const Value(false),
        ),
      );
      await _appendOutbox('expense', id, 'update', {
        'id': id,
        'deleted': true,
        'updated_at': wireTime(now),
      });
      await _logMoney(
        MoneyEventKind.expenseDeleted,
        amount: row.amount,
        title: expenseLogTitle(_expense(row), now),
        refId: id,
        now: now,
      );
    });
  }

  // --------------------------------------------------------------- credits

  @override
  Stream<List<Credit>> watchCredits() => db
      .customSelect(
        'SELECT 1',
        readsFrom: {db.credits, db.creditPayments, db.sales},
      )
      .watch()
      .asyncMap((_) async => (await _loadDebts()).credits);

  @override
  Stream<List<Credit>> watchOwedCredits() =>
      watchCredits().map((credits) => credits.where((c) => !c.isPaid).toList());

  // What is read in several steps is read in one transaction: a pull landing
  // between two of them would count a sale twice, or not at all.

  /// What customers owe, a basket being one debt, newest sale first; and the
  /// deleted credit sales, for [keepPaidNow]. Only [receiptId]'s when given.
  ///
  /// For showing and adding up. Writing goes by [_loadCredits], as each product
  /// has a credit row of its own.
  Future<({List<Credit> credits, List<Sale> deleted})> _loadDebts({
    String? receiptId,
  }) => db.transaction(() async {
    final recorded = await _recordedPayments();
    final query =
        db.select(db.sales).join([
          leftOuterJoin(db.credits, db.credits.saleId.equalsExp(db.sales.id)),
        ])..where(
          db.sales.deleted.equals(true) &
              db.sales.method.equalsValue(PaymentMethod.credit) &
              db.sales.receiptId.isNotNull(),
        );
    if (receiptId != null) query.where(db.sales.receiptId.equals(receiptId));
    final deleted = <DeletedCredit>[];
    for (final row in await query.get()) {
      final sale = row.readTable(db.sales);
      final credit = row.readTableOrNull(db.credits);
      final payments = recorded[sale.id] ?? const <CreditPayment>[];
      deleted.add((
        // Without its product's name, which is not used here.
        sale: _sale(sale, const {}),
        // Through the credit, for an older build's "Mark as Paid".
        payments: credit == null
            ? payments
            : _credit(credit, sale, payments).payments,
      ));
    }
    final deletedSales = [for (final one in deleted) one.sale];
    final rows = await _creditRows(recorded, receiptId: receiptId);
    final credits = [for (final (credit, _) in rows) credit];
    final live = [
      for (final (_, sale) in rows)
        if (sale != null) _sale(sale, const {}),
    ];
    return (
      credits: joinBaskets(
        credits,
        sales: {for (final s in keepPaidNow(live, deletedSales)) s.id: s},
        deleted: deleted,
      ),
      deleted: deletedSales,
    );
  });

  /// Payments by sale, those on a deleted sale included.
  Future<Map<String, List<CreditPayment>>> _recordedPayments({
    String? saleId,
  }) async {
    final payments = db.select(db.creditPayments)
      ..where((p) => p.deleted.equals(false));
    if (saleId != null) payments.where((p) => p.saleId.equals(saleId));
    final recorded = <String, List<CreditPayment>>{};
    for (final row in await payments.get()) {
      recorded.putIfAbsent(row.saleId, () => []).add(_payment(row));
    }
    return recorded;
  }

  /// Every live credit, one per sale row, or just [saleId]'s, newest sale
  /// first.
  ///
  /// A credit lives and dies with its sale: once the sale is deleted or edited
  /// to another payment method, nothing is owed. That and the amount are read
  /// from the sale rather than from the credit's own copy, so two phones can
  /// never disagree about them.
  Future<List<Credit>> _loadCredits({String? saleId}) async {
    final recorded = await _recordedPayments(saleId: saleId);
    return [
      for (final (credit, _) in await _creditRows(recorded, saleId: saleId))
        credit,
    ];
  }

  /// The credits behind [_loadCredits], each with its sale.
  Future<List<(Credit, SaleRow?)>> _creditRows(
    Map<String, List<CreditPayment>> recorded, {
    String? saleId,
    String? receiptId,
  }) async {
    final query = db.select(db.credits).join([
      leftOuterJoin(db.sales, db.sales.id.equalsExp(db.credits.saleId)),
    ]);
    query.where(
      db.sales.id.isNull() |
          (db.sales.deleted.equals(false) &
              db.sales.method.equalsValue(PaymentMethod.credit)),
    );
    if (saleId != null) query.where(db.credits.saleId.equals(saleId));
    if (receiptId != null) query.where(db.sales.receiptId.equals(receiptId));
    query.orderBy([OrderingTerm.desc(db.credits.soldAt)]);

    return [
      for (final row in await query.get())
        (
          _credit(
            row.readTable(db.credits),
            row.readTableOrNull(db.sales),
            List.of(recorded[row.readTable(db.credits).saleId] ?? const [])
              ..sort(comparePayments),
          ),
          row.readTableOrNull(db.sales),
        ),
    ];
  }

  Credit _credit(CreditRow row, SaleRow? sale, List<CreditPayment> recorded) {
    final paidNow = sale?.paidNow ?? 0;
    return Credit(
      saleId: row.saleId,
      customerName: row.customerName,
      customerPhone: row.customerPhone,
      amount: sale == null ? row.amount : sale.total - paidNow,
      paidNow: paidNow,
      paidNowMethod: sale?.paidNowMethod ?? PaymentMethod.cash,
      product: row.product,
      status: row.status,
      soldAt: row.soldAt,
      paidAt: row.paidAt,
      recorded: recorded,
    );
  }

  Future<List<CreditPayment>> _paymentsOn(String saleId) async {
    final rows = await (db.select(
      db.creditPayments,
    )..where((p) => p.saleId.equals(saleId) & p.deleted.equals(false))).get();
    return rows.map(_payment).toList()..sort(comparePayments);
  }

  Future<Credit> _creditOf(String saleId) async =>
      (await _loadCredits(saleId: saleId)).firstOrNull ??
      (throw StateError('No credit $saleId'));

  @override
  Future<void> recordPayment(
    List<String> saleIds,
    int amount, {
    PaymentMethod method = PaymentMethod.cash,
  }) => db.transaction(() async {
    checkPaidBy(method);
    final debts = debtsOn((await _loadDebts()).credits, saleIds.toSet());
    checkPayment(amount, debts.fold(0, (sum, c) => sum + c.balance));
    final now = DateTime.now();
    final phone = await phoneName();
    for (final (debt, lines) in spreadOverProducts(
      debts,
      await _loadCredits(),
      amount,
    )) {
      var received = 0;
      late String id;
      for (final (credit, share) in lines) {
        id = await _insertPayment(
          credit.saleId,
          share,
          method: method,
          phone: phone,
          paidAt: now,
          now: now,
        );
        await _settle(credit.saleId, now);
        received += share;
      }
      await _logMoney(
        MoneyEventKind.creditPaid,
        amount: received,
        title: debt.customerName,
        refId: id,
        now: now,
      );
    }
  });

  Future<String> _insertPayment(
    String saleId,
    int amount, {
    String? id,
    required PaymentMethod method,
    required String phone,
    required DateTime paidAt,
    required DateTime now,
  }) async {
    id ??= _uuid.v4();
    await db
        .into(db.creditPayments)
        .insert(
          CreditPaymentsCompanion.insert(
            id: id,
            saleId: saleId,
            amount: amount,
            method: Value(method),
            phone: phone,
            paidAt: paidAt,
            updatedAt: now,
          ),
        );
    await _appendOutbox('credit_payment', id, 'create', {
      'id': id,
      'sale_id': saleId,
      'amount': amount,
      'method': method.name,
      'phone': phone,
      'paid_at': wireTime(paidAt),
      'updated_at': wireTime(now),
    });
    return id;
  }

  /// Brings the credit's stored status in line with its payments. Only older
  /// builds read it; see [Credit.status].
  Future<void> _settle(String saleId, DateTime now) async {
    final credit = await _creditOf(saleId);
    final status = storedStatus(credit);
    if (status != credit.status) await _writeStatus(saleId, status, now);
  }

  /// [_settle] for every credit, once a pull has put together what several
  /// phones took: each may have seen only a part payment, and none the last.
  ///
  /// Leaves alone an older build's "Mark as Paid", and a credit with a change
  /// of its own still to be sent.
  Future<void> settleCredits() => db.transaction(() async {
    final unsent = {
      for (final row in await (db.select(
        db.credits,
      )..where((c) => c.synced.equals(false))).get())
        row.saleId,
    };
    final now = DateTime.now();
    for (final credit in await _loadCredits()) {
      final status = storedStatus(credit);
      if (credit.markedPaid ||
          status == credit.status ||
          unsent.contains(credit.saleId)) {
        continue;
      }
      await _writeStatus(credit.saleId, status, now);
    }
  });

  /// Turns the payment implied by an older build's "Mark as Paid" into a row,
  /// dated when it was marked. Needed before anything else on the credit
  /// changes: the mark means "whatever was left", so it would grow to cover a
  /// payment that is deleted, or a sale corrected upwards.
  ///
  /// Returns the id of that row, or null when there was nothing to write.
  Future<String?> _writeDownMark(Credit credit, DateTime now) async {
    if (!credit.markedPaid) return null;
    String? id;
    final mark = credit.payments.where((p) => p.markedPaid).firstOrNull;
    if (mark != null) {
      final taken = await (db.select(
        db.creditPayments,
      )..where((p) => p.id.equals(mark.id))).getSingleOrNull();
      id = await _insertPayment(
        credit.saleId,
        mark.amount,
        // Taken only when an older build marked it again after this.
        id: taken == null ? mark.id : null,
        method: mark.method,
        phone: mark.phone,
        paidAt: mark.paidAt,
        now: now,
      );
    }
    await _writeStatus(credit.saleId, CreditStatus.owed, now);
    return id;
  }

  /// Sets the status with no paid date, which is what tells it apart from an
  /// older build's "Mark as Paid".
  Future<void> _writeStatus(
    String saleId,
    CreditStatus status,
    DateTime now,
  ) async {
    await (db.update(db.credits)..where((c) => c.saleId.equals(saleId))).write(
      CreditsCompanion(
        status: Value(status),
        paidAt: const Value(null),
        updatedAt: Value(now),
        synced: const Value(false),
      ),
    );
    await _appendOutbox('credit', saleId, 'update', {
      'sale_id': saleId,
      'status': status.name,
      'paid_at': null,
      'updated_at': wireTime(now),
    });
  }

  @override
  Future<void> editPayment(
    CreditPayment payment,
    int amount, {
    PaymentMethod? method,
  }) => db.transaction(() async {
    final credit = await _creditOf(payment.saleId);
    final current = credit.payments
        .where((p) => p.id == payment.id)
        .firstOrNull;
    if (current == null) throw StateError('No payment ${payment.id}');
    // What was left as it was shown keeps any correction that came since.
    final to = amount == payment.amount ? current.amount : amount;
    final by = method == null || method == payment.method
        ? current.method
        : method;
    // A method can be corrected on a credit two phones overpaid, too.
    if (to != current.amount) {
      checkPayment(to, mostForPayment(credit, current));
    }
    checkPaidBy(by);
    if (to == current.amount && by == current.method) return;
    final now = DateTime.now();
    final markId = await _writeDownMark(credit, now);
    final id = current.markedPaid ? markId! : current.id;
    await _changePayment(
      id,
      credit.saleId,
      now,
      row: CreditPaymentsCompanion(amount: Value(to), method: Value(by)),
      // Only what changed, so two phones correcting different things
      // offline both get their way.
      wire: {
        if (to != current.amount) 'amount': to,
        if (by != current.method) 'method': by.name,
      },
    );
    await _settle(credit.saleId, now);
    await _logMoney(
      MoneyEventKind.paymentEdited,
      amount: to,
      title: paymentEditTitle(credit, current, by),
      refId: id,
      now: now,
    );
  });

  @override
  Future<void> deletePayment(CreditPayment payment) => db.transaction(() async {
    final credit = (await _loadCredits(saleId: payment.saleId)).firstOrNull;
    final current = credit?.payments
        .where((p) => p.id == payment.id)
        .firstOrNull;
    if (credit == null || current == null) return;
    final now = DateTime.now();
    final markId = await _writeDownMark(credit, now);
    final id = current.markedPaid ? markId! : current.id;
    await _changePayment(
      id,
      credit.saleId,
      now,
      row: const CreditPaymentsCompanion(deleted: Value(true)),
      wire: {'deleted': true},
    );
    await _settle(credit.saleId, now);
    await _logMoney(
      MoneyEventKind.paymentDeleted,
      amount: current.amount,
      title: credit.customerName,
      refId: id,
      now: now,
    );
  });

  Future<void> _changePayment(
    String id,
    String saleId,
    DateTime now, {
    required CreditPaymentsCompanion row,
    required Map<String, Object?> wire,
  }) async {
    await (db.update(db.creditPayments)..where((p) => p.id.equals(id))).write(
      row.copyWith(updatedAt: Value(now), synced: const Value(false)),
    );
    await _appendOutbox('credit_payment', id, 'update', {
      'id': id,
      // Unchanged; what it depends on, and what the review sheet names it by.
      'sale_id': saleId,
      ...wire,
      'updated_at': wireTime(now),
    });
  }

  // --------------------------------------------------------------- reports

  @override
  Stream<ReportData> watchReport(ReportPeriod period) {
    // A trivial query watching every table the report reads from; each
    // change re-runs the aggregation below.
    final tick = db.customSelect(
      'SELECT 1',
      readsFrom: {
        db.sales,
        db.expenses,
        db.credits,
        db.creditPayments,
        db.products,
      },
    );
    return tick.watch().asyncMap((_) => _computeReport(period));
  }

  @override
  Stream<TodayHistory> watchTodayHistory() {
    final tick = db.customSelect(
      'SELECT 1',
      readsFrom: {db.sales, db.products, db.credits, db.creditPayments},
    );
    return tick.watch().asyncMap((_) => _computeTodayHistory());
  }

  Future<TodayHistory> _computeTodayHistory() => db.transaction(() async {
    // One clock read for both the query window and the aggregation, so a
    // midnight rollover mid-computation can't split "today" in two.
    final now = DateTime.now();

    // Unfiltered product read (like _computeReport): sales of soft-deleted
    // products must still resolve their names.
    final productRows = await db.select(db.products).get();
    final names = {for (final p in productRows) p.id: p.name};

    final saleRows =
        await (db.select(db.sales)..where(
              (s) =>
                  s.soldAt.isBiggerOrEqualValue(startOfToday(now)) &
                  s.deleted.equals(false),
            ))
            .get();

    final debts = await _loadDebts();

    return buildTodayHistory(
      sales: keepPaidNow(
        saleRows.map((row) => _sale(row, names)),
        debts.deleted,
      ),
      credits: debts.credits,
      now: now,
    );
  });

  @override
  Stream<DayHistory> watchDay(DateTime day) => db
      .customSelect(
        'SELECT 1',
        readsFrom: {
          db.sales,
          db.expenses,
          db.credits,
          db.creditPayments,
          db.products,
        },
      )
      .watch()
      .asyncMap((_) => _computeDay(day));

  Future<DayHistory> _computeDay(DateTime day) => db.transaction(() async {
    final productRows = await db.select(db.products).get();
    final names = {for (final p in productRows) p.id: p.name};
    final debts = await _loadDebts();
    return buildDayHistory(
      day: day,
      sales: keepPaidNow(await _salesOfDay(day, names), debts.deleted),
      expenses: await _expensesOfDay(day),
      credits: debts.credits,
    );
  });

  Future<List<Sale>> _salesOfDay(
    DateTime day,
    Map<String, String> names,
  ) async {
    final query = db.select(db.sales)
      ..where((s) => _onDay(s.soldAt, day) & s.deleted.equals(false));
    return [for (final row in await query.get()) _sale(row, names)];
  }

  Future<List<Expense>> _expensesOfDay(DateTime day) async {
    final query = db.select(db.expenses)
      ..where((e) => _onDay(e.spentOn, day) & e.deleted.equals(false));
    return [for (final row in await query.get()) _expense(row)];
  }

  Expression<bool> _onDay(Expression<DateTime> at, DateTime day) =>
      at.isBiggerOrEqualValue(startOfToday(day)) &
      at.isSmallerThanValue(startOfNextDay(day));

  @override
  Future<DayReport> dayReport(DateTime day) => db.transaction(() async {
    final products = {
      for (final p in await db.select(db.products).get()) p.id: p,
    };
    final names = products.map((id, p) => MapEntry(id, p.name));
    final adjustments = db.select(db.stockAdjustments)
      ..where((a) => _onDay(a.createdAt, day));
    final deleted = db.select(db.sales)
      ..where(
        (s) =>
            s.deleted.equals(true) &
            (_onDay(s.soldAt, day) | _onDay(s.updatedAt, day)),
      );
    // Every change stays in the outbox until the server has it, those it
    // refused included.
    final waiting = await (db.select(db.outbox)..limit(1)).get();
    final debts = await _loadDebts();
    return buildDayReport(
      day: day,
      now: DateTime.now(),
      business: _profile(await db.select(db.businessProfiles).get()),
      backedUp: waiting.isEmpty,
      arriving: (await _arriving()).length,
      sales: keepPaidNow(await _salesOfDay(day, names), debts.deleted),
      expenses: await _expensesOfDay(day),
      credits: debts.credits,
      stockChanges: [
        for (final a in await adjustments.get())
          _adjustmentEvent(a, products[a.productId]),
      ],
      deletedSales: [
        for (final row in await deleted.get())
          (sale: _sale(row, names), deletedAt: row.updatedAt),
      ],
    );
  });

  @override
  Stream<Map<DateTime, DayTotals>> watchDayTotals() => db
      .customSelect(
        'SELECT 1',
        readsFrom: {db.sales, db.credits, db.creditPayments},
      )
      .watch()
      .asyncMap((_) async {
        final sales = db.sales;
        final query = db.selectOnly(sales)
          ..addColumns([
            sales.id,
            sales.receiptId,
            sales.soldAt,
            sales.total,
            sales.unitPrice,
            sales.unitCost,
            sales.qty,
          ])
          ..where(sales.deleted.equals(false));
        final rows = await query.get();
        return buildDayTotals(
          sales: rows.map(
            (row) => (
              key: saleKey(
                saleId: row.read(sales.id)!,
                receiptId: row.read(sales.receiptId),
              ),
              soldAt: row.read(sales.soldAt)!,
              total: row.read(sales.total)!,
              profit: Sale.profitOf(
                unitPrice: row.read(sales.unitPrice)!,
                unitCost: row.read(sales.unitCost),
                qty: row.read(sales.qty)!,
              ),
            ),
          ),
          credits: (await _loadDebts()).credits,
        );
      });

  @override
  Future<ExportBundle> exportBundle(ReportPeriod period) =>
      db.transaction(() async {
        final now = DateTime.now();
        final since = periodStart(period, now);

        // Unfiltered product read: exported sales of soft-deleted products
        // must still resolve their names.
        final productRows = await db.select(db.products).get();
        final names = {for (final p in productRows) p.id: p.name};

        // Filter in SQL (like _computeReport) so a long sales history isn't
        // loaded into memory just to be discarded; buildExportBundle applies
        // the same strict window again, harmlessly, for store parity.
        var salesQuery = db.select(db.sales)
          ..where((s) => s.deleted.equals(false));
        if (since != null) {
          salesQuery = salesQuery
            ..where((s) => s.soldAt.isBiggerThanValue(since));
        }
        final saleRows = await salesQuery.get();

        var expensesQuery = db.select(db.expenses)
          ..where((e) => e.deleted.equals(false));
        if (since != null) {
          expensesQuery = expensesQuery
            ..where((e) => e.spentOn.isBiggerThanValue(since));
        }
        final expenseRows = await expensesQuery.get();

        final debts = await _loadDebts();

        return buildExportBundle(
          period: period,
          sales: keepPaidNow(
            saleRows.map((row) => _sale(row, names)),
            debts.deleted,
          ),
          expenses: expenseRows.map(_expense).toList(),
          credits: debts.credits,
          arriving: (await _arriving()).length,
          now: now,
        );
      });

  Future<ReportData> _computeReport(ReportPeriod period) =>
      db.transaction(() async {
        final since = periodStart(period, DateTime.now());

        final productRows = await db.select(db.products).get();
        final names = {for (final p in productRows) p.id: p.name};

        var salesQuery = db.select(db.sales)
          ..where((s) => s.deleted.equals(false));
        if (since != null) {
          salesQuery = salesQuery
            ..where((s) => s.soldAt.isBiggerThanValue(since));
        }
        final sales = (await salesQuery.get())
            .map((row) => _sale(row, names))
            .toList();

        var expensesQuery = db.select(db.expenses)
          ..where((e) => e.deleted.equals(false));
        if (since != null) {
          expensesQuery = expensesQuery
            ..where((e) => e.spentOn.isBiggerThanValue(since));
        }
        final expenses = (await expensesQuery.get()).map(_expense).toList();

        final debts = await _loadDebts();

        return buildReport(
          sales: keepPaidNow(sales, debts.deleted),
          expenses: expenses,
          credits: debts.credits,
          since: since,
        );
      });
}
