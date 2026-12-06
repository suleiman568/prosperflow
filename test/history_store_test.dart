import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:prosperflow/src/data/data_store.dart';
import 'package:prosperflow/src/data/db/app_database.dart';
import 'package:prosperflow/src/data/drift_store.dart';
import 'package:prosperflow/src/data/memory_store.dart';
import 'package:prosperflow/src/data/models.dart';

/// History's data query, run through both stores.
///
/// DriftStore answers in SQL and MemoryStore in Dart, deliberately written
/// separately. Every scenario below runs through both and must come out
/// identical — that is what checks the SQL, including the parts a single
/// implementation could get consistently wrong: day boundaries, the payment
/// bucketing of collected credits, and day totals for rows not yet loaded.

const _palm = Product(
  id: 'p-palm',
  name: 'Palm Oil (25L)',
  unit: 'bottles',
  stock: 40,
  buyPrice: 6800,
  sellPrice: 9200,
);
const _yam = Product(
  id: 'p-yam',
  name: 'Yam (per tuber)',
  unit: 'tubers',
  stock: 40,
  buyPrice: 1200,
  sellPrice: 2500,
);
const _water = Product(
  id: 'p-water',
  name: 'Bottled Water (500ml)',
  unit: 'packs',
  stock: 40,
  buyPrice: 800,
  sellPrice: 1200,
);

/// Soft-deleted before the scenario starts; its sale must keep the name.
const _veg = Product(
  id: 'p-veg',
  name: 'Vegetable Oil (20L)',
  unit: 'bottles',
  stock: 0,
  buyPrice: 5200,
  sellPrice: 2500,
);

Sale _sale(
  String id,
  Product product,
  int total,
  PaymentMethod method,
  DateTime at, {
  String? customer,
}) => Sale(
  id: id,
  productId: product.id,
  productName: product.name,
  qty: 1,
  unitPrice: total,
  unitCost: product.buyPrice,
  total: total,
  method: method,
  fulfilment: Fulfilment.walkIn,
  customerName: customer,
  soldAt: at,
);

Expense _expense(
  String id,
  int amount,
  ExpenseCategory category,
  DateTime at,
) => Expense(
  id: id,
  description: 'Expense $id',
  amount: amount,
  category: category,
  spentOn: at,
);

// Three consecutive days. Fixed dates: nothing in History reads the clock.
final _a = DateTime(2026, 11, 30); // newest
final _b = DateTime(2026, 11, 29);
final _c = DateTime(2026, 11, 28);

DateTime _at(DateTime day, int h, [int m = 0, int s = 0]) =>
    DateTime(day.year, day.month, day.day, h, m, s);

final _sales = [
  // Exactly midnight between days B and A: the first second of A. Both
  // sides of a day boundary that two loaded days share are tested here.
  _sale('s0', _water, 500, PaymentMethod.cash, _at(_a, 0)),
  _sale('s1', _palm, 9200, PaymentMethod.cash, _at(_a, 9)),
  _sale('s2', _yam, 10000, PaymentMethod.transfer, _at(_a, 11, 30)),
  // Same second as s2: the tie must break by id, the same way in both stores.
  _sale('s2b', _water, 1000, PaymentMethod.cash, _at(_a, 11, 30)),
  _sale(
    's3',
    _palm,
    18400,
    PaymentMethod.credit,
    _at(_a, 14),
    customer: 'Chioma',
  ),
  // One second before midnight: still day B.
  _sale('s4', _water, 6000, PaymentMethod.pos, _at(_b, 23, 59, 59)),
  // A credit since collected: Reports counts it as cash.
  _sale(
    's5',
    _yam,
    30000,
    PaymentMethod.credit,
    _at(_b, 10),
    customer: 'Abike',
  ),
  _sale('s6', _veg, 2500, PaymentMethod.cash, _at(_b, 8)),
  // Exactly midnight: the first second of day C, not the last of day D.
  _sale('s7', _water, 1200, PaymentMethod.cash, _at(_c, 0)),
];

final _credits = [
  Credit(
    saleId: 's3',
    customerName: 'Chioma',
    amount: 18400,
    product: 'Palm Oil (25L) × 2',
    status: CreditStatus.owed,
    soldAt: _at(_a, 14),
  ),
  Credit(
    saleId: 's5',
    customerName: 'Abike',
    amount: 30000,
    product: 'Yam (per tuber) × 12',
    status: CreditStatus.paid,
    soldAt: _at(_b, 10),
    paidAt: _at(_a, 8),
  ),
];

