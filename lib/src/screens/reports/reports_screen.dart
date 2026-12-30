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
import '../../utils/naira.dart';
import '../../utils/plural.dart';
import '../../widgets/app_card.dart';
import '../stock_history/stock_history_screen.dart';
import '../../widgets/app_tab_bar.dart';
import '../../widgets/day_sales.dart';
import '../../widgets/header_back_button.dart';
import '../../widgets/money_text.dart';
import '../../widgets/screen_title.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/restoring_state.dart';
import '../../widgets/sync_widgets.dart';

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

/// Today's sales grouped per product, expandable into individual sales.
/// Fed by its own stream so it updates live and independently of the
/// Week/Month/All period selector — "today" is always today.
class _SalesHistorySection extends StatefulWidget {
  const _SalesHistorySection();

  @override
  State<_SalesHistorySection> createState() => _SalesHistorySectionState();
}

class _SalesHistorySectionState extends State<_SalesHistorySection> {
  DataStore? _store;
  Stream<TodayHistory>? _history;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Cache the stream: recreating it on every rebuild would make the
    // StreamBuilder resubscribe and blank the section for a frame while it
    // waits for the first emission.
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
          return const NoSalesCard('🌅 No sales recorded yet today');
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (history.groups.isNotEmpty)
              DaySummaryCard(history: history, label: "TODAY'S REVENUE"),
            if (history.creditPayments > 0) ...[
              if (history.groups.isNotEmpty)
                const SizedBox(height: AppShape.gapSm),
              CreditPaidCard(history: history, label: 'Credit paid back today'),
            ],
            if (history.groups.isNotEmpty) ...[
              const SizedBox(height: AppShape.gapSm),
              ProductSalesList(history: history),
            ],
          ],
        );
      },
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
