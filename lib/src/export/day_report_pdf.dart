import 'dart:typed_data';

import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import '../brand/brand_pdf.dart';
import '../data/baskets.dart';
import '../data/data_store.dart';
import '../data/models.dart';
import '../utils/dates.dart';
import '../utils/naira.dart';
import '../utils/plural.dart';
import '../utils/qty.dart';
import 'pdf_fonts.dart';

const _grey = PdfColor.fromInt(0xFF555555);
const _rule = PdfColor.fromInt(0xFFD5D5D5);

/// "Sule-Drinks-day-report-2026-12-29.pdf". The shop comes first, so that an
/// owner of two can tell their reports apart in a chat that cuts names short.
String dayReportFileName(DayReport report) {
  // Letters and digits of any script; the rest can't be trusted in a file name.
  final words = (report.business?.name ?? '')
      .replaceAll(RegExp(r"['’]"), '')
      .split(RegExp(r'[^\p{L}\p{M}\p{N}]+', unicode: true))
      .where((word) => word.isNotEmpty);
  final shop = String.fromCharCodes(words.join('-').runes.take(40));
  return [
    if (shop.isNotEmpty) shop,
    'day-report',
    '${formatIsoDate(report.history.day)}.pdf',
  ].join('-');
}

/// Builds the day report: the day page's money at the top, what is behind it,
/// and a box at the end for counting the drawer and signing by hand.
///
/// One A4 page when it fits, in slightly smaller type if that is what it
/// takes. A longer day goes over more pages: the totals stay on the first,
/// and the signing box is never split.
Future<Uint8List> buildDayReportPdf(
  DayReport report, {
  required PdfFonts fonts,
}) async {
  final doc = dayReportDocument(report, fonts: fonts);
  return doc.save();
}

/// The laid-out document behind [buildDayReportPdf].
pw.Document dayReportDocument(DayReport report, {required PdfFonts fonts}) {
  pw.Document at(double size) =>
      _DayReportPdf(report, pw.Font.ttf(fonts.brand), size).build(fonts);
  final normal = at(9.5);
  if (_pages(normal) == 1) return normal;
  final small = at(8);
  return _pages(small) == 1 ? small : normal;
}

int _pages(pw.Document doc) => doc.document.pdfPageList.pages.length;

class _DayReportPdf {
  _DayReportPdf(this.report, this.brand, this.size);

  final DayReport report;
  final pw.Font brand;

  /// The size of ordinary text; everything else follows from it.
  final double size;

  DayHistory get day => report.history;

  pw.TextStyle get _small => pw.TextStyle(fontSize: size - 1, color: _grey);
  pw.TextStyle get _bold =>
      pw.TextStyle(fontSize: size, fontWeight: pw.FontWeight.bold);

  pw.Document build(PdfFonts fonts) {
    final doc = pw.Document(
      theme: pw.ThemeData.withFont(
        base: pw.Font.ttf(fonts.regular),
        bold: pw.Font.ttf(fonts.bold),
      ),
    );
    doc.addPage(
      pw.MultiPage(
        pageFormat: PdfPageFormat.a4,
        margin: const pw.EdgeInsets.fromLTRB(32, 28, 32, 20),
        // Only checked while developing, but a very busy day is not an error.
        maxPages: 200,
        footer: _footer,
        build: (_) => [
          _header(),
          pw.Inseparable(child: _totals()),
          ..._lists(),
          pw.SizedBox(height: size * 1.4),
          pw.Inseparable(child: _drawerBox()),
        ],
      ),
    );
    return doc;
  }

