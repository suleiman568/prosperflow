import 'package:flutter/material.dart';

import '../../brand/brand_lockup.dart';
import '../../data/app_scope.dart';
import '../../data/data_store.dart';
import '../../data/models.dart';
import '../../manager/manager_lock.dart';
import '../../theme/tokens.dart';
import '../../utils/dates.dart';
import '../../utils/plural.dart';
import '../../widgets/app_card.dart';
import '../../widgets/confirm_dialog.dart';
import '../../widgets/day_rollover.dart';
import '../../widgets/day_row.dart';
import '../../widgets/money_text.dart';
import '../../widgets/skeleton.dart';
import '../../sync/sync_engine.dart';
import '../../widgets/app_tab_bar.dart';
import '../../widgets/sync_widgets.dart';
import '../../widgets/unsent_records.dart';
import '../business_profile/business_profile_screen.dart';
import '../day/all_days_screen.dart';
import '../login/login_screen.dart';
import '../manager/manager_screen.dart';

/// Screen 2 — Dashboard.
///
/// Greeting + date; Today's Sales (green) and This Week (blue) stat cards;
/// Low Stock alert (only when any product ≤ 10 units); the last three days;
/// sync status row;
/// 2×2 Quick Actions; Outstanding Credits banner (only when credits exist,
/// taps through to Credits). All numbers stream live from the local store.
class DashboardScreen extends StatelessWidget {
  const DashboardScreen({super.key, this.clock = DateTime.now});

  final DateTime Function() clock;

  static const route = '/dashboard';

  /// How many low products are named, so that a long list can't push the rest
  /// of Home off the screen. Products shows them all.
  static const _lowStockShown = 3;

  @override
  Widget build(BuildContext context) =>
      DayRollover(clock: clock, builder: _build);

