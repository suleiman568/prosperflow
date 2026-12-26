import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;

import '../../data/app_scope.dart';
import '../../data/data_store.dart';
import '../../data/models.dart';
import '../../export/csv_export.dart';
import '../../export/pdf_export.dart';
import '../../export/share_export.dart';
import '../../theme/tokens.dart';
import '../../utils/dates.dart';
import '../../utils/motion.dart';
import '../../utils/naira.dart';
import '../../utils/plural.dart';
import '../../widgets/app_card.dart';
import '../receipt/receipt_screen.dart';
import '../stock_history/stock_history_screen.dart';
import '../../widgets/app_tab_bar.dart';
import '../../widgets/header_back_button.dart';
import '../../widgets/money_text.dart';
import '../../widgets/sale_menu.dart';
import '../../widgets/screen_title.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/restoring_state.dart';
import '../../widgets/sync_widgets.dart';
import '../../utils/qty.dart';

/// Screen 6 — Reports.
///
/// Week/Month/All pill selector; hero profit card (green gradient +
/// encouraging message if ≥ 0, red gradient + warning if loss); Sales vs
/// Expenses cards; Top Products bars; Payment Breakdown bars. Aggregates
/// are computed live from the local store for the selected period.
class ReportsScreen extends StatefulWidget {
  const ReportsScreen({super.key});

  static const route = '/reports';

  @override
  State<ReportsScreen> createState() => _ReportsScreenState();
}

class _ReportsScreenState extends State<ReportsScreen> {
  ReportPeriod _period = ReportPeriod.week;

  /// True while a report is being built and shared, so the export button
  /// shows a spinner and a second export can't be kicked off concurrently.
  bool _exporting = false;

  String get _periodWord => switch (_period) {
    ReportPeriod.week => 'week',
    ReportPeriod.month => 'month',
    ReportPeriod.all => 'run',
  };

  static const _paymentSpecs = {
    PaymentMethod.cash: (
      Icons.payments_rounded,
      'Cash',
      AppColors.positive,
      AppColors.positiveTint,
    ),
    PaymentMethod.transfer: (
      Icons.account_balance_rounded,
      'Transfer',
      AppColors.transfer,
      AppColors.transferTint,
    ),
    PaymentMethod.pos: (
      Icons.credit_card_rounded,
      'POS',
      AppColors.pos,
      AppColors.posTint,
    ),
    PaymentMethod.credit: (
      Icons.schedule_rounded,
      'Credit',
      AppColors.credit,
      AppColors.creditTint,
    ),
  };

