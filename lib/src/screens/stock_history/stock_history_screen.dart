import 'package:flutter/material.dart';

import '../../data/app_scope.dart';
import '../../data/data_store.dart';
import '../../data/models.dart';
import '../../theme/tokens.dart';
import '../../utils/dates.dart';
import '../../utils/naira.dart';
import '../../utils/qty.dart';
import '../../widgets/app_card.dart';
import '../../widgets/choice_pill.dart';
import '../../widgets/empty_state.dart';
import '../../widgets/error_state.dart';
import '../../widgets/header_back_button.dart';
import '../../widgets/restoring_state.dart';
import '../../widgets/sale_menu.dart';
import '../../widgets/screen_title.dart';
import '../../widgets/sync_widgets.dart';
import '../day/day_screen.dart';
import '../receipt/receipt_screen.dart';

/// What happened in the shop, newest first. For one [product], every movement
/// of its stock: added, taken out and why, sold, and sales deleted. For the
/// whole shop, that plus credit payments and expenses, with the phone each was
/// recorded on.
///
/// Open to staff. It is where a manager sees what happened while they were
/// away, and the way to a sale older than today.
class StockHistoryScreen extends StatefulWidget {
  const StockHistoryScreen({super.key, this.product});

  final Product? product;

  static const route = '/stock-history';

  static Route<void> routeFor({Product? product}) => MaterialPageRoute(
    settings: const RouteSettings(name: route),
    builder: (_) => StockHistoryScreen(product: product),
  );

  static const pageSize = 100;

  @override
  State<StockHistoryScreen> createState() => _StockHistoryScreenState();
}