  Widget _build(BuildContext context, DateTime today) {
    final store = AppScope.of(context);
    final sync = AppScope.syncOf(context);

    return Scaffold(
      backgroundColor: AppColors.appBg,
      body: SafeArea(
        child: Column(
          children: [
            _AppBar(),
            StreamBuilder<SyncState>(
              stream: sync.watchState(),
              builder: (_, snapshot) =>
                  OfflinePill(state: snapshot.data ?? sync.state),
            ),
            Expanded(
              child: PullToSync(
                child: ListView(
                  padding: AppShape.screenBody,
                  physics: const AlwaysScrollableScrollPhysics(),
                  children: [
                    Text(
                      'Welcome back, ${AppScope.authOf(context).traderName} 👋',
                      style: AppText.style(
                        FontWeight.w800,
                        19,
                        AppColors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(formatFullDate(today), style: AppText.dialogBody),
                    const SizedBox(height: AppShape.cardGap),
                    Row(
                      children: [
                        Expanded(
                          child: SyncStateBuilder(
                            builder: (_, syncState) =>
                                StreamBuilder<SalesStats>(
                                  stream: store.watchTodayStats(),
                                  builder: (_, snapshot) {
                                    final stats =
                                        snapshot.data ??
                                        const SalesStats(total: 0, count: 0);
                                    return _StatCard(
                                      icon: Icons.trending_up_rounded,
                                      label: "Today's Sales",
                                      color: AppColors.positive,
                                      tint: AppColors.positiveTint,
                                      amount: stats.total,
                                      caption:
                                          '${countNoun(stats.count, 'sale')} '
                                          'today',
                                      loading:
                                          !snapshot.hasData ||
                                          syncState.restoring,
                                    );
                                  },
                                ),
                          ),
                        ),
                        const SizedBox(width: AppShape.gridGap),
                        Expanded(
                          child: SyncStateBuilder(
                            builder: (_, syncState) =>
                                StreamBuilder<SalesStats>(
                                  stream: store.watchWeekStats(),
                                  builder: (_, snapshot) {
                                    final stats =
                                        snapshot.data ??
                                        const SalesStats(total: 0, count: 0);
                                    return _StatCard(
                                      icon: Icons.calendar_today_rounded,
                                      label: 'This Week',
                                      color: AppColors.transfer,
                                      tint: AppColors.transferTint,
                                      amount: stats.total,
                                      caption: countNoun(stats.count, 'sale'),
                                      loading:
                                          !snapshot.hasData ||
                                          syncState.restoring,
                                    );
                                  },
                                ),
                          ),
                        ),
                      ],
                    ),
                    SyncStateBuilder(
                      builder: (_, syncState) => StreamBuilder<List<Product>>(
                        stream: store.watchProducts(),
                        builder: (_, snapshot) {
                          final lowStock = (snapshot.data ?? const <Product>[])
                              .where((p) => p.isLow)
                              .toList();
                          // Emptiest first: only the first few are named.
                          lowStock.sort((a, b) => a.stock.compareTo(b.stock));
                          final more = lowStock.length - _lowStockShown;
                          // Silent until the restore is done. Products arrive
                          // before the stock events they derive from, so a
                          // product that is halfway here reads zero — and an
                          // alarm about stock the trader can see on the floor
                          // is how they learn to ignore the alarm.
                          if (lowStock.isEmpty || syncState.restoring) {
                            return const SizedBox.shrink();
                          }
                          return Padding(
                            padding: const EdgeInsets.only(
                              top: AppShape.cardGap,
                            ),
                            child: AppCard.tinted(
                              color: AppColors.creditTint,
                              borderColor: AppColors.creditBorder,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 14,
                              ),
                              onTap: more > 0
                                  ? () => Navigator.of(
                                      context,
                                    ).pushNamed('/products')
                                  : null,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      const Icon(
                                        Icons.warning_amber_rounded,
                                        size: 16,
                                        color: AppColors.credit,
                                      ),
                                      const SizedBox(width: 8),
                                      Text(
                                        'Low Stock Alert',
                                        style: AppText.style(
                                          FontWeight.w800,
                                          13,
                                          AppColors.credit,
                                        ),
                                      ),
                                    ],
                                  ),
                                  for (final product in lowStock.take(
                                    _lowStockShown,
                                  )) ...[
                                    const SizedBox(height: AppShape.gapSm),
                                    Text(
                                      product.lowStockLine,
                                      style: AppText.style(
                                        FontWeight.w600,
                                        13,
                                        AppColors.textPrimary,
                                      ),
                                    ),
                                  ],
                                  if (more > 0) ...[
                                    const SizedBox(height: AppShape.gapSm),
                                    Text(
                                      'and $more more →',
                                      style: AppText.style(
                                        FontWeight.w700,
                                        13,
                                        AppColors.credit,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                    _DailyHistoryCard(today: today),
                    const SizedBox(height: AppShape.cardGap),
                    StreamBuilder<SyncState>(
                      stream: sync.watchState(),
                      builder: (_, snapshot) =>
                          SyncStatusRow(state: snapshot.data ?? sync.state),
                    ),
                    const SizedBox(height: AppShape.cardGap),
                    Text(
                      'Quick Actions',
                      style: AppText.style(
                        FontWeight.w800,
                        15,
                        AppColors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 10),
                    GridView.count(
                      crossAxisCount: 2,
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      mainAxisSpacing: AppShape.gridGap,
                      crossAxisSpacing: AppShape.gridGap,
                      childAspectRatio: 169 / 105,
                      children: [
                        _QuickAction(
                          icon: Icons.shopping_cart_rounded,
                          tint: AppColors.positiveTint,
                          iconColor: AppColors.positive,
                          label: 'Record Sale',
                          route: '/record-sale',
                        ),
                        _QuickAction(
                          icon: Icons.inventory_2_rounded,
                          tint: AppColors.transferTint,
                          iconColor: AppColors.transfer,
                          label: 'Products',
                          route: '/products',
                        ),
                        _QuickAction(
                          icon: Icons.payments_rounded,
                          tint: AppColors.negativeTint,
                          iconColor: AppColors.negative,
                          label: 'Expenses',
                          route: '/expenses',
                        ),
                        _QuickAction(
                          icon: Icons.bar_chart_rounded,
                          tint: AppColors.posTint,
                          iconColor: AppColors.pos,
                          label: 'Reports',
                          route: '/reports',
                        ),
                      ],
                    ),
                    SyncStateBuilder(
                      builder: (_, syncState) => StreamBuilder<List<Credit>>(
                        stream: store.watchOwedCredits(),
                        builder: (context, snapshot) {
                          final credits = snapshot.data ?? const <Credit>[];
                          // Credits are pulled last, so mid-restore this total
                          // is however much of the debt has arrived. A figure
                          // that says a customer owes less than they do is one
                          // a trader might act on.
                          if (credits.isEmpty || syncState.restoring) {
                            return const SizedBox.shrink();
                          }
                          final total = credits.fold(
                            0,
                            (sum, c) => sum + c.balance,
                          );
                          return Padding(
                            padding: const EdgeInsets.only(
                              top: AppShape.cardGap,
                            ),
                            child: AppCard.tinted(
                              color: AppColors.creditTint,
                              borderColor: AppColors.creditBorder,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 14,
                              ),
                              onTap: () =>
                                  Navigator.of(context).pushNamed('/credits'),
                              child: Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: [
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          'OUTSTANDING CREDITS',
                                          overflow: TextOverflow.ellipsis,
                                          style: AppText.style(
                                            FontWeight.w700,
                                            12,
                                            AppColors.credit,
                                          ),
                                        ),
                                        const SizedBox(height: 2),
                                        MoneyText(
                                          total,
                                          style: AppText.style(
                                            FontWeight.w800,
                                            18,
                                            AppColors.credit,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  Text(
                                    '${countNoun(credits.length, 'customer')} →',
                                    style: AppText.style(
                                      FontWeight.w600,
                                      12,
                                      AppColors.credit,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                    const _ReceiptSetupCard(),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
      bottomNavigationBar: const AppTabBar(active: AppTab.home),
    );
  }
}

/// The three days before today, each opening its own page. Today is not here:
/// its sales are at the top of Home.
class _DailyHistoryCard extends StatefulWidget {
  const _DailyHistoryCard({required this.today});

  final DateTime today;

  @override
  State<_DailyHistoryCard> createState() => _DailyHistoryCardState();
}

class _DailyHistoryCardState extends State<_DailyHistoryCard> {
  DataStore? _store;
  Stream<Map<DateTime, DayTotals>>? _totals;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final store = AppScope.of(context);
    if (identical(store, _store)) return;
    _store = store;
    _totals = store.watchDayTotals();
  }

  @override
  Widget build(BuildContext context) {
    return SyncStateBuilder(
      builder: (_, syncState) => StreamBuilder<Map<DateTime, DayTotals>>(
        stream: _totals,
        builder: (context, snapshot) {
          final totals = snapshot.data;
          final today = widget.today;
          // Nothing to look back on yet, or it hasn't all arrived.
          if (totals == null ||
              syncState.restoring ||
              !totals.keys.any((day) => day.isBefore(today))) {
            return const SizedBox.shrink();
          }
          final yesterday = startOfPreviousDay(today);
          final dayBefore = startOfPreviousDay(yesterday);
          final days = [yesterday, dayBefore, startOfPreviousDay(dayBefore)];
          return Padding(
            padding: const EdgeInsets.only(top: AppShape.cardGap),
            child: AppCard(
              padding: const EdgeInsets.fromLTRB(16, 8, 10, 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text('Daily history', style: AppText.cardTitle),
                      ),
                      TextButton(
                        onPressed: () => Navigator.of(
                          context,
                        ).push(AllDaysScreen.routeFor()),
                        child: Text(
                          'See all days',
                          style: AppText.style(
                            FontWeight.w700,
                            13,
                            AppColors.transfer,
                          ),
                        ),
                      ),
                    ],
                  ),
                  for (final day in days) ...[
                    const Divider(height: 1, color: AppColors.divider),
                    DayRow(day: day, today: today, totals: totals[day]),
                  ],
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

/// Shown until the trader has told us their business name: receipts need it
/// at the top, and nothing else in the app asks for it. Once set, the
/// details are edited from the receipt itself.
class _ReceiptSetupCard extends StatelessWidget {
  const _ReceiptSetupCard();

  @override
  Widget build(BuildContext context) {
    final store = AppScope.of(context);
    return SyncStateBuilder(
      builder: (_, syncState) => StreamBuilder<BusinessProfile?>(
        stream: store.watchBusinessProfile(),
        builder: (context, snapshot) {
          // Hidden until the stream has answered (null data is also how a
          // StreamBuilder starts) and while restoring: the profile may simply
          // not have arrived from the trader's other phone yet.
          final answered = snapshot.connectionState == ConnectionState.active;
          if (!answered || snapshot.data != null || syncState.restoring) {
            return const SizedBox.shrink();
          }
          return Padding(
            padding: const EdgeInsets.only(top: AppShape.cardGap),
            child: AppCard(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              semanticLabel: 'Set up your receipts',
              onTap: () =>
                  Navigator.of(context).pushNamed(BusinessProfileScreen.route),
              child: Row(
                children: [
                  Container(
                    width: 38,
                    height: 38,
                    decoration: const BoxDecoration(
                      shape: BoxShape.circle,
                      color: AppColors.inputBg,
                    ),
                    child: const Icon(
                      Icons.receipt_long_outlined,
                      size: 18,
                      color: AppColors.textPrimary,
                    ),
                  ),
                  const SizedBox(width: AppShape.gapMd),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('Set up your receipts', style: AppText.listTitle),
                        const SizedBox(height: 2),
                        Text(
                          'Add your business name and phone number',
                          style: AppText.cardMeta,
                        ),
                      ],
                    ),
                  ),
                  const Icon(
                    Icons.chevron_right_rounded,
                    color: AppColors.textSecondary,
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

class _AppBar extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    return Container(
      color: AppColors.surface,
      padding: const EdgeInsets.fromLTRB(20, 14, 20, 10),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          const Flexible(
            // Shrinks before it would push the buttons off a small phone.
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: BrandLockup.horizontal(fontSize: 18, isHeader: true),
            ),
          ),
          Row(
            children: [
              _CircleIconButton(
                icon: Icons.sync_rounded,
                onTap: () => runManualSync(context),
              ),
              const SizedBox(width: 14),
              _CircleIconButton(
                icon: Icons.lock_outline_rounded,
                label: 'Manager PIN',
                onTap: () =>
                    Navigator.of(context).pushNamed(ManagerScreen.route),
              ),
              const SizedBox(width: 14),
              _CircleIconButton(
                icon: Icons.power_settings_new_rounded,
                onTap: () async {
                  final navigator = Navigator.of(context);
                  final auth = AppScope.authOf(context);
                  final reporter = AppScope.reporterOf(context);
                  final managerLock = ManagerLock.maybeOf(context);
                  final confirmed = await _confirmSignOut(context);
                  if (!confirmed) return;
                  managerLock?.lock();
                  await auth.signOut();
                  // Cleared here rather than on the next sign-in: between the
                  // two, anything this phone reports would otherwise still
                  // carry the id of the trader who just left.
                  await reporter.setTrader(null);
                  navigator.pushReplacementNamed(LoginScreen.route);
                },
              ),
            ],
          ),
        ],
      ),
    );
  }
}

Future<bool> _confirmSignOut(BuildContext context) {
  final state = AppScope.syncOf(context).state;
  if (state.hasPending || state.hasStuck) return confirmSignOutUnsent(context);
  return confirmDialog(
    context,
    title: 'Sign out?',
    message: "You'll need to sign in again to use ProsperFlow.",
    confirmLabel: 'Sign out',
    destructive: true,
  );
}

class _CircleIconButton extends StatelessWidget {
  const _CircleIconButton({
    required this.icon,
    required this.onTap,
    this.label,
  });

  final IconData icon;
  final String? label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      customBorder: const CircleBorder(),
      child: Container(
        width: 34,
        height: 34,
        decoration: const BoxDecoration(
          shape: BoxShape.circle,
          color: AppColors.inputBg,
        ),
        child: Icon(
          icon,
          size: 16,
          color: AppColors.textPrimary,
          semanticLabel: label,
        ),
      ),
    );
  }
}

class _StatCard extends StatelessWidget {
  const _StatCard({
    required this.icon,
    required this.label,
    required this.color,
    required this.tint,
    required this.amount,
    required this.caption,
    this.loading = false,
  });

  final IconData icon;
  final String label;
  final Color color;
  final Color tint;
  final int amount;
  final String caption;

  /// While the stats stream is delivering its first value, show a skeleton
  /// for the figures instead of flashing a stale ₦0 / "0 sales".
  final bool loading;

  @override
  Widget build(BuildContext context) {
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 22,
                height: 22,
                decoration: BoxDecoration(shape: BoxShape.circle, color: tint),
                child: Icon(icon, size: 12, color: color),
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  label,
                  style: AppText.style(FontWeight.w700, 12, color),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          if (loading) ...[
            const Skeleton(width: 100, height: 24),
            const SizedBox(height: 6),
            const Skeleton(width: 60, height: 11),
          ] else ...[
            MoneyText(
              amount,
              style: AppText.style(FontWeight.w900, 24, AppColors.textPrimary),
            ),
            const SizedBox(height: 2),
            Text(caption, style: AppText.style(FontWeight.w600, 11, color)),
          ],
        ],
      ),
    );
  }
}

class _QuickAction extends StatelessWidget {
  const _QuickAction({
    required this.icon,
    required this.tint,
    required this.iconColor,
    required this.label,
    required this.route,
  });

  final IconData icon;
  final Color tint;
  final Color iconColor;
  final String label;
  final String route;

  @override
  Widget build(BuildContext context) {
    return AppCard(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 18),
      onTap: () => Navigator.of(context).pushNamed(route),
      semanticLabel: label,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Container(
            width: 38,
            height: 38,
            decoration: BoxDecoration(shape: BoxShape.circle, color: tint),
            child: Icon(icon, size: 18, color: iconColor),
          ),
          Flexible(
            child: Text(
              label,
              overflow: TextOverflow.ellipsis,
              style: AppText.listTitle,
            ),
          ),
        ],
      ),
    );
  }
}