  pw.Widget _header() {
    final business = report.business;
    final phone = business?.phone ?? '';
    return pw.Column(
      crossAxisAlignment: pw.CrossAxisAlignment.start,
      children: [
        pw.Row(
          crossAxisAlignment: pw.CrossAxisAlignment.start,
          children: [
            pw.Expanded(
              child: pw.Column(
                crossAxisAlignment: pw.CrossAxisAlignment.start,
                children: [
                  if (business != null)
                    pw.Text(
                      business.name,
                      maxLines: 3,
                      style: pw.TextStyle(font: brand, fontSize: size * 2),
                    ),
                  if (phone.isNotEmpty)
                    pw.Text(phone, style: pw.TextStyle(fontSize: size + 0.5)),
                ],
              ),
            ),
            pw.SizedBox(width: 20),
            pw.Column(
              crossAxisAlignment: pw.CrossAxisAlignment.end,
              children: [
                pw.Text(
                  'Daily report',
                  style: pw.TextStyle(
                    fontSize: size * 1.35,
                    fontWeight: pw.FontWeight.bold,
                  ),
                ),
                pw.Text(
                  formatFullDate(day.day),
                  style: pw.TextStyle(fontSize: size + 0.5),
                ),
                pw.Text(
                  'Created ${formatDayMonthYear(report.createdAt)}, '
                  '${formatTime(report.createdAt)}',
                  style: _small,
                ),
              ],
            ),
          ],
        ),
        pw.SizedBox(height: size * 0.7),
        if (!report.backedUp)
          pw.Container(
            width: double.infinity,
            margin: pw.EdgeInsets.only(bottom: size * 0.4),
            padding: const pw.EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            decoration: pw.BoxDecoration(border: pw.Border.all(width: 1.2)),
            child: pw.Text('Not fully backed up', style: _bold),
          ),
        if (report.arriving > 0)
          pw.Container(
            width: double.infinity,
            margin: pw.EdgeInsets.only(bottom: size * 0.4),
            padding: const pw.EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            decoration: pw.BoxDecoration(border: pw.Border.all(width: 1.2)),
            child: pw.Text(arrivingNote(report.arriving), style: _bold),
          ),
        pw.Text(
          'This report is from one phone. Sales on another phone that has not '
          'synced yet are not included.',
          style: _small,
        ),
        pw.SizedBox(height: size * 0.7),
      ],
    );
  }

  /// The day page's money, in its own words.
  pw.Widget _totals() {
    final sales = day.sales;
    final figures = day.report;
    final paidBack = sales.creditPaid.values.fold(0, (a, b) => a + b);
    String? fromCredit(PaymentMethod method) =>
        switch (figures.fromCredit[method]) {
          null => null,
          final paid => 'With ${formatNaira(paid)} from credit customers',
        };
    final profitNotes = [
      if (figures.missingCostCount > 0)
        '* Profit leaves out ${countNoun(figures.missingCostCount, 'sale')} '
            'with no buying cost saved.',
      if (figures.stockExpensesTotal > 0)
        'Stock expenses (${formatNaira(figures.stockExpensesTotal)}) are not '
            'taken off profit. The cost of goods comes off when you sell them.',
    ];

    final left = [
      _figure(
        'Sales',
        formatNaira(sales.revenue),
        countNoun(figures.salesCount, 'sale'),
      ),
      _figure(
        'Cash to expect',
        formatNaira(day.received(PaymentMethod.cash)),
        [
          ?fromCredit(PaymentMethod.cash),
          'Before any expenses paid in cash',
        ].join('\n'),
      ),
      _figure(
        'Transfer',
        formatNaira(day.received(PaymentMethod.transfer)),
        fromCredit(PaymentMethod.transfer),
      ),
      _figure(
        'POS',
        formatNaira(day.received(PaymentMethod.pos)),
        fromCredit(PaymentMethod.pos),
      ),
    ];
    final right = [
      _figure(
        'Sold on credit',
        formatNaira(day.soldOnCredit),
        day.soldOnCredit == 0
            ? null
            : day.stillOwed == 0
            ? 'All paid now'
            : '${formatNaira(day.stillOwed)} still owed now',
      ),
      _figure(
        'Credit paid back',
        formatNaira(paidBack),
        sales.creditPayments == 0
            ? null
            : countNoun(sales.creditPayments, 'payment'),
      ),
      _figure(
        'Expenses',
        formatNaira(figures.expensesTotal),
        figures.expensesCount == 0
            ? null
            : countNoun(figures.expensesCount, 'item'),
      ),
      _figure(
        'Profit after expenses',
        '${profitText(figures.profit)}'
            '${figures.profit != null && figures.missingCostCount > 0 ? '*' : ''}',
      ),
    ];
    return pw.Container(
      decoration: const pw.BoxDecoration(
        border: pw.Border(top: pw.BorderSide(width: 1.5)),
      ),
      child: pw.Column(
        crossAxisAlignment: pw.CrossAxisAlignment.start,
        children: [
          pw.Row(
            crossAxisAlignment: pw.CrossAxisAlignment.start,
            children: [
              pw.Expanded(child: pw.Column(children: left)),
              pw.SizedBox(width: 24),
              pw.Expanded(child: pw.Column(children: right)),
            ],
          ),
          for (final note in profitNotes)
            pw.Padding(
              padding: const pw.EdgeInsets.only(top: 3),
              child: pw.Text(note, style: _small),
            ),
        ],
      ),
    );
  }

