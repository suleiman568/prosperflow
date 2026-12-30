import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:prosperflow/src/data/data_store.dart';
import 'package:prosperflow/src/data/db/app_database.dart';
import 'package:prosperflow/src/data/drift_store.dart';
import 'package:prosperflow/src/data/models.dart';
import 'package:prosperflow/src/export/day_report_pdf.dart';
import 'package:prosperflow/src/export/pdf_export.dart';
import 'package:prosperflow/src/export/share_export.dart';
import 'package:prosperflow/src/screens/day/day_screen.dart';
import 'package:prosperflow/src/utils/dates.dart';

import 'first_sync_restore_test.dart' show StubSyncEngine;
import 'helpers.dart';
import 'pdf_text.dart';

final _day = lagosMoment(2026, 12, 29);
DateTime _at(int hour, [int minute = 0]) =>
    lagosMoment(2026, 12, 29, hour, minute);

Sale _sale(
  String id,
  DateTime at, {
  String product = 'Mangyada 75cl',
  double qty = 1,
  int price = 3500,
  int? cost = 3000,
  PaymentMethod method = PaymentMethod.cash,
  int paidNow = 0,
  String? customer,
}) => Sale(
  id: id,
  productId: product,
  productName: product,
  qty: qty,
  unitPrice: price,
  unitCost: cost,
  total: (qty * price).round(),
  method: method,
  fulfilment: Fulfilment.walkIn,
  paidNow: paidNow,
  customerName: customer,
  soldAt: at,
);

Credit _credit(
  Sale sale, [
  List<(int, DateTime, PaymentMethod)> paid = const [],
]) => Credit(
  saleId: sale.id,
  customerName: sale.customerName!,
  customerPhone: '0803 412 7781',
  amount: sale.total - sale.paidNow,
  paidNow: sale.paidNow,
  product: sale.productName,
  status: CreditStatus.owed,
  soldAt: sale.soldAt,
  recorded: [
    for (final (i, (amount, at, method)) in paid.indexed)
      CreditPayment(
        id: '${sale.id}-$i',
        saleId: sale.id,
        amount: amount,
        method: method,
        phone: 'Phone',
        paidAt: at,
      ),
  ],
);

StockEvent _stock(String product, double delta, String reason) =>
    stockEventOfAdjustment(
      id: '$product$delta',
      productId: product,
      productName: product,
      unit: 'bottles',
      delta: delta,
      reason: reason,
      at: _at(8),
    );

DayReport _report({
  List<Sale> sales = const [],
  List<Expense> expenses = const [],
  List<Credit> credits = const [],
  List<StockEvent> stock = const [],
  List<DeletedSale> deleted = const [],
  BusinessProfile? business = const BusinessProfile(
    name: 'Your Business Name',
    phone: '0800 000 0000',
  ),
  bool backedUp = true,
}) => buildDayReport(
  day: _day,
  now: lagosMoment(2026, 12, 30, 8, 5),
  business: business,
  backedUp: backedUp,
  sales: sales,
  expenses: expenses,
  credits: credits,
  stockChanges: stock,
  deletedSales: deleted,
);

/// The report's text, page by page. With REPORT_SAMPLES set to a folder, the
/// PDF is also saved there as [name], to be looked at.
Future<List<String>> _pages(DayReport report, String name) async {
  final bytes = await buildDayReportPdf(report, fonts: testPdfFonts());
  final folder = Platform.environment['REPORT_SAMPLES'];
  if (folder != null) File('$folder/$name.pdf').writeAsBytesSync(bytes);
  return pdfPages(bytes);
}

