import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import 'package:prosperflow/src/sync/sync_backend.dart';
import 'package:prosperflow/src/sync/sync_errors.dart';

SyncErrorClass pg(String? code) =>
    classifySyncError(PostgrestException(message: 'boom', code: code));

void main() {
  group('permanent: the server refuses this row', () {
    test('WriteRefused (an update that matched no row)', () {
      final c = classifySyncError(WriteRefused('sales', 's-1'));
      expect(c.kind, SyncErrorKind.permanent);
      expect(c.code, 'write_refused');
      expect(c.message, contains('sales/s-1'));
    });

    test('row-level security (42501)', () {
      expect(pg('42501').kind, SyncErrorKind.permanent);
    });

    for (final code in ['22P02', '22003', '23502', '23505', '23514']) {
      test('data or constraint error ($code)', () {
        final c = pg(code);
        expect(c.kind, SyncErrorKind.permanent);
        expect(c.code, code);
      });
    }
  });

  group('server-wide: the schema does not match the app', () {
    for (final code in ['42703', 'PGRST204', '42P01', 'PGRST205']) {
      test('$code is server-wide, never permanent', () {
        final c = pg(code);
        expect(c.kind, SyncErrorKind.serverWide);
        expect(c.code, code);
      });
    }
  });

  group('temporary: retry later', () {
    test('a dropped connection', () {
      final c = classifySyncError(
        http.ClientException('SocketException: Connection refused'),
      );
      expect(c.kind, SyncErrorKind.temporary);
      expect(c.code, 'network');
    });

    test('a timeout', () {
      expect(
        classifySyncError(TimeoutException('slow')).kind,
        SyncErrorKind.temporary,
      );
    });

    test('a session refresh that could not reach the server', () {
      expect(
        classifySyncError(AuthRetryableFetchException()).kind,
        SyncErrorKind.temporary,
      );
    });

    for (final code in ['PGRST301', 'PGRST303', '401']) {
      test('an expired or missing login ($code)', () {
        expect(pg(code).kind, SyncErrorKind.temporary);
      });
    }

    for (final code in ['408', '429', '500', '502', '503', '504']) {
      test('HTTP $code', () {
        expect(pg(code).kind, SyncErrorKind.temporary);
      });
    }
  });

  group('unknown: counted, treated as temporary', () {
    test('an unfamiliar PostgREST code keeps its code', () {
      final c = pg('PGRST999');
      expect(c.kind, SyncErrorKind.unknown);
      expect(c.code, 'PGRST999');
    });

    test('a PostgREST error with no code', () {
      final c = pg(null);
      expect(c.kind, SyncErrorKind.unknown);
      expect(c.code, 'postgrest');
    });

    test('HTTP 400 is not assumed to be temporary', () {
      expect(pg('400').kind, SyncErrorKind.unknown);
    });

    test('any other exception is labelled by its type', () {
      final c = classifySyncError(StateError('odd'));
      expect(c.kind, SyncErrorKind.unknown);
      expect(c.code, 'StateError');
      expect(c.message, contains('odd'));
    });
  });
}
