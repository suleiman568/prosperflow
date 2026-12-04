import 'dart:math';

import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:prosperflow/src/data/data_store.dart';
import 'package:prosperflow/src/data/db/app_database.dart';
import 'package:prosperflow/src/data/drift_store.dart';
import 'package:prosperflow/src/data/memory_store.dart';
import 'package:prosperflow/src/data/models.dart';

/// History must reconcile with Reports. This is the test that holds it to
/// that.
///
/// Every comparison is against the numbers Reports and the dashboard put on
/// screen, read through the same store calls they use — never against a
/// re-derivation in this file, which could share a mistake with History.
///
/// Reports has no per-day figure: its periods are rolling, so "This Week"
/// starts exactly seven days before now, part-way through a day. So the
/// claim is proved three ways:
///
///  * per day, against Reports' own rows for that day — the export bundle,
///    which is first checked equal to the on-screen totals;
///  * in sum, against All Time;
///  * for This Week and This Month, as the full days inside the window plus
///    the part of the cut-off day after the cut.
///
/// It runs on a generated ledger of 45 days — seeded, so every run sees the
/// same one — plus hand-placed rows on every edge that has broken this kind
/// of code before: midnight, the last second of a day, two rows in one
/// second, rows either side of each rolling cut, a deleted expense, a deleted
/// product, credit owed, credit collected, and a credit sale whose credit
/// row has not arrived yet.

/// Shared with `history_export_test.dart`, which holds the exports to the
/// same ledger.
class HistoryLedger {
  HistoryLedger({
    required this.products,
    required this.deletedProductId,
    required this.sales,
    required this.credits,
    required this.expenses,
    required this.deletedExpenses,
  });

  final List<Product> products;
  final String deletedProductId;
  final List<Sale> sales;
  final List<Credit> credits;
  final List<Expense> expenses;
  final List<Expense> deletedExpenses;

