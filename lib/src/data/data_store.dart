import 'dart:typed_data';

import '../utils/dates.dart';
import '../utils/naira.dart';
import '../utils/plural.dart';
import '../utils/qty.dart';
import 'baskets.dart';
import 'models.dart';

enum ReportPeriod { week, month, all }

/// One calendar day in Lagos. Adds up with the same code as Reports, so the
/// two can't disagree.
class DayHistory {
  const DayHistory({
    required this.day,
    required this.sales,
    required this.report,
    required this.soldOnCredit,
  });

  /// The moment the day starts in Lagos.
  final DateTime day;

  /// The day's sales by product, and the credit paid back.
  final TodayHistory sales;

  /// The day as a report: money received by method, and expenses.
  final ReportData report;

  /// What the day's sales put on credit, "Paid now" left out. Stays the same
  /// as customers pay, unlike [stillOwed].
  final int soldOnCredit;

  /// What is owed now on the day's sales.
  int get stillOwed => received(PaymentMethod.credit);

  /// Money taken by [method] that day: sales, "Paid now" on credit sales, and
  /// credit paid back. Before expenses, which don't say how they were paid.
  int received(PaymentMethod method) =>
      report.paymentBuckets.firstWhere((b) => b.method == method).amount;

  bool get isEmpty => sales.isEmpty && report.expensesCount == 0;
}

/// A sale that was deleted, and when. [deletedAt] is null only on a sale
/// deleted before the app kept that time.
typedef DeletedSale = ({Sale sale, DateTime? deletedAt});

/// A sale on credit with everything on it, who owes it, what was put on credit,
/// and what is left to pay now.
typedef CreditSale = ({
  List<Sale> products,
  String customer,
  int onCredit,
  int owed,
});

/// Everything the day report PDF prints, read in one go so that its figures
/// and its lists are from the same moment.
class DayReport {
  const DayReport({
    required this.history,
    required this.createdAt,
    required this.business,
    required this.backedUp,
    this.arriving = 0,
    required this.expenses,
    required this.creditSales,
    required this.creditPayments,
    required this.stockChanges,
    required this.deletedSales,
  });

  /// The day page's own figures.
  final DayHistory history;
  final DateTime createdAt;

  /// Null until the business has been set up.
  final BusinessProfile? business;

  /// Whether nothing on this phone is still waiting to reach the server, or
  /// was refused by it. Says nothing about the trader's other phones.
  final bool backedUp;

  /// How many baskets were only partly here; see [DataStore.watchArriving].
  final int arriving;

  // The lists are oldest first, as the day went.

  final List<Expense> expenses;
  final List<CreditSale> creditSales;
  final List<CreditPaymentEntry> creditPayments;

  /// Stock added or taken out by hand. Sales are not in it.
  final List<StockEvent> stockChanges;

  /// Sales made or deleted that day. None of them is in [history].
  final List<DeletedSale> deletedSales;
}

/// A day's totals for a heading or a list row.
class DayTotals {
  int _sales = 0;
  final _saleKeys = <String>{};
  int? _profit;
  int _missingCostCount = 0;
  int _paidBack = 0;

  int get sales => _sales;
  int get salesCount => _saleKeys.length;

  /// Margin over the sales with a recorded cost, like [TodayHistory.profit];
  /// null when there are none.
  int? get profit => _profit;
  bool get profitIsPartial => _profit != null && _missingCostCount > 0;

  /// What credit customers paid that day.
  int get paidBack => _paidBack;
}

/// The little that [buildDayTotals] needs of a sale, so that adding up years
/// of days doesn't mean reading every column of every sale. [key] is its
/// [saleKey].
typedef DaySale = ({String key, DateTime soldAt, int total, int? profit});

/// Everything a report export (PDF/CSV) needs for one period: raw rows plus
/// the aggregates the Reports screen shows. Read-only — building an export
/// never writes to the store or the outbox.
class ExportBundle {
  const ExportBundle({
    required this.period,
    required this.generatedAt,
    required this.sales,
    required this.expenses,
    required this.owed,
    required this.unpaid,
    this.arriving = 0,
    required this.creditPayments,
    required this.report,
  });

  final ReportPeriod period;
  final DateTime generatedAt;

  /// Newest first, names resolved (soft-deleted products included).
  final List<Sale> sales;

  /// Newest first, soft-deleted expenses excluded.
  final List<Expense> expenses;

  /// What is left to pay on each credit sale in [sales]; see [owedBySale].
  final Map<String, int> owed;

  /// See [unpaidSales].
  final Set<String> unpaid;

  /// How many baskets were only partly here; see [DataStore.watchArriving].
  final int arriving;

  /// Payments made in the period, newest first, whenever the sale was.
  final List<CreditPaymentEntry> creditPayments;

