import 'dart:convert';
import 'dart:typed_data';

import 'package:csv/csv.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import '../brand/brand_pdf.dart';
import '../data/data_store.dart';
import '../data/models.dart';
import '../utils/dates.dart';
import '../utils/naira.dart';

/// History's exports: a PDF and a CSV of exactly what the screen shows —
/// its dates, its type and payment filters — read a chunk at a time.
///
/// Every total in them comes from the same per-day totals the screen's
/// headers show, so the files, the screen and Reports agree; see
/// `test/history_export_test.dart`.

String _date(DateTime d) =>
    '${d.year}-${d.month.toString().padLeft(2, '0')}-'
    '${d.day.toString().padLeft(2, '0')}';

String _time(DateTime d) =>
    '${d.hour.toString().padLeft(2, '0')}:'
    '${d.minute.toString().padLeft(2, '0')}';

String _methodName(PaymentMethod method) => switch (method) {
  PaymentMethod.cash => 'Cash',
  PaymentMethod.transfer => 'Transfer',
  PaymentMethod.pos => 'POS',
  PaymentMethod.credit => 'Credit',
};

String _categoryName(ExpenseCategory category) => switch (category) {
  ExpenseCategory.delivery => 'Delivery',
  ExpenseCategory.stock => 'Stock',
  ExpenseCategory.rent => 'Rent',
  ExpenseCategory.transport => 'Transport',
  ExpenseCategory.other => 'Other',
};

/// One transaction, reduced to what the files print — small, so a long
/// range held for the PDF costs little.
class HistoryExportRow {
  const HistoryExportRow({
    required this.at,
    required this.isSale,
    required this.item,
    required this.amount,
    required this.status,
    this.method,
    this.customer,
    this.category,
  });

  factory HistoryExportRow.from(HistoryItem item) => switch (item) {
    HistorySale(:final sale, :final creditCollected) => HistoryExportRow(
      at: sale.soldAt,
      isSale: true,
      item: sale.productName,
      amount: sale.total,
      method: sale.method,
      customer: sale.method == PaymentMethod.credit ? sale.customerName : null,
      status: sale.method != PaymentMethod.credit
          ? 'Paid'
          : (creditCollected ? 'Credit collected' : 'Credit owed'),
    ),
    HistoryExpense(:final expense) => HistoryExportRow(
      at: expense.spentOn,
      isSale: false,
      item: expense.description,
      amount: expense.amount,
      category: expense.category,
      status: 'Paid',
    ),
  };

  final DateTime at;
  final bool isSale;

  /// Product name, or expense description.
  final String item;

  /// Always positive; [isSale] says which way it went.
  final int amount;

  /// Paid, Credit owed, or Credit collected.
  final String status;

  /// Sales only.
  final PaymentMethod? method;

  /// Credit sales only.
  final String? customer;

  /// Expenses only.
  final ExpenseCategory? category;
}

class HistoryExportDay {
  const HistoryExportDay(this.totals, this.rows);

  /// The same totals as the day's header on screen.
  final HistoryDay totals;
  final List<HistoryExportRow> rows;
}

/// Everything a History export prints.
class HistoryExport {
  const HistoryExport({
    required this.businessName,
    required this.rangeLabel,
    required this.window,
    required this.generatedAt,
    required this.showsSales,
    required this.showsExpenses,
    required this.days,
    this.filterLabel,
  });

  final String businessName;

  /// "This week", "1 Nov – 30 Nov" …
  final String rangeLabel;

  /// "Sales · Cash" when a type or payment filter is on.
  final String? filterLabel;

  final HistoryWindow window;
  final DateTime generatedAt;
  final bool showsSales;
  final bool showsExpenses;

  /// Newest first.
  final List<HistoryExportDay> days;

  int get sales => days.fold(0, (s, d) => s + d.totals.moneyIn);
  int get expenses => days.fold(0, (s, d) => s + d.totals.moneyOut);
  int get creditOwed => days.fold(0, (s, d) => s + d.totals.creditOwed);
  int get salesCount =>
      days.fold(0, (s, d) => s + d.rows.where((r) => r.isSale).length);
  int get expensesCount =>
      days.fold(0, (s, d) => s + d.rows.where((r) => !r.isSale).length);
}

