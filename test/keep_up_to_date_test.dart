import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:prosperflow/src/auth/auth_service.dart';
import 'package:prosperflow/src/data/app_scope.dart';
import 'package:prosperflow/src/data/customers.dart';
import 'package:prosperflow/src/data/models.dart';
import 'package:prosperflow/src/app.dart';
import 'package:prosperflow/src/screens/credits/credits_screen.dart';
import 'package:prosperflow/src/screens/credits/customer_screen.dart';
import 'package:prosperflow/src/screens/dashboard/dashboard_screen.dart';
import 'package:prosperflow/src/screens/day/all_days_screen.dart';
import 'package:prosperflow/src/screens/day/day_screen.dart';
import 'package:prosperflow/src/screens/expenses/expenses_screen.dart';
import 'package:prosperflow/src/screens/products/products_screen.dart';
import 'package:prosperflow/src/screens/receipt/receipt_screen.dart';
import 'package:prosperflow/src/screens/record_sale/record_sale_screen.dart';
import 'package:prosperflow/src/screens/reports/reports_screen.dart';
import 'package:prosperflow/src/screens/stock_history/stock_history_screen.dart';
import 'package:prosperflow/src/startup.dart';
import 'package:prosperflow/src/sync/sync_engine.dart';
import 'package:prosperflow/src/telemetry/error_reporter.dart';

import 'helpers.dart';
import 'pull_test.dart' show Device, FakeBackend, FakeServer;

class _EndedSignIn extends FakeBackend {
  _EndedSignIn() : super(FakeServer());

  bool signedIn = true;

  @override
  bool get canPush => signedIn;
}

class _Engine extends NoopSyncEngine {
  _Engine({this.online = true, this.behind = false, this.unsent = 0});

  final bool online;
  final bool behind;
  final int unsent;
  int catchUps = 0;

  @override
  Future<void> catchUp() async => catchUps++;

  @override
  SyncState get state => SyncState(
    online: online,
    behind: behind,
    pendingSales: unsent,
    pendingTotal: unsent,
  );
}

