/// Domain models per the handoff's data model (§5) and Backend Plan schema.
/// All money is integer Naira; all IDs are client-generated UUIDs so offline
/// writes sync safely (Backend Plan §3/§5).
library;

import 'dart:typed_data';

import '../utils/qty.dart';

enum PaymentMethod { cash, transfer, pos, credit }

enum Fulfilment { walkIn, delivery }

enum ExpenseCategory { delivery, stock, rent, transport, other }

enum CreditStatus { owed, paid }

/// Why a manager took stock out. The names are stored and synced as the
/// stock event's reason, so renaming one orphans past events.
enum StockReduction {
  damaged('Damaged or broken'),
  expired('Expired'),
  ownUse('Own use'),
  missing('Lost or stolen'),
  correction('Count correction');

  const StockReduction(this.label);

  final String label;
}

/// What moved a product's stock, one kind per sort of row in stock history.
enum StockEventKind { opening, added, reduced, sale, saleDeleted }

/// Something the shop's history shows: a [StockEvent] or a [MoneyEvent].
sealed class HistoryEvent {
  const HistoryEvent();

  /// Unique within a history.
  String get id;
  DateTime get at;
}

/// What a [MoneyEvent] records. The names are stored and synced.
enum MoneyEventKind { creditPaid, expenseAdded, expenseDeleted }

/// A credit payment or an expense, as it was logged at the time.
///
/// Written once and never changed, unlike the credit or expense it describes:
/// editing the sale or deleting the expense later leaves the entry standing.
class MoneyEvent extends HistoryEvent {
  const MoneyEvent({
    required this.id,
    required this.kind,
    required this.amount,
    required this.title,
    required this.phone,
    required this.at,
  });

  @override
  final String id;
  final MoneyEventKind kind;

  /// Whole Naira, always positive.
  final int amount;

  /// The customer who paid, or what the expense was for.
  final String title;

  /// The name of the shop phone it was recorded on.
  final String phone;

  /// When it was recorded, by that phone's clock.
  @override
  final DateTime at;
}

/// One movement in a product's stock history.
class StockEvent extends HistoryEvent {
  const StockEvent({
    required this.id,
    required this.kind,
    required this.productId,
    required this.productName,
    required this.unit,
    required this.delta,
    required this.at,
    this.reduction,
    this.saleId,
    this.editedAt,
  });

  /// Unique within a history: a deleted sale appears twice, once as the sale
  /// and once as its deletion.
  @override
  final String id;
  final StockEventKind kind;
  final String productId;
  final String productName;
  final String unit;

  /// Signed: positive put stock in, negative took it out.
  final double delta;
  @override
  final DateTime at;

  /// Why stock was reduced; null for other kinds, and for a reason written by
  /// a newer version of the app.
  final StockReduction? reduction;

  /// The sale behind this row. Null once that sale has been deleted, because
  /// there is nothing left to open, edit or delete.
  final String? saleId;

  /// When the sale was last edited. [delta] is the quantity after the edit.
  final DateTime? editedAt;
}

/// Thrown when a change needs more stock than there is.
class NotEnoughStock implements Exception {
  const NotEnoughStock(this.available);

  final double available;

  @override
  String toString() => 'NotEnoughStock: only ${formatQty(available)} available';
}

/// Wrong manager PIN entries on this phone since the last right one.
class PinAttempts {
  const PinAttempts({required this.wrong, this.lastWrongAt});

  static const none = PinAttempts(wrong: 0);

  final int wrong;
  final DateTime? lastWrongAt;
}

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

  /// Decimal so half-bottle sales can leave 2.5 in stock.
  final double stock;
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
    return '$product — ${stock == 1 ? '1' : '${formatQty(stock)} $unit'} left';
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
    this.receiptId,
  });

  final String id;
  final String productId;
  final String productName;
  final double qty;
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

  /// The receipt this sale is printed on; null for sales recorded before
  /// receipts existed.
  final String? receiptId;

  /// What the product normally sold for at the time of this sale.
  int get normalPrice => listPrice ?? unitPrice;

  /// (sell − cost) × qty, or null when the cost wasn't recorded.
  int? get profit {
    final cost = unitCost;
    return cost == null ? null : ((unitPrice - cost) * qty).round();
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

  /// Display line, e.g. "Palm Oil (25L) × 2" or "Mangyada 75cl × 0.5".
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
    required this.saleId,
    required this.qty,
    required this.unitPrice,
    this.listPrice,
    required this.profit,
    required this.soldAt,
    required this.method,
    required this.collected,
  });

  /// The sale itself, so its receipt can be opened from history.
  final String saleId;

  final double qty;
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
  final double qty;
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

/// One line on a receipt: what was sold, how much, and for what.
class ReceiptLine {
  const ReceiptLine({
    required this.name,
    required this.qty,
    required this.unitPrice,
    this.listPrice,
    required this.total,
  });

  final String name;

  /// Decimal: half a bottle prints as 0.5.
  final double qty;

  /// The price actually charged per unit.
  final int unitPrice;

  /// The normal price, when this line was sold below or above it; null
  /// otherwise.
  final int? listPrice;

  /// What the customer paid for this line, whole Naira.
  final int total;

  /// True when the customer paid less than the normal price.
  bool get isDiscounted => listPrice != null && listPrice! > unitPrice;

  /// The price the receipt prints beside the item. A discounted line shows
  /// the normal price, and the difference is gathered into one Discount
  /// line under the subtotal, which is how customers expect to read it. A
  /// line sold above its normal price just shows what was charged: there is
  /// no discount to explain.
  int get shownPrice => isDiscounted ? listPrice! : unitPrice;

  /// This line at [shownPrice]. Equal to [total] unless discounted.
  int get shownTotal => isDiscounted ? (qty * listPrice!).round() : total;
}

/// A sale as the customer sees it: a numbered receipt.
///
/// Totals are derived from [lines] rather than stored, so a receipt can never
/// disagree with the sales it was built from.
class Receipt {
  const Receipt({
    required this.id,
    required this.number,
    required this.soldAt,
    required this.method,
    this.customerName,
    required this.amountPaid,
    required this.lines,
  });

  final String id;

  /// What the customer reads, e.g. "7K3F-0042", or "R-3F9A21" for a sale
  /// made before receipts existed.
  final String number;

  final DateTime soldAt;
  final PaymentMethod method;
  final String? customerName;

  /// Money taken at the till, whole Naira. Zero on a credit sale.
  final int amountPaid;

  final List<ReceiptLine> lines;

  /// Sum of the lines at their normal prices.
  int get subtotal => lines.fold(0, (sum, l) => sum + l.shownTotal);

  /// What the customer actually owes for everything on the receipt.
  int get total => lines.fold(0, (sum, l) => sum + l.total);

  /// Money knocked off the normal prices. Zero when nothing was discounted,
  /// and never negative: lines sold above their normal price are shown at
  /// what was charged.
  int get discount => subtotal - total;

  /// What is still owed after [amountPaid]. Zero on a paid-up sale.
  int get balance => total - amountPaid < 0 ? 0 : total - amountPaid;

  bool get isCredit => method == PaymentMethod.credit;
}

/// The trader's business, as printed at the top of every receipt.
class BusinessProfile {
  const BusinessProfile({required this.name, this.phone, this.logo});

  final String name;

  /// As the trader typed it, e.g. "0803 412 7781". Null when left blank.
  final String? phone;

  /// PNG or JPEG bytes, kept on this phone only. Null prints the business's
  /// initials instead.
  final Uint8List? logo;
}
