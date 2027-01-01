import 'dart:async';
import 'dart:math';

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:prosperflow/src/data/baskets.dart';
import 'package:prosperflow/src/data/data_store.dart';
import 'package:prosperflow/src/data/db/app_database.dart';
import 'package:prosperflow/src/data/drift_store.dart';
import 'package:prosperflow/src/data/memory_store.dart';
import 'package:prosperflow/src/data/models.dart';
import 'package:prosperflow/src/export/csv_export.dart';
import 'package:prosperflow/src/export/day_report_pdf.dart';
import 'package:prosperflow/src/export/pdf_export.dart';
import 'package:prosperflow/src/screens/credits/customer_screen.dart';
import 'package:prosperflow/src/screens/receipt/receipt_screen.dart';
import 'package:prosperflow/src/data/customers.dart';
import 'package:prosperflow/src/sync/pull_ingest.dart';
import 'package:prosperflow/src/utils/dates.dart';
import 'package:prosperflow/src/utils/qty.dart';
import 'package:prosperflow/src/widgets/sync_widgets.dart';

import 'helpers.dart';
import 'pdf_text.dart';

/// Today, so that Home and Reports count it.
final _soldAt = startOfToday(DateTime.now()).add(const Duration(seconds: 1));

String _id(int i) => '00000000-0000-4000-8000-${i.toString().padLeft(12, '0')}';

typedef _Line = ({double qty, int price, int? list, int paidNow});

_Line _line(double qty, int price, {int? list, int paidNow = 0}) =>
    (qty: qty, price: price, list: list, paidNow: paidNow);

/// A basket as another phone sends it: a receipt, a sale per product, and on
/// credit a debt per product.
class _Basket {
  _Basket(
    this.lines, {
    this.method = PaymentMethod.cash,
    this.second,
    this.receiptId = 'r1',
    this.from = 0,
  });

  final List<_Line> lines;
  final PaymentMethod method;
  final (PaymentMethod, List<int?>)? second;
  final String receiptId;

  /// Where its ids start.
  final int from;

  int total(int i) => (lines[i].qty * lines[i].price).round();
  String id(int i) => _id(from + i);

  Map<String, dynamic> get receipt => {
    'id': receiptId,
    'receipt_no': '7K3F-0042',
    'amount_paid': 0,
    'item_count': lines.length,
    'sold_at': _soldAt.toUtc().toIso8601String(),
  };

  Map<String, dynamic> sale(int i, {bool deleted = false}) => {
    'id': id(i),
    'product_id': 'p${from + i}',
    'qty': lines[i].qty,
    'unit_price': lines[i].price,
    'unit_cost': lines[i].price - 100,
    'list_price': lines[i].list,
    'total': total(i),
    'method': method.name,
    'fulfilment': 'walkIn',
    'customer_name': method == PaymentMethod.credit ? 'Musa' : null,
    'location': null,
    'sold_at': _soldAt.toUtc().toIso8601String(),
    'receipt_id': receiptId,
    'paid_now': lines[i].paidNow == 0 ? null : lines[i].paidNow,
    'paid_now_method': lines[i].paidNow == 0 ? null : 'cash',
    if (second case (final by, final amounts)) ...{
      'second_method': amounts[i] == null ? null : by.name,
      'second_amount': amounts[i],
    },
    'deleted': deleted,
  };

  Map<String, dynamic> credit(int i) => {
    'sale_id': id(i),
    'customer_name': 'Musa',
    'amount': total(i) - lines[i].paidNow,
    'product': 'Product ${from + i} × ${formatQty(lines[i].qty)}',
    'status': 'owed',
    'sold_at': _soldAt.toUtc().toIso8601String(),
    'paid_at': null,
    'updated_at': _soldAt.toUtc().toIso8601String(),
  };

