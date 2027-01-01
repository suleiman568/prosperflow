import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../models.dart';
import '../../utils/dates.dart';

part 'app_database.g.dart';

/// Fixed namespace for reconstructed opening events. Any constant UUID does;
/// this one exists so the derivation below cannot collide with some other
/// name-based scheme later.
const _openingNamespace = 'f789bb90-334b-43ff-b37c-d99a2da229f7';

/// The id of the opening event reconstructed for [productId] during the v6
/// upgrade.
///
/// It has to be a real UUID and it has to be deterministic, and the two
/// requirements pull in opposite directions.
///
/// A real UUID because the server's `stock_adjustments.id` column is `uuid`:
/// a readable id like `opening-<product>` is rejected by Postgres outright,
/// and a rejected row sits at the head of the outbox forever — the flush stops
/// on the first failure, so every later push and every pull queues up behind
/// one row that can never succeed.
///
/// Deterministic because a trader may upgrade two phones. Both hold the same
/// ledger and both reconstruct the same opening, so a random id on each would
/// give the server two events where there was one movement, and their stock
/// would double. A v5 name-based UUID comes out the same on every device that
/// derives it from the same product, so the second one upserts onto the first.
String openingAdjustmentId(String productId) =>
    const Uuid().v5(_openingNamespace, productId);

/// Client-side mirror of the Backend Plan schema (§3). All row IDs are
/// client-generated UUIDs; `synced` drives the "waiting to sync" UI and the
/// outbox drives push sync (Stage 3).
@DataClassName('ProductRow')
class Products extends Table {
  TextColumn get id => text()();
  TextColumn get name => text()();
  TextColumn get unit => text()();

  /// Real since v8: half-bottle sales leave fractional stock (2.5).
  RealColumn get stock => real()();
  IntColumn get buyPrice => integer()();
  IntColumn get sellPrice => integer()();
  IntColumn get lowStockThreshold =>
      integer().withDefault(const Constant(10))();
  DateTimeColumn get updatedAt => dateTime()();
  BoolColumn get deleted => boolean().withDefault(const Constant(false))();
  BoolColumn get synced => boolean().withDefault(const Constant(false))();

  @override
  Set<Column> get primaryKey => {id};
}

@DataClassName('SaleRow')
class Sales extends Table {
  TextColumn get id => text()();
  TextColumn get productId => text()();

  /// Real since v8, so a trader can sell half a bottle (0.5).
  RealColumn get qty => real()();
  IntColumn get unitPrice => integer()();

  /// Buy price snapshot at sale time (v3). Null on pre-v3 sales, where
  /// profit is unknowable and shown as "—".
  IntColumn get unitCost => integer().nullable()();

  /// The product's normal sell price when this sale was discounted (v4).
  /// Null when the sale went for the normal price — only set when
  /// unitPrice differs, so history can show "₦X off ₦Y".
  IntColumn get listPrice => integer().nullable()();

  IntColumn get total => integer()();
  TextColumn get method => textEnum<PaymentMethod>()();
  TextColumn get fulfilment => textEnum<Fulfilment>()();
  TextColumn get customerName => text().nullable()();
  TextColumn get location => text().nullable()();
  DateTimeColumn get soldAt => dateTime()();

  /// The receipt this sale is printed on (v9). Null on sales recorded before
  /// receipts existed, and on sales pulled from a phone still on an older
  /// build; those show a number derived from the sale's own id.
  TextColumn get receiptId => text().nullable()();

  /// Naira taken at the till on a credit sale (v13). Null on every other sale
  /// and on credits with nothing paid up front.
  IntColumn get paidNow => integer().nullable()();

  /// The second way a sale was paid, and how much of [total] that was (v15).
  /// The rest was by [method]. Both null on a sale paid one way.
  TextColumn get secondMethod => textEnum<PaymentMethod>().nullable()();
  IntColumn get secondAmount => integer().nullable()();

  /// How [paidNow] was paid (v14). Null when nothing was.
  TextColumn get paidNowMethod => textEnum<PaymentMethod>().nullable()();

  /// A deleted sale (v11) stays as a row, so the deletion syncs like any other
  /// change and stock history can still say it happened. Every total, report
  /// and stock count leaves it out.
  BoolColumn get deleted => boolean().withDefault(const Constant(false))();

  /// When the sale was last edited or deleted (v11); null if it never was.
  DateTimeColumn get updatedAt => dateTime().nullable()();

  BoolColumn get synced => boolean().withDefault(const Constant(false))();

  @override
  Set<Column> get primaryKey => {id};
}

