import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:prosperflow/src/telemetry/daily_limit_reporter.dart';
import 'package:prosperflow/src/telemetry/error_reporter.dart';
import 'package:prosperflow/src/telemetry/telemetry.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

import 'telemetry_test.dart' show RecordingErrorReporter;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late RecordingErrorReporter sent;
  late DateTime now;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    sent = RecordingErrorReporter();
    now = DateTime(2027, 1, 5, 9);
  });

  DailyLimitReporter reporter() => DailyLimitReporter(sent, now: () => now);
  final offline = http.ClientException('no route to host');

  group('a sync that keeps failing', () {
    test('is reported once a day, not on every retry', () async {
      final limited = reporter();
      for (var i = 0; i < 143; i++) {
        await limited.reportIssue('sync_failed', error: offline);
        now = now.add(const Duration(minutes: 10));
      }
      expect(sent.issues, hasLength(1));

      now = now.add(const Duration(minutes: 10));
      await limited.reportIssue('sync_failed', error: offline);
      expect(sent.issues, hasLength(2));
    });

    test('stays limited after the app is closed and opened', () async {
      await reporter().reportIssue('sync_failed', error: offline);
      await reporter().reportIssue('sync_failed', error: offline);
      expect(sent.issues, hasLength(1));
    });

    test('does not hide a different failure', () async {
      final limited = reporter();
      await limited.reportIssue('sync_failed', error: offline);
      await limited.reportIssue(
        'sync_failed',
        error: const PostgrestException(message: 'x', code: '57014'),
      );
      expect(sent.issues, hasLength(2));
    });

    test('sends one when two fail at the same moment', () async {
      final limited = reporter();
      await Future.wait([
        limited.reportIssue('sync_failed', error: offline),
        limited.reportIssue('sync_failed', error: offline),
      ]);
      expect(sent.issues, hasLength(1));
    });

    test('is not silenced by a clock that was wrong', () async {
      final limited = reporter();
      now = DateTime(2030);
      await limited.reportIssue('sync_failed', error: offline);
      now = DateTime(2027, 1, 5);
      await limited.reportIssue('sync_failed', error: offline);
      expect(sent.issues, hasLength(2));
    });

    test('is still reported when what was saved is unreadable', () async {
      SharedPreferences.setMockInitialValues({'daily_reports_sent': '{oops'});
      await reporter().reportIssue('sync_failed', error: offline);
      expect(sent.issues, hasLength(1));
    });
  });

  test('everything else goes out every time', () async {
    final limited = reporter();
    for (var i = 0; i < 3; i++) {
      await limited.reportIssue('write_rejected', error: offline);
      await limited.reportIssue('startup_failed', error: offline);
      await limited.reportIssue('test_report');
      await limited.reportCrash(StateError('x'), StackTrace.current);
    }
    await limited.setTrader('trader-uuid');
    expect(sent.issues, hasLength(9));
    expect(sent.crashes, hasLength(3));
    expect(sent.trader, 'trader-uuid');
    expect(limited.isOn, isTrue);
  });

  group('starting crash reports never keeps the app from opening', () {
    const dsn = 'https://key@example.test/1';

    late int stops;
    setUp(() => stops = 0);
    Future<void> stop() async => stops++;

    test('when it fails', () async {
      final reporter = await startReporting(
        dsn: dsn,
        start: (_) async => throw ArgumentError('bad dsn'),
        stop: stop,
      );
      expect(reporter, isA<NoopErrorReporter>());
      expect(reporter.isOn, isFalse);
      await pumpEventQueue();
      expect(stops, 1);
    });

    test('when it is slow, and it is stopped once it does start', () async {
      final slow = Completer<void>();
      final reporter = await startReporting(
        dsn: dsn,
        start: (_) => slow.future,
        stop: stop,
        giveUpAfter: const Duration(milliseconds: 10),
      );
      expect(reporter, isA<NoopErrorReporter>());
      expect(stops, 0);

      slow.complete();
      await pumpEventQueue();
      expect(stops, 1);
    });

    test('and with a key that works, reports are on and limited', () async {
      final reporter = await startReporting(
        dsn: dsn,
        start: (_) async {},
        stop: stop,
      );
      expect(reporter, isA<DailyLimitReporter>());
      expect(reporter.isOn, isTrue);
      await pumpEventQueue();
      expect(stops, 0);
    });
  });
}
