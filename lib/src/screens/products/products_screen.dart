import 'package:flutter/material.dart';

import '../../data/app_scope.dart';
import '../../data/models.dart';
import '../../manager/manager_dialogs.dart';
import '../../theme/tokens.dart';
import '../../utils/haptics.dart';
import '../../utils/naira.dart';
import '../../utils/units.dart';
import '../../widgets/app_card.dart';
import '../../widgets/discard_dialog.dart';
import '../../widgets/app_tab_bar.dart';
import '../../widgets/header_back_button.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/choice_pill.dart';
import '../../widgets/deletable_card.dart';
import '../../widgets/empty_state.dart';
import '../../widgets/error_state.dart';
import '../../widgets/filled_input.dart';
import '../../widgets/pressable.dart';
import '../../widgets/primary_button.dart';
import '../../widgets/product_name_fields.dart';
import '../../widgets/screen_title.dart';
import '../../widgets/skeleton.dart';
import '../../widgets/restoring_state.dart';
import '../../widgets/sync_widgets.dart';
import '../../utils/qty.dart';
import '../stock_history/stock_history_screen.dart';
import 'reduce_stock_sheet.dart';

/// Screen 4 — Products.
///
/// Product cards (name, stock + unit, buy → sell price, stock/LOW badge);
/// green FAB opens the Add Product bottom sheet (name, unit, buy/sell price,
/// opening stock).
class ProductsScreen extends StatefulWidget {
  const ProductsScreen({super.key});

  static const route = '/products';

  @override
  State<ProductsScreen> createState() => _ProductsScreenState();
}

class _ProductsScreenState extends State<ProductsScreen> {
  /// Bumped to force a fresh subscription — by the error panel's "Try again"
  /// and by a pull-to-refresh made from that panel.
  int _retryTick = 0;

  void _retry() {
    if (mounted) setState(() => _retryTick++);
  }