/// Reads what [filter] shows within [window], a chunk at a time, into an
/// export. Pass the window the screen's page was worked out for, so a
/// rolling range exports exactly the rows on screen.
Future<HistoryExport> collectHistoryExport(
  DataStore store, {
  required HistoryFilter filter,
  required HistoryWindow window,
  required String businessName,
  required String rangeLabel,
  String? filterLabel,
  DateTime? generatedAt,
  int chunkSize = 500,
}) async {
  // Every row the filter matches in the window is read, so each day's
  // totals are added up here from the rows printed under it — the same
  // sums the store makes for the day header. Taking the store's totals
  // instead would let a sync that lands between chunks leave a day's
  // total counting a row the export never printed.
  // Insertion-ordered: chunks arrive newest first, so days do too.
  final days = <DateTime, _DayTally>{};
  await for (final chunk in historyChunks(
    store,
    filter,
    window: window,
    chunkSize: chunkSize,
  )) {
    for (final item in chunk.items) {
      days.putIfAbsent(localDay(item.at), _DayTally.new).add(item);
    }
  }
  return HistoryExport(
    businessName: businessName,
    rangeLabel: rangeLabel,
    filterLabel: filterLabel,
    window: window,
    generatedAt: generatedAt ?? DateTime.now(),
    showsSales: filter.includesSales,
    showsExpenses: filter.includesExpenses,
    days: [for (final MapEntry(:key, :value) in days.entries) value.done(key)],
  );
}

/// One day's rows and their running totals while an export is read.
class _DayTally {
  final rows = <HistoryExportRow>[];
  var moneyIn = 0;
  var moneyOut = 0;
  var creditOwed = 0;

  void add(HistoryItem item) {
    switch (item) {
      case HistorySale():
        moneyIn += item.amount;
        if (item.sale.method == PaymentMethod.credit && !item.creditCollected) {
          creditOwed += item.amount;
        }
      case HistoryExpense():
        moneyOut += item.amount;
    }
    rows.add(HistoryExportRow.from(item));
  }

  HistoryExportDay done(DateTime day) => HistoryExportDay(
    HistoryDay(
      day: day,
      moneyIn: moneyIn,
      moneyOut: moneyOut,
      creditOwed: creditOwed,
    ),
    rows,
  );
}

// ------------------------------------------------------------------- CSV

/// The CSV's columns, in order.
const historyCsvHeader = [
  'date',
  'time',
  'type',
  'item',
  'payment_method',
  'customer',
  'amount',
  'status',
];

/// One row per transaction, newest first, written a chunk at a time.
///
/// UTF-8 with a byte-order mark, so Excel reads names and the ₦ correctly.
/// Amounts are plain integers — no ₦, no thousands separators — so they
/// sum: sales positive, expenses negative, as the screen shows them.
/// Fields are quoted wherever they need it, so a customer called
/// "Okoro, Emeka" stays in one column. An expense has no time, because it
/// has none worth stating, and no payment method.
Future<Uint8List> buildHistoryCsv(
  DataStore store, {
  required HistoryFilter filter,
  required HistoryWindow window,
  int chunkSize = 500,
}) async {
  const converter = ListToCsvConverter(eol: '\r\n');
  final out = BytesBuilder(copy: false)
    ..add(const [0xEF, 0xBB, 0xBF])
    ..add(utf8.encode('${converter.convert([historyCsvHeader])}\r\n'));

  await for (final chunk in historyChunks(
    store,
    filter,
    window: window,
    chunkSize: chunkSize,
  )) {
    final rows = [
      for (final item in chunk.items) _csvRow(HistoryExportRow.from(item)),
    ];
    out.add(utf8.encode('${converter.convert(rows)}\r\n'));
  }
  return out.takeBytes();
}

List<Object> _csvRow(HistoryExportRow r) => [
  _date(r.at),
  r.isSale ? _time(r.at) : '',
  r.isSale ? 'Sale' : 'Expense',
  r.item,
  r.method == null ? '' : _methodName(r.method!),
  r.customer ?? '',
  r.isSale ? r.amount : -r.amount,
  r.status,
];

// ------------------------------------------------------------------- PDF

