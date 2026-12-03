import 'dart:async';

import 'package:flutter/material.dart';

import '../../data/app_scope.dart';
import '../../data/data_store.dart';
import '../../data/models.dart';
import '../../theme/tokens.dart';
import '../../utils/dates.dart';
import '../../utils/naira.dart';
import '../../widgets/app_tab_bar.dart';
import '../../widgets/empty_state.dart';
import '../../widgets/error_state.dart';
import '../../widgets/header_back_button.dart';
import '../../widgets/money_text.dart';
import '../../widgets/pressable.dart';
import '../../widgets/restoring_state.dart';
import '../../widgets/screen_title.dart';
import '../../widgets/skeleton.dart';
import '../../widgets/sync_widgets.dart';
import '../record_sale/record_sale_screen.dart';
import 'transaction_details_sheet.dart';

/// Transactions / Daily History: every sale and expense, newest first,
/// grouped by day like a bank statement.
///
/// Rows load a page at a time as the trader scrolls; day totals come from
/// the database and cover the whole day, so a header is right even before
/// all of its rows have loaded. Those totals reconcile with Reports — see
/// `test/history_reconciliation_test.dart`.
class HistoryScreen extends StatefulWidget {
  const HistoryScreen({super.key});

  static const route = '/history';

  /// Rows per load: a few screens' worth on a tablet, small enough that each
  /// query stays quick on a low-end one.
  static const pageSize = 50;

  @override
  State<HistoryScreen> createState() => _HistoryScreenState();
}

class _HistoryScreenState extends State<HistoryScreen> {
  /// Start loading the next page while this much list is still below the
  /// screen — about two screens — so it has usually arrived before the
  /// trader reaches the end.
  static const _prefetchExtent = 1200.0;

  // keepScrollOffset off: a filter change starts a fresh list, which must
  // open at the top rather than wherever the last one was left.
  final _scroll = ScrollController(keepScrollOffset: false);

  /// The latest page, for an open details sheet to follow: a row that
  /// finishes syncing, or whose credit is collected, updates in the sheet
  /// as well as behind it.
  final _latestPage = ValueNotifier<HistoryPage?>(null);

  DataStore? _store;
  HistoryFilter _filter = const HistoryFilter();
  int _limit = HistoryScreen.pageSize;
  bool _filtersOpen = true;

