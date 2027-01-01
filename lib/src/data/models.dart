/// Domain models per the handoff's data model (§5) and Backend Plan schema.
/// All money is integer Naira; all IDs are client-generated UUIDs so offline
/// writes sync safely (Backend Plan §3/§5).
library;

import 'dart:typed_data';

import 'package:uuid/uuid.dart';

import '../utils/qty.dart';

enum PaymentMethod { cash, transfer, pos, credit }

/// As shown to people, e.g. on a receipt.
String paymentMethodLabel(PaymentMethod method) => switch (method) {
  PaymentMethod.cash => 'Cash',
  PaymentMethod.transfer => 'Transfer',
  PaymentMethod.pos => 'POS',
  PaymentMethod.credit => 'Credit',
};

/// "Cash + Transfer", for money that came in more than one way.
String paymentMethodsLabel(Iterable<PaymentMethod> methods) =>
    methods.map(paymentMethodLabel).join(' + ');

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
///
/// [creditPaid] is any credit payment, part or whole; the name is from when a
/// credit could only be paid in one go, and older builds still read it.
enum MoneyEventKind {
  creditPaid,
  paymentEdited,
  paymentDeleted,
  expenseAdded,
  expenseDeleted,
}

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
    this.saleTotal,
    this.customerName,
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

  /// What the sale came to, in whole Naira, after any edit. Null on the first
  /// row of a sale since deleted, so that it doesn't read as money that still
  /// counts; the row for its deletion says what it was.
  final int? saleTotal;

  /// Who the sale was to; null when no name was typed.
  final String? customerName;

  /// What happened, as shown to people.
  String get label => switch (kind) {
    StockEventKind.opening => 'Opening stock',
    StockEventKind.added => 'Stock added',
    StockEventKind.reduced => reduction?.label ?? 'Stock reduced',
    StockEventKind.sale => 'Sale',
    StockEventKind.saleDeleted => 'Sale deleted, stock put back',
  };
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

/// Thrown when a payment is more than there is left to pay. Overpaying is
/// never saved from one phone.
class PaymentTooLarge implements Exception {
  const PaymentTooLarge(this.most);

  /// The largest amount that would have been accepted.
  final int most;

  @override
  String toString() => 'PaymentTooLarge: at most $most';
}

/// Thrown when the manager PIN on the server is not the one being replaced:
/// it was changed on another phone since this one last looked.
class ManagerPinChanged implements Exception {
  @override
  String toString() => 'ManagerPinChanged: the server has a newer manager PIN';
}

/// Thrown when a credit sale would be edited to less than has already been
/// paid on it.
class LessThanPaid implements Exception {
  const LessThanPaid(this.paid);

  /// Everything the customer has paid on the sale, the till included.
  final int paid;

  @override
  String toString() => 'LessThanPaid: $paid is already paid';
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

  /// "Vegetable Oil (20L) — 3 bottles left".
  ///
  /// At exactly one the unit is dropped ("— 1 left") rather than printed as
  /// "1 bottles left": [unit] is trader-entered free text, so there's no safe
  /// way to singularize it (naive s-stripping turns "glass" into "glas").
  String get lowStockLine =>
      '$name — ${stock == 1 ? '1' : '${formatQty(stock)} $unit'} left';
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
    this.paidNow = 0,
    this.paidNowMethod = PaymentMethod.cash,
    this.secondMethod,
    this.secondAmount = 0,
    this.paidNowSplit,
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

  /// Naira taken at the till on a credit sale; only the rest is owed. Always
  /// zero for other payment methods, where [total] was paid.
  final int paidNow;

  /// How [paidNow] was paid; says nothing when that is zero.
  final PaymentMethod paidNowMethod;

  /// For a sale paid two ways, the second of them and how much of [total] it
  /// was, as stored. Use [secondPaid]: an older phone may have corrected the
  /// sale since without knowing about these.
  final PaymentMethod? secondMethod;
  final int secondAmount;

  /// How much of [total] was paid by [secondMethod]; the rest was paid by
  /// [method]. Zero on a sale paid one way.
  int get secondPaid {
    if (secondMethod == null ||
        secondMethod == method ||
        method == PaymentMethod.credit ||
        secondAmount <= 0) {
      return 0;
    }
    return secondAmount < total ? secondAmount : total;
  }

  /// What was paid by each way when this was sold. Empty on credit.
  Map<PaymentMethod, int> get paidBy => method == PaymentMethod.credit
      ? const {}
      : {
          if (total > secondPaid || secondPaid == 0) method: total - secondPaid,
          if (secondPaid > 0) secondMethod!: secondPaid,
        };

  /// [paidNow] by method when some of it came from a product deleted from the
  /// same basket, which can have been paid another way; null otherwise.
  final Map<PaymentMethod, int>? paidNowSplit;

