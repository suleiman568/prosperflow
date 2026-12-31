import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:prosperflow/src/data/db/app_database.dart';
import 'package:prosperflow/src/data/memory_store.dart';
import 'package:prosperflow/src/data/models.dart';
import 'package:prosperflow/src/manager/manager_pin.dart';
import 'package:prosperflow/src/app.dart';
import 'package:prosperflow/src/auth/auth_service.dart';
import 'package:prosperflow/src/data/app_scope.dart';
import 'package:prosperflow/src/screens/manager/manager_screen.dart';
import 'package:prosperflow/src/sync/sync_backend.dart';
import 'package:prosperflow/src/sync/sync_engine.dart';
import 'package:prosperflow/src/telemetry/error_reporter.dart';

import 'credit_payments_test.dart' show Phone, SharedServer;
import 'helpers.dart';

/// Lets a test act between the phone reading the PIN and replacing it.
class _Server extends SharedServer {
  Future<void> Function()? beforeWrite;
  bool answerLost = false;

  @override
  Future<void> apply(
    String entity,
    String op,
    Map<String, dynamic> payload, {
    required String trader,
  }) async {
    final before = beforeWrite;
    beforeWrite = null;
    await before?.call();
    await super.apply(entity, op, payload, trader: trader);
    if (answerLost) throw TimeoutException('no answer');
  }
}

extension on Phone {
  Future<String?> get pin => store.watchManagerPinHash().first;

  Future<void> change(String? from, String? to) =>
      engine.replaceManagerPin(from: from, to: to);

  /// What build 1.0.0+3 left behind when the PIN was changed offline.
  Future<void> queueOldChange(String op, String? hash) => db
      .into(db.outbox)
      .insert(
        OutboxCompanion.insert(
          entity: 'manager_settings',
          entityId: 'trader-a',
          op: op,
          payloadJson: jsonEncode({
            'id': 'trader-a',
            'pin_hash': hash,
            'updated_at': '2026-12-31T00:00:00.000Z',
          }),
          createdAt: DateTime.utc(2026, 12, 31),
        ),
      );
}

/// The server as the screens see it, holding [serverPin].
class _Sync extends NoopSyncEngine {
  _Sync(this.store, {this.online = true, this.serverPin});

  final MemoryStore store;
  bool online;
  String? serverPin;
  Object? failure;
  Future<void>? waitFor;

  @override
  SyncState get state =>
      SyncState(online: online, pendingSales: 0, pendingTotal: 0);

  @override
  Future<void> checkManagerPin() async => store.saveManagerPinHash(serverPin);

