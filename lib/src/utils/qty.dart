/// Quantities are decimals so a trader can sell half a bottle (0.5) or one
/// and a half (1.5). Stored and synced as doubles, rounded to two places.
library;

import 'package:flutter/widgets.dart';

/// Rounds [qty] to the two decimal places the server column keeps, so 0.1 +
/// 0.2 never reaches the books as 0.30000000000000004.
double roundQty(num qty) => (qty * 100).round() / 100;

/// "1", "0.5", "1.25" — whole quantities print without a trailing ".0".
String formatQty(num qty) {
  final rounded = roundQty(qty);
  if (rounded == rounded.roundToDouble()) return rounded.toInt().toString();
  return rounded
      .toStringAsFixed(2)
      .replaceFirst(RegExp(r'0+$'), '')
      .replaceFirst(RegExp(r'\.$'), '');
}

/// Parses what the trader typed into a quantity, accepting "0.5", ".5" and
/// "1,5". Null when it isn't a positive number.
double? parseQty(String text) {
  final value = double.tryParse(text.trim().replaceAll(',', '.'));
  if (value == null || value.isNaN || value.isInfinite || value <= 0) {
    return null;
  }
  return roundQty(value);
}

/// A quantity for a sync payload: whole numbers go as ints ("2", not "2.0"),
/// so a whole-number sale still lands on a server that hasn't run the
/// decimal-quantity migration yet. Halves need it.
num qtyJson(num qty) {
  final rounded = roundQty(qty);
  return rounded == rounded.roundToDouble() ? rounded.toInt() : rounded;
}

extension SelectAll on TextEditingController {
  /// Selects everything typed so far, so the next key replaces it.
  void selectAll() {
    selection = TextSelection(baseOffset: 0, extentOffset: text.length);
  }
}
