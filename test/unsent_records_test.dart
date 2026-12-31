import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/native.dart';
// Comes with flutter_test, which pins its version.
// ignore: depend_on_referenced_packages
import 'package:fake_async/fake_async.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

import 'package:prosperflow/src/app.dart';
import 'package:prosperflow/src/auth/auth_service.dart';
import 'package:prosperflow/src/data/app_scope.dart';
import 'package:prosperflow/src/data/data_store.dart';
import 'package:prosperflow/src/data/db/app_database.dart';
import 'package:prosperflow/src/data/drift_store.dart';
import 'package:prosperflow/src/data/memory_store.dart';
import 'package:prosperflow/src/data/models.dart';
import 'package:prosperflow/src/startup.dart';
import 'package:prosperflow/src/sync/sync_backend.dart';
import 'package:prosperflow/src/sync/sync_engine.dart';
import 'package:prosperflow/src/telemetry/error_reporter.dart';
import 'package:prosperflow/src/utils/streams.dart';

import 'credit_payments_test.dart' show SharedServer;
import 'helpers.dart';

/// A [SharedServer] whose line and session can go bad.
class _Server extends SharedServer {
  /// Answers nothing while true: neither a yes nor a no.
  bool hang = false;
  bool session = true;

  /// Whose session it is. Like the real one, it answers for nobody else.
  String user = 'trader-a';

  @override
  bool get canPush => session;

  @override
  Future<void> apply(
    String entity,
    String op,
    Map<String, dynamic> payload, {
    required String trader,
  }) => hang
      ? Completer<void>().future
      : super.apply(entity, op, payload, trader: trader);

  @override
  Future<PullPage> fetchSince(
    String entity,
    PullCursor? cursor, {
    required String trader,
    int limit = 200,
  }) async {
    if (trader != user) throw TraderChanged();
    return super.fetchSince(entity, cursor, trader: trader, limit: limit);
  }
}

DriftSyncEngine _engineOn(
  AppDatabase db,
  SyncBackend server, {
  Stream<bool> connectivity = const Stream.empty(),
}) => DriftSyncEngine(
  db,
  server,
  connectivity: connectivity,
  // Out of the way: these tests sync when they mean to.
  writeDebounce: const Duration(hours: 1),
  reporter: const NoopErrorReporter(),
);

Future<void> _addProduct(DataStore store) => store.addProduct(
  name: 'Cola 50cl',
  unit: 'cartons',
  stock: 40,
  buyPrice: 3900,
  sellPrice: 4350,
);

Future<void> _sell(DataStore store, {double qty = 1}) async => store.recordSale(
  productId: (await store.watchProducts().first).single.id,
  qty: qty,
  method: PaymentMethod.cash,
  fulfilment: Fulfilment.walkIn,
);

/// Every row of every table that holds a ledger, to compare before and after.
Future<Map<String, List<Map<String, Object?>>>> _ledger(AppDatabase db) async {
  final out = <String, List<Map<String, Object?>>>{};
  for (final table in db.allTables) {
    final name = table.actualTableName;
    out[name] = [
      for (final row
          in await db.customSelect('SELECT * FROM "$name" ORDER BY 1').get())
        // Asked again on purpose: see the PIN test below.
        if (row.data['key'] != DriftStore.managerCheckedKey('trader-a'))
          row.data,
    ];
  }
  return out;
}