  /// Still owed on [sale] now; zero unless it was on credit.
  int owedOn(Sale sale) => owed[sale.id] ?? 0;

  /// Whether the debt [sale] is on was paid off.
  bool collected(Sale sale) =>
      sale.method == PaymentMethod.credit &&
      owedOn(sale) == 0 &&
      !unpaid.contains(sale.id);

  /// The same aggregates the Reports screen shows for [period].
  final ReportData report;

  /// Margin over sales that have a recorded cost; null when none do.
  int? get marginProfit {
    int? sum;
    for (final sale in sales) {
      final profit = sale.profit;
      if (profit != null) sum = (sum ?? 0) + profit;
    }
    return sum;
  }

  /// Sales recorded before cost tracking — excluded from [marginProfit].
  int get missingCostCount => report.missingCostCount;

  String get periodLabel => switch (period) {
    ReportPeriod.week => 'This Week',
    ReportPeriod.month => 'This Month',
    ReportPeriod.all => 'All Time',
  };
}

class ReportData {
  const ReportData({
    required this.salesTotal,
    required this.salesCount,
    required this.expensesTotal,
    required this.expensesCount,
    required this.stockExpensesTotal,
    required this.costedSalesTotal,
    required this.goodsCost,
    required this.missingCostCount,
    required this.costKnown,
    required this.topProducts,
    required this.paymentBuckets,
    required this.fromCredit,
  });

  final int salesTotal;
  final int salesCount;
  final int expensesTotal;
  final int expensesCount;

  /// The part of [expensesTotal] filed under "Stock": goods bought to sell.
  final int stockExpensesTotal;

  /// The part of [salesTotal] whose buying cost was recorded. Smaller than
  /// it only while sales from before cost tracking are in the period.
  final int costedSalesTotal;

  /// What the goods in [costedSalesTotal] cost to buy.
  final int goodsCost;

  /// Sales with no recorded buying cost, which [profit] leaves out.
  final int missingCostCount;

  /// Whether anything sold has a recorded buying cost, or nothing was sold.
  final bool costKnown;

  final List<TopProduct> topProducts;

  /// Money by how it came in, [fromCredit] included, on the day it was paid.
  /// Credit is what is still owed on the period's sales. So in one
  /// period these need not add up to [salesTotal]: a payment today can be for
  /// goods sold last month.
  final List<PaymentBucket> paymentBuckets;

  /// What credit customers paid in the period, when the goods were sold or
  /// later, by how they paid. Only methods that were used are in it.
  final Map<PaymentMethod, int> fromCredit;

  /// Expenses that come off [profit]. Stock purchases don't: goods come off as
  /// [goodsCost] when they are sold, and would otherwise be counted twice.
  int get runningExpenses => expensesTotal - stockExpensesTotal;

  /// Sales − cost of the goods sold − running expenses. Null when there are
  /// sales but no buying cost for any of them, so profit can't be known.
  int? get profit =>
      costKnown ? costedSalesTotal - goodsCost - runningExpenses : null;
}

/// What one trader still has to back up from this phone.
class UnsentRecords {
  const UnsentRecords({
    required this.traderId,
    required this.sales,
    required this.changes,
    this.shopName,
    this.setAside = false,
  });

  final String traderId;

  /// How many sales, and how many changes in all, sales included. Counts what
  /// the server refused as well as what is waiting its turn.
  final int sales;
  final int changes;

  /// Null when they never filled in their business details.
  final String? shopName;

  /// Already set aside because another account took over the phone, rather
  /// than still in the open ledger.
  final bool setAside;
}

/// The app's single data access surface. Screens only talk to this.
///
/// Per the Backend Plan, the local store is the source of truth: every
/// method works offline instantly. The Drift implementation also appends
/// each mutation to the outbox, which the sync engine (Stage 3) flushes
/// to Supabase when connectivity allows.
abstract class DataStore {
  /// Binds this store to [traderId], clearing everything local first if it
  /// currently holds a different trader's ledger.
  ///
  /// Local rows carry no trader column — a phone holds one trader's books —
  /// so isolation comes from owning the whole database rather than filtering
  /// per row. Without this, a second trader signing in on the same phone sees
  /// the first's products and sales, and any edit they make to those rows is
  /// refused by row-level security and then dropped without a trace, because
  /// PostgREST answers an update that matches nothing with 204 rather than an
  /// error.
  ///
  /// A store with no owner recorded adopts [traderId] and keeps its data:
  /// that is a fresh install, or one upgrading from before this existed,
  /// where the ledger already belongs to whoever is signing in.
  ///
  /// Records the last trader never backed up are not lost: their whole ledger
  /// is set aside on the phone, and comes back when they sign in here again.
  Future<void> bindToTrader(String traderId);

  /// Every trader with records on this phone that never reached the server,
  /// signed in or not. Empty when all of it is backed up.
  Future<List<UnsentRecords>> unsentOnPhone();

