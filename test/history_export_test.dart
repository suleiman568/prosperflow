import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:csv/csv.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:prosperflow/src/auth/auth_service.dart';
import 'package:prosperflow/src/data/app_scope.dart';
import 'package:prosperflow/src/data/data_store.dart';
import 'package:prosperflow/src/data/memory_store.dart';
import 'package:prosperflow/src/data/models.dart';
import 'package:prosperflow/src/export/history_export.dart';
import 'package:prosperflow/src/export/share_export.dart';
import 'package:prosperflow/src/screens/history/history_screen.dart';
import 'package:prosperflow/src/sync/sync_engine.dart';
import 'package:prosperflow/src/telemetry/error_reporter.dart';
import 'package:prosperflow/src/utils/dates.dart';
import 'package:prosperflow/src/utils/naira.dart';

import 'first_sync_restore_test.dart' show StubSyncEngine;
import 'history_reconciliation_test.dart'
    show HistoryLedger, openDriftLedger, openMemoryLedger;

/// History's PDF and CSV must agree with the screen they were exported from
/// and with Reports. These hold them to it.
///
/// "On screen" is the day headers: every total in an export is built from
/// the same per-day totals. Reports is read through the store calls the
/// Reports screen itself uses.

const _everything = 1 << 20;

ByteData _font(String file) =>
    ByteData.view(File('assets/fonts/$file').readAsBytesSync().buffer);

/// The CSV's body rows, every field as written. Checks the byte-order mark
/// and the header on the way.
List<List<String>> _csvRows(Uint8List bytes) {
  expect(bytes.take(3), [0xEF, 0xBB, 0xBF], reason: 'UTF-8 byte-order mark');
  final table = const CsvToListConverter(
    eol: '\r\n',
    shouldParseNumbers: false,
  ).convert<String>(utf8.decode(bytes.sublist(3)));
  // A trailing line break leaves one empty row behind.
  final rows = [
    for (final row in table)
      if (!(row.length == 1 && row.single.isEmpty)) row,
  ];
  expect(rows.first, historyCsvHeader);
  return rows.skip(1).toList();
}

/// A ledger that changes under an export, the way a sync can: the next
/// slice read runs [afterNextSlice] once it has been answered.
class _SyncsBetweenChunks extends MemoryStore {
  _SyncsBetweenChunks({super.expenses});

  Future<void> Function()? afterNextSlice;

  @override
  Future<HistoryPage> historySlice(
    HistoryFilter filter, {
    required HistoryWindow window,
    required int limit,
    HistoryCursor? after,
  }) async {
    final slice = await super.historySlice(
      filter,
      window: window,
      limit: limit,
      after: after,
    );
    final change = afterNextSlice;
    afterNextSlice = null;
    await change?.call();
    return slice;
  }
}

/// Whether pdftotext can be run here. Asks the tool itself rather than
/// `which`, which Windows doesn't have.
bool _hasPdftotext() {
  try {
    return Process.runSync('pdftotext', ['-v']).exitCode == 0;
  } on ProcessException {
    return false;
  }
}

int _amount(List<String> row) {
  final text = row[6];
  // Plain integer: no ₦, no separators, so a spreadsheet can sum it.
  expect(text, matches(RegExp(r'^-?\d+$')), reason: 'amount "$text"');
  return int.parse(text);
}

int _csvSales(List<List<String>> rows) =>
    rows.where((r) => r[2] == 'Sale').fold(0, (s, r) => s + _amount(r));
int _csvExpenses(List<List<String>> rows) =>
    -rows.where((r) => r[2] == 'Expense').fold(0, (s, r) => s + _amount(r));
int _csvOwed(List<List<String>> rows) => rows
    .where((r) => r[2] == 'Sale' && r[7] == 'Credit owed')
    .fold(0, (s, r) => s + _amount(r));

