/// A basket is one sale with many products. Each product is a [Sale] of its
/// own, and all of them point at one receipt, so that stock, cost and profit
/// stay exact per product. What the trader thinks of as one thing, the sale
/// and its debt, is put together here.
library;

import 'customers.dart';
import 'models.dart';

/// What makes two rows one sale: their receipt. A sale from before receipts
/// existed is on its own.
String saleKey({required String saleId, required String? receiptId}) =>
    receiptId ?? saleId;

/// How many sales [rows] are to whoever is counting: a basket is one.
int countOfSales(Iterable<Sale> rows) => {
  for (final row in rows) saleKey(saleId: row.id, receiptId: row.receiptId),
}.length;

/// Shares [amount] over [weights], so that the shares always add up to it:
/// each gets its part rounded down, and what is left goes one naira at a time
/// to the largest remainders, the first of them on a tie.
///
/// Worked out in whole numbers only. No share is larger than its weight as
/// long as [amount] is not larger than the weights together.
List<int> shareOut(int amount, List<int> weights) {
  final sum = weights.fold<int>(0, (a, b) => a + b);
  if (amount < 0 || weights.any((w) => w < 0) || (sum == 0 && amount > 0)) {
    throw ArgumentError('cannot share $amount over $weights');
  }
  if (sum == 0) return List.filled(weights.length, 0);
  final shares = [for (final w in weights) amount * w ~/ sum];
  final order = [for (var i = 0; i < weights.length; i++) i]
    ..sort((a, b) {
      final byRest = (amount * weights[b] % sum).compareTo(
        amount * weights[a] % sum,
      );
      return byRest != 0 ? byRest : a.compareTo(b);
    });
  final left = amount - shares.fold<int>(0, (a, b) => a + b);
  for (final i in order.take(left)) {
    shares[i]++;
  }
  return shares;
}

/// [live] sales, with the "Paid now" of products since deleted from a basket
/// moved to the products left on it. The customer paid it for the basket, and
/// it is still in the till.
///
/// Only how the sales are read. The rows keep what was written, so two phones
/// deleting different products offline can't lose any of it.
List<Sale> keepPaidNow(Iterable<Sale> live, Iterable<Sale> deleted) {
  final sales = live.toList();
  // By id, so that it comes out the same however the rows were read.
  final ordered = deleted.toList()..sort((a, b) => a.id.compareTo(b.id));
  for (final gone in ordered) {
    final receipt = gone.receiptId;
    if (receipt == null || gone.paidNow == 0) continue;
    final mates = [
      for (var i = 0; i < sales.length; i++)
        if (sales[i].receiptId == receipt &&
            sales[i].method == PaymentMethod.credit)
          i,
    ]..sort((a, b) => sales[a].id.compareTo(sales[b].id));
    var left = gone.paidNow;
    void give(int i, int amount) {
      if (amount <= 0) return;
      left -= amount;
      sales[i] = sales[i].withMorePaidNow(amount, gone.paidNowMethod);
    }

    for (final i in mates) {
      final room = sales[i].total - sales[i].paidNow;
      give(i, left < room ? left : room);
    }
    // More than the rest costs. It shows as paid too much.
    if (mates.isNotEmpty) give(mates.first, left);
  }
  return sales;
}

/// Adds up amounts by method.
Map<PaymentMethod, int> addByMethod(Iterable<Map<PaymentMethod, int>> all) {
  final sums = <PaymentMethod, int>{};
  for (final one in all) {
    for (final MapEntry(key: method, value: amount) in one.entries) {
      sums[method] = (sums[method] ?? 0) + amount;
    }
  }
  return sums;
}

/// A product deleted from a basket sold on credit, and what was paid on it.
typedef DeletedCredit = ({Sale sale, List<CreditPayment> payments});

/// [credits], which are one per product, with those of a basket joined into
/// the one debt the customer has. In the order they came, a basket in the
/// place of its first.
///
/// [sales] are the live sales by id, after [keepPaidNow]. Payments on a product
/// that was deleted count on what is left of its basket.
List<Credit> joinBaskets(
  List<Credit> credits, {
  required Map<String, Sale> sales,
  required Iterable<DeletedCredit> deleted,
}) {
  final gone = <String, List<DeletedCredit>>{};
  for (final one in deleted) {
    final receipt = one.sale.receiptId;
    if (receipt == null || one.sale.method != PaymentMethod.credit) continue;
    gone.putIfAbsent(receipt, () => []).add(one);
  }
  final groups = <String, List<Credit>>{};
  for (final credit in credits) {
    final key = saleKey(
      saleId: credit.saleId,
      receiptId: sales[credit.saleId]?.receiptId,
    );
    groups.putIfAbsent(key, () => []).add(credit);
  }
  return [
    for (final MapEntry(:key, value: group) in groups.entries)
      if (group.length == 1 && !gone.containsKey(key))
        group.single
      else
        _joined(group, sales, gone[key] ?? const []),
  ];
}