  void _openAddProduct() {
    final store = AppScope.of(context);
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      // enableDrag off so a drag-dismiss can't bypass the DiscardGuard.
      enableDrag: false,
      backgroundColor: AppColors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (sheetContext) => _AddProductSheet(
        onAdd: (name, unit, stock, buyPrice, sellPrice) async {
          await store.addProduct(
            name: name,
            unit: unit,
            stock: stock,
            buyPrice: buyPrice,
            sellPrice: sellPrice,
          );
          if (!mounted) return;
          AppHaptics.success();
          showAppToast(context, '✅ $name added');
        },
      ),
    );
  }

  Future<void> _deleteProduct(Product product) async {
    await AppScope.of(context).deleteProduct(product.id);
    if (!mounted) return;
    AppHaptics.warning();
    showAppToast(context, '✅ ${product.name} deleted');
  }

  void _openAddStock(Product product) {
    final store = AppScope.of(context);
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      // enableDrag off so a drag-dismiss can't bypass the DiscardGuard.
      enableDrag: false,
      backgroundColor: AppColors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (sheetContext) => _AddStockSheet(
        product: product,
        onSave: (quantity) async {
          final total = await store.addStock(product.id, quantity);
          if (!mounted) return;
          AppHaptics.success();
          showAppToast(
            context,
            '✅ Added $quantity ${unitFor(quantity, product.unit)}. '
            'Stock is now ${formatQty(total)}.',
          );
        },
      ),
    );
  }

  void _openEditProduct(Product product) {
    final store = AppScope.of(context);
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      // enableDrag off so a drag-dismiss can't bypass the DiscardGuard.
      enableDrag: false,
      backgroundColor: AppColors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (sheetContext) => _EditProductSheet(
        product: product,
        onSave: (name, unit, buyPrice, sellPrice, lowStockThreshold) async {
          await store.updateProduct(
            id: product.id,
            name: name,
            unit: unit,
            buyPrice: buyPrice,
            sellPrice: sellPrice,
            lowStockThreshold: lowStockThreshold,
          );
          if (!mounted) return;
          AppHaptics.success();
          showAppToast(context, '✅ $name updated');
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final store = AppScope.of(context);
    return Scaffold(
      backgroundColor: AppColors.appBg,
      body: SafeArea(
        child: Column(
          children: [
            _Header(),
            const TotalsNotice(),
            Expanded(
              child: StreamBuilder<List<Product>>(
                key: ValueKey(_retryTick),
                stream: store.watchProducts(),
                builder: (context, snapshot) {
                  final Widget body;
                  VoidCallback? onRefresh;
                  if (snapshot.hasError) {
                    onRefresh = _retry;
                    body = RefreshableViewport(
                      child: ErrorState(onRetry: _retry),
                    );
                  } else if (!snapshot.hasData) {
                    body = const _LoadingList();
                  } else if (snapshot.data!.isEmpty) {
                    body = RefreshableViewport(
                      child: EmptyUnlessRestoring(
                        empty: EmptyState(
                          icon: Icons.inventory_2_outlined,
                          title: 'No products yet',
                          message: 'Everything you sell lives here.',
                          actionLabel: 'Add product',
                          onAction: _openAddProduct,
                        ),
                      ),
                    );
                  } else {
                    final products = snapshot.data!;
                    body = ListView.separated(
                      padding: AppShape.screenBodyFab,
                      physics: const AlwaysScrollableScrollPhysics(),
                      itemCount: products.length,
                      separatorBuilder: (_, _) =>
                          const SizedBox(height: AppShape.cardGap),
                      itemBuilder: (_, index) => DeletableCard(
                        itemKey: products[index].id,
                        title: 'Delete ${products[index].name}?',
                        message:
                            'It will be removed from your products. '
                            'Past sales are not affected.',
                        onDelete: () => _deleteProduct(products[index]),
                        guard: requireManager,
                        child: _ProductCard(
                          product: products[index],
                          menu: CardOverflowMenu(
                            title: 'Delete ${products[index].name}?',
                            message:
                                'It will be removed from your products. '
                                'Past sales are not affected.',
                            onDelete: () => _deleteProduct(products[index]),
                            onAddStock: () => _openAddStock(products[index]),
                            onReduceStock: () =>
                                showReduceStock(context, products[index]),
                            onStockHistory: () => Navigator.of(context).push(
                              StockHistoryScreen.routeFor(
                                product: products[index],
                              ),
                            ),
                            guard: requireManager,
                            onEdit: () => _openEditProduct(products[index]),
                          ),
                        ),
                      ),
                    );
                  }
                  return PullToSync(onRefresh: onRefresh, child: body);
                },
              ),
            ),
          ],
        ),
      ),
      floatingActionButton: _Fab(onTap: _openAddProduct),
      bottomNavigationBar: const AppTabBar(active: AppTab.products),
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
            child: ScreenTitle('Products', overflow: TextOverflow.ellipsis),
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
        ],
      ),
    );
  }
}

/// Placeholder cards shown while the product stream delivers its first value,
/// so the list fades in instead of flashing an empty screen.
class _LoadingList extends StatelessWidget {
  const _LoadingList();

  @override
  Widget build(BuildContext context) {
    return ListView.separated(
      padding: AppShape.screenBodyFab,
      physics: const AlwaysScrollableScrollPhysics(),
      itemCount: 5,
      separatorBuilder: (_, _) => const SizedBox(height: AppShape.cardGap),
      itemBuilder: (_, _) => const _SkeletonProductCard(),
    );
  }
}

class _SkeletonProductCard extends StatelessWidget {
  const _SkeletonProductCard();

  @override
  Widget build(BuildContext context) {
    return const AppCard(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Skeleton(width: 150, height: 15),
                SizedBox(height: 10),
                Skeleton(width: 80, height: 12),
                SizedBox(height: 6),
                Skeleton(width: 120, height: 12),
              ],
            ),
          ),
          Skeleton(width: 40, height: 20, radius: 100),
        ],
      ),
    );
  }
}

class _ProductCard extends StatelessWidget {
  const _ProductCard({required this.product, this.menu});

  final Product product;
  final Widget? menu;

