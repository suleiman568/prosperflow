import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'package:prosperflow/src/data/db/app_database.dart';
import 'package:prosperflow/src/data/drift_store.dart';
import 'package:prosperflow/src/data/models.dart';
import 'package:prosperflow/src/sync/sync_backend.dart';
import 'package:prosperflow/src/sync/sync_engine.dart';
import 'package:prosperflow/src/telemetry/error_reporter.dart';

/// Drives the real [SupabaseSyncBackend] against a mock transport, so the
/// assertions are about the request it actually sends and the response it
/// actually gets back — not a hand-rolled stand-in for postgrest.
///
/// The behaviour under test is easy to miss by reading the code: PostgREST
/// answers an update that matches no row with `204 No Content`, which is
/// exactly what a successful update returns, and postgrest-dart treats any
/// 2xx as success. So a write refused by row-level security used to come back
/// clean, the engine deleted it from the outbox, and the edit was gone.
void main() {
  late List<http.Request> requests;

  /// A signed-in client whose transport is [answer]. The session is set
  /// directly rather than through a sign-in call, so no network is involved
  /// and the trader id is fixed.
  Future<SupabaseSyncBackend> backendAnswering(
    Future<http.Response> Function(http.Request request) answer,
  ) async {
    final client = SupabaseClient(
      'https://example.supabase.co',
      'test-anon-key',
      httpClient: MockClient(answer),
    );
    await client.auth.setInitialSession(
      jsonEncode({
        'access_token': 'test-access-token',
        'token_type': 'bearer',
        'expires_in': 3600,
        'refresh_token': 'test-refresh-token',
        'user': {
          'id': 'trader-a',
          'aud': 'authenticated',
          'app_metadata': <String, dynamic>{},
          'user_metadata': <String, dynamic>{},
          'created_at': DateTime.now().toIso8601String(),
        },
      }),
    );
    return SupabaseSyncBackend(client);
  }

  /// A signed-in client that answers every request with [body].
  Future<SupabaseSyncBackend> backendReturning(
    String body, {
    int status = 200,
  }) async {
    requests = [];
    return backendAnswering((request) async {
      requests.add(request);
      // postgrest reads response.request to decide how to parse, so the
      // mock has to carry it back.
      return http.Response(
        body,
        status,
        request: request,
        headers: {'content-type': 'application/json'},
      );
    });
  }

  group('update ops', () {
    test('a refused update raises instead of reporting success', () async {
      // RLS filtered the row out: the update matched nothing.
      final backend = await backendReturning('[]');

      await expectLater(
        backend.apply('product', 'update', {
          'id': 'p1',
          'name': 'Palm Oil',
          'stock': 5,
        }, trader: 'trader-a'),
        throwsA(isA<WriteRefused>()),
      );
    });

    test('an applied update returns normally', () async {
      final backend = await backendReturning(
        jsonEncode([
          {'id': 'p1', 'name': 'Palm Oil', 'stock': 5},
        ]),
      );

      await backend.apply('product', 'update', {
        'id': 'p1',
        'name': 'Palm Oil',
        'stock': 5,
      }, trader: 'trader-a');

      // One PATCH, asking for the affected rows back — without the select
      // there is nothing in the response to tell the two cases apart.
      expect(requests.single.method, 'PATCH');
      expect(requests.single.url.path, contains('products'));
      expect(requests.single.url.query, contains('id=eq.p1'));
    });

    test(
      'a replace only goes through on the version it was made for',
      () async {
        final backend = await backendReturning('[]');

        await expectLater(
          backend.apply('manager_settings', 'replace', {
            'id': 'trader-a',
            'pin_hash': null,
            'replaces': '2026-12-31T22:59:09.123456+00:00',
          }, trader: 'trader-a'),
          throwsA(isA<WriteRefused>()),
        );

        expect(requests.single.url.queryParameters, {
          'id': 'eq.trader-a',
          'server_updated_at': 'eq.2026-12-31T22:59:09.123456+00:00',
          'select': '*',
        });
        expect(jsonDecode(requests.single.body), {'pin_hash': null});
      },
    );

    test('ownership is never patched', () async {
      final backend = await backendReturning(
        jsonEncode([
          {'id': 'p1'},
        ]),
      );

      await backend.apply('product', 'update', {
        'id': 'p1',
        'name': 'Palm Oil',
        'trader_id': 'someone-else',
      }, trader: 'trader-a');

      final sent = jsonDecode(requests.single.body) as Map<String, dynamic>;
      expect(sent.containsKey('trader_id'), isFalse);
      expect(sent.containsKey('id'), isFalse); // moved to the filter
      expect(sent['name'], 'Palm Oil');
    });

    test('credits are keyed on sale_id, not id', () async {
      final backend = await backendReturning(
        jsonEncode([
          {'sale_id': 's1'},
        ]),
      );

      await backend.apply('credit', 'update', {
        'sale_id': 's1',
        'status': 'paid',
      }, trader: 'trader-a');

      expect(requests.single.url.query, contains('sale_id=eq.s1'));
    });
  });

  group('whose ledger a push joins', () {
    test('a row is never filed under whoever is signed in now', () async {
      // The engine checks who owns the local database before calling, but a
      // sign-in can complete between there and the row going out — and it is
      // this session read, not that check, that decides whose ledger the row
      // joins. No transaction spans a network call, so the guard has to live
      // where the stamping happens.
      final backend = await backendReturning(
        jsonEncode([
          {'id': 's1'},
        ]),
      );

      await expectLater(
        backend.apply('sale', 'create', {
          'id': 's1',
          'total': 18400,
        }, trader: 'trader-b'),
        throwsA(isA<TraderChanged>()),
      );
      expect(
        requests,
        isEmpty,
        reason: 'nothing may go out under the wrong session',
      );
    });

    test('the stamped owner is the trader the push was made for', () async {
      final backend = await backendReturning(
        jsonEncode([
          {'id': 's1'},
        ]),
      );

      await backend.apply('sale', 'create', {
        'id': 's1',
        'total': 18400,
      }, trader: 'trader-a');

      final sent = jsonDecode(requests.single.body) as Map<String, dynamic>;
      expect(sent['trader_id'], 'trader-a');
    });
  });

  group('pull queries', () {
    test('an opening pull filters on nothing and orders on the pair', () async {
      final backend = await backendReturning(jsonEncode([]));

      await backend.fetchSince('product', null, limit: 50, trader: 'trader-a');

      final query = Uri.decodeFull(requests.single.url.query);
      expect(query, isNot(contains('server_updated_at.gt')));
      // The primary key is in the ordering, not just the watermark: rows
      // written by one transaction share a watermark, and a page boundary
      // inside a tied group would otherwise skip the rest of it.
      expect(
        query,
        matches(RegExp(r'order=server_updated_at\.asc[^,]*,id\.asc')),
      );
      expect(query, contains('limit=50'));
    });

    test('resuming asks for the rest of the tied group too', () async {
      final backend = await backendReturning(jsonEncode([]));
      final at = DateTime.utc(2026, 3, 1);

      await backend.fetchSince(
        'product',
        PullCursor(at, 'p1'),
        trader: 'trader-a',
      );

      final query = Uri.decodeFull(requests.single.url.query);
      // Strictly later rows, OR the same watermark with a later key.
      expect(query, contains('server_updated_at.gt.${at.toIso8601String()}'));
      expect(query, contains('server_updated_at.eq.${at.toIso8601String()}'));
      expect(query, contains('id.gt.p1'));
    });

    test('a rewound cursor re-covers its window inclusively', () async {
      final backend = await backendReturning(jsonEncode([]));
      final at = DateTime.utc(2026, 3, 1);

      // lastId null means "start here", not "resume after a row" — a strict
      // greater-than would step over the window it is meant to re-cover.
      await backend.fetchSince(
        'sale',
        PullCursor(at, null),
        trader: 'trader-a',
      );

      final query = Uri.decodeFull(requests.single.url.query);
      expect(query, contains('server_updated_at=gte.${at.toIso8601String()}'));
    });

    test("another account's empty answer is not this one's", () async {
      final backend = await backendReturning(jsonEncode([]));

      await expectLater(
        backend.fetchSince('product', null, trader: 'trader-b'),
        throwsA(isA<TraderChanged>()),
      );
      expect(requests, isEmpty);
    });

    test('credits page on sale_id', () async {
      final backend = await backendReturning(jsonEncode([]));

      await backend.fetchSince(
        'credit',
        PullCursor(DateTime.utc(2026), 's1'),
        trader: 'trader-a',
      );

      final query = Uri.decodeFull(requests.single.url.query);
      expect(query, contains('sale_id.gt.s1'));
      expect(
        query,
        matches(RegExp(r'order=server_updated_at\.asc[^,]*,sale_id\.asc')),
      );
    });

    test('a short page means caught up, a full one means more', () async {
      Map<String, dynamic> row(String id, String at) => {
        'id': id,
        'server_updated_at': at,
      };

      final short = await backendReturning(
        jsonEncode([row('p1', '2026-03-01T00:00:00.000Z')]),
      );
      expect(
        (await short.fetchSince(
          'product',
          null,
          limit: 2,
          trader: 'trader-a',
        )).cursor,
        isNull,
      );

      final full = await backendReturning(
        jsonEncode([
          row('p1', '2026-03-01T00:00:00.000Z'),
          row('p2', '2026-03-01T00:00:00.000Z'),
        ]),
      );
      final page = await full.fetchSince(
        'product',
        null,
        limit: 2,
        trader: 'trader-a',
      );
      expect(page.cursor, isNotNull);
      // Resumes from the last row of the page, keeping its key so the tied
      // group continues rather than restarting.
      expect(page.cursor!.lastId, 'p2');
    });
  });

  group('PullCursor', () {
    test('survives a round trip through storage', () {
      final cursor = PullCursor(DateTime.utc(2026, 3, 1, 12, 30), 'p1');
      final restored = PullCursor.decode(cursor.encode())!;
      expect(restored.watermark, cursor.watermark);
      expect(restored.lastId, 'p1');
    });

    test('rewinding drops the key so the window is re-covered', () {
      final cursor = PullCursor(DateTime.utc(2026, 3, 1, 12, 30), 'p1');
      final rewound = cursor.rewound(const Duration(minutes: 2));
      expect(rewound.watermark, DateTime.utc(2026, 3, 1, 12, 28));
      expect(rewound.lastId, isNull);
    });

    test('unreadable stored values start from the beginning', () {
      expect(PullCursor.decode(null), isNull);
      expect(PullCursor.decode(''), isNull);
      expect(PullCursor.decode('not-a-date|p1'), isNull);
    });
  });

  group('times', () {
    test(
      'one queued with no time zone is sent as the moment it meant',
      () async {
        // As queued by a build from before times were sent as UTC.
        final soldAt = DateTime(2026, 12, 23, 19, 1);
        final backend = await backendReturning('', status: 201);

        await backend.apply('credit', 'create', {
          'sale_id': 's1',
          'sold_at': soldAt.toIso8601String(),
          'paid_at': null,
          'updated_at': '2026-12-23T18:01:00.000Z',
          'customer_name': 'Isah',
        }, trader: 'trader-a');

        final sent = jsonDecode(requests.single.body) as Map<String, dynamic>;
        expect(sent['sold_at'], soldAt.toUtc().toIso8601String());
        expect(sent['sold_at'], endsWith('Z'));
        expect(sent['paid_at'], isNull);
        expect(sent['updated_at'], '2026-12-23T18:01:00.000Z');
        expect(sent['customer_name'], 'Isah');
      },
    );
  });

  group('create ops', () {
    test('a create never rewrites a row already on the server', () async {
      final backend = await backendReturning(
        jsonEncode([
          {'id': 's1'},
        ]),
      );

      await backend.apply('sale', 'create', {
        'id': 's1',
        'total': 18400,
      }, trader: 'trader-a');

      // Upserting on the client key is what makes the outbox safe to replay
      // after a dropped response. Ignoring the duplicate rather than merging
      // it is what stops that replay undoing whatever has happened to the row
      // since — and what stops a device that upgraded holding a staler view
      // of a pre-v6 product overwriting an opening another device already
      // established, which would move stock under everyone who had it right.
      expect(requests.single.method, 'POST');
      expect(
        requests.single.headers['Prefer'],
        contains('resolution=ignore-duplicates'),
      );
    });

    test(
      'a refused create already fails loudly, so it is left alone',
      () async {
        // An insert that violates the RLS WITH CHECK comes back as an error
        // rather than an empty 2xx, so this path needs no extra guard.
        final backend = await backendReturning(
          jsonEncode({
            'message': 'new row violates row-level security policy',
            'code': '42501',
          }),
          status: 403,
        );

        await expectLater(
          backend.apply('sale', 'create', {
            'id': 's1',
            'total': 18400,
          }, trader: 'trader-a'),
          throwsA(isA<PostgrestException>()),
        );
      },
    );
  });

  group(
    'the history log, which the server lets phones add to but not change',
    () {
      test('an entry goes up as an insert that skips duplicates', () async {
        final backend = await backendReturning('', status: 201);

        await backend.apply('activity', 'create', {
          'id': 'a1',
          'kind': 'expenseAdded',
        }, trader: 'trader-a');

        expect(requests.single.method, 'POST');
        expect(requests.single.url.path, endsWith('/activity_log'));
        expect(requests.single.url.queryParameters['on_conflict'], 'id');
        // `merge-duplicates` would update the row, which the table refuses.
        expect(
          requests.single.headers['Prefer'],
          contains('resolution=ignore-duplicates'),
        );
      });

      test(
        'an entry sent again after a lost reply does not block sync',
        () async {
          // The server's side of the table: insert only. A repeat is skipped when
          // the request asks for that, and otherwise refused as an update.
          final log = <String, Map<String, dynamic>>{};
          var logPosts = 0;
          final backend = await backendAnswering((request) async {
            http.Response reply(int status, [String body = '']) =>
                http.Response(
                  body,
                  status,
                  request: request,
                  headers: {'content-type': 'application/json'},
                );
            if (request.method == 'GET') return reply(200, '[]');
            if (!request.url.path.endsWith('/activity_log')) return reply(201);

            logPosts++;
            final row = jsonDecode(request.body) as Map<String, dynamic>;
            final id = row['id'] as String;
            if (log.containsKey(id)) {
              final skips = request.headers['Prefer']!.contains(
                'resolution=ignore-duplicates',
              );
              return skips
                  ? reply(201)
                  : reply(
                      403,
                      jsonEncode({
                        'message': 'new row violates row-level security policy',
                        'code': '42501',
                      }),
                    );
            }
            log[id] = row;
            // Saved, but the connection drops before the phone hears about it.
            if (logPosts == 1) throw http.ClientException('connection reset');
            return reply(201);
          });

          final db = AppDatabase(NativeDatabase.memory());
          addTearDown(db.close);
          final store = DriftStore(db);
          await store.bindToTrader('trader-a');
          final engine = DriftSyncEngine(
            db,
            backend,
            connectivity: const Stream<bool>.empty(),
            // Only the syncs asked for below run.
            writeDebounce: const Duration(minutes: 5),
            reporter: const NoopErrorReporter(),
          );
          addTearDown(engine.dispose);

          Future<void> spend(String on, int amount) => store.addExpense(
            description: on,
            amount: amount,
            category: ExpenseCategory.transport,
            spentOn: DateTime.now(),
          );

          await spend('Fuel', 500);
          expect((await engine.syncNow()).failed, isTrue);
          expect(log, hasLength(1), reason: 'the server did save the entry');
          expect(await db.select(db.outbox).get(), isNotEmpty);

          // More work queued behind the entry that is about to be repeated.
          await spend('Loading', 300);
          expect((await engine.syncNow()).failed, isFalse);

          expect(logPosts, 3, reason: 'first entry twice, second entry once');
          expect(log.values.map((e) => e['title']), ['Fuel', 'Loading']);
          expect(await db.select(db.outbox).get(), isEmpty);
          expect(engine.state.hasStuck, isFalse);
        },
      );
    },
  );
}
