import 'models.dart';

enum ReportPeriod { week, month, all }

/// Everything a report export (PDF/CSV) needs for one period: raw rows plus
/// the aggregates the Reports screen shows. Read-only — building an export
/// never writes to the store or the outbox.
class ExportBundle {
  const ExportBundle({
    required this.period,
    required this.generatedAt,
    required this.sales,
    required this.expenses,
    required this.paidCreditSaleIds,
    required this.report,
  });

  final ReportPeriod period;
  final DateTime generatedAt;

  /// Newest first, names resolved (soft-deleted products included).
  final List<Sale> sales;

  /// Newest first, soft-deleted expenses excluded.
  final List<Expense> expenses;

  final Set<String> paidCreditSaleIds;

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
  int get missingCostCount => sales.where((s) => s.unitCost == null).length;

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
    required this.topProducts,
    required this.paymentBuckets,
  });

  final int salesTotal;
  final int salesCount;
  final int expensesTotal;
  final int expensesCount;
  final List<TopProduct> topProducts;
  final List<PaymentBucket> paymentBuckets;

  int get profit => salesTotal - expensesTotal;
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
  Future<void> bindToTrader(String traderId);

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
  /// Known behavior: edits sync as plain updates with no versioning, so if
  /// two devices edit the same product offline, whichever syncs last wins.
  Future<void> updateProduct({
    required String id,
    required String name,
    required String unit,
    required int buyPrice,
    required int sellPrice,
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
  /// re-derived from its events. Not a sale and not an expense: History and
  /// Reports do not change.
  ///
  /// Throws [ArgumentError] unless [quantity] is at least 1, and
  /// [StateError] for a product that is unknown or deleted.
  Future<int> addStock(String productId, int quantity);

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
  Future<void> recordSale({
    required String productId,
    required int qty,
    required PaymentMethod method,
    required Fulfilment fulfilment,
    int? unitPrice,
    String? customerName,
    String? location,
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

  /// Open credits, newest sale first.
  Stream<List<Credit>> watchOwedCredits();

  /// Collects a credit. The owed amount then counts as cash in reports.
  Future<void> markCreditPaid(String saleId);

  Stream<ReportData> watchReport(ReportPeriod period);

  /// Today's sales grouped per product for the Reports history section.
  /// Implemented reactively by both stores so device and web behave
  /// identically.
  Stream<TodayHistory> watchTodayHistory();

  /// One-shot snapshot of everything a PDF/CSV export needs for [period].
  /// Read-only; matches what the Reports screen shows for the same period.
  Future<ExportBundle> exportBundle(ReportPeriod period);

  /// Sales and expenses interleaved newest first — the first [limit] of
  /// them under [filter] — with whole-day In/Out totals for every day those
  /// rows fall on.
  ///
  /// Re-emits whenever anything it reads changes. The History screen raises
  /// [limit] as the trader scrolls, so only what has been scrolled to is ever
  /// read.
  Stream<HistoryPage> watchHistory(HistoryFilter filter, {required int limit});

  /// One slice of History for an export: up to [limit] rows under [filter]
  /// within [window], newest first, starting [after] a row already read.
  /// Each slice carries the totals of the days its rows fall on.
  ///
  /// [window] is passed in, not worked out from the filter, so every slice
  /// of one export covers the same dates.
  Future<HistoryPage> historySlice(
    HistoryFilter filter, {
    required HistoryWindow window,
    required int limit,
    HistoryCursor? after,
  });
}

/// Everything [filter] shows within [window], [chunkSize] rows at a time,
/// so a long range is never read in one go.
///
/// A day that spans two chunks arrives in both, with the same totals.
Stream<HistoryPage> historyChunks(
  DataStore store,
  HistoryFilter filter, {
  required HistoryWindow window,
  int chunkSize = 500,
}) async* {
  HistoryCursor? after;
  while (true) {
    final slice = await store.historySlice(
      filter,
      window: window,
      limit: chunkSize,
      after: after,
    );
    if (slice.items.isNotEmpty) yield slice;
    if (!slice.hasMore || slice.items.isEmpty) return;
    final next = HistoryCursor.after(slice.items.last);
    // A chunk that ends where the last one did would be asked for again and
    // again: an export that never finishes, and a spinner that never stops.
    // Fail instead, so the trader is told and can try again.
    if (after != null && next.at == after.at && next.id == after.id) {
      throw StateError(
        'History export stopped advancing at ${next.at} (${next.id})',
      );
    }
    after = next;
  }
}

/// Local midnight of the day [at] falls on.
DateTime localDay(DateTime at) => DateTime(at.year, at.month, at.day);

/// What [range] covers at [now].
///
/// This week and This month take their start from [periodStart] — Reports'
/// own function — and exclude it the way Reports does, so the two screens
/// cannot disagree about where a period begins.
HistoryWindow resolveHistoryRange(HistoryRange range, DateTime now) {
  final today = startOfToday(now);
  DateTime dayAfter(DateTime d) => DateTime(d.year, d.month, d.day + 1);
  return switch (range) {
    PresetRange(preset: HistoryPreset.today) => HistoryWindow(
      start: today,
      end: dayAfter(today),
    ),
    PresetRange(preset: HistoryPreset.yesterday) => HistoryWindow(
      start: DateTime(today.year, today.month, today.day - 1),
      end: today,
    ),
    PresetRange(preset: HistoryPreset.thisWeek) => HistoryWindow(
      start: periodStart(ReportPeriod.week, now),
      startInclusive: false,
    ),
    PresetRange(preset: HistoryPreset.thisMonth) => HistoryWindow(
      start: periodStart(ReportPeriod.month, now),
      startInclusive: false,
    ),
    PresetRange(preset: HistoryPreset.allTime) => const HistoryWindow(),
    CustomRange(:final first, :final last) => HistoryWindow(
      start: first,
      end: dayAfter(last),
    ),
  };
}

/// History order: newest first, ties broken by id so a page boundary never
/// shuffles rows between loads. Shared so both stores order identically.
///
/// A total order because ids are UUIDs, unique across sales and expenses
/// alike. Exports walk History by this order a chunk at a time, so two rows
/// sharing a time *and* an id would make the order ambiguous at a chunk
/// boundary.
int compareHistoryItems(HistoryItem a, HistoryItem b) {
  final byTime = b.at.compareTo(a.at);
  return byTime != 0 ? byTime : b.id.compareTo(a.id);
}

/// Whether a sale passes [method], bucketed the way [buildReport] buckets
/// payments: a collected credit is cash.
bool saleMatchesMethod(
  PaymentMethod saleMethod,
  PaymentMethod? method, {
  required bool creditCollected,
}) {
  if (method == null) return true;
  final bucket = saleMethod == PaymentMethod.credit && creditCollected
      ? PaymentMethod.cash
      : saleMethod;
  return bucket == method;
}

/// History for an in-memory ledger: the web preview and tests.
///
/// DriftStore does the same in SQL. Kept as a separate implementation on
/// purpose — the store parity tests run one scenario through both and
/// require identical pages, which is how the SQL is checked.
HistoryPage buildHistoryPage({
  required List<Sale> sales,
  required List<Expense> expenses,
  required Set<String> paidCreditSaleIds,
  required HistoryFilter filter,
  required int limit,
  Set<String> unsyncedIds = const {},
  DateTime? now,
  HistoryWindow? window,
  HistoryCursor? after,
}) {
  window ??= resolveHistoryRange(filter.range, now ?? DateTime.now());
  final matching = <HistoryItem>[
    if (filter.includesSales)
      for (final sale in sales)
        if (window.contains(sale.soldAt) &&
            saleMatchesMethod(
              sale.method,
              filter.method,
              creditCollected: paidCreditSaleIds.contains(sale.id),
            ))
          HistorySale(
            sale: sale,
            creditCollected:
                sale.method == PaymentMethod.credit &&
                paidCreditSaleIds.contains(sale.id),
            synced: !unsyncedIds.contains(sale.id),
          ),
    if (filter.includesExpenses)
      for (final expense in expenses)
        if (window.contains(expense.spentOn))
          HistoryExpense(
            expense: expense,
            synced: !unsyncedIds.contains(expense.id),
          ),
  ]..sort(compareHistoryItems);

  // Rows already read by an earlier chunk are skipped; their days' totals
  // still come from every matching row.
  final unread = after == null
      ? matching
      : matching.where((i) => _isAfter(after, i)).toList();
  final items = unread.take(limit).toList();
  final covered = {for (final item in items) localDay(item.at)};

  // Totals over every matching row on a covered day, not just the loaded
  // ones: a day split by the page boundary still shows its whole total.
  final moneyIn = <DateTime, int>{};
  final moneyOut = <DateTime, int>{};
  final creditOwed = <DateTime, int>{};
  for (final item in matching) {
    final day = localDay(item.at);
    if (!covered.contains(day)) continue;
    switch (item) {
      case HistorySale():
        moneyIn[day] = (moneyIn[day] ?? 0) + item.amount;
        if (item.sale.method == PaymentMethod.credit && !item.creditCollected) {
          creditOwed[day] = (creditOwed[day] ?? 0) + item.amount;
        }
      case HistoryExpense():
        moneyOut[day] = (moneyOut[day] ?? 0) + item.amount;
    }
  }

  return HistoryPage(
    items: items,
    days: [
      for (final day in covered.toList()..sort((a, b) => b.compareTo(a)))
        HistoryDay(
          day: day,
          moneyIn: moneyIn[day] ?? 0,
          moneyOut: moneyOut[day] ?? 0,
          creditOwed: creditOwed[day] ?? 0,
        ),
    ],
    hasMore: unread.length > items.length,
    window: window,
  );
}

/// Whether [item] comes after [cursor] in History's order.
bool _isAfter(HistoryCursor cursor, HistoryItem item) {
  final byTime = cursor.at.compareTo(item.at);
  return byTime != 0 ? byTime > 0 : cursor.id.compareTo(item.id) > 0;
}

DateTime startOfToday(DateTime now) => DateTime(now.year, now.month, now.day);

DateTime? periodStart(ReportPeriod period, DateTime now) => switch (period) {
  ReportPeriod.week => now.subtract(const Duration(days: 7)),
  ReportPeriod.month => now.subtract(const Duration(days: 30)),
  ReportPeriod.all => null,
};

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
  required Set<String> paidCreditSaleIds,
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
    paidCreditSaleIds: paidCreditSaleIds,
    report: buildReport(
      sales: periodSales,
      expenses: periodExpenses,
      paidCreditSaleIds: paidCreditSaleIds,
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
  required Set<String> paidCreditSaleIds,
  required DateTime now,
}) {
  final since = startOfToday(now);
  final today = sales.where((s) => !s.soldAt.isBefore(since)).toList()
    ..sort((a, b) => b.soldAt.compareTo(a.soldAt));

  final byProduct = <String, List<Sale>>{};
  for (final sale in today) {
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
        qty: group.fold(0, (sum, s) => sum + s.qty),
        revenue: group.fold(0, (sum, s) => sum + s.total),
        profit: sumProfit(group),
        missingCostCount: group.where((s) => s.unitCost == null).length,
        entries: [
          for (final sale in group)
            SaleHistoryEntry(
              qty: sale.qty,
              unitPrice: sale.unitPrice,
              listPrice: sale.discounted ? sale.listPrice : null,
              profit: sale.profit,
              soldAt: sale.soldAt,
              method: sale.method,
              collected:
                  sale.method == PaymentMethod.credit &&
                  paidCreditSaleIds.contains(sale.id),
            ),
        ],
      ),
  ]..sort((a, b) => b.revenue.compareTo(a.revenue));

  return TodayHistory(
    revenue: today.fold(0, (sum, s) => sum + s.total),
    profit: sumProfit(today),
    missingCostCount: today.where((s) => s.unitCost == null).length,
    groups: groups,
  );
}

ReportData buildReport({
  required List<Sale> sales,
  required List<Expense> expenses,
  required Set<String> paidCreditSaleIds,
}) {
  final salesTotal = sales.fold(0, (sum, s) => sum + s.total);

  final byMethod = {for (final m in PaymentMethod.values) m: 0};
  for (final sale in sales) {
    final bucket =
        sale.method == PaymentMethod.credit &&
            paidCreditSaleIds.contains(sale.id)
        ? PaymentMethod.cash
        : sale.method;
    byMethod[bucket] = byMethod[bucket]! + sale.total;
  }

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
    salesCount: sales.length,
    expensesTotal: expenses.fold(0, (sum, e) => sum + e.amount),
    expensesCount: expenses.length,
    topProducts: topProducts,
    paymentBuckets: [
      for (final method in PaymentMethod.values)
        PaymentBucket(method: method, amount: byMethod[method]!),
    ],
  );
}
