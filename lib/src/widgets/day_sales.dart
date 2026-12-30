import 'package:flutter/material.dart';

import '../data/data_store.dart';
import '../data/models.dart';
import '../screens/receipt/receipt_screen.dart';
import '../theme/tokens.dart';
import '../utils/dates.dart';
import '../utils/motion.dart';
import '../utils/naira.dart';
import '../utils/plural.dart';
import '../utils/qty.dart';
import 'app_card.dart';
import 'money_text.dart';
import 'sale_menu.dart';

// The pieces of one day's sales, shared by Reports (today) and the day page.

String _methodLabel(SaleHistoryEntry entry) {
  if (entry.method == PaymentMethod.credit) {
    return entry.collected
        ? 'Credit → Collected'
        : 'Credit, ${formatNaira(entry.owed)} owed';
  }
  return switch (entry.method) {
    PaymentMethod.cash => 'Cash',
    PaymentMethod.transfer => 'Transfer',
    PaymentMethod.pos => 'POS',
    PaymentMethod.credit => 'Credit',
  };
}

/// "+₦4,800" / "-₦300" / "—" (no recorded cost).
String profitText(int? profit) {
  if (profit == null) return '—';
  final sign = profit < 0 ? '-' : '+';
  return '$sign${formatNaira(profit.abs())}';
}

/// Green for profit, red for a loss, muted for unknown ("—").
Color profitColor(int? profit) {
  if (profit == null) return AppColors.textSecondary;
  return profit < 0 ? AppColors.negative : AppColors.positive;
}

/// A day's sales total and the profit on them.
class DaySummaryCard extends StatelessWidget {
  const DaySummaryCard({super.key, required this.history, required this.label});

  final TodayHistory history;

  /// Names the sales total, e.g. "TODAY'S REVENUE".
  final String label;

  @override
  Widget build(BuildContext context) {
    return AppCard.tinted(
      color: AppColors.positiveTint,
      borderColor: AppColors.positive,
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  style: AppText.style(FontWeight.w700, 11, AppColors.positive),
                ),
                const SizedBox(height: AppShape.gapXs),
                MoneyText(
                  history.revenue,
                  style: AppText.style(
                    FontWeight.w900,
                    20,
                    AppColors.textPrimary,
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'PROFIT',
                  style: AppText.style(FontWeight.w700, 11, AppColors.positive),
                ),
                const SizedBox(height: AppShape.gapXs),
                MoneyText.raw(
                  history.profit == null
                      ? '—'
                      : '${profitText(history.profit)}'
                            '${history.missingCostCount > 0 ? '*' : ''}',
                  style: AppText.style(
                    FontWeight.w900,
                    20,
                    profitColor(history.profit),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// What credit customers paid in a day, kept apart from the day's sales: those
/// goods counted as revenue on the day they were sold.
class CreditPaidCard extends StatelessWidget {
  const CreditPaidCard({super.key, required this.history, required this.label});

  final TodayHistory history;
  final String label;

  @override
  Widget build(BuildContext context) {
    return AppCard(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label, style: AppText.listTitle),
                const SizedBox(height: 2),
                Text(
                  // One method to a line, so no amount is parted from its own.
                  [
                    countNoun(history.creditPayments, 'payment'),
                    ...describeByMethod(history.creditPaid),
                  ].join('\n'),
                  style: AppText.caption,
                ),
              ],
            ),
          ),
          const SizedBox(width: AppShape.gapSm),
          Text(
            formatNaira(history.creditPaid.values.fold(0, (a, b) => a + b)),
            style: AppText.style(FontWeight.w800, 15, AppColors.positive),
          ),
        ],
      ),
    );
  }
}

/// A day's sales grouped per product, each expandable into its single sales.
class ProductSalesList extends StatefulWidget {
  const ProductSalesList({super.key, required this.history});

  final TodayHistory history;

  @override
  State<ProductSalesList> createState() => _ProductSalesListState();
}

class _ProductSalesListState extends State<ProductSalesList> {
  final _expanded = <String>{};

  @override
  Widget build(BuildContext context) {
    final history = widget.history;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final (index, group) in history.groups.indexed) ...[
          if (index > 0) const SizedBox(height: AppShape.gapSm),
          _ProductGroupCard(
            group: group,
            expanded: _expanded.contains(group.productId),
            onTap: () => setState(() {
              _expanded.contains(group.productId)
                  ? _expanded.remove(group.productId)
                  : _expanded.add(group.productId);
            }),
          ),
        ],
        if (history.missingCostCount > 0) ...[
          const SizedBox(height: 6),
          Text(
            '* profit excludes '
            '${countNoun(history.missingCostCount, 'sale')} recorded '
            'before cost tracking',
            style: AppText.style(FontWeight.w600, 10, AppColors.textSecondary),
          ),
        ],
      ],
    );
  }
}

