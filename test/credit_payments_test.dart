import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

import 'package:prosperflow/src/data/customers.dart';
import 'package:prosperflow/src/data/data_store.dart';
import 'package:prosperflow/src/data/db/app_database.dart';
import 'package:prosperflow/src/data/drift_store.dart';
import 'package:prosperflow/src/data/memory_store.dart';
import 'package:prosperflow/src/data/models.dart';
import 'package:prosperflow/src/export/csv_export.dart';
import 'package:prosperflow/src/sync/sync_backend.dart';
import 'package:prosperflow/src/sync/sync_engine.dart';
import 'package:prosperflow/src/telemetry/error_reporter.dart';
import 'package:prosperflow/src/utils/dates.dart';

import 'helpers.dart';

/// Sells [total] naira on credit and returns the sale's id.
Future<String> sellOnCredit(
  DataStore store, {
  int total = 50000,
  int paidNow = 0,
  PaymentMethod paidNowMethod = PaymentMethod.cash,
  String customer = 'Musa',
  String? phone,
}) async {
  if ((await store.watchProducts().first).isEmpty) {
    await store.addProduct(
      name: 'Mangyada 25ltr',
      unit: 'jerrycans',
      stock: 100,
      buyPrice: 1,
      sellPrice: 50000,
    );
  }
  final before = {for (final c in await store.watchCredits().first) c.saleId};
  await store.recordSale(
    productId: (await store.watchProducts().first).first.id,
    qty: 1,
    method: PaymentMethod.credit,
    fulfilment: Fulfilment.walkIn,
    unitPrice: total,
    paidNow: paidNow,
    paidNowMethod: paidNowMethod,
    customerName: customer,
    customerPhone: phone,
  );
  return (await store.watchCredits().first)
      .firstWhere((c) => !before.contains(c.saleId))
      .saleId;
}

Future<Credit> creditOf(DataStore store, String sale) async =>
    (await store.watchCredits().first).firstWhere((c) => c.saleId == sale);

/// A server two phones share. Like the real one, a create never rewrites a row
/// that is there, and an update changes only the columns it is sent.
class SharedServer implements SyncBackend {
  final tables = <String, Map<String, Map<String, dynamic>>>{};
  bool Function(String entity) refuse = (_) => false;
  var _tick = 0;

  static String _pk(String entity) => entity == 'credit' ? 'sale_id' : 'id';

  @override
  bool get canPush => true;

  @override
  Future<void> apply(
    String entity,
    String op,
    Map<String, dynamic> payload, {
    required String trader,
  }) async {
    if (refuse(entity)) throw WriteRefused(entity, '${payload['id']}');
    final rows = tables[entity] ??= {};
    final id = payload[_pk(entity)] as String;
    if (op == 'create' && rows.containsKey(id)) return;
    if (op != 'create' && !rows.containsKey(id)) throw WriteRefused(entity, id);
    if (op == 'replace' &&
        payload['replaces'] != rows[id]![SupabaseSyncBackend.watermarkColumn]) {
      throw WriteRefused(entity, id);
    }
    rows[id] = {
      ...?rows[id],
      ...{...payload}..remove('replaces'),
      SupabaseSyncBackend.watermarkColumn: DateTime.utc(
        2026,
      ).add(Duration(minutes: 5 * _tick++)).toIso8601String(),
    };
  }

  @override
  Future<PullPage> fetchSince(
    String entity,
    PullCursor? cursor, {
    required String trader,
    int limit = 200,
  }) async {
    final from = cursor?.watermark.toUtc().toIso8601String() ?? '';
    final rows = [
      for (final row in (tables[entity] ?? {}).values)
        if ((row[SupabaseSyncBackend.watermarkColumn] as String).compareTo(
              from,
            ) >=
            0)
          row,
    ];
    rows.sort(
      (a, b) => (a[SupabaseSyncBackend.watermarkColumn] as String).compareTo(
        b[SupabaseSyncBackend.watermarkColumn] as String,
      ),
    );
    return PullPage(rows: rows, cursor: null);
  }
}