void main() {
  group('an open phone', () {
    Future<_Engine> open(WidgetTester tester) async {
      final engine = _Engine();
      await tester.pumpWidget(
        AppScope(
          store: fixtureStore(),
          auth: FakeAuthService(signedIn: true),
          sync: engine,
          reporter: const NoopErrorReporter(),
          child: const ProsperFlowApp(),
        ),
      );
      await tester.pumpAndSettle();
      return engine;
    }

    void lifecycle(WidgetTester tester, List<AppLifecycleState> states) =>
        states.forEach(tester.binding.handleAppLifecycleStateChanged);

    const leave = [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ];

    testWidgets('fetches every 5 minutes without being touched', (
      tester,
    ) async {
      final engine = await open(tester);
      await tester.pump(const Duration(minutes: 4));
      expect(engine.catchUps, 0);
      await tester.pump(const Duration(minutes: 1));
      expect(engine.catchUps, 1);
      await tester.pump(const Duration(minutes: 5));
      expect(engine.catchUps, 2);
    });

    testWidgets('rests while out of sight, and fetches on coming back', (
      tester,
    ) async {
      final engine = await open(tester);
      lifecycle(tester, leave);
      await tester.pump(const Duration(hours: 1));
      expect(engine.catchUps, 0);
      lifecycle(tester, [
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]);
      expect(engine.catchUps, 1);
      await tester.pump(const Duration(minutes: 5));
      expect(engine.catchUps, 2);
    });
  });

  group('the engine', () {
    test('brings in a sale made on the other phone', () async {
      final server = FakeServer();
      final front = Device(server);
      final back = Device(server, catchUpGap: Duration.zero);
      addTearDown(front.dispose);
      addTearDown(back.dispose);
      await front.claimed;
      await front.store.addProduct(
        name: 'Palm Oil',
        unit: 'bottles',
        stock: 10,
        buyPrice: 6800,
        sellPrice: 9200,
      );
      await front.sync();
      await back.claimed;
      await back.engine.catchUp();
      final id = (await back.products()).single.id;

      await front.store.recordSale(
        productId: id,
        qty: 1,
        method: PaymentMethod.cash,
        fulfilment: Fulfilment.walkIn,
      );
      await front.sync();

      await back.engine.catchUp();
      expect((await back.store.watchTodayStats().first).count, 1);
      expect((await back.products()).single.stock, 9);
    });

    test('does not fetch twice within moments', () async {
      final device = Device(FakeServer());
      addTearDown(device.dispose);
      await device.sync();
      final pulls = device.backend.pulls.length;
      expect(pulls, greaterThan(0));
      await device.engine.catchUp();
      expect(device.backend.pulls.length, pulls);
    });

    test('does nothing offline, and says so when a sync fails', () async {
      final device = Device(FakeServer());
      addTearDown(device.dispose);
      await device.claimed;

      device.connectivity.add(false);
      await pumpEventQueue();
      await device.engine.catchUp();
      expect(device.backend.pulls, isEmpty);

      device.backend.onFetch = () async => throw TimeoutException('no answer');
      device.connectivity.add(true);
      await pumpEventQueue(times: 200);
      expect(device.engine.state.behind, isTrue);

      device.backend.onFetch = null;
      await device.engine.syncNow();
      expect(device.engine.state.behind, isFalse);
    });
  });

  group('behind', () {
    test('until the first answer after being offline', () async {
      final device = Device(FakeServer());
      addTearDown(device.dispose);
      await device.sync();
      expect(device.engine.state.behind, isFalse);

      device.connectivity.add(false);
      await pumpEventQueue();
      final answer = Completer<void>();
      device.backend.onFetch = () => answer.future;
      device.connectivity.add(true);
      await pumpEventQueue(times: 50);
      expect(device.engine.state.online, isTrue);
      expect(device.engine.state.behind, isTrue);

      answer.complete();
      await pumpEventQueue(times: 200);
      expect(device.engine.state.behind, isFalse);
    });

    test('still, after trying while offline', () async {
      final device = Device(FakeServer());
      addTearDown(device.dispose);
      await device.claimed;
      device.backend.onFetch = () async => throw TimeoutException('no answer');
      await device.sync();
      device.connectivity.add(false);
      await pumpEventQueue();
      await device.engine.syncNow();
      expect(device.engine.state.behind, isTrue);
    });

    test('when opened, except on an account just created', () async {
      final device = Device(FakeServer());
      addTearDown(device.dispose);
      await device.claimed;
      await device.engine.refreshRestoreState(nothingToRestore: true);
      expect(device.engine.state.behind, isFalse);
      await device.engine.refreshRestoreState();
      expect(device.engine.state.behind, isTrue);
    });

    test('once the sign-in ends, though nobody touches the phone', () async {
      final device = Device(FakeServer());
      addTearDown(device.dispose);
      await device.claimed;
      final backend = _EndedSignIn();
      final engine = DriftSyncEngine(
        device.db,
        backend,
        connectivity: const Stream.empty(),
        reporter: const NoopErrorReporter(),
      );
      addTearDown(engine.dispose);
      await engine.syncNow();
      expect(engine.state.behind, isFalse);
      backend.signedIn = false;
      await engine.catchUp();
      expect(engine.state.signInEnded, isTrue);
    });
  });

  testWidgets('coming back to the app asks again whether it is online', (
    tester,
  ) async {
    final heard = <bool>[];
    final sub = onlineChanges(
      const Stream.empty(),
      check: () async => [ConnectivityResult.mobile],
    ).listen(heard.add);
    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await tester.pump();
    expect(heard, [true]);
    unawaited(sub.cancel());
  });

  testWidgets('no network for a moment on waking up does not stop backups', (
    tester,
  ) async {
    final heard = <bool>[];
    final sub = onlineChanges(
      const Stream.empty(),
      check: () async => [ConnectivityResult.none],
    ).listen(heard.add);
    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await tester.pump();
    expect(heard, isEmpty);
    unawaited(sub.cancel());
  });

  testWidgets('a late answer never replaces a newer change', (tester) async {
    final heard = <bool>[];
    final changes = StreamController<List<ConnectivityResult>>(sync: true);
    final answer = Completer<List<ConnectivityResult>>();
    final sub = onlineChanges(
      changes.stream,
      check: () => answer.future,
    ).listen(heard.add);
    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    changes.add([ConnectivityResult.none]);
    answer.complete([ConnectivityResult.mobile]);
    await tester.pump();
    expect(heard, [false]);
    unawaited(sub.cancel());
  });

  group('the totals notice', () {
    final customer = CustomerAccount([fixtureCredits.first]);
    final screens = <String, Widget>{
      'Home': const DashboardScreen(),
      'Products': const ProductsScreen(),
      'Reports': const ReportsScreen(),
      'Credits': const CreditsScreen(),
      'Customer': CustomerScreen(customer: customer),
      'Expenses': const ExpensesScreen(),
      'History': const StockHistoryScreen(),
      'Day': DayScreen(day: DateTime.now()),
      'All days': const AllDaysScreen(),
    };
    const missing = "Other devices' sales and payments may be missing here.";

    for (final MapEntry(key: name, value: screen) in screens.entries) {
      testWidgets('is on $name when offline, on a small phone too', (
        tester,
      ) async {
        tester.view.physicalSize = const Size(320, 568);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await pumpWithStore(
          tester,
          screen,
          sync: _Engine(online: false, unsent: 3),
        );
        await tester.pump(const Duration(seconds: 1));
        expect(
          find.textContaining(
            RegExp(
              '^📴 Offline. 3 sales saved on this phone.\n'
              "Other devices' .* may be missing here.",
            ),
          ),
          findsOneWidget,
        );
      });
    }

    testWidgets('shows after a failed sync, and not when all is well', (
      tester,
    ) async {
      await pumpWithStore(
        tester,
        const CreditsScreen(),
        sync: _Engine(behind: true),
      );
      await tester.pumpAndSettle();
      expect(find.text('⚠ Not up to date yet.\n$missing'), findsOneWidget);

      // A sale on its way for a few seconds is no reason to flash it.
      await pumpWithStore(
        tester,
        const CreditsScreen(key: Key('fresh')),
        sync: _Engine(unsent: 1),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining(missing), findsNothing);
    });
  });

  group('news arriving while staff are busy', () {
    testWidgets('does not turn the sale to another product', (tester) async {
      usePhoneSurface(tester);
      final store = fixtureStore();
      await pumpWithStore(tester, const RecordSaleScreen(), store: store);
      await tester.pump();
      expect(find.text('Palm Oil (25L)'), findsOneWidget);

      await store.addProduct(
        name: 'Aaa first now',
        unit: 'packs',
        stock: 5,
        buyPrice: 100,
        sellPrice: 200,
      );
      await tester.pumpAndSettle();
      expect(find.text('Palm Oil (25L)'), findsOneWidget);

      await store.deleteProduct(palm.id);
      await tester.pumpAndSettle();
      expect(find.text('Palm Oil (25L)'), findsOneWidget);
      expect(find.text('Deleted'), findsOneWidget);

      final before = (await store.watchTodayStats().first).count;
      await tester.ensureVisible(find.text('Record Sale').last);
      await tester.tap(find.text('Record Sale').last);
      await tester.pump();
      expect(find.textContaining('was deleted. Choose another'), findsOne);
      expect((await store.watchTodayStats().first).count, before);
      await tester.pumpAndSettle(const Duration(seconds: 5));
    });

    testWidgets('a product deleted while a question is open is not sold', (
      tester,
    ) async {
      usePhoneSurface(tester);
      final store = fixtureStore();
      await pumpWithStore(tester, const RecordSaleScreen(), store: store);
      await tester.pump();
      await tester.enterText(find.byType(TextField).first, '12');
      await tester.pump();
      await tester.tap(find.text('Record Sale').last);
      await tester.pumpAndSettle();
      // The only product there is, or one of many: the same.
      for (final product in await store.watchProducts().first) {
        await store.deleteProduct(product.id);
      }
      await tester.pumpAndSettle();
      final before = (await store.watchTodayStats().first).count;
      await tester.tap(find.text('Yes, sell'));
      await tester.pumpAndSettle();
      expect(find.textContaining('was deleted. Choose another'), findsOne);
      expect((await store.watchTodayStats().first).count, before);
    });

    testWidgets('does not lose a tap on a History sale', (tester) async {
      usePhoneSurface(tester);
      final store = fixtureStore();
      await pumpWithStore(tester, const StockHistoryScreen(), store: store);
      await tester.pumpAndSettle();
      final press = await tester.startGesture(
        tester.getCenter(find.textContaining('₦18,400').first),
      );
      await tester.pump(const Duration(milliseconds: 60));
      await store.recordSale(
        productId: yam.id,
        qty: 1,
        method: PaymentMethod.cash,
        fulfilment: Fulfilment.walkIn,
      );
      await tester.pump();
      await press.up();
      await tester.pumpAndSettle();
      expect(find.byType(ReceiptScreen), findsOneWidget);
    });
  });
}
