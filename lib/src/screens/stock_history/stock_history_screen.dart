import 'package:flutter/material.dart';

import '../../data/app_scope.dart';
import '../../data/data_store.dart';
import '../../data/models.dart';
import '../../theme/tokens.dart';
import '../../utils/dates.dart';
import '../../utils/qty.dart';
import '../../widgets/app_card.dart';
import '../../widgets/empty_state.dart';
import '../../widgets/error_state.dart';
import '../../widgets/header_back_button.dart';
import '../../widgets/restoring_state.dart';
import '../../widgets/sale_menu.dart';
import '../../widgets/screen_title.dart';
import '../../widgets/sync_widgets.dart';
import '../receipt/receipt_screen.dart';

/// Every movement of stock, newest first: opening stock, stock added, stock
/// taken out and why, sales, and deleted sales. For one [product] or for all.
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
  Stream<List<StockEvent>>? _events;
  int _limit = StockHistoryScreen.pageSize;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final store = AppScope.of(context);
    if (identical(store, _store)) return;
    _store = store;
    _listen();
  }

  void _listen() => _events = _store!.watchStockHistory(
    productId: widget.product?.id,
    limit: _limit,
  );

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
            Expanded(
              child: StreamBuilder<List<StockEvent>>(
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
                    return const RefreshableViewport(
                      child: EmptyUnlessRestoring(
                        empty: EmptyState(
                          icon: Icons.history_rounded,
                          title: 'No stock changes yet',
                          message:
                              'Sales, stock you add and stock you take out '
                              'will show here.',
                        ),
                      ),
                    );
                  }
                  return _EventList(
                    events: events,
                    showProduct: product == null,
                    // A full page means there may be more behind it.
                    onShowOlder: events.length < _limit ? null : _showOlder,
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

class _EventList extends StatelessWidget {
  const _EventList({
    required this.events,
    required this.showProduct,
    required this.onShowOlder,
  });

  final List<StockEvent> events;
  final bool showProduct;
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
                child: Text(
                  _dayLabel(day, startOfToday(now)),
                  style: AppText.sectionHeading,
                ),
              )
            else
              const SizedBox(height: AppShape.gapSm),
            _EventCard(event: event, showProduct: showProduct),
          ],
        );
      },
    );
  }

  static String _dayLabel(DateTime day, DateTime today) {
    if (day == today) return 'Today';
    if (day == DateTime(today.year, today.month, today.day - 1)) {
      return 'Yesterday';
    }
    return formatFullDate(day);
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
          if (saleId != null) SaleMenu(saleId: saleId),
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
                const ScreenTitle(
                  'Stock history',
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
