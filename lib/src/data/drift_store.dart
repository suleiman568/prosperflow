import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import 'data_store.dart';
import 'db/app_database.dart';
import 'models.dart';
import '../receipts/receipt_builder.dart';
import '../receipts/receipt_number.dart';
import '../utils/qty.dart';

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
          '(SELECT COALESCE(SUM(qty), 0) FROM sales WHERE product_id = ?1)'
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
      '(SELECT COALESCE(SUM(qty), 0) FROM sales WHERE product_id = products.id)'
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
        // indistinguishable from a successful one over the wire.
        await db.delete(db.outbox).go();
        await db.delete(db.credits).go();
        await db.delete(db.sales).go();
        await db.delete(db.expenses).go();
        await db.delete(db.stockAdjustments).go();
        await db.delete(db.products).go();
        await db.delete(db.receipts).go();
        await db.delete(db.businessProfiles).go();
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
    });
  }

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
  );

  Expense _expense(ExpenseRow row) => Expense(
    id: row.id,
    description: row.description,
    amount: row.amount,
    category: row.category,
    spentOn: row.spentOn,
  );

  Credit _credit(CreditRow row) => Credit(
    saleId: row.saleId,
    customerName: row.customerName,
    amount: row.amount,
    product: row.product,
    status: row.status,
    soldAt: row.soldAt,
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
              delta: stock,
              reason: 'opening',
              createdAt: now,
            ),
          );
      await _appendOutbox('stock_adjustment', openingId, 'create', {
        'id': openingId,
        'product_id': id,
        'delta': stock,
        'reason': 'opening',
        'created_at': now.toIso8601String(),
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
        'updated_at': now.toIso8601String(),
      });
      await recomputeStock(id);
    });
  }

  @override
  Future<void> updateProduct({
    required String id,
    required String name,
    required String unit,
    required int buyPrice,
    required int sellPrice,
    required int lowStockThreshold,
  }) async {
    final now = DateTime.now();
    await db.transaction(() async {
      await (db.update(db.products)..where((p) => p.id.equals(id))).write(
        ProductsCompanion(
          name: Value(name),
          unit: Value(unit),
          buyPrice: Value(buyPrice),
          sellPrice: Value(sellPrice),
          lowStockThreshold: Value(lowStockThreshold),
          updatedAt: Value(now),
          synced: const Value(false),
        ),
      );
      await _appendOutbox('product', id, 'update', {
        'id': id,
        'name': name,
        'unit': unit,
        'buy_price': buyPrice,
        'sell_price': sellPrice,
        'low_stock_threshold': lowStockThreshold,
        'updated_at': now.toIso8601String(),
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
        'updated_at': now.toIso8601String(),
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
              delta: quantity,
              reason: 'restock',
              createdAt: now,
            ),
          );
      await _appendOutbox('stock_adjustment', id, 'create', {
        'id': id,
        'product_id': productId,
        'delta': quantity,
        'reason': 'restock',
        'created_at': now.toIso8601String(),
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
    final query = db.select(db.sales);
    return query.watch().map((rows) {
      final since = start();
      var total = 0;
      var count = 0;
      for (final row in rows) {
        if (!row.soldAt.isBefore(since)) {
          total += row.total;
          count++;
        }
      }
      return SalesStats(total: total, count: count);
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
    Future<String?> read(String key) async => (await (db.select(
      db.meta,
    )..where((m) => m.key.equals(key))).getSingleOrNull())?.value;
    Future<void> write(String key, String value) => db
        .into(db.meta)
        .insertOnConflictUpdate(MetaCompanion.insert(key: key, value: value));

    var code = await read(receiptCodeKey);
    if (code == null) {
      code = newReceiptDeviceCode();
      await write(receiptCodeKey, code);
    }
    final seq = (int.tryParse(await read(receiptSeqKey) ?? '') ?? 0) + 1;
    await write(receiptSeqKey, '$seq');
    return formatReceiptNumber(code, seq);
  }

  @override
  Future<String> recordSale({
    required String productId,
    required double qty,
    required PaymentMethod method,
    required Fulfilment fulfilment,
    int? unitPrice,
    String? customerName,
    String? location,
  }) async {
    return db.transaction(() async {
      final product = await (db.select(
        db.products,
      )..where((p) => p.id.equals(productId))).getSingle();
      final saleId = _uuid.v4();
      final receiptId = _uuid.v4();
      final now = DateTime.now();
      final price = unitPrice ?? product.sellPrice;
      // Keep the normal price only when this sale deviates from it.
      final listPrice = price == product.sellPrice ? null : product.sellPrice;
      // Rounded to whole Naira: half a ₦1,600 bottle is ₦800, and money
      // stays integer everywhere.
      final total = (qty * price).round();
      // Credit is all-or-nothing for now: nothing changes hands at the till.
      final amountPaid = method == PaymentMethod.credit ? 0 : total;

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
        'sold_at': now.toIso8601String(),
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
        'sold_at': now.toIso8601String(),
        'receipt_id': receiptId,
      });

      // No stock write goes to the server here. The sale itself is the event;
      // pushing the absolute total it left behind is what used to lose a
      // concurrent sale made on another device. The local total is a cache,
      // recomputed from the events that now include this sale.
      await recomputeStock(productId);

      if (method == PaymentMethod.credit) {
        await db
            .into(db.credits)
            .insert(
              CreditsCompanion.insert(
                saleId: saleId,
                customerName: customerName ?? '',
                amount: total,
                product: '${product.name} × ${formatQty(qty)}',
                status: CreditStatus.owed,
                soldAt: now,
                updatedAt: now,
              ),
            );
        await _appendOutbox('credit', saleId, 'create', {
          'sale_id': saleId,
          'customer_name': customerName,
          'amount': total,
          'product': '${product.name} × ${formatQty(qty)}',
          'status': 'owed',
          'sold_at': now.toIso8601String(),
          'updated_at': now.toIso8601String(),
        });
      }
      return receiptId;
    });
  }

  /// Sales on [receiptId], named with their products' current names.
  Future<List<Sale>> _salesOn(String receiptId) async {
    final rows = await (db.select(
      db.sales,
    )..where((s) => s.receiptId.equals(receiptId))).get();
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
  Future<Receipt?> receipt(String receiptId) async {
    final row = await (db.select(
      db.receipts,
    )..where((r) => r.id.equals(receiptId))).getSingleOrNull();
    if (row == null) return null;
    // A receipt pulled ahead of its sales has nothing to print yet.
    final sales = await _salesOn(receiptId);
    if (sales.isEmpty) return null;
    return receiptFromSales(
      id: row.id,
      number: row.receiptNo,
      amountPaid: row.amountPaid,
      sales: sales,
    );
  }

  @override
  Future<Receipt?> receiptForSale(String saleId) async {
    final row = await (db.select(
      db.sales,
    )..where((s) => s.id.equals(saleId))).getSingleOrNull();
    if (row == null) return null;
    final receiptId = row.receiptId;
    // A sale naming a receipt this phone hasn't pulled yet gets null, not a
    // stand-in: a made-up number sent to a customer would never match the
    // one on the receipt they were given.
    if (receiptId != null) return receipt(receiptId);
    return legacyReceipt((await _named([row])).single);
  }

  // -------------------------------------------------------------- expenses

  // ------------------------------------------------------ business profile

  @override
  Stream<BusinessProfile?> watchBusinessProfile() {
    // Only this trader's row: the table is wiped when another trader binds,
    // and the row's id is the trader's id.
    return db.select(db.businessProfiles).watch().map((rows) {
      final row = rows.firstOrNull;
      if (row == null) return null;
      return BusinessProfile(name: row.name, phone: row.phone, logo: row.logo);
    });
  }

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
        'updated_at': now.toIso8601String(),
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
        'spent_on': spentOn.toIso8601String(),
        'updated_at': now.toIso8601String(),
      });
    });
  }

  @override
  Future<void> deleteExpense(String id) async {
    final now = DateTime.now();
    await db.transaction(() async {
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
        'updated_at': now.toIso8601String(),
      });
    });
  }

  // --------------------------------------------------------------- credits

  @override
  Stream<List<Credit>> watchOwedCredits() {
    final query = db.select(db.credits)
      ..where((c) => c.status.equalsValue(CreditStatus.owed))
      ..orderBy([(c) => OrderingTerm.desc(c.soldAt)]);
    return query.watch().map((rows) => rows.map(_credit).toList());
  }

  @override
  Future<void> markCreditPaid(String saleId) async {
    final now = DateTime.now();
    await db.transaction(() async {
      await (db.update(
        db.credits,
      )..where((c) => c.saleId.equals(saleId))).write(
        CreditsCompanion(
          status: const Value(CreditStatus.paid),
          paidAt: Value(now),
          updatedAt: Value(now),
          synced: const Value(false),
        ),
      );
      await _appendOutbox('credit', saleId, 'update', {
        'sale_id': saleId,
        'status': 'paid',
        'paid_at': now.toIso8601String(),
        'updated_at': now.toIso8601String(),
      });
    });
  }

  // --------------------------------------------------------------- reports

  @override
  Stream<ReportData> watchReport(ReportPeriod period) {
    // A trivial query watching every table the report reads from; each
    // change re-runs the aggregation below.
    final tick = db.customSelect(
      'SELECT 1',
      readsFrom: {db.sales, db.expenses, db.credits, db.products},
    );
    return tick.watch().asyncMap((_) => _computeReport(period));
  }

  @override
  Stream<TodayHistory> watchTodayHistory() {
    final tick = db.customSelect(
      'SELECT 1',
      readsFrom: {db.sales, db.products, db.credits},
    );
    return tick.watch().asyncMap((_) => _computeTodayHistory());
  }

  Future<TodayHistory> _computeTodayHistory() async {
    // One clock read for both the query window and the aggregation, so a
    // midnight rollover mid-computation can't split "today" in two.
    final now = DateTime.now();

    // Unfiltered product read (like _computeReport): sales of soft-deleted
    // products must still resolve their names.
    final productRows = await db.select(db.products).get();
    final names = {for (final p in productRows) p.id: p.name};

    final saleRows = await (db.select(
      db.sales,
    )..where((s) => s.soldAt.isBiggerOrEqualValue(startOfToday(now)))).get();

    final paidRows = await (db.select(
      db.credits,
    )..where((c) => c.status.equalsValue(CreditStatus.paid))).get();

    return buildTodayHistory(
      sales: saleRows.map((row) => _sale(row, names)).toList(),
      paidCreditSaleIds: {for (final c in paidRows) c.saleId},
      now: now,
    );
  }

  @override
  Future<ExportBundle> exportBundle(ReportPeriod period) async {
    final now = DateTime.now();
    final since = periodStart(period, now);

    // Unfiltered product read: exported sales of soft-deleted products
    // must still resolve their names.
    final productRows = await db.select(db.products).get();
    final names = {for (final p in productRows) p.id: p.name};

    // Filter in SQL (like _computeReport) so a long sales history isn't
    // loaded into memory just to be discarded; buildExportBundle applies
    // the same strict window again, harmlessly, for store parity.
    var salesQuery = db.select(db.sales);
    if (since != null) {
      salesQuery = salesQuery..where((s) => s.soldAt.isBiggerThanValue(since));
    }
    final saleRows = await salesQuery.get();

    var expensesQuery = db.select(db.expenses)
      ..where((e) => e.deleted.equals(false));
    if (since != null) {
      expensesQuery = expensesQuery
        ..where((e) => e.spentOn.isBiggerThanValue(since));
    }
    final expenseRows = await expensesQuery.get();

    final paidRows = await (db.select(
      db.credits,
    )..where((c) => c.status.equalsValue(CreditStatus.paid))).get();

    return buildExportBundle(
      period: period,
      sales: saleRows.map((row) => _sale(row, names)).toList(),
      expenses: expenseRows.map(_expense).toList(),
      paidCreditSaleIds: {for (final c in paidRows) c.saleId},
      now: now,
    );
  }

  Future<ReportData> _computeReport(ReportPeriod period) async {
    final since = periodStart(period, DateTime.now());

    final productRows = await db.select(db.products).get();
    final names = {for (final p in productRows) p.id: p.name};

    var salesQuery = db.select(db.sales);
    if (since != null) {
      salesQuery = salesQuery..where((s) => s.soldAt.isBiggerThanValue(since));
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

    final paidRows = await (db.select(
      db.credits,
    )..where((c) => c.status.equalsValue(CreditStatus.paid))).get();

    return buildReport(
      sales: sales,
      expenses: expenses,
      paidCreditSaleIds: {for (final c in paidRows) c.saleId},
    );
  }
}