/// A numbered receipt (v9). Holds only what its sales cannot tell you: the
/// number the customer was given and the money taken at the till. Items and
/// totals are read from the sales that point here, so the two can never
/// disagree.
@DataClassName('ReceiptRow')
class Receipts extends Table {
  TextColumn get id => text()();

  /// e.g. "7K3F-0042". See receipts/receipt_number.dart.
  TextColumn get receiptNo => text()();

  /// Whole Naira taken at the till; 0 on a credit sale. As first recorded: a
  /// printed receipt works it out from the sales, which can be edited.
  IntColumn get amountPaid => integer()();

  /// How many products were sold on it (v15), so that another phone can tell
  /// when some of them have not arrived yet. Null when the phone that made it
  /// did not say.
  IntColumn get itemCount => integer().nullable()();

  DateTimeColumn get soldAt => dateTime()();
  BoolColumn get synced => boolean().withDefault(const Constant(false))();

  @override
  Set<Column> get primaryKey => {id};
}

/// The trader's business, for receipt headers (v10). One row per trader:
/// [id] is the trader's id, so two phones that each set it up offline write
/// the same row rather than two.
@DataClassName('BusinessProfileRow')
class BusinessProfiles extends Table {
  TextColumn get id => text()();
  TextColumn get name => text()();
  TextColumn get phone => text().nullable()();

  /// Logo image bytes. Local only: never pushed or pulled, so a pull leaves
  /// it alone and other phones print initials until a later change syncs
  /// logos through storage.
  BlobColumn get logo => blob().nullable()();

  DateTimeColumn get updatedAt => dateTime()();
  BoolColumn get synced => boolean().withDefault(const Constant(false))();

  @override
  Set<Column> get primaryKey => {id};
}

@DataClassName('ExpenseRow')
class Expenses extends Table {
  TextColumn get id => text()();
  TextColumn get description => text()();
  IntColumn get amount => integer()();
  TextColumn get category => textEnum<ExpenseCategory>()();
  DateTimeColumn get spentOn => dateTime()();
  DateTimeColumn get updatedAt => dateTime()();
  BoolColumn get deleted => boolean().withDefault(const Constant(false))();
  BoolColumn get synced => boolean().withDefault(const Constant(false))();

  @override
  Set<Column> get primaryKey => {id};
}

@DataClassName('CreditRow')
class Credits extends Table {
  TextColumn get saleId => text()();
  TextColumn get customerName => text()();

  /// The customer's phone number, if given (v13).
  TextColumn get customerPhone => text().nullable()();
  IntColumn get amount => integer()();
  TextColumn get product => text()();
  TextColumn get status => textEnum<CreditStatus>()();
  DateTimeColumn get soldAt => dateTime()();
  DateTimeColumn get paidAt => dateTime().nullable()();
  DateTimeColumn get updatedAt => dateTime()();
  BoolColumn get synced => boolean().withDefault(const Constant(false))();

  @override
  Set<Column> get primaryKey => {saleId};
}

/// A payment on a credit (v13).
///
/// What is left to pay is the credit less these, worked out on each phone, for
/// the reason [StockAdjustments] gives: rows from two phones add together,
/// where a stored balance would let the last phone to sync win.
@DataClassName('CreditPaymentRow')
class CreditPayments extends Table {
  TextColumn get id => text()();

  /// The credit it pays off.
  TextColumn get saleId => text()();
  IntColumn get amount => integer()();

  /// Cash, transfer or POS (v14).
  TextColumn get method =>
      textEnum<PaymentMethod>().withDefault(const Constant('cash'))();

  /// The name of the shop phone it was recorded on, at the time.
  TextColumn get phone => text()();
  DateTimeColumn get paidAt => dateTime()();
  DateTimeColumn get updatedAt => dateTime()();
  BoolColumn get deleted => boolean().withDefault(const Constant(false))();
  BoolColumn get synced => boolean().withDefault(const Constant(false))();

  @override
  Set<Column> get primaryKey => {id};
}

/// Every deliberate change to a product's stock level, as an event.
///
/// Stock is derived — the sum of these deltas minus everything sold — rather
/// than stored as a running total. A running total cannot survive two devices:
/// each pushes the absolute value it arrived at, so whichever writes last wins
/// and the other device's sales silently vanish from the count. Deltas and
/// sales are both facts that merge by union, so any set of devices that has
/// seen the same events computes the same stock.
@DataClassName('StockAdjustmentRow')
class StockAdjustments extends Table {
  TextColumn get id => text()();
  TextColumn get productId => text()();