  void _openExportSheet() {
    if (_exporting) return;
    if (AppScope.syncOf(context).state.restoring) {
      // Refused rather than greyed out, because a disabled button explains
      // nothing. Everything else here corrects itself as rows land; a file
      // does not — it leaves the phone, or it is kept as the record of a
      // month that had not finished arriving.
      showAppToast(context, '⏳ Still restoring — export when it has finished');
      return;
    }
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: AppColors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 18, 20, 8),
              child: Text('Export report', style: AppText.screenTitle),
            ),
            ListTile(
              leading: const Icon(
                Icons.picture_as_pdf_rounded,
                color: AppColors.negative,
              ),
              title: Text(
                'PDF report',
                style: AppText.style(
                  FontWeight.w700,
                  14,
                  AppColors.textPrimary,
                ),
              ),
              onTap: () {
                Navigator.of(sheetContext).pop();
                _export(pdf: true);
              },
            ),
            ListTile(
              leading: const Icon(
                Icons.table_chart_rounded,
                color: AppColors.positive,
              ),
              title: Text(
                'CSV spreadsheet',
                style: AppText.style(
                  FontWeight.w700,
                  14,
                  AppColors.textPrimary,
                ),
              ),
              onTap: () {
                Navigator.of(sheetContext).pop();
                _export(pdf: false);
              },
            ),
            const SizedBox(height: AppShape.gapSm),
          ],
        ),
      ),
    );
  }

  Future<void> _export({required bool pdf}) async {
    if (_exporting) return;
    setState(() => _exporting = true);
    final store = AppScope.of(context);
    try {
      final bundle = await store.exportBundle(_period);
      final stamp = formatIsoDate(bundle.generatedAt);
      final name = 'prosperflow-${_period.name}-$stamp';

      if (pdf) {
        final bytes = await buildReportPdf(
          bundle,
          regularFont: await rootBundle.load('assets/fonts/Inter-Regular.ttf'),
          boldFont: await rootBundle.load('assets/fonts/Inter-Bold.ttf'),
          brandFont: await rootBundle.load(
            'assets/fonts/FamiljenGrotesk-SemiBold.ttf',
          ),
        );
        await shareExportFile(bytes, '$name.pdf', 'application/pdf');
      } else {
        // UTF-8 BOM so Excel renders the ₦ signs correctly.
        final bytes = Uint8List.fromList([
          0xEF,
          0xBB,
          0xBF,
          ...utf8.encode(buildReportCsv(bundle)),
        ]);
        await shareExportFile(bytes, '$name.csv', 'text/csv');
      }
      if (!mounted) return;
      showAppToast(context, '✅ ${bundle.periodLabel} report exported');
    } catch (error, stack) {
      // Surface the failure instead of swallowing it (same pattern as the
      // product edit sheet): log for diagnosis, toast for the user.
      debugPrint('Report export failed: $error\n$stack');
      if (!mounted) return;
      showAppToast(context, '⚠ Export failed — please try again');
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final store = AppScope.of(context);
    return Scaffold(
      backgroundColor: AppColors.appBg,
      body: SafeArea(
        child: Column(
          children: [
            _Header(onExport: _openExportSheet, exporting: _exporting),
            Expanded(
              child: SyncStateBuilder(
                builder: (context, syncState) {
                  // The whole screen is aggregates, and a restore delivers the
                  // rows they add up over several minutes: sales arrive before
                  // the expenses that offset them, so a half-restored ledger
                  // reports a profit no period of trading ever produced. There
                  // is no partial version of this screen worth showing.
                  if (syncState.restoring) {
                    return RestoringState(state: syncState);
                  }
                  return StreamBuilder<ReportData>(
                    stream: store.watchReport(_period),
                    builder: (context, snapshot) {
                      final report = snapshot.data;
                      if (report == null) {
                        return const Center(child: CircularProgressIndicator());
                      }
                      return _buildReport(report);
                    },
                  );
                },
              ),
            ),
          ],
        ),
      ),
      bottomNavigationBar: const AppTabBar(active: AppTab.reports),
    );
  }

  Widget _buildReport(ReportData report) {
    final profit = report.profit;
    final paymentTotal = report.paymentBuckets.fold(
      0,
      (sum, bucket) => sum + bucket.amount,
    );

    return ListView(
      padding: AppShape.screenBody,
      children: [
        Row(
          children: [
            for (final period in ReportPeriod.values) ...[
              _PeriodPill(
                label: switch (period) {
                  ReportPeriod.week => 'Week',
                  ReportPeriod.month => 'Month',
                  ReportPeriod.all => 'All',
                },
                selected: _period == period,
                onTap: () => setState(() => _period = period),
              ),
              const SizedBox(width: 8),
            ],
          ],
        ),
        const SizedBox(height: AppShape.cardGap),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(AppShape.cardRadius),
            color: (profit ?? 0) >= 0 ? AppColors.positive : AppColors.negative,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                (profit ?? 0) >= 0 ? 'NET PROFIT' : 'NET LOSS',
                style: AppText.style(
                  FontWeight.w700,
                  11,
                  Colors.white.withValues(alpha: 0.9),
                ),
              ),
              const SizedBox(height: AppShape.gapXs),
              MoneyText.raw(
                profit == null
                    ? '—'
                    : '${formatNaira(profit.abs())}'
                          '${report.missingCostCount > 0 ? '*' : ''}',
                style: AppText.moneyHero,
              ),
              const SizedBox(height: AppShape.gapSm),
              _ProfitLine(
                label: report.missingCostCount > 0
                    ? 'Sales with a buying cost'
                    : 'Sales',
                amount: formatNaira(report.costedSalesTotal),
              ),
              _ProfitLine(
                label: 'What those goods cost you',
                amount: '− ${formatNaira(report.goodsCost)}',
              ),
              _ProfitLine(
                label: report.stockExpensesTotal > 0
                    ? 'Expenses, without Stock'
                    : 'Expenses',
                amount: '− ${formatNaira(report.runningExpenses)}',
              ),
              const SizedBox(height: AppShape.gapSm),
              Text(
                profit == null
                    ? 'No buying cost was saved for these sales.'
                    : profit >= 0
                    ? "📈 You're on track! Great $_periodWord."
                    : '⚠ Spending more than you earn.',
                style: AppText.style(
                  FontWeight.w600,
                  12,
                  Colors.white.withValues(alpha: 0.85),
                ),
              ),
            ],
          ),
        ),
        if (report.missingCostCount > 0)
          _ProfitNote(
            '* profit leaves out '
            '${countNoun(report.missingCostCount, 'sale')} with no buying '
            'cost saved',
          ),
        if (report.stockExpensesTotal > 0)
          _ProfitNote(
            'Stock expenses (${formatNaira(report.stockExpensesTotal)}) are '
            'not taken off profit. The cost of goods comes off when you sell '
            'them.',
          ),
        const SizedBox(height: AppShape.cardGap),
        Row(
          children: [
            Expanded(
              child: _TotalsCard(
                label: 'SALES',
                labelColor: AppColors.positive,
                amount: report.salesTotal,
                caption: countNoun(report.salesCount, 'transaction'),
              ),
            ),
            const SizedBox(width: AppShape.gridGap),
            Expanded(
              child: _TotalsCard(
                label: 'EXPENSES',
                labelColor: AppColors.negative,
                amount: report.expensesTotal,
                caption: countNoun(report.expensesCount, 'item'),
              ),
            ),
          ],
        ),
        if (report.topProducts.isNotEmpty) ...[
          const SizedBox(height: AppShape.cardGap),
          Text('Top Products', style: AppText.sectionHeading),
          const SizedBox(height: 10),
          for (final (index, top) in report.topProducts.indexed) ...[
            if (index > 0) const SizedBox(height: AppShape.gapSm),
            _TopProductCard(name: top.name, fraction: top.share),
          ],
        ],
        const SizedBox(height: AppShape.cardGap),
        Text('Payment Breakdown', style: AppText.sectionHeading),
        const SizedBox(height: 10),
        for (final (index, bucket) in report.paymentBuckets.indexed) ...[
          if (index > 0) const SizedBox(height: AppShape.gapSm),
          Builder(
            builder: (context) {
              final (icon, label, color, tint) = _paymentSpecs[bucket.method]!;
              return _PaymentRowCard(
                icon: icon,
                label: label,
                color: color,
                tint: tint,
                amount: bucket.amount,
                fraction: paymentTotal == 0 ? 0 : bucket.amount / paymentTotal,
                caption: switch (bucket.method) {
                  PaymentMethod.credit when bucket.amount > 0 =>
                    'Still owed on these sales',
                  final method => switch (report.fromCredit[method]) {
                    null => null,
                    final paid =>
                      'With ${formatNaira(paid)} from credit customers',
                  },
                },
              );
            },
          ),
        ],
        const SizedBox(height: AppShape.cardGap),
        Text('Sales History for Today', style: AppText.sectionHeading),
        const SizedBox(height: 10),
        const _SalesHistorySection(),
      ],
    );
  }
}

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
String _profitText(int? profit) {
  if (profit == null) return '—';
  final sign = profit < 0 ? '-' : '+';
  return '$sign${formatNaira(profit.abs())}';
}

