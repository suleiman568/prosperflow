/// Domain models per the handoff's data model (§5) and Backend Plan schema.
/// All money is integer Naira; all IDs are client-generated UUIDs so offline
/// writes sync safely (Backend Plan §3/§5).
library;

enum PaymentMethod { cash, transfer, pos, credit }

enum Fulfilment { walkIn, delivery }

enum ExpenseCategory { delivery, stock, rent, transport, other }

enum CreditStatus { owed, paid }

class Product {
  /// The low-stock alert a newly added product starts with.
  ///
  /// Set explicitly when a product is created — locally and in what is
  /// pushed — rather than by changing the column defaults (10, here, in
  /// SQLite and on the server). Those still describe rows written before
  /// this existed, and they are left exactly as stored.
  static const defaultLowStockAlert = 3;

  const Product({
    required this.id,
    required this.name,
    required this.unit,
    required this.stock,
    required this.buyPrice,
    required this.sellPrice,
    this.lowStockThreshold = 10,
  });

  final String id;
  final String name;
  final String unit;
  final int stock;
  final int buyPrice;
  final int sellPrice;
  final int lowStockThreshold;

  bool get isLow => stock <= lowStockThreshold;

  /// "Vegetable Oil — 3 bottles left" (parenthetical size stripped).
  ///
  /// At exactly one the unit is dropped ("— 1 left") rather than printed as
  /// "1 bottles left": [unit] is trader-entered free text, so there's no safe
  /// way to singularize it (naive s-stripping turns "glass" into "glas").
  String get lowStockLine {
    final product = name.replaceAll(RegExp(r'\s*\(.*\)'), '');
    return '$product — ${stock == 1 ? '1' : '$stock $unit'} left';
  }
}

class Sale {
  const Sale({
    required this.id,
    required this.productId,
    required this.productName,
    required this.qty,
    required this.unitPrice,
    this.unitCost,
    this.listPrice,
    required this.total,
    required this.method,
    required this.fulfilment,
    this.customerName,
    this.location,
    required this.soldAt,
  });

  final String id;
  final String productId;
  final String productName;
  final int qty;
  final int unitPrice;

  /// The product's buy price at the moment of sale. Null on sales recorded
  /// before costs were snapshotted — profit is unknowable for those.
  final int? unitCost;

  /// The product's normal sell price when this sale was discounted;
  /// null when the sale went for the normal price.
  final int? listPrice;

  final int total;
  final PaymentMethod method;
  final Fulfilment fulfilment;
  final String? customerName;
  final String? location;
  final DateTime soldAt;

  /// (sell − cost) × qty, or null when the cost wasn't recorded.
  int? get profit {
    final cost = unitCost;
    return cost == null ? null : (unitPrice - cost) * qty;
  }

  /// True when this sale went for less than the product's normal price.
  bool get discounted => listPrice != null && listPrice != unitPrice;
}

class Expense {
  const Expense({
    required this.id,
    required this.description,
    required this.amount,
    required this.category,
    required this.spentOn,
  });

  final String id;
  final String description;
  final int amount;
  final ExpenseCategory category;
  final DateTime spentOn;
}

class Credit {
  const Credit({
    required this.saleId,
    required this.customerName,
    required this.amount,
    required this.product,
    required this.status,
    required this.soldAt,
    this.paidAt,
  });

  final String saleId;
  final String customerName;
  final int amount;

  /// Display line, e.g. "Palm Oil (25L) × 2".
  final String product;

  final CreditStatus status;
  final DateTime soldAt;
  final DateTime? paidAt;
}

/// Aggregates for the Dashboard stat cards.
class SalesStats {
  const SalesStats({required this.total, required this.count});

  final int total;
  final int count;
}

/// One row of the Reports payment breakdown.
class PaymentBucket {
  const PaymentBucket({required this.method, required this.amount});

  final PaymentMethod method;
  final int amount;
}

/// One sale inside the Sales History detail expansion.
class SaleHistoryEntry {
  const SaleHistoryEntry({
    required this.qty,
    required this.unitPrice,
    this.listPrice,
    required this.profit,
    required this.soldAt,
    required this.method,
    required this.collected,
  });

