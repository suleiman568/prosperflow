import 'dart:typed_data';

import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import '../brand/brand_pdf.dart';
import '../data/data_store.dart';
import '../data/models.dart';
import '../utils/naira.dart';
import '../utils/qty.dart';
import '../utils/dates.dart';
import 'pdf_fonts.dart';

/// Builds the PDF report for one period, mirroring the Reports screen:
/// summary (both profit figures, explicitly labeled), payment breakdown,
/// then sales and expense tables.
///
/// [businessName] heads the report once the business has been set up.
///
/// Fonts are passed in as raw TTF bytes, so this stays a pure, testable
/// function with no asset-bundle dependency.
Future<Uint8List> buildReportPdf(
  ExportBundle bundle, {
  required PdfFonts fonts,
  String? businessName,
}) async {
  final base = pw.Font.ttf(fonts.regular);
  final bold = pw.Font.ttf(fonts.bold);
  final brand = pw.Font.ttf(fonts.brand);
  final theme = pw.ThemeData.withFont(base: base, bold: bold);

  const green = PdfColor.fromInt(0xFF0B8F4E);
  const red = PdfColor.fromInt(0xFFC62828);
  const grey = PdfColor.fromInt(0xFF666666);

  pw.Widget stat(String label, String value, {PdfColor color = green}) =>
      pw.Column(
        crossAxisAlignment: pw.CrossAxisAlignment.start,
        children: [
          pw.Text(
            label,
            style: pw.TextStyle(
              fontSize: 8,
              color: grey,
              fontWeight: pw.FontWeight.bold,
            ),
          ),
          pw.SizedBox(height: 2),
          pw.Text(
            value,
            style: pw.TextStyle(
              fontSize: 14,
              color: color,
              fontWeight: pw.FontWeight.bold,
            ),
          ),
        ],
      );

  final costNote = bundle.missingCostCount > 0
      ? '* profit excludes ${bundle.missingCostCount} sale(s) recorded '
            'before cost tracking'
      : null;
  final stockNote = bundle.report.stockExpensesTotal > 0
      ? 'Stock expenses of ${formatNaira(bundle.report.stockExpensesTotal)} '
            'are not taken off profit: cost of goods already covers what sold.'
      : null;

  final doc = pw.Document(theme: theme);
  doc.addPage(
    pw.MultiPage(
      pageFormat: PdfPageFormat.a4,
      margin: const pw.EdgeInsets.all(32),
      footer: (context) => pw.Row(
        mainAxisAlignment: pw.MainAxisAlignment.end,
        crossAxisAlignment: pw.CrossAxisAlignment.center,
        children: [
          brandMarkPdf(size: 10, color: grey),
          pw.SizedBox(width: 4),
          pw.Text(
            'page ${context.pageNumber}/${context.pagesCount}',
            style: const pw.TextStyle(fontSize: 8, color: grey),
          ),
        ],
      ),
      build: (context) => [
        brandLockupPdf(font: brand, fontSize: 18),
        pw.SizedBox(height: 6),
        if (businessName != null) ...[
          pw.Text(businessName, style: pw.TextStyle(font: brand, fontSize: 20)),
          pw.SizedBox(height: 2),
        ],
        pw.Text(
          '${bundle.periodLabel} Report',
          style: pw.TextStyle(fontSize: 18, fontWeight: pw.FontWeight.bold),
        ),
        pw.Text(
          'Generated ${formatIsoDate(bundle.generatedAt)} ${formatClock24(bundle.generatedAt)}',
          style: const pw.TextStyle(fontSize: 9, color: grey),
        ),
        pw.SizedBox(height: 16),
        pw.Row(
          mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
          children: [
            stat(
              'SALES (${bundle.report.salesCount})',
              formatNaira(bundle.report.salesTotal),
            ),
            stat(
              'COST OF GOODS SOLD',
              formatNaira(bundle.report.goodsCost),
              color: red,
            ),
            stat(
              'EXPENSES (${bundle.report.expensesCount})',
              formatNaira(bundle.report.expensesTotal),
              color: red,
            ),
            stat(
              'NET PROFIT${costNote != null ? '*' : ''}',
              profitText(bundle.report.profit),
              color: (bundle.report.profit ?? 0) < 0 ? red : green,
            ),
          ],
        ),
        for (final note in [
          if (bundle.arriving > 0) arrivingNote(bundle.arriving),
          ?costNote,
          ?stockNote,
        ]) ...[
          pw.SizedBox(height: 4),
          pw.Text(note, style: const pw.TextStyle(fontSize: 8, color: grey)),
        ],
        pw.SizedBox(height: 14),
        pw.Text(
          'Payment breakdown',
          style: pw.TextStyle(fontSize: 11, fontWeight: pw.FontWeight.bold),
        ),
        pw.SizedBox(height: 4),
        pw.TableHelper.fromTextArray(
          headers: ['Method', 'Amount'],
          data: [
            for (final bucket in bundle.report.paymentBuckets)
              [bucket.method.name, formatNaira(bucket.amount)],
          ],
          headerStyle: pw.TextStyle(
            fontSize: 9,
            fontWeight: pw.FontWeight.bold,
          ),
          cellStyle: const pw.TextStyle(fontSize: 9),
          cellAlignments: {1: pw.Alignment.centerRight},
        ),
        if (bundle.report.fromCredit.isNotEmpty) ...[
          pw.SizedBox(height: 4),
          pw.Text(
            'Includes ${describeByMethod(bundle.report.fromCredit).join(', ')} from '
            'credit customers. Credit is what is still owed on these sales.',
            style: const pw.TextStyle(fontSize: 8),
          ),
        ],
        pw.SizedBox(height: 14),
        pw.Text(
          bundle.sales.length == bundle.report.salesCount
              ? 'Sales (${bundle.sales.length})'
              : 'Sales, one row per product (${bundle.sales.length})',
          style: pw.TextStyle(fontSize: 11, fontWeight: pw.FontWeight.bold),
        ),
        pw.SizedBox(height: 4),
        if (bundle.sales.isEmpty)
          pw.Text(
            'No sales in this period.',
            style: const pw.TextStyle(fontSize: 9, color: grey),
          )
        else
          pw.TableHelper.fromTextArray(
            headers: [
              'Date',
              'Product',
              'Qty',
              'Price',
              'Total',
              'Profit',
              'Method',
            ],
            data: [
              for (final sale in bundle.sales)
                [
                  formatIsoDate(sale.soldAt),
                  sale.productName,
                  formatQty(sale.qty),
                  sale.discounted
                      ? '${formatNaira(sale.unitPrice)} '
                            '(was ${formatNaira(sale.listPrice!)})'
                      : formatNaira(sale.unitPrice),
                  formatNaira(sale.total),
                  profitText(sale.profit),
                  sale.method == PaymentMethod.credit
                      ? (bundle.collected(sale)
                            ? 'credit (collected)'
                            : bundle.owedOn(sale) == 0
                            ? 'credit (still owed)'
                            : 'credit (${formatNaira(bundle.owedOn(sale))} owed)')
                      : sale.paidBy.length > 1
                      ? [
                          for (final paid in sale.paidBy.entries)
                            '${paid.key.name} ${formatNaira(paid.value)}',
                        ].join(' + ')
                      : sale.paidBy.keys.single.name,
                ],
            ],
            headerStyle: pw.TextStyle(
              fontSize: 8,
              fontWeight: pw.FontWeight.bold,
            ),
            cellStyle: const pw.TextStyle(fontSize: 8),
            cellAlignments: {
              2: pw.Alignment.centerRight,
              3: pw.Alignment.centerRight,
              4: pw.Alignment.centerRight,
              5: pw.Alignment.centerRight,
            },
          ),
        if (bundle.creditPayments.isNotEmpty) ...[
          pw.SizedBox(height: 14),
          pw.Text(
            'Credit payments (${bundle.creditPayments.length})',
            style: pw.TextStyle(fontSize: 11, fontWeight: pw.FontWeight.bold),
          ),
          pw.SizedBox(height: 4),
          pw.TableHelper.fromTextArray(
            headers: ['Date', 'Customer', 'For', 'Phone', 'Method', 'Amount'],
            data: [
              for (final (:credit, :payment) in bundle.creditPayments)
                [
                  formatIsoDate(payment.paidAt),
                  credit.customerName,
                  credit.product,
                  payment.phone,
                  payment.method.name,
                  formatNaira(payment.amount),
                ],
            ],
            headerStyle: pw.TextStyle(
              fontSize: 8,
              fontWeight: pw.FontWeight.bold,
            ),
            cellStyle: const pw.TextStyle(fontSize: 8),
            cellAlignments: {5: pw.Alignment.centerRight},
          ),
        ],
        pw.SizedBox(height: 14),
        pw.Text(
          'Expenses (${bundle.expenses.length})',
          style: pw.TextStyle(fontSize: 11, fontWeight: pw.FontWeight.bold),
        ),
        pw.SizedBox(height: 4),
        if (bundle.expenses.isEmpty)
          pw.Text(
            'No expenses in this period.',
            style: const pw.TextStyle(fontSize: 9, color: grey),
          )
        else
          pw.TableHelper.fromTextArray(
            headers: ['Date', 'Description', 'Category', 'Amount'],
            data: [
              for (final expense in bundle.expenses)
                [
                  formatIsoDate(expense.spentOn),
                  expense.description,
                  expense.category.name,
                  formatNaira(expense.amount),
                ],
            ],
            headerStyle: pw.TextStyle(
              fontSize: 8,
              fontWeight: pw.FontWeight.bold,
            ),
            cellStyle: const pw.TextStyle(fontSize: 8),
            cellAlignments: {3: pw.Alignment.centerRight},
          ),
      ],
    ),
  );

  return doc.save();
}