  @override
  Widget build(BuildContext context) {
    return AppCard(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(product.name, style: AppText.cardTitle),
                const SizedBox(height: AppShape.gapXs),
                Text(
                  '${formatQty(product.stock)} ${product.unit}',
                  style: AppText.cardMeta,
                ),
                const SizedBox(height: 2),
                Text(
                  '${formatNaira(product.buyPrice)} → '
                  '${formatNaira(product.sellPrice)}',
                  style: AppText.cardMeta,
                ),
              ],
            ),
          ),
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
                decoration: BoxDecoration(
                  color: product.isLow
                      ? AppColors.creditTint
                      : AppColors.positiveTint,
                  borderRadius: BorderRadius.circular(100),
                ),
                child: Text(
                  product.isLow ? 'LOW' : formatQty(product.stock),
                  style: AppText.style(
                    FontWeight.w800,
                    10,
                    product.isLow ? AppColors.credit : AppColors.positive,
                  ),
                ),
              ),
              if (menu != null) ...[const SizedBox(height: 6), menu!],
            ],
          ),
        ],
      ),
    );
  }
}

class _Fab extends StatelessWidget {
  const _Fab({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Pressable(
      onTap: onTap,
      semanticLabel: 'Add product',
      child: Container(
        width: 56,
        height: 56,
        decoration: const BoxDecoration(
          shape: BoxShape.circle,
          color: AppColors.action,
        ).copyWith(boxShadow: AppShape.glow(AppColors.action)),
        child: const Icon(Icons.add, size: 24, color: AppColors.onAction),
      ),
    );
  }
}

typedef _AddProduct =
    Future<void> Function(
      String name,
      String unit,
      int stock,
      int buyPrice,
      int sellPrice,
    );

/// Live below-cost / no-margin hint for the product forms. Returns null while
/// either price is still blank or unparseable, or when the sell price clears
/// the buy price. Surfaces a losing price the moment it's typed — at
/// product-definition time — rather than only warning later at sale time.
Widget? _marginWarning(String buyText, String sellText) {
  final buy = parseAmount(buyText);
  final sell = parseAmount(sellText);
  if (buy == null || sell == null) return null;
  final String message;
  final Color color;
  if (sell < buy) {
    message =
        '⚠ Below cost — you lose ${formatNaira(buy - sell)} on every sale';
    color = AppColors.negative;
  } else if (sell == buy) {
    message = '⚠ No profit — this price only covers your cost';
    color = AppColors.credit;
  } else {
    return null;
  }
  return Padding(
    padding: const EdgeInsets.only(top: AppShape.gapSm),
    child: Text(message, style: AppText.style(FontWeight.w700, 12, color)),
  );
}

String? _missingPrice(String buy, String sell) {
  if (parseAmount(buy) == null) return 'Type the buy price';
  if (parseAmount(sell) == null) return 'Type the sell price';
  return null;
}

/// Says by the save button why nothing was saved: the field itself may be
/// scrolled out of sight.
Widget? _notSaved(bool show, String? problem) => !show || problem == null
    ? null
    : Padding(
        padding: const EdgeInsets.only(bottom: AppShape.gapSm),
        child: SheetError('Not saved. $problem'),
      );

class _AddProductSheet extends StatefulWidget {
  const _AddProductSheet({required this.onAdd});

  final _AddProduct onAdd;

  @override
  State<_AddProductSheet> createState() => _AddProductSheetState();
}

class _AddProductSheetState extends State<_AddProductSheet> {
  final _naming = ProductNameForm();
  final _buyPrice = TextEditingController();
  final _sellPrice = TextEditingController();
  final _stock = TextEditingController();
  bool _showMissing = false;
  bool _saving = false;

  @override
  void dispose() {
    _naming.dispose();
    _buyPrice.dispose();
    _sellPrice.dispose();
    _stock.dispose();
    super.dispose();
  }

  /// What stops the product being saved, or null.
  String? get _problem =>
      _naming.problem ??
      _missingPrice(_buyPrice.text, _sellPrice.text) ??
      (int.tryParse(_stock.text.trim()) == null
          ? 'Type the opening stock'
          : null);