  @override
  Future<void> replaceManagerPin({
    required String? from,
    required String? to,
  }) async {
    await waitFor;
    if (failure case final failure?) throw failure;
    if (serverPin != from) throw ManagerPinChanged();
    serverPin = to;
  }
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  group('two phones', () {
    late _Server server;
    late Phone till;
    late Phone manager;

    setUp(() async {
      server = _Server();
      till = await Phone.signedIn(server, 'Till');
      manager = await Phone.signedIn(server, 'Manager');
      await till.sync();
      await manager.sync();
    });

    test('a phone that missed the first PIN cannot replace it', () async {
      await manager.change(null, 'pin-1');

      await expectLater(
        till.change(null, 'staff'),
        throwsA(isA<ManagerPinChanged>()),
      );
      await manager.sync();
      expect(await manager.pin, 'pin-1');
      // And it now asks for the real one.
      expect(await till.pin, 'pin-1');
    });

    test('an old PIN cannot turn off a newer one', () async {
      await manager.change(null, 'pin-1');
      await till.sync();
      await manager.change('pin-1', 'pin-2');
      expect(await till.pin, 'pin-1');

      await expectLater(
        till.change('pin-1', null),
        throwsA(isA<ManagerPinChanged>()),
      );
      expect(await till.pin, 'pin-2');
      expect(
        server.tables['manager_settings']!['trader-a']!['pin_hash'],
        'pin-2',
      );
    });

    test('a change that lands in between wins', () async {
      await manager.change(null, 'pin-1');
      await till.sync();
      server.beforeWrite = () => manager.change('pin-1', 'pin-2');

      await expectLater(
        till.change('pin-1', 'staff'),
        throwsA(isA<ManagerPinChanged>()),
      );
      expect(await till.pin, 'pin-2');
    });

    test('changing and turning off reach the other phone', () async {
      await manager.change(null, 'pin-1');
      await manager.change('pin-1', 'pin-2');
      await till.sync();
      expect(await till.pin, 'pin-2');
      await manager.change('pin-2', null);
      await till.sync();
      expect(await till.pin, isNull);
      expect(await till.db.select(till.db.outbox).get(), isEmpty);
    });

    test('a lost answer is a failure, and the phone finds out later', () async {
      server.answerLost = true;
      await expectLater(
        manager.change(null, 'pin-1'),
        throwsA(isA<TimeoutException>()),
      );
      expect(await manager.pin, isNull);
      await manager.engine.checkManagerPin();
      expect(await manager.pin, 'pin-1');
    });

    test('a change queued by build +3 cannot replace the PIN', () async {
      await manager.change(null, 'pin-1');
      await till.store.saveManagerPinHash(null);
      await till.queueOldChange('update', null);
      await till.sync();

      expect(await till.pin, 'pin-1');
      expect(till.engine.state.hasPending, isFalse);
      await manager.sync();
      expect(await manager.pin, 'pin-1');
    });

    test('a first PIN queued by build +3 goes up, the last one', () async {
      await till.store.saveManagerPinHash('b');
      await till.queueOldChange('create', 'a');
      await till.queueOldChange('update', 'a');
      await till.queueOldChange('update', 'b');
      await till.sync();
      await manager.sync();

      expect(await till.pin, 'b');
      expect(await manager.pin, 'b');
      expect(till.engine.state.hasPending, isFalse);
    });

    test('a PIN queued by build +3 goes up when the PIN is off', () async {
      await manager.change(null, 'pin-1');
      await manager.change('pin-1', null);
      await till.queueOldChange('update', 'new');
      await till.sync();
      await manager.sync();
      expect(await till.pin, 'new');
      expect(await manager.pin, 'new');
    });

    test(
      'a PIN queued by build +3 stays on if its upload is cut off',
      () async {
        await manager.change(null, 'pin-1');
        await manager.change('pin-1', null);
        await till.store.saveManagerPinHash('new');
        await till.queueOldChange('update', 'new');
        server.beforeWrite = () async => throw TimeoutException('line dropped');

        await till.engine.syncNow();
        expect(await till.pin, 'new');
        await till.sync();
        await manager.sync();
        expect(await manager.pin, 'new');
      },
    );

    test('a PIN queued by build +3 gives way to one set meanwhile', () async {
      await manager.change(null, 'pin-1');
      await manager.change('pin-1', null);
      await till.queueOldChange('update', 'new');
      server.beforeWrite = () => manager.change(null, 'pin-2');

      await till.sync();
      expect(await till.pin, 'pin-2');
      expect(till.engine.state.hasStuck, isFalse);
      expect(till.engine.state.hasPending, isFalse);
    });

    test(
      'a refused PIN from build +3 does not keep the real one out',
      () async {
        await till.store.saveManagerPinHash('stale');
        await till.queueOldChange('update', 'stale');
        await till.db.customStatement(
          "UPDATE outbox SET status = '${OutboxStatus.stuck}'",
        );
        await till.db.customStatement('UPDATE manager_settings SET synced = 0');
        await manager.change(null, 'pin-1');
        await till.sync();
        expect(await till.pin, 'pin-1');
      },
    );

    test('and also when the PIN screen gets there before the sync', () async {
      await till.queueOldChange('create', 'a');
      await till.engine.checkManagerPin();
      expect(await till.pin, 'a');
      expect(await till.db.select(till.db.outbox).get(), isEmpty);
    });
  });