void main() {
  group('updating from build 1.0.0+3 with sales waiting', () {
    late AppDatabase db;
    late DriftStore store;

    setUp(() async {
      final dir = await Directory.systemTemp.createTemp('prosperflow_v3');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/app.db');
      sqlite.sqlite3.open(file.path)
        ..execute(File('test/fixtures/build_3_waiting.sql').readAsStringSync())
        ..dispose();
      db = AppDatabase(NativeDatabase(file));
      addTearDown(db.close);
      store = DriftStore(db);
    });

    test('they are still there, then back up once each', () async {
      await store.bindToTrader('trader-a');

      final sales = await db.select(db.sales).get();
      expect(sales, hasLength(4));
      expect(sales.fold(0, (sum, s) => sum + s.total), 28275);
      expect((await store.watchProducts().first).single.stock, 33.5);
      expect((await store.watchCredits().first).single.balance, 10050);

      final server = _Server();
      final engine = _engineOn(db, server);
      addTearDown(engine.dispose);
      final waiting = await store.unsentOnPhone();
      expect(waiting.single.sales, 3);
      expect(waiting.single.shopName, 'Demo Drinks');

      expect((await engine.syncNow()).failed, isFalse);

      expect(engine.state.hasPending, isFalse);
      expect(engine.state.hasStuck, isFalse);
      expect(server.tables['sale'], hasLength(3));
      expect(server.tables['credit_payment'], hasLength(1));
      expect(server.tables['expense'], hasLength(1));
      expect(await db.select(db.sales).get(), hasLength(4));
      expect(await store.unsentOnPhone(), isEmpty);
    });

    test('they survive another account using the phone', () async {
      final before = await _ledger(db);

      await store.bindToTrader('trader-b');
      expect(await db.select(db.sales).get(), isEmpty);
      await store.bindToTrader('trader-a');

      expect(await _ledger(db), before);
    });
  });

  group('another account signs in', () {
    late AppDatabase db;
    late DriftStore store;

    setUp(() async {
      db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      store = DriftStore(db);
      await store.bindToTrader('trader-a');
      await _addProduct(store);
      await _sell(store);
    });

    test('never sees or sends what the first one left', () async {
      await store.bindToTrader('trader-b');
      final server = _Server();
      final engine = _engineOn(db, server);
      addTearDown(engine.dispose);
      await engine.syncNow();

      expect(await store.watchProducts().first, isEmpty);
      expect(server.tables, isEmpty);
      final held = (await store.unsentOnPhone()).single;
      expect(held.traderId, 'trader-a');
      expect(held.sales, 1);
      expect(held.setAside, isTrue);
    });

    test('both keep their own unsent records, whoever comes back', () async {
      await store.bindToTrader('trader-b');
      await _addProduct(store);
      await _sell(store, qty: 2);
      await _sell(store, qty: 3);

      await store.bindToTrader('trader-a');
      expect((await db.select(db.sales).get()).single.qty, 1);
      expect((await store.unsentOnPhone()).map((r) => (r.traderId, r.sales)), [
        ('trader-a', 1),
        ('trader-b', 2),
      ]);

      await store.bindToTrader('trader-b');
      expect(await db.select(db.sales).get(), hasLength(2));
      final server = _Server();
      final engine = _engineOn(db, server);
      addTearDown(engine.dispose);
      await engine.syncNow();
      expect(server.tables['sale'], hasLength(2));
    });

    test(
      'a refused sale comes back still refused, and can be retried',
      () async {
        final server = _Server()..refuse = (entity) => entity == 'sale';
        final engine = _engineOn(db, server);
        addTearDown(engine.dispose);
        await engine.syncNow();
        expect(engine.state.stuckSales, 1);

        await store.bindToTrader('trader-b');
        await store.bindToTrader('trader-a');
        server.refuse = (_) => false;
        await engine.retryStuck();

        expect(server.tables['sale'], hasLength(1));
        expect(await store.unsentOnPhone(), isEmpty);
      },
    );

    test('a logo comes back too', () async {
      final logo = Uint8List.fromList([0, 1, 254, 255]);
      await store.saveBusinessProfile(name: 'Demo', phone: null, logo: logo);

      await store.bindToTrader('trader-b');
      await store.bindToTrader('trader-a');

      expect((await store.watchBusinessProfile().first)!.logo, logo);
    });

    test('nothing is kept when everything was backed up', () async {
      final engine = _engineOn(db, _Server());
      addTearDown(engine.dispose);
      await engine.syncNow();

      await store.bindToTrader('trader-b');

      final keys = (await db.select(db.meta).get()).map((m) => m.key);
      expect(
        keys.where((k) => k.startsWith(DriftStore.heldKeyPrefix)),
        isEmpty,
      );
    });

    test("its rows never join the first one's ledger", () async {
      // Signed in as B, but B has not been let past the question yet.
      final server = _Server()..user = 'trader-b';
      server.tables['expense'] = {
        'e1': {
          'id': 'e1',
          'trader_id': 'trader-b',
          'description': 'Rent',
          'amount': 5000,
          'category': 'rent',
          'spent_on': '2026-12-31T00:00:00.000Z',
          'updated_at': '2026-12-31T00:00:00.000Z',
          'deleted': false,
          SupabaseSyncBackend.watermarkColumn: '2026-12-31T00:00:00.000Z',
        },
      };
      final engine = _engineOn(db, server);
      addTearDown(engine.dispose);

      await engine.syncNow();

      expect(await db.select(db.expenses).get(), isEmpty);
      // Nor is "nothing there" taken as the first one's answer.
      final keys = (await db.select(db.meta).get()).map((m) => m.key);
      expect(keys.where((k) => k.startsWith('restored:')), isEmpty);
      expect(keys.where((k) => k.startsWith('cursor:')), isEmpty);
    });

    test('whether there is a PIN is asked again on coming back', () async {
      final engine = _engineOn(db, _Server());
      addTearDown(engine.dispose);
      await engine.syncNow();
      Future<bool> checked() async => (await db.select(db.meta).get()).any(
        (m) => m.key == DriftStore.managerCheckedKey('trader-a'),
      );
      expect(await checked(), isTrue);
      await _sell(store);

      await store.bindToTrader('trader-b');
      await store.bindToTrader('trader-a');

      // One may have been set on another phone meanwhile.
      expect(await checked(), isFalse);
      expect((await store.unsentOnPhone()).single.sales, 1);
    });

    test('closing the app on the question is not a yes', () async {
      final auth = FakeAuthService();
      await auth.signIn(email: 'trader-b', password: 'password');

      final startup = await startUp(
        db: db,
        store: store,
        reporter: const NoopErrorReporter(),
        connect: () async => BackendConnection(
          auth: auth,
          backend: _Server()..user = 'trader-b',
          connectivity: const Stream.empty(),
          initiallyOnline: false,
        ),
      );
      addTearDown((startup as StartupReady).sync.dispose);

      expect(auth.isSignedIn, isFalse);
      final waiting = (await store.unsentOnPhone()).single;
      expect(waiting.traderId, 'trader-a');
      expect(waiting.setAside, isFalse);
    });
  });

  group('a sync says what really happened', () {
    test('a request that never gets an answer does not stop backup', () {
      fakeAsync((async) {
        final db = AppDatabase(NativeDatabase.memory());
        final store = DriftStore(db);
        final server = _Server();
        late DriftSyncEngine engine;
        void run(Future<void> Function() step, Duration time) {
          unawaited(step());
          async.elapse(time);
        }

        run(() async {
          await store.bindToTrader('trader-a');
          await _addProduct(store);
          engine = _engineOn(db, server);
          await engine.syncNow();
        }, const Duration(seconds: 5));
        late String product;
        run(() async {
          product = (await db.select(db.products).get()).single.id;
        }, const Duration(seconds: 1));
        server.hang = true;
        run(() async {
          await store.recordSale(
            productId: product,
            qty: 1,
            method: PaymentMethod.cash,
            fulfilment: Fulfilment.walkIn,
          );
          await engine.syncNow();
        }, const Duration(seconds: 30));
        expect(engine.state.pendingSales, 1);

        server.hang = false;
        async.elapse(const Duration(minutes: 5));

        expect(server.tables['sale'], hasLength(1));
        expect(engine.state.hasPending, isFalse);
        engine.dispose();
        unawaited(db.close());
        async.elapse(const Duration(seconds: 1));
      });
    });

    test('asking during a sync gets the result of the next one', () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      final store = DriftStore(db);
      await store.bindToTrader('trader-a');
      await _addProduct(store);
      await _sell(store);
      final server = _Server();
      final engine = _engineOn(db, server);
      addTearDown(engine.dispose);

      final first = engine.syncNow();
      await engine.syncNow();

      expect(engine.state.hasPending, isFalse);
      expect((await first).pushedSales, 1);
    });

    test('a corrected sale is counted as one sale backed up', () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      final store = DriftStore(db);
      await store.bindToTrader('trader-a');
      await _addProduct(store);
      await _sell(store);
      await store.deleteSale((await db.select(db.sales).get()).single.id);
      final engine = _engineOn(db, _Server());
      addTearDown(engine.dispose);
      expect((await engine.syncNow()).pushedSales, 1);
    });

    test('an ended sign-in is not a backup', () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      final store = DriftStore(db);
      await store.bindToTrader('trader-a');
      await _addProduct(store);
      final engine = _engineOn(db, _Server()..session = false);
      addTearDown(engine.dispose);

      expect((await engine.syncNow()).signedOut, isTrue);
      expect(engine.state.lastSyncAt, isNull);
    });

    test('a refused sale with a correction waiting counts once', () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      final store = DriftStore(db);
      await store.bindToTrader('trader-a');
      await _addProduct(store);
      await _sell(store);
      final engine = _engineOn(
        db,
        _Server()..refuse = (entity) => entity == 'sale',
      );
      addTearDown(engine.dispose);
      await engine.syncNow();
      final sale = (await db.select(db.sales).get()).single.id;
      await store.deleteSale(sale);
      // Lets the engine see the new change.
      await engine.watchState().firstWhere((s) => s.hasPending);

      expect(engine.state.hasStuck, isTrue);
      expect(engine.state.unsentSales, 1);
    });

    test('a sale corrected before it was sent counts once', () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      final store = DriftStore(db);
      await store.bindToTrader('trader-a');
      await _addProduct(store);
      await _sell(store);
      final sale = (await db.select(db.sales).get()).single.id;
      await store.deleteSale(sale);

      expect((await store.unsentOnPhone()).single.sales, 1);
    });
  });

  group('signing out with records waiting', () {
    late FakeAuthService auth;

    Future<void> open(WidgetTester tester, _Sync sync, {Size? size}) async {
      usePhoneSurface(tester);
      if (size != null) tester.view.physicalSize = size;
      auth = FakeAuthService(signedIn: true);
      await tester.pumpWidget(
        AppScope(
          store: fixtureStore(),
          auth: auth,
          sync: sync,
          reporter: const NoopErrorReporter(),
          child: const ProsperFlowApp(),
        ),
      );
      await tester.pump();
      await tester.tap(find.byIcon(Icons.power_settings_new_rounded));
      await tester.pumpAndSettle();
    }

    testWidgets('says how many, and Back up now sends them', (tester) async {
      final sync = _Sync(waiting: 3);
      await open(tester, sync);
      expect(find.text('3 sales not backed up'), findsOneWidget);

      await tester.tap(find.text('Back up now'));
      await tester.pumpAndSettle();

      expect(find.text('✅ Everything is backed up'), findsOneWidget);
      expect(auth.isSignedIn, isTrue);
      await tester.tap(find.text('Sign out'));
      await tester.pumpAndSettle();
      expect(auth.isSignedIn, isFalse);
    });

    testWidgets('offline, it says so and stays signed in', (tester) async {
      await open(tester, _Sync(waiting: 3, online: false));
      expect(find.textContaining('You are offline'), findsOneWidget);

      await tester.tap(find.text('Back up now'));
      await tester.pumpAndSettle();
      expect(find.textContaining('No internet'), findsOneWidget);

      await tester.tap(find.text('Stay signed in'));
      await tester.pumpAndSettle();
      expect(auth.isSignedIn, isTrue);
    });

    testWidgets('refused records do not trap anyone', (tester) async {
      await open(tester, _Sync(refused: 2), size: const Size(390, 568));
      expect(find.text('2 sales not backed up'), findsOneWidget);
      expect(
        find.textContaining('The server refused 2 changes'),
        findsOneWidget,
      );
      expect(find.text('Back up now'), findsNothing);

      await tester.ensureVisible(find.text('Sign out anyway'));
      await tester.tap(find.text('Sign out anyway'));
      await tester.pumpAndSettle();
      expect(auth.isSignedIn, isFalse);
    });

    testWidgets('an ended sign-in says to sign in again', (tester) async {
      await open(tester, _Sync(waiting: 1, signedOut: true));
      await tester.tap(find.text('Back up now'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Your sign-in has ended'), findsOneWidget);
      expect(find.text('Sign out anyway'), findsOneWidget);
    });
  });

  group('signing in on a phone with somebody else’s unsent records', () {
    late FakeAuthService auth;
    late _HoldingStore store;

    Future<void> open(WidgetTester tester) async {
      usePhoneSurface(tester);
      auth = FakeAuthService();
      store = _HoldingStore();
      await tester.pumpWidget(
        AppScope(
          store: store,
          auth: auth,
          sync: NoopSyncEngine(),
          reporter: const NoopErrorReporter(),
          child: const ProsperFlowApp(),
        ),
      );
      await tester.pumpAndSettle();
    }

    /// Not pumpAndSettle: the button's spinner turns behind the question.
    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    Future<void> logIn(WidgetTester tester, String email) async {
      await tester.enterText(find.byType(TextField).first, email);
      await tester.enterText(find.byType(TextField).last, 'password');
      await tester.tap(find.text('Log In'));
      await settle(tester);
    }

    testWidgets('the sign-in screen says whose and how many', (tester) async {
      await open(tester);
      expect(find.text('⚠ Demo Drinks: 3 sales not backed up'), findsOneWidget);
    });

    testWidgets('their own account goes straight in', (tester) async {
      await open(tester);
      await logIn(tester, 'owner@market.ng');
      expect(store.boundTo, 'owner@market.ng');
    });

    testWidgets('another account can go back', (tester) async {
      await open(tester);
      await logIn(tester, 'other@market.ng');
      expect(store.boundTo, isNull);

      await tester.tap(find.text('Go back'));
      await tester.pumpAndSettle();
      expect(auth.isSignedIn, isFalse);
      expect(store.boundTo, isNull);
    });

    testWidgets('or carry on, so nobody is locked out', (tester) async {
      await open(tester);
      await logIn(tester, 'other@market.ng');
      await tester.tap(find.text('Use this account anyway'));
      await tester.pumpAndSettle();
      expect(store.boundTo, 'other@market.ng');
    });

    testWidgets('a new account is asked before it is created', (tester) async {
      await open(tester);
      await tester.tap(find.textContaining('Create account'));
      await tester.pumpAndSettle();
      final fields = find.descendant(
        of: find.byType(BottomSheet),
        matching: find.byType(TextField),
      );
      await tester.enterText(fields.at(0), 'New');
      await tester.enterText(fields.at(1), 'new@market.ng');
      await tester.enterText(fields.at(2), 'password');
      await tester.tap(find.text('Create Account'));
      await settle(tester);
      expect(auth.isSignedIn, isFalse);

      await tester.tap(find.text('Use this account anyway'));
      await tester.pumpAndSettle();
      expect(store.boundTo, 'new@market.ng');
    });
  });
}

/// Holds three unsent sales of owner@market.ng.
class _HoldingStore extends MemoryStore {
  String? boundTo;

  @override
  Future<void> bindToTrader(String traderId) async => boundTo = traderId;

  @override
  Future<List<UnsentRecords>> unsentOnPhone() async => const [
    UnsentRecords(
      traderId: 'owner@market.ng',
      sales: 3,
      changes: 7,
      shopName: 'Demo Drinks',
    ),
  ];
}

/// Holds what it is told to, and sends the waiting part when synced.
class _Sync extends NoopSyncEngine {
  _Sync({
    this.waiting = 0,
    this.refused = 0,
    this.online = true,
    this.signedOut = false,
  });

  int waiting;
  final int refused;
  final bool online;
  final bool signedOut;
  final _changes = StreamController<SyncState>.broadcast();

  @override
  SyncState get state => SyncState(
    online: online,
    pendingSales: waiting,
    pendingTotal: waiting,
    stuckSales: refused,
    stuckTotal: refused,
  );

  @override
  Stream<SyncState> watchState() => MultiListenStream(() async* {
    yield state;
    yield* _changes.stream;
  });

  @override
  Future<SyncResult> syncNow() async {
    if (signedOut) return const SyncResult(pushedSales: 0, signedOut: true);
    final sent = waiting;
    waiting = 0;
    _changes.add(state);
    return SyncResult(pushedSales: sent);
  }
}