final _expenses = [
  // Date-picked: stored at midnight.
  _expense('e1', 8500, ExpenseCategory.delivery, _at(_a, 0)),
  _expense('e3', 18000, ExpenseCategory.stock, _at(_b, 16)),
  _expense('e4', 10000, ExpenseCategory.rent, _at(_c, 9)),
];

/// Deleted on the device; must appear nowhere, in no total.
final _deletedExpense = _expense(
  'e2',
  5000,
  ExpenseCategory.other,
  _at(_a, 12),
);

/// Rows the device has not pushed yet. The web preview has no sync, so these
/// only matter to the device store.
const _unsyncedRows = {'s1', 'e1'};
const _unsyncedCredits = {'s5'};

Future<DriftStore> _driftStore() async {
  final db = AppDatabase(NativeDatabase.memory());
  addTearDown(db.close);
  final t0 = _at(_c, 0);
  await db.batch((b) {
    b.insertAll(db.products, [
      for (final p in [_palm, _yam, _water, _veg])
        ProductsCompanion.insert(
          id: p.id,
          name: p.name,
          unit: p.unit,
          stock: p.stock,
          buyPrice: p.buyPrice,
          sellPrice: p.sellPrice,
          updatedAt: t0,
          deleted: Value(p.id == _veg.id),
          synced: const Value(true),
        ),
    ]);
    b.insertAll(db.sales, [
      for (final s in _sales)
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
          synced: Value(!_unsyncedRows.contains(s.id)),
        ),
    ]);
    b.insertAll(db.credits, [
      for (final c in _credits)
        CreditsCompanion.insert(
          saleId: c.saleId,
          customerName: c.customerName,
          amount: c.amount,
          product: c.product,
          status: c.status,
          soldAt: c.soldAt,
          paidAt: Value(c.paidAt),
          updatedAt: t0,
          synced: Value(!_unsyncedCredits.contains(c.saleId)),
        ),
    ]);
    b.insertAll(db.expenses, [
      for (final e in [..._expenses, _deletedExpense])
        ExpensesCompanion.insert(
          id: e.id,
          description: e.description,
          amount: e.amount,
          category: e.category,
          spentOn: e.spentOn,
          updatedAt: t0,
          deleted: Value(e.id == _deletedExpense.id),
          synced: Value(!_unsyncedRows.contains(e.id)),
        ),
    ]);
  });
  return DriftStore(db);
}

MemoryStore _memoryStore() => MemoryStore(
  products: [_palm, _yam, _water, _veg],
  sales: List.of(_sales),
  // The web preview removes a deleted expense outright.
  expenses: List.of(_expenses),
  credits: List.of(_credits),
);

/// Everything a page says, as plain values, so two stores can be compared
/// with one `equals`. Sync state is left out: only the device store has it.
List<Object> _shape(HistoryPage page) => [
  for (final item in page.items)
    switch (item) {
      HistorySale(:final sale, :final creditCollected) => (
        sale.id,
        sale.soldAt,
        sale.total,
        sale.productName,
        sale.method,
        creditCollected,
      ),
      HistoryExpense(:final expense) => (
        expense.id,
        expense.spentOn,
        expense.amount,
        expense.description,
      ),
    },
  for (final day in page.days)
    (day.day, day.moneyIn, day.moneyOut, day.creditOwed),
  page.hasMore,
];

List<String> _ids(HistoryPage page) => [for (final i in page.items) i.id];

Map<DateTime, (int, int)> _totals(HistoryPage page) => {
  for (final d in page.days) d.day: (d.moneyIn, d.moneyOut),
};

const _all = HistoryFilter();