  Stream<List<Product>> watchProducts();

  Future<void> addProduct({
    required String name,
    required String unit,
    required int stock,
    required int buyPrice,
    required int sellPrice,
  });

  /// Edits a product's details. Historical sales are untouched — their
  /// unitPrice/unitCost snapshots were frozen at sale time — but product
  /// names resolve at read time, so a rename relabels history everywhere.
  ///
  /// A null price is left as it is. Pass one only when the trader changed
  /// it, so saving a new name can't put back a price that has since been
  /// changed on another phone.
  ///
  /// Known behavior: edits sync as plain updates with no versioning, so if
  /// two devices edit the same product offline, whichever syncs last wins.
  Future<void> updateProduct({
    required String id,
    required String name,
    required String unit,
    required int? buyPrice,
    required int? sellPrice,
    required int lowStockThreshold,
  });

  /// Soft-deletes a product (Backend Plan §3: the `deleted` flag syncs like
  /// any other update). Past sales referencing it stay intact in reports.
  Future<void> deleteProduct(String id);

  /// Puts [quantity] more of a product into stock — a restock — and returns
  /// the product's stock afterwards.
  ///
  /// Recorded as an event (a stock adjustment), never as a new total, so it
  /// merges with sales made on other devices; the product's stock is then
  /// re-derived from its events. Not a sale and not an expense: Reports do
  /// not change.
  ///
  /// Whole numbers in, but a decimal out: half sales can leave 1.5 on the
  /// shelf, and adding 12 to that makes 13.5.
  ///
  /// Throws [ArgumentError] unless [quantity] is at least 1, and
  /// [StateError] for a product that is unknown or deleted.
  Future<double> addStock(String productId, int quantity);

  Stream<SalesStats> watchTodayStats();

  /// Rolling last-7-days window.
  Stream<SalesStats> watchWeekStats();

