import 'dart:async';

import 'package:flutter/material.dart';

import '../../data/app_scope.dart';
import '../../data/customers.dart';
import '../../data/models.dart';
import '../../theme/tokens.dart';
import '../../utils/dates.dart';
import '../../utils/naira.dart';
import '../../widgets/app_card.dart';
import '../../widgets/money_text.dart';
import '../../widgets/app_tab_bar.dart';
import '../../widgets/pressable.dart';
import '../../widgets/header_back_button.dart';
import '../../widgets/choice_pill.dart';
import '../../widgets/empty_state.dart';
import '../../widgets/error_state.dart';
import '../../widgets/screen_title.dart';
import '../../widgets/skeleton.dart';
import '../../widgets/restoring_state.dart';
import '../../widgets/sync_widgets.dart';
import 'customer_screen.dart';
import 'payment_sheet.dart';

/// Screen 7 — Outstanding Credits.
///
/// What is owed in all, then a card per customer: name, what they owe, how
/// long the oldest debt has stood, and "Record payment". Tapping a card opens
/// their debts and payments. "Paid" lists the customers who owe nothing.
class CreditsScreen extends StatefulWidget {
  const CreditsScreen({super.key, this.clock = DateTime.now});

  /// Injectable "now" so the day-rollover behaviour can be tested; production
  /// uses the wall clock.
  final DateTime Function() clock;

  static const route = '/credits';

  @override
  State<CreditsScreen> createState() => _CreditsScreenState();
}

class _CreditsScreenState extends State<CreditsScreen> {
  /// Bumped to force a fresh subscription — by the error panel's "Try again"
  /// and by a pull-to-refresh made from that panel.
  int _retryTick = 0;

  /// Which half of the customers is shown.
  bool _showPaid = false;

  /// Fires at the next midnight in Lagos to recompute the debt-age labels, so a
  /// screen left mounted overnight doesn't keep showing yesterday's day count.
  Timer? _dayRolloverTimer;

  Stream<List<Credit>>? _credits;

  @override
  void initState() {
    super.initState();
    _scheduleDayRollover();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _credits ??= AppScope.of(context).watchCredits();
  }

  void _scheduleDayRollover() {
    final now = widget.clock();
    final nextMidnight = startOfToday(now).add(const Duration(days: 1));
    _dayRolloverTimer = Timer(nextMidnight.difference(now), () {
      if (mounted) setState(() {}); // recompute ages for the new day
      _scheduleDayRollover();
    });
  }

  @override
  void dispose() {
    _dayRolloverTimer?.cancel();
    super.dispose();
  }

  void _retry() {
    if (!mounted) return;
    setState(() {
      _retryTick++;
      _credits = AppScope.of(context).watchCredits();
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.appBg,
      body: SafeArea(
        child: Column(
          children: [
            _Header(),
            const TotalsNotice(what: 'sales and payments'),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 0),
              child: Row(
                children: [
                  for (final (label, paid) in const [
                    ('Owing', false),
                    ('Paid', true),
                  ]) ...[
                    ChoicePill(
                      label: label,
                      selected: _showPaid == paid,
                      onTap: () => setState(() => _showPaid = paid),
                    ),
                    const SizedBox(width: AppShape.gapSm),
                  ],
                ],
              ),
            ),
            Expanded(
              child: StreamBuilder<List<Credit>>(
                key: ValueKey(_retryTick),
                stream: _credits,
                builder: (context, snapshot) {
                  final Widget body;
                  VoidCallback? onRefresh;
                  final credits = snapshot.data;
                  if (snapshot.hasError) {
                    onRefresh = _retry;
                    body = RefreshableViewport(
                      child: ErrorState(onRetry: _retry),
                    );
                  } else if (credits == null) {
                    body = const _LoadingList();
                  } else {
                    final customers = groupCustomers(credits)
                        .where(
                          (c) => (c.owed == 0 && c.overpaid == 0) == _showPaid,
                        )
                        .toList();
                    body = customers.isEmpty
                        ? RefreshableViewport(
                            child: EmptyUnlessRestoring(
                              empty: _showPaid
                                  ? const EmptyState(
                                      icon: Icons.schedule_rounded,
                                      title: 'No one here yet',
                                      message:
                                          'Customers who paid everything they '
                                          'owed will show here.',
                                    )
                                  : const _EmptyState(),
                            ),
                          )
                        : _CustomerList(
                            key: ValueKey(_showPaid),
                            customers: customers,
                            now: widget.clock(),
                          );
                  }
                  return PullToSync(onRefresh: onRefresh, child: body);
                },
              ),
            ),
          ],
        ),
      ),
      bottomNavigationBar: const AppTabBar(active: AppTab.credits),
    );
  }
}