/// "30 November 2026 to 3 December 2026", "27 November 2026 15:04 to
/// 4 December 2026 15:04" — the dates an export covers, spelled out, since
/// the file outlives "This week".
String describeHistoryWindow(HistoryWindow window, DateTime generatedAt) {
  final start = window.start;
  final end = window.end;
  if (start == null) {
    return 'All dates to ${formatDayMonthYear(generatedAt)}';
  }
  if (!window.startInclusive) {
    return '${formatDayMonthYear(start)} ${_time(start)} to '
        '${formatDayMonthYear(generatedAt)} ${_time(generatedAt)}';
  }
  final last = end == null
      ? generatedAt
      : DateTime(end.year, end.month, end.day - 1);
  return localDay(start) == localDay(last)
      ? formatDayMonthYear(start)
      : '${formatDayMonthYear(start)} to ${formatDayMonthYear(last)}';
}

/// Builds the PDF on a background isolate, so a long range does not stall
/// the screen while it lays out.
///
/// Fonts are the app's bundled Inter, which has the ₦ glyph, and the brand
/// face — the same three Reports' PDF uses. [compress] is for tests, which
/// read the uncompressed file to check the ₦ is drawn by an embedded font.
Future<Uint8List> buildHistoryPdf(
  HistoryExport export, {
  required ByteData regularFont,
  required ByteData boldFont,
  required ByteData brandFont,
  bool compress = true,
}) => compute(
  _renderHistoryPdf,
  _HistoryPdfJob(export, regularFont, boldFont, brandFont, compress),
);

/// Rows kept on the same page as their day's heading.
const _keepWithHeading = 5;

class _HistoryPdfJob {
  const _HistoryPdfJob(
    this.export,
    this.regular,
    this.bold,
    this.brand,
    this.compress,
  );

  final HistoryExport export;
  final ByteData regular;
  final ByteData bold;
  final ByteData brand;
  final bool compress;
}