  final int qty;
  final int unitPrice;

  /// Normal price when the sale was discounted; null otherwise.
  final int? listPrice;

  /// True when [listPrice] is set and differs from [unitPrice].
  bool get discounted => listPrice != null && listPrice != unitPrice;

  /// Null when the sale predates cost snapshotting — rendered as "—".
  final int? profit;

  final DateTime soldAt;
  final PaymentMethod method;

  /// True when this was a credit sale whose credit has been collected
  /// ("Credit → Collected"); always false for non-credit sales.
  final bool collected;
}

/// One product's sales for the day, expandable into [entries].
class ProductSalesGroup {
  const ProductSalesGroup({
    required this.productId,
    required this.productName,
    required this.qty,
    required this.revenue,
    required this.profit,
    required this.missingCostCount,
    required this.entries,
  });

  final String productId;
  final String productName;
  final int qty;
  final int revenue;

  /// Sum of profits over sales that have a cost; null when none do.
  final int? profit;

  /// Sales in this group with no recorded cost (legacy rows). When
  /// 0 < missingCostCount < entries.length the profit shown is partial.
  final int missingCostCount;

  /// Newest first.
  final List<SaleHistoryEntry> entries;

  bool get profitIsPartial => profit != null && missingCostCount > 0;
}

/// The "Sales History for Today" payload: day totals + per-product groups.
class TodayHistory {
  const TodayHistory({
    required this.revenue,
    required this.profit,
    required this.missingCostCount,
    required this.groups,
  });

  final int revenue;

  /// Sum of profits over today's costed sales; null when no sale has one.
  final int? profit;

  /// Today's sales with no recorded cost (excluded from [profit]).
  final int missingCostCount;

  /// Ordered by revenue, highest first.
  final List<ProductSalesGroup> groups;

  bool get isEmpty => groups.isEmpty;
}

/// One row of the Reports top-products section.
class TopProduct {
  const TopProduct({required this.name, required this.share});

  final String name;

  /// Fraction of period sales revenue, 0..1.
  final double share;
}

/// Which rows the History screen shows.
enum HistoryType { all, sales, expenses }

/// The quick date choices on History.
///
/// This week and This month are Reports' own periods — the last 7 and 30
/// days counted back from now, not calendar weeks — so History and Reports
/// give the same figure for the same choice. Their oldest day is partial.
enum HistoryPreset { today, yesterday, thisWeek, thisMonth, allTime }

/// The dates History shows. Kept as a choice rather than fixed dates, so a
/// rolling choice is worked out afresh each time the list loads, exactly as
/// Reports works out its periods.
sealed class HistoryRange {
  const HistoryRange();

  static const allTime = PresetRange(HistoryPreset.allTime);
}

final class PresetRange extends HistoryRange {
  const PresetRange(this.preset);

  final HistoryPreset preset;

  @override
  bool operator ==(Object other) =>
      other is PresetRange && other.preset == preset;

  @override
  int get hashCode => preset.hashCode;

  @override
  String toString() => 'PresetRange(${preset.name})';
}

/// Whole days, [first] to [last] inclusive.
final class CustomRange extends HistoryRange {
  CustomRange(DateTime first, DateTime last)
    : first = DateTime(first.year, first.month, first.day),
      last = DateTime(last.year, last.month, last.day);

  final DateTime first;
  final DateTime last;

  @override
  bool operator ==(Object other) =>
      other is CustomRange && other.first == first && other.last == last;

  @override
  int get hashCode => Object.hash(first, last);

  @override
  String toString() => 'CustomRange($first – $last)';
}

/// A resolved range: what is in it, as instants.
class HistoryWindow {
  const HistoryWindow({this.start, this.startInclusive = true, this.end});

  /// Null: no lower bound.
  final DateTime? start;

  /// Day-aligned ranges include their first instant. Rolling ones (This
  /// week, This month) exclude it, as Reports does.
  final bool startInclusive;

  /// Exclusive. Null: no upper bound.
  final DateTime? end;