/// A normal day with one of everything.
DayReport _normalDay({bool backedUp = false}) {
  final onCredit = _sale(
    'oil',
    _at(11),
    product: 'Vegetable Oil 5L',
    qty: 2,
    price: 9200,
    cost: 7700,
    method: PaymentMethod.credit,
    paidNow: 5400,
    customer: 'Customer A',
  );
  final older = _sale(
    'older',
    lagosMoment(2026, 12, 20, 9),
    qty: 10,
    method: PaymentMethod.credit,
    customer: 'Customer B',
  );
  return _report(
    backedUp: backedUp,
    sales: [
      _sale(
        'milk',
        _at(9),
        product: 'Peak Milk Full Cream Powder Refill Pouch 850g (Carton of 12)',
        price: 62000,
        cost: 58000,
        method: PaymentMethod.transfer,
      ),
      onCredit,
      _sale('m1', _at(12), qty: 0.5),
      _sale('m2', _at(13), qty: 3),
      for (var i = 0; i < 11; i++)
        _sale(
          'c$i',
          _at(14, i),
          product: 'Coca-Cola 50cl',
          qty: 2,
          price: 400,
          cost: 330,
          method: i < 4 ? PaymentMethod.pos : PaymentMethod.cash,
        ),
    ],
    credits: [
      _credit(onCredit, [
        (3000, lagosMoment(2026, 12, 30, 7), PaymentMethod.cash),
      ]),
      _credit(older, [
        (10000, _at(10), PaymentMethod.cash),
        (4500, _at(16), PaymentMethod.transfer),
      ]),
    ],
    expenses: [
      Expense(
        id: 'fuel',
        description: 'Fuel for generator',
        amount: 4000,
        category: ExpenseCategory.other,
        spentOn: _at(10),
      ),
      Expense(
        id: 'bus',
        description: 'Transport to market',
        amount: 2500,
        category: ExpenseCategory.transport,
        spentOn: _at(15),
      ),
    ],
    stock: [
      _stock('Coca-Cola 50cl', 48, 'restock'),
      _stock('Mangyada 75cl', -0.5, 'damaged'),
    ],
    deleted: [
      (
        sale: _sale(
          'd1',
          _at(14, 10),
          product: 'Coca-Cola 50cl',
          qty: 2,
          price: 400,
        ),
        deletedAt: _at(14, 14),
      ),
      (
        sale: _sale('d2', lagosMoment(2026, 12, 28, 17, 30), qty: 1.5),
        deletedAt: _at(9, 5),
      ),
    ],
  );
}