Future<Uint8List> _renderHistoryPdf(_HistoryPdfJob job) async {
  final export = job.export;
  final brand = pw.Font.ttf(job.brand);
  final theme = pw.ThemeData.withFont(
    base: pw.Font.ttf(job.regular),
    bold: pw.Font.ttf(job.bold),
  );

  // Reports' PDF palette, plus the credit amber from the app.
  const green = PdfColor.fromInt(0xFF0B8F4E);
  const red = PdfColor.fromInt(0xFFC62828);
  const grey = PdfColor.fromInt(0xFF666666);
  const amber = PdfColor.fromInt(0xFF8A5A12);

  pw.Widget stat(String label, String value, PdfColor color) => pw.Column(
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

  final window = export.window;
  final partialStart = window.startInclusive ? null : window.start;

  /// A day's rows as a table. Split in two — the first rows with the
  /// heading, the rest after — so column widths are fixed and both parts
  /// line up as one table.
  pw.Widget rowsTable(
    Iterable<HistoryExportRow> rows, {
    required bool header,
  }) => pw.TableHelper.fromTextArray(
    headers: header
        ? const ['Time', 'Item', 'Payment', 'Customer', 'Amount']
        : null,
    // Without headers the helper styles the first data row as one — bold
    // and centred — unless told there are none.
    headerCount: header ? 1 : 0,
    data: [
      for (final r in rows)
        [
          r.isSale ? _time(r.at) : '',
          r.item,
          r.isSale
              ? (r.method == PaymentMethod.credit
                    ? (r.status == 'Credit collected'
                          ? 'Credit (collected)'
                          : 'Credit (owed)')
                    : _methodName(r.method!))
              : 'Expense · ${_categoryName(r.category!)}',
          r.customer ?? '',
          '${r.isSale ? '+' : '-'}${formatNaira(r.amount)}',
        ],
    ],
    headerStyle: pw.TextStyle(fontSize: 8, fontWeight: pw.FontWeight.bold),
    cellStyle: const pw.TextStyle(fontSize: 8),
    columnWidths: const {
      0: pw.FixedColumnWidth(36),
      1: pw.FlexColumnWidth(3),
      2: pw.FlexColumnWidth(2),
      3: pw.FlexColumnWidth(2),
      4: pw.FixedColumnWidth(70),
    },
    cellAlignments: {4: pw.Alignment.centerRight},
  );

  final doc = pw.Document(theme: theme, compress: job.compress);
  doc.addPage(
    pw.MultiPage(
      pageFormat: PdfPageFormat.a4,
      margin: const pw.EdgeInsets.all(32),
      footer: (context) => pw.Row(
        mainAxisAlignment: pw.MainAxisAlignment.end,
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
        if (export.businessName.trim().isNotEmpty)
          pw.Text(
            export.businessName,
            style: pw.TextStyle(fontSize: 14, fontWeight: pw.FontWeight.bold),
          ),
        pw.Text(
          'Transaction history · ${export.rangeLabel}',
          style: pw.TextStyle(fontSize: 18, fontWeight: pw.FontWeight.bold),
        ),
        pw.Text(
          describeHistoryWindow(window, export.generatedAt),
          style: const pw.TextStyle(fontSize: 10),
        ),
        if (export.filterLabel != null)
          pw.Text(
            'Showing: ${export.filterLabel}',
            style: const pw.TextStyle(fontSize: 9, color: grey),
          ),
        pw.Text(
          'Generated ${_date(export.generatedAt)} '
          '${_time(export.generatedAt)}',
          style: const pw.TextStyle(fontSize: 9, color: grey),
        ),
        pw.SizedBox(height: 16),
        pw.Row(
          mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
          children: [
            if (export.showsSales)
              stat(
                'SALES (${export.salesCount})',
                formatNaira(export.sales),
                green,
              ),
            if (export.showsExpenses)
              stat(
                'EXPENSES (${export.expensesCount})',
                formatNaira(export.expenses),
                red,
              ),
            if (export.showsSales)
              stat(
                'ON CREDIT, STILL OWED',
                formatNaira(export.creditOwed),
                amber,
              ),
          ],
        ),
        if (export.showsSales && export.creditOwed > 0) ...[
          pw.SizedBox(height: 4),
          pw.Text(
            'Sales include ${formatNaira(export.creditOwed)} sold on credit '
            'and not yet collected.',
            style: const pw.TextStyle(fontSize: 8, color: grey),
          ),
        ],
        pw.SizedBox(height: 10),
        if (export.days.isEmpty)
          pw.Text(
            'No transactions for these dates and filters.',
            style: const pw.TextStyle(fontSize: 9, color: grey),
          ),
        for (final day in export.days) ...[
          // The heading travels with its first rows: kept apart, a heading
          // can sit alone at the foot of a page with its table overleaf.
          // Only the first few, so a busy day longer than a page still
          // flows on.
          pw.Inseparable(
            child: pw.Column(
              crossAxisAlignment: pw.CrossAxisAlignment.stretch,
              children: [
                pw.SizedBox(height: 10),
                pw.Row(
                  mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                  crossAxisAlignment: pw.CrossAxisAlignment.end,
                  children: [
                    pw.Text(
                      [
                        formatFullDate(day.totals.day),
                        if (partialStart != null &&
                            localDay(partialStart) == day.totals.day)
                          '(from ${_time(partialStart)})',
                      ].join(' '),
                      style: pw.TextStyle(
                        fontSize: 11,
                        fontWeight: pw.FontWeight.bold,
                      ),
                    ),
                    pw.Text(
                      [
                        if (export.showsSales)
                          'Sales ${formatNaira(day.totals.moneyIn)}',
                        if (export.showsExpenses)
                          'Expenses ${formatNaira(day.totals.moneyOut)}',
                      ].join('   '),
                      style: pw.TextStyle(
                        fontSize: 9,
                        fontWeight: pw.FontWeight.bold,
                      ),
                    ),
                  ],
                ),
                if (export.showsSales && day.totals.creditOwed > 0)
                  pw.Align(
                    alignment: pw.Alignment.centerRight,
                    child: pw.Text(
                      '${formatNaira(day.totals.creditOwed)} on credit',
                      style: const pw.TextStyle(fontSize: 8, color: amber),
                    ),
                  ),
                pw.SizedBox(height: 4),
                rowsTable(day.rows.take(_keepWithHeading), header: true),
              ],
            ),
          ),
          if (day.rows.length > _keepWithHeading)
            rowsTable(day.rows.skip(_keepWithHeading), header: false),
        ],
      ],
    ),
  );
  return doc.save();
}
