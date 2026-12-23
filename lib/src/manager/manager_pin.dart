/// The manager PIN: hashing it, checking it, and slowing down guesses.
///
/// What this protects against is staff at the till, not someone who has taken
/// the phone apart. Staff and manager share one sign-in, so the lock is on
/// the app's screens; four digits could be worked out by anyone able to read
/// the database. The hash keeps the PIN itself, which people reuse for bank
/// cards, out of the database and the backup.
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../data/models.dart';

const managerPinLength = 4;

/// Slow enough to be a cost to guess in bulk, quick enough on a cheap phone.
const _iterations = 10000;

/// Hashes [pin] as "v1$iterations$salt$hash", so the cost can change later
/// without locking anybody out.
String hashManagerPin(String pin, {Random? random}) {
  final rng = random ?? Random.secure();
  final salt = Uint8List.fromList([
    for (var i = 0; i < 16; i++) rng.nextInt(256),
  ]);
  final hash = _derive(pin, salt, _iterations);
  return 'v1\$$_iterations\$${base64.encode(salt)}\$${base64.encode(hash)}';
}

/// Whether [pin] is the one behind [stored]. False for a hash this version
/// cannot read: the way back in is then "Forgot PIN", never an open door.
bool checkManagerPin(String pin, String stored) {
  final parts = stored.split(r'$');
  if (parts.length != 4 || parts[0] != 'v1') return false;
  final iterations = int.tryParse(parts[1]);
  if (iterations == null || iterations < 1) return false;
  try {
    final expected = base64.decode(parts[3]);
    final actual = _derive(pin, base64.decode(parts[2]), iterations);
    if (expected.length != actual.length) return false;
    var difference = 0;
    for (var i = 0; i < actual.length; i++) {
      difference |= expected[i] ^ actual[i];
    }
    return difference == 0;
  } on FormatException {
    return false;
  }
}

/// PBKDF2-HMAC-SHA256, one 32-byte block.
Uint8List _derive(String pin, List<int> salt, int iterations) {
  final hmac = Hmac(sha256, utf8.encode(pin));
  var block = hmac.convert([...salt, 0, 0, 0, 1]).bytes;
  final result = Uint8List.fromList(block);
  for (var i = 1; i < iterations; i++) {
    block = hmac.convert(block).bytes;
    for (var j = 0; j < result.length; j++) {
      result[j] ^= block[j];
    }
  }
  return result;
}

/// Wrong PINs allowed before the waiting starts.
const freePinAttempts = 5;

/// How long until another PIN may be tried: nothing for the first few wrong
/// ones, then a minute, doubling up to a quarter of an hour.
Duration pinWait(PinAttempts attempts, DateTime now) {
  final last = attempts.lastWrongAt;
  if (attempts.wrong < freePinAttempts || last == null) return Duration.zero;
  final doublings = min(attempts.wrong - freePinAttempts, 4);
  final wait = Duration(minutes: min(1 << doublings, 15));
  final waited = now.difference(last);
  // A clock put back would otherwise read as a very long wait still to come.
  if (waited.isNegative) return wait;
  return waited >= wait ? Duration.zero : wait - waited;
}
