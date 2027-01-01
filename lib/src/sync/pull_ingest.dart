import 'package:drift/drift.dart';

import '../data/db/app_database.dart';
import '../data/drift_store.dart';
import '../data/models.dart';
import '../utils/qty.dart';
import 'sync_backend.dart';

/// Writes pulled rows into the local database.
///
/// Deliberately not part of [DataStore]. Every method there appends to the
/// outbox, because every method there represents something the trader did — so
/// putting pulled rows through it would queue them straight back to the server
/// they came from, and each pull would re-push everything it had just fetched.
/// This writes the tables directly and marks rows synced, because they are.
///
/// Rows carry client-generated primary keys and are upserted, so ingesting the
/// same row twice is a no-op. That is what lets a pull deliberately re-cover a
/// window of time without needing to know exactly what it already has.
class PullIngest {
  PullIngest(this.db, this.store);

  final AppDatabase db;
  final DriftStore store;

  /// Applies one page of [entity] rows.
  ///
  /// A product new to this device lands with a placeholder stock, since the
  /// value is derived and the wire carries none; one already here keeps the
  /// stock it has. [settleStock] works out the real value, and it
  /// works off the events rather than off anything reported from here — which
  /// is why this needs to report nothing.
  ///
  /// [trader] is who the page was fetched as. It is re-checked inside the
  /// write transaction, so a sign-in that lands mid-pull cannot leave the
  /// outgoing trader's rows in the incoming one's ledger: either this
  /// transaction commits first and the wipe clears it, or the wipe commits
  /// first and this sees the new owner and abandons. Checking before opening
  /// the transaction would leave exactly the gap that makes the race possible.
  Future<void> apply(
    String entity,
    List<Map<String, dynamic>> rows, {
    required String trader,
  }) async {
    if (rows.isEmpty) return;

    await db.transaction(() async {
      if (await DriftStore.ownerOf(db) != trader) throw TraderChanged();
      for (final row in rows) {
        switch (entity) {
          case 'product':
            await _product(row);
          case 'sale':
            await _sale(row);
          case 'expense':
            await _expense(row);
          case 'credit':
            await _credit(row);
          case 'credit_payment':
            await _creditPayment(row);
          case 'stock_adjustment':
            await _stockAdjustment(row);
          case 'receipt':
            await _receipt(row);
          case 'business_profile':
            await _businessProfile(row);
          case 'manager_settings':
            await _managerSettings(row);
          case 'activity':
            await _activity(row);
        }
      }
    });
  }

  /// Re-derives the stock cache from the events now on this device.
  ///
  /// Deliberately takes no list of what changed. Settling only what a pull
  /// reported touching means the repair is lost if the pull dies before
  /// reaching it, while the cursors it already advanced are durable — so a
  /// product that was new in that pull keeps the placeholder zero its insert
  /// left, and nothing re-pulls it to put it right.
  Future<void> settleStock() => store.reconcileStock();

  /// A local row still waiting to be pushed is the trader's most recent
  /// intent, so a pulled copy must not overwrite it — the push will settle it
  /// shortly. Only rows already agreed with the server are safe to replace.
  Future<bool> _hasUnpushed(String table, String column, String id) async {
    final rows = await db
        .customSelect(
          'SELECT 1 FROM $table WHERE $column = ? AND synced = 0 LIMIT 1',
          variables: [Variable<String>(id)],
        )
        .get();
    return rows.isNotEmpty;
  }

