/// Receipt numbers that cannot clash between phones working offline.
///
/// A number is `CODE-SEQ`: a 4-character code each phone picks at random the
/// first time it needs one, then a counter that only that phone advances. Two
/// phones never share a counter, so they never hand out the same number, even
/// when neither has seen the other's sales.
///
/// The server does not enforce uniqueness. A refused upload would hold up
/// every sale queued behind it, which is far worse for a trader than the
/// one-in-a-million chance of two phones drawing the same code. The receipt's
/// UUID stays the real key.
library;

import 'dart:math';

/// No 0/O, 1/I/L: a customer reading a number over the phone should not have
/// to ask which one it is.
const receiptCodeAlphabet = '23456789ABCDEFGHJKMNPQRSTUVWXYZ';

/// Length of the per-phone code. 31^4 ≈ 923,000 codes.
const receiptCodeLength = 4;

/// A fresh per-phone code, e.g. "7K3F".
String newReceiptDeviceCode([Random? random]) {
  final rng = random ?? Random.secure();
  return String.fromCharCodes(
    List.generate(
      receiptCodeLength,
      (_) => receiptCodeAlphabet.codeUnitAt(
        rng.nextInt(receiptCodeAlphabet.length),
      ),
    ),
  );
}

/// "7K3F" and 42 → "7K3F-0042". Past 9999 the counter simply grows a digit.
String formatReceiptNumber(String deviceCode, int seq) =>
    '$deviceCode-${seq.toString().padLeft(4, '0')}';

/// The number shown for a sale recorded before receipts existed.
///
/// Derived from the sale's own id, so every phone shows the same number for
/// the same old sale without any of them having to store or sync one.
String legacyReceiptNumber(String saleId) {
  final hex = saleId.replaceAll('-', '');
  return 'R-${hex.substring(0, hex.length < 6 ? hex.length : 6).toUpperCase()}';
}