int _headerSales(HistoryPage p) => p.days.fold(0, (s, d) => s + d.moneyIn);
int _headerExpenses(HistoryPage p) => p.days.fold(0, (s, d) => s + d.moneyOut);
int _headerOwed(HistoryPage p) => p.days.fold(0, (s, d) => s + d.creditOwed);

int _bucket(ReportData r, PaymentMethod m) =>
    r.paymentBuckets.firstWhere((b) => b.method == m).amount;

/// Each row as (when, sale or expense, amount): enough to tell order,
/// skipped rows and repeated rows apart.
List<(DateTime, bool, int)> _shapeOf(HistoryExport e) => [
  for (final day in e.days)
    for (final r in day.rows) (r.at, r.isSale, r.amount),
];

List<(DateTime, bool, int)> _shapeOfPage(HistoryPage p) => [
  for (final i in p.items) (i.at, i is HistorySale, i.amount),
];

void main() {
  for (final (name, open) in [
    ('DriftStore', openDriftLedger),
    ('MemoryStore', openMemoryLedger),
  ]) {
    group('$name: exports equal the screen and Reports', () {
      late DataStore store;

      setUp(() async {
        store = await open(HistoryLedger.generate(DateTime.now()));
      });

      Future<HistoryPage> screen(HistoryFilter filter) async {
        final page = await store.watchHistory(filter, limit: _everything).first;
        expect(page.hasMore, isFalse);
        return page;
      }

      // Small chunks, so every export here crosses many chunk boundaries.
      Future<HistoryExport> pdfData(
        HistoryPage page,
        HistoryFilter filter, {
        int chunkSize = 37,
      }) => collectHistoryExport(
        store,
        filter: filter,
        window: page.window,
        businessName: 'Ada Stores',
        rangeLabel: 'test',
        chunkSize: chunkSize,
      );

      Future<Uint8List> csvBytes(
        HistoryPage page,
        HistoryFilter filter, {
        int chunkSize = 37,
      }) => buildHistoryCsv(
        store,
        filter: filter,
        window: page.window,
        chunkSize: chunkSize,
      );

      test('PDF and CSV totals equal the day headers on screen, for every '
          'range and filter', () async {
        final today = startOfToday(DateTime.now());
        for (final range in [
          for (final p in HistoryPreset.values) PresetRange(p),
          CustomRange(
            DateTime(today.year, today.month, today.day - 12),
            DateTime(today.year, today.month, today.day - 2),
          ),
        ]) {
          for (final filter in [
            HistoryFilter(range: range),
            HistoryFilter(type: HistoryType.sales, range: range),
            HistoryFilter(type: HistoryType.expenses, range: range),
            for (final m in PaymentMethod.values)
              HistoryFilter(method: m, range: range),
          ]) {
            final page = await screen(filter);
            final export = await pdfData(page, filter);
            final csv = _csvRows(await csvBytes(page, filter));
            final why = '$filter';

            expect(export.sales, _headerSales(page), reason: why);
            expect(export.expenses, _headerExpenses(page), reason: why);
            expect(export.creditOwed, _headerOwed(page), reason: why);
            expect(
              {
                for (final d in export.days)
                  d.totals.day: (
                    d.totals.moneyIn,
                    d.totals.moneyOut,
                    d.totals.creditOwed,
                  ),
              },
              {
                for (final d in page.days)
                  d.day: (d.moneyIn, d.moneyOut, d.creditOwed),
              },
              reason: why,
            );
            expect(_shapeOf(export), _shapeOfPage(page), reason: why);

            expect(csv, hasLength(page.items.length), reason: why);
            expect(_csvSales(csv), _headerSales(page), reason: why);
            expect(_csvExpenses(csv), _headerExpenses(page), reason: why);
            expect(_csvOwed(csv), _headerOwed(page), reason: why);
          }
        }
      });

      for (final (preset, period) in [
        (HistoryPreset.thisWeek, ReportPeriod.week),
        (HistoryPreset.thisMonth, ReportPeriod.month),
        (HistoryPreset.allTime, ReportPeriod.all),
      ]) {
        test('${preset.name}: PDF and CSV equal Reports ${period.name}, '
            'every line', () async {
          final report = await store.watchReport(period).first;

          final filter = HistoryFilter(range: PresetRange(preset));
          final page = await screen(filter);
          final export = await pdfData(page, filter);
          final csv = _csvRows(await csvBytes(page, filter));

          expect(export.sales, report.salesTotal);
          expect(export.expenses, report.expensesTotal);
          expect(export.creditOwed, _bucket(report, PaymentMethod.credit));
          expect(export.salesCount, report.salesCount);
          expect(export.expensesCount, report.expensesCount);
          expect(_csvSales(csv), report.salesTotal);
          expect(_csvExpenses(csv), report.expensesTotal);
          expect(_csvOwed(csv), _bucket(report, PaymentMethod.credit));

          for (final method in PaymentMethod.values) {
            final f = HistoryFilter(method: method, range: PresetRange(preset));
            final p = await screen(f);
            expect(
              (await pdfData(p, f)).sales,
              _bucket(report, method),
              reason: 'PDF ${method.name}',
            );
            expect(
              _csvSales(_csvRows(await csvBytes(p, f))),
              _bucket(report, method),
              reason: 'CSV ${method.name}',
            );
          }
        });
      }

      test('today: equals Sales History for Today and the dashboard', () async {
        const filter = HistoryFilter(range: PresetRange(HistoryPreset.today));
        final page = await screen(filter);
        final export = await pdfData(page, filter);
        final csv = _csvRows(await csvBytes(page, filter));

        final revenue = (await store.watchTodayHistory().first).revenue;
        expect(export.sales, revenue);
        expect(_csvSales(csv), revenue);
        expect(export.sales, (await store.watchTodayStats().first).total);
      });

      test('reading in chunks neither skips nor repeats a row', () async {
        const filter = HistoryFilter();
        final page = await screen(filter);

        // Includes a sale and an expense in the same second, so a chunk
        // boundary can fall between two rows with the same time.
        for (final size in [1, 2, 7, 500]) {
          expect(
            _shapeOf(await pdfData(page, filter, chunkSize: size)),
            _shapeOfPage(page),
            reason: 'chunks of $size',
          );
        }
        final one = await csvBytes(page, filter, chunkSize: 1);
        final many = await csvBytes(page, filter, chunkSize: 500);
        expect(one, many, reason: 'CSV identical however it is chunked');
      });

      test('a rolling range exports the window the screen loaded, even '
          'after it has moved on', () async {
        const filter = HistoryFilter(
          range: PresetRange(HistoryPreset.thisWeek),
        );
        final page = await screen(filter);
        final export = await pdfData(page, filter);

        expect(export.window.start, page.window.start);
        expect(export.sales, _headerSales(page));
      });
    });
  }

  group('CSV format', () {
    final day = DateTime(2026, 11, 30);
    const tricky = Product(
      id: 'p1',
      name: 'Palm Oil, 25L "Premium"',
      unit: 'bottles',
      stock: 9,
      buyPrice: 6800,
      sellPrice: 9200,
    );

    Future<List<List<String>>> exportOf(MemoryStore store) async {
      final page = await store
          .watchHistory(const HistoryFilter(), limit: _everything)
          .first;
      return _csvRows(
        await buildHistoryCsv(
          store,
          filter: const HistoryFilter(),
          window: page.window,
        ),
      );
    }

    test('one row per transaction, in the agreed columns', () async {
      final rows = await exportOf(
        MemoryStore(
          products: [tricky],
          sales: [
            Sale(
              id: 's1',
              productId: 'p1',
              productName: tricky.name,
              qty: 2,
              unitPrice: 9200,
              total: 18400,
              method: PaymentMethod.credit,
              fulfilment: Fulfilment.walkIn,
              customerName: 'Okoro, Emeka "Big Man"\nStall 4',
              soldAt: DateTime(2026, 11, 30, 14, 5),
            ),
            Sale(
              id: 's2',
              productId: 'p1',
              productName: tricky.name,
              qty: 1,
              unitPrice: 9200,
              total: 9200,
              method: PaymentMethod.cash,
              fulfilment: Fulfilment.walkIn,
              soldAt: DateTime(2026, 11, 30, 9, 30),
            ),
          ],
          expenses: [
            Expense(
              id: 'e1',
              description: 'Delivery, Lagos',
              amount: 8500,
              category: ExpenseCategory.delivery,
              spentOn: day,
            ),
          ],
          credits: [
            Credit(
              saleId: 's1',
              customerName: 'Okoro, Emeka "Big Man"\nStall 4',
              amount: 18400,
              product: 'Palm Oil × 2',
              status: CreditStatus.owed,
              soldAt: DateTime(2026, 11, 30, 14, 5),
            ),
          ],
        ),
      );

      expect(rows, [
        // Commas, quotes and a line break in one field: still one field.
        [
          '2026-11-30',
          '14:05',
          'Sale',
          'Palm Oil, 25L "Premium"',
          'Credit',
          'Okoro, Emeka "Big Man"\nStall 4',
          '18400',
          'Credit owed',
        ],
        [
          '2026-11-30',
          '09:30',
          'Sale',
          'Palm Oil, 25L "Premium"',
          'Cash',
          '',
          '9200',
          'Paid',
        ],
        // An expense: no time worth stating, no payment method, negative.
        [
          '2026-11-30',
          '',
          'Expense',
          'Delivery, Lagos',
          '',
          '',
          '-8500',
          'Paid',
        ],
      ]);
    });

    test(
      'nothing to export still gives a header a spreadsheet can open',
      () async {
        expect(await exportOf(MemoryStore()), isEmpty);
      },
    );

    test('names are UTF-8, so the ₦ and accents survive', () async {
      final bytes = await buildHistoryCsv(
        MemoryStore(
          expenses: [
            Expense(
              id: 'e',
              description: 'Generator — ₦ fuel, Ọ̀yọ́',
              amount: 1,
              category: ExpenseCategory.other,
              spentOn: day,
            ),
          ],
        ),
        filter: const HistoryFilter(),
        window: const HistoryWindow(),
      );

      expect(_csvRows(bytes).single[3], 'Generator — ₦ fuel, Ọ̀yọ́');
    });
  });

  group('PDF', () {
    final day = DateTime(2026, 11, 30);

    Future<HistoryExport> sample() async {
      final store = MemoryStore(
        products: const [
          Product(
            id: 'p1',
            name: 'Palm Oil (25L)',
            unit: 'bottles',
            stock: 9,
            buyPrice: 6800,
            sellPrice: 9200,
          ),
        ],
        sales: [
          Sale(
            id: 's1',
            productId: 'p1',
            productName: 'Palm Oil (25L)',
            qty: 2,
            unitPrice: 9200,
            total: 18400,
            method: PaymentMethod.credit,
            fulfilment: Fulfilment.walkIn,
            customerName: 'Chioma',
            soldAt: DateTime(2026, 11, 30, 14, 5),
          ),
          Sale(
            id: 's2',
            productId: 'p1',
            productName: 'Palm Oil (25L)',
            qty: 1,
            unitPrice: 9200,
            total: 9200,
            method: PaymentMethod.cash,
            fulfilment: Fulfilment.walkIn,
            soldAt: DateTime(2026, 11, 30, 9, 30),
          ),
        ],
        expenses: [
          Expense(
            id: 'e1',
            description: 'Delivery Cost',
            amount: 8500,
            category: ExpenseCategory.delivery,
            spentOn: day,
          ),
        ],
        credits: [
          Credit(
            saleId: 's1',
            customerName: 'Chioma',
            amount: 18400,
            product: 'Palm Oil × 2',
            status: CreditStatus.owed,
            soldAt: DateTime(2026, 11, 30, 14, 5),
          ),
        ],
      );
      final filter = HistoryFilter(range: CustomRange(day, day));
      final page = await store.watchHistory(filter, limit: _everything).first;
      return collectHistoryExport(
        store,
        filter: filter,
        window: page.window,
        businessName: 'Ada Stores',
        rangeLabel: '30 Nov',
        generatedAt: DateTime(2026, 12, 4, 9, 15),
      );
    }

    Future<Uint8List> pdf(HistoryExport export, {bool compress = true}) =>
        buildHistoryPdf(
          export,
          regularFont: _font('Inter-Regular.ttf'),
          boldFont: _font('Inter-Bold.ttf'),
          brandFont: _font('FamiljenGrotesk-SemiBold.ttf'),
          compress: compress,
        );

    test('is a real PDF', () async {
      final bytes = await pdf(await sample());

      expect(String.fromCharCodes(bytes.take(5)), '%PDF-');
      expect(bytes.length, greaterThan(10 * 1024), reason: 'fonts embedded');
    });

    test('draws the ₦ with an embedded font that has it', () async {
      // A font without the glyph draws nothing for ₦ — "₦27,600" reads
      // "27,600" — and the file then maps no glyph to U+20A6. The embedded
      // font's character map does, uncompressed, only when it can draw it.
      final bytes = await pdf(await sample(), compress: false);
      final text = latin1.decode(bytes);

      expect(text, contains('/FontFile2'), reason: 'TrueType embedded');
      expect(text, contains('<20A6>'), reason: 'a glyph mapped to ₦');
    });

    test("reads back with the business, the dates, the totals and each day's "
        'rows', () async {
      final export = await sample();
      final dir = await Directory.systemTemp.createTemp('history_pdf');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/h.pdf')
        ..writeAsBytesSync(await pdf(export));
      final text =
          (await Process.run('pdftotext', ['-layout', file.path, '-'])).stdout
              as String;

      expect(text, contains('Ada Stores'));
      expect(text, contains('Transaction history · 30 Nov'));
      expect(text, contains('30 November 2026'));
      // The summary: exactly the export's totals.
      expect(text, contains(formatNaira(export.sales)));
      expect(export.sales, 18400 + 9200);
      expect(text, contains(formatNaira(export.expenses)));
      expect(text, contains(formatNaira(export.creditOwed)));
      expect(text, contains('Sales include ₦18,400 sold on credit'));
      // The day and its rows: time, item, payment, customer, amount.
      expect(text, contains(formatFullDate(day)));
      expect(text, contains('Sales ₦27,600'));
      expect(text, contains('₦18,400 on credit'));
      expect(text, contains('14:05'));
      expect(text, contains('Credit (owed)'));
      expect(text, contains('Chioma'));
      expect(text, contains('+₦18,400'));
      expect(text, contains('Expense · Delivery'));
      expect(text, contains('-₦8,500'));
    }, skip: _hasPdftotext() ? false : 'pdftotext is not installed here');

    test('a sync landing between chunks never leaves a day total '
        'disagreeing with the rows printed under it', () async {
      final day = DateTime(2026, 11, 30);
      Expense expense(String id, int hour, int amount) => Expense(
        id: id,
        description: 'Fuel $id',
        amount: amount,
        category: ExpenseCategory.transport,
        spentOn: day.add(Duration(hours: hour)),
      );
      // Read one row per chunk; after the first, sync deletes an expense
      // from the same day that hasn't been read yet, and adds another.
      final store = _SyncsBetweenChunks(
        expenses: [expense('e3', 18, 3000), expense('e2', 12, 2000)],
      );
      final filter = HistoryFilter(range: CustomRange(day, day));
      final page = await store.historySlice(
        filter,
        window: resolveHistoryRange(filter.range, DateTime(2026, 12, 4)),
        limit: _everything,
      );
      store.afterNextSlice = () async {
        await store.deleteExpense('e2');
        await store.addExpense(
          description: 'Late',
          amount: 700,
          category: ExpenseCategory.transport,
          spentOn: day.add(const Duration(hours: 9)),
        );
      };
      final export = await collectHistoryExport(
        store,
        filter: filter,
        window: page.window,
        businessName: 'Ada Stores',
        rangeLabel: '30 Nov',
        chunkSize: 1,
      );

      final printed = export.days.single;
      expect(
        printed.totals.moneyOut,
        printed.rows.fold(0, (s, r) => s + r.amount),
      );
      expect(export.expenses, printed.totals.moneyOut);
    });

    test('a day longer than a page still lays out, every row in it', () async {
      // The heading is kept together with the day's first rows; the rest
      // must still flow across pages rather than fail to fit.
      final busy = DateTime(2026, 11, 30);
      final store = MemoryStore(
        products: const [
          Product(
            id: 'p1',
            name: 'Pure Water (sachet)',
            unit: 'bags',
            stock: 999,
            buyPrice: 200,
            sellPrice: 300,
          ),
        ],
        sales: [
          for (var i = 0; i < 150; i++)
            Sale(
              id: 's${i.toString().padLeft(3, '0')}',
              productId: 'p1',
              productName: 'Pure Water (sachet)',
              qty: 1,
              unitPrice: 300 + i,
              total: 300 + i,
              method: PaymentMethod.cash,
              fulfilment: Fulfilment.walkIn,
              soldAt: DateTime(2026, 11, 30, 6).add(Duration(minutes: i * 5)),
            ),
        ],
      );
      final filter = HistoryFilter(range: CustomRange(busy, busy));
      final page = await store.watchHistory(filter, limit: _everything).first;
      final export = await collectHistoryExport(
        store,
        filter: filter,
        window: page.window,
        businessName: 'Ada Stores',
        rangeLabel: '30 Nov',
      );
      final bytes = await pdf(export);

      expect(String.fromCharCodes(bytes.take(5)), '%PDF-');
      expect(export.salesCount, 150);
      if (!_hasPdftotext()) return;
      final dir = await Directory.systemTemp.createTemp('history_busy');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/b.pdf')..writeAsBytesSync(bytes);
      final text =
          (await Process.run('pdftotext', ['-layout', file.path, '-'])).stdout
              as String;
      // First and last of the day, and more than one page between them.
      expect(text, contains('+₦300'));
      expect(text, contains('+₦449'));
      expect(text, contains('page 3/'));
    });

    test('a rolling range says when its first day starts', () async {
      final start = DateTime(2026, 11, 27, 15, 4);
      expect(
        describeHistoryWindow(
          HistoryWindow(start: start, startInclusive: false),
          DateTime(2026, 12, 4, 15, 4),
        ),
        '27 November 2026 15:04 to 4 December 2026 15:04',
      );
      expect(
        describeHistoryWindow(
          HistoryWindow(start: day, end: DateTime(2026, 12, 1)),
          DateTime(2026, 12, 4),
        ),
        '30 November 2026',
      );
    });
  });

  group('History export UI', () {
    tearDown(() => debugExportHandler = null);

    MemoryStore ledger() {
      final today = startOfToday(DateTime.now());
      const palm = Product(
        id: 'p1',
        name: 'Palm Oil (25L)',
        unit: 'bottles',
        stock: 9,
        buyPrice: 6800,
        sellPrice: 9200,
      );
      Sale sale(String id, int total, PaymentMethod m, int hour) => Sale(
        id: id,
        productId: 'p1',
        productName: palm.name,
        qty: 1,
        unitPrice: total,
        total: total,
        method: m,
        fulfilment: Fulfilment.walkIn,
        customerName: m == PaymentMethod.credit ? 'Chioma' : null,
        soldAt: DateTime(today.year, today.month, today.day, hour),
      );
      return MemoryStore(
        products: [palm],
        sales: [
          sale('s1', 9200, PaymentMethod.cash, 0),
          sale('s2', 18400, PaymentMethod.credit, 0),
          sale('s3', 6000, PaymentMethod.pos, 0),
        ],
        expenses: [
          Expense(
            id: 'e1',
            description: 'Delivery Cost',
            amount: 8500,
            category: ExpenseCategory.delivery,
            spentOn: today,
          ),
        ],
      );
    }

    Future<void> pump(
      WidgetTester tester,
      MemoryStore store, {
      SyncEngine? sync,
      bool settle = true,
    }) async {
      tester.view.physicalSize = const Size(390, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        AppScope(
          store: store,
          auth: FakeAuthService(signedIn: true),
          sync: sync ?? NoopSyncEngine(),
          reporter: const NoopErrorReporter(),
          child: const MaterialApp(home: HistoryScreen()),
        ),
      );
      // The restoring spinner never settles.
      settle ? await tester.pumpAndSettle() : await tester.pump();
    }

    testWidgets('the export button opens the same sheet as Reports', (
      tester,
    ) async {
      await pump(tester, ledger());

      await tester.tap(find.byTooltip('Export'));
      await tester.pumpAndSettle();

      expect(find.text('Export report'), findsOneWidget);
      expect(find.text('PDF report'), findsOneWidget);
      expect(find.text('CSV spreadsheet'), findsOneWidget);
    });

    testWidgets('CSV: what is on screen, with the filter applied', (
      tester,
    ) async {
      final store = ledger();
      Uint8List? csv;
      String? name;
      debugExportHandler = (bytes, filename, mime) async {
        csv = bytes;
        name = filename;
      };
      await pump(tester, store);

      // A filter on: the export must follow it.
      await tester.tap(find.text('Sales'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Export'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('CSV spreadsheet'));
      await tester.pumpAndSettle();

      expect(name, startsWith('prosperflow-history-'));
      expect(name, endsWith('.csv'));
      final rows = _csvRows(csv!);
      expect(rows.map((r) => r[2]).toSet(), {'Sale'}, reason: 'Sales only');
      expect(_csvSales(rows), 9200 + 18400 + 6000);
      expect(_csvOwed(rows), 18400);
      // The header on screen says the same.
      expect(find.text('Sales ₦33,600', findRichText: true), findsOneWidget);
      expect(find.textContaining('History exported'), findsOneWidget);
    });

    testWidgets('PDF: a real PDF named for History', (tester) async {
      Uint8List? pdf;
      String? name;
      debugExportHandler = (bytes, filename, mime) async {
        pdf = bytes;
        name = filename;
      };
      await pump(tester, ledger());

      await tester.tap(find.byTooltip('Export'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('PDF report'));
      // Fonts load and the PDF lays out on a background isolate: real time.
      for (var i = 0; i < 200 && pdf == null; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();

      expect(name, startsWith('prosperflow-history-'));
      expect(name, endsWith('.pdf'));
      expect(String.fromCharCodes(pdf!.take(5)), '%PDF-');
    });

    testWidgets('nothing on screen: says so instead of an empty file', (
      tester,
    ) async {
      var exported = false;
      debugExportHandler = (_, _, _) async => exported = true;
      await pump(tester, ledger());

      // No transfer sales today.
      await tester.tap(find.text('Transfer'));
      await tester.pumpAndSettle();
      expect(find.text('Nothing matches'), findsOneWidget);

      await tester.tap(find.byTooltip('Export'));
      await tester.pumpAndSettle();

      expect(find.text('Export report'), findsNothing);
      expect(find.textContaining('Nothing to export'), findsOneWidget);
      expect(exported, isFalse);
    });

    testWidgets('mid-restore: refused, as on Reports', (tester) async {
      await pump(
        tester,
        ledger(),
        sync: StubSyncEngine(restoring: true),
        settle: false,
      );

      await tester.tap(find.byTooltip('Export'));
      await tester.pump();

      expect(find.text('Export report'), findsNothing);
      expect(find.textContaining('Still restoring'), findsOneWidget);
    });
  });
}