  /// Signed: positive puts stock in, negative takes it out. Sales are not
  /// recorded here — they are already events in their own right.
  ///
  /// Real since v11, so half a broken bottle can be taken out.
  RealColumn get delta => real()();

  /// Why the stock moved: 'opening' when the product was created, 'restock'
  /// when stock was added, or a [StockReduction] name when it was reduced.
  TextColumn get reason => text()();

  DateTimeColumn get createdAt => dateTime()();
  BoolColumn get synced => boolean().withDefault(const Constant(false))();

  @override
  Set<Column> get primaryKey => {id};
}

/// The trader's manager settings (v11). One row per trader, keyed by the
/// trader's id like [BusinessProfiles], so the same PIN holds on every phone
/// signed in to the account.
@DataClassName('ManagerSettingsRow')
class ManagerSettings extends Table {
  TextColumn get id => text()();

  /// Salted hash of the manager PIN (see manager/manager_pin.dart); null when
  /// no PIN is set. The PIN itself is never stored.
  TextColumn get pinHash => text().nullable()();

  DateTimeColumn get updatedAt => dateTime()();
  BoolColumn get synced => boolean().withDefault(const Constant(false))();

  @override
  Set<Column> get primaryKey => {id};
}

/// Credit payments and expenses as they were recorded (v12), for the history.
///
/// Append-only: rows are written once and never edited, here or on the
/// server, so two phones' logs merge by union and nothing done later can
/// change what a row says happened.
@DataClassName('ActivityRow')
class ActivityLog extends Table {
  TextColumn get id => text()();

  /// A [MoneyEventKind] name.
  TextColumn get kind => text()();
  IntColumn get amount => integer()();
  TextColumn get title => text()();

  /// The name of the phone it was recorded on, at the time.
  TextColumn get phone => text()();

  /// The payment's or the expense's id. Entries from before v13 hold the
  /// credit's sale id instead of a payment's.
  TextColumn get refId => text()();
  DateTimeColumn get createdAt => dateTime()();
  BoolColumn get synced => boolean().withDefault(const Constant(false))();

  @override
  Set<Column> get primaryKey => {id};
}

/// Small key/value side table for local bookkeeping that is not the
/// trader's data: which trader this database belongs to, and (once pulls
/// land) the per-entity sync cursors.
@DataClassName('MetaRow')
class Meta extends Table {
  TextColumn get key => text()();
  TextColumn get value => text()();

  @override
  Set<Column> get primaryKey => {key};
}

/// Where an outbox row stands. Stored as text in [Outbox.status].
abstract final class OutboxStatus {
  /// Waiting its turn to be pushed.
  static const pending = 'pending';

  /// The server refused this row for a reason specific to it. Set aside so the
  /// rows behind it can still go out; the trader retries it by hand.
  static const stuck = 'stuck';

  /// Depends on a stuck row (see [Outbox.blockedBySeq]), so sending it first
  /// would put it on the server out of order. Released with that row.
  static const blocked = 'blocked';
}

