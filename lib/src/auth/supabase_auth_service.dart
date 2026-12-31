import 'package:supabase_flutter/supabase_flutter.dart';

import 'auth_service.dart';

/// Production [AuthService] backed by Supabase Auth.
///
/// supabase_flutter persists the session (access + refresh tokens) locally
/// and refreshes it automatically, so a trader who signed in once stays
/// signed in through long offline stretches (Backend Plan §2: refresh
/// tokens survive offline periods). Only the first sign-in / sign-up
/// needs connectivity.
class SupabaseAuthService implements AuthService {
  SupabaseAuthService(this._client);

  final SupabaseClient _client;

  static const _offlineMessage =
      "📴 Can't connect — check your internet and try again";

  /// True when the failure was the connection, not the credentials.
  ///
  /// gotrue wraps a transport failure in an [AuthException] whose `message` is
  /// the raw text from the HTTP client — "ClientException with SocketException:
  /// Failed host lookup ... errno = 7". Returning `message` verbatim put that
  /// in front of a trader, which tells them nothing they can act on and reads
  /// like the app is broken. A genuine auth error like "Invalid login
  /// credentials" still comes through untouched, because that one they can
  /// act on.
  static bool _isConnectionFailure(AuthException e) =>
      e is AuthRetryableFetchException ||
      e is AuthUnknownException ||
      e.message.contains('SocketException') ||
      e.message.contains('ClientException');

  @override
  bool get isSignedIn => _client.auth.currentSession != null;

  @override
  String? get traderId => _client.auth.currentUser?.id;

  @override
  String get traderName {
    final user = _client.auth.currentUser;
    final name = user?.userMetadata?['name'];
    if (name is String && name.trim().isNotEmpty) return name.trim();
    final email = user?.email ?? '';
    final prefix = email.split('@').first.trim();
    if (prefix.isEmpty) return 'Trader';
    return prefix[0].toUpperCase() + prefix.substring(1);
  }

  @override
  Future<String?> signIn({
    required String email,
    required String password,
  }) async {
    try {
      await _client.auth.signInWithPassword(email: email, password: password);
      return null;
    } on AuthException catch (e) {
      return _isConnectionFailure(e) ? _offlineMessage : e.message;
    } catch (_) {
      return _offlineMessage;
    }
  }

  @override
  Future<String?> signUp({
    required String name,
    required String email,
    required String password,
  }) async {
    try {
      final response = await _client.auth.signUp(
        email: email,
        password: password,
        data: {'name': name},
      );
      if (response.session == null) {
        // Email confirmation is enabled on the project.
        return '📧 Check your email to confirm your account, then log in';
      }
      return null;
    } on AuthException catch (e) {
      return _isConnectionFailure(e) ? _offlineMessage : e.message;
    } catch (_) {
      return _offlineMessage;
    }
  }

  @override
  Future<String?> resetPassword(String email) async {
    try {
      await _client.auth.resetPasswordForEmail(email);
      return null;
    } on AuthException catch (e) {
      return _isConnectionFailure(e) ? _offlineMessage : e.message;
    } catch (_) {
      return _offlineMessage;
    }
  }

  @override
  Future<String?> checkPassword(String password) async {
    final email = _client.auth.currentUser?.email;
    if (email == null) return 'Sign out and sign in again, then try this';
    // Supabase has no "check only" call. Signing in again as the same account
    // leaves this phone signed in as it was; a wrong password changes nothing.
    final error = await signIn(email: email, password: password);
    return error == 'Invalid login credentials' ? 'Wrong password' : error;
  }

  @override
  Future<void> signOut() async {
    try {
      // This phone is signed out at once; the rest is telling the server. On
      // a slow line, waiting longer would leave the last shop's screens open.
      await _client.auth.signOut().timeout(const Duration(seconds: 5));
    } catch (_) {
      // Local sign-out must always succeed, even offline.
      await _client.auth.signOut(scope: SignOutScope.local);
    }
  }
}