  factory HistoryLedger.generate(DateTime now) {
    final rng = Random(20261203);

    const products = [
      Product(
        id: 'p-palm',
        name: 'Palm Oil (25L)',
        unit: 'bottles',
        stock: 99,
        buyPrice: 6800,
        sellPrice: 9200,
      ),
      Product(
        id: 'p-yam',
        name: 'Yam (per tuber)',
        unit: 'tubers',
        stock: 99,
        buyPrice: 1200,
        sellPrice: 2500,
      ),
      Product(
        id: 'p-water',
        name: 'Bottled Water (500ml)',
        unit: 'packs',
        stock: 99,
        buyPrice: 800,
        sellPrice: 1200,
      ),
      // Soft-deleted: its sales still count everywhere.
      Product(
        id: 'p-veg',
        name: 'Vegetable Oil (20L)',
        unit: 'bottles',
        stock: 0,
        buyPrice: 5200,
        sellPrice: 7000,
      ),
    ];

    final today = startOfToday(now);
    final weekCut = periodStart(ReportPeriod.week, now)!;
    final monthCut = periodStart(ReportPeriod.month, now)!;

    DateTime dayOf(int back) =>
        DateTime(today.year, today.month, today.day - back);
    DateTime at(DateTime day, int second) =>
        DateTime(day.year, day.month, day.day, 0, 0, second);

    // Random rows keep clear of the rolling cuts. Reports computes its own
    // "now" a moment after this one, and a row inside that gap would land on
    // different sides of the cut for the two — a flaky test, not a bug. The
    // hand-placed rows below cover the cuts deliberately, with room to spare.
    bool nearCut(DateTime t) => [
      weekCut,
      monthCut,
    ].any((cut) => t.difference(cut).abs() < const Duration(minutes: 20));
    DateTime randomTime(DateTime day) {
      while (true) {
        final t = at(day, rng.nextInt(86400));
        if (!nearCut(t)) return t;
      }
    }

    final sales = <Sale>[];
    final credits = <Credit>[];
    final expenses = <Expense>[];
    final deletedExpenses = <Expense>[];

    void sale(
      String id,
      Product product,
      int total,
      PaymentMethod method,
      DateTime soldAt, {
      CreditStatus? credit,
    }) {
      sales.add(
        Sale(
          id: id,
          productId: product.id,
          productName: product.name,
          qty: 1,
          unitPrice: total,
          unitCost: product.buyPrice,
          total: total,
          method: method,
          fulfilment: Fulfilment.walkIn,
          customerName: method == PaymentMethod.credit ? 'Customer $id' : null,
          soldAt: soldAt,
        ),
      );
      if (credit != null) {
        credits.add(
          Credit(
            saleId: id,
            customerName: 'Customer $id',
            amount: total,
            product: '${product.name} × 1',
            status: credit,
            soldAt: soldAt,
            paidAt: credit == CreditStatus.paid ? now : null,
          ),
        );
      }
    }

    void expense(
      String id,
      int amount,
      DateTime spentOn, {
      bool deleted = false,
    }) {
      (deleted ? deletedExpenses : expenses).add(
        Expense(
          id: id,
          description: 'Expense $id',
          amount: amount,
          category: ExpenseCategory
              .values[rng.nextInt(ExpenseCategory.values.length)],
          spentOn: spentOn,
        ),
      );
    }

    // Forty-five days, so This Month's 30-day window has history on both
    // sides of it.
    for (var back = 0; back <= 44; back++) {
      final day = dayOf(back);
      // Day 41 has only expenses and day 42 only sales: a header with one
      // side at zero must still reconcile.
      final saleCount = back == 41
          ? 0
          : back == 42
          ? 1 + rng.nextInt(3)
          : rng.nextInt(5);
      final expenseCount = back == 42
          ? 0
          : back == 41
          ? 1 + rng.nextInt(2)
          : rng.nextInt(3);

      for (var i = 0; i < saleCount; i++) {
        final method = PaymentMethod.values[rng.nextInt(4)];
        CreditStatus? credit;
        if (method == PaymentMethod.credit) {
          // Owed, collected, or a credit row not pulled down yet — which
          // Reports and History must both treat as still owed.
          credit = [CreditStatus.owed, CreditStatus.paid, null][rng.nextInt(3)];
        }
        sale(
          's-$back-$i',
          products[rng.nextInt(products.length)],
          100 * (1 + rng.nextInt(500)),
          method,
          randomTime(day),
          credit: credit,
        );
      }
      for (var i = 0; i < expenseCount; i++) {
        expense(
          'e-$back-$i',
          100 * (1 + rng.nextInt(300)),
          randomTime(day),
          // About one in five is deleted, and must count nowhere.
          deleted: rng.nextInt(5) == 0,
        );
      }
    }

    // Hand-placed edges.
    final yesterday = dayOf(1);
    sale('x-midnight', products[2], 700, PaymentMethod.cash, at(today, 0));
    expense('x-expense-midnight', 600, at(today, 0));
    sale(
      'x-last-second',
      products[0],
      800,
      PaymentMethod.transfer,
      at(yesterday, 86399),
    );
    expense('x-deleted', 9999, at(today, 3600), deleted: true);
    final tie = at(dayOf(3), 12 * 3600);
    sale('x-tie', products[1], 1500, PaymentMethod.pos, tie);
    // Its own id: real ids are UUIDs, never shared by a sale and an
    // expense, and History's order relies on that (compareHistoryItems).
    expense('x-tie-e', 1500, tie);
    sale(
      'x-collected',
      products[3],
      4200,
      PaymentMethod.credit,
      at(dayOf(2), 9 * 3600),
      credit: CreditStatus.paid,
    );
    // Either side of each rolling cut, on the cut's own day: the partial day
    // that a full-day header cannot express.
    for (final (name, cut) in [('week', weekCut), ('month', monthCut)]) {
      final inside = cut.add(const Duration(minutes: 30));
      final outside = cut.subtract(const Duration(minutes: 30));
      sale('x-$name-in', products[0], 3300, PaymentMethod.cash, inside);
      sale('x-$name-out', products[1], 4400, PaymentMethod.cash, outside);
      expense('x-$name-in-e', 550, inside);
      expense('x-$name-out-e', 660, outside);
    }

    return HistoryLedger(
      products: products,
      deletedProductId: 'p-veg',
      sales: sales,
      credits: credits,
      expenses: expenses,
      deletedExpenses: deletedExpenses,
    );
  }
}

