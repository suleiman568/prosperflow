import 'dart:async';

import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import 'sync_backend.dart';

/// How the push loop should treat a failed outbox row.
enum SyncErrorKind {
  /// The network or the server is having a moment. Stop pushing and retry
  /// later; nothing is wrong with the row.
  temporary,

  /// The server is up and refuses this particular row. Retrying will not
  /// help, so the row is set aside and the rows behind it go on.
  permanent,

  /// The server refuses writes in a way that is not about any one row — its
  /// schema does not match what this app sends. Setting rows aside would only
  /// bury every row the trader has, so nothing is set aside: stop pushing,
  /// report it, and retry later.
  serverWide,

  /// Could not tell. Treated as temporary, but counted on the row so a
  /// failure that never clears cannot hold the queue forever.
  unknown,
}

/// A failed push, sorted.
class SyncErrorClass {
  const SyncErrorClass(this.kind, this.code, this.message);

  final SyncErrorKind kind;

  /// Postgres/PostgREST error code, an HTTP status, or a short client-side
  /// label such as `network` or `write_refused`. Stored on the outbox row and
  /// used to tell one repeated failure from another.
  final String code;

  /// Readable description, stored on the outbox row.
  final String message;

  @override
  String toString() => 'SyncErrorClass($kind, $code, $message)';
}

/// Codes that mean the server's schema does not match the app: a column the
/// app sends does not exist (Postgres `42703`, or PostgREST's schema cache not
/// knowing it, `PGRST204`), or a table does not (`42P01`, `PGRST205`). Every
/// row of that table would fail the same way, so these are server-wide even
/// when only one row has hit them so far.
const serverWideCodes = {'42703', 'PGRST204', '42P01', 'PGRST205'};

/// PostgREST codes for a missing or expired login. The client refreshes the
/// session on its own, so the next attempt normally goes through.
const _authCodes = {'PGRST301', 'PGRST302', 'PGRST303', '401'};

/// Sorts an error thrown by [SyncBackend.apply].
///
/// [TraderChanged] is not an error to sort — the work belongs to a ledger the
/// device no longer holds — and callers handle it before getting here.
SyncErrorClass classifySyncError(Object error) {
  if (error is WriteRefused) {
    return SyncErrorClass(
      SyncErrorKind.permanent,
      'write_refused',
      error.toString(),
    );
  }

  if (error is PostgrestException) {
    final code = error.code ?? '';
    final message = error.message;
    if (serverWideCodes.contains(code)) {
      return SyncErrorClass(SyncErrorKind.serverWide, code, message);
    }
    if (_authCodes.contains(code)) {
      return SyncErrorClass(SyncErrorKind.temporary, code, message);
    }
    // Row-level security refused the row, or the row's data breaks a type or
    // constraint (class 22: data exception, class 23: integrity violation).
    if (code == '42501' || code.startsWith('22') || code.startsWith('23')) {
      return SyncErrorClass(SyncErrorKind.permanent, code, message);
    }
    // A bare HTTP status, which postgrest uses when the body was not JSON.
    final status = int.tryParse(code);
    if (status != null &&
        (status == 408 || status == 429 || (status >= 500 && status < 600))) {
      return SyncErrorClass(SyncErrorKind.temporary, code, message);
    }
    return SyncErrorClass(
      SyncErrorKind.unknown,
      code.isEmpty ? 'postgrest' : code,
      message,
    );
  }

  // Transport failures. dart:io's SocketException reaches us wrapped in
  // http's ClientException, which keeps this file free of dart:io (the web
  // preview build has no dart:io).
  if (error is http.ClientException ||
      error is TimeoutException ||
      error is AuthRetryableFetchException) {
    return SyncErrorClass(SyncErrorKind.temporary, 'network', '$error');
  }

  return SyncErrorClass(
    SyncErrorKind.unknown,
    error.runtimeType.toString(),
    '$error',
  );
}
