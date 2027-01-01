import 'package:flutter/material.dart';

import '../../data/app_scope.dart';
import '../../data/data_store.dart';
import '../../data/models.dart';
import '../../export/day_report_pdf.dart';
import '../../export/pdf_fonts.dart';
import '../../export/share_export.dart';
import '../../theme/tokens.dart';
import '../../utils/dates.dart';
import '../../utils/naira.dart';
import '../../utils/plural.dart';
import '../../widgets/app_card.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/day_rollover.dart';
import '../../widgets/day_sales.dart';
import '../../widgets/error_state.dart';
import '../../widgets/header_back_button.dart';
import '../../widgets/money_text.dart';
import '../../widgets/primary_button.dart';
import '../../widgets/restoring_state.dart';
import '../../widgets/screen_title.dart';
import '../../widgets/sync_widgets.dart';

/// One day in the shop: what was sold, the money that should have come in, and
/// the profit. Arrows and a date picker move to other days. Open to staff,
/// like Reports.
///
/// A past day changes only when one of its records is corrected. What
/// customers pay later counts on the day they pay; here it only lowers the
/// small "still owed now" line.
class DayScreen extends StatefulWidget {
  const DayScreen({super.key, required this.day});

  /// Any moment on the day to open.
  final DateTime day;

  static const route = '/day';

  static Route<void> routeFor(DateTime day) => MaterialPageRoute(
    settings: const RouteSettings(name: route),
    builder: (_) => DayScreen(day: day),
  );

  @override
  State<DayScreen> createState() => _DayScreenState();
}

class _DayScreenState extends State<DayScreen> {
  /// The first day the date picker offers, where the back arrow stops.
  static final _firstDay = lagosMoment(2020);

  late DateTime _day = startOfToday(widget.day);
  DataStore? _store;
  Stream<DayHistory>? _history;