/// A phone signed in to [server].
class Phone {
  Phone(SharedServer server, {QueryExecutor? file})
    : db = AppDatabase(file ?? NativeDatabase.memory()) {
    store = DriftStore(db);
    engine = DriftSyncEngine(
      db,
      server,
      connectivity: const Stream.empty(),
      writeDebounce: const Duration(days: 1),
      reporter: const NoopErrorReporter(),
    );
    addTearDown(() async {
      engine.dispose();
      await db.close();
    });
  }

  final AppDatabase db;
  late final DriftStore store;
  late final DriftSyncEngine engine;

  static Future<Phone> signedIn(SharedServer server, String name) async {
    final phone = Phone(server);
    await phone.store.bindToTrader('trader-a');
    await phone.store.savePhoneName(name);
    return phone;
  }

  Future<void> sync() async => expect((await engine.syncNow()).failed, isFalse);
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  for (final (name, create) in <(String, Future<DataStore> Function())>[
    (
      'DriftStore',
      () async {
        final db = AppDatabase(NativeDatabase.memory());
        addTearDown(db.close);
        final store = DriftStore(db);
        await store.bindToTrader('trader-a');
        return store;
      },
    ),
    (
      'MemoryStore',
      () async {
        final store = MemoryStore();
        await store.bindToTrader('trader-a');
        return store;
      },
    ),
  ]) {
    group(name, () {
      late DataStore store;
      setUp(() async => store = await create());

      test('50,000 paid as 20,000, 10,000 and 20,000 ends up Paid', () async {
        final sale = await sellOnCredit(store);
        final balances = <int>[];
        for (final amount in [20000, 10000, 20000]) {
          await store.recordPayment([sale], amount);
          balances.add((await creditOf(store, sale)).balance);
        }
        expect(balances, [30000, 20000, 0]);
        final credit = await creditOf(store, sale);
        expect(credit.isPaid, isTrue);
        expect(
          credit.payments.map((p) => p.amount),
          unorderedEquals([20000, 10000, 20000]),
        );
        expect(credit.payments.first.phone, await store.phoneName());
        expect(await store.watchOwedCredits().first, isEmpty);
      });

      test('a payment on several debts clears the oldest first', () async {
        final sales = [
          for (final total in [4500, 10000, 20000])
            await sellOnCredit(store, total: total),
        ];
        final oldest = oldestFirst(await store.watchCredits().first);
        // In any order: the store decides which is oldest.
        await store.recordPayment(sales.reversed.toList(), 12000);
        var left = 12000;
        for (final debt in oldest) {
          final share = left < debt.amount ? left : debt.amount;
          left -= share;
          expect((await creditOf(store, debt.saleId)).paid, share);
        }
        await expectLater(
          store.recordPayment(sales, 22501),
          throwsA(isA<PaymentTooLarge>().having((e) => e.most, 'most', 22500)),
        );
        await store.recordPayment(sales, 22500);
        expect(await store.watchOwedCredits().first, isEmpty);
      });

      test('a payment above the balance, or of nothing, is refused', () async {
        final sale = await sellOnCredit(store);
        await store.recordPayment([sale], 20000);
        await expectLater(
          store.recordPayment([sale], 30001),
          throwsA(isA<PaymentTooLarge>().having((e) => e.most, 'most', 30000)),
        );
        for (final bad in [0, -5]) {
          await expectLater(
            store.recordPayment([sale], bad),
            throwsArgumentError,
          );
        }
        await expectLater(store.recordPayment(['x'], 1), throwsStateError);
        expect((await creditOf(store, sale)).balance, 30000);
        await store.recordPayment([sale], 30000);
        await expectLater(
          store.recordPayment([sale], 1),
          throwsA(isA<PaymentTooLarge>()),
        );
      });

      test('paid now leaves only the rest on credit', () async {
        final sale = await sellOnCredit(store, paidNow: 20000, phone: '0803');
        final credit = await creditOf(store, sale);
        expect(
          (credit.amount, credit.paidNow, credit.balance),
          (30000, 20000, 30000),
        );
        expect(credit.customerPhone, '0803');
        expect((await store.sale(sale))!.total, 50000);
        expect((await store.sale(sale))!.paidNow, 20000);
        await expectLater(
          sellOnCredit(store, paidNow: 50001),
          throwsA(isA<LessThanPaid>()),
        );
        expect(await store.watchCredits().first, hasLength(1));
      });

      test(
        'the receipt and the report count only what was collected',
        () async {
          final sale = await sellOnCredit(store, paidNow: 20000);
          final receipt = (await store.receiptForSale(sale))!;
          expect((receipt.amountPaid, receipt.balance), (20000, 30000));

          await store.recordPayment([sale], 10000);
          final later = (await store.receiptForSale(sale))!;
          expect(
            (later.amountPaid, later.paidLater, later.balance),
            (20000, 10000, 20000),
          );
          final report = await store.watchReport(ReportPeriod.all).first;
          expect(report.salesTotal, 50000);
          expect(report.fromCredit, {PaymentMethod.cash: 30000});
          final today = await store.watchTodayHistory().first;
          expect(today.creditPayments, 1);
          expect(today.creditPaid, {PaymentMethod.cash: 10000});
          expect(today.groups.single.entries.single.owed, 20000);
          expect(
            {for (final b in report.paymentBuckets) b.method: b.amount},
            {
              PaymentMethod.cash: 30000,
              PaymentMethod.transfer: 0,
              PaymentMethod.pos: 0,
              PaymentMethod.credit: 20000,
            },
          );
        },
      );

      test('money lands where it was paid: cash, transfer or POS', () async {
        final sale = await sellOnCredit(
          store,
          paidNow: 5000,
          paidNowMethod: PaymentMethod.transfer,
        );
        await store.recordPayment([sale], 10000);
        await store.recordPayment([sale], 8000, method: PaymentMethod.pos);
        await store.recordPayment([sale], 7000, method: PaymentMethod.transfer);
        Future<Map<PaymentMethod, int>> buckets() async => {
          for (final b
              in (await store.watchReport(ReportPeriod.all).first)
                  .paymentBuckets)
            b.method: b.amount,
        };
        expect(await buckets(), {
          PaymentMethod.cash: 10000,
          PaymentMethod.transfer: 12000,
          PaymentMethod.pos: 8000,
          PaymentMethod.credit: 20000,
        });
        expect((await store.watchTodayHistory().first).creditPaid, {
          PaymentMethod.cash: 10000,
          PaymentMethod.pos: 8000,
          PaymentMethod.transfer: 7000,
        });
        final receipt = (await store.receiptForSale(sale))!;
        expect(receipt.paidBy.keys.single, PaymentMethod.transfer);
        final csv = buildReportCsv(await store.exportBundle(ReportPeriod.all));
        expect(csv, contains('"From credit customers, Transfer (₦)",12000'));
        expect(csv, contains(',5000,transfer,20000'));

        // Picked wrong: only the method changes, and the log says so.
        final wrong = (await creditOf(
          store,
          sale,
        )).payments.firstWhere((p) => p.amount == 10000);
        await store.editPayment(wrong, 10000, method: PaymentMethod.pos);
        expect(
          (await store.watchMoneyHistory(limit: 9).first).map((e) => e.title),
          contains('Musa (was ₦10,000 Cash, now POS)'),
        );
        await store.updateSale(
          saleId: sale,
          qty: 1,
          unitPrice: 50000,
          method: PaymentMethod.credit,
          paidNowMethod: PaymentMethod.cash,
        );
        expect(await buckets(), {
          PaymentMethod.cash: 5000,
          PaymentMethod.transfer: 7000,
          PaymentMethod.pos: 18000,
          PaymentMethod.credit: 20000,
        });

        for (final refused in [
          () => store.recordPayment([sale], 1, method: PaymentMethod.credit),
          () => store.editPayment(wrong, 1, method: PaymentMethod.credit),
          () => sellOnCredit(
            store,
            paidNow: 1,
            paidNowMethod: PaymentMethod.credit,
          ),
        ]) {
          await expectLater(refused(), throwsArgumentError);
        }
      });

      test('payments can be corrected and deleted, and the log keeps every '
          'step', () async {
        final sale = await sellOnCredit(store);
        await store.recordPayment([sale], 20000);
        await store.recordPayment([sale], 30000);
        // Both land in the same second, so pick by amount.
        var first = (await creditOf(
          store,
          sale,
        )).payments.firstWhere((p) => p.amount == 20000);

        await expectLater(
          store.editPayment(first, 20001),
          throwsA(isA<PaymentTooLarge>().having((e) => e.most, 'most', 20000)),
        );
        await store.editPayment(first, 2000);
        expect((await creditOf(store, sale)).balance, 18000);
        first = (await creditOf(
          store,
          sale,
        )).payments.firstWhere((p) => p.id == first.id);
        expect(first.amount, 2000);

        await store.deletePayment(first);
        await store.deletePayment(first); // a second tap changes nothing
        expect((await creditOf(store, sale)).balance, 20000);
        expect(await store.watchOwedCredits().first, hasLength(1));

        final log = await store.watchMoneyHistory(limit: 9).first;
        expect(log.map((e) => (e.kind, e.amount, e.title)).toSet(), {
          (MoneyEventKind.creditPaid, 20000, 'Musa'),
          (MoneyEventKind.creditPaid, 30000, 'Musa'),
          (MoneyEventKind.paymentEdited, 2000, 'Musa (was ₦20,000)'),
          (MoneyEventKind.paymentDeleted, 2000, 'Musa'),
        });
        expect(log, hasLength(4));
      });

      test('editing the sale moves the balance, but never below what was '
          'paid', () async {
        final sale = await sellOnCredit(store, paidNow: 10000);
        await store.recordPayment([sale], 15000);
        Future<void> edit(int price, {int? paidNow, String? phone}) =>
            store.updateSale(
              saleId: sale,
              qty: 1,
              unitPrice: price,
              method: PaymentMethod.credit,
              paidNow: paidNow,
              customerPhone: phone,
            );

        await edit(40000, phone: '0803');
        expect((await creditOf(store, sale)).balance, 15000);
        await edit(40000, paidNow: 5000);
        expect((await creditOf(store, sale)).balance, 20000);
        expect((await creditOf(store, sale)).customerPhone, '0803');

        await expectLater(
          edit(19999),
          throwsA(isA<LessThanPaid>().having((e) => e.paid, 'paid', 20000)),
        );
        expect((await creditOf(store, sale)).balance, 20000);
        expect((await store.sale(sale))!.total, 40000);

        await edit(20000, phone: '');
        expect((await creditOf(store, sale)).isPaid, isTrue);
        expect((await creditOf(store, sale)).customerPhone, isNull);
      });

      test('payments go with a deleted sale, and wait out a change of '
          'method', () async {
        final sale = await sellOnCredit(store);
        await store.recordPayment([sale], 20000);
        Future<void> pay(PaymentMethod method) => store.updateSale(
          saleId: sale,
          qty: 1,
          unitPrice: 50000,
          method: method,
        );
        await pay(PaymentMethod.cash);
        expect(await store.watchCredits().first, isEmpty);
        await pay(PaymentMethod.credit);
        expect((await creditOf(store, sale)).balance, 30000);
        await store.deleteSale(sale);
        expect(await store.watchCredits().first, isEmpty);
      });
    });
  }