Future<DataStore> openDriftLedger(HistoryLedger l) async {
  final db = AppDatabase(NativeDatabase.memory());
  addTearDown(db.close);
  final t0 = DateTime(2026, 1, 1);
  await db.batch((b) {
    b.insertAll(db.products, [
      for (final p in l.products)
        ProductsCompanion.insert(
          id: p.id,
          name: p.name,
          unit: p.unit,
          stock: p.stock,
          buyPrice: p.buyPrice,
          sellPrice: p.sellPrice,
          updatedAt: t0,
          deleted: Value(p.id == l.deletedProductId),
        ),
    ]);
    b.insertAll(db.sales, [
      for (final s in l.sales)
        SalesCompanion.insert(
          id: s.id,
          productId: s.productId,
          qty: s.qty,
          unitPrice: s.unitPrice,
          unitCost: Value(s.unitCost),
          total: s.total,
          method: s.method,
          fulfilment: s.fulfilment,
          customerName: Value(s.customerName),
          soldAt: s.soldAt,
        ),
    ]);
    b.insertAll(db.credits, [
      for (final c in l.credits)
        CreditsCompanion.insert(
          saleId: c.saleId,
          customerName: c.customerName,
          amount: c.amount,
          product: c.product,
          status: c.status,
          soldAt: c.soldAt,
          paidAt: Value(c.paidAt),
          updatedAt: t0,
        ),
    ]);
    b.insertAll(db.expenses, [
      for (final (e, deleted) in [
        for (final e in l.expenses) (e, false),
        for (final e in l.deletedExpenses) (e, true),
      ])
        ExpensesCompanion.insert(
          id: e.id,
          description: e.description,
          amount: e.amount,
          category: e.category,
          spentOn: e.spentOn,
          updatedAt: t0,
          deleted: Value(deleted),
        ),
    ]);
  });
  return DriftStore(db);
}

Future<DataStore> openMemoryLedger(HistoryLedger l) async => MemoryStore(
  products: List.of(l.products),
  sales: List.of(l.sales),
  // The web preview removes a deleted expense outright.
  expenses: List.of(l.expenses),
  credits: List.of(l.credits),
);

const _everything = 1 << 20;

/// Each header as (Sales, Expenses, on credit).
Map<DateTime, (int, int, int)> _headers(HistoryPage page) => {
  for (final d in page.days) d.day: (d.moneyIn, d.moneyOut, d.creditOwed),
};

int _sumIn(Iterable<HistoryItem> items) =>
    items.whereType<HistorySale>().fold(0, (sum, i) => sum + i.amount);
int _sumOut(Iterable<HistoryItem> items) =>
    items.whereType<HistoryExpense>().fold(0, (sum, i) => sum + i.amount);

/// Sales on credit not yet collected, by History's own row flags.
int _sumOwed(Iterable<HistoryItem> items) => items
    .whereType<HistorySale>()
    .where((i) => i.sale.method == PaymentMethod.credit && !i.creditCollected)
    .fold(0, (sum, i) => sum + i.amount);

