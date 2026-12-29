import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../sync/sync_errors.dart';
import 'error_reporter.dart';

/// Lets a failed sync through once a day per phone for each cause, and
/// everything else every time.
///
/// Sync retries every ten minutes for as long as it fails. On a connection
/// that is up but carries nothing, that is over a hundred identical reports a
/// day from one phone: data the trader pays for, and enough to use up the
/// month's allowance and hide a real crash.
///
/// Remembered across restarts, because cheap phones close the app constantly.
class DailyLimitReporter implements ErrorReporter {
  DailyLimitReporter(this._inner, {DateTime Function() now = DateTime.now})
    : _now = now;

  final ErrorReporter _inner;
  final DateTime Function() _now;

  static const _limitedKinds = {
    'sync_failed',
    'sync_server_wide',
    'restore_stuck',
  };
  static const _storageKey = 'daily_reports_sent';
  static const _day = Duration(days: 1);

  /// When each cause was last reported, in milliseconds.
  late final Future<Map<String, int>> _lastSent = _load();

  @override
  bool get isOn => _inner.isOn;

  @override
  Future<void> reportCrash(Object error, StackTrace stackTrace) =>
      _inner.reportCrash(error, stackTrace);

  @override
  Future<void> setTrader(String? traderId) => _inner.setTrader(traderId);

  @override
  Future<void> reportIssue(
    String kind, {
    Object? error,
    StackTrace? stackTrace,
    Map<String, String> tags = const {},
  }) async {
    if (_limitedKinds.contains(kind)) {
      final cause = error == null ? '' : classifySyncError(error).code;
      if (!await _claimToday('$kind/$cause')) return;
    }
    await _inner.reportIssue(
      kind,
      error: error,
      stackTrace: stackTrace,
      tags: tags,
    );
  }

  /// True if [cause] has not been reported in the last day, and marks it as
  /// reported now.
  Future<bool> _claimToday(String cause) async {
    final lastSent = await _lastSent;
    final now = _now().millisecondsSinceEpoch;
    // An entry in the future means the phone's clock was put right since.
    // Dropped too, or it would silence this cause until that date came round.
    lastSent.removeWhere(
      (_, at) => at > now || now - at >= _day.inMilliseconds,
    );
    if (lastSent.containsKey(cause)) return false;
    lastSent[cause] = now;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_storageKey, jsonEncode(lastSent));
    } catch (_) {
      // Still limited until the app closes. Not worth losing the report over.
    }
    return true;
  }

  static Future<Map<String, int>> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(_storageKey);
      if (saved == null) return {};
      return Map<String, int>.from(jsonDecode(saved) as Map);
    } catch (_) {
      return {};
    }
  }
}