  bool contains(DateTime at) {
    final start = this.start;
    final end = this.end;
    if (start != null &&
        (startInclusive ? at.isBefore(start) : !at.isAfter(start))) {
      return false;
    }
    return end == null || at.isBefore(end);
  }
}

class HistoryFilter {
  const HistoryFilter({
    this.type = HistoryType.all,
    this.method,
    this.range = HistoryRange.allTime,
  });

  final HistoryType type;

  /// Sales only. Expenses carry no payment method, so choosing one hides
  /// them.
  ///
  /// Matched the way Reports buckets payments: a credit that has been
  /// collected counts as cash, and only uncollected credit counts as credit.
  /// Filtering any other way would give History a Cash total that disagrees
  /// with the Cash line on Reports for the same sales.
  final PaymentMethod? method;

  final HistoryRange range;

  bool get includesSales => type != HistoryType.expenses;
  bool get includesExpenses => type != HistoryType.sales && method == null;

  HistoryFilter copyWith({
    HistoryType? type,
    PaymentMethod? Function()? method,
    HistoryRange? range,
  }) => HistoryFilter(
    type: type ?? this.type,
    method: method != null ? method() : this.method,
    range: range ?? this.range,
  );

  @override
  bool operator ==(Object other) =>
      other is HistoryFilter &&
      other.type == type &&
      other.method == method &&
      other.range == range;

  @override
  int get hashCode => Object.hash(type, method, range);

  @override
  String toString() => 'HistoryFilter($type, $method, $range)';
}

/// One row of History: a sale or an expense.
sealed class HistoryItem {
  const HistoryItem({required this.synced});

  String get id;
  DateTime get at;

  /// Always positive; whether it is money in or out is the subtype.
  int get amount;

  /// False until this row — and for a credit sale, its credit — has reached
  /// the server.
  final bool synced;
}

final class HistorySale extends HistoryItem {
  const HistorySale({
    required this.sale,
    required this.creditCollected,
    required super.synced,
  });

  final Sale sale;

  /// For a credit sale, whether the credit has been collected. Always false
  /// for any other payment method.
  final bool creditCollected;

  @override
  String get id => sale.id;

  @override
  DateTime get at => sale.soldAt;

  @override
  int get amount => sale.total;
}

final class HistoryExpense extends HistoryItem {
  const HistoryExpense({required this.expense, required super.synced});

  final Expense expense;

  @override
  String get id => expense.id;

  @override
  DateTime get at => expense.spentOn;

  @override
  int get amount => expense.amount;
}

/// A day header on History.
class HistoryDay {
  const HistoryDay({
    required this.day,
    required this.moneyIn,
    required this.moneyOut,
    required this.creditOwed,
  });

  /// Local midnight.
  final DateTime day;

  /// Sales for the whole day under the current filter — including rows not
  /// loaded yet, so a day split across two pages still shows its full total.
  final int moneyIn;

  /// Expenses for the whole day under the current filter.
  final int moneyOut;

  /// The part of [moneyIn] sold on credit and not yet collected, so a sales
  /// total is never read as cash in hand. Counted the way Reports counts its
  /// Credit line: a credit sale whose credit row has not arrived yet is
  /// still owed.
  final int creditOwed;
}

/// A position in History's order: everything after it is older, or the
/// same instant with a lower id. How an export walks a long range a chunk
/// at a time.
class HistoryCursor {
  const HistoryCursor(this.at, this.id);

  HistoryCursor.after(HistoryItem item) : at = item.at, id = item.id;

  final DateTime at;
  final String id;
}

/// The first slice of History, newest first.
class HistoryPage {
  const HistoryPage({
    required this.items,
    required this.days,
    required this.hasMore,
    this.window = const HistoryWindow(),
  });

  /// The dates this page was worked out for. An export reuses it, so a
  /// rolling range exports exactly the rows on screen rather than a window
  /// that has moved on since.
  final HistoryWindow window;

  final List<HistoryItem> items;

  /// One per day that has at least one item in [items], newest first.
  final List<HistoryDay> days;

  /// Whether rows exist beyond [items].
  final bool hasMore;
}