/// Outbox per Backend Plan §5: every local write appends a mutation here;
/// a background task flushes it to the server in order (Stage 3).
@DataClassName('OutboxRow')
@TableIndex(name: 'outbox_status_seq', columns: {#status, #seq})
class Outbox extends Table {
  IntColumn get seq => integer().autoIncrement()();
  TextColumn get entity => text()();
  TextColumn get entityId => text()();
  TextColumn get op => text()();
  TextColumn get payloadJson => text()();
  DateTimeColumn get createdAt => dateTime()();

  // v7: a row the server refuses no longer holds up the rows behind it.

  /// One of [OutboxStatus]. Only `pending` rows are pushed.
  TextColumn get status =>
      text().withDefault(const Constant(OutboxStatus.pending))();

  /// Failed attempts with an error that could not be classified. Such a row is
  /// set aside only after enough of them, spread over enough time.
  IntColumn get attempts => integer().withDefault(const Constant(0))();

  /// Postgres/PostgREST code (or a client-side label) of the last failure.
  TextColumn get lastErrorCode => text().nullable()();

  /// Readable message of the last failure, for the review sheet and reports.
  TextColumn get lastError => text().nullable()();

  DateTimeColumn get lastAttemptAt => dateTime().nullable()();

  /// For a `blocked` row, the `seq` of the stuck row it waits on.
  IntColumn get blockedBySeq => integer().nullable()();
}

@DriftDatabase(
  tables: [
    Products,
    Sales,
    Expenses,
    Credits,
    Outbox,
    Meta,
    StockAdjustments,
    Receipts,
    BusinessProfiles,
    ManagerSettings,
    ActivityLog,
    CreditPayments,
  ],
)
class AppDatabase extends _$AppDatabase {
  AppDatabase(super.executor);

  @override
  int get schemaVersion => 15;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    // All or nothing. Without the transaction each step is kept as it runs but
    // the version is only written at the end, so an upgrade cut short (the
    // app closed, the storage full) starts again from the first step on a
    // database that already has it, fails, and keeps the trader out for good.
    onUpgrade: (m, from, to) => transaction(() async {
      if (from < 2) {
        // v2: expenses become soft-deletable, like products.
        await _addColumnIfMissing(m, expenses, expenses.deleted);
      }
      if (from < 3) {
        // v3: sales snapshot the buy price for profit reporting.
        await _addColumnIfMissing(m, sales, sales.unitCost);
      }
      if (from < 4) {
        // v4: discounted sales keep the normal price for display.
        await _addColumnIfMissing(m, sales, sales.listPrice);
      }
      if (from < 5) {
        // v5: local bookkeeping, starting with the owning trader. Existing
        // installs have no trader recorded, so the first sign-in after
        // upgrading adopts the database rather than wiping it — the data
        // already belongs to whoever is signed in on that device.
        await m.createTable(meta);
      }
      if (from < 6) {
        // v6: stock becomes derived. Every existing product needs the opening
        // event its current total implies — current stock already has its
        // sales subtracted, so the opening level is stock + everything sold.
        // Reconstructing it this way means the derived value comes out equal
        // to what the trader sees today rather than jumping.
        await m.createTable(stockAdjustments);
        final products = await select(this.products).get();
        for (final product in products) {
          final sold = await customSelect(
            'SELECT COALESCE(SUM(qty), 0) AS n FROM sales '
            'WHERE product_id = ?',
            variables: [Variable<String>(product.id)],
          ).getSingle().then((row) => row.read<int>('n'));
          // Pre-v8 stock is always whole, so rounding loses nothing.
          final opening = (product.stock + sold).round();
          final openingId = openingAdjustmentId(product.id);
          await into(stockAdjustments).insert(
            StockAdjustmentsCompanion.insert(
              id: openingId,
              productId: product.id,
              delta: opening.toDouble(),
              reason: 'opening',
              createdAt: product.updatedAt,
            ),
          );
          // Queued, not just written. The server has no adjustments for
          // products that predate this table, and only this device can work
          // out what they were — it is the one holding the total the
          // reconstruction is derived from. Left local, another device would
          // pull these products and their sales with no opening to offset
          // them, and derive every stock level as zero.
          await into(outbox).insert(
            OutboxCompanion.insert(
              entity: 'stock_adjustment',
              entityId: openingId,
              op: 'create',
              payloadJson: jsonEncode({
                'id': openingId,
                'product_id': product.id,
                'delta': opening,
                'reason': 'opening',
                'created_at': wireTime(product.updatedAt),
              }),
              createdAt: product.updatedAt,
            ),
          );
        }
      }
      if (from < 7) {
        // v7: outbox rows can be set aside. Every row already queued is
        // simply pending, which is what the defaults say, so behaviour on
        // upgrade is unchanged until something is actually refused.
        await _addColumnIfMissing(m, outbox, outbox.status);
        await _addColumnIfMissing(m, outbox, outbox.attempts);
        await _addColumnIfMissing(m, outbox, outbox.lastErrorCode);
        await _addColumnIfMissing(m, outbox, outbox.lastError);
        await _addColumnIfMissing(m, outbox, outbox.lastAttemptAt);
        await _addColumnIfMissing(m, outbox, outbox.blockedBySeq);
        await customStatement('DROP INDEX IF EXISTS outbox_status_seq');
        await m.createIndex(outboxStatusSeq);
      }
      if (from < 8) {
        // v8: sales.qty and products.stock become REAL so half-bottle sales
        // record as 0.5. Rebuilding the tables copies every row across;
        // whole-number quantities keep their value exactly.
        // receipt_id is v9's, and deleted and updated_at are v11's, but the
        // rebuild uses today's definition: they must be created empty, not
        // copied from a table that lacks them (an unresolved "receipt_id" in
        // SQLite reads as the string literal).
        await m.alterTable(
          TableMigration(
            sales,
            newColumns: [
              sales.receiptId,
              sales.paidNow,
              sales.paidNowMethod,
              sales.secondMethod,
              sales.secondAmount,
              sales.deleted,
              sales.updatedAt,
            ],
          ),
        );
        await m.alterTable(TableMigration(products));
      }
      if (from < 9) {
        // v9: numbered receipts. Existing sales keep a null receipt id and
        // show a number derived from their own id, so no phone has to invent
        // (and sync) numbers for the past — two phones upgrading would invent
        // different ones.
        await m.createTable(receipts);
        // From below v8, the v8 rebuild above already created sales from
        // today's definition, receipt_id included.
        if (from >= 8) await _addColumnIfMissing(m, sales, sales.receiptId);
      }
      if (from < 10) {
        // v10: the business profile printed on receipts.
        await m.createTable(businessProfiles);
      }
      if (from < 11) {
        // v11: manager PIN, editable sales, and halves in stock changes.
        await m.createTable(managerSettings);
        // From below v8 the rebuild above already added these two.
        if (from >= 8) {
          await _addColumnIfMissing(m, sales, sales.deleted);
          await _addColumnIfMissing(m, sales, sales.updatedAt);
        }
        // From below v6 the table was just created with today's definition.
        if (from >= 6) await m.alterTable(TableMigration(stockAdjustments));
      }
      if (from < 12) {
        // v12: the log of credit payments and expenses.
        await m.createTable(activityLog);
      }
      if (from < 13) {
        // v13: credits paid in parts.
        await m.createTable(creditPayments);
        await _addColumnIfMissing(m, credits, credits.customerPhone);
        // From below v8 the rebuild above already added it.
        if (from >= 8) await _addColumnIfMissing(m, sales, sales.paidNow);
        // Fetch sales and credits from the beginning once. The old build threw
        // away the columns above when it pulled a row from a phone already on
        // this one, and its cursors have moved past those rows.
        await customStatement(
          "DELETE FROM meta WHERE key LIKE 'cursor:%:sale' "
          "OR key LIKE 'cursor:%:credit'",
        );
      }
      if (from < 14) {
        // v14: how money from credit customers was paid. Anything taken before
        // counts as cash.
        if (from >= 8) await _addColumnIfMissing(m, sales, sales.paidNowMethod);
        // From below v13 the table was usually just created with this column,
        // and sales are already fetched again.
        await _addColumnIfMissing(m, creditPayments, creditPayments.method);
        if (from == 13) {
          await customStatement(
            "DELETE FROM meta WHERE key LIKE 'cursor:%:sale' "
            "OR key LIKE 'cursor:%:credit_payment'",
          );
        }
      }
      if (from < 15) {
        // v15: many products on one receipt, and two ways of paying.
        // From below v8 the rebuild above already added these two.
        if (from >= 8) {
          await _addColumnIfMissing(m, sales, sales.secondMethod);
          await _addColumnIfMissing(m, sales, sales.secondAmount);
        }
        // Whatever the version: v9 leaves alone a receipts table that a newer
        // build, or an upgrade cut short, had already made without this.
        await _addColumnIfMissing(m, receipts, receipts.itemCount);
        // Fetch sales and receipts from the beginning once, as for v13.
        await customStatement(
          "DELETE FROM meta WHERE key LIKE 'cursor:%:sale' "
          "OR key LIKE 'cursor:%:receipt'",
        );
        await _forgetHeldCursors(const {'sale', 'receipt'});
      }
      // Drift writes this too, but only after the transaction. Written here,
      // the version can never disagree with the tables.
      await customStatement('PRAGMA user_version = $to');
    }),
  );

  /// Drops the pull cursors of [entities] from every ledger set aside for a
  /// trader who is signed out (see DriftStore), which come back as they were.
  Future<void> _forgetHeldCursors(Set<String> entities) async {
    final held = await (select(meta)..where((m) => m.key.like('held:%'))).get();
    for (final row in held) {
      final ledger = jsonDecode(row.value) as Map<String, dynamic>;
      (ledger['meta'] as Map<String, dynamic>).removeWhere(
        (key, _) =>
            key.startsWith('cursor:') && entities.contains(key.split(':').last),
      );
      await (update(meta)..where((m) => m.key.equals(row.key))).write(
        MetaCompanion(value: Value(jsonEncode(ledger))),
      );
    }
  }

  /// Adds [column] unless the table already has it.
  ///
  /// It can: builds before this one could stop half way through an upgrade,
  /// and putting an older build back over a newer one lowers the version but
  /// leaves the columns. What the column holds is kept.
  Future<void> _addColumnIfMissing(
    Migrator m,
    TableInfo<Table, dynamic> table,
    GeneratedColumn<Object> column,
  ) async {
    final present = await customSelect(
      'SELECT 1 FROM pragma_table_info(?) WHERE name = ?',
      variables: [
        Variable<String>(table.actualTableName),
        Variable<String>(column.name),
      ],
    ).get();
    if (present.isEmpty) await m.addColumn(table, column);
  }
}