  pw.Widget _figure(String label, String amount, [String? caption]) =>
      pw.Container(
        padding: pw.EdgeInsets.symmetric(vertical: size * 0.45),
        decoration: const pw.BoxDecoration(
          border: pw.Border(bottom: pw.BorderSide(color: _rule, width: 0.7)),
        ),
        child: pw.Row(
          crossAxisAlignment: pw.CrossAxisAlignment.start,
          children: [
            pw.Expanded(
              child: pw.Column(
                crossAxisAlignment: pw.CrossAxisAlignment.start,
                children: [
                  pw.Text(label, style: pw.TextStyle(fontSize: size)),
                  if (caption != null) pw.Text(caption, style: _small),
                ],
              ),
            ),
            pw.SizedBox(width: 8),
            pw.Text(
              amount,
              style: pw.TextStyle(
                fontSize: size + 2.5,
                fontWeight: pw.FontWeight.bold,
              ),
            ),
          ],
        ),
      );

  List<pw.Widget> _lists() {
    final products = day.sales.groups;
    // Said in one line, so a quiet day isn't a page of empty tables, and a
    // missing list never looks like one that was left out.
    final none = [
      if (products.isEmpty) 'products sold',
      if (report.creditSales.isEmpty) 'credit sales',
      if (report.creditPayments.isEmpty) 'credit payments',
      if (report.expenses.isEmpty) 'expenses',
      if (report.stockChanges.isEmpty) 'stock changes',
      if (report.deletedSales.isEmpty) 'deleted sales',
    ];
    return [
      ..._table(
        'Products sold',
        const [
          _Col('Product', flex: 5),
          _Col('Qty', right: true),
          _Col('Sales', right: true),
          _Col('Amount', flex: 2, right: true),
        ],
        [
          for (final group in products)
            [
              group.productName,
              formatQty(group.qty),
              '${group.entries.length}',
              formatNaira(group.revenue),
            ],
        ],
      ),
      ..._table(
        'Credit sales',
        const [
          _Col('Customer', flex: 3),
          _Col('Product', flex: 4),
          _Col('Qty', right: true),
          _Col('On credit', flex: 2, right: true),
          _Col('Still owed now', flex: 2, right: true),
        ],
        [
          for (final (:products, :customer, :onCredit, :owed)
              in report.creditSales)
            [
              customer,
              // A basket's quantities go with its names: they can be cartons
              // and bottles, which don't add up.
              if (products.length == 1)
                products.single.productName
              else
                basketTitle([
                  for (final sale in products)
                    '${sale.productName} × ${formatQty(sale.qty)}',
                ]),
              if (products.length == 1) formatQty(products.single.qty) else '',
              formatNaira(onCredit),
              formatNaira(owed),
            ],
        ],
      ),
      ..._table(
        'Credit payments',
        const [
          _Col('Customer', flex: 5),
          _Col('Paid by', flex: 2),
          _Col('Amount', flex: 2, right: true),
        ],
        [
          for (final (:credit, :payment) in report.creditPayments)
            [
              credit.customerName,
              paymentMethodLabel(payment.method),
              formatNaira(payment.amount),
            ],
        ],
      ),
      ..._table(
        'Expenses',
        const [
          _Col('Description', flex: 7),
          _Col('Amount', flex: 2, right: true),
        ],
        [
          for (final expense in report.expenses)
            [expense.description, formatNaira(expense.amount)],
        ],
      ),
      ..._table(
        'Stock changes',
        const [
          _Col('Product', flex: 5),
          _Col('What happened', flex: 3),
          _Col('Qty', right: true),
        ],
        [
          for (final event in report.stockChanges)
            [
              event.productName,
              event.label,
              '${event.delta < 0 ? '-' : '+'}${formatQty(event.delta.abs())}',
            ],
        ],
      ),
      ..._table(
        'Deleted sales (not counted in any total)',
        const [
          _Col('Product', flex: 4),
          _Col('Qty', right: true),
          _Col('Sold', flex: 2),
          _Col('Deleted', flex: 2),
          _Col('Amount', flex: 2, right: true),
        ],
        [
          for (final (:sale, :deletedAt) in report.deletedSales)
            [
              sale.productName,
              formatQty(sale.qty),
              _when(sale.soldAt),
              deletedAt == null ? 'Not known' : _when(deletedAt),
              formatNaira(sale.total),
            ],
        ],
      ),
      if (none.isNotEmpty)
        pw.Padding(
          padding: pw.EdgeInsets.only(top: size),
          child: pw.Text(
            'None on this day: ${none.join(', ')}.',
            style: _small,
          ),
        ),
    ];
  }