  StreamSubscription<HistoryPage>? _subscription;
  HistoryPage? _page;
  List<_Row> _rows = const [];
  Object? _error;
  bool _loadingMore = false;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_maybeLoadMore);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final store = AppScope.of(context);
    if (!identical(store, _store)) {
      _store = store;
      _listen();
    }
  }

  @override
  void dispose() {
    _subscription?.cancel();
    _scroll.dispose();
    _latestPage.dispose();
    super.dispose();
  }

  /// (Re)subscribes for the current filter and limit. The previous page stays
  /// on screen until the new one arrives, so loading more never flashes.
  void _listen() {
    _subscription?.cancel();
    _subscription = _store!
        .watchHistory(_filter, limit: _limit)
        .listen(
          (page) {
            if (!mounted) return;
            setState(() {
              _page = page;
              _rows = _flatten(page);
              _latestPage.value = page;
              _error = null;
              _loadingMore = false;
            });
            // A page shorter than the screen gives the trader nothing to
            // scroll, so nothing would ever ask for the next one.
            WidgetsBinding.instance.addPostFrameCallback(
              (_) => _maybeLoadMore(),
            );
          },
          onError: (Object error, StackTrace stack) {
            debugPrint('History failed to load: $error\n$stack');
            if (!mounted) return;
            setState(() {
              _error = error;
              _loadingMore = false;
            });
          },
        );
  }

  void _maybeLoadMore() {
    if (!mounted || !_scroll.hasClients) return;
    final page = _page;
    if (page == null || !page.hasMore || _loadingMore) return;
    if (_scroll.position.extentAfter > _prefetchExtent) return;
    setState(() {
      _loadingMore = true;
      _limit += HistoryScreen.pageSize;
    });
    _listen();
  }

  void _setFilter(HistoryFilter filter) {
    if (filter == _filter) return;
    // The list widget is reused for the new results, and so is its scroll
    // position: without this, changing a filter deep in the history lands
    // mid-way down the new list and loads a page nobody asked for.
    if (_scroll.hasClients) _scroll.jumpTo(0);
    setState(() {
      _filter = filter;
      _limit = HistoryScreen.pageSize;
      _page = null;
      _rows = const [];
      _error = null;
      _loadingMore = false;
    });
    _listen();
  }

  void _retry() {
    setState(() {
      _error = null;
      _page = null;
      _rows = const [];
    });
    _listen();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.appBg,
      body: SafeArea(
        child: Column(
          children: [
            _Header(
              filtersOpen: _filtersOpen,
              filtering: _filter != const HistoryFilter(),
              onToggleFilters: () =>
                  setState(() => _filtersOpen = !_filtersOpen),
            ),
            if (_filtersOpen)
              _FilterBar(filter: _filter, onChanged: _setFilter),
            Expanded(child: PullToSync(child: _body())),
          ],
        ),
      ),
      bottomNavigationBar: const AppTabBar(),
    );
  }

  Widget _body() {
    if (_error != null) {
      return RefreshableViewport(child: ErrorState(onRetry: _retry));
    }
    final page = _page;
    if (page == null) return const _LoadingList();
    if (page.items.isEmpty) {
      return RefreshableViewport(
        child: EmptyUnlessRestoring(
          empty: _filter == const HistoryFilter()
              ? EmptyState(
                  icon: Icons.receipt_long_outlined,
                  title: 'No transactions yet',
                  message:
                      'Every sale and expense you record\n'
                      'shows up here, newest first.',
                  actionLabel: 'Record a sale',
                  onAction: () =>
                      Navigator.of(context).pushNamed(RecordSaleScreen.route),
                )
              : EmptyState(
                  icon: Icons.filter_alt_off_outlined,
                  title: 'Nothing matches',
                  message:
                      'No ${_describe(_filter)} yet.\n'
                      'Try a different filter.',
                  actionLabel: 'Clear filters',
                  onAction: () => _setFilter(const HistoryFilter()),
                ),
        ),
      );
    }

    return SyncStateBuilder(
      builder: (context, sync) => ListView.builder(
        controller: _scroll,
        padding: AppShape.screenBody,
        physics: const AlwaysScrollableScrollPhysics(),
        itemCount: _rows.length + (page.hasMore ? 1 : 0),
        itemBuilder: (context, index) {
          if (index == _rows.length) return const _LoadingMore();
          return switch (_rows[index]) {
            _DayRow(:final day) => _DayHeader(
              day: day,
              filter: _filter,
              // Mid-restore a day's total is only what has arrived so far:
              // the same reason Reports holds its totals back (#38).
              restoring: sync.restoring,
              first: index == 0,
            ),
            _ItemRow(:final item, :final first, :final last) => _HistoryRow(
              item: item,
              first: first,
              last: last,
              onTap: () =>
                  showTransactionDetails(context, item, updates: _latestPage),
            ),
          };
        },
      ),
    );
  }
}

/// "credit owed sales", "expenses" … for the filtered empty state.
String _describe(HistoryFilter filter) {
  final method = filter.method;
  if (method != null) return '${_methodChipLabel(method).toLowerCase()} sales';
  return switch (filter.type) {
    HistoryType.all => 'transactions',
    HistoryType.sales => 'sales',
    HistoryType.expenses => 'expenses',
  };
}

String _methodLabel(PaymentMethod method) => switch (method) {
  PaymentMethod.cash => 'Cash',
  PaymentMethod.transfer => 'Transfer',
  PaymentMethod.pos => 'POS',
  PaymentMethod.credit => 'Credit',
};

/// The Credit chip shows only credit still owed — a collected credit counts
/// as cash, the way Reports counts it — so it says so.
String _methodChipLabel(PaymentMethod method) =>
    method == PaymentMethod.credit ? 'Credit owed' : _methodLabel(method);

const _categoryLabels = {
  ExpenseCategory.delivery: 'Delivery',
  ExpenseCategory.stock: 'Stock',
  ExpenseCategory.rent: 'Rent',
  ExpenseCategory.transport: 'Transport',
  ExpenseCategory.other: 'Other',
};

// ------------------------------------------------------------------ rows

sealed class _Row {
  const _Row();
}

final class _DayRow extends _Row {
  const _DayRow(this.day);
  final HistoryDay day;
}

final class _ItemRow extends _Row {
  const _ItemRow(this.item, {required this.first, required this.last});
  final HistoryItem item;
  final bool first;
  final bool last;
}

