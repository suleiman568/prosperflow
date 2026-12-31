import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

import 'package:prosperflow/src/auth/auth_service.dart';
import 'package:prosperflow/src/data/app_scope.dart';
import 'package:prosperflow/src/data/db/app_database.dart';
import 'package:prosperflow/src/data/drift_store.dart';
import 'package:prosperflow/src/data/memory_store.dart';
import 'package:prosperflow/src/data/models.dart';
import 'package:prosperflow/src/receipts/initials.dart';
import 'package:prosperflow/src/screens/business_profile/business_profile_screen.dart';
import 'package:prosperflow/src/screens/dashboard/dashboard_screen.dart';
import 'package:prosperflow/src/sync/pull_ingest.dart';
import 'package:prosperflow/src/sync/sync_backend.dart';
import 'package:prosperflow/src/sync/sync_engine.dart';
import 'package:prosperflow/src/telemetry/error_reporter.dart';

import 'helpers.dart';

final _logo = Uint8List.fromList(List.generate(64, (i) => i));

class _Backend implements SyncBackend {
  final applied = <(String, String, Map<String, dynamic>)>[];

  @override
  bool get canPush => true;

  @override
  Future<void> apply(
    String entity,
    String op,
    Map<String, dynamic> payload, {
    required String trader,
  }) async => applied.add((entity, op, payload));

  @override
  Future<PullPage> fetchSince(
    String entity,
    PullCursor? cursor, {
    required String trader,
    int limit = 200,
  }) async => const PullPage(rows: [], cursor: null);
}

