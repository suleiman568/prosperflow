import 'package:flutter/material.dart';

import '../theme/tokens.dart';
import '../utils/naira.dart';
import 'money_text.dart';

/// What is wrong with taking [paidNow] at the till on a credit sale of
/// [total], or null when it is fine.
String? paidNowProblem(int paidNow, int total) {
  if (paidNow == 0 || paidNow < total) return null;
  if (paidNow == total) {
    return "That's the full price. Choose Cash, Transfer or POS instead";
  }
  return 'Paid now is more than the total, ${formatNaira(total)}';
}

/// Under the "paid now" field of a credit sale: what will be owed, or why the
/// amount can't be right.
class BalanceOwed extends StatelessWidget {
  const BalanceOwed({super.key, required this.paidNow, required this.total});

  final int paidNow;
  final int total;

  @override
  Widget build(BuildContext context) {
    final problem = paidNowProblem(paidNow, total);
    if (problem != null) {
      return Text(
        '⚠ $problem',
        style: AppText.style(FontWeight.w700, 12, AppColors.negative),
      );
    }
    return Row(
      children: [
        Text('Balance owed', style: AppText.cardMeta),
        const SizedBox(width: AppShape.gapSm),
        Expanded(
          child: MoneyText(
            total - paidNow,
            style: AppText.style(FontWeight.w800, 15, AppColors.credit),
          ),
        ),
      ],
    );
  }
}