  /// Records a sale: inserts the sale, decrements the product's stock, and
  /// opens a credit record when [method] is [PaymentMethod.credit].
  ///
  /// [unitPrice] overrides the product's normal sell price for this sale
  /// (a custom price or discount). When it differs from the normal price,
  /// the normal price is kept as the sale's listPrice so history can show
  /// the discount. Profit still uses the product's buyPrice snapshot.
  ///
  /// On a credit sale, [paidNow] is what the customer pays straight away; only
  /// the rest becomes the credit. [LessThanPaid] is thrown when it is more
  /// than the total. [paidNowMethod] is how it was paid. [customerPhone] is
  /// kept on the credit. All three are ignored for other methods.
  ///
  /// Throws [NotEnoughStock] when [qty] is more than is left at that moment.
  ///
  /// Every sale is printed on a numbered receipt, saved in the same
  /// transaction. Returns that receipt's id, for [receipt].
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
  });

  /// Takes [quantity] of a product out of stock for [reason], as a stock
  /// event of its own. Throws [NotEnoughStock] when there is less than that.
  Future<void> reduceStock({
    required String productId,
    required double quantity,
    required StockReduction reason,
  });

  /// The sale with [saleId], or null when it is unknown or deleted.
  Future<Sale?> sale(String saleId);

  /// Corrects a sale that was recorded wrongly. Stock, the credit, the
  /// receipt and every report follow; the cost and time of sale stay as they
  /// were. [customerName], [customerPhone], [paidNow] and [paidNowMethod]
  /// replace what is saved when given; an empty [customerPhone] removes it.
  ///
  /// Payments on the credit are kept, also while the sale is switched to
  /// another method, when they stop counting because the whole sale is paid.
  ///
  /// Throws [NotEnoughStock] when a larger [qty] needs more than is left,
  /// [LessThanPaid] when a credit sale would come to less than was already
  /// paid on it, and [StateError] when the sale is unknown or deleted.
  ///
  /// Known behavior: like product edits, if two devices edit the same sale
  /// offline, whichever syncs last wins.
  Future<void> updateSale({
    required String saleId,
    required double qty,
    required int unitPrice,
    required PaymentMethod method,
    int? paidNow,
    PaymentMethod? paidNowMethod,
    String? customerName,
    String? customerPhone,
  });

  /// Soft-deletes a sale: its stock comes back, and it leaves every total,
  /// report and the credits list. A sale already deleted is left alone.
  Future<void> deleteSale(String saleId);

  /// The latest [limit] stock movements, newest first, for one product or
  /// for all of them. Deleted products are included.
  Stream<List<StockEvent>> watchStockHistory({
    String? productId,
    required int limit,
  });

  /// The latest [limit] credit payments and expenses recorded, newest first.
  /// Each says which phone it was recorded on.
  Stream<List<MoneyEvent>> watchMoneyHistory({required int limit});

  /// Stock and money together: the latest [limit] of both, newest first.
  Stream<List<HistoryEvent>> watchHistory({required int limit});

  /// What this phone calls itself in the history. Until it is named, "Phone"
  /// and the code its receipt numbers start with.
  Future<String> phoneName();

  /// Names this phone. Entries already logged keep the name they had.
  Future<void> savePhoneName(String name);

  /// The hash of the manager PIN, or null when none is set.
  Stream<String?> watchManagerPinHash();

  /// Whether this phone has ever asked the server for the manager PIN. Until
  /// it has, no PIN here may only mean it has not arrived: a new phone still
  /// restoring, or one just updated to the first version with a PIN.
  Future<bool> managerPinKnown();

  /// Keeps on this phone the PIN hash the server has just accepted, or null
  /// for none. Never sent from here: [SyncEngine.replaceManagerPin] is what
  /// changes the PIN, so a phone that missed a change can't undo it later.
  Future<void> saveManagerPinHash(String? hash);

  /// Wrong PIN entries on this phone. Kept across restarts, so closing the
  /// app is not a way around the wait.
  Future<PinAttempts> pinAttempts();

  Future<void> savePinAttempts(PinAttempts attempts);

  /// The receipt with [receiptId], or null when this device has no such
  /// receipt (or no sale on it yet).
  Future<Receipt?> receipt(String receiptId);

  /// The receipt [saleId] is printed on. A sale from before receipts existed
  /// gets a one-line receipt numbered from its own id. Null when the sale is
  /// unknown.
  Future<Receipt?> receiptForSale(String saleId);

  /// The business printed on receipts, or null before it has been set up.
  Stream<BusinessProfile?> watchBusinessProfile();

  /// Saves the business name, phone and logo. [logo] null removes it. The
  /// name and phone sync to the trader's other phones; the logo stays here.
  Future<void> saveBusinessProfile({
    required String name,
    String? phone,
    Uint8List? logo,
  });

  /// Newest first.
  Stream<List<Expense>> watchExpenses();

  Future<void> addExpense({
    required String description,
    required int amount,
    required ExpenseCategory category,
    required DateTime spentOn,
  });

  /// Soft-deletes an expense; the deletion syncs like any other update
  /// and the amount leaves every total and report.
  Future<void> deleteExpense(String id);

  /// How many baskets have some of their products here and the rest still to
  /// arrive from another phone. Until it is zero, totals can be too low.
  Stream<int> watchArriving();

  /// Every credit, paid or not, newest sale first, with its payments. A sale
  /// that was deleted or is no longer on credit has none. A basket has one for
  /// everything on it.
  Stream<List<Credit>> watchCredits();

  /// The credits still owed, newest sale first.
  Stream<List<Credit>> watchOwedCredits();

  /// Records a payment on one customer's credits, made now on this phone. The
  /// oldest is paid off first, then the next; each part is a payment of its
  /// own, logged in the history. A credit is paid once nothing is left.
  ///
  /// Throws [ArgumentError] unless [amount] is at least 1, [PaymentTooLarge]
  /// when it is more than is still owed on them together, and [StateError] for
  /// an unknown credit. Nothing is saved then.
  Future<void> recordPayment(
    List<String> saleIds,
    int amount, {
    PaymentMethod method = PaymentMethod.cash,
  });

  /// Corrects the amount of a payment and, when given, its [method]. The time
  /// and phone stay as they were; the change is logged. Whatever is the same as on [payment] is left as it
  /// is now, in case it was corrected on another phone since. Throws like
  /// [recordPayment].
  Future<void> editPayment(
    CreditPayment payment,
    int amount, {
    PaymentMethod? method,
  });

  /// Takes a payment off its credit, which is owed again; logged. One already
  /// deleted is left alone.
  Future<void> deletePayment(CreditPayment payment);

  Stream<ReportData> watchReport(ReportPeriod period);

  /// Today's sales grouped per product for the Reports history section.
  /// Implemented reactively by both stores so device and web behave
  /// identically.
  Stream<TodayHistory> watchTodayHistory();

  /// Everything the day page shows for the day in Lagos that [day] falls on.
  Stream<DayHistory> watchDay(DateTime day);

  /// One-shot snapshot of the day page and the lists behind it, for the day
  /// report PDF. Read-only.
  Future<DayReport> dayReport(DateTime day);

  /// Totals of every day that had a sale or a credit payment, by the moment
  /// the day starts in Lagos (see [startOfToday]).
  Stream<Map<DateTime, DayTotals>> watchDayTotals();

  /// One-shot snapshot of everything a PDF/CSV export needs for [period].
  /// Read-only; matches what the Reports screen shows for the same period.
  Future<ExportBundle> exportBundle(ReportPeriod period);
}

