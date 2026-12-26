import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:prosperflow/src/data/data_store.dart';
import 'package:prosperflow/src/data/db/app_database.dart';
import 'package:prosperflow/src/data/drift_store.dart';
import 'package:prosperflow/src/data/models.dart';
import 'package:prosperflow/src/export/csv_export.dart';
import 'package:prosperflow/src/sync/sync_backend.dart';
import 'package:prosperflow/src/sync/sync_engine.dart';
import 'package:prosperflow/src/telemetry/error_reporter.dart';
import 'package:prosperflow/src/utils/dates.dart';

import 'helpers.dart';

bool _isTime(String key) => key.endsWith('_at') || key == 'spent_on';

/// Keeps rows as Postgres does with its clock in UTC: a time that arrives
/// with no time zone is taken to be UTC already.
class _UtcServer implements SyncBackend {
  final tables = <String, Map<String, Map<String, dynamic>>>{};

  Map<String, dynamic> only(String entity) => tables[entity]!.values.single;

  @override
  bool get canPush => true;

  @override
  Future<void> apply(
    String entity,
    String op,
    Map<String, dynamic> payload, {
    required String trader,
  }) async {
    final row = {
      for (final MapEntry(:key, :value) in payload.entries)
        key: value is String && _isTime(key) && !value.endsWith('Z')
            ? '${value}Z'
            : value,
    };
    final id = (row['id'] ?? row['sale_id']) as String;
    final table = tables[entity] ??= {};
    table[id] = {...?table[id], ...row};
  }

  @override
  Future<PullPage> fetchSince(
    String entity,
    PullCursor? cursor, {
    int limit = 200,
  }) async => PullPage(rows: [...?tables[entity]?.values], cursor: null);
}