  Sale _sale(int i) => Sale(
    id: id(i),
    productId: 'p${from + i}',
    productName: 'Product ${from + i}',
    qty: lines[i].qty,
    unitPrice: lines[i].price,
    unitCost: lines[i].price - 100,
    listPrice: lines[i].list,
    total: total(i),
    method: method,
    fulfilment: Fulfilment.walkIn,
    customerName: method == PaymentMethod.credit ? 'Musa' : null,
    soldAt: _soldAt,
    receiptId: receiptId,
    paidNow: lines[i].paidNow,
    secondMethod: second?.$2[i] == null ? null : second!.$1,
    secondAmount: second?.$2[i] ?? 0,
  );

  Credit _credit(int i) => Credit(
    saleId: id(i),
    customerName: 'Musa',
    amount: total(i) - lines[i].paidNow,
    product: 'Product ${from + i} × ${formatQty(lines[i].qty)}',
    status: CreditStatus.owed,
    soldAt: _soldAt,
  );
}

const _trader = 'trader-1';

late AppDatabase _db;
late DriftStore _drift;

Future<void> _pull(String entity, List<Map<String, dynamic>> rows) =>
    PullIngest(_db, _drift).apply(entity, rows, trader: _trader);

Future<void> _products(int count) async {
  await _drift.bindToTrader(_trader);
  await _pull('product', [
    for (var i = 0; i < count; i++)
      {
        'id': 'p$i',
        'name': 'Product $i',
        'unit': 'Bottles',
        'buy_price': 100,
        'sell_price': 200,
        'low_stock_threshold': 10,
        'updated_at': _soldAt.toUtc().toIso8601String(),
        'deleted': false,
      },
  ]);
}

/// [baskets] on a phone that pulled them, and in the web preview's store.
Future<List<DataStore>> _stores(List<_Basket> baskets) async {
  await _products(baskets.fold(0, (n, b) => max(n, b.from + b.lines.length)));
  for (final b in baskets) {
    final each = [for (var i = 0; i < b.lines.length; i++) i];
    await _pull('receipt', [b.receipt]);
    await _pull('sale', [for (final i in each) b.sale(i)]);
    if (b.method == PaymentMethod.credit) {
      await _pull('credit', [for (final i in each) b.credit(i)]);
    }
  }
  return [
    _drift,
    MemoryStore(
      sales: [
        for (final b in baskets)
          for (var i = 0; i < b.lines.length; i++) b._sale(i),
      ],
      credits: [
        for (final b in baskets)
          if (b.method == PaymentMethod.credit)
            for (var i = 0; i < b.lines.length; i++) b._credit(i),
      ],
    ),
  ];
}

Future<int> _received(DataStore store) async {
  final report = await store.watchReport(ReportPeriod.week).first;
  return report.paymentBuckets
      .where((b) => b.method != PaymentMethod.credit)
      .fold<int>(0, (sum, b) => sum + b.amount);
}

/// Every place that says what is owed has to say [owed].
Future<void> _expectOwed(DataStore store, int owed) async {
  final credits = await store.watchCredits().first;
  expect(credits.fold(0, (sum, c) => sum + c.balance), owed, reason: 'credits');
  final report = await store.watchReport(ReportPeriod.week).first;
  final bucket = report.paymentBuckets.singleWhere(
    (b) => b.method == PaymentMethod.credit,
  );
  expect(bucket.amount, owed, reason: 'Reports');
  final day = await store.watchDay(_soldAt).first;
  expect(day.stillOwed, owed, reason: 'day page');
  expect(
    day.sales.groups.expand((g) => g.entries).fold(0, (sum, e) => sum + e.owed),
    owed,
    reason: 'each product on the day page',
  );
  final export = await store.exportBundle(ReportPeriod.week);
  expect(
    export.sales.fold(0, (sum, s) => sum + export.owedOn(s)),
    owed,
    reason: 'export',
  );
  final sheet = await store.dayReport(_soldAt);
  expect(sheet.creditSales.fold(0, (sum, s) => sum + s.owed), owed);
  expect(
    sheet.creditSales.fold(0, (sum, s) => sum + s.onCredit),
    sheet.history.soldOnCredit,
  );
}