class _Header extends StatelessWidget {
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
            child: ScreenTitle('Credits', overflow: TextOverflow.ellipsis),
          ),
        ],
      ),
    );
  }
}

/// Placeholder total banner + rows shown while the credit stream delivers
/// its first value, so the screen fades in instead of flashing blank.
class _LoadingList extends StatelessWidget {
  const _LoadingList();

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: AppShape.screenBody,
      physics: const AlwaysScrollableScrollPhysics(),
      children: [
        AppCard.tinted(
          color: AppColors.creditTint,
          borderColor: AppColors.creditBorder,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          child: const Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Skeleton(width: 130, height: 12),
              SizedBox(height: AppShape.gapSm),
              Skeleton(width: 150, height: 24),
            ],
          ),
        ),
        for (var i = 0; i < 4; i++) ...[
          const SizedBox(height: AppShape.cardGap),
          const _SkeletonCustomerCard(),
        ],
      ],
    );
  }
}

class _SkeletonCustomerCard extends StatelessWidget {
  const _SkeletonCustomerCard();

  @override
  Widget build(BuildContext context) {
    return const AppCard(
      padding: EdgeInsets.fromLTRB(16, 14, 14, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Skeleton(width: 120, height: 16),
              Skeleton(width: 70, height: 16),
            ],
          ),
          SizedBox(height: AppShape.gapSm),
          Skeleton(width: 150, height: 12),
          SizedBox(height: AppShape.gapMd),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Skeleton(width: 80, height: 12),
              Skeleton(width: 120, height: 44, radius: AppShape.controlRadius),
            ],
          ),
        ],
      ),
    );
  }
}

class _CustomerList extends StatelessWidget {
  const _CustomerList({super.key, required this.customers, required this.now});

  final List<CustomerAccount> customers;
  final DateTime now;

  @override
  Widget build(BuildContext context) {
    final total = customers.fold(0, (sum, c) => sum + c.owed);
    final banner = total > 0 ? 1 : 0;
    return ListView.separated(
      padding: AppShape.screenBody,
      physics: const AlwaysScrollableScrollPhysics(),
      itemCount: customers.length + banner,
      separatorBuilder: (_, _) => const SizedBox(height: AppShape.cardGap),
      itemBuilder: (_, index) => index < banner
          ? _TotalBanner(total)
          : _CustomerCard(customers[index - banner], now: now),
    );
  }
}

class _TotalBanner extends StatelessWidget {
  const _TotalBanner(this.total);

  final int total;

  @override
  Widget build(BuildContext context) {
    return AppCard.tinted(
      color: AppColors.creditTint,
      borderColor: AppColors.creditBorder,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'TOTAL OUTSTANDING',
            style: AppText.style(FontWeight.w700, 12, AppColors.credit),
          ),
          const SizedBox(height: AppShape.gapXs),
          MoneyText(
            total,
            style: AppText.style(FontWeight.w900, 24, AppColors.credit),
          ),
        ],
      ),
    );
  }
}

class _CustomerCard extends StatelessWidget {
  const _CustomerCard(this.customer, {required this.now});

  final CustomerAccount customer;
  final DateTime now;