void main() {
  for (final (name, open) in [
    ('DriftStore', _driftStore),
    ('MemoryStore', () async => _memoryStore()),
  ]) {
    group(name, () {
      late DataStore store;
      setUp(() async => store = await open());

      Future<HistoryPage> page(HistoryFilter filter, {int limit = 100}) =>
          store.watchHistory(filter, limit: limit).first;

      test('sales and expenses interleave newest first', () async {
        final p = await page(_all);

        expect(_ids(p), [
          // Day A. s2 and s2b share a second, as do s0 and e1 at midnight;
          // the higher id comes first.
          's3', 's2b', 's2', 's1', 's0', 'e1',
          // Day B. s4 is one second before midnight.
          's4', 'e3', 's5', 's6',
          // Day C. s7 is exactly midnight.
          'e4', 's7',
        ]);
        expect(p.hasMore, isFalse);
      });

      test('each day header totals that day: in from sales, out from '
          'expenses', () async {
        final p = await page(_all);

        expect(p.days.map((d) => d.day), [_a, _b, _c]);
        expect(_totals(p), {
          _a: (18400 + 1000 + 10000 + 9200 + 500, 8500),
          _b: (6000 + 30000 + 2500, 18000),
          _c: (1200, 10000),
        });
      });

      test('each day notes the credit in its sales still owed', () async {
        final owed = {
          for (final d in (await page(_all)).days) d.day: d.creditOwed,
        };

        // s3 is owed; s5 on day B was collected, so B owes nothing.
        expect(owed, {_a: 18400, _b: 0, _c: 0});
      });

      test('the credit note follows the filter', () async {
        final cash = await page(
          const HistoryFilter(method: PaymentMethod.cash),
        );
        final credit = await page(
          const HistoryFilter(method: PaymentMethod.credit),
        );
        final expenses = await page(
          const HistoryFilter(type: HistoryType.expenses),
        );

        expect(cash.days.every((d) => d.creditOwed == 0), isTrue);
        expect({for (final d in credit.days) d.day: d.creditOwed}, {_a: 18400});
        expect(expenses.days.every((d) => d.creditOwed == 0), isTrue);
      });

      test('a deleted expense is in no row and no total', () async {
        final p = await page(_all);

        expect(_ids(p), isNot(contains('e2')));
        expect(_totals(p)[_a]!.$2, 8500, reason: 'not 8500 + 5000');
      });

      test('a sale of a deleted product keeps its name', () async {
        final p = await page(_all);
        final s6 = p.items.whereType<HistorySale>().firstWhere(
          (i) => i.id == 's6',
        );

        expect(s6.sale.productName, 'Vegetable Oil (20L)');
      });

      test('a credit is marked collected only once it has been', () async {
        final p = await page(_all);
        final collected = {
          for (final i in p.items.whereType<HistorySale>())
            i.id: i.creditCollected,
        };

        expect(collected['s5'], isTrue);
        expect(collected['s3'], isFalse);
        expect(
          collected.entries.where((e) => e.value).map((e) => e.key),
          ['s5'],
          reason: 'never true for a sale that was not on credit',
        );
      });

      group('loading by page', () {
        test('stops at the limit and says there is more', () async {
          final p = await page(_all, limit: 7);

          expect(_ids(p), ['s3', 's2b', 's2', 's1', 's0', 'e1', 's4']);
          expect(p.hasMore, isTrue);
        });

        test('a day cut by the page boundary still shows its whole '
            'total', () async {
          // Only s4 of day B's four rows is loaded.
          final p = await page(_all, limit: 7);

          expect(p.days.map((d) => d.day), [_a, _b]);
          expect(
            _totals(p)[_b],
            (6000 + 30000 + 2500, 18000),
            reason: 'summed from the database, not from the loaded rows',
          );
        });

        test('days with nothing loaded yet get no header', () async {
          final p = await page(_all, limit: 7);

          expect(_totals(p).containsKey(_c), isFalse);
        });

        test('loading more extends the list without reordering it', () async {
          final small = await page(_all, limit: 4);
          final larger = await page(_all, limit: 9);

          expect(_ids(larger).take(4), _ids(small));
        });

        test('a limit exactly the size of the history has no more', () async {
          final p = await page(_all, limit: 12);

          expect(p.items, hasLength(12));
          expect(p.hasMore, isFalse);
        });
      });

      group('date ranges', () {
        test('a single day shows that day, whole', () async {
          final p = await page(HistoryFilter(range: CustomRange(_b, _b)));

          expect(_ids(p), ['s4', 'e3', 's5', 's6']);
          expect(_totals(p), {_b: (6000 + 30000 + 2500, 18000)});
        });

        test('midnight belongs to the day it starts', () async {
          // s0 and e1 sit at exactly midnight between B and A: day A's.
          final a = await page(HistoryFilter(range: CustomRange(_a, _a)));
          final b = await page(HistoryFilter(range: CustomRange(_b, _b)));
          final c = await page(HistoryFilter(range: CustomRange(_c, _c)));

          expect(_ids(a), containsAll(['s0', 'e1']));
          expect(_ids(b), isNot(contains('s0')));
          // s7 at the very start of day C.
          expect(_ids(c), contains('s7'));
        });

        test('a span of days includes both ends and nothing outside', () async {
          final p = await page(HistoryFilter(range: CustomRange(_b, _a)));

          expect(p.days.map((d) => d.day), [_a, _b]);
          expect(_ids(p), isNot(contains('s7')));
          expect(_ids(p), isNot(contains('e4')));
        });

        test('a range with nothing in it is empty, not an error', () async {
          final p = await page(
            HistoryFilter(
              range: CustomRange(DateTime(2026, 1, 1), DateTime(2026, 1, 31)),
            ),
          );

          expect(p.items, isEmpty);
          expect(p.days, isEmpty);
          expect(p.hasMore, isFalse);
        });

        test('combines with the payment filter', () async {
          final p = await page(
            HistoryFilter(
              method: PaymentMethod.cash,
              range: CustomRange(_b, _b),
            ),
          );

          // Cash on day B: s6, and s5 — a collected credit, as Reports
          // counts it.
          expect(_ids(p), ['s5', 's6']);
          expect(_totals(p), {_b: (30000 + 2500, 0)});
        });

        test('combines with the type filter', () async {
          final p = await page(
            HistoryFilter(
              type: HistoryType.expenses,
              range: CustomRange(_b, _a),
            ),
          );

          expect(_ids(p), ['e1', 'e3']);
        });

        test('Today and Yesterday follow the real clock', () async {
          for (final preset in [HistoryPreset.today, HistoryPreset.yesterday]) {
            final p = await page(HistoryFilter(range: PresetRange(preset)));
            // The scenario is fixed in late November 2026; whatever today
            // is, these rows are not on it unless today is one of those days.
            final days = {_a, _b, _c};
            final window = resolveHistoryRange(
              PresetRange(preset),
              DateTime.now(),
            );
            final expected = days.where((d) => window.contains(d));
            expect(
              p.days.map((d) => d.day).toSet(),
              expected.toSet(),
              reason: preset.name,
            );
          }
        });
      });

      group('filters', () {
        test('Sales hides expenses and zeroes Out', () async {
          final p = await page(const HistoryFilter(type: HistoryType.sales));

          expect(p.items.whereType<HistoryExpense>(), isEmpty);
          expect(p.days.every((d) => d.moneyOut == 0), isTrue);
          expect(_totals(p)[_a]!.$1, 18400 + 1000 + 10000 + 9200 + 500);
        });

        test('Expenses hides sales and zeroes In', () async {
          final p = await page(const HistoryFilter(type: HistoryType.expenses));

          expect(_ids(p), ['e1', 'e3', 'e4']);
          expect(p.days.every((d) => d.moneyIn == 0), isTrue);
        });

        test(
          'Cash includes a collected credit, as Reports counts it',
          () async {
            final p = await page(
              const HistoryFilter(method: PaymentMethod.cash),
            );

            expect(_ids(p), ['s2b', 's1', 's0', 's5', 's6', 's7']);
            expect(_totals(p)[_b]!.$1, 30000 + 2500);
          },
        );

        test('Credit shows only credit still owed', () async {
          final p = await page(
            const HistoryFilter(method: PaymentMethod.credit),
          );

          expect(_ids(p), ['s3']);
          expect(_totals(p), {_a: (18400, 0)});
        });

        test('Transfer and POS each show their own sales', () async {
          final transfer = await page(
            const HistoryFilter(method: PaymentMethod.transfer),
          );
          final pos = await page(
            const HistoryFilter(method: PaymentMethod.pos),
          );

          expect(_ids(transfer), ['s2']);
          expect(_ids(pos), ['s4']);
        });

        test('choosing a payment method hides expenses, which have '
            'none', () async {
          final p = await page(
            const HistoryFilter(
              type: HistoryType.all,
              method: PaymentMethod.cash,
            ),
          );

          expect(p.items.whereType<HistoryExpense>(), isEmpty);
          expect(p.days.every((d) => d.moneyOut == 0), isTrue);
        });
      });
    });
  }

  group('both stores give the same answer', () {
    // The SQL is checked here: a page that differs from the in-memory
    // implementation in any row, order, flag or total fails.
    for (final range in [
      HistoryRange.allTime,
      CustomRange(_b, _b),
      CustomRange(_c, _b),
      CustomRange(_a, _a),
    ]) {
      for (final filter in [
        HistoryFilter(range: range),
        HistoryFilter(type: HistoryType.sales, range: range),
        HistoryFilter(type: HistoryType.expenses, range: range),
        for (final method in PaymentMethod.values)
          HistoryFilter(method: method, range: range),
      ]) {
        for (final limit in [1, 3, 6, 7, 9, 12, 50]) {
          test('${filter.type.name}'
              '${filter.method == null ? '' : ' / ${filter.method!.name}'}, '
              '${filter.range}, first $limit', () async {
            final drift = await (await _driftStore())
                .watchHistory(filter, limit: limit)
                .first;
            final memory = await _memoryStore()
                .watchHistory(filter, limit: limit)
                .first;

            expect(_shape(drift), _shape(memory));
          });
        }
      }
    }
  });

  group('on the device', () {
    late DriftStore store;
    setUp(() async => store = await _driftStore());

    Future<HistoryPage> page() => store.watchHistory(_all, limit: 100).first;

    bool syncedOf(HistoryPage p, String id) =>
        p.items.firstWhere((i) => i.id == id).synced;

    test('a row not pushed yet says so', () async {
      final p = await page();

      expect(syncedOf(p, 's1'), isFalse);
      expect(syncedOf(p, 'e1'), isFalse);
      expect(syncedOf(p, 's2'), isTrue);
      expect(syncedOf(p, 'e3'), isTrue);
    });

    test('a collected credit is not synced until the collection is', () async {
      // s5's sale row reached the server; its credit being marked paid has
      // not. The row is showing a fact the server does not have yet.
      final p = await page();

      expect(syncedOf(p, 's5'), isFalse);
      expect(syncedOf(p, 's3'), isTrue);
    });

    test('updates as soon as something is recorded', () async {
      final pages = <HistoryPage>[];
      final sub = store.watchHistory(_all, limit: 100).listen(pages.add);
      addTearDown(sub.cancel);
      await pumpEventQueue();

      await store.addExpense(
        description: 'Fuel',
        amount: 700,
        category: ExpenseCategory.transport,
        spentOn: DateTime.now(),
      );
      await pumpEventQueue();

      final latest = pages.last.items.first;
      expect(latest, isA<HistoryExpense>());
      expect((latest as HistoryExpense).expense.description, 'Fuel');
      expect(latest.synced, isFalse);
    });

    test('the query shapes History uses read through the date '
        'indexes', () async {
      // A guard for the low-end tablet, not a proof about the exact SQL in
      // DriftStore: if the indexes are dropped or a schema change stops the
      // planner using them, this fails instead of the tablet slowing down.
      Future<String> plan(String sql) async =>
          (await store.db.customSelect('EXPLAIN QUERY PLAN $sql').get())
              .map((r) => r.read<String>('detail'))
              .join('\n');

      expect(
        await plan(
          'SELECT s.* FROM sales s '
          'LEFT JOIN products p ON p.id = s.product_id '
          'LEFT JOIN credits c ON c.sale_id = s.id '
          'ORDER BY s.sold_at DESC, s.id DESC LIMIT 51',
        ),
        contains('sales_sold_at'),
      );
      expect(
        await plan(
          'SELECT COALESCE(SUM(s.total), 0) FROM sales s '
          'LEFT JOIN credits c ON c.sale_id = s.id '
          'WHERE s.sold_at >= 0 AND s.sold_at < 86400',
        ),
        contains('sales_sold_at'),
      );
      expect(
        await plan(
          'SELECT * FROM expenses WHERE deleted = 0 '
          'ORDER BY spent_on DESC, id DESC LIMIT 51',
        ),
        contains('expenses_spent_on'),
      );
      expect(
        await plan(
          'SELECT COALESCE(SUM(e.amount), 0) FROM expenses e '
          'WHERE e.deleted = 0 AND e.spent_on >= 0 AND e.spent_on < 86400',
        ),
        contains('expenses_spent_on'),
      );
    });
  });
}