  test('a credit an older build marked paid counts as one payment, which can '
      'be corrected', () async {
    final soldAt = DateTime(2026, 12, 1);
    final paidAt = DateTime(2026, 12, 5);
    final store = MemoryStore(
      credits: [
        Credit(
          saleId: 'old',
          customerName: 'Aisha',
          amount: 55000,
          product: 'Mangyada',
          status: CreditStatus.paid,
          soldAt: soldAt,
          paidAt: paidAt,
        ),
      ],
    );
    final payment = (await creditOf(store, 'old')).payments.single;
    expect((payment.amount, payment.paidAt), (55000, paidAt));
    expect((await creditOf(store, 'old')).isPaid, isTrue);

    await store.editPayment(payment, 40000);
    final credit = await creditOf(store, 'old');
    expect(credit.balance, 15000);
    expect(credit.payments.single.paidAt, paidAt);
  });

  test('Reports count a payment once, as cash on the day it was paid', () {
    final now = lagosMoment(2026, 12, 26, 15);
    DateTime ago(int days) => now.subtract(Duration(days: days));
    Sale sale(String id, int total, int paidNow, int days) => Sale(
      id: id,
      productId: 'p',
      productName: 'Mangyada 25ltr',
      qty: 1,
      unitPrice: total,
      unitCost: null,
      total: total,
      paidNow: paidNow,
      method: PaymentMethod.credit,
      fulfilment: Fulfilment.walkIn,
      customerName: 'Musa',
      soldAt: ago(days),
    );
    Credit credit(Sale sale, Map<int, int> payments) => Credit(
      saleId: sale.id,
      customerName: 'Musa',
      amount: sale.total - sale.paidNow,
      paidNow: sale.paidNow,
      product: 'Mangyada 25ltr × 1',
      status: CreditStatus.owed,
      soldAt: sale.soldAt,
      recorded: [
        for (final MapEntry(key: days, value: amount) in payments.entries)
          CreditPayment(
            id: '${sale.id}$days',
            saleId: sale.id,
            amount: amount,
            phone: 'Counter',
            paidAt: ago(days),
          ),
      ],
    );
    final old = sale('old', 50000, 5000, 20);
    final recent = sale('recent', 30000, 10000, 2);
    final credits = [
      credit(old, {15: 10000, 3: 20000, 0: 1000}),
      credit(recent, {1: 4000}),
      // Sold and marked paid by an older build before payments had rows.
      Credit(
        saleId: 'marked',
        customerName: 'Aisha',
        amount: 7000,
        product: 'Yam × 1',
        status: CreditStatus.paid,
        soldAt: ago(40),
        paidAt: ago(5),
      ),
    ];
    ExportBundle bundle(ReportPeriod period) => buildExportBundle(
      period: period,
      sales: [old, recent],
      expenses: const [],
      credits: credits,
      now: now,
    );
    (int, int) cashAndCredit(ReportPeriod period) {
      final buckets = {
        for (final b in bundle(period).report.paymentBuckets)
          b.method: b.amount,
      };
      return (buckets[PaymentMethod.cash]!, buckets[PaymentMethod.credit]!);
    }

    // This week: 10,000 at the till, then 4,000, 20,000, 1,000 and 7,000.
    expect(cashAndCredit(ReportPeriod.week), (42000, 16000));
    // The month adds the older sale's 5,000 at the till and first 10,000.
    expect(cashAndCredit(ReportPeriod.month), (57000, 30000));
    expect(cashAndCredit(ReportPeriod.all), (57000, 30000));
    expect(bundle(ReportPeriod.week).report.salesTotal, 30000);

    final today = buildTodayHistory(
      sales: [old, recent],
      credits: credits,
      now: now,
    );
    expect(today.isEmpty, isFalse);
    expect(today.revenue, 0);
    expect(today.creditPaid, {PaymentMethod.cash: 1000});

    final csv = buildReportCsv(bundle(ReportPeriod.week));
    expect(csv, contains('"From credit customers, Cash (₦)",42000'));
    expect(
      csv,
      contains('2026-12-23,15:00,Musa,Mangyada 25ltr × 1,20000,cash,Counter'),
    );
    expect(csv.split('CREDIT PAYMENTS').last, isNot(contains(',10000,')));
  });