  group('the PIN screen', () {
    final old = hashManagerPin('4821');
    final newer = hashManagerPin('7777');

    Future<_Sync> open(
      WidgetTester tester, {
      String? here,
      String? there,
      bool online = true,
    }) async {
      usePhoneSurface(tester);
      final store = fixtureStore();
      await store.saveManagerPinHash(here);
      final sync = _Sync(store, online: online, serverPin: there);
      await tester.pumpWidget(
        AppScope(
          store: store,
          auth: FakeAuthService(signedIn: true),
          sync: sync,
          reporter: const NoopErrorReporter(),
          child: const ProsperFlowApp(),
        ),
      );
      await tester.pumpAndSettle();
      unawaited(
        tester
            .state<NavigatorState>(find.byType(Navigator).first)
            .pushNamed(ManagerScreen.route),
      );
      await tester.pumpAndSettle();
      return sync;
    }

    Future<void> tap(WidgetTester tester, String label) async {
      await tester.ensureVisible(find.text(label));
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
    }

    Future<void> type(WidgetTester tester, String pin) async {
      await tester.enterText(find.byType(TextField).last, pin);
      await tester.pumpAndSettle();
    }

    testWidgets('offline, the PIN still unlocks but cannot be changed', (
      tester,
    ) async {
      final sync = await open(tester, here: old, there: old, online: false);
      for (final action in ['Change PIN', 'Turn off PIN']) {
        await tap(tester, action);
        expect(find.textContaining('still works without'), findsOneWidget);
        await tap(tester, 'OK');
      }
      expect(await sync.store.watchManagerPinHash().first, old);

      await tap(tester, 'Rename');
      await type(tester, '4821');
      expect(find.text('Name this phone'), findsOneWidget);
    });

    testWidgets('offline, a first PIN says what staff can do until then', (
      tester,
    ) async {
      final sync = await open(tester, online: false);
      await tap(tester, 'Set a PIN');
      expect(find.textContaining('needs internet once'), findsOneWidget);
      expect(find.textContaining('Until you set it'), findsOneWidget);
      await tap(tester, 'OK');
      expect(await sync.store.watchManagerPinHash().first, isNull);
    });

    testWidgets('asks for the newest PIN, even when just unlocked', (
      tester,
    ) async {
      final sync = await open(tester, here: old, there: newer);
      // Unlocked with the old PIN this phone still has.
      await tap(tester, 'Rename');
      await type(tester, '4821');
      await tap(tester, 'Cancel');

      await tap(tester, 'Change PIN');
      await type(tester, '4821');
      expect(find.text('Wrong PIN'), findsOneWidget);
      await type(tester, '7777');
      await type(tester, '1234');
      await type(tester, '1234');
      expect(checkManagerPin('1234', sync.serverPin!), isTrue);
      expect(await sync.store.watchManagerPinHash().first, sync.serverPin);
    });

    for (final action in ['Change PIN', 'Turn off PIN']) {
      testWidgets('$action: an old PIN typed before the new one arrived does '
          'not open it', (tester) async {
        final sync = await open(tester, here: old, there: newer);
        await tap(tester, 'Rename');
        await type(tester, '4821');
        await tap(tester, 'Cancel');
        // The ordinary sync brings the new PIN before anything is tapped.
        await sync.store.saveManagerPinHash(newer);

        await tap(tester, action);
        expect(find.text('This needs the manager.'), findsOneWidget);
        // Resetting from inside a change would be asked for twice.
        expect(find.text('Forgot PIN?'), findsOneWidget);
        await type(tester, '4821');
        expect(find.text('Wrong PIN'), findsOneWidget);
        expect(sync.serverPin, newer);
      });
    }

    testWidgets('a PIN arriving while the box is open is the one checked', (
      tester,
    ) async {
      final sync = await open(tester, here: old, there: newer);
      await tap(tester, 'Rename');
      await sync.store.saveManagerPinHash(newer);
      await type(tester, '4821');
      expect(find.text('Wrong PIN'), findsOneWidget);
    });

    testWidgets('Set a PIN asks for one already set elsewhere', (tester) async {
      await open(tester, there: old);
      await tap(tester, 'Set a PIN');
      expect(find.text('This needs the manager.'), findsOneWidget);
    });

    testWidgets('turning off holds the screen, then says if it is unsure', (
      tester,
    ) async {
      final sync = await open(tester, here: old, there: old);
      final answer = Completer<void>();
      sync.waitFor = answer.future;
      await tap(tester, 'Turn off PIN');
      await type(tester, '4821');
      await tester.tap(find.text('Turn off'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('Saving the PIN…'), findsOneWidget);
      answer.completeError(TimeoutException('no answer'));
      await tester.pumpAndSettle();
      expect(find.textContaining("Couldn't confirm"), findsOneWidget);
      expect(await sync.store.watchManagerPinHash().first, old);
    });

    testWidgets('a lost answer is not called saved', (tester) async {
      final sync = await open(tester, here: old, there: old);
      sync.failure = TimeoutException('no answer');
      await tap(tester, 'Change PIN');
      await type(tester, '4821');
      await type(tester, '1234');
      await type(tester, '1234');
      expect(find.textContaining("Couldn't confirm"), findsOneWidget);
      expect(await sync.store.watchManagerPinHash().first, old);
      // Trying again works.
      sync.failure = null;
      await tap(tester, 'OK');
      await tap(tester, 'Change PIN');
      await type(tester, '1234');
      await type(tester, '1234');
      expect(find.textContaining('PIN changed'), findsOneWidget);
    });

    testWidgets('a change made meanwhile on another phone is not undone', (
      tester,
    ) async {
      final sync = await open(tester, here: old, there: old);
      await tap(tester, 'Change PIN');
      await type(tester, '4821');
      sync.serverPin = newer;
      await type(tester, '1234');
      await type(tester, '1234');
      expect(find.text('The PIN was already changed'), findsOneWidget);
      expect(sync.serverPin, newer);
      expect(find.text('Manager unlocked'), findsNothing);
    });

    testWidgets('an ended sign-in says to sign in again', (tester) async {
      usePhoneSurface(tester);
      final store = fixtureStore();
      await pumpWithStore(
        tester,
        const ManagerScreen(),
        store: store,
        sync: _SignedOut(store),
      );
      await tester.pumpAndSettle();
      await tap(tester, 'Set a PIN');
      expect(find.textContaining('Your sign-in has ended'), findsOneWidget);
    });
  });
}

class _SignedOut extends _Sync {
  _SignedOut(super.store);

  @override
  Future<void> checkManagerPin() async => throw TraderChanged();
}
