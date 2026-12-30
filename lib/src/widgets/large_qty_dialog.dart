import 'package:flutter/widgets.dart';

import '../utils/naira.dart';
import '../utils/qty.dart';
import 'confirm_dialog.dart';

/// From here up a quantity is unusual enough to be a typing slip — 10.5 for
/// 0.5 — so it's asked about before it is saved.
const largeQty = 10;

/// Asks about a quantity of [largeQty] or more. True when it is meant, and
/// for every smaller quantity without asking.
Future<bool> confirmLargeQty(
  BuildContext context, {
  required double qty,
  required String productName,
  required int total,
  required String confirmLabel,
}) async {
  if (qty < largeQty) return true;
  return confirmDialog(
    context,
    title: 'Sell ${formatQty(qty)} $productName?',
    message: 'The total is ${formatNaira(total)}. Is the quantity right?',
    confirmLabel: confirmLabel,
    cancelLabel: 'Go back',
  );
}
