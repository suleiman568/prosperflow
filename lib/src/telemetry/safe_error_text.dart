import 'package:drift/remote.dart' show DriftRemoteException;
import 'package:sqlite3/common.dart' show SqliteException;
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

import '../sync/sync_backend.dart';

/// What a report may say about [error] beyond its type and stack trace, or
/// null for nothing.
///
/// Only errors listed here get to say anything. An error's own text can hold
/// the ledger: a failed insert quotes the values it was inserting, a refused
/// row comes back with its contents, a bad argument prints itself. Listing the
/// safe ones means an error nobody thought about stays silent, rather than
/// carrying a customer's name off the phone.
String? safeErrorText(Object? error) => switch (error) {
  // The database runs on its own isolate, which wraps what it throws.
  DriftRemoteException(:final remoteCause) => safeErrorText(remoteCause),
  // SQLite's message names tables and columns. Never `toString()`, which adds
  // the statement and every value bound to it.
  SqliteException(:final extendedResultCode, :final message) =>
    'SQLite $extendedResultCode: $message',
  // The code only: Postgres quotes the offending value in the message too.
  PostgrestException(:final code) => 'Postgres code ${code ?? 'unknown'}',
  // A table and a row's random id.
  WriteRefused() => '$error',
  // Names types, never values.
  TypeError() => '$error',
  _ => null,
};