void main() {
  for (final (name, open) in [
    ('DriftStore', openDriftLedger),
    ('MemoryStore', openMemoryLedger),
  ]) {
    group('$name: History reconciles with Reports', () {
      late DataStore store;
      late HistoryLedger ledger;

      setUp(() async {
        ledger = HistoryLedger.generate(DateTime.now());
        store = await open(ledger);
      });

      Future<HistoryPage> wholeHistory([
        HistoryFilter filter = const HistoryFilter(),
      ]) async {
        final page = await store.watchHistory(filter, limit: _everything).first;
        expect(page.hasMore, isFalse, reason: 'everything must be loaded');
        return page;
      }

      Future<ReportData> report(ReportPeriod period) =>
          store.watchReport(period).first;

      /// What Reports holds for each day, built from Reports' own rows: its
      /// sales, its expenses, and the sales it files under its Credit line.
      Future<Map<DateTime, (int, int, int)>> reportsByDay() async {
        final bundle = await store.exportBundle(ReportPeriod.all);
        final onScreen = await report(ReportPeriod.all);
        // The anchor: these rows are what the Reports screen totals.
        expect(bundle.report.salesTotal, onScreen.salesTotal);
        expect(bundle.report.expensesTotal, onScreen.expensesTotal);

        final byDay = <DateTime, (int, int, int)>{};
        for (final sale in bundle.sales) {
          // Reports' rule for its Credit line: credit not yet collected.
          final owed =
              sale.method == PaymentMethod.credit &&
              !bundle.paidCreditSaleIds.contains(sale.id);
          final (i, o, c) = byDay[localDay(sale.soldAt)] ?? (0, 0, 0);
          byDay[localDay(sale.soldAt)] = (
            i + sale.total,
            o,
            c + (owed ? sale.total : 0),
          );
        }
        for (final expense in bundle.expenses) {
          final (i, o, c) = byDay[localDay(expense.spentOn)] ?? (0, 0, 0);
          byDay[localDay(expense.spentOn)] = (i, o + expense.amount, c);
        }
        return byDay;
      }

      test('every day, Sales, Expenses and on-credit equal what Reports holds '
          'for that day', () async {
        final history = _headers(await wholeHistory());
        final reports = await reportsByDay();

        expect(history, reports);
        // Not vacuous: the days reach back past This Month's window, and
        // include days with only money in and only money out.
        final monthCutDay = localDay(
          periodStart(ReportPeriod.month, DateTime.now())!,
        );
        expect(history.length, greaterThan(30));
        expect(history.keys.where((d) => d.isBefore(monthCutDay)), isNotEmpty);
        expect(history.values.where((v) => v.$1 == 0), isNotEmpty);
        expect(history.values.where((v) => v.$2 == 0), isNotEmpty);
        // Days with credit owed, and days of sales with none.
        expect(history.values.where((v) => v.$3 > 0), isNotEmpty);
        expect(history.values.where((v) => v.$1 > 0 && v.$3 == 0), isNotEmpty);
      });

      test('all days together equal the All Time report', () async {
        final page = await wholeHistory();
        final all = await report(ReportPeriod.all);

        expect(page.days.fold(0, (s, d) => s + d.moneyIn), all.salesTotal);
        expect(page.days.fold(0, (s, d) => s + d.moneyOut), all.expensesTotal);
        expect(
          page.days.fold(0, (s, d) => s + d.creditOwed),
          all.paymentBuckets
              .firstWhere((b) => b.method == PaymentMethod.credit)
              .amount,
          reason: 'every "on credit" note together is the Credit line',
        );
        expect(page.items.whereType<HistorySale>(), hasLength(all.salesCount));
        expect(
          page.items.whereType<HistoryExpense>(),
          hasLength(all.expensesCount),
        );
      });

      test("today's In equals Reports' Sales History for Today and the "
          "dashboard's Today's Sales", () async {
        final page = await wholeHistory();
        final today = startOfToday(DateTime.now());
        final header = page.days.firstWhere((d) => d.day == today);

        expect(header.moneyIn, (await store.watchTodayHistory().first).revenue);
        expect(header.moneyIn, (await store.watchTodayStats().first).total);
        expect(header.moneyIn, greaterThan(0), reason: 'today has sales');
      });

      for (final period in [ReportPeriod.week, ReportPeriod.month]) {
        test(
          'the day headers add up to ${period.name == 'week' ? 'This Week' : 'This Month'} '
          'on Reports',
          () async {
            final page = await wholeHistory();
            final onScreen = await report(period);
            final cut = periodStart(period, DateTime.now())!;
            final cutDay = localDay(cut);

            // Reports' window starts part-way through [cutDay]: every full day
            // after it by its header, plus that day's rows from the cut on.
            final fullDays = page.days.where((d) => d.day.isAfter(cutDay));
            final cutDayRows = page.items.where(
              (i) => localDay(i.at) == cutDay && i.at.isAfter(cut),
            );

            expect(
              fullDays.fold(0, (s, d) => s + d.moneyIn) + _sumIn(cutDayRows),
              onScreen.salesTotal,
            );
            expect(
              fullDays.fold(0, (s, d) => s + d.moneyOut) + _sumOut(cutDayRows),
              onScreen.expensesTotal,
            );
            expect(
              fullDays.fold(0, (s, d) => s + d.creditOwed) +
                  _sumOwed(cutDayRows),
              onScreen.paymentBuckets
                  .firstWhere((b) => b.method == PaymentMethod.credit)
                  .amount,
            );
            // The cut-day rows are there on purpose; make sure they are used.
            expect(_sumIn(cutDayRows), greaterThan(0));
          },
        );
      }

      test("the dashboard's This Week equals the same window", () async {
        final page = await wholeHistory();
        final cut = periodStart(ReportPeriod.week, DateTime.now())!;

        expect(
          _sumIn(page.items.where((i) => i.at.isAfter(cut))),
          (await store.watchWeekStats().first).total,
        );
      });

      for (final period in ReportPeriod.values) {
        test('each payment filter equals its Reports payment line, '
            '${period.name}', () async {
          final buckets = {
            for (final b in (await report(period)).paymentBuckets)
              b.method: b.amount,
          };
          final cut = periodStart(period, DateTime.now());

          for (final method in PaymentMethod.values) {
            final page = await wholeHistory(HistoryFilter(method: method));
            final rows = cut == null
                ? page.items
                : page.items.where((i) => i.at.isAfter(cut));

            expect(
              _sumIn(rows),
              buckets[method],
              reason:
                  '${method.name}: collected credit is cash, and Credit owed '
                  'is only what is still owed',
            );
            if (cut == null) {
              expect(
                page.days.fold(0, (s, d) => s + d.moneyIn),
                buckets[method],
                reason: '${method.name} day headers',
              );
            }
          }
          expect(buckets[PaymentMethod.credit], greaterThan(0));
        });
      }

      test('the Sales and Expenses filters each keep their own side', () async {
        final all = await report(ReportPeriod.all);
        final sales = await wholeHistory(
          const HistoryFilter(type: HistoryType.sales),
        );
        final expenses = await wholeHistory(
          const HistoryFilter(type: HistoryType.expenses),
        );

        expect(sales.days.fold(0, (s, d) => s + d.moneyIn), all.salesTotal);
        expect(sales.days.every((d) => d.moneyOut == 0), isTrue);
        expect(
          expenses.days.fold(0, (s, d) => s + d.moneyOut),
          all.expensesTotal,
        );
        expect(expenses.days.every((d) => d.moneyIn == 0), isTrue);
      });

      group('with a date range, History equals Reports', () {
        Future<HistoryPage> inRange(
          HistoryRange range, {
          PaymentMethod? method,
        }) => wholeHistory(HistoryFilter(method: method, range: range));

        int sum(HistoryPage p, int Function(HistoryDay) f) =>
            p.days.fold(0, (s, d) => s + f(d));
        int bucket(ReportData r, PaymentMethod m) =>
            r.paymentBuckets.firstWhere((b) => b.method == m).amount;

        for (final (preset, period) in [
          (HistoryPreset.thisWeek, ReportPeriod.week),
          (HistoryPreset.thisMonth, ReportPeriod.month),
          (HistoryPreset.allTime, ReportPeriod.all),
        ]) {
          test('${preset.name}: the headers add up to Reports\' '
              '${period.name}', () async {
            final page = await inRange(PresetRange(preset));
            final onScreen = await report(period);

            // Directly, header by header: a rolling range's first day is
            // already cut where Reports cuts it.
            expect(sum(page, (d) => d.moneyIn), onScreen.salesTotal);
            expect(sum(page, (d) => d.moneyOut), onScreen.expensesTotal);
            expect(
              sum(page, (d) => d.creditOwed),
              bucket(onScreen, PaymentMethod.credit),
            );
            expect(
              page.items.whereType<HistorySale>(),
              hasLength(onScreen.salesCount),
            );
            expect(
              page.items.whereType<HistoryExpense>(),
              hasLength(onScreen.expensesCount),
            );
          });

          test('${preset.name}: each payment filter adds up to its Reports '
              'line', () async {
            final onScreen = await report(period);
            for (final method in PaymentMethod.values) {
              final page = await inRange(PresetRange(preset), method: method);
              expect(
                sum(page, (d) => d.moneyIn),
                bucket(onScreen, method),
                reason: method.name,
              );
            }
          });
        }

        test("today: equals Sales History for Today and the dashboard's "
            "Today's Sales", () async {
          final page = await inRange(const PresetRange(HistoryPreset.today));

          expect(page.days.map((d) => d.day), [startOfToday(DateTime.now())]);
          expect(
            sum(page, (d) => d.moneyIn),
            (await store.watchTodayHistory().first).revenue,
          );
          expect(
            sum(page, (d) => d.moneyIn),
            (await store.watchTodayStats().first).total,
          );
        });

        test("yesterday and custom ranges: equal Reports' own rows for "
            "those days", () async {
          final reports = await reportsByDay();
          final now = DateTime.now();
          final today = startOfToday(now);
          DateTime back(int days) =>
              DateTime(today.year, today.month, today.day - days);

          for (final range in [
            const PresetRange(HistoryPreset.yesterday),
            CustomRange(today, today),
            CustomRange(back(10), back(3)),
            // Spanning This Month's cut, so whole days on both sides.
            CustomRange(back(33), back(27)),
            CustomRange(back(44), back(40)),
          ]) {
            final window = resolveHistoryRange(range, now);
            final expected = {
              for (final e in reports.entries)
                if (window.contains(e.key)) e.key: e.value,
            };
            expect(expected, isNotEmpty, reason: '$range has trading');
            expect(_headers(await inRange(range)), expected, reason: '$range');
          }
        });

        test('a rolling range counts only the part of its first day inside '
            'it', () async {
          final page = await inRange(const PresetRange(HistoryPreset.thisWeek));
          final cut = periodStart(ReportPeriod.week, DateTime.now())!;
          final header = page.days.firstWhere((d) => d.day == localDay(cut));
          final wholeDay = (await reportsByDay())[localDay(cut)]!;

          // The hand-placed sale half an hour before the cut is outside.
          expect(header.moneyIn, lessThan(wholeDay.$1));
          expect(
            header.moneyIn,
            _sumIn(page.items.where((i) => localDay(i.at) == localDay(cut))),
          );
          expect(page.items.map((i) => i.id), isNot(contains('x-week-out')));
          expect(page.items.map((i) => i.id), contains('x-week-in'));
        });

        test('every header equals the rows under it, for every range and '
            'filter', () async {
          final today = startOfToday(DateTime.now());
          for (final range in [
            for (final p in HistoryPreset.values) PresetRange(p),
            CustomRange(
              DateTime(today.year, today.month, today.day - 9),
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
              final page = await wholeHistory(filter);
              final rowsByDay = <DateTime, List<HistoryItem>>{};
              for (final item in page.items) {
                rowsByDay.putIfAbsent(localDay(item.at), () => []).add(item);
              }
              expect(_headers(page), {
                for (final MapEntry(key: day, value: rows) in rowsByDay.entries)
                  day: (_sumIn(rows), _sumOut(rows), _sumOwed(rows)),
              }, reason: '$filter');
            }
          }
        });
      });

      test('a day cut by a page boundary still reconciles', () async {
        final reports = await reportsByDay();

        for (final limit in [1, 7, 23, 60]) {
          final page = await store
              .watchHistory(const HistoryFilter(), limit: limit)
              .first;
          expect(page.hasMore, isTrue);
          for (final day in page.days) {
            expect(
              (day.moneyIn, day.moneyOut, day.creditOwed),
              reports[day.day],
              reason: 'first $limit rows, ${day.day}',
            );
          }
        }
      });

      test('every header equals the rows listed under it', () async {
        for (final filter in [
          const HistoryFilter(),
          const HistoryFilter(type: HistoryType.sales),
          const HistoryFilter(type: HistoryType.expenses),
          for (final m in PaymentMethod.values) HistoryFilter(method: m),
        ]) {
          final page = await wholeHistory(filter);
          final rowsByDay = <DateTime, List<HistoryItem>>{};
          for (final item in page.items) {
            rowsByDay.putIfAbsent(localDay(item.at), () => []).add(item);
          }
          expect(_headers(page), {
            for (final MapEntry(key: day, value: rows) in rowsByDay.entries)
              day: (_sumIn(rows), _sumOut(rows), _sumOwed(rows)),
          }, reason: '$filter');
        }
      });
    });
  }
}