  /// True while a report is being made and shared, so a second tap can't
  /// start another.
  bool _sharing = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final store = AppScope.of(context);
    if (identical(store, _store)) return;
    _store = store;
    _history = store.watchDay(_day);
  }

  void _show(DateTime day) => setState(() {
    _day = startOfToday(day);
    _history = _store!.watchDay(_day);
  });

  Future<void> _pick() async {
    final today = calendarDay(DateTime.now());
    final shown = calendarDay(_day);
    final picked = await showDatePicker(
      context: context,
      initialDate: shown.isAfter(today) ? today : shown,
      firstDate: calendarDay(_firstDay),
      lastDate: today,
    );
    if (picked == null || !mounted) return;
    _show(lagosMoment(picked.year, picked.month, picked.day));
  }

  Future<void> _share() async {
    if (_sharing) return;
    setState(() => _sharing = true);
    try {
      final report = await _store!.dayReport(_day);
      final bytes = await buildDayReportPdf(
        report,
        fonts: await loadPdfFonts(),
      );
      await shareExportFile(
        bytes,
        dayReportFileName(report),
        'application/pdf',
      );
    } catch (error, stack) {
      debugPrint('Day report failed: $error\n$stack');
      if (!mounted) return;
      showAppToast(context, '⚠ Could not make the report. Please try again');
    } finally {
      if (mounted) setState(() => _sharing = false);
    }
  }

  @override
  Widget build(BuildContext context) => DayRollover(builder: _build);

  Widget _build(BuildContext context, DateTime today) {
    return Scaffold(
      backgroundColor: AppColors.appBg,
      body: SafeArea(
        child: Column(
          children: [
            Container(
              color: AppColors.surface,
              padding: const EdgeInsets.fromLTRB(8, 4, 20, 4),
              child: const Row(
                children: [
                  HeaderBackButton(),
                  Expanded(
                    child: ScreenTitle(
                      'Daily history',
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
            const TotalsNotice(what: 'sales and payments'),
            _DayBar(
              day: _day,
              onPrevious: _day.isAfter(_firstDay)
                  ? () => _show(startOfPreviousDay(_day))
                  : null,
              onNext: _day.isBefore(today)
                  ? () => _show(startOfNextDay(_day))
                  : null,
              onPick: _pick,
            ),
            Expanded(
              child: SyncStateBuilder(
                builder: (context, sync) {
                  // As on Reports: a day that has only half arrived adds up
                  // to a total that was never true.
                  if (sync.restoring) return RestoringState(state: sync);
                  return StreamBuilder<DayHistory>(
                    // A new day starts blank, never with the last day's money
                    // under its date.
                    key: ValueKey(_day),
                    stream: _history,
                    builder: (context, snapshot) {
                      if (snapshot.hasError) {
                        return ErrorState(onRetry: () => _show(_day));
                      }
                      final history = snapshot.data;
                      if (history == null) return const SizedBox.shrink();
                      return Column(
                        children: [
                          Expanded(child: _DayBody(history: history)),
                          Container(
                            color: AppColors.surface,
                            padding: const EdgeInsets.fromLTRB(20, 10, 20, 10),
                            child: PrimaryButton(
                              label: 'Share day report',
                              icon: Icons.ios_share_rounded,
                              busy: _sharing,
                              onPressed: _share,
                            ),
                          ),
                        ],
                      );
                    },
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// ‹ the day, which opens the date picker ›
class _DayBar extends StatelessWidget {
  const _DayBar({
    required this.day,
    required this.onPrevious,
    required this.onNext,
    required this.onPick,
  });

  final DateTime day;

  /// Null on the first day there is.
  final VoidCallback? onPrevious;

  /// Null on today: there is nothing after it.
  final VoidCallback? onNext;
  final VoidCallback onPick;

  @override
  Widget build(BuildContext context) {
    final label = formatDayLabel(day);
    final date = formatFullDate(day);
    return Container(
      decoration: const BoxDecoration(
        color: AppColors.surface,
        border: Border(bottom: BorderSide(color: AppColors.divider)),
      ),
      padding: const EdgeInsets.fromLTRB(8, 0, 8, 6),
      child: Row(
        children: [
          IconButton(
            tooltip: 'Previous day',
            onPressed: onPrevious,
            icon: const Icon(Icons.chevron_left_rounded, size: 28),
          ),
          Expanded(
            child: TextButton(
              onPressed: onPick,
              style: TextButton.styleFrom(minimumSize: const Size(0, 48)),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Icon(
                    Icons.calendar_today_rounded,
                    size: 18,
                    color: AppColors.textPrimary,
                    semanticLabel: 'Pick a date',
                  ),
                  const SizedBox(width: AppShape.gapSm),
                  Flexible(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(label, style: AppText.cardTitle),
                        if (label != date) Text(date, style: AppText.caption),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          IconButton(
            tooltip: 'Next day',
            onPressed: onNext,
            icon: const Icon(Icons.chevron_right_rounded, size: 28),
          ),
        ],
      ),
    );
  }
}

class _DayBody extends StatelessWidget {
  const _DayBody({required this.history});

  final DayHistory history;

  @override
  Widget build(BuildContext context) {
    final sales = history.sales;
    if (history.isEmpty) {
      return ListView(
        padding: AppShape.screenBody,
        children: const [NoSalesCard('Nothing was recorded on this day')],
      );
    }
    const gap = SizedBox(height: AppShape.gapSm);
    return ListView(
      padding: AppShape.screenBody,
      children: [
        if (sales.groups.isEmpty)
          const NoSalesCard('No sales on this day')
        else
          DaySummaryCard(history: sales, label: 'REVENUE'),
        gap,
        _MoneyCard(history: history),
        if (history.soldOnCredit > 0) ...[
          gap,
          _SoldOnCreditCard(history: history),
        ],
        if (sales.creditPayments > 0) ...[
          gap,
          CreditPaidCard(history: sales, label: 'Credit paid back'),
        ],
        gap,
        _ExpensesCard(history: history),
        if (sales.groups.isNotEmpty) ...[
          const SizedBox(height: AppShape.cardGap),
          Text('Products sold', style: AppText.sectionHeading),
          const SizedBox(height: 10),
          ProductSalesList(history: sales),
        ],
      ],
    );
  }
}

/// The money to count at the end of the day, by how it came in.
class _MoneyCard extends StatelessWidget {
  const _MoneyCard({required this.history});

  final DayHistory history;

  @override
  Widget build(BuildContext context) {
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'CASH TO EXPECT',
            style: AppText.style(FontWeight.w700, 11, AppColors.positive),
          ),
          const SizedBox(height: AppShape.gapXs),
          MoneyText(
            history.received(PaymentMethod.cash),
            style: AppText.statValue,
          ),
          const SizedBox(height: 2),
          Text(
            [
              ?_fromCredit(PaymentMethod.cash),
              'Before any expenses paid in cash',
            ].join('\n'),
            style: AppText.caption,
          ),
          const Divider(height: 24, color: AppColors.divider),
          _Line(
            label: 'Transfer',
            amount: formatNaira(history.received(PaymentMethod.transfer)),
            caption: _fromCredit(PaymentMethod.transfer),
          ),
          const SizedBox(height: AppShape.gapSm),
          _Line(
            label: 'POS',
            amount: formatNaira(history.received(PaymentMethod.pos)),
            caption: _fromCredit(PaymentMethod.pos),
          ),
        ],
      ),
    );
  }

  String? _fromCredit(PaymentMethod method) =>
      switch (history.report.fromCredit[method]) {
        null => null,
        final paid => 'With ${formatNaira(paid)} from credit customers',
      };
}

class _SoldOnCreditCard extends StatelessWidget {
  const _SoldOnCreditCard({required this.history});

  final DayHistory history;

  @override
  Widget build(BuildContext context) {
    final owed = history.stillOwed;
    return AppCard(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      child: _Line(
        label: 'Sold on credit',
        amount: formatNaira(history.soldOnCredit),
        caption: owed == 0
            ? 'All paid now'
            : '${formatNaira(owed)} still owed now',
      ),
    );
  }
}

class _ExpensesCard extends StatelessWidget {
  const _ExpensesCard({required this.history});

  final DayHistory history;

  @override
  Widget build(BuildContext context) {
    final report = history.report;
    final profit = report.profit;
    return AppCard(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _Line(
            label: 'Expenses',
            amount: formatNaira(report.expensesTotal),
            caption: report.expensesCount == 0
                ? null
                : countNoun(report.expensesCount, 'item'),
          ),
          const SizedBox(height: AppShape.gapSm),
          _Line(
            label: 'Profit after expenses',
            amount:
                '${profitText(profit)}'
                '${profit != null && report.missingCostCount > 0 ? '*' : ''}',
            color: profitColor(profit),
            // The same rule as Net Profit on Reports.
            caption: report.stockExpensesTotal > 0
                ? 'Stock expenses (${formatNaira(report.stockExpensesTotal)}) '
                      'are not taken off. The cost of goods comes off when '
                      'you sell them.'
                : null,
          ),
        ],
      ),
    );
  }
}

/// A label with its amount, and an optional small line below.
class _Line extends StatelessWidget {
  const _Line({
    required this.label,
    required this.amount,
    this.caption,
    this.color = AppColors.textPrimary,
  });

  final String label;
  final String amount;
  final String? caption;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final caption = this.caption;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Flexible(child: Text(label, style: AppText.listTitle)),
            const SizedBox(width: AppShape.gapSm),
            Flexible(
              child: MoneyText.raw(
                amount,
                style: AppText.style(FontWeight.w800, 15, color),
              ),
            ),
          ],
        ),
        if (caption != null) ...[
          const SizedBox(height: 2),
          Text(caption, style: AppText.caption),
        ],
      ],
    );
  }
}