  @override
  Widget build(BuildContext context) {
    final debts = customer.debts;
    final part = debts.length == 1 ? debts.single : null;
    final phone = customer.phone;
    return AppCard(
      padding: const EdgeInsets.fromLTRB(16, 14, 14, 12),
      onTap: () =>
          Navigator.of(context).push(CustomerScreen.routeFor(customer)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Text(
                  customer.name,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: AppText.cardTitle,
                ),
              ),
              const SizedBox(width: AppShape.gapMd),
              if (debts.isEmpty)
                Text(
                  'Paid',
                  style: AppText.style(FontWeight.w800, 15, AppColors.positive),
                )
              else
                Text(
                  formatNaira(customer.owed),
                  style: AppText.style(FontWeight.w800, 17, AppColors.credit),
                ),
            ],
          ),
          if (phone != null) ...[
            const SizedBox(height: 2),
            Text(phone, style: AppText.cardMeta),
          ],
          const SizedBox(height: 2),
          Text(_detail(debts), style: AppText.cardMeta),
          if (part != null && part.paid + part.paidNow > 0) ...[
            const SizedBox(height: 2),
            Text(
              '${formatNaira(part.paid + part.paidNow)} paid of '
              '${formatNaira(part.amount + part.paidNow)}',
              style: AppText.cardMeta,
            ),
          ],
          if (customer.overpaid > 0) ...[
            const SizedBox(height: AppShape.gapXs),
            Text(
              '⚠ Paid ${formatNaira(customer.overpaid)} too much',
              style: AppText.style(FontWeight.w700, 12, AppColors.negative),
            ),
          ],
          if (debts.isNotEmpty) ...[
            const SizedBox(height: AppShape.gapSm),
            Row(
              children: [
                // Debt age at a glance — turns red once a credit has been
                // outstanding long enough to chase (30+ days).
                Expanded(
                  child: Text(
                    owedLabel(debts.first.soldAt, now: now),
                    style: AppText.style(
                      FontWeight.w700,
                      12,
                      creditIsStale(debts.first.soldAt, now: now)
                          ? AppColors.negative
                          : AppColors.credit,
                    ),
                  ),
                ),
                const SizedBox(width: AppShape.gapSm),
                Pressable(
                  onTap: () => showRecordPayment(
                    context,
                    customer: customer.name,
                    debts: debts,
                  ),
                  semanticLabel: 'Record payment from ${customer.name}',
                  child: Container(
                    height: 44,
                    alignment: Alignment.center,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    decoration: BoxDecoration(
                      color: AppColors.positiveTint,
                      borderRadius: BorderRadius.circular(
                        AppShape.controlRadius,
                      ),
                    ),
                    child: Text(
                      'Record payment',
                      style: AppText.style(
                        FontWeight.w700,
                        13,
                        AppColors.positive,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  /// What the customer took, or for several debts, how many.
  String _detail(List<Credit> debts) {
    if (debts.isEmpty) return _lastPaid();
    return debts.length > 1 ? '${debts.length} debts' : debts.single.product;
  }

  String _lastPaid() {
    final last = customer.payments.firstOrNull;
    return last == null
        ? customer.credits.first.product
        : 'Last paid ${formatDayMonthYear(last.$1.paidAt)}';
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState();

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Container(
            width: 72,
            height: 72,
            decoration: const BoxDecoration(
              shape: BoxShape.circle,
              color: AppColors.positiveTint,
            ),
            child: const Icon(
              Icons.check_circle_rounded,
              size: 44,
              color: AppColors.positive,
            ),
          ),
          const SizedBox(height: 14),
          Text(
            'All credits collected!',
            style: AppText.style(FontWeight.w700, 16, AppColors.textPrimary),
          ),
          const SizedBox(height: 6),
          Text(
            'No customers owe you money.',
            style: AppText.style(FontWeight.w600, 13, AppColors.textSecondary),
          ),
        ],
      ),
    );
  }
}