/// One flat list of headers and rows, so the list builds only what is on
/// screen however long a day is.
List<_Row> _flatten(HistoryPage page) {
  final days = {for (final d in page.days) d.day: d};
  final items = page.items;
  final rows = <_Row>[];
  for (var i = 0; i < items.length; i++) {
    final day = localDay(items[i].at);
    final first = i == 0 || localDay(items[i - 1].at) != day;
    final last = i == items.length - 1 || localDay(items[i + 1].at) != day;
    if (first) rows.add(_DayRow(days[day]!));
    rows.add(_ItemRow(items[i], first: first, last: last));
  }
  return rows;
}

// ---------------------------------------------------------------- header

class _Header extends StatelessWidget {
  const _Header({
    required this.filtersOpen,
    required this.filtering,
    required this.onToggleFilters,
  });

  final bool filtersOpen;

  /// A filter other than "All" is applied — marked on the icon, so it shows
  /// even with the filter bar hidden.
  final bool filtering;

  final VoidCallback onToggleFilters;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: const BoxDecoration(
        color: AppColors.surface,
        border: Border(bottom: BorderSide(color: AppColors.divider)),
      ),
      padding: const EdgeInsets.fromLTRB(8, 4, 12, 4),
      child: Row(
        children: [
          const HeaderBackButton(),
          const Expanded(
            child: ScreenTitle('History', overflow: TextOverflow.ellipsis),
          ),
          IconButton(
            tooltip: [
              filtersOpen ? 'Hide filters' : 'Show filters',
              if (filtering) '(filter on)',
            ].join(' '),
            onPressed: onToggleFilters,
            icon: Badge(
              isLabelVisible: filtering,
              smallSize: 8,
              backgroundColor: AppColors.action,
              child: const Icon(
                Icons.tune_rounded,
                size: 20,
                color: AppColors.textPrimary,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _FilterBar extends StatelessWidget {
  const _FilterBar({required this.filter, required this.onChanged});

  final HistoryFilter filter;
  final ValueChanged<HistoryFilter> onChanged;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      decoration: const BoxDecoration(
        color: AppColors.surface,
        border: Border(bottom: BorderSide(color: AppColors.divider)),
      ),
      padding: const EdgeInsets.only(bottom: AppShape.gapXs),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _ChipRow(
            children: [
              for (final (type, label) in const [
                (HistoryType.all, 'All'),
                (HistoryType.sales, 'Sales'),
                (HistoryType.expenses, 'Expenses'),
              ])
                _FilterChip(
                  label: label,
                  selected: filter.type == type,
                  // Expenses have no payment method: leaving one selected
                  // would empty the list.
                  onTap: () => onChanged(
                    HistoryFilter(
                      type: type,
                      method: type == HistoryType.expenses
                          ? null
                          : filter.method,
                    ),
                  ),
                ),
            ],
          ),
          // Hidden for Expenses for the same reason.
          if (filter.type != HistoryType.expenses)
            _ChipRow(
              children: [
                for (final method in PaymentMethod.values)
                  _FilterChip(
                    label: _methodChipLabel(method),
                    selected: filter.method == method,
                    // Tapping the selected method again clears it.
                    onTap: () => onChanged(
                      HistoryFilter(
                        type: filter.type,
                        method: filter.method == method ? null : method,
                      ),
                    ),
                  ),
              ],
            ),
        ],
      ),
    );
  }
}

class _ChipRow extends StatelessWidget {
  const _ChipRow({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    // Wrapped, not scrolled sideways: on a narrow phone the last chip —
    // Credit owed — would sit past the edge where nobody looks for it.
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: AppShape.screenPadding),
      child: Wrap(spacing: AppShape.gapSm, children: children),
    );
  }
}

/// The Reports period pill's look, with a full 44dp touch target.
class _FilterChip extends StatelessWidget {
  const _FilterChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      selected: selected,
      child: Pressable(
        onTap: onTap,
        semanticLabel: label,
        child: SizedBox(
          height: 44,
          // widthFactor 1 on both: as wide as the label, not the line. In a
          // Wrap a plain Center — or a Container with an alignment — fills
          // the whole line, and every chip took a row of its own: seven rows
          // of filters, and a page that overflowed on a landscape phone.
          child: Center(
            widthFactor: 1,
            child: Container(
              height: 34,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              decoration: BoxDecoration(
                color: selected ? AppColors.textPrimary : AppColors.inputBg,
                borderRadius: BorderRadius.circular(100),
              ),
              child: Center(
                widthFactor: 1,
                child: Text(
                  label,
                  style: AppText.style(
                    FontWeight.w700,
                    13,
                    selected ? AppColors.appBg : AppColors.textSecondary,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ------------------------------------------------------------ day header

class _DayHeader extends StatelessWidget {
  const _DayHeader({
    required this.day,
    required this.filter,
    required this.restoring,
    required this.first,
  });

  final HistoryDay day;
  final HistoryFilter filter;
  final bool restoring;
  final bool first;

  @override
  Widget build(BuildContext context) {
    // A sales total includes credit nobody has paid yet. Said out loud, so
    // the figure is not read as cash that should be in the tin.
    final creditNote = !restoring && filter.includesSales && day.creditOwed > 0;

    return Padding(
      padding: EdgeInsets.only(
        top: first ? 0 : AppShape.cardGap + AppShape.gapXs,
        bottom: AppShape.gapSm,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Semantics(
                header: true,
                child: Text(
                  formatHistoryDay(day.day),
                  style: AppText.style(
                    FontWeight.w900,
                    15,
                    AppColors.textPrimary,
                  ),
                ),
              ),
              const SizedBox(width: AppShape.gapMd),
              Expanded(
                child: Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: restoring
                      ? const Skeleton(width: 120, height: 12)
                      : FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: AlignmentDirectional.centerEnd,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (filter.includesSales)
                                _DayTotal(
                                  label: 'Sales',
                                  amount: day.moneyIn,
                                  color: AppColors.positive,
                                ),
                              if (filter.includesSales &&
                                  filter.includesExpenses)
                                const SizedBox(width: AppShape.gapMd),
                              if (filter.includesExpenses)
                                _DayTotal(
                                  label: 'Expenses',
                                  amount: day.moneyOut,
                                  // The deeper red: plain red at this size
                                  // washes out in sunlight.
                                  color: AppColors.negativeDeep,
                                ),
                            ],
                          ),
                        ),
                ),
              ),
            ],
          ),
          if (creditNote)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                '${formatNaira(day.creditOwed)} on credit',
                textAlign: TextAlign.end,
                style: AppText.style(FontWeight.w700, 12, AppColors.credit),
              ),
            ),
        ],
      ),
    );
  }
}

