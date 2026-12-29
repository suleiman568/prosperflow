import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

import '../config/telemetry_config.dart';
import 'daily_limit_reporter.dart';
import 'error_reporter.dart';
import 'sentry_error_reporter.dart';

/// Runs [body] with every route an error can take out of a Flutter app
/// wired to [reporter].
///
/// There are three, and missing any one of them leaves a whole class of
/// failure invisible:
///
///   * [FlutterError.onError] — errors raised inside the framework, which is
///     most of what goes wrong during a build or a layout.
///   * [PlatformDispatcher.instance.onError] — errors from the engine and
///     from async work the framework never sees.
///   * [runZonedGuarded] — everything else that escapes an async gap with no
///     `catch` anywhere above it. This is the one that matters most here: the
///     failure that started this work escapes exactly that way, from a
///     constructor inside supabase_flutter, and has nowhere to go today.
///
/// Errors are still handed on to the original handlers afterwards, so a debug
/// run keeps printing them to the console. Reporting them should not cost the
/// developer the red screen they are used to.
Future<void> runGuarded(
  FutureOr<void> Function() body, {
  required ErrorReporter reporter,
}) async {
  final flutterOnError = FlutterError.onError;
  FlutterError.onError = (details) {
    unawaited(
      reporter.reportCrash(
        details.exception,
        details.stack ?? StackTrace.current,
      ),
    );
    flutterOnError?.call(details);
  };

  final platformOnError = PlatformDispatcher.instance.onError;
  PlatformDispatcher.instance.onError = (error, stack) {
    unawaited(reporter.reportCrash(error, stack));
    return platformOnError?.call(error, stack) ?? true;
  };

  await runZonedGuarded(() async {
    await body();
  }, (error, stack) => unawaited(reporter.reportCrash(error, stack)));
}

/// Builds the reporter this build should use, and starts it.
///
/// Returns [NoopErrorReporter] when no DSN was supplied, which covers debug
/// runs, the web preview and any checkout without the build flag — the app
/// behaves identically, it simply tells nobody.
///
/// Never throws and never waits long. This runs before the first screen, so a
/// mistyped DSN or a stuck SDK would otherwise keep a trader out of their own
/// shop records for the sake of a crash report.
Future<ErrorReporter> startReporting({
  String dsn = TelemetryConfig.dsn,
  Future<void> Function(String dsn) start = _startSentry,
  Future<void> Function() stop = Sentry.close,
  Duration giveUpAfter = const Duration(seconds: 5),
}) async {
  if (dsn.isEmpty || kIsWeb) return const NoopErrorReporter();

  Future<void>? starting;
  try {
    starting = start(dsn);
    await starting.timeout(giveUpAfter);
  } catch (error) {
    debugPrint('Crash reports could not start: ${error.runtimeType}');
    // Giving up only stops the waiting. Left alone, a slow start would finish
    // later and report from an app whose screen says reports are off.
    unawaited(_stopAfter(starting, stop));
    return const NoopErrorReporter();
  }
  return DailyLimitReporter(const SentryErrorReporter());
}

/// Stops reporting once [starting] is over, however it ends.
Future<void> _stopAfter(
  Future<void>? starting,
  Future<void> Function() stop,
) async {
  try {
    await starting;
  } catch (_) {
    // Already handled. A start that failed may still have got part way.
  }
  try {
    await stop();
  } catch (_) {
    // Nothing useful to do, and nowhere to report it.
  }
}

Future<void> _startSentry(String dsn) => SentryFlutter.init(
  (options) => SentryErrorReporter.configure(options, dsn: dsn),
);