void main() {
  group('the report', () {
    test('prints a normal day on one page, with the drawer sum', () async {
      final report = _normalDay();
      final page = (await _pages(report, 'normal')).single;

      expect(page, contains('Your Business Name 0800 000 0000'));
      expect(page, contains('Tuesday, 29 December 2026'));
      expect(page, contains('Created 30 December 2026, 8:05 AM'));
      expect(page, contains('Not fully backed up'));
      expect(page, contains('Sales on another phone that has not synced'));

      // Cash: 1,750 + 10,500 + 7 × 800, 5,400 paid now, 10,000 paid back.
      expect(report.history.received(PaymentMethod.cash), 33250);
      expect(RegExp('₦33,250').allMatches(page), hasLength(2));
      expect(page, contains('With ₦15,400 from credit customers'));
      expect(page, contains('₦66,500')); // Transfer.
      expect(page, contains('₦3,200')); // POS.
      expect(page, contains('₦10,000 still owed now'));

      expect(page, contains('Mangyada 75cl 3.5 2 ₦12,250'));
      expect(page, contains('Customer A Vegetable Oil 5L 2 ₦13,000 ₦10,000'));
      expect(page, contains('Customer B Cash ₦10,000 Customer B Transfer'));
      expect(page, contains('Fuel for generator ₦4,000'));
      expect(page, contains('Coca-Cola 50cl Stock added +48'));
      expect(page, contains('Mangyada 75cl Damaged or broken -0.5'));
      expect(page, contains('Coca-Cola 50cl 2 2:10 PM 2:14 PM ₦800'));
      expect(page, contains('28 December 2026, 5:30 PM 9:05 AM ₦5,250'));
      expect(page, isNot(contains('None on this day')));
      // Customers' numbers stay on the phone.
      expect(page, isNot(contains('0803')));

      final box = page.substring(page.indexOf('Count the cash drawer'));
      expect(
        box,
        stringContainsInOrder([
          'Cash to expect ₦33,250',
          '+ Opening cash',
          '− Cash paid out',
          '= Cash that should be in the drawer',
          'Cash counted',
          'Difference cash counted − cash that should be in the drawer',
          'Staff name',
          'Signature',
        ]),
      );
    });

    test('says nothing about backup once everything is saved', () async {
      final page = (await _pages(
        _normalDay(backedUp: true),
        'backed-up',
      )).single;
      expect(page, isNot(contains('Not fully backed up')));
      expect(page, contains('Sales on another phone that has not synced'));
    });

    test('prints a ₦0 day, also before the business is set up', () async {
      final page = (await _pages(_report(business: null), 'empty')).single;
      expect(page, contains('Daily report'));
      expect(RegExp(r'₦0\b').allMatches(page).length, greaterThanOrEqualTo(7));
      expect(
        page,
        contains(
          'None on this day: products sold, credit sales, credit payments, '
          'expenses, stock changes, deleted sales.',
        ),
      );
      expect(page, contains('Signature'));
    });

    test('marks a profit that leaves sales out, like the day page', () async {
      final page = (await _pages(
        _report(
          sales: [_sale('a', _at(9)), _sale('b', _at(10), cost: null)],
          expenses: [
            Expense(
              id: 's',
              description: 'Bought crates',
              amount: 8000,
              category: ExpenseCategory.stock,
              spentOn: _day,
            ),
          ],
        ),
        'notes',
      )).single;
      expect(page, contains('+₦500*'));
      expect(page, contains('leaves out 1 sale with no buying cost'));
      expect(page, contains('Stock expenses (₦8,000) are not taken off'));
    });

    test('prints a loss with a minus', () async {
      final page = (await _pages(
        _report(sales: [_sale('a', _at(9), price: 2500)]),
        'loss',
      )).single;
      expect(page, contains('-₦500'));
    });

    test('keeps 100+ sales of a few products on one page', () async {
      final report = _report(
        sales: [
          for (var i = 0; i < 150; i++)
            _sale('s$i', _at(8, i), product: 'Product ${i % 12}', qty: 0.5),
        ],
      );
      final page = (await _pages(report, 'many-sales')).single;
      expect(page, contains('150 sales'));
      expect(page, contains('₦262,500'));
    });

    test('a day too long for a page has the totals first and one whole box '
        'last, and leaves nothing out', () async {
      final sales = [
        for (var i = 0; i < 130; i++)
          _sale('s$i', _at(8, i), product: 'Item no$i', qty: 1.5),
        for (var i = 0; i < 40; i++)
          _sale(
            'k$i',
            _at(15, i),
            method: PaymentMethod.credit,
            customer: 'Buyer no$i',
          ),
      ];
      final report = _report(
        sales: sales,
        credits: [for (final s in sales.skip(130)) _credit(s)],
      );
      final pages = await _pages(report, 'long-day');
      expect(pages.length, greaterThan(1));
      expect(pages.first, contains('Cash to expect'));
      expect(pages.first, contains('Profit after expenses'));
      for (final page in pages.take(pages.length - 1)) {
        expect(page, isNot(contains('Count the cash drawer')));
      }
      expect(
        pages.last,
        stringContainsInOrder(['Count the cash drawer', 'Signature']),
      );
      final all = '${pages.join(' ')} ';
      for (var i = 0; i < 130; i++) {
        expect('Item no$i '.allMatches(all), hasLength(1), reason: 'no$i');
      }
      for (var i = 0; i < 40; i++) {
        expect('Buyer no$i '.allMatches(all), hasLength(1), reason: 'no$i');
      }
    });

    test('moves the whole box to the next page wherever a day ends', () async {
      for (var n = 1; n <= 70; n++) {
        final report = _report(
          sales: [
            for (var i = 0; i < n; i++)
              _sale('s$i', _at(8, i), product: 'Item no$i'),
          ],
        );
        final pages = pdfPages(
          await buildDayReportPdf(report, fonts: testPdfFonts()),
        );
        expect(
          pages.last,
          stringContainsInOrder(['Count the cash drawer', 'Signature']),
          reason: '$n products',
        );
      }
    });

    test('survives very long names, large money and emoji', () async {
      final long = 'Golden Penny Semovita ' * 30;
      final unbroken = 'A' * 300;
      final sales = [
        _sale('a', _at(9), product: long, price: 999999999, cost: 1),
        _sale('b', _at(9), product: unbroken, qty: 0.25),
        _sale(
          'c',
          _at(10),
          product: 'Ɗanwake 🍲 $long',
          price: 888888,
          qty: 7.5,
          method: PaymentMethod.credit,
          customer: 'Hajiya ${'Rabi ' * 20}',
        ),
      ];
      final pages = await _pages(
        _report(
          sales: sales,
          credits: [_credit(sales.last)],
          business: BusinessProfile(
            name: 'Alhaji Sule & Sons General Provisions ' * 4,
            phone: '0803 412 7781, 0805 111 2222, 0909 333 4444',
          ),
          deleted: [(sale: sales.first, deletedAt: null)],
        ),
        'long-names',
      );
      expect(pages.first, contains('₦999,999,999'));
      // Cut off or not, a name never takes the quantity with it.
      expect(pages.first, contains('7.5 ₦6,666,660 ₦6,666,660'));
      expect(pages.last, contains('Signature'));
    });
  });

  test('the file is named after the shop and the day', () {
    String named(String? shop) => dayReportFileName(
      _report(business: shop == null ? null : BusinessProfile(name: shop)),
    );
    expect(named('Sule Drinks'), 'Sule-Drinks-day-report-2026-12-29.pdf');
    expect(
      named("  Sule's Oil / Mai & Sons 🍲. "),
      'Sules-Oil-Mai-Sons-day-report-2026-12-29.pdf',
    );
    expect(named('Ɗan Ƙasa'), 'Ɗan-Ƙasa-day-report-2026-12-29.pdf');
    expect(named('../..'), 'day-report-2026-12-29.pdf');
    expect(named(null), 'day-report-2026-12-29.pdf');
    expect(named('A' * 300).length, lessThan(70));
  });

  group('the data', () {
    late AppDatabase db;
    late DriftStore store;

    setUp(() async {
      db = AppDatabase(NativeDatabase.memory());
      store = DriftStore(db);
      await store.bindToTrader('00000000-0000-4000-8000-00000000000a');
      await store.addProduct(
        name: 'Mangyada',
        unit: 'bottles',
        stock: 20,
        buyPrice: 3000,
        sellPrice: 3500,
      );
    });
    tearDown(() => db.close());

    Future<String> productId() async =>
        (await store.watchProducts().first).single.id;

    test('has the same figures as the day page, and lists what is behind '
        'them', () async {
      final id = await productId();
      Future<void> sell(PaymentMethod method, {int paidNow = 0}) =>
          store.recordSale(
            productId: id,
            qty: 1.5,
            method: method,
            fulfilment: Fulfilment.walkIn,
            paidNow: paidNow,
            customerName: method == PaymentMethod.credit ? 'Musa' : null,
          );
      await sell(PaymentMethod.cash);
      await sell(PaymentMethod.credit, paidNow: 250);
      await store.addStock(id, 6);
      await store.reduceStock(
        productId: id,
        quantity: 0.5,
        reason: StockReduction.damaged,
      );
      await store.addExpense(
        description: 'Fuel',
        amount: 900,
        category: ExpenseCategory.other,
        spentOn: DateTime.now(),
      );
      final credit = (await store.watchOwedCredits().first).single;
      await store.recordPayment([credit.saleId], 2000);
      await store.saveBusinessProfile(name: 'Sule Stores', phone: '0800');

      final now = DateTime.now();
      final report = await store.dayReport(now);
      final page = await store.watchDay(now).first;
      List<Object?> figures(DayHistory d) => [
        d.day,
        d.sales.revenue,
        d.sales.creditPaid,
        d.soldOnCredit,
        d.stillOwed,
        for (final m in PaymentMethod.values) d.received(m),
        d.report.expensesTotal,
        d.report.profit,
      ];
      expect(figures(report.history), figures(page));
      expect(report.business?.name, 'Sule Stores');

      // Each list adds up to its figure.
      expect(
        report.expenses.fold(0, (sum, e) => sum + e.amount),
        page.report.expensesTotal,
      );
      expect(report.creditSales.single.customer, 'Musa');
      expect(report.creditSales.single.owed, 3000);
      expect(page.stillOwed, 3000);
      expect(report.creditPayments.single.payment.amount, 2000);
      expect(report.stockChanges.map((e) => (e.kind, e.delta)), [
        (StockEventKind.opening, 20),
        (StockEventKind.added, 6),
        (StockEventKind.reduced, -0.5),
      ]);
      expect(report.deletedSales, isEmpty);

      final yesterday = await store.dayReport(startOfPreviousDay(now));
      expect(yesterday.history.isEmpty, isTrue);
      expect(yesterday.stockChanges, isEmpty);
      expect(yesterday.expenses, isEmpty);
    });

    test('lists a deleted sale on the day it was sold and the day it was '
        'deleted, and nowhere else', () async {
      await store.recordSale(
        productId: await productId(),
        qty: 0.5,
        method: PaymentMethod.cash,
        fulfilment: Fulfilment.walkIn,
      );
      final today = startOfToday(DateTime.now());
      final soldAt = startOfPreviousDay(
        startOfPreviousDay(today),
      ).add(const Duration(hours: 9));
      await db.update(db.sales).write(SalesCompanion(soldAt: Value(soldAt)));
      final id = (await db.select(db.sales).get()).single.id;
      expect((await store.dayReport(soldAt)).deletedSales, isEmpty);
      await store.deleteSale(id);

      final sold = await store.dayReport(soldAt);
      expect(sold.deletedSales.single.sale.total, 1750);
      expect(sold.history.sales.revenue, 0);
      final deleted = await store.dayReport(today);
      expect(
        deleted.deletedSales.single.sale.soldAt.isAtSameMomentAs(soldAt),
        isTrue,
      );
      expect(
        (await store.dayReport(startOfPreviousDay(today))).deletedSales,
        isEmpty,
      );
    });

    test('is backed up only when nothing is waiting or refused', () async {
      final now = DateTime.now();
      expect((await store.dayReport(now)).backedUp, isFalse);

      await db
          .update(db.outbox)
          .write(const OutboxCompanion(status: Value(OutboxStatus.stuck)));
      expect((await store.dayReport(now)).backedUp, isFalse);

      await db.delete(db.outbox).go();
      expect((await store.dayReport(now)).backedUp, isTrue);
    });
  });

  group('the Share day report button', () {
    tearDown(() => debugExportHandler = null);

    /// Lets the fonts load and the PDF build, which take real time.
    Future<void> work(WidgetTester tester) async {
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 60)),
        );
        await tester.pump();
      }
    }

    testWidgets('shares the day on screen, once per tap', (tester) async {
      usePhoneSurface(tester);
      final gate = Completer<void>();
      final shared = <(String, String, Uint8List)>[];
      debugExportHandler = (bytes, name, mime) {
        shared.add((name, mime, bytes));
        return gate.future;
      };
      await pumpWithStore(tester, DayScreen(day: DateTime.now()));
      await tester.pump();
      await tester.tap(find.byTooltip('Previous day'));
      await tester.pumpAndSettle();

      // A day with nothing on it can be shared too.
      expect(find.text('Nothing was recorded on this day'), findsOneWidget);
      await tester.tap(find.text('Share day report'));
      await work(tester);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      await tester.tap(find.byType(FilledButton), warnIfMissed: false);
      await work(tester);

      final yesterday = startOfPreviousDay(DateTime.now());
      final (name, mime, bytes) = shared.single;
      expect(name, 'day-report-${formatIsoDate(yesterday)}.pdf');
      expect(mime, 'application/pdf');
      expect(pdfPages(bytes).single, contains(formatFullDate(yesterday)));

      gate.complete();
      await tester.pumpAndSettle();
      expect(find.text('Share day report'), findsOneWidget);
    });

    testWidgets('says so when the report could not be shared', (tester) async {
      usePhoneSurface(tester);
      debugExportHandler = (_, _, _) async => throw StateError('no space');
      await pumpWithStore(tester, DayScreen(day: DateTime.now()));
      await tester.pump();
      await tester.tap(find.text('Share day report'));
      await work(tester);
      expect(find.textContaining('Could not make the report'), findsOneWidget);
      await tester.pumpAndSettle(const Duration(seconds: 5));
      expect(find.text('Share day report'), findsOneWidget);
    });

    testWidgets('fits a small phone with large text', (tester) async {
      // The real font: the test one is far wider than any phone's.
      final inter = FontLoader('Inter')
        ..addFont(Future.value(testPdfFonts().bold));
      await inter.load();
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = 1.3;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearAllTestValues);
      await pumpWithStore(tester, DayScreen(day: DateTime.now()));
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text('Share day report'), findsOneWidget);
    });

    testWidgets('is not there while the shop is still being restored', (
      tester,
    ) async {
      usePhoneSurface(tester);
      await pumpWithStore(
        tester,
        DayScreen(day: DateTime.now()),
        sync: StubSyncEngine(restoring: true),
      );
      await tester.pump();
      expect(find.text('Share day report'), findsNothing);
    });
  });

  test('the Week, Month and All PDFs carry the business name', () async {
    final store = fixtureStore();
    for (final period in ReportPeriod.values) {
      final pages = pdfPages(
        await buildReportPdf(
          await store.exportBundle(period),
          fonts: testPdfFonts(),
          businessName: 'Sule Stores',
        ),
      );
      expect(pages.first, contains('Sule Stores'));
    }
    final unnamed = pdfPages(
      await buildReportPdf(
        await store.exportBundle(ReportPeriod.week),
        fonts: testPdfFonts(),
      ),
    );
    expect(unnamed.first, contains('This Week Report'));
  });
}