class _StockHistoryScreenState extends State<StockHistoryScreen> {
  DataStore? _store;
  Stream<List<HistoryEvent>>? _events;
  Stream<Map<DateTime, DayTotals>>? _dayTotals;
  _Show _show = _Show.all;
  int _limit = StockHistoryScreen.pageSize;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final store = AppScope.of(context);
    if (identical(store, _store)) return;
    _store = store;
    // Not for one product: the totals are the whole shop's.
    if (widget.product == null) _dayTotals = store.watchDayTotals();
    _listen();
  }

  void _listen() {
    final store = _store!;
    final product = widget.product;
    _events = switch (_show) {
      _ when product != null => store.watchStockHistory(
        productId: product.id,
        limit: _limit,
      ),
      _Show.all => store.watchHistory(limit: _limit),
      _Show.stock => store.watchStockHistory(limit: _limit),
      _Show.money => store.watchMoneyHistory(limit: _limit),
    };
  }

  void _pick(_Show show) => setState(() {
    _show = show;
    _limit = StockHistoryScreen.pageSize;
    _listen();
  });

  void _showOlder() => setState(() {
    _limit += StockHistoryScreen.pageSize;
    _listen();
  });

  @override
  Widget build(BuildContext context) {
    final product = widget.product;
    return Scaffold(
      backgroundColor: AppColors.appBg,
      body: SafeArea(
        child: Column(
          children: [
            _Header(product: product),
            if (product == null)
              Container(
                alignment: Alignment.centerLeft,
                padding: const EdgeInsets.fromLTRB(20, 12, 20, 0),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final show in _Show.values)
                      ChoicePill(
                        label: show.label,
                        selected: _show == show,
                        onTap: () => _pick(show),
                      ),
                  ],
                ),
              ),
            Expanded(
              child: StreamBuilder<List<HistoryEvent>>(
                key: ValueKey(_show),
                stream: _events,
                builder: (context, snapshot) {
                  if (snapshot.hasError) {
                    return RefreshableViewport(
                      child: ErrorState(onRetry: () => setState(_listen)),
                    );
                  }
                  final events = snapshot.data;
                  if (events == null) return const SizedBox.shrink();
                  if (events.isEmpty) {
                    return RefreshableViewport(
                      child: EmptyUnlessRestoring(
                        empty: _show == _Show.money
                            ? const EmptyState(
                                icon: Icons.history_rounded,
                                title: 'No money entries yet',
                                message:
                                    'Credit payments and expenses recorded '
                                    'from now on will show here.',
                              )
                            : const EmptyState(
                                icon: Icons.history_rounded,
                                title: 'Nothing here yet',
                                message:
                                    'Sales, stock you add and stock you take '
                                    'out will show here.',
                              ),
                      ),
                    );
                  }
                  return StreamBuilder<Map<DateTime, DayTotals>>(
                    stream: _dayTotals,
                    builder: (context, totals) => SyncStateBuilder(
                      builder: (context, sync) => _EventList(
                        events: events,
                        showProduct: product == null,
                        // Held back while restoring: a day that has only half
                        // arrived adds up to a total that was never true.
                        dayTotals: sync.restoring ? null : totals.data,
                        // A full page means there may be more behind it.
                        onShowOlder: events.length < _limit ? null : _showOlder,
                      ),
                    ),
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

enum _Show {
  all('All'),
  stock('Stock'),
  money('Money');

  const _Show(this.label);

  final String label;
}

class _EventList extends StatelessWidget {
  const _EventList({
    required this.events,
    required this.showProduct,
    required this.dayTotals,
    required this.onShowOlder,
  });

  final List<HistoryEvent> events;
  final bool showProduct;

  /// By the start of the day; null when there are none to show.
  final Map<DateTime, DayTotals>? dayTotals;
  final VoidCallback? onShowOlder;

  @override
  Widget build(BuildContext context) {
    final onShowOlder = this.onShowOlder;
    final now = DateTime.now();
    return ListView.builder(
      padding: AppShape.screenBody,
      itemCount: events.length + (onShowOlder == null ? 0 : 1),
      itemBuilder: (context, index) {
        if (index == events.length) {
          return Padding(
            padding: const EdgeInsets.only(top: AppShape.gapMd),
            child: TextButton(
              onPressed: onShowOlder,
              style: TextButton.styleFrom(
                minimumSize: const Size.fromHeight(44),
              ),
              child: Text('Show older', style: AppText.listTitle),
            ),
          );
        }
        final event = events[index];
        final day = startOfToday(event.at);
        final startsDay =
            index == 0 || startOfToday(events[index - 1].at) != day;
        return Column(
          key: ValueKey(event.id),
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (startsDay)
              Padding(
                padding: EdgeInsets.only(
                  top: index == 0 ? 0 : AppShape.gapLg,
                  bottom: AppShape.gapSm,
                ),
                child: showProduct
                    ? _DayHeading(day: day, now: now, totals: dayTotals?[day])
                    : Text(
                        formatDayLabel(day, now: now),
                        style: AppText.sectionHeading,
                      ),
              )
            else
              const SizedBox(height: AppShape.gapSm),
            switch (event) {
              StockEvent() => _EventCard(
                event: event,
                showProduct: showProduct,
              ),
              MoneyEvent() => _MoneyCard(event: event),
            },
          ],
        );
      },
    );
  }
}

/// "Yesterday · Sales ₦45,200 · Paid back ₦5,000". Opens the day's page.
///
/// The totals are the whole day's, however much of it the list has loaded.
class _DayHeading extends StatelessWidget {
  const _DayHeading({
    required this.day,
    required this.now,
    required this.totals,
  });

  final DateTime day;
  final DateTime now;
  final DayTotals? totals;

  @override
  Widget build(BuildContext context) {
    final totals = this.totals;
    return InkWell(
      onTap: () => Navigator.of(context).push(DayScreen.routeFor(day)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 44),
        child: Row(
          children: [
            Expanded(
              child: Text.rich(
                TextSpan(
                  text: formatDayLabel(day, now: now),
                  style: AppText.sectionHeading,
                  children: [
                    TextSpan(
                      text: [
                        if (totals != null && totals.sales > 0)
                          ' · Sales ${formatNaira(totals.sales)}',
                        if (totals != null && totals.paidBack > 0)
                          ' · Paid back ${formatNaira(totals.paidBack)}',
                      ].join(),
                      style: AppText.cardMeta,
                    ),
                  ],
                ),
              ),
            ),
            const Icon(
              Icons.chevron_right_rounded,
              size: 20,
              color: AppColors.textSecondary,
              semanticLabel: 'Open day',
            ),
          ],
        ),
      ),
    );
  }
}

class _EventCard extends StatelessWidget {
  const _EventCard({required this.event, required this.showProduct});

  final StockEvent event;
  final bool showProduct;

  static String _kind(StockEvent event) => switch (event.kind) {
    StockEventKind.opening => 'Opening stock',
    StockEventKind.added => 'Stock added',
    StockEventKind.reduced => event.reduction?.label ?? 'Stock reduced',
    StockEventKind.sale => 'Sale',
    StockEventKind.saleDeleted => 'Sale deleted, stock put back',
  };

  static (IconData, Color, Color) _look(StockEventKind kind) => switch (kind) {
    StockEventKind.opening || StockEventKind.added => (
      Icons.add_rounded,
      AppColors.positive,
      AppColors.positiveTint,
    ),
    StockEventKind.reduced => (
      Icons.remove_rounded,
      AppColors.negative,
      AppColors.negativeTint,
    ),
    StockEventKind.sale => (
      Icons.shopping_cart_rounded,
      AppColors.transfer,
      AppColors.transferTint,
    ),
    StockEventKind.saleDeleted => (
      Icons.undo_rounded,
      AppColors.credit,
      AppColors.creditTint,
    ),
  };

  @override
  Widget build(BuildContext context) {
    final (icon, color, tint) = _look(event.kind);
    final kind = _kind(event);
    final saleId = event.saleId;
    final edited = event.editedAt;
    final total = event.saleTotal;
    final sale = [
      if (total != null) formatNaira(total),
      ?event.customerName,
    ].join(' · ');
    final details = [
      if (showProduct) kind,
      formatTime(event.at),
      if (edited != null)
        startOfToday(edited) == startOfToday(event.at)
            ? 'edited ${formatTime(edited)}'
            : 'edited ${formatDayMonthYear(edited)}',
    ].join(' · ');
    return AppCard(
      padding: EdgeInsets.fromLTRB(14, 10, saleId == null ? 14 : 2, 10),
      onTap: saleId == null
          ? null
          : () => Navigator.of(
              context,
            ).push(ReceiptScreen.routeFor(saleId: saleId)),
      child: Row(
        children: [
          Container(
            width: 32,
            height: 32,
            decoration: BoxDecoration(shape: BoxShape.circle, color: tint),
            child: Icon(icon, size: 16, color: color),
          ),
          const SizedBox(width: AppShape.gapMd),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  showProduct ? event.productName : kind,
                  style: AppText.listTitle,
                ),
                const SizedBox(height: 2),
                if (sale.isNotEmpty) ...[
                  Text(
                    sale,
                    style: AppText.style(
                      FontWeight.w700,
                      12,
                      AppColors.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 2),
                ],
                Text(details, style: AppText.caption),
              ],
            ),
          ),
          const SizedBox(width: AppShape.gapSm),
          Text(
            '${event.delta < 0 ? '−' : '+'}${formatQty(event.delta.abs())}',
            style: AppText.style(
              FontWeight.w800,
              15,
              event.delta < 0 ? AppColors.textPrimary : AppColors.positive,
            ),
          ),
          if (saleId != null) ...[
            const SizedBox(width: 6),
            const Icon(
              Icons.receipt_long_outlined,
              size: 18,
              color: AppColors.textSecondary,
              semanticLabel: 'Open receipt',
            ),
            SaleMenu(saleId: saleId),
          ],
        ],
      ),
    );
  }
}

class _MoneyCard extends StatelessWidget {
  const _MoneyCard({required this.event});

  final MoneyEvent event;

  @override
  Widget build(BuildContext context) {
    final (icon, color, tint, kind, sign) = switch (event.kind) {
      MoneyEventKind.creditPaid => (
        Icons.payments_rounded,
        AppColors.positive,
        AppColors.positiveTint,
        'Credit payment',
        '+',
      ),
      MoneyEventKind.paymentEdited => (
        Icons.edit_rounded,
        AppColors.credit,
        AppColors.creditTint,
        'Payment changed',
        '',
      ),
      MoneyEventKind.paymentDeleted => (
        Icons.undo_rounded,
        AppColors.credit,
        AppColors.creditTint,
        'Payment deleted',
        '−',
      ),
      MoneyEventKind.expenseAdded => (
        Icons.receipt_rounded,
        AppColors.negative,
        AppColors.negativeTint,
        'Expense',
        '−',
      ),
      MoneyEventKind.expenseDeleted => (
        Icons.undo_rounded,
        AppColors.credit,
        AppColors.creditTint,
        'Expense deleted',
        '+',
      ),
    };
    return AppCard(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      child: Row(
        children: [
          Container(
            width: 32,
            height: 32,
            decoration: BoxDecoration(shape: BoxShape.circle, color: tint),
            child: Icon(icon, size: 16, color: color),
          ),
          const SizedBox(width: AppShape.gapMd),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  event.title.isEmpty ? 'No name' : event.title,
                  style: AppText.listTitle,
                ),
                const SizedBox(height: 2),
                Text(
                  '$kind · ${formatTime(event.at)} · ${event.phone}',
                  style: AppText.caption,
                ),
              ],
            ),
          ),
          const SizedBox(width: AppShape.gapSm),
          Text(
            '$sign${formatNaira(event.amount)}',
            style: AppText.style(
              FontWeight.w800,
              15,
              sign == '+' ? AppColors.positive : AppColors.textPrimary,
            ),
          ),
        ],
      ),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header({required this.product});

  final Product? product;

  @override
  Widget build(BuildContext context) {
    final product = this.product;
    return Container(
      decoration: const BoxDecoration(
        color: AppColors.surface,
        border: Border(bottom: BorderSide(color: AppColors.divider)),
      ),
      padding: const EdgeInsets.fromLTRB(8, 4, 20, 4),
      child: Row(
        children: [
          const HeaderBackButton(),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ScreenTitle(
                  product == null ? 'History' : 'Stock history',
                  overflow: TextOverflow.ellipsis,
                ),
                if (product != null)
                  Text(
                    product.name,
                    overflow: TextOverflow.ellipsis,
                    style: AppText.caption,
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