  Future<void> _product(Map<String, dynamic> row) async {
    final id = row['id'] as String;
    if (await _hasUnpushed('products', 'id', id)) return;
    final product = ProductsCompanion.insert(
      id: id,
      name: row['name'] as String,
      unit: row['unit'] as String,
      // Derived locally and absent from the wire. Only a product new to this
      // device lands at zero, until settleStock works it out.
      stock: 0,
      buyPrice: row['buy_price'] as int,
      sellPrice: row['sell_price'] as int,
      lowStockThreshold: Value((row['low_stock_threshold'] as int?) ?? 10),
      updatedAt: DateTime.parse(row['updated_at'] as String),
      deleted: Value((row['deleted'] as bool?) ?? false),
      synced: const Value(true),
    );
    // A product already here keeps its stock. The two-minute rewind pulls the
    // latest edited product again on every sync, and writing zero over it
    // made Record Sale refuse to sell it until the rest of the pull was done.
    await db
        .into(db.products)
        .insert(
          product,
          onConflict: DoUpdate(
            (_) => product.copyWith(stock: const Value.absent()),
          ),
        );
  }

  Future<void> _sale(Map<String, dynamic> row) async {
    final id = row['id'] as String;
    if (await _hasUnpushed('sales', 'id', id)) return;
    await db
        .into(db.sales)
        .insertOnConflictUpdate(
          SalesCompanion.insert(
            id: id,
            productId: row['product_id'] as String,
            // numeric on the server since half-bottle sales; JSON may carry
            // 1, 1.0 or 0.5.
            qty: roundQty((row['qty'] as num).toDouble()),
            unitPrice: row['unit_price'] as int,
            unitCost: Value(row['unit_cost'] as int?),
            listPrice: Value(row['list_price'] as int?),
            total: row['total'] as int,
            method: PaymentMethod.values.byName(row['method'] as String),
            fulfilment: Fulfilment.values.byName(row['fulfilment'] as String),
            customerName: Value(row['customer_name'] as String?),
            location: Value(row['location'] as String?),
            soldAt: DateTime.parse(row['sold_at'] as String),
            // Absent from servers that predate receipts, and null on sales
            // made by phones still on an older build.
            receiptId: Value(row['receipt_id'] as String?),
            paidNow: Value(row['paid_now'] as int?),
            paidNowMethod: Value(
              PaymentMethod.values.asNameMap()[row['paid_now_method']],
            ),
            secondMethod: Value(
              PaymentMethod.values.asNameMap()[row['second_method']],
            ),
            secondAmount: Value(row['second_amount'] as int?),
            deleted: Value((row['deleted'] as bool?) ?? false),
            updatedAt: Value(
              DateTime.tryParse((row['updated_at'] as String?) ?? ''),
            ),
            synced: const Value(true),
          ),
        );
  }

  Future<void> _receipt(Map<String, dynamic> row) async {
    final id = row['id'] as String;
    if (await _hasUnpushed('receipts', 'id', id)) return;
    await db
        .into(db.receipts)
        .insertOnConflictUpdate(
          ReceiptsCompanion.insert(
            id: id,
            receiptNo: row['receipt_no'] as String,
            amountPaid: row['amount_paid'] as int,
            itemCount: Value(row['item_count'] as int?),
            soldAt: DateTime.parse(row['sold_at'] as String),
            synced: const Value(true),
          ),
        );
  }

  Future<void> _businessProfile(Map<String, dynamic> row) async {
    final id = row['id'] as String;
    if (await _hasUnpushed('business_profiles', 'id', id)) return;
    await db
        .into(db.businessProfiles)
        .insertOnConflictUpdate(
          // No logo here: it never leaves the phone it was chosen on, and an
          // upsert only writes the columns it is given, so this phone's logo
          // survives the pull.
          BusinessProfilesCompanion.insert(
            id: id,
            name: row['name'] as String,
            phone: Value(row['phone'] as String?),
            updatedAt: DateTime.parse(row['updated_at'] as String),
            synced: const Value(true),
          ),
        );
  }

  Future<void> _managerSettings(Map<String, dynamic> row) async {
    final id = row['id'] as String;
    // A PIN waiting from a version that changed it offline never outranks one
    // on the server, even while it is set aside as refused.
    if (row['pin_hash'] == null &&
        await _hasUnpushed('manager_settings', 'id', id)) {
      return;
    }
    await db
        .into(db.managerSettings)
        .insertOnConflictUpdate(
          ManagerSettingsCompanion.insert(
            id: id,
            pinHash: Value(row['pin_hash'] as String?),
            updatedAt: DateTime.parse(row['updated_at'] as String),
            synced: const Value(true),
          ),
        );
  }