/// Green for profit, red for a loss, muted for unknown ("—").
Color _profitColor(int? profit) {
  if (profit == null) return AppColors.textSecondary;
  return profit < 0 ? AppColors.negative : AppColors.positive;
}

/// Today's sales grouped per product, expandable into individual sales.
/// Fed by its own stream so it updates live and independently of the
/// Week/Month/All period selector — "today" is always today.
class _SalesHistorySection extends StatefulWidget {
  const _SalesHistorySection();

  @override
  State<_SalesHistorySection> createState() => _SalesHistorySectionState();
}

class _SalesHistorySectionState extends State<_SalesHistorySection> {
  final _expanded = <String>{};

  DataStore? _store;
  Stream<TodayHistory>? _history;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Cache the stream: recreating it on every setState (expand/collapse)
    // would make the StreamBuilder resubscribe and blank the section for a
    // frame while it waits for the first emission.
    final store = AppScope.of(context);
    if (!identical(store, _store)) {
      _store = store;
      _history = store.watchTodayHistory();
    }
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<TodayHistory>(
      stream: _history,
      builder: (context, snapshot) {
        final history = snapshot.data;
        if (history == null) return const SizedBox.shrink();
        if (history.isEmpty) {
          return AppCard(
            padding: const EdgeInsets.all(20),
            child: Center(
              child: Text(
                '🌅 No sales recorded yet today',
                style: AppText.style(
                  FontWeight.w600,
                  13,
                  AppColors.textSecondary,
                ),
              ),
            ),
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (history.groups.isNotEmpty) _DaySummaryCard(history: history),
            if (history.creditPayments > 0) ...[
              if (history.groups.isNotEmpty)
                const SizedBox(height: AppShape.gapSm),
              _CreditPaidCard(history: history),
            ],
            for (final group in history.groups) ...[
              const SizedBox(height: AppShape.gapSm),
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
                style: AppText.style(
                  FontWeight.w600,
                  10,
                  AppColors.textSecondary,
                ),
              ),
            ],
          ],
        );
      },
    );
  }
}

