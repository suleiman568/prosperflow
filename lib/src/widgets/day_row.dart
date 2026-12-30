import 'package:flutter/material.dart';

import '../data/data_store.dart';
import '../screens/day/day_screen.dart';
import '../theme/tokens.dart';
import '../utils/dates.dart';
import '../utils/naira.dart';
import 'day_sales.dart';
import 'money_text.dart';

/// One day in a list of days: its date, sales total and profit. Opens the day.
class DayRow extends StatelessWidget {
  const DayRow({super.key, required this.day, required this.totals});

  final DateTime day;

  /// Null for a day with nothing recorded.
  final DayTotals? totals;

  @override
  Widget build(BuildContext context) {
    final totals = this.totals;
    final paidBack = totals?.paidBack ?? 0;
    return InkWell(
      onTap: () => Navigator.of(context).push(DayScreen.routeFor(day)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 48),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(formatDayLabel(day), style: AppText.listTitle),
                    if (paidBack > 0) ...[
                      const SizedBox(height: 2),
                      Text(
                        'Paid back ${formatNaira(paidBack)}',
                        style: AppText.caption,
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: AppShape.gapSm),
              if (totals == null || totals.salesCount == 0)
                Text('No sales', style: AppText.cardMeta)
              else
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    MoneyText(totals.sales, style: AppText.sectionHeading),
                    const SizedBox(height: 2),
                    MoneyText.raw(
                      '${profitText(totals.profit)}'
                      '${totals.profitIsPartial ? '*' : ''} profit',
                      style: AppText.style(
                        FontWeight.w700,
                        11,
                        profitColor(totals.profit),
                      ),
                    ),
                  ],
                ),
              const Icon(
                Icons.chevron_right_rounded,
                size: 20,
                color: AppColors.textSecondary,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