void main() {
  group('initials', () {
    test('two words give two initials', () {
      expect(businessInitials('Mama Ngozi Drinks'), 'MN');
      expect(businessInitials('  ade   & sons '), 'AS');
      expect(businessInitials('2Sure Ventures'), '2V');
    });

    test('one word gives its first two letters', () {
      expect(businessInitials('Chuks'), 'CH');
      expect(businessInitials('Q'), 'Q');
    });

    test('nothing usable gives nothing', () {
      expect(businessInitials(''), '');
      expect(businessInitials(' & - '), '');
    });
  });

  group('DriftStore', () {
    late AppDatabase db;
    late DriftStore store;

    setUp(() async {
      db = AppDatabase(NativeDatabase.memory());
      store = DriftStore(db);
      await store.bindToTrader('trader-a');
    });

    tearDown(() => db.close());

    Future<List<OutboxRow>> outbox() =>
        (db.select(db.outbox)..orderBy([(o) => OrderingTerm.asc(o.seq)])).get();

    test('starts with no profile', () async {
      expect(await store.watchBusinessProfile().first, isNull);
    });

    test(
      'the first save creates then updates the row, keyed by the trader',
      () async {
        await store.saveBusinessProfile(
          name: 'Mama Ngozi Drinks',
          phone: '0803 412 7781',
          logo: _logo,
        );

        final profile = await store.watchBusinessProfile().first;
        expect(profile!.name, 'Mama Ngozi Drinks');
        expect(profile.phone, '0803 412 7781');
        expect(profile.logo, _logo);

        final rows = await outbox();
        expect(rows.map((r) => '${r.entity}.${r.op}'), [
          'business_profile.create',
          'business_profile.update',
        ]);
        for (final row in rows) {
          expect(row.entityId, 'trader-a');
          final payload = jsonDecode(row.payloadJson) as Map<String, dynamic>;
          expect(payload['id'], 'trader-a');
          expect(payload['name'], 'Mama Ngozi Drinks');
          // The logo never leaves the phone.
          expect(payload.containsKey('logo'), isFalse);
        }
      },
    );

    test('later saves only update, and a null logo removes it', () async {
      await store.saveBusinessProfile(name: 'Mama Ngozi', logo: _logo);
      await (db.delete(db.outbox)).go();

      await store.saveBusinessProfile(name: 'Mama Ngozi Drinks');

      final rows = await outbox();
      expect(rows.map((r) => '${r.entity}.${r.op}'), [
        'business_profile.update',
      ]);
      final profile = await store.watchBusinessProfile().first;
      expect(profile!.name, 'Mama Ngozi Drinks');
      expect(profile.phone, isNull);
      expect(profile.logo, isNull);
    });

    test(
      'a pulled profile from another phone keeps this phone\'s logo',
      () async {
        await store.saveBusinessProfile(name: 'Old name', logo: _logo);
        // Pushed: the row is now agreed with the server.
        await (db.delete(db.outbox)).go();
        await (db.update(
          db.businessProfiles,
        )).write(const BusinessProfilesCompanion(synced: Value(true)));

        await PullIngest(db, store).apply('business_profile', [
          {
            'id': 'trader-a',
            'name': 'New name',
            'phone': '0809 000 0000',
            'updated_at': '2026-12-21T10:00:00.000Z',
          },
        ], trader: 'trader-a');

        final profile = await store.watchBusinessProfile().first;
        expect(profile!.name, 'New name');
        expect(profile.phone, '0809 000 0000');
        expect(profile.logo, _logo);
      },
    );

    test(
      'a pull does not overwrite an edit still waiting to be pushed',
      () async {
        await store.saveBusinessProfile(name: 'Typed just now');

        await PullIngest(db, store).apply('business_profile', [
          {
            'id': 'trader-a',
            'name': 'Older server copy',
            'updated_at': '2026-12-01T10:00:00.000Z',
          },
        ], trader: 'trader-a');

        expect(
          (await store.watchBusinessProfile().first)!.name,
          'Typed just now',
        );
      },
    );

    test('a different trader signing in wipes the profile', () async {
      await store.saveBusinessProfile(name: 'Mama Ngozi Drinks', logo: _logo);
      await store.bindToTrader('trader-b');
      expect(await store.watchBusinessProfile().first, isNull);
    });

    test('saving with nobody signed in is refused', () async {
      final fresh = AppDatabase(NativeDatabase.memory());
      addTearDown(fresh.close);
      await expectLater(
        DriftStore(fresh).saveBusinessProfile(name: 'X'),
        throwsStateError,
      );
    });

    test('pushes create then update, and marks the row synced', () async {
      await store.saveBusinessProfile(name: 'Mama Ngozi Drinks');
      final connectivity = StreamController<bool>.broadcast();
      addTearDown(connectivity.close);
      final backend = _Backend();
      final engine = DriftSyncEngine(
        db,
        backend,
        connectivity: connectivity.stream,
        writeDebounce: const Duration(hours: 1),
        reporter: const NoopErrorReporter(),
      );
      addTearDown(engine.dispose);

      await engine.syncNow();

      expect(backend.applied.map((a) => '${a.$1}.${a.$2}'), [
        'business_profile.create',
        'business_profile.update',
      ]);
      expect(await outbox(), isEmpty);
      expect((await db.select(db.businessProfiles).getSingle()).synced, isTrue);
    });
  });

  test('v9 → v10 upgrade adds the profile table and keeps sales', () async {
    final dir = await Directory.systemTemp.createTemp('prosperflow_v10');
    final file = File('${dir.path}/app.db');
    addTearDown(() => dir.delete(recursive: true));

    final setup = AppDatabase(NativeDatabase(file));
    final setupStore = DriftStore(setup);
    await setupStore.bindToTrader('trader-a');
    await setupStore.addProduct(
      name: 'Mangyada 75cl',
      unit: 'bottles',
      stock: 10,
      buyPrice: 1200,
      sellPrice: 1600,
    );
    final product = (await setupStore.watchProducts().first).single.id;
    final receiptId = await setupStore.recordSale(
      productId: product,
      qty: 0.5,
      method: PaymentMethod.cash,
      fulfilment: Fulfilment.walkIn,
    );
    await setup.close();
    final raw = sqlite.sqlite3.open(file.path);
    raw.execute('''
      $undoV13
      DROP TABLE business_profiles;
      DROP TABLE manager_settings;
      DROP TABLE activity_log;
      ALTER TABLE sales DROP COLUMN deleted;
      ALTER TABLE sales DROP COLUMN updated_at;
      PRAGMA user_version = 9;
    ''');
    raw.dispose();

    final db = AppDatabase(NativeDatabase(file));
    addTearDown(db.close);
    final store = DriftStore(db);
    expect(await store.watchBusinessProfile().first, isNull);
    expect((await store.receipt(receiptId))!.total, 800);
    await store.saveBusinessProfile(name: 'Mama Ngozi Drinks');
    expect(
      (await store.watchBusinessProfile().first)!.name,
      'Mama Ngozi Drinks',
    );
  });

  test(
    'MemoryStore saves and wipes the profile like the device store',
    () async {
      final store = MemoryStore();
      await store.bindToTrader('a');
      await store.saveBusinessProfile(name: 'Mama Ngozi', phone: '0803');
      expect((await store.watchBusinessProfile().first)!.phone, '0803');
      await store.bindToTrader('b');
      expect(await store.watchBusinessProfile().first, isNull);
    },
  );

  group('Your business screen', () {
    Future<MemoryStore> pump(WidgetTester tester, {Size? size}) async {
      final store = MemoryStore();
      await store.bindToTrader('a');
      if (size != null) {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);
      } else {
        usePhoneSurface(tester);
      }
      await tester.pumpWidget(
        AppScope(
          store: store,
          auth: FakeAuthService(signedIn: true),
          sync: NoopSyncEngine(),
          reporter: const NoopErrorReporter(),
          child: MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: TextButton(
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => const BusinessProfileScreen(),
                      ),
                    ),
                    child: const Text('open'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      return store;
    }

    tearDown(() {
      debugLogoPicker = null;
      debugLostLogoRetriever = null;
    });

    testWidgets('asks for a name before saving', (tester) async {
      final store = await pump(tester);
      await tester.tap(find.text('Save'));
      await tester.pump();
      expect(find.text('⚠ Enter your business name'), findsOneWidget);
      expect(await store.watchBusinessProfile().first, isNull);
    });

    testWidgets('the preview shows initials as you type, and saving stores '
        'the details', (tester) async {
      final store = await pump(tester);
      await tester.enterText(find.byType(TextField).at(0), 'Mama Ngozi Drinks');
      await tester.enterText(find.byType(TextField).at(1), '0803 412 7781');
      await tester.pump();

      expect(find.text('MN'), findsOneWidget);
      // Once in the field, once in the preview.
      expect(find.text('0803 412 7781'), findsNWidgets(2));

      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      final profile = await store.watchBusinessProfile().first;
      expect(profile!.name, 'Mama Ngozi Drinks');
      expect(profile.phone, '0803 412 7781');
      expect(find.byType(BusinessProfileScreen), findsNothing);
    });

    testWidgets('a logo can be added and removed', (tester) async {
      debugLogoPicker = () async => _logo;
      final store = await pump(tester);
      await tester.enterText(find.byType(TextField).first, 'Chuks');

      await tester.tap(find.text('Add logo'));
      await tester.pump();
      expect(find.text('Remove logo'), findsOneWidget);
      expect(find.text('Change logo'), findsOneWidget);

      await tester.tap(find.text('Remove logo'));
      await tester.pump();
      expect(find.text('Add logo'), findsOneWidget);
      expect(find.text('CH'), findsOneWidget);

      await tester.tap(find.text('Add logo'));
      await tester.pump();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect((await store.watchBusinessProfile().first)!.logo, _logo);
    });

    testWidgets('a logo picked just before Android closed the app comes back '
        'when the screen opens', (tester) async {
      debugLostLogoRetriever = () async => _logo;
      final store = await pump(tester);
      expect(find.text('Remove logo'), findsOneWidget);

      // Shown, not saved, until the trader saves.
      expect(await store.watchBusinessProfile().first, isNull);
      await tester.enterText(find.byType(TextField).first, 'Chuks');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect((await store.watchBusinessProfile().first)!.logo, _logo);
    });

    testWidgets('opens with what was saved before', (tester) async {
      final store = MemoryStore();
      await store.bindToTrader('a');
      await store.saveBusinessProfile(name: 'Chuks Stores', phone: '0812');
      usePhoneSurface(tester);
      await pumpWithStore(tester, const BusinessProfileScreen(), store: store);
      await tester.pumpAndSettle();
      expect(find.widgetWithText(TextField, 'Chuks Stores'), findsOneWidget);
      expect(find.widgetWithText(TextField, '0812'), findsOneWidget);
    });

    testWidgets('fits a small, cheap phone at the largest text size', (
      tester,
    ) async {
      tester.platformDispatcher.textScaleFactorTestValue = 1.3;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await pump(tester, size: const Size(320, 568));
      await tester.enterText(
        find.byType(TextField).first,
        'Mama Ngozi Provisions & Drinks Store',
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      await tester.drag(find.byType(ListView), const Offset(0, -800));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('Save'), findsOneWidget);
    });
  });

  group('dashboard', () {
    testWidgets('nudges a trader to set up receipts until they have', (
      tester,
    ) async {
      usePhoneSurface(tester);
      final store = fixtureStore();
      await store.bindToTrader('a');
      await pumpWithStore(tester, const DashboardScreen(), store: store);
      await tester.pumpAndSettle();
      expect(find.text('Set up your receipts'), findsOneWidget);

      await store.saveBusinessProfile(name: 'Mama Ngozi Drinks');
      await tester.pumpAndSettle();
      expect(find.text('Set up your receipts'), findsNothing);
    });
  });
}
