import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:prosperflow/src/data/db/app_database.dart';
import 'package:prosperflow/src/sync/sync_backend.dart';
import 'package:prosperflow/src/telemetry/safe_error_text.dart';
import 'package:prosperflow/src/telemetry/sentry_error_reporter.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

/// Keeps what would have been uploaded.
class _RecordingTransport implements Transport {
  final sent = <SentryEnvelope>[];

  @override
  Future<SentryId?> send(SentryEnvelope envelope) async {
    sent.add(envelope);
    return envelope.header.eventId;
  }
}

/// These read the bytes that would leave the phone, after Sentry has built
/// the report its own way, rather than checking options one by one.
void main() {
  /// Runs [event] through a real Sentry client set up as the app sets it up.
  Future<String> uploaded(SentryEvent event, {Hint? hint}) async {
    final transport = _RecordingTransport();
    final options = SentryFlutterOptions();
    SentryErrorReporter.configure(options, dsn: 'https://key@example.test/1');
    options.transport = transport;
    await SentryClient(
      options,
    ).captureEvent(event, stackTrace: StackTrace.current, hint: hint);
    final bytes = <int>[];
    await for (final part in transport.sent.single.envelopeStream(options)) {
      bytes.addAll(part);
    }
    return utf8.decode(bytes);
  }

  Future<Object> failureOf(Future<void> Function() body) async {
    try {
      await body();
    } catch (error) {
      return error;
    }
    fail('expected an error');
  }

  Future<void> saveTwice(AppDatabase db) async {
    for (var i = 0; i < 2; i++) {
      await db.customStatement(
        'INSERT INTO probe (id, name, amount) VALUES (?, ?, ?)',
        ['1', 'Hajiya Amaka', 73519],
      );
    }
  }

  const table = 'CREATE TABLE probe (id TEXT PRIMARY KEY, name TEXT, amount)';

  test('a failed save names the table, not the customer or amount', () async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await db.customStatement(table);
    final error = await failureOf(() => saveTwice(db));
    // The premise: left alone, this is what Sentry would send.
    expect('$error', allOf(contains('Hajiya Amaka'), contains('73519')));

    final report = await uploaded(SentryEvent(throwable: error));

    expect(report, isNot(contains('Amaka')));
    expect(report, isNot(contains('73519')));
    expect(report, contains('UNIQUE constraint failed: probe.id'));
  });

  test('nor when it comes from the background database', () async {
    // How a phone opens it, which wraps the error in another one.
    final dir = await Directory.systemTemp.createTemp('report_privacy');
    final db = AppDatabase(
      NativeDatabase.createInBackground(File(p.join(dir.path, 'db.sqlite'))),
    );
    addTearDown(() async {
      await db.close();
      await dir.delete(recursive: true);
    });
    await db.customStatement(table);
    final error = await failureOf(() => saveTwice(db));

    final report = await uploaded(SentryEvent(throwable: error));

    expect(report, isNot(contains('Amaka')));
    expect(report, isNot(contains('73519')));
    expect(report, contains('UNIQUE constraint failed: probe.id'));
  });

  test('a row the server rejects is reported by its code alone', () async {
    final report = await uploaded(
      SentryEvent(
        message: SentryMessage('write_rejected'),
        tags: {'table': 'credits', 'code': '23514'},
        throwable: const PostgrestException(
          message: 'invalid input for "Hajiya Amaka"',
          code: '23514',
          details: 'Failing row contains (Hajiya Amaka, 73519).',
        ),
      ),
    );

    expect(report, isNot(contains('Amaka')));
    expect(report, isNot(contains('73519')));
    expect(report, contains('Postgres code 23514'));
    expect(report, contains('write_rejected'));
    expect(report, contains('credits'));
  });

  test('an error nobody listed sends its type and nothing it says', () async {
    final report = await uploaded(
      SentryEvent(throwable: const FormatException('Hajiya Amaka owes 73519')),
    );

    expect(report, isNot(contains('Amaka')));
    expect(report, isNot(contains('73519')));
    expect(report, contains('FormatException'));
  });

  test('nothing around the error carries the ledger either', () async {
    const secret = 'Hajiya Amaka';
    final report = await uploaded(
      SentryEvent(
        message: SentryMessage('$secret paid'),
        transaction: secret,
        serverName: secret,
        // ignore: deprecated_member_use
        extra: {'note': secret},
        throwable: ThrowableMechanism(
          Mechanism(type: 'x', description: secret, data: {'a': secret}),
          StateError(secret),
        ),
        contexts: Contexts(
          device: SentryDevice(name: secret, model: 'SM-T500'),
        )..['flutter_error_details'] = {'context': 'building Text("$secret")'},
      ),
      hint: Hint.withAttachment(
        SentryAttachment.fromIntList(utf8.encode(secret), 'screen.txt'),
      ),
    );

    expect(report, isNot(contains(secret)));
    // Still says which phone, so a fault on one model can be spotted.
    expect(report, contains('SM-T500'));
  });

  test('no trail of what was done is kept for a native crash to send', () {
    final options = SentryFlutterOptions();
    SentryErrorReporter.configure(options, dsn: 'https://key@example.test/1');

    expect(options.beforeBreadcrumb!(Breadcrumb(message: 'x'), Hint()), isNull);
    expect(options.enablePrintBreadcrumbs, isFalse);
  });

  test('the errors worth reading still say what happened', () {
    expect(safeErrorText(WriteRefused('sales', 's1')), contains('sales/s1'));
    final dynamic nothing = null;
    Object? caught;
    try {
      // ignore: unused_local_variable
      final String name = nothing;
    } catch (error) {
      caught = error;
    }
    expect(safeErrorText(caught), contains("type 'Null'"));
    expect(safeErrorText(null), isNull);
  });
}
