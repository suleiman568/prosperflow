import 'package:csv/csv.dart';

import '../data/data_store.dart';
import '../data/models.dart';
import '../utils/qty.dart';
import '../utils/dates.dart';

/// Builds the CSV export for one period: a metadata header, a summary
/// section, the sales table, and the expenses table.
///
/// Money is exported as plain integer naira so spreadsheets can sum the
/// columns. Sales recorded before cost tracking export *blank* cost and
/// profit cells — never 0, which would misstate margins in a SUM — and the
/// summary carries the same footnote the Reports screen shows. Discounted
/// sales carry `list_price` and `discount`; both are blank for sales at the
/// normal price.
String buildReportCsv(ExportBundle bundle) {
  final rows = <List<Object?>>[
    ['ProsperFlow report'],
    ['Period', bundle.periodLabel],
    [
      'Generated',
      '${formatIsoDate(bundle.generatedAt)} ${formatClock24(bundle.generatedAt)}',
    ],
    [],
    ['SUMMARY'],
    ['Sales total (₦)', bundle.report.salesTotal],
    ['Sales count', bundle.report.salesCount],
    ['Expenses total (₦)', bundle.report.expensesTotal],
    ['Expenses count', bundle.report.expensesCount],
    for (final method in PaymentMethod.values)
      if (method != PaymentMethod.credit)
        [
          'From credit customers, ${paymentMethodLabel(method)} (₦)',
          bundle.report.fromCredit[method] ?? 0,
        ],
    [
      'Still owed on these sales (₦)',
      bundle.sales.fold<int>(0, (sum, s) => sum + bundle.owedOn(s)),
    ],
    ['Cost of goods sold (₦)', bundle.report.goodsCost],
    [
      'Stock expenses, not taken off profit (₦)',
      bundle.report.stockExpensesTotal,
    ],
    [
      'Net profit (₦, sales − cost of goods − other expenses)',
      bundle.report.profit ?? '',
    ],
    [
      'Margin on costed sales (₦, (sell − cost) × qty)',
      bundle.marginProfit ?? '',
    ],
    if (bundle.arriving > 0) ['Note', arrivingNote(bundle.arriving)],
    if (bundle.missingCostCount > 0)
      [
        'Note',
        'profit and margin exclude ${bundle.missingCostCount} sale(s) recorded '
            'before cost tracking',
      ],
    [],
    ['SALES'],
    [
      'date',
      'time',
      'product',
      'qty',
      'unit_price',
      'list_price',
      'discount',
      'unit_cost',
      'total',
      'profit',
      'method',
      'credit_collected',
      'customer',
      'fulfilment',
      'location',
      'paid_when_sold',
      'paid_when_sold_by',
      'still_owed',
      'second_method',
      'second_amount',
      'receipt',
    ],
    for (final sale in bundle.sales)
      [
        formatIsoDate(sale.soldAt),
        formatClock24(sale.soldAt),
        sale.productName,
        formatQty(sale.qty),
        sale.unitPrice,
        if (sale.discounted) sale.listPrice else '',
        if (sale.discounted) sale.listPrice! - sale.unitPrice else '',
        sale.unitCost ?? '',
        sale.total,
        sale.profit ?? '',
        (sale.paidBy.keys.firstOrNull ?? sale.method).name,
        if (sale.method == PaymentMethod.credit)
          bundle.collected(sale) ? 'yes' : 'no'
        else
          '',
        sale.customerName ?? '',
        sale.fulfilment.name,
        sale.location ?? '',
        if (sale.method == PaymentMethod.credit) sale.paidNow else '',
        sale.paidNowBy.keys.map((m) => m.name).join(' + '),
        if (sale.method == PaymentMethod.credit) bundle.owedOn(sale) else '',
        if (sale.paidBy.length > 1) sale.paidBy.keys.last.name else '',
        if (sale.paidBy.length > 1) sale.secondPaid else '',
        // The same on every product of one sale, so a sheet can group them.
        sale.receiptId ?? '',
      ],
    [],
    ['CREDIT PAYMENTS'],
    ['date', 'time', 'customer', 'product', 'amount', 'method', 'shop_phone'],
    for (final (:credit, :payment) in bundle.creditPayments)
      [
        formatIsoDate(payment.paidAt),
        formatClock24(payment.paidAt),
        credit.customerName,
        credit.product,
        payment.amount,
        payment.method.name,
        payment.phone,
      ],
    [],
    ['EXPENSES'],
    ['date', 'description', 'category', 'amount'],
    for (final expense in bundle.expenses)
      [
        formatIsoDate(expense.spentOn),
        expense.description,
        expense.category.name,
        expense.amount,
      ],
  ];

  return const ListToCsvConverter(eol: '\n').convert(rows);
}