  /// "2:14 PM", with the date when it wasn't on the report's day.
  String _when(DateTime at) => startOfToday(at) == day.day
      ? formatTime(at)
      : '${formatDayMonthYear(at)}, ${formatTime(at)}';

  /// A heading and its table, or nothing when there are no [rows]. The first
  /// row comes with the heading, so a heading is never left alone at the
  /// bottom of a page.
  List<pw.Widget> _table(
    String title,
    List<_Col> cols,
    List<List<String>> rows,
  ) {
    if (rows.isEmpty) return const [];
    pw.Widget table(Iterable<List<String>> rows, {bool head = false}) =>
        pw.Table(
          columnWidths: {
            for (final (i, col) in cols.indexed)
              i: pw.FlexColumnWidth(col.flex.toDouble()),
          },
          children: [
            if (head)
              _row(cols, [for (final col in cols) col.label], head: true),
            for (final row in rows) _row(cols, row),
          ],
        );
    return [
      pw.Inseparable(
        child: pw.Column(
          crossAxisAlignment: pw.CrossAxisAlignment.start,
          children: [
            pw.SizedBox(height: size * 1.1),
            pw.Text(
              title,
              style: pw.TextStyle(
                fontSize: size + 1,
                fontWeight: pw.FontWeight.bold,
              ),
            ),
            table(rows.take(1), head: true),
          ],
        ),
      ),
      if (rows.length > 1) table(rows.skip(1)),
    ];
  }

  pw.TableRow _row(List<_Col> cols, List<String> cells, {bool head = false}) =>
      pw.TableRow(
        decoration: const pw.BoxDecoration(
          border: pw.Border(bottom: pw.BorderSide(color: _rule, width: 0.6)),
        ),
        children: [
          for (final (i, col) in cols.indexed)
            pw.Padding(
              padding: pw.EdgeInsets.fromLTRB(
                i == 0 ? 0 : 8,
                size * 0.28,
                i == cols.length - 1 ? 0 : 8,
                size * 0.28,
              ),
              child: pw.Text(
                cells[i],
                // A row has to fit on a page, whatever was typed.
                maxLines: 4,
                textAlign: col.right ? pw.TextAlign.right : pw.TextAlign.left,
                style: head
                    ? _small.copyWith(fontWeight: pw.FontWeight.bold)
                    : pw.TextStyle(fontSize: size),
              ),
            ),
        ],
      );