/// Checks a payment of [amount] on a credit that can take [most] more.
void checkPayment(int amount, int most) {
  if (amount < 1) {
    throw ArgumentError.value(amount, 'amount', 'must be 1 or more');
  }
  if (amount > most) throw PaymentTooLarge(most);
}

/// The most [payment] could be changed to: what the other payments on
/// [credit] leave of it.
int mostForPayment(Credit credit, CreditPayment payment) {
  final others = credit.paid - payment.amount;
  return others >= credit.amount ? 0 : credit.amount - others;
}

/// What goes on credit when [paidNow] of a sale's [total] is paid up front.
int creditAmount({required int total, required int paidNow}) {
  if (paidNow < 0) {
    throw ArgumentError.value(paidNow, 'paidNow', 'must not be negative');
  }
  if (paidNow > total) throw LessThanPaid(paidNow);
  return total - paidNow;
}

/// Refuses an edit that would cut the credit behind [before] to [amount] when
/// more than that was already [paid] on it. An edit that doesn't cut it goes
/// through, so a credit two phones overpaid can still have its name corrected.
void checkCreditCut(
  Sale before, {
  required int amount,
  required int paidNow,
  required int paid,
}) {
  final was = before.method == PaymentMethod.credit
      ? before.total - before.paidNow
      : before.total;
  if (paid > amount && amount < was) throw LessThanPaid(paidNow + paid);
}

/// The status to store for [credit], for older builds that can't read its
/// payments. Goes by the payments that have a row, not by an older build's
/// "Mark as Paid".
CreditStatus storedStatus(Credit credit) =>
    credit.isCovered ? CreditStatus.paid : CreditStatus.owed;

DateTime? periodStart(ReportPeriod period, DateTime now) => switch (period) {
  ReportPeriod.week => now.subtract(const Duration(days: 7)),
  ReportPeriod.month => now.subtract(const Duration(days: 30)),
  ReportPeriod.all => null,
};

/// Merges events into one history: newest first, at most [limit].
List<T> latestEvents<T extends HistoryEvent>(Iterable<T> events, int limit) {
  final sorted = events.toList()
    ..sort((a, b) {
      final byTime = b.at.compareTo(a.at);
      return byTime != 0 ? byTime : b.id.compareTo(a.id);
    });
  return sorted.take(limit).toList();
}

/// What the log calls an expense. An expense dated to another day says so,
/// because backdating is worth a manager's notice.
String expenseLogTitle(Expense expense, DateTime now) =>
    startOfToday(expense.spentOn) == startOfToday(now)
    ? expense.description
    : '${expense.description} (for ${formatDayMonthYear(expense.spentOn)})';

/// What the log calls a payment that was corrected.
String paymentEditTitle(
  Credit credit,
  CreditPayment before,
  PaymentMethod method,
) {
  final was = method == before.method
      ? ''
      : ' ${paymentMethodLabel(before.method)}';
  final now = was.isEmpty ? '' : ', now ${paymentMethodLabel(method)}';
  return '${credit.customerName} '
      '(was ${formatNaira(before.amount)}$was$now)';
}

/// The rows a sale contributes to stock history: the sale, and once deleted,
/// the stock coming back. Together a history's deltas still add up to the
/// stock on hand.
List<StockEvent> stockEventsOfSale(
  Sale sale, {
  required String unit,
  required DateTime? changedAt,
  required bool deleted,
}) => [
  StockEvent(
    id: sale.id,
    kind: StockEventKind.sale,
    productId: sale.productId,
    productName: sale.productName,
    unit: unit,
    delta: -sale.qty,
    at: sale.soldAt,
    saleId: deleted ? null : sale.id,
    editedAt: deleted ? null : changedAt,
    saleTotal: deleted ? null : sale.total,
    customerName: _nameOrNull(sale.customerName),
  ),
  if (deleted)
    StockEvent(
      id: '${sale.id}:deleted',
      kind: StockEventKind.saleDeleted,
      productId: sale.productId,
      productName: sale.productName,
      unit: unit,
      delta: sale.qty,
      at: changedAt ?? sale.soldAt,
      saleTotal: sale.total,
      customerName: _nameOrNull(sale.customerName),
    ),
];

String? _nameOrNull(String? name) =>
    name == null || name.trim().isEmpty ? null : name.trim();

/// The history row for a stock adjustment stored with [reason].
StockEvent stockEventOfAdjustment({
  required String id,
  required String productId,
  required String productName,
  required String unit,
  required double delta,
  required String reason,
  required DateTime at,
}) => StockEvent(
  id: id,
  kind: reason == 'opening'
      ? StockEventKind.opening
      : delta < 0
      ? StockEventKind.reduced
      : StockEventKind.added,
  productId: productId,
  productName: productName,
  unit: unit,
  delta: delta,
  at: at,
  reduction: StockReduction.values.asNameMap()[reason],
);