void main() {
  group('Lagos days and times, whatever zone the phone is in', () {
    // 11:30 PM on the 23rd in Lagos, and half past midnight on the 24th.
    final late = DateTime.utc(2026, 12, 23, 22, 30);
    final afterMidnight = DateTime.utc(2026, 12, 23, 23, 30);

    test('are what the screens and exports show', () {
      for (final d in [late, late.toLocal()]) {
        expect(formatTime(d), '11:30 PM');
        expect(formatDayMonthYear(d), '23 December 2026');
        expect(formatFullDate(d), 'Wednesday, 23 December 2026');
        expect(formatIsoDate(d), '2026-12-23');
        expect(formatClock24(d), '23:30');
      }
      expect(formatTime(afterMidnight), '12:30 AM');
      expect(formatFullDate(afterMidnight), 'Thursday, 24 December 2026');
    });

    test('decide which day a late sale is reported on', () {
      Sale sale(String id, DateTime soldAt) => Sale(
        id: id,
        productId: palm.id,
        productName: palm.name,
        qty: 1,
        unitPrice: palm.sellPrice,
        total: palm.sellPrice,
        method: PaymentMethod.cash,
        fulfilment: Fulfilment.walkIn,
        soldAt: soldAt,
      );
      List<String> on(DateTime now) => [
        for (final group in buildTodayHistory(
          sales: [sale('late', late), sale('after', afterMidnight)],
          paidCreditSaleIds: const {},
          now: now,
        ).groups)
          for (final entry in group.entries) entry.saleId,
      ];

      expect(on(afterMidnight), ['after']);
      expect(startOfToday(late), lagosMoment(2026, 12, 23));
      expect(startOfToday(afterMidnight), lagosMoment(2026, 12, 24));

      final csv = buildReportCsv(
        buildExportBundle(
          period: ReportPeriod.all,
          sales: [sale('late', late)],
          expenses: const [],
          paidCreditSaleIds: const {},
          now: afterMidnight,
        ),
      );
      expect(csv, contains('2026-12-23,23:30,'));
      expect(csv, contains('Generated,2026-12-24 00:30'));
    });
  });

  group('syncing', () {
    late AppDatabase db;
    late DriftStore store;
    late _UtcServer server;
    late DriftSyncEngine engine;

    setUp(() async {
      db = AppDatabase(NativeDatabase.memory());
      store = DriftStore(db);
      await store.bindToTrader('trader-a');
      server = _UtcServer();
      engine = DriftSyncEngine(
        db,
        server,
        connectivity: const Stream<bool>.empty(),
        writeDebounce: const Duration(minutes: 5),
        reporter: const NoopErrorReporter(),
      );
      await store.addProduct(
        name: 'Mangyada 75cl',
        unit: 'bottles',
        stock: 25,
        buyPrice: 1500,
        sellPrice: 1600,
      );
    });

    tearDown(() async {
      engine.dispose();
      await db.close();
    });

    Future<String> sell({PaymentMethod method = PaymentMethod.credit}) async {
      await store.recordSale(
        productId: (await store.watchProducts().first).single.id,
        qty: 1,
        method: method,
        fulfilment: Fulfilment.walkIn,
        customerName: 'Isah',
      );
      return (await db.select(db.sales).get()).last.id;
    }

    test('every time in every kind of change is sent as UTC', () async {
      final product = (await store.watchProducts().first).single.id;
      final sale = await sell();
      await store.updateSale(
        saleId: sale,
        qty: 2,
        unitPrice: 1600,
        method: PaymentMethod.credit,
        customerName: 'Isah',
      );
      await store.markCreditPaid(sale);
      await store.deleteSale(sale);
      await store.addStock(product, 24);
      await store.reduceStock(
        productId: product,
        quantity: 1,
        reason: StockReduction.damaged,
      );
      await store.updateProduct(
        id: product,
        name: 'Mangyada',
        unit: 'bottles',
        buyPrice: null,
        sellPrice: 1700,
        lowStockThreshold: 3,
      );
      await store.addExpense(
        description: 'Fuel',
        amount: 500,
        category: ExpenseCategory.transport,
        spentOn: DateTime.now(),
      );
      await store.deleteExpense((await db.select(db.expenses).get()).single.id);
      await store.saveManagerPinHash('hash');
      await store.saveBusinessProfile(name: 'Shop');
      await store.deleteProduct(product);

      final queued = await db.select(db.outbox).get();
      expect(
        {for (final row in queued) row.entity},
        {
          'product',
          'stock_adjustment',
          'receipt',
          'sale',
          'credit',
          'credit_payment',
          'activity',
          'expense',
          'manager_settings',
          'business_profile',
        },
      );
      for (final row in queued) {
        final payload = jsonDecode(row.payloadJson) as Map<String, dynamic>;
        for (final MapEntry(:key, :value) in payload.entries) {
          if (value == null || !_isTime(key)) continue;
          expect(value, endsWith('Z'), reason: '${row.entity} ${row.op} $key');
        }
      }
    });

    test('a sale keeps its time after syncing and after every edit', () async {
      final sale = await sell();
      final soldAt = (await db.select(db.sales).get()).single.soldAt;

      Future<void> expectUnmoved(String when) async {
        expect((await engine.syncNow()).failed, isFalse);
        expect(
          (await db.select(db.sales).get()).single.soldAt,
          soldAt,
          reason: 'on the phone, $when',
        );
        for (final entity in ['sale', 'credit', 'receipt']) {
          final sent = DateTime.parse(server.only(entity)['sold_at'] as String);
          expect(
            sent.difference(soldAt).inSeconds,
            0,
            reason: '$entity on the server, $when',
          );
        }
      }

      await expectUnmoved('after syncing');
      for (final qty in [2.0, 3.0]) {
        await store.updateSale(
          saleId: sale,
          qty: qty,
          unitPrice: 1600,
          method: PaymentMethod.credit,
          customerName: 'Isah',
        );
        await expectUnmoved('after editing to $qty');
      }
    });
  });
}