class _DaySummaryCard extends StatelessWidget {
  const _DaySummaryCard({required this.history});

  final TodayHistory history;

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
                  "TODAY'S REVENUE",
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
                      : '${_profitText(history.profit)}'
                            '${history.missingCostCount > 0 ? '*' : ''}',
                  style: AppText.style(
                    FontWeight.w900,
                    20,
                    _profitColor(history.profit),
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

/// What credit customers paid today, kept apart from the day's sales: those
/// goods counted as revenue on the day they were sold.
class _CreditPaidCard extends StatelessWidget {
  const _CreditPaidCard({required this.history});

  final TodayHistory history;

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
                Text('Credit paid back today', style: AppText.listTitle),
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
                            : '${_profitText(group.profit)}'
                                  '${group.profitIsPartial ? '*' : ''} profit',
                        style: AppText.style(
                          FontWeight.w700,
                          11,
                          _profitColor(group.profit),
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
                                  _profitText(entry.profit),
                                  style: AppText.style(
                                    FontWeight.w700,
                                    12,
                                    _profitColor(entry.profit),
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

class _Header extends StatelessWidget {
  const _Header({required this.onExport, this.exporting = false});

  final VoidCallback onExport;

  /// While an export runs, the button shows a spinner and is disabled so a
  /// second export can't start on top of it.
  final bool exporting;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: const BoxDecoration(
        color: AppColors.surface,
        border: Border(bottom: BorderSide(color: AppColors.divider)),
      ),
      padding: const EdgeInsets.fromLTRB(8, 4, 20, 4),
      child: Row(
        children: [
          const HeaderBackButton(),
          const Expanded(
            child: ScreenTitle('Reports', overflow: TextOverflow.ellipsis),
          ),
          IconButton(
            tooltip: 'History',
            onPressed: () =>
                Navigator.of(context).push(StockHistoryScreen.routeFor()),
            icon: const Icon(
              Icons.history_rounded,
              size: 22,
              color: AppColors.textPrimary,
            ),
          ),
          IconButton(
            tooltip: exporting ? 'Preparing report…' : 'Export report',
            onPressed: exporting ? null : onExport,
            icon: exporting
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(
                      strokeWidth: 2.2,
                      color: AppColors.textPrimary,
                    ),
                  )
                : const Icon(
                    Icons.ios_share_rounded,
                    size: 20,
                    color: AppColors.textPrimary,
                  ),
          ),
        ],
      ),
    );
  }
}

class _PeriodPill extends StatelessWidget {
  const _PeriodPill({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        height: 36,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: selected ? AppColors.textPrimary : AppColors.inputBg,
          borderRadius: BorderRadius.circular(100),
        ),
        child: Text(
          label,
          style: AppText.style(
            FontWeight.w700,
            13,
            selected ? AppColors.appBg : AppColors.textSecondary,
          ),
        ),
      ),
    );
  }
}