  // Normalized so whitespace-only input doesn't count as unsaved work.
  bool get _isDirty =>
      _naming.isDirty ||
      _buyPrice.text.trim().isNotEmpty ||
      _sellPrice.text.trim().isNotEmpty ||
      _stock.text.trim().isNotEmpty;

  Future<void> _submit() async {
    if (_saving) return;
    final buy = parseAmount(_buyPrice.text);
    final sell = parseAmount(_sellPrice.text);
    final stock = int.tryParse(_stock.text.trim());
    if (_problem != null || buy == null || sell == null || stock == null) {
      setState(() => _showMissing = true);
      return;
    }
    // Read before the question: nothing typed while it opens may slip in.
    final (name, unit) = (_naming.fullName, _naming.unit);
    _saving = true;
    final meant = await confirmSameName(context, name);
    _saving = false;
    if (!meant || !mounted) return;
    widget.onAdd(name, unit, stock, buy, sell);
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    return DiscardGuard(
      isDirty: () => _isDirty,
      child: Padding(
        padding: EdgeInsets.only(
          left: 20,
          right: 20,
          top: 18,
          bottom: MediaQuery.of(context).viewInsets.bottom + 20,
        ),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Add Product', style: AppText.screenTitle),
              const SizedBox(height: AppShape.gapLg),
              ProductNameFields(
                form: _naming,
                showMissing: _showMissing,
                onChanged: () => setState(() {}),
              ),
              const SizedBox(height: AppShape.cardGap),
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _label('BUY PRICE (₦)'),
                        FilledInput(
                          hint: '6,800',
                          controller: _buyPrice,
                          groupThousands: true,
                          textInputAction: TextInputAction.next,
                          onChanged: (_) => setState(() {}),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: AppShape.gridGap),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _label('SELL PRICE (₦)'),
                        FilledInput(
                          hint: '9,200',
                          controller: _sellPrice,
                          groupThousands: true,
                          textInputAction: TextInputAction.next,
                          onChanged: (_) => setState(() {}),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              ?_marginWarning(_buyPrice.text, _sellPrice.text),
              const SizedBox(height: AppShape.cardGap),
              _label('OPENING STOCK'),
              FilledInput(
                hint: '42',
                controller: _stock,
                digitsOnly: true,
                onChanged: (_) => setState(() {}),
                textInputAction: TextInputAction.done,
              ),
              const SizedBox(height: 22),
              ?_notSaved(_showMissing, _problem),
              PrimaryButton(label: 'Add Product', onPressed: _submit),
            ],
          ),
        ),
      ),
    );
  }

  Widget _label(String text) => Padding(
    padding: const EdgeInsets.only(bottom: 6),
    child: Text(text, style: AppText.fieldLabel),
  );
}

typedef _SaveProduct =
    Future<void> Function(
      String name,
      String unit,
      int? buyPrice,
      int? sellPrice,
      int lowStockThreshold,
    );

/// Edit sheet for an existing product. Stock is shown but not editable — it
/// changes through sales and Add stock; prices/name/unit/threshold change
/// here. Edits
/// never touch past sales (their price/cost snapshots are frozen).
class _EditProductSheet extends StatefulWidget {
  const _EditProductSheet({required this.product, required this.onSave});

  final Product product;
  final _SaveProduct onSave;

  @override
  State<_EditProductSheet> createState() => _EditProductSheetState();
}

class _EditProductSheetState extends State<_EditProductSheet> {
  late final _naming = ProductNameForm.of(widget.product);
  // Seeded already grouped: input formatters only run on typed edits, so a
  // raw seed would sit ungrouped until the trader touched the field.
  late final _buyPrice = TextEditingController(
    text: groupDigits('${widget.product.buyPrice}'),
  );
  late final _sellPrice = TextEditingController(
    text: groupDigits('${widget.product.sellPrice}'),
  );
  late final _threshold = TextEditingController(
    text: '${widget.product.lowStockThreshold}',
  );
  bool _showMissing = false;
  bool _saving = false;