Credit _joined(
  List<Credit> group,
  Map<String, Sale> sales,
  List<DeletedCredit> gone,
) {
  final parts = List.of(group)..sort((a, b) => a.saleId.compareTo(b.saleId));
  final lines = [for (final part in parts) sales[part.saleId]!];
  final first = parts.first;
  return Credit(
    saleId: first.saleId,
    saleIds: [for (final part in parts) part.saleId],
    customerName: first.customerName,
    customerPhone: parts.map((c) => c.customerPhone).nonNulls.firstOrNull,
    amount: lines.fold(0, (sum, s) => sum + s.total - s.paidNow),
    paidNow: lines.fold(0, (sum, s) => sum + s.paidNow),
    paidNowSplit: addByMethod(lines.map((s) => s.paidNowBy)),
    product: basketTitle([for (final part in parts) part.product]),
    status: CreditStatus.owed,
    soldAt: first.soldAt,
    recorded: joinPayments([
      for (final part in parts) ...part.payments,
      for (final one in gone) ...one.payments,
    ]),
  );
}

/// What a basket's debt is called. Names the first products, so that two debts
/// of one customer can be told apart.
String basketTitle(List<String> products) {
  if (products.length <= 2) return products.join(', ');
  return '${products.length} products: ${products.take(2).join(', ')} '
      'and ${products.length - 2} more';
}

/// One payment on a basket is a row per product. They share the moment, the
/// phone and the method, and are put back together by those.
List<CreditPayment> joinPayments(Iterable<CreditPayment> rows) {
  final groups =
      <(DateTime, String, PaymentMethod, bool), List<CreditPayment>>{};
  for (final row in rows) {
    groups
        .putIfAbsent((
          row.paidAt,
          row.phone,
          row.method,
          row.markedPaid,
        ), () => [])
        .add(row);
  }
  return [
    for (final group in groups.values)
      if (group.length == 1)
        group.single
      else
        _joinedPayment(group..sort((a, b) => a.id.compareTo(b.id))),
  ]..sort(comparePayments);
}

CreditPayment _joinedPayment(List<CreditPayment> rows) => CreditPayment(
  id: rows.first.id,
  saleId: rows.first.saleId,
  amount: rows.fold(0, (sum, p) => sum + p.amount),
  method: rows.first.method,
  phone: rows.first.phone,
  paidAt: rows.first.paidAt,
  markedPaid: rows.first.markedPaid,
  parts: rows,
);

/// What is left to pay on each credit sale in [sales]. A basket's debt is
/// shared over its products, so that adding these up gives the debt.
///
/// A sale's credit can be missing for a moment, while another phone's records
/// arrive.
Map<String, int> owedBySale(Iterable<Sale> sales, Iterable<Credit> credits) {
  final open = {
    for (final sale in sales)
      if (sale.method == PaymentMethod.credit)
        sale.id: sale.total > sale.paidNow ? sale.total - sale.paidNow : 0,
  };
  final owed = Map.of(open);
  for (final credit in credits) {
    final ids = credit.saleIds.where(open.containsKey).toList();
    if (ids.isEmpty) continue;
    if (credit.saleIds.length == 1) {
      owed[ids.single] = credit.balance;
      continue;
    }
    final weights = [for (final id in ids) open[id]!];
    // All zero only while the two lists are from a moment apart.
    final shares = weights.every((w) => w == 0)
        ? [credit.balance, ...weights.skip(1)]
        : shareOut(credit.balance, weights);
    for (final (i, id) in ids.indexed) {
      owed[id] = shares[i];
    }
  }
  return owed;
}

/// The sales whose debt is not paid off: on a basket, every product on it.
Set<String> unpaidSales(Iterable<Credit> credits) => {
  for (final credit in credits)
    if (!credit.isPaid) ...credit.saleIds,
};

/// How a payment of [amount] is spread over [debts], and over the products of
/// each, whose own credits are [lines]. A basket never gets more than is owed
/// on it as a whole, even where its products alone would take more.
List<(Credit debt, List<(Credit line, int amount)>)> spreadOverProducts(
  List<Credit> debts,
  List<Credit> lines,
  int amount,
) {
  final byId = {for (final line in lines) line.saleId: line};
  return [
    for (final (debt, share) in spreadPayment(debts, amount))
      (debt, spreadPayment([for (final id in debt.saleIds) ?byId[id]], share)),
  ];
}

/// The debts in [all] that [saleIds] are on, oldest first. A product deleted
/// meanwhile is left out as long as something else was asked for.
List<Credit> debtsOn(Iterable<Credit> all, Set<String> saleIds) {
  final debts = oldestFirst(all.where((c) => c.saleIds.any(saleIds.contains)));
  if (debts.isEmpty) throw StateError('No credit on $saleIds');
  return debts;
}

/// A basket of which this phone has [here] products out of [of].
typedef ArrivingBasket = ({int here, int of});