  Future<void> _activity(Map<String, dynamic> row) => db
      .into(db.activityLog)
      .insertOnConflictUpdate(
        // No check for unpushed edits: a log entry is never edited.
        ActivityLogCompanion.insert(
          id: row['id'] as String,
          kind: row['kind'] as String,
          amount: row['amount'] as int,
          title: row['title'] as String,
          phone: row['phone'] as String,
          refId: row['ref_id'] as String,
          createdAt: DateTime.parse(row['created_at'] as String),
          synced: const Value(true),
        ),
      );

  Future<void> _expense(Map<String, dynamic> row) async {
    final id = row['id'] as String;
    if (await _hasUnpushed('expenses', 'id', id)) return;
    await db
        .into(db.expenses)
        .insertOnConflictUpdate(
          ExpensesCompanion.insert(
            id: id,
            description: row['description'] as String,
            amount: row['amount'] as int,
            category: ExpenseCategory.values.byName(row['category'] as String),
            spentOn: DateTime.parse(row['spent_on'] as String),
            updatedAt: DateTime.parse(row['updated_at'] as String),
            deleted: Value((row['deleted'] as bool?) ?? false),
            synced: const Value(true),
          ),
        );
  }

  Future<void> _credit(Map<String, dynamic> row) async {
    final saleId = row['sale_id'] as String;
    if (await _hasUnpushed('credits', 'sale_id', saleId)) return;
    final paidAt = row['paid_at'] as String?;
    await db
        .into(db.credits)
        .insertOnConflictUpdate(
          CreditsCompanion.insert(
            saleId: saleId,
            customerName: row['customer_name'] as String,
            customerPhone: Value(row['customer_phone'] as String?),
            amount: row['amount'] as int,
            product: (row['product'] as String?) ?? '',
            status: CreditStatus.values.byName(
              (row['status'] as String?) ?? 'owed',
            ),
            soldAt: DateTime.parse(
              (row['sold_at'] as String?) ?? row['updated_at'] as String,
            ),
            paidAt: Value(paidAt == null ? null : DateTime.parse(paidAt)),
            updatedAt: DateTime.parse(row['updated_at'] as String),
            synced: const Value(true),
          ),
        );
  }

  Future<void> _creditPayment(Map<String, dynamic> row) async {
    final id = row['id'] as String;
    if (await _hasUnpushed('credit_payments', 'id', id)) return;
    await db
        .into(db.creditPayments)
        .insertOnConflictUpdate(
          CreditPaymentsCompanion.insert(
            id: id,
            saleId: row['sale_id'] as String,
            amount: row['amount'] as int,
            method: Value(
              PaymentMethod.values.asNameMap()[row['method']] ??
                  PaymentMethod.cash,
            ),
            phone: row['phone'] as String,
            paidAt: DateTime.parse(row['paid_at'] as String),
            updatedAt: DateTime.parse(row['updated_at'] as String),
            deleted: Value((row['deleted'] as bool?) ?? false),
            synced: const Value(true),
          ),
        );
  }

  Future<void> _stockAdjustment(Map<String, dynamic> row) async {
    final id = row['id'] as String;
    if (await _hasUnpushed('stock_adjustments', 'id', id)) return;
    await db
        .into(db.stockAdjustments)
        .insertOnConflictUpdate(
          StockAdjustmentsCompanion.insert(
            id: id,
            productId: row['product_id'] as String,
            // A decimal on the server since stock can be reduced by halves.
            delta: roundQty(row['delta'] as num),
            reason: (row['reason'] as String?) ?? 'opening',
            createdAt: DateTime.parse(row['created_at'] as String),
            synced: const Value(true),
          ),
        );
  }
}