/// "Sales ₦27,600": dark, heavy type throughout — the header is the figure
/// a trader checks at a glance, often outdoors.
class _DayTotal extends StatelessWidget {
  const _DayTotal({
    required this.label,
    required this.amount,
    required this.color,
  });

  final String label;
  final int amount;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Text.rich(
      TextSpan(
        children: [
          TextSpan(
            text: '$label ',
            style: AppText.style(FontWeight.w700, 13, AppColors.textPrimary),
          ),
          TextSpan(
            text: formatNaira(amount),
            style: AppText.style(FontWeight.w900, 13, color),
          ),
        ],
      ),
      maxLines: 1,
    );
  }
}

// ------------------------------------------------------------------- row

/// One sale or expense. Rows of the same day render as one card: rounded at
/// the day's first and last row, hairline-divided between.
class _HistoryRow extends StatelessWidget {
  const _HistoryRow({
    required this.item,
    required this.first,
    required this.last,
    required this.onTap,
  });

  final HistoryItem item;
  final bool first;
  final bool last;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    const radius = Radius.circular(AppShape.cardRadius);
    final (title, subtitle, amountText, amountColor, label) = switch (item) {
      HistorySale(:final sale, :final creditCollected) => (
        sale.productName,
        [
          formatTime(sale.soldAt),
          _methodLabel(sale.method),
          if (sale.method == PaymentMethod.credit) ?sale.customerName,
        ].join(' · '),
        '+${formatNaira(sale.total)}',
        AppColors.positive,
        sale.method == PaymentMethod.credit
            ? (creditCollected
                  ? const _StatusLabel.collected()
                  : const _StatusLabel.owed())
            : null,
      ),
      // An expense's time is only the moment it was typed in, or midnight if
      // a date was picked — so it shows its category instead. The date is
      // the day header above it.
      HistoryExpense(:final expense) => (
        expense.description,
        'Expense · ${_categoryLabels[expense.category]}',
        '-${formatNaira(expense.amount)}',
        AppColors.textPrimary,
        null,
      ),
    };