void main() {
  setUp(() {
    _db = AppDatabase(NativeDatabase.memory());
    _drift = DriftStore(_db);
  });
  tearDown(() => _db.close());

  group('sharing money over products', () {
    test('never loses or adds a naira, and no share is above its price', () {
      final random = Random(7);
      for (var run = 0; run < 2000; run++) {
        final weights = [
          for (var i = 0; i <= random.nextInt(25); i++) random.nextInt(5000),
        ];
        final sum = weights.fold(0, (a, b) => a + b);
        final amount = random.nextInt(sum + 1);
        final shares = shareOut(amount, weights);
        expect(shares.fold(0, (a, b) => a + b), amount);
        for (final (i, share) in shares.indexed) {
          expect(share, inInclusiveRange(0, weights[i]));
        }
      }
    });

    test('the naira left over goes to the largest remainder', () {
      expect(shareOut(100, [1, 1, 1]), [34, 33, 33]);
      expect(shareOut(10, [5, 9, 1]), [3, 6, 1]);
      expect(shareOut(0, [0, 0]), [0, 0]);
      expect(() => shareOut(1, [0, 0]), throwsArgumentError);
    });
  });

  test('25 products with halves and discounts are one sale, one receipt and '
      'exact money', () async {
    final basket = _Basket([
      for (var i = 0; i < 25; i++)
        _line(i.isEven ? 1.5 : 2, 333 + i, list: i % 5 == 0 ? 400 : null),
    ]);
    final total = [
      for (var i = 0; i < 25; i++) basket.total(i),
    ].fold(0, (a, b) => a + b);
    for (final store in await _stores([basket])) {
      for (final stats in [
        await store.watchTodayStats().first,
        await store.watchWeekStats().first,
      ]) {
        expect((stats.count, stats.total), (1, total));
      }
      final report = await store.watchReport(ReportPeriod.week).first;
      expect((report.salesCount, report.salesTotal), (1, total));
      expect(await _received(store), total);
      final day = await store.watchDay(_soldAt).first;
      expect(day.report.salesCount, 1);
      expect(day.sales.groups, hasLength(25));
      expect(report.profit, day.sales.profit);
      final totals = (await store.watchDayTotals().first).values.single;
      expect((totals.salesCount, totals.sales), (1, total));
      expect(totals.profit, day.sales.profit);
    }
    final receipt = (await _drift.receipt('r1'))!;
    expect(receipt.lines, hasLength(25));
    expect(
      (receipt.total, receipt.amountPaid, receipt.balance),
      (total, total, 0),
    );
    expect(receipt.discount, greaterThan(0));
    expect(receipt.arriving, isNull);
    // From any product on it.
    expect((await _drift.receiptForSale(_id(24)))!.total, total);
  });

  group('a basket on credit', () {
    // ₦3,000 + ₦500 + ₦1,500, with ₦1,000 paid at the till.
    final basket = _Basket([
      _line(2, 1500, paidNow: 600),
      _line(0.5, 1000, paidNow: 100),
      _line(3, 500, paidNow: 300),
    ], method: PaymentMethod.credit);

    test('is one debt, and every page agrees on it', () async {
      for (final store in await _stores([basket])) {
        final debt = (await store.watchOwedCredits().first).single;
        expect((debt.amount, debt.paidNow, debt.balance), (4000, 1000, 4000));
        expect(debt.saleIds, [_id(0), _id(1), _id(2)]);
        expect(
          debt.product,
          '3 products: Product 0 × 2, Product 1 × 0.5 and 1 more',
        );
        await _expectOwed(store, 4000);
        expect(await _received(store), 1000);
        expect((await store.dayReport(_soldAt)).creditSales, hasLength(1));
      }
    });

    test('one payment on it shows as one payment', () async {
      for (final store in await _stores([basket])) {
        final debt = (await store.watchOwedCredits().first).single;
        await store.recordPayment(
          debt.saleIds,
          3333,
          method: PaymentMethod.transfer,
        );
        final after = (await store.watchOwedCredits().first).single;
        expect(after.payments.single.amount, 3333);
        expect(after.payments.single.parts.length, greaterThan(1));
        await _expectOwed(store, 667);
        expect(await _received(store), 4333);
        final day = await store.watchDay(DateTime.now()).first;
        expect(day.sales.creditPayments, 1);

        await store.recordPayment(debt.saleIds, 667);
        await _expectOwed(store, 0);
        expect(await store.watchOwedCredits().first, isEmpty);
      }
      final receipt = (await _drift.receipt('r1'))!;
      expect(
        (receipt.amountPaid, receipt.paidLater, receipt.balance),
        (1000, 4000, 0),
      );
    });

    test('a product taken off it keeps what was paid, on every page', () async {
      for (final store in await _stores([basket])) {
        final debt = (await store.watchOwedCredits().first).single;
        // Goes to the first product, which is then taken off.
        await store.recordPayment(debt.saleIds, 2000);
        final paidOnFirst =
            (await store.watchOwedCredits().first).single.payments.single;
        expect(paidOnFirst.saleId, _id(0));
        await store.deleteSale(_id(0));
        // ₦2,000 of goods left, ₦1,000 + ₦2,000 paid.
        final left = (await store.watchCredits().first).single;
        expect(left.saleIds, [_id(1), _id(2)]);
        expect((left.balance, left.overpaid), (0, 1000));
        await _expectOwed(store, 0);
        expect(await _received(store), 3000, reason: 'still in the till');
      }
      final receipt = (await _drift.receipt('r1'))!;
      expect(
        (receipt.total, receipt.amountPaid, receipt.paidLater),
        (2000, 1000, 2000),
      );
      expect(receipt.balance, 0);
    });

    test('taking off a product with nothing else paid cuts the debt by '
        'its price', () async {
      for (final store in await _stores([basket])) {
        await store.deleteSale(_id(1));
        await _expectOwed(store, 3500);
        expect(await _received(store), 1000);
      }
    });

    test('with everything taken off, nothing is owed or counted', () async {
      for (final store in await _stores([basket])) {
        for (var i = 0; i < 3; i++) {
          await store.deleteSale(_id(i));
        }
        expect(await store.watchCredits().first, isEmpty);
        await _expectOwed(store, 0);
        expect(await _received(store), 0);
        expect((await store.watchTodayStats().first).count, 0);
      }
      expect(await _drift.receipt('r1'), isNull);
      expect(await _drift.watchArriving().first, 0);
    });

    test('more paid at the till than is left to buy is shown as too much, and '
        'the sales on credit never go below zero', () async {
      final paidUp = _Basket([
        _line(1, 5000, paidNow: 5000),
        _line(1, 1000, paidNow: 500),
      ], method: PaymentMethod.credit);
      for (final store in await _stores([paidUp])) {
        await store.deleteSale(_id(0));
        expect((await store.watchCredits().first).single.overpaid, 4500);
        await _expectOwed(store, 0);
        expect(await _received(store), 5500);
        expect((await store.watchDay(_soldAt).first).soldOnCredit, 0);
      }
    });

    test('two baskets of one customer are two debts', () async {
      final other = _Basket(
        [_line(1, 700)],
        method: PaymentMethod.credit,
        receiptId: 'r2',
        from: 3,
      );
      for (final store in await _stores([basket, other])) {
        final credits = await store.watchOwedCredits().first;
        expect(credits.map((c) => c.balance).toList()..sort(), [700, 4000]);
        final sheet = await store.dayReport(_soldAt);
        expect(sheet.creditSales, hasLength(2));
        await _expectOwed(store, 4700);
      }
    });
  });

  group('a product taken off', () {
    Future<Map<PaymentMethod, int>> received(DataStore store) async => {
      for (final b
          in (await store.watchReport(ReportPeriod.week).first).paymentBuckets)
        if (b.method != PaymentMethod.credit && b.amount > 0)
          b.method: b.amount,
    };

    test('leaves its money under the way it was paid, in any order', () async {
      final basket = _Basket([
        _line(1, 3000, paidNow: 500),
        _line(1, 3000, paidNow: 700),
        _line(1, 3000),
      ], method: PaymentMethod.credit);
      const right = {PaymentMethod.cash: 500, PaymentMethod.transfer: 700};
      for (final store in await _stores([basket])) {
        await store.updateSale(
          saleId: _id(1),
          qty: 1,
          unitPrice: 3000,
          method: PaymentMethod.credit,
          paidNowMethod: PaymentMethod.transfer,
        );
        expect(await received(store), right);
        final debt = (await store.watchCredits().first).single;
        expect(debt.paidNowBy, right);
        for (final id in [_id(1), _id(0)]) {
          await store.deleteSale(id);
          expect(await received(store), right);
          await _expectOwed(store, 9000 - 1200 - (id == _id(1) ? 3000 : 6000));
        }
      }
      expect((await _drift.receipt('r1'))!.paidBy, right);
    });

    test('keeps an older build\'s "Mark as Paid" counted', () async {
      final basket = _Basket([
        _line(1, 1000),
        _line(1, 3000),
      ], method: PaymentMethod.credit);
      await _stores([basket]);
      await _pull('credit', [
        basket.credit(0)
          ..['status'] = 'paid'
          ..['paid_at'] = _soldAt.toUtc().toIso8601String(),
      ]);
      final marked = basket._credit(0);
      final memory = MemoryStore(
        sales: [basket._sale(0), basket._sale(1)],
        credits: [
          Credit(
            saleId: marked.saleId,
            customerName: marked.customerName,
            amount: marked.amount,
            product: marked.product,
            status: CreditStatus.paid,
            soldAt: marked.soldAt,
            paidAt: _soldAt,
          ),
          basket._credit(1),
        ],
      );
      for (final store in [_drift, memory]) {
        await _expectOwed(store, 3000);
        await store.deleteSale(_id(0));
        await _expectOwed(store, 2000);
        expect(await _received(store), 1000);
      }
    });

    test(
      'a payment never puts more on its basket than is owed on it',
      () async {
        // ₦1,000 twice, ₦500 paid at the till on the one taken off.
        final basket = _Basket([
          _line(1, 1000, paidNow: 500),
          _line(1, 1000),
        ], method: PaymentMethod.credit);
        final newer = _Basket(
          [_line(1, 1000)],
          method: PaymentMethod.credit,
          receiptId: 'r2',
          from: 2,
        );
        for (final store in await _stores([basket, newer])) {
          await store.deleteSale(_id(0));
          await _expectOwed(store, 1500);
          // The product taken off is still asked for: the sheet was open.
          await store.recordPayment([_id(0), _id(1), _id(2)], 1500);
          for (final credit in await store.watchCredits().first) {
            expect((credit.balance, credit.overpaid), (0, 0));
          }
        }
      },
    );
  });

  test('one payment on a basket is one line in the history', () async {
    final basket = _creditBasket;
    for (final store in await _stores([basket])) {
      await store.recordPayment([for (var i = 0; i < 3; i++) _id(i)], 2500);
      final events = await store.watchMoneyHistory(limit: 10).first;
      expect(events.single.amount, 2500);
    }
  });

  test('no product says collected while its basket is owed', () async {
    final basket = _Basket([
      _line(1, 10000),
      _line(1, 50),
    ], method: PaymentMethod.credit);
    for (final store in await _stores([basket])) {
      await store.recordPayment([_id(0), _id(1)], 9990);
      Future<Set<bool>> collected() async => {
        for (final group in (await store.watchDay(_soldAt).first).sales.groups)
          for (final entry in group.entries) entry.collected,
      };
      expect(await collected(), {false});
      final export = await store.exportBundle(ReportPeriod.week);
      expect(export.sales.any(export.collected), isFalse);
      await store.recordPayment([_id(0), _id(1)], 60);
      expect(await collected(), {true});
    }
  });

  test('what is shared while a basket is arriving says its totals are too '
      'low', () async {
    final basket = _Basket([for (var i = 0; i < 3; i++) _line(1, 1000)]);
    await _products(3);
    await _pull('receipt', [basket.receipt]);
    await _pull('sale', [basket.sale(0), basket.sale(1)]);
    final day = await buildDayReportPdf(
      await _drift.dayReport(_soldAt),
      fonts: testPdfFonts(),
    );
    final bundle = await _drift.exportBundle(ReportPeriod.week);
    final report = await buildReportPdf(bundle, fonts: testPdfFonts());
    for (final text in [
      pdfPages(day).join(' '),
      pdfPages(report).join(' '),
      buildReportCsv(bundle),
    ]) {
      expect(text, contains('1 sale still arriving'));
    }
    expect(pdfPages(report).join(' '), contains('one row per product (2)'));

    await _pull('sale', [basket.sale(2)]);
    final whole = await _drift.exportBundle(ReportPeriod.week);
    expect(buildReportCsv(whole), isNot(contains('still arriving')));
  });

  group('a sync landing in the middle of', () {
    late _Landing landing;
    setUp(() async {
      await _db.close();
      landing = _Landing();
      _db = AppDatabase(NativeDatabase.memory().interceptWith(landing));
      _drift = DriftStore(_db);
    });

    test('an export counts "Paid now" once', () async {
      final basket = _Basket([
        _line(1, 1000, paidNow: 500),
        _line(1, 3000),
      ], method: PaymentMethod.credit);
      await _stores([basket]);
      landing.change = () => _pull('sale', [basket.sale(0, deleted: true)]);
      final bundle = await _drift.exportBundle(ReportPeriod.week);
      expect(bundle.report.fromCredit, {PaymentMethod.cash: 500});
      await landing.landed;
      expect((await _drift.watchCredits().first).single.saleIds, [_id(1)]);
    });

    test('a receipt never makes a short one look whole', () async {
      final basket = _Basket([for (var i = 0; i < 3; i++) _line(1, 1000)]);
      await _products(3);
      await _pull('receipt', [basket.receipt]);
      await _pull('sale', [basket.sale(0), basket.sale(1)]);
      landing.change = () => _pull('sale', [basket.sale(2)]);
      final short = (await _drift.receipt('r1'))!;
      expect((short.total, short.arriving), (2000, (here: 2, of: 3)));
      await landing.landed;
      final whole = (await _drift.receipt('r1'))!;
      expect((whole.total, whole.arriving), (3000, null));
    });
  });

  test('the ways two phones can change a basket always add up', () async {
    final random = Random(11);
    for (var run = 0; run < 25; run++) {
      await _db.close();
      _db = AppDatabase(NativeDatabase.memory());
      _drift = DriftStore(_db);
      final basket = _Basket([
        for (var i = 0; i < 2 + random.nextInt(8); i++)
          () {
            final price = 1 + random.nextInt(900);
            return _line(1, price, paidNow: random.nextInt(price + 1));
          }(),
      ], method: PaymentMethod.credit);
      final sold = [
        for (var i = 0; i < basket.lines.length; i++) basket.total(i),
      ];
      var paid = basket.lines.fold(0, (sum, l) => sum + l.paidNow);
      final stores = await _stores([basket]);
      final debt = (await _drift.watchCredits().first).single;
      if (debt.balance > 1) {
        final amount = 1 + random.nextInt(debt.balance);
        for (final store in stores) {
          await store.recordPayment(debt.saleIds, amount);
        }
        paid += amount;
      }
      final gone = random.nextInt(sold.length - 1);
      for (var i = 0; i <= gone; i++) {
        for (final store in stores) {
          await store.deleteSale(_id(i));
        }
      }
      final left = sold.skip(gone + 1).fold(0, (a, b) => a + b);
      for (final store in stores) {
        await _expectOwed(store, max(0, left - paid));
        expect(await _received(store), paid, reason: 'run $run');
      }
    }
  });

  group('two ways of paying', () {
    test('are split in Reports, on the receipt and in the exports', () async {
      // The second product was paid all by transfer, the third all in cash.
      final basket = _Basket(
        [_line(1, 6000), _line(1, 2000), _line(1, 2000)],
        second: (PaymentMethod.transfer, [2000, 2000, null]),
      );
      for (final store in await _stores([basket])) {
        final day = await store.watchDay(_soldAt).first;
        expect(day.received(PaymentMethod.cash), 6000);
        expect(day.received(PaymentMethod.transfer), 4000);
        final csv = buildReportCsv(await store.exportBundle(ReportPeriod.week));
        expect(csv, contains('transfer,2000,r1'));
      }
      final receipt = (await _drift.receipt('r1'))!;
      expect(receipt.paidBy, {
        PaymentMethod.cash: 6000,
        PaymentMethod.transfer: 4000,
      });
      final pdf = await buildReportPdf(
        await _drift.exportBundle(ReportPeriod.week),
        fonts: testPdfFonts(),
      );
      expect(pdfPages(pdf).join(), contains('transfer'));
    });

    Sale sold(int total, PaymentMethod method, PaymentMethod? by, int amount) =>
        Sale(
          id: 's',
          productId: 'p',
          productName: 'P',
          qty: 1,
          unitPrice: total,
          total: total,
          method: method,
          fulfilment: Fulfilment.walkIn,
          soldAt: _soldAt,
          secondMethod: by,
          secondAmount: amount,
        );

    test('still add up after an older phone corrected the sale', () {
      // The total went below the second amount.
      expect(
        sold(1500, PaymentMethod.cash, PaymentMethod.transfer, 2000).paidBy,
        {PaymentMethod.transfer: 1500},
      );
      // The first way became the second.
      expect(
        sold(5000, PaymentMethod.transfer, PaymentMethod.transfer, 2000).paidBy,
        {PaymentMethod.transfer: 5000},
      );
      // It was put on credit.
      expect(
        sold(5000, PaymentMethod.credit, PaymentMethod.transfer, 2000).paidBy,
        isEmpty,
      );
      expect(sold(5000, PaymentMethod.cash, null, 0).paidBy, {
        PaymentMethod.cash: 5000,
      });
    });
  });

  group('a basket that is only partly here', () {
    test('is said so until the last product, with its debt, arrives', () async {
      final basket = _Basket([
        for (var i = 0; i < 4; i++) _line(1, 1000),
      ], method: PaymentMethod.credit);
      await _products(4);
      await _pull('receipt', [basket.receipt]);
      expect(await _drift.watchArriving().first, 1);
      expect(await _drift.receipt('r1'), isNull);

      await _pull('sale', [basket.sale(0), basket.sale(1)]);
      await _pull('credit', [basket.credit(0)]);
      expect(await _drift.watchArriving().first, 1);
      expect((await _drift.receipt('r1'))!.arriving, (here: 1, of: 4));

      // One of them was already taken off on the other phone.
      await _pull('sale', [basket.sale(2), basket.sale(3, deleted: true)]);
      await _pull('credit', [basket.credit(1)]);
      expect((await _drift.receipt('r1'))!.arriving, (here: 3, of: 4));
      await _pull('credit', [basket.credit(2)]);
      expect(await _drift.watchArriving().first, 0);
      expect((await _drift.receipt('r1'))!.arriving, isNull);
    });

    test('counts when its receipt is what is missing', () async {
      final basket = _Basket([_line(1, 1000), _line(1, 1000)]);
      await _products(2);
      await _pull('sale', [basket.sale(0), basket.sale(1)]);
      expect(await _drift.watchArriving().first, 1);
      await _pull('receipt', [basket.receipt]);
      expect(await _drift.watchArriving().first, 0);
    });

    test('a sale from an older phone never counts', () async {
      final single = _Basket([_line(1, 1000)]);
      await _products(1);
      await _pull('receipt', [single.receipt..remove('item_count')]);
      expect(await _drift.watchArriving().first, 0);
      await _pull('sale', [single.sale(0)]);
      expect(await _drift.watchArriving().first, 0);
      expect((await _drift.receipt('r1'))!.arriving, isNull);
    });
  });

  group('on screen', () {
    testWidgets('a receipt still arriving says so and cannot be shared', (
      tester,
    ) async {
      await pumpWithStore(
        tester,
        const ReceiptScreen(receiptId: 'r1'),
        store: _ArrivingStore(),
      );
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Still arriving: 6 of 10 products'),
        findsOneWidget,
      );
      expect(find.text('Share receipt'), findsNothing);
      expect(find.text('Done'), findsOneWidget);
    });

    testWidgets('pages with totals say a sale is still arriving', (
      tester,
    ) async {
      await pumpWithStore(
        tester,
        const Scaffold(body: TotalsNotice()),
        store: _ArrivingStore(),
      );
      await tester.pumpAndSettle();
      expect(
        find.textContaining('1 sale is still arriving from another phone'),
        findsOneWidget,
      );
    });

    testWidgets('a customer page shows the basket once, and its payments '
        'without a menu', (tester) async {
      final store = MemoryStore(
        sales: [for (var i = 0; i < 3; i++) _creditBasket._sale(i)],
        credits: [for (var i = 0; i < 3; i++) _creditBasket._credit(i)],
      );
      await store.recordPayment([for (var i = 0; i < 3; i++) _id(i)], 2500);
      final customer = groupCustomers(await store.watchCredits().first).single;
      expect(customer.owed, 500);
      await pumpWithStore(
        tester,
        CustomerScreen(customer: customer),
        store: store,
      );
      await tester.pumpAndSettle();
      expect(find.text('Pay this one'), findsNothing);
      expect(
        find.text('3 products: Product 0 × 1, Product 1 × 1 and 1 more'),
        findsOneWidget,
      );
      expect(find.byType(PopupMenuButton<String>), findsNothing);
    });
  });

  test('the day report names a basket on one row', () async {
    await _stores([_creditBasket]);
    final pages = pdfPages(
      await buildDayReportPdf(
        await _drift.dayReport(_soldAt),
        fonts: testPdfFonts(),
      ),
    ).join(' ');
    expect(pages, contains('3 products: Product 0 × 1'));
  });
}