  /// [paidNow] by how it was paid.
  Map<PaymentMethod, int> get paidNowBy =>
      paidNowSplit ?? {if (paidNow > 0) paidNowMethod: paidNow};

  /// This sale with [amount] more paid when it was sold, [by] that method.
  Sale withMorePaidNow(int amount, PaymentMethod by) => Sale(
    id: id,
    productId: productId,
    productName: productName,
    qty: qty,
    unitPrice: unitPrice,
    unitCost: unitCost,
    listPrice: listPrice,
    total: total,
    method: method,
    fulfilment: fulfilment,
    customerName: customerName,
    location: location,
    soldAt: soldAt,
    receiptId: receiptId,
    paidNow: paidNow + amount,
    paidNowMethod: paidNowMethod,
    secondMethod: secondMethod,
    secondAmount: secondAmount,
    paidNowSplit: {...paidNowBy, by: (paidNowBy[by] ?? 0) + amount},
  );

  /// What the product normally sold for at the time of this sale.
  int get normalPrice => listPrice ?? unitPrice;

  /// (sell − cost) × qty, or null when the cost wasn't recorded.
  int? get profit =>
      profitOf(unitPrice: unitPrice, unitCost: unitCost, qty: qty);

  /// [profit] for a sale whose other columns weren't read.
  static int? profitOf({
    required int unitPrice,
    required int? unitCost,
    required double qty,
  }) => unitCost == null ? null : ((unitPrice - unitCost) * qty).round();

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

/// One payment a customer made on a credit.
class CreditPayment {
  const CreditPayment({
    required this.id,
    required this.saleId,
    required this.amount,
    this.method = PaymentMethod.cash,
    required this.phone,
    required this.paidAt,
    this.markedPaid = false,
    this.parts = const [],
  });

  final String id;

  /// The credit it pays off.
  final String saleId;

  /// Whole Naira, always positive.
  final int amount;

  /// Cash, transfer or POS. Cash for one from an older build, which didn't
  /// ask.
  final PaymentMethod method;

  /// The name of the shop phone it was recorded on; empty when unknown.
  final String phone;

  final DateTime paidAt;

  /// True for the payment implied by an older build's "Mark as Paid". There is
  /// no payment row behind it, only the credit's own status.
  final bool markedPaid;

  /// For a payment on a basket, the row behind it for each product. Empty when
  /// it is a single row.
  final List<CreditPayment> parts;
}

/// Money a customer owes for a sale.
///
/// What is left to pay is worked out from [payments], never stored: a stored
/// balance would let one phone's payment overwrite another's.
class Credit {
  Credit({
    required this.saleId,
    List<String>? saleIds,
    required this.customerName,
    this.customerPhone,
    required this.amount,
    this.paidNow = 0,
    this.paidNowMethod = PaymentMethod.cash,
    this.paidNowSplit,
    required this.product,
    required this.status,
    required this.soldAt,
    this.paidAt,
    this.recorded = const [],
  }) : saleIds = saleIds ?? [saleId];

  /// The sale it is for, or the first product's on a basket.
  final String saleId;

  /// Every product on it that is still sold: more than one on a basket.
  final List<String> saleIds;
  final String customerName;

  /// As typed, e.g. "0803 412 7781"; null when not given.
  final String? customerPhone;

  /// What was put on credit: the sale's total less [paidNow].
  final int amount;

  /// Taken at the till when the sale was made, and not part of [amount].
  final int paidNow;
  final PaymentMethod paidNowMethod;

  /// [paidNow] by method on a basket, whose products can have been paid in
  /// different ways; null otherwise.
  final Map<PaymentMethod, int>? paidNowSplit;

  /// [paidNow] by how it was paid.
  Map<PaymentMethod, int> get paidNowBy =>
      paidNowSplit ?? {if (paidNow > 0) paidNowMethod: paidNow};

  /// Display line, e.g. "Palm Oil (25L) × 2" or "Mangyada 75cl × 0.5".
  final String product;

  /// As stored. With a [paidAt], "paid" was set by an older build's "Mark as
  /// Paid" and means the whole amount was collected then. Without one, it is
  /// only a note to older builds, which can't read payments; use [isPaid].
  final CreditStatus status;
  final DateTime soldAt;
  final DateTime? paidAt;

  /// Payments with a row of their own, oldest first.
  final List<CreditPayment> recorded;

  /// Collected in one go with an older build's "Mark as Paid".
  bool get markedPaid => status == CreditStatus.paid && paidAt != null;

