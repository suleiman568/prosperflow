import 'package:flutter/material.dart';

import '../../data/app_scope.dart';
import '../../data/data_store.dart';
import '../../theme/tokens.dart';
import '../../widgets/app_card.dart';
import '../../widgets/day_rollover.dart';
import '../../widgets/day_row.dart';
import '../../widgets/empty_state.dart';
import '../../widgets/error_state.dart';
import '../../widgets/header_back_button.dart';
import '../../widgets/restoring_state.dart';
import '../../widgets/screen_title.dart';
import '../../widgets/sync_widgets.dart';

/// Every day that had a sale or a credit payment, newest first.
class AllDaysScreen extends StatefulWidget {
  const AllDaysScreen({super.key});

  static const route = '/days';

  static Route<void> routeFor() => MaterialPageRoute(
    settings: const RouteSettings(name: route),
    builder: (_) => const AllDaysScreen(),
  );

  @override
  State<AllDaysScreen> createState() => _AllDaysScreenState();
}

class _AllDaysScreenState extends State<AllDaysScreen> {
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
  Widget build(BuildContext context) => DayRollover(builder: _build);

  Widget _build(BuildContext context, DateTime today) {
    return Scaffold(
      backgroundColor: AppColors.appBg,
      body: SafeArea(
        child: Column(
          children: [
            Container(
              decoration: const BoxDecoration(
                color: AppColors.surface,
                border: Border(bottom: BorderSide(color: AppColors.divider)),
              ),
              padding: const EdgeInsets.fromLTRB(8, 4, 20, 4),
              child: const Row(
                children: [
                  HeaderBackButton(),
                  Expanded(
                    child: ScreenTitle(
                      'All days',
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
            const TotalsNotice(what: 'sales and payments'),
            Expanded(
              child: SyncStateBuilder(
                builder: (context, sync) {
                  if (sync.restoring) return RestoringState(state: sync);
                  return StreamBuilder<Map<DateTime, DayTotals>>(
                    stream: _totals,
                    builder: (context, snapshot) {
                      if (snapshot.hasError) {
                        return ErrorState(
                          onRetry: () => setState(
                            () => _totals = _store!.watchDayTotals(),
                          ),
                        );
                      }
                      final totals = snapshot.data;
                      if (totals == null) return const SizedBox.shrink();
                      if (totals.isEmpty) {
                        return const EmptyState(
                          icon: Icons.calendar_today_rounded,
                          title: 'No days yet',
                          message: 'Each day you sell will show here.',
                        );
                      }
                      final days = totals.keys.toList()
                        ..sort((a, b) => b.compareTo(a));
                      return ListView.separated(
                        padding: AppShape.screenBody,
                        itemCount: days.length,
                        separatorBuilder: (_, _) =>
                            const SizedBox(height: AppShape.gapSm),
                        itemBuilder: (_, index) => AppCard(
                          padding: const EdgeInsets.fromLTRB(14, 2, 8, 2),
                          child: DayRow(
                            day: days[index],
                            today: today,
                            totals: totals[days[index]],
                          ),
                        ),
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