  group('two phones', () {
    late SharedServer server;
    late Phone front, back;
    late String sale;

    setUp(() async {
      server = SharedServer();
      front = await Phone.signedIn(server, 'Front');
      back = await Phone.signedIn(server, 'Back');
      sale = await sellOnCredit(front.store);
      await front.sync();
      await back.sync();
    });

    Future<void> bothSync() async {
      await front.sync();
      await back.sync();
      await front.sync();
    }

    Future<void> expectBoth(void Function(Credit credit) check) async {
      for (final phone in [front, back]) {
        check(await creditOf(phone.store, sale));
      }
    }

    /// An older build's "Mark as Paid", straight onto the server.
    Future<void> markOnOldBuild() {
      final at = DateTime.utc(2026, 12, 20).toIso8601String();
      return server.apply('credit', 'update', {
        'sale_id': sale,
        'status': 'paid',
        'paid_at': at,
        'updated_at': at,
      }, trader: 'trader-a');
    }

    test('payments both took offline add up on each', () async {
      await front.store.recordPayment([sale], 20000);
      await back.store.recordPayment([sale], 10000);
      await bothSync();
      await bothSync(); // nothing is doubled by syncing again
      await expectBoth((c) {
        expect(c.balance, 20000);
        expect(c.payments.map((p) => (p.phone, p.amount)).toSet(), {
          ('Front', 20000),
          ('Back', 10000),
        });
      });
      await back.store.recordPayment([sale], 20000);
      await bothSync();
      await expectBoth((c) => expect(c.isPaid, isTrue));
      // An older build reads only the status.
      expect(server.tables['credit']![sale]!['status'], 'paid');
      expect(server.tables['credit_payment'], hasLength(3));
      expect(server.tables['activity'], hasLength(3));
    });

    test('taking too much between them keeps both and says so', () async {
      await front.store.recordPayment([sale], 50000);
      await back.store.recordPayment([sale], 20000);
      await bothSync();
      await expectBoth((c) {
        expect((c.balance, c.overpaid), (0, 20000));
        expect(c.payments, hasLength(2));
      });
      final extra = (await creditOf(
        front.store,
        sale,
      )).payments.firstWhere((p) => p.phone == 'Back');
      await front.store.deletePayment(extra);
      await bothSync();
      await expectBoth((c) => expect((c.balance, c.overpaid), (0, 0)));
    });

    test('a deletion on one and the last payment on the other leave the '
        'right balance', () async {
      await front.store.recordPayment([sale], 10000);
      await bothSync();
      final wrong = (await creditOf(back.store, sale)).payments.single;
      await front.store.recordPayment([sale], 40000); // Paid, on this phone
      await back.store.deletePayment(wrong);
      await bothSync();
      await expectBoth((c) => expect(c.balance, 10000));
    });

    test("an older build's Mark as Paid covers only what was left", () async {
      await front.store.recordPayment([sale], 23000);
      await front.sync();
      await markOnOldBuild();
      await bothSync();
      await expectBoth((c) {
        expect(c.isPaid, isTrue);
        expect(c.payments.map((p) => p.amount).toSet(), {23000, 27000});
      });
    });

    test('that mark never grows to cover a payment that is deleted, or a sale '
        'corrected upwards', () async {
      await front.store.recordPayment([sale], 23000);
      await front.sync();
      await markOnOldBuild();
      await bothSync();
      await front.store.deletePayment(
        (await creditOf(
          front.store,
          sale,
        )).payments.firstWhere((p) => p.amount == 23000),
      );
      expect((await creditOf(front.store, sale)).balance, 23000);
      await bothSync();
      await expectBoth((c) => expect(c.balance, 23000));

      await front.store.updateSale(
        saleId: sale,
        qty: 1,
        unitPrice: 60000,
        method: PaymentMethod.credit,
      );
      await bothSync();
      await expectBoth((c) => expect(c.balance, 33000));
    });

    test(
      'a second mark, after the first was deleted, can be deleted too',
      () async {
        for (var i = 0; i < 2; i++) {
          await markOnOldBuild();
          await bothSync();
          final credit = await creditOf(front.store, sale);
          expect(credit.isPaid, isTrue);
          await front.store.deletePayment(credit.payments.single);
          await bothSync();
          await expectBoth((c) => expect(c.balance, 50000));
        }
      },
    );

    test(
      'the mark corrected on both phones offline stays one payment',
      () async {
        await markOnOldBuild();
        await bothSync();
        for (final phone in [front, back]) {
          final mark = (await creditOf(phone.store, sale)).payments.single;
          expect(mark.markedPaid, isTrue);
          await phone.store.editPayment(mark, 40000);
        }
        await bothSync();
        await expectBoth((c) {
          expect(c.balance, 10000);
          expect(c.payments, hasLength(1));
        });
      },
    );

    test('parts that only together cover it still tell older builds it is '
        'paid', () async {
      await front.store.recordPayment([sale], 20000);
      await back.store.recordPayment([sale], 30000);
      await bothSync();
      await bothSync();
      final row = server.tables['credit']![sale]!;
      expect((row['status'], row['paid_at']), ('paid', null));
      final settled = row[SupabaseSyncBackend.watermarkColumn];
      await bothSync(); // and it settles: nothing goes back and forth
      expect(
        server.tables['credit']![sale]![SupabaseSyncBackend.watermarkColumn],
        settled,
      );
    });

    test('"paid" is not sent ahead of a payment the server refuses', () async {
      await front.store.recordPayment([sale], 50000);
      server.refuse = (entity) => entity == 'credit_payment';
      await front.engine.syncNow();
      expect(server.tables['credit']![sale]!['status'], 'owed');
      expect(await front.engine.watchStuck().first, hasLength(1));

      server.refuse = (_) => false;
      await front.engine.retryStuck();
      await bothSync();
      expect(server.tables['credit']![sale]!['status'], 'paid');
      await expectBoth((c) => expect(c.isPaid, isTrue));
    });

    test('paid now and the phone number reach the other phone', () async {
      final other = await sellOnCredit(
        front.store,
        paidNow: 20000,
        phone: '0803 412 7781',
      );
      await bothSync();
      final credit = await creditOf(back.store, other);
      expect(
        (credit.balance, credit.paidNow, credit.customerPhone),
        (30000, 20000, '0803 412 7781'),
      );
    });

    test('how it was paid reaches the other phone, and so does a '
        'correction', () async {
      final id = await sellOnCredit(
        front.store,
        paidNow: 20000,
        paidNowMethod: PaymentMethod.pos,
      );
      await front.store.recordPayment(
        [id],
        10000,
        method: PaymentMethod.transfer,
      );
      await bothSync();
      var credit = await creditOf(back.store, id);
      expect(credit.paidNowMethod, PaymentMethod.pos);
      expect(credit.payments.single.method, PaymentMethod.transfer);

      await back.store.editPayment(
        credit.payments.single,
        10000,
        method: PaymentMethod.cash,
      );
      await back.store.updateSale(
        saleId: id,
        qty: 1,
        unitPrice: 50000,
        method: PaymentMethod.credit,
        paidNowMethod: PaymentMethod.transfer,
      );
      await back.sync();
      await front.sync();
      credit = await creditOf(front.store, id);
      expect(credit.paidNowMethod, PaymentMethod.transfer);
      expect(credit.payments.single.method, PaymentMethod.cash);
      expect(credit.balance, 20000);
    });

    test('one phone corrects the amount and the other the method: both '
        'stay', () async {
      final id = await sellOnCredit(front.store);
      await front.store.recordPayment([id], 10000);
      await bothSync();
      Future<CreditPayment> on(Phone phone) async =>
          (await creditOf(phone.store, id)).payments.single;
      final seen = await on(back);
      await front.store.editPayment(await on(front), 5000);
      await back.store.editPayment(seen, 10000, method: PaymentMethod.pos);
      await front.sync();
      await back.sync();
      await bothSync();
      for (final phone in [front, back]) {
        final payment = await on(phone);
        expect((payment.amount, payment.method), (5000, PaymentMethod.pos));
      }

      // The same with the correction arriving while the sheet is open.
      await back.store.editPayment(seen, 10000, method: PaymentMethod.transfer);
      final payment = await on(back);
      expect((payment.amount, payment.method), (5000, PaymentMethod.transfer));
    });

    test(
      'how it was paid can be corrected on a credit they overpaid',
      () async {
        final id = await sellOnCredit(front.store);
        await front.sync();
        await back.sync();
        await front.store.recordPayment([id], 50000);
        await back.store.recordPayment([id], 50000);
        await bothSync();
        final credit = await creditOf(front.store, id);
        expect(credit.overpaid, 50000);
        final payment = credit.payments.first;
        await front.store.editPayment(
          payment,
          payment.amount,
          method: PaymentMethod.pos,
        );
        expect(
          (await creditOf(front.store, id)).payments.map((p) => p.method),
          unorderedEquals([PaymentMethod.cash, PaymentMethod.pos]),
        );
      },
    );

    test('a payment waits for its sale', () async {
      final late = await sellOnCredit(front.store);
      await front.store.recordPayment([late], 5000);
      final order = [
        for (final row in await (front.db.select(
          front.db.outbox,
        )..orderBy([(o) => OrderingTerm.asc(o.seq)])).get())
          row.entity,
      ];
      expect(order, [
        'receipt',
        'sale',
        'credit',
        'credit_payment',
        'activity',
      ]);
    });
  });

