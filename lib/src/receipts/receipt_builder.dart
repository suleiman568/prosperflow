/// Builds [Receipt]s from sales, shared by both stores so the device and the
/// web preview print identical receipts.
library;

import '../data/models.dart';
import 'receipt_number.dart';

/// A receipt from the stored [number] plus the [sales] printed on it. [sales]
/// must not be empty.
///
/// The amount paid is worked out from the sales, not read from the receipt
/// row. Sales can be edited, on two phones at once, and a paid figure kept
/// and synced separately could end up disagreeing with the total above it.
/// [paidLater] is what credit payments since the sale come to, so a receipt
/// sent again shows what is owed now.
///
/// [arriving] is set when some of a basket's products are not here yet.
///
/// Payment method, customer and time come from the first sale: every sale on
/// one receipt is recorded together, so they share them.
Receipt receiptFromSales({
  required String id,
  required String number,
  required List<Sale> sales,
  int paidLater = 0,
  ({int here, int of})? arriving,
}) {
  final ordered = List.of(sales)
    ..sort((a, b) {
      final byTime = a.soldAt.compareTo(b.soldAt);
      return byTime != 0 ? byTime : a.id.compareTo(b.id);
    });
  final first = ordered.first;
  // An older phone can have changed how one product of a basket was paid. While
  // any is on credit, the receipt has to say what is owed.
  final onCredit = ordered
      .where((s) => s.method == PaymentMethod.credit)
      .firstOrNull;
  final paidBy = <PaymentMethod, int>{};
  for (final sale in ordered) {
    for (final MapEntry(:key, :value) in sale.paidBy.entries) {
      paidBy[key] = (paidBy[key] ?? 0) + value;
    }
  }
  return Receipt(
    id: id,
    number: number,
    soldAt: first.soldAt,
    method: (onCredit ?? first).method,
    customerName: (onCredit ?? first).customerName,
    amountPaid: ordered.fold(0, (sum, sale) => sum + _paidOn(sale)),
    paidNowMethod:
        ordered.where((s) => s.paidNow > 0).firstOrNull?.paidNowMethod ??
        paidBy.keys.firstOrNull ??
        PaymentMethod.cash,
    paidLater: paidLater,
    paidBy: paidBy,
    arriving: arriving,
    lines: [for (final sale in ordered) lineOf(sale)],
  );
}

/// A one-line receipt for a sale recorded before receipts existed.
///
/// Its id is the sale's id and its number is derived from it, so every phone
/// shows the same receipt without anything being stored or synced. Credit
/// sales took no money up front then, so the amount paid follows from the sale.
Receipt legacyReceipt(Sale sale, {int paidLater = 0}) => Receipt(
  id: sale.id,
  number: legacyReceiptNumber(sale.id),
  soldAt: sale.soldAt,
  method: sale.method,
  customerName: sale.customerName,
  amountPaid: _paidOn(sale),
  paidNowMethod: sale.paidNowMethod,
  paidLater: paidLater,
  paidBy: sale.paidBy,
  lines: [lineOf(sale)],
);

/// What was paid when the sale was made.
int _paidOn(Sale sale) =>
    sale.method == PaymentMethod.credit ? sale.paidNow : sale.total;

ReceiptLine lineOf(Sale sale) => ReceiptLine(
  name: sale.productName,
  qty: sale.qty,
  unitPrice: sale.unitPrice,
  // Only a real deviation is a discount line; a listPrice equal to the price
  // charged (possible on rows from older builds) prints as a normal line.
  listPrice: sale.discounted ? sale.listPrice : null,
  total: sale.total,
);