  /// Filled in by hand. Spells the sum out, so staff can follow it.
  pw.Widget _drawerBox() {
    final rowGap = pw.SizedBox(height: 7);
    pw.Widget line() => pw.Container(
      height: 15,
      decoration: const pw.BoxDecoration(
        border: pw.Border(bottom: pw.BorderSide(width: 0.9)),
      ),
    );
    pw.Widget step(
      String sign,
      String label, {
      String? hint,
      String? amount,
      bool strong = false,
    }) => pw.Row(
      crossAxisAlignment: pw.CrossAxisAlignment.end,
      children: [
        pw.SizedBox(width: 14, child: pw.Text(sign, style: _bold)),
        pw.Expanded(
          child: pw.RichText(
            text: pw.TextSpan(
              text: label,
              style: strong ? _bold : pw.TextStyle(fontSize: size),
              children: [
                if (hint != null) pw.TextSpan(text: '  $hint', style: _small),
              ],
            ),
          ),
        ),
        pw.SizedBox(width: 12),
        pw.SizedBox(
          width: 150,
          child: amount != null
              ? pw.Text(amount, textAlign: pw.TextAlign.right, style: _bold)
              : pw.Row(
                  crossAxisAlignment: pw.CrossAxisAlignment.end,
                  children: [
                    pw.Text('₦ ', style: _bold),
                    pw.Expanded(child: line()),
                  ],
                ),
        ),
      ],
    );
    pw.Widget sign(String label) => pw.Expanded(
      child: pw.Row(
        crossAxisAlignment: pw.CrossAxisAlignment.end,
        children: [
          pw.Text('$label  ', style: _bold),
          pw.Expanded(child: line()),
        ],
      ),
    );
    return pw.Container(
      padding: const pw.EdgeInsets.fromLTRB(12, 9, 12, 12),
      decoration: pw.BoxDecoration(border: pw.Border.all(width: 1.2)),
      child: pw.Column(
        crossAxisAlignment: pw.CrossAxisAlignment.start,
        children: [
          pw.Text(
            'Count the cash drawer',
            style: pw.TextStyle(
              fontSize: size + 1,
              fontWeight: pw.FontWeight.bold,
            ),
          ),
          rowGap,
          step(
            '',
            'Cash to expect',
            amount: formatNaira(day.received(PaymentMethod.cash)),
          ),
          rowGap,
          step(
            '+',
            'Opening cash',
            hint: 'in the drawer before the first sale',
          ),
          rowGap,
          step('−', 'Cash paid out', hint: 'expenses paid from the drawer'),
          rowGap,
          step('=', 'Cash that should be in the drawer', strong: true),
          pw.SizedBox(height: 11),
          step('', 'Cash counted'),
          rowGap,
          step(
            '',
            'Difference',
            hint: 'cash counted − cash that should be in the drawer',
            strong: true,
          ),
          pw.SizedBox(height: 14),
          pw.Row(
            children: [
              sign('Staff name'),
              pw.SizedBox(width: 20),
              sign('Signature'),
            ],
          ),
        ],
      ),
    );
  }

  pw.Widget _footer(pw.Context context) => pw.Padding(
    padding: const pw.EdgeInsets.only(top: 8),
    child: pw.Row(
      children: [
        brandMarkPdf(size: 9, color: _grey),
        pw.SizedBox(width: 4),
        pw.Text('Made with ProsperFlow', style: _small),
        pw.Spacer(),
        pw.Text(
          'Page ${context.pageNumber} of ${context.pagesCount}',
          style: _small,
        ),
      ],
    ),
  );
}

/// A column of a table: its heading, its share of the width, and its side.
class _Col {
  const _Col(this.label, {this.flex = 1, this.right = false});

  final String label;
  final int flex;
  final bool right;
}