/// One step of the sum behind the net profit figure, inside its card.
class _ProfitLine extends StatelessWidget {
  const _ProfitLine({required this.label, required this.amount});

  final String label;
  final String amount;

  @override
  Widget build(BuildContext context) {
    final style = AppText.style(FontWeight.w600, 12, Colors.white);
    return Padding(
      padding: const EdgeInsets.only(top: 3),
      child: Row(
        children: [
          Expanded(child: Text(label, style: style)),
          const SizedBox(width: AppShape.gapSm),
          Text(amount, style: style),
        ],
      ),
    );
  }
}

/// Small print under the profit card, for what the figure leaves out.
class _ProfitNote extends StatelessWidget {
  const _ProfitNote(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 6),
    child: Text(
      text,
      style: AppText.style(FontWeight.w600, 11, AppColors.textSecondary),
    ),
  );
}

class _TotalsCard extends StatelessWidget {
  const _TotalsCard({
    required this.label,
    required this.labelColor,
    required this.amount,
    required this.caption,
  });

  final String label;
  final Color labelColor;
  final int amount;
  final String caption;

  @override
  Widget build(BuildContext context) {
    return AppCard(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: AppText.style(FontWeight.w700, 11, labelColor)),
          const SizedBox(height: AppShape.gapXs),
          MoneyText(amount, style: AppText.statValue),
          const SizedBox(height: AppShape.gapXs),
          Text(caption, style: AppText.caption),
        ],
      ),
    );
  }
}

/// Progress bar per the component inventory: 8px tall, 4px radius,
/// tint track, solid colored fill.
class _ProgressBar extends StatelessWidget {
  const _ProgressBar({
    required this.fraction,
    required this.color,
    required this.tint,
  });

  final double fraction;
  final Color color;
  final Color tint;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(4),
      child: SizedBox(
        height: 8,
        child: Stack(
          children: [
            Container(color: tint),
            FractionallySizedBox(
              widthFactor: fraction.clamp(0, 1),
              child: Container(color: color),
            ),
          ],
        ),
      ),
    );
  }
}

class _TopProductCard extends StatelessWidget {
  const _TopProductCard({required this.name, required this.fraction});

  final String name;
  final double fraction;

  @override
  Widget build(BuildContext context) {
    return AppCard(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            name,
            style: AppText.style(FontWeight.w700, 12, AppColors.textPrimary),
          ),
          const SizedBox(height: 6),
          _ProgressBar(
            fraction: fraction,
            color: AppColors.positive,
            tint: AppColors.positiveTint,
          ),
          const SizedBox(height: AppShape.gapXs),
          Text(
            '${(fraction * 100).round()}% of sales',
            style: AppText.style(FontWeight.w600, 10, AppColors.textSecondary),
          ),
        ],
      ),
    );
  }
}

class _PaymentRowCard extends StatelessWidget {
  const _PaymentRowCard({
    required this.icon,
    required this.label,
    required this.color,
    required this.tint,
    required this.amount,
    required this.fraction,
    this.caption,
  });

  final IconData icon;
  final String label;
  final Color color;
  final Color tint;
  final int amount;
  final double fraction;
  final String? caption;

  @override
  Widget build(BuildContext context) {
    final caption = this.caption;
    return AppCard(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
                children: [
                  Icon(icon, size: 14, color: color),
                  const SizedBox(width: 5),
                  Text(label, style: AppText.style(FontWeight.w700, 12, color)),
                ],
              ),
              Text(
                formatNaira(amount),
                style: AppText.style(
                  FontWeight.w700,
                  12,
                  AppColors.textPrimary,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          _ProgressBar(fraction: fraction, color: color, tint: tint),
          if (caption != null) ...[
            const SizedBox(height: 6),
            Text(caption, style: AppText.caption),
          ],
        ],
      ),
    );
  }
}