final _creditBasket = _Basket([
  for (var i = 0; i < 3; i++) _line(1, 1000),
], method: PaymentMethod.credit);

/// Starts [change] as soon as sales have been read, as a sync would: on its
/// own, outside whatever is being read.
class _Landing extends QueryInterceptor {
  final _outside = Zone.current;
  Future<void> Function()? change;
  late Future<void> landed;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await executor.runSelect(statement, args);
    final change = this.change;
    if (change != null && statement.contains('FROM "sales"')) {
      this.change = null;
      landed = _outside.run(change);
      // Long enough to land now, if nothing holds it back.
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return rows;
  }
}

/// Holds a basket with four products still to come.
class _ArrivingStore extends MemoryStore {
  @override
  Stream<int> watchArriving() => Stream.value(1);

  @override
  Future<Receipt?> receipt(String receiptId) async => Receipt(
    id: receiptId,
    number: '7K3F-0042',
    soldAt: _soldAt,
    method: PaymentMethod.cash,
    amountPaid: 6000,
    paidBy: const {PaymentMethod.cash: 6000},
    arriving: (here: 6, of: 10),
    lines: [
      for (var i = 0; i < 6; i++)
        ReceiptLine(name: 'Product $i', qty: 1, unitPrice: 1000, total: 1000),
    ],
  );
}