/// Shared aggregation used by both store implementations, so reports behave
/// identically on every platform.
///
/// Credit sales whose credit has been collected count as cash — collecting
/// a credit "moves the amount from credit to cash" (handoff §4).
/// Shared export assembly — one implementation so DriftStore and
/// MemoryStore can't drift apart. Filters with the same strict `isAfter`
/// window as `watchReport`, so the export always matches the screen.
ExportBundle buildExportBundle({
  required ReportPeriod period,
  required List<Sale> sales,
  required List<Expense> expenses,
  required List<Credit> credits,
  int arriving = 0,
  required DateTime now,
}) {
  final since = periodStart(period, now);
  final periodSales =
      (since == null
            ? List.of(sales)
            : sales.where((s) => s.soldAt.isAfter(since)).toList())
        ..sort((a, b) => b.soldAt.compareTo(a.soldAt));
  final periodExpenses =
      (since == null
            ? List.of(expenses)
            : expenses.where((e) => e.spentOn.isAfter(since)).toList())
        ..sort((a, b) => b.spentOn.compareTo(a.spentOn));

  return ExportBundle(
    period: period,
    generatedAt: now,
    sales: periodSales,
    expenses: periodExpenses,
    owed: owedBySale(periodSales, credits),
    unpaid: unpaidSales(credits),
    arriving: arriving,
    creditPayments: creditPaymentsAfter(credits, since),
    report: buildReport(
      sales: periodSales,
      expenses: periodExpenses,
      credits: credits,
      since: since,
    ),
  );
}

/// Shared "Sales History for Today" aggregation — one implementation so
/// DriftStore and MemoryStore can't drift apart.
///
/// [sales] may span any range; only rows on or after `startOfToday(now)`
/// count. Groups are keyed by product **id** (names aren't unique) and use
/// the sale's resolved product name (an unfiltered lookup, so soft-deleted
/// products still show correctly), ordered by revenue descending; entries
/// are newest first.
/// Profit sums skip sales without a recorded cost instead of dropping them.
TodayHistory buildTodayHistory({
  required List<Sale> sales,
  required List<Credit> credits,
  required DateTime now,
}) {
  final since = startOfToday(now);
  return _salesHistory(
    sales: sales.where((s) => !s.soldAt.isBefore(since)),
    credits: credits,
    payments: creditPaymentsAfter(credits, _justBefore(since)),
  );
}

/// "After" this includes [start] itself: a payment at midnight exactly belongs
/// to the day that starts then.
DateTime _justBefore(DateTime start) =>
    start.subtract(const Duration(microseconds: 1));

/// Shared day page aggregation, like [buildTodayHistory]. [sales] and
/// [expenses] may span any range; [credits] are all of them, since a payment
/// that day can be for an older sale.
DayHistory buildDayHistory({
  required DateTime day,
  required List<Sale> sales,
  required List<Expense> expenses,
  required List<Credit> credits,
}) {
  final start = startOfToday(day);
  final end = startOfNextDay(day);
  bool within(DateTime at) => !at.isBefore(start) && at.isBefore(end);
  final daySales = sales.where((s) => within(s.soldAt)).toList();
  return DayHistory(
    day: start,
    sales: _salesHistory(
      sales: daySales,
      credits: credits,
      payments: creditPaymentsAfter(credits, _justBefore(start), before: end),
    ),
    report: buildReport(
      since: _justBefore(start),
      before: end,
      sales: daySales,
      expenses: expenses.where((e) => within(e.spentOn)).toList(),
      credits: credits,
    ),
    soldOnCredit: _onOneReceipt(
      daySales.where((s) => s.method == PaymentMethod.credit),
    ).fold(0, (sum, products) => sum + _putOnCredit(products)),
  );
}

/// [sales] by receipt, in the order they came.
Iterable<List<Sale>> _onOneReceipt(Iterable<Sale> sales) {
  final groups = <String, List<Sale>>{};
  for (final sale in sales) {
    groups
        .putIfAbsent(
          saleKey(saleId: sale.id, receiptId: sale.receiptId),
          () => [],
        )
        .add(sale);
  }
  return groups.values;
}

/// What [products], sold on one receipt, put on credit. Never negative: what is
/// left of a basket can cost less than was paid for the whole of it.
int _putOnCredit(List<Sale> products) {
  final amount = products.fold(0, (sum, s) => sum + s.total - s.paidNow);
  return amount < 0 ? 0 : amount;
}