/// Said in place of a day's sales when there were none.
class NoSalesCard extends StatelessWidget {
  const NoSalesCard(this.message, {super.key});

  final String message;

  @override
  Widget build(BuildContext context) {
    return AppCard(
      padding: const EdgeInsets.all(20),
      child: Center(
        child: Text(
          message,
          textAlign: TextAlign.center,
          style: AppText.style(FontWeight.w600, 13, AppColors.textSecondary),
        ),
      ),
    );
  }
}

class _ProductGroupCard extends StatelessWidget {
  const _ProductGroupCard({
    required this.group,
    required this.expanded,
    required this.onTap,
  });

  final ProductSalesGroup group;
  final bool expanded;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return AppCard(
      padding: EdgeInsets.zero,
      child: Column(
        children: [
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          group.productName,
                          style: AppText.listTitle,
                          overflow: TextOverflow.ellipsis,
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '${formatQty(group.qty)} sold · '
                          '${countNoun(group.entries.length, 'sale')}',
                          style: AppText.caption,
                        ),
                      ],
                    ),
                  ),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Text(
                        formatNaira(group.revenue),
                        style: AppText.sectionHeading,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        group.profit == null
                            ? '— profit'
                            : '${profitText(group.profit)}'
                                  '${group.profitIsPartial ? '*' : ''} profit',
                        style: AppText.style(
                          FontWeight.w700,
                          11,
                          profitColor(group.profit),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(width: 6),
                  AnimatedRotation(
                    turns: expanded ? 0.5 : 0,
                    duration: reducedMotion(
                      context,
                      const Duration(milliseconds: 200),
                    ),
                    curve: Curves.easeInOut,
                    child: const Icon(
                      Icons.keyboard_arrow_down_rounded,
                      size: 20,
                      color: AppColors.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
          ),
          // Smoothly grows/shrinks instead of snapping open (batch item 4);
          // instant when the platform asks to reduce motion.
          AnimatedSize(
            duration: reducedMotion(context, const Duration(milliseconds: 200)),
            curve: Curves.easeInOut,
            alignment: Alignment.topCenter,
            child: !expanded
                ? const SizedBox(width: double.infinity)
                : Column(
                    children: [
                      const Divider(height: 1, color: AppColors.divider),
                      for (final entry in group.entries)
                        InkWell(
                          // Opens the customer's receipt for this sale, so a
                          // trader can resend it long after the sale.
                          onTap: () => Navigator.of(
                            context,
                          ).push(ReceiptScreen.routeFor(saleId: entry.saleId)),
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(14, 4, 2, 4),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Row(
                                        children: [
                                          Flexible(
                                            child: Text(
                                              '${formatQty(entry.qty)} × '
                                              '${formatNaira(entry.unitPrice)}',
                                              overflow: TextOverflow.ellipsis,
                                              style: AppText.style(
                                                FontWeight.w700,
                                                12,
                                                AppColors.textPrimary,
                                              ),
                                            ),
                                          ),
                                          if (entry.discounted) ...[
                                            const SizedBox(width: 6),
                                            Flexible(
                                              child: Text(
                                                formatNaira(entry.listPrice!),
                                                overflow: TextOverflow.ellipsis,
                                                style: AppText.caption.copyWith(
                                                  decoration: TextDecoration
                                                      .lineThrough,
                                                ),
                                              ),
                                            ),
                                          ],
                                        ],
                                      ),
                                      const SizedBox(height: 2),
                                      Text(
                                        '${formatTime(entry.soldAt)} · '
                                        '${_methodLabel(entry)}'
                                        '${entry.discounted ? ' · discounted' : ''}',
                                        style: AppText.caption,
                                      ),
                                    ],
                                  ),
                                ),
                                Text(
                                  profitText(entry.profit),
                                  style: AppText.style(
                                    FontWeight.w700,
                                    12,
                                    profitColor(entry.profit),
                                  ),
                                ),
                                const SizedBox(width: 6),
                                const Icon(
                                  Icons.receipt_long_outlined,
                                  size: 18,
                                  color: AppColors.textSecondary,
                                  semanticLabel: 'Open receipt',
                                ),
                                SaleMenu(saleId: entry.saleId),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
          ),
        ],
      ),
    );
  }
}