  /// A question is open over the sheet, and nothing is being saved yet.
  bool _asking = false;

  @override
  void dispose() {
    _naming.dispose();
    _buyPrice.dispose();
    _sellPrice.dispose();
    _threshold.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_saving || _asking) return;
    final (name, unit) = (_naming.fullName, _naming.unit);
    final buy = parseAmount(_buyPrice.text);
    final sell = parseAmount(_sellPrice.text);
    final threshold = int.tryParse(_threshold.text.trim());
    if (_problem != null || buy == null || sell == null || threshold == null) {
      setState(() => _showMissing = true);
      return;
    }
    // Only a price change needs the manager; staff can fix a name.
    // Null for a price left alone, so saving can't put back one that has
    // changed on another phone since this sheet opened.
    final newBuy = buy == widget.product.buyPrice ? null : buy;
    final newSell = sell == widget.product.sellPrice ? null : sell;
    final priceChanged = newBuy != null || newSell != null;
    var allowed = false;
    _asking = true;
    try {
      // The PIN comes last, so that an unlock can't run out while the question
      // about the name is open.
      allowed =
          (name == widget.product.name ||
              await confirmSameName(context, name, except: widget.product)) &&
          mounted &&
          (!priceChanged || await requireManager(context));
    } finally {
      _asking = false;
    }
    if (!allowed || !mounted) return;
    setState(() => _saving = true);
    final navigator = Navigator.of(context);
    try {
      await widget.onSave(name, unit, newBuy, newSell, threshold);
    } catch (_) {
      // Keep the sheet open so nothing typed is lost, and release the button.
      if (mounted) {
        setState(() => _saving = false);
        showAppToast(context, '⚠ Could not save changes — please try again');
      }
      return;
    }
    navigator.pop();
  }

  /// What stops the changes being saved, or null.
  String? get _problem =>
      _naming.problem ??
      _missingPrice(_buyPrice.text, _sellPrice.text) ??
      (int.tryParse(_threshold.text.trim()) == null
          ? 'Type the number to alert you at'
          : null);

  // Compare normalized values against the saved product, so re-typing the
  // same text with stray whitespace (a no-op on save) isn't "dirty".
  bool get _isDirty =>
      _naming.isDirty ||
      // Money fields carry separators, so compare parsed values — "6,800"
      // and "6800" are the same amount and must not read as an edit.
      parseAmount(_buyPrice.text) != widget.product.buyPrice ||
      parseAmount(_sellPrice.text) != widget.product.sellPrice ||
      _threshold.text.trim() != '${widget.product.lowStockThreshold}';

  Widget _label(String text) => Padding(
    padding: const EdgeInsets.only(bottom: 6),
    child: Text(text, style: AppText.fieldLabel),
  );

  @override
  Widget build(BuildContext context) {
    return DiscardGuard(
      isDirty: () => _isDirty,
      busy: () => _saving,
      child: Padding(
        padding: EdgeInsets.only(
          left: 20,
          right: 20,
          top: 18,
          bottom: MediaQuery.of(context).viewInsets.bottom + 20,
        ),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Edit Product', style: AppText.screenTitle),
              const SizedBox(height: AppShape.gapXs),
              Text(
                'Past sales keep their original prices.',
                style: AppText.cardMeta,
              ),
              const SizedBox(height: AppShape.gapLg),
              ProductNameFields(
                form: _naming,
                showMissing: _showMissing,
                onChanged: () => setState(() {}),
              ),
              const SizedBox(height: AppShape.cardGap),
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _label('BUY PRICE (₦)'),
                        FilledInput(
                          hint: '6,800',
                          controller: _buyPrice,
                          groupThousands: true,
                          textInputAction: TextInputAction.next,
                          onChanged: (_) => setState(() {}),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: AppShape.gridGap),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _label('SELL PRICE (₦)'),
                        FilledInput(
                          hint: '9,200',
                          controller: _sellPrice,
                          groupThousands: true,
                          textInputAction: TextInputAction.next,
                          onChanged: (_) => setState(() {}),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              ?_marginWarning(_buyPrice.text, _sellPrice.text),
              const SizedBox(height: AppShape.cardGap),
              // Shown, not editable: stock moves through sales and Add stock,
              // both events, never by typing a new total here.
              Text(
                'Current stock: ${formatQty(widget.product.stock)} '
                '${widget.product.unit}',
                key: const Key('edit-current-stock'),
                style: AppText.cardTitle,
              ),
              const SizedBox(height: 2),
              Text(
                'Sales take it down. Use Add stock or Reduce stock to '
                'change it.',
                style: AppText.caption,
              ),
              const SizedBox(height: AppShape.cardGap),
              _label('Alert me when stock falls to'),
              FilledInput(
                hint: '${Product.defaultLowStockAlert}',
                controller: _threshold,
                digitsOnly: true,
                onChanged: (_) => setState(() {}),
                textInputAction: TextInputAction.done,
              ),
              const SizedBox(height: 6),
              Text(
                'Marked LOW on Products and Home once stock is at or below '
                'this number.',
                style: AppText.caption,
              ),
              const SizedBox(height: 22),
              ?_notSaved(_showMissing, _problem),
              PrimaryButton(
                label: 'Save Changes',
                busy: _saving,
                onPressed: _submit,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// "Add stock" sheet: one whole number, 1 or more, added to the product's
/// stock as a restock. The new total comes back from the store, so the
/// confirmation states what was actually saved.
class _AddStockSheet extends StatefulWidget {
  const _AddStockSheet({required this.product, required this.onSave});

  final Product product;
  final Future<void> Function(int quantity) onSave;

  @override
  State<_AddStockSheet> createState() => _AddStockSheetState();
}

class _AddStockSheetState extends State<_AddStockSheet> {
  final _quantity = TextEditingController();
  bool _saving = false;

  @override
  void dispose() {
    _quantity.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    // A second tap while the first save is in flight would add the stock
    // twice, so it is ignored rather than queued.
    if (_saving) return;
    // Digits only, checked here rather than filtered as typed: a filter drops
    // the point from "1.5" and would book 15.
    final typed = _quantity.text.trim();
    final quantity = RegExp(r'^\d+$').hasMatch(typed)
        ? int.tryParse(typed)
        : null;
    if (quantity == null || quantity < 1) {
      showAppToast(context, '⚠ Enter a whole number, 1 or more');
      return;
    }
    setState(() => _saving = true);
    final navigator = Navigator.of(context);
    try {
      await widget.onSave(quantity);
    } catch (_) {
      // Keep the sheet open with the number still typed, and free the button.
      if (mounted) {
        setState(() => _saving = false);
        showAppToast(context, '⚠ Could not add stock — please try again');
      }
      return;
    }
    navigator.pop();
  }

  @override
  Widget build(BuildContext context) {
    final product = widget.product;
    return DiscardGuard(
      isDirty: () => _quantity.text.trim().isNotEmpty,
      busy: () => _saving,
      child: Padding(
        padding: EdgeInsets.only(
          left: 20,
          right: 20,
          top: 18,
          bottom: MediaQuery.of(context).viewInsets.bottom + 20,
        ),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Add stock', style: AppText.screenTitle),
              const SizedBox(height: AppShape.gapLg),
              Text(product.name, style: AppText.cardTitle),
              const SizedBox(height: 2),
              Text(
                'Current stock: ${formatQty(product.stock)} ${product.unit}',
                style: AppText.cardMeta,
              ),
              const SizedBox(height: AppShape.cardGap),
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Text(
                  'How many are you adding?',
                  style: AppText.fieldLabel,
                ),
              ),
              FilledInput(
                hint: '12',
                controller: _quantity,
                keyboardType: TextInputType.number,
                textInputAction: TextInputAction.done,
              ),
              const SizedBox(height: 22),
              PrimaryButton(label: 'Save', busy: _saving, onPressed: _submit),
            ],
          ),
        ),
      ),
    );
  }
}