/// Shared day report assembly. The arguments may span any range, like those of
/// [buildDayHistory], which works out every total.
DayReport buildDayReport({
  required DateTime day,
  required DateTime now,
  required BusinessProfile? business,
  required bool backedUp,
  int arriving = 0,
  required List<Sale> sales,
  required List<Expense> expenses,
  required List<Credit> credits,
  required List<StockEvent> stockChanges,
  required List<DeletedSale> deletedSales,
}) {
  final start = startOfToday(day);
  final end = startOfNextDay(day);
  bool within(DateTime? at) =>
      at != null && !at.isBefore(start) && at.isBefore(end);
  final customers = {
    for (final credit in credits)
      for (final id in credit.saleIds) id: credit.customerName,
  };
  final creditSales = sales
      .where((s) => s.method == PaymentMethod.credit && within(s.soldAt))
      .toList();
  final owed = owedBySale(creditSales, credits);
  return DayReport(
    history: buildDayHistory(
      day: day,
      sales: sales,
      expenses: expenses,
      credits: credits,
    ),
    createdAt: now,
    business: business,
    backedUp: backedUp,
    arriving: arriving,
    expenses: expenses.where((e) => within(e.spentOn)).toList()
      ..sort((a, b) => a.spentOn.compareTo(b.spentOn)),
    creditSales:
        [
          for (final products in _onOneReceipt(creditSales))
            (
              products: products,
              customer:
                  customers[products.first.id] ??
                  products.first.customerName ??
                  'No name',
              onCredit: _putOnCredit(products),
              owed: products.fold(0, (sum, s) => sum + owed[s.id]!),
            ),
        ]..sort(
          (a, b) => a.products.first.soldAt.compareTo(b.products.first.soldAt),
        ),
    creditPayments: creditPaymentsAfter(
      credits,
      _justBefore(start),
      before: end,
    ).reversed.toList(),
    stockChanges: stockChanges.where((e) => within(e.at)).toList()
      ..sort((a, b) => a.at.compareTo(b.at)),
    deletedSales:
        deletedSales
            .where((d) => within(d.sale.soldAt) || within(d.deletedAt))
            .toList()
          ..sort((a, b) => a.sale.soldAt.compareTo(b.sale.soldAt)),
  );
}

/// Shared totals per day. A payment counts on the day it was made, whenever
/// the sale was.
Map<DateTime, DayTotals> buildDayTotals({
  required Iterable<DaySale> sales,
  required List<Credit> credits,
}) {
  final days = <DateTime, DayTotals>{};
  DayTotals on(DateTime at) =>
      days.putIfAbsent(startOfToday(at), DayTotals.new);

  for (final sale in sales) {
    final day = on(sale.soldAt);
    day._sales += sale.total;
    day._saleKeys.add(sale.key);
    final profit = sale.profit;
    if (profit == null) {
      day._missingCostCount++;
    } else {
      day._profit = (day._profit ?? 0) + profit;
    }
  }
  for (final credit in credits) {
    for (final payment in credit.payments) {
      on(payment.paidAt)._paidBack += payment.amount;
    }
  }
  return days;
}

/// [sales] and [payments] are the day's; [credits] are all of them.
TodayHistory _salesHistory({
  required Iterable<Sale> sales,
  required List<Credit> credits,
  required List<CreditPaymentEntry> payments,
}) {
  final owed = owedBySale(sales, credits);
  final unpaid = unpaidSales(credits);
  final sorted = sales.toList()..sort((a, b) => b.soldAt.compareTo(a.soldAt));

  final byProduct = <String, List<Sale>>{};
  for (final sale in sorted) {
    byProduct.putIfAbsent(sale.productId, () => []).add(sale);
  }

  int? sumProfit(Iterable<Sale> group) {
    int? sum;
    for (final sale in group) {
      final profit = sale.profit;
      if (profit != null) sum = (sum ?? 0) + profit;
    }
    return sum;
  }

  final groups = [
    for (final MapEntry(key: productId, value: group) in byProduct.entries)
      ProductSalesGroup(
        productId: productId,
        productName: group.first.productName,
        qty: roundQty(group.fold(0.0, (sum, s) => sum + s.qty)),
        revenue: group.fold(0, (sum, s) => sum + s.total),
        profit: sumProfit(group),
        missingCostCount: group.where((s) => s.unitCost == null).length,
        entries: [
          for (final sale in group)
            SaleHistoryEntry(
              saleId: sale.id,
              qty: sale.qty,
              unitPrice: sale.unitPrice,
              listPrice: sale.discounted ? sale.listPrice : null,
              profit: sale.profit,
              soldAt: sale.soldAt,
              method: sale.paidBy.keys.firstOrNull ?? sale.method,
              secondMethod: sale.paidBy.keys.skip(1).firstOrNull,
              owed: owed[sale.id] ?? 0,
              basketOwed: unpaid.contains(sale.id),
            ),
        ],
      ),
  ]..sort((a, b) => b.revenue.compareTo(a.revenue));

  return TodayHistory(
    revenue: sorted.fold(0, (sum, s) => sum + s.total),
    profit: sumProfit(sorted),
    missingCostCount: countOfSales(sorted.where((s) => s.unitCost == null)),
    groups: groups,
    creditPayments: payments.length,
    creditPaid: _byMethod(
      payments.map((p) => (p.payment.method, p.payment.amount)),
    ),
  );
}