  /// Every payment, oldest first, including one implied by "Mark as Paid" for
  /// whatever [recorded] leaves uncovered.
  List<CreditPayment> get payments {
    final rest = amount - _sum(recorded);
    if (!markedPaid || rest <= 0) return recorded;
    return [
      ...recorded,
      CreditPayment(
        id: markedPaidId(saleId),
        saleId: saleId,
        amount: rest,
        phone: '',
        paidAt: paidAt!,
        markedPaid: true,
      ),
    ]..sort(comparePayments);
  }

  static int _sum(List<CreditPayment> payments) =>
      payments.fold(0, (sum, p) => sum + p.amount);

  /// Paid since the sale; [paidNow] is not in it.
  int get paid => _sum(payments);

  /// Still owed; never negative.
  int get balance => paid >= amount ? 0 : amount - paid;

  /// Paid beyond [amount]. Only possible when two phones each took a payment
  /// while offline, or the sale was edited meanwhile.
  int get overpaid => paid > amount ? paid - amount : 0;

  bool get isPaid => balance == 0;

  /// Whether [recorded] alone pays it off.
  bool get isCovered => _sum(recorded) >= amount;

  /// Only for a credit on one sale. A basket's is worked out, never changed.
  Credit copyWith({
    int? amount,
    int? paidNow,
    PaymentMethod? paidNowMethod,
    List<CreditPayment>? recorded,
  }) => Credit(
    saleId: saleId,
    customerName: customerName,
    customerPhone: customerPhone,
    amount: amount ?? this.amount,
    paidNow: paidNow ?? this.paidNow,
    paidNowMethod: paidNowMethod ?? this.paidNowMethod,
    product: product,
    status: status,
    soldAt: soldAt,
    paidAt: paidAt,
    recorded: recorded ?? this.recorded,
  );
}

/// The id of the payment implied by an older build's "Mark as Paid" on
/// [saleId]. The same on every phone, so that two phones writing it down as a
/// row write one payment, not two.
String markedPaidId(String saleId) =>
    const Uuid().v5(Namespace.url.value, 'marked-paid:$saleId');

/// Oldest first, with a fixed order for payments made at the same moment.
int comparePayments(CreditPayment a, CreditPayment b) {
  final byTime = a.paidAt.compareTo(b.paidAt);
  return byTime != 0 ? byTime : a.id.compareTo(b.id);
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
    this.secondMethod,
    this.owed = 0,
    this.basketOwed = false,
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

  /// Also paid this way; null when it was paid one way.
  final PaymentMethod? secondMethod;

  /// Still owed on a credit sale; zero for any other.
  final int owed;

  /// Whether the basket it is on is still owed. Its own share of that can
  /// round down to nothing.
  final bool basketOwed;

  /// A credit sale with nothing left to pay.
  bool get collected =>
      method == PaymentMethod.credit && owed == 0 && !basketOwed;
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
    this.creditPayments = 0,
    this.creditPaid = const {},
  });

  final int revenue;

  /// Sum of profits over today's costed sales; null when no sale has one.
  final int? profit;

  /// Today's sales with no recorded cost (excluded from [profit]).
  final int missingCostCount;

  /// Ordered by revenue, highest first.
  final List<ProductSalesGroup> groups;

  /// How many payments credit customers made today, whenever they bought, and
  /// what those come to. Not part of [revenue], which is today's sales.
  final int creditPayments;
  final Map<PaymentMethod, int> creditPaid;

  bool get isEmpty => groups.isEmpty && creditPayments == 0;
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
    this.paidLater = 0,
    required this.paidBy,
    this.arriving,
    required this.lines,
  });

  final String id;

  /// What the customer reads, e.g. "7K3F-0042", or "R-3F9A21" for a sale
  /// made before receipts existed.
  final String number;

  final DateTime soldAt;
  final PaymentMethod method;
  final String? customerName;

  /// Money taken at the till, whole Naira. On a credit sale, what was paid
  /// when the goods were taken.
  final int amountPaid;

  /// Paid on a credit sale since then.
  final int paidLater;

  /// [amountPaid] by how it was paid.
  final Map<PaymentMethod, int> paidBy;

  /// Set while some of a basket's products have not reached this phone yet. Its
  /// totals are too low then, so it must not go to a customer.
  final ({int here, int of})? arriving;

  final List<ReceiptLine> lines;

  /// Sum of the lines at their normal prices.
  int get subtotal => lines.fold(0, (sum, l) => sum + l.shownTotal);

  /// What the customer actually owes for everything on the receipt.
  int get total => lines.fold(0, (sum, l) => sum + l.total);

  /// Money knocked off the normal prices. Zero when nothing was discounted,
  /// and never negative: lines sold above their normal price are shown at
  /// what was charged.
  int get discount => subtotal - total;

  /// What is still owed now. Zero on a paid-up sale.
  int get balance {
    final left = total - amountPaid - paidLater;
    return left < 0 ? 0 : left;
  }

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