  test('v12 → v13 on a phone with real credits: every balance is kept, and '
      'what the old build skipped is fetched', () async {
    final dir = await Directory.systemTemp.createTemp('prosperflow_v13');
    final file = File('${dir.path}/app.db');
    addTearDown(() => dir.delete(recursive: true));
    final server = SharedServer();

    final setup = AppDatabase(NativeDatabase(file));
    final old = DriftStore(setup);
    await old.bindToTrader('trader-a');
    final owed = await sellOnCredit(
      old,
      total: 55000,
      customer: 'under bridge',
    );
    final paid = await sellOnCredit(old, total: 4800);
    await setup.close();
    final raw = sqlite.sqlite3.open(file.path);
    final paidAt = DateTime(2026, 12, 11).millisecondsSinceEpoch ~/ 1000;
    raw.execute('''
      UPDATE credits SET status = 'paid', paid_at = $paidAt
      WHERE sale_id = '$paid';
      INSERT INTO meta VALUES
        ('cursor:trader-a:sale', '2027-01-01T00:00:00.000Z|x'),
        ('cursor:trader-a:credit', '2027-01-01T00:00:00.000Z|x'),
        ('cursor:trader-a:product', '2027-01-01T00:00:00.000Z|x');
      $undoV13
      PRAGMA user_version = 12;
    ''');
    raw.dispose();

    final phone = Phone(server, file: NativeDatabase(file));
    expect((await creditOf(phone.store, owed)).balance, 55000);
    expect((await creditOf(phone.store, paid)).isPaid, isTrue);
    expect(
      (await creditOf(phone.store, paid)).payments.single.paidAt,
      DateTime(2026, 12, 11),
    );
    final cursors = await (phone.db.select(
      phone.db.meta,
    )..where((m) => m.key.like('cursor:%'))).get();
    expect(cursors.map((c) => c.key), ['cursor:trader-a:product']);

    // The real case: ₦23,000 of ₦55,000.
    await phone.store.recordPayment([owed], 23000);
    expect((await creditOf(phone.store, owed)).balance, 32000);
    await phone.sync();
    expect(
      server.tables['credit_payment']!.values.single,
      containsPair('amount', 23000),
    );
  });

  test('v13 → v14: payments already taken count as cash', () async {
    final dir = await Directory.systemTemp.createTemp('prosperflow_v14');
    final file = File('${dir.path}/app.db');
    addTearDown(() => dir.delete(recursive: true));
    final setup = AppDatabase(NativeDatabase(file));
    final old = DriftStore(setup);
    await old.bindToTrader('trader-a');
    final sale = await sellOnCredit(old, paidNow: 20000);
    await old.recordPayment([sale], 10000);
    await setup.close();
    sqlite.sqlite3.open(file.path)
      ..execute('''
        ALTER TABLE credit_payments DROP COLUMN method;
        ALTER TABLE sales DROP COLUMN paid_now_method;
        PRAGMA user_version = 13;
      ''')
      ..dispose();

    final phone = Phone(SharedServer(), file: NativeDatabase(file));
    final credit = await creditOf(phone.store, sale);
    expect((credit.paidNow, credit.balance), (20000, 20000));
    expect(credit.paidNowMethod, PaymentMethod.cash);
    expect(credit.payments.single.method, PaymentMethod.cash);
  });
}