Map<PaymentMethod, int> _byMethod(Iterable<(PaymentMethod, int)> amounts) {
  final sums = <PaymentMethod, int>{};
  for (final (method, amount) in amounts) {
    sums[method] = (sums[method] ?? 0) + amount;
  }
  return sums;
}

/// Goes on anything shared while [baskets] sales are only partly here.
String arrivingNote(int baskets) =>
    '${countNoun(baskets, 'sale')} still arriving from another phone. '
    'These totals may be too low.';

/// "₦20,000 cash", "₦9,000 transfer".
List<String> describeByMethod(Map<PaymentMethod, int> sums) => [
  for (final method in PaymentMethod.values)
    if (sums[method] case final amount?)
      '${formatNaira(amount)} '
          '${method == PaymentMethod.pos ? 'POS' : method.name}',
];

/// Refuses "on credit" as a way of paying a credit off.
void checkPaidBy(PaymentMethod method) {
  if (method == PaymentMethod.credit) {
    throw ArgumentError.value(
      method,
      'method',
      'must be cash, transfer or POS',
    );
  }
}

/// A payment with the credit it was for.
typedef CreditPaymentEntry = ({Credit credit, CreditPayment payment});

/// Payments made after [since], or all of them, newest first. With [before],
/// only those made before it.
List<CreditPaymentEntry> creditPaymentsAfter(
  List<Credit> credits,
  DateTime? since, {
  DateTime? before,
}) => [
  for (final credit in credits)
    for (final payment in credit.payments)
      if ((since == null || payment.paidAt.isAfter(since)) &&
          (before == null || payment.paidAt.isBefore(before)))
        (credit: credit, payment: payment),
]..sort((a, b) => comparePayments(b.payment, a.payment));

/// [sales] and [expenses] are the period's; [credits] are all of them, since a
/// payment after [since], and before [before] when given, can be for an older
/// sale.
ReportData buildReport({
  required DateTime? since,
  DateTime? before,
  required List<Sale> sales,
  required List<Expense> expenses,
  required List<Credit> credits,
}) {
  final salesTotal = sales.fold(0, (sum, s) => sum + s.total);

  var costedSalesTotal = 0;
  var goodsCost = 0;
  final missingCost = <Sale>[];
  for (final sale in sales) {
    final profit = sale.profit;
    if (profit == null) {
      missingCost.add(sale);
      continue;
    }
    costedSalesTotal += sale.total;
    // Taken from the sale's own profit rather than worked out again, so half
    // quantities round the same way here as in the sales history.
    goodsCost += sale.total - profit;
  }

  final byMethod = {for (final m in PaymentMethod.values) m: 0};
  void add(PaymentMethod method, int amount) =>
      byMethod[method] = byMethod[method]! + amount;
  final owed = owedBySale(sales, credits);
  final fromCredit = _byMethod([
    for (final (credit: _, :payment) in creditPaymentsAfter(
      credits,
      since,
      before: before,
    ))
      (payment.method, payment.amount),
    for (final sale in sales)
      if (sale.method == PaymentMethod.credit && sale.paidNow > 0)
        for (final MapEntry(:key, :value) in sale.paidNowBy.entries)
          (key, value),
  ]);
  for (final sale in sales) {
    add(PaymentMethod.credit, owed[sale.id] ?? 0);
    sale.paidBy.forEach(add);
  }
  fromCredit.forEach(add);

  final revenueByProduct = <String, int>{};
  for (final sale in sales) {
    revenueByProduct[sale.productName] =
        (revenueByProduct[sale.productName] ?? 0) + sale.total;
  }
  final ranked = revenueByProduct.entries.toList()
    ..sort((a, b) => b.value.compareTo(a.value));
  final topProducts = [
    for (final entry in ranked.take(2))
      TopProduct(
        name: entry.key,
        share: salesTotal == 0 ? 0 : entry.value / salesTotal,
      ),
  ];

  return ReportData(
    salesTotal: salesTotal,
    salesCount: countOfSales(sales),
    expensesTotal: expenses.fold(0, (sum, e) => sum + e.amount),
    expensesCount: expenses.length,
    stockExpensesTotal: expenses
        .where((e) => e.category == ExpenseCategory.stock)
        .fold(0, (sum, e) => sum + e.amount),
    costedSalesTotal: costedSalesTotal,
    goodsCost: goodsCost,
    missingCostCount: countOfSales(missingCost),
    costKnown: sales.isEmpty || missingCost.length < sales.length,
    topProducts: topProducts,
    paymentBuckets: [
      for (final method in PaymentMethod.values)
        PaymentBucket(method: method, amount: byMethod[method]!),
    ],
    fromCredit: fromCredit,
  );
}