    // Material + InkWell rather than Pressable: a row is part of a day's
    // card, and Pressable's shrink would pull it away from its neighbours.
    // The ripple is clipped to the card's corners.
    return Material(
      color: AppColors.surface,
      borderRadius: BorderRadius.vertical(
        top: first ? radius : Radius.zero,
        bottom: last ? radius : Radius.zero,
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Column(
          children: [
            if (!first)
              const Divider(
                height: 1,
                thickness: 1,
                indent: 64,
                color: AppColors.divider,
              ),
            MergeSemantics(
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: AppShape.gapLg,
                  vertical: AppShape.gapMd,
                ),
                child: Row(
                  children: [
                    _RowIcon(isSale: item is HistorySale),
                    const SizedBox(width: AppShape.gapMd),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            title,
                            style: AppText.listTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          const SizedBox(height: 2),
                          Row(
                            children: [
                              Flexible(
                                child: Text(
                                  subtitle,
                                  style: AppText.cardMeta,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              if (!item.synced) ...[
                                const SizedBox(width: 6),
                                const _NotSyncedIcon(),
                              ],
                            ],
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: AppShape.gapMd),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 150),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          MoneyText.raw(
                            amountText,
                            style: AppText.style(
                              FontWeight.w800,
                              14,
                              amountColor,
                            ),
                          ),
                          if (label != null) ...[
                            const SizedBox(height: AppShape.gapXs),
                            label,
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _RowIcon extends StatelessWidget {
  const _RowIcon({required this.isSale});

  final bool isSale;

  @override
  Widget build(BuildContext context) {
    return ExcludeSemantics(
      child: Container(
        width: 36,
        height: 36,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: isSale ? AppColors.positiveTint : AppColors.negativeTint,
        ),
        child: Icon(
          // Money in and money out, as a bank statement draws them.
          isSale ? Icons.south_west_rounded : Icons.north_east_rounded,
          size: 18,
          color: isSale ? AppColors.positive : AppColors.negative,
        ),
      ),
    );
  }
}

class _StatusLabel extends StatelessWidget {
  const _StatusLabel.owed()
    : text = 'Credit owed',
      color = AppColors.credit,
      tint = AppColors.creditTint;

  const _StatusLabel.collected()
    : text = 'Credit collected',
      color = AppColors.positive,
      tint = AppColors.positiveTint;

  final String text;
  final Color color;
  final Color tint;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: tint,
        borderRadius: BorderRadius.circular(100),
      ),
      child: Text(text, style: AppText.style(FontWeight.w700, 11, color)),
    );
  }
}

class _NotSyncedIcon extends StatelessWidget {
  const _NotSyncedIcon();

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: 'Not synced yet',
      child: Semantics(
        label: 'Not synced yet',
        child: const Icon(
          Icons.cloud_upload_outlined,
          size: 14,
          color: AppColors.placeholder,
        ),
      ),
    );
  }
}

// --------------------------------------------------------------- loading

class _LoadingMore extends StatelessWidget {
  const _LoadingMore();

  @override
  Widget build(BuildContext context) {
    return const Padding(
      padding: EdgeInsets.symmetric(vertical: AppShape.gapLg),
      child: Center(
        child: SizedBox(
          width: 22,
          height: 22,
          child: CircularProgressIndicator(
            strokeWidth: 2.2,
            color: AppColors.placeholder,
          ),
        ),
      ),
    );
  }
}

/// Placeholder day while the first page loads, so the screen fades in
/// rather than flashing blank.
class _LoadingList extends StatelessWidget {
  const _LoadingList();

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: AppShape.screenBody,
      physics: const AlwaysScrollableScrollPhysics(),
      children: [
        const Padding(
          padding: EdgeInsets.only(bottom: AppShape.gapSm),
          child: Row(
            children: [
              Skeleton(width: 70, height: 14),
              Spacer(),
              Skeleton(width: 120, height: 12),
            ],
          ),
        ),
        Container(
          decoration: BoxDecoration(
            color: AppColors.surface,
            borderRadius: BorderRadius.circular(AppShape.cardRadius),
          ),
          child: Column(
            children: [
              for (var i = 0; i < 5; i++)
                const Padding(
                  padding: EdgeInsets.symmetric(
                    horizontal: AppShape.gapLg,
                    vertical: AppShape.gapMd,
                  ),
                  child: Row(
                    children: [
                      Skeleton.circle(size: 36),
                      SizedBox(width: AppShape.gapMd),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Skeleton(width: 140, height: 13),
                            SizedBox(height: 6),
                            Skeleton(width: 90, height: 11),
                          ],
                        ),
                      ),
                      Skeleton(width: 70, height: 14),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}
