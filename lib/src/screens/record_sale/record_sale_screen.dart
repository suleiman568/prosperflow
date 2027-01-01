import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../credits/credits_screen.dart';
import '../credits/payment_sheet.dart';
import '../receipt/receipt_screen.dart';
import '../../data/app_scope.dart';
import '../../data/customers.dart';
import '../../data/models.dart';
import '../../sync/sync_engine.dart';
import '../../theme/tokens.dart';
import '../../utils/naira.dart';
import '../../utils/motion.dart';
import '../../utils/plural.dart';
import '../../utils/qty.dart';
import '../../widgets/balance_owed.dart';
import '../../widgets/large_qty_dialog.dart';
import '../../widgets/money_text.dart';
import '../../widgets/app_tab_bar.dart';
import '../../widgets/header_back_button.dart';
import '../../utils/haptics.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/customer_fields.dart';
import '../../widgets/filled_input.dart';
import '../../widgets/pressable.dart';
import '../../widgets/paid_by.dart';
import '../../widgets/primary_button.dart';
import '../../widgets/screen_title.dart';
import '../../widgets/sync_widgets.dart';
import 'payment_question.dart';

/// Screen 3 — Record Sale.
///
/// Product picker showing live stock count; typed qty, with quick
/// ½ 1 2 3 buttons, that accepts halves (0.5 bottle) up to the stock on hand
/// + unit price; green-gradient Total card that recomputes live; 2×2 payment
/// pills; credit asks for the customer, their number and what they pay now;
/// Walk-in/Delivery toggle (location field only for Delivery). Saving writes
/// the sale to the local store: stock decrements and, for credit sales, a
/// credit record opens.
class RecordSaleScreen extends StatefulWidget {
  const RecordSaleScreen({super.key});

  static const route = '/record-sale';

  @override
  State<RecordSaleScreen> createState() => _RecordSaleScreenState();
}

class _RecordSaleScreenState extends State<RecordSaleScreen> {
  /// The product being sold, as last seen. It stays put when a sync adds,
  /// renames or deletes products, so the form never turns to another one.
  Product? _product;
  bool _productDeleted = false;

  /// What the qty field holds; null while it's empty or not a number.
  double? _qty = 1;
  final _qtyController = TextEditingController(text: '1');

  /// Sale-time price override (custom price / discount); null = normal
  /// sell price. Reset when the product changes.
  int? _customPrice;

  PaymentMethod _method = PaymentMethod.cash;
  Fulfilment _fulfilment = Fulfilment.walkIn;
  bool _saving = false;

  /// Everything on credit, kept up to date, so that asking about a payment
  /// never makes a sale wait.
  List<Credit> _credits = const [];
  StreamSubscription<List<Credit>>? _creditsSub;

  /// The debts already said not to be what this sale is about.
  final _newSaleFor = <String>{};

  final _customerController = TextEditingController();
  final _customerPhoneController = TextEditingController();
  final _paidNowController = TextEditingController();
  PaymentMethod _paidNowMethod = PaymentMethod.cash;
  final _locationController = TextEditingController();

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _creditsSub ??= AppScope.of(context).watchCredits().listen(
      (credits) => _credits = credits,
      // The last list stands. Not being able to ask must not stop a sale.
      onError: (_) {},
    );
  }

  @override
  void dispose() {
    unawaited(_creditsSub?.cancel());
    _customerController.dispose();
    _customerPhoneController.dispose();
    _paidNowController.dispose();
    _locationController.dispose();
    _qtyController.dispose();
    super.dispose();
  }

  /// Sets the quantity from a quick button or a product change, keeping the
  /// typed field in step.
  void _setQty(double qty) {
    _qty = roundQty(qty);
    _qtyController.text = formatQty(_qty!);
  }

  /// Paid at the till on a credit sale; 0 for any other method.
  int get _paidNow => _method == PaymentMethod.credit
      ? parseAmount(_paidNowController.text) ?? 0
      : 0;

  void _pickProduct(List<Product> products) {
    showModalBottomSheet<void>(
      context: context,
      // Scroll-controlled so the sheet can grow past half the screen and its
      // list scrolls; without it a long product list was cut off at the
      // bottom with no way to reach the rest.
      isScrollControlled: true,
      backgroundColor: AppColors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (sheetContext) => _ProductPickerSheet(
        products: products,
        selectedId: _productDeleted ? null : _product?.id,
        onPick: (product) {
          setState(() {
            _product = product;
            _customPrice = null; // price override is per product
            final qty = _qty;
            if (qty != null && product.stock > 0 && qty > product.stock) {
              _setQty(product.stock);
            }
          });
          Navigator.of(sheetContext).pop();
        },
      ),
    );
  }

  Future<void> _adjustPrice(Product product) async {
    final result = await showModalBottomSheet<int>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppColors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (_) => _AdjustPriceSheet(
        listPrice: product.sellPrice,
        buyPrice: product.buyPrice,
        currentPrice: _customPrice ?? product.sellPrice,
      ),
    );
    if (result == null) return; // dismissed, keep as-is
    setState(() {
      _customPrice = result == product.sellPrice ? null : result;
    });
  }

  bool _refuseDeleted(Product product) {
    if (!_productDeleted) return false;
    showAppToast(
      context,
      '⚠ ${product.name} was deleted. Choose another product',
    );
    return true;
  }

  /// Who owes and could be the customer typed.
  List<CustomerAccount> get _owing => owingCustomers(
    groupCustomers(_credits),
    name: _customerController.text,
    phone: _method == PaymentMethod.credit ? _customerPhoneController.text : '',
  );

  /// Whether to go on with the sale: false when it turned out to be a payment,
  /// or the question was closed without an answer.
  Future<bool> _isNewSale() async {
    final asked = _owing;
    if (asked.isEmpty) return true;
    // Answered already, before something else was put right on the form.
    final who = {for (final c in asked) c.credits.first.saleId};
    if (_newSaleFor.containsAll(who)) return true;

    // With the keyboard up, "No" would be out of sight on a small phone.
    FocusScope.of(context).unfocus();
    final onCredit = _method == PaymentMethod.credit;
    final answer = await askIfPayment(context, asked, onCredit: onCredit);
    if (answer == PaymentAnswer.newSale) {
      _newSaleFor.addAll(who);
      return true;
    }
    if (answer == null || !mounted) return false;
    final navigator = Navigator.of(context);
    // Again: another phone's payment may have arrived meanwhile.
    final owing = _owing;
    if (owing.isEmpty) {
      showAppToast(context, '${asked.first.name} owes nothing now');
      return false;
    }
    if (owing.length > 1) {
      // Only whoever is at the counter can tell which one it is.
      unawaited(navigator.pushReplacementNamed(CreditsScreen.route));
      return false;
    }
    final paid = await showRecordPayment(
      context,
      customer: owing.single.name,
      debts: owing.single.debts,
      amount: _paidNow,
      method: !onCredit
          ? _method
          : _paidNow > 0
          ? _paidNowMethod
          : PaymentMethod.cash,
      note: 'No sale was saved',
    );
    // Done: leaving the sale on screen would invite saving it as well.
    if (paid && mounted) navigator.pop();
    return false;
  }

  Future<void> _submit(Product product) async {
    if (_saving) return;
    if (_refuseDeleted(product)) return;
    if (_method == PaymentMethod.credit &&
        _customerController.text.trim().isEmpty) {
      showAppToast(context, '⚠ Customer name is required for credit sales');
      return;
    }
    final phoneError = _method == PaymentMethod.credit
        ? phoneProblem(_customerPhoneController.text)
        : null;
    if (phoneError != null) {
      showAppToast(context, '⚠ $phoneError');
      return;
    }
    // Before anything about the goods: for a payment they don't matter.
    if (!await _isNewSale() || !mounted) return;
    if (_refuseDeleted(product)) return;
    if (product.stock <= 0) {
      showAppToast(context, '⚠ ${product.name} is out of stock');
      return;
    }
    final qty = _qty;
    if (qty == null) {
      showAppToast(context, '⚠ Enter a quantity, like 1 or 0.5');
      return;
    }
    if (qty > product.stock) {
      showAppToast(
        context,
        '⚠ Only ${formatQty(product.stock)} ${product.name} in stock',
      );
      return;
    }

    final price = _customPrice ?? product.sellPrice;
    final paidNow = _paidNow;
    final paidNowError = paidNowProblem(paidNow, (qty * price).round());
    if (paidNowError != null) {
      showAppToast(context, '⚠ $paidNowError');
      return;
    }

    final meant = await confirmLargeQty(
      context,
      qty: qty,
      productName: product.name,
      total: (qty * price).round(),
      confirmLabel: 'Yes, sell',
    );
    if (!meant || !mounted) return;

    // Warn-but-allow: selling below cost needs an explicit confirmation.
    if (price < product.buyPrice) {
      final loss = ((product.buyPrice - price) * qty).round();
      final proceed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          backgroundColor: AppColors.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppShape.cardRadius),
          ),
          title: Text('Sell below cost?', style: AppText.screenTitle),
          content: Text(
            'At ${formatNaira(price)} this sale loses ${formatNaira(loss)} '
            '(cost is ${formatNaira(product.buyPrice)}/unit).',
            style: AppText.dialogBody,
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(
                'Cancel',
                style: AppText.style(
                  FontWeight.w700,
                  13,
                  AppColors.textSecondary,
                ),
              ),
            ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text(
                'Sell anyway',
                style: AppText.style(FontWeight.w700, 13, AppColors.negative),
              ),
            ),
          ],
        ),
      );
      if (proceed != true || !mounted) return;
    }

    // Again: the deletion may have arrived while a question was open.
    if (_refuseDeleted(product)) return;
    setState(() => _saving = true);
    final navigator = Navigator.of(context);
    final customer = _customerController.text.trim();
    final phone = _customerPhoneController.text.trim();
    final location = _locationController.text.trim();
    final String receiptId;
    try {
      receiptId = await AppScope.of(context).recordSale(
        productId: product.id,
        qty: qty,
        method: _method,
        fulfilment: _fulfilment,
        // The price on screen and in the questions above. A new price may sync
        // in while one is open.
        unitPrice: price,
        paidNow: paidNow,
        paidNowMethod: _paidNowMethod,
        customerName: customer.isEmpty ? null : customer,
        customerPhone: phone.isEmpty ? null : phone,
        location: _fulfilment == Fulfilment.delivery && location.isNotEmpty
            ? location
            : null,
      );
    } on NotEnoughStock catch (e) {
      // Another phone sold some while a question was open.
      if (mounted) {
        setState(() => _saving = false);
        AppHaptics.warning();
        showAppToast(
          context,
          '⚠ Only ${formatQty(e.available)} ${product.name} in stock',
        );
      }
      return;
    } catch (_) {
      // A failed save must release the button so the trader can retry.
      if (mounted) {
        setState(() => _saving = false);
        AppHaptics.warning();
        showAppToast(context, "⚠ Couldn't save the sale. Please try again.");
      }
      return;
    }
    if (!mounted) return;
    AppHaptics.success();
    final saved = AppScope.syncOf(context).state.online
        ? '✅ Sale saved. Backing up now'
        : '✅ Saved on phone! Will back up when online';
    // Straight to the receipt, in place of this form: the customer is
    // usually still standing there, and Back/Done returns to where the trader
    // came from rather than to a filled-in form. The confirmation rides along
    // on the receipt screen, where a toast would cover the Share button.
    navigator.pushReplacement(
      ReceiptScreen.routeFor(receiptId: receiptId, savedNote: saved),
    );
  }

  @override
  Widget build(BuildContext context) {
    final store = AppScope.of(context);
    final sync = AppScope.syncOf(context);
    return Scaffold(
      backgroundColor: AppColors.appBg,
      body: SafeArea(
        child: Column(
          children: [
            _Header(),
            StreamBuilder<SyncState>(
              stream: sync.watchState(),
              builder: (_, snapshot) =>
                  OfflinePill(state: snapshot.data ?? sync.state),
            ),
            Expanded(
              child: StreamBuilder<List<Product>>(
                stream: store.watchProducts(),
                builder: (context, snapshot) {
                  final products = snapshot.data;
                  if (products == null) {
                    return const Center(child: CircularProgressIndicator());
                  }
                  if (products.isEmpty) {
                    _productDeleted = true;
                    // A brand-new install has no products yet — never show
                    // a spinner that can't resolve; point at the fix.
                    return const _NoProductsState();
                  }
                  final chosen = _product ?? products.first;
                  final current = products
                      .where((p) => p.id == chosen.id)
                      .firstOrNull;
                  _productDeleted = current == null;
                  final product = _product = current ?? chosen;
                  return _buildForm(products, product, _qty);
                },
              ),
            ),
          ],
        ),
      ),
      bottomNavigationBar: const AppTabBar(),
    );
  }

  Widget _buildForm(List<Product> products, Product product, double? qty) {
    final price = _customPrice ?? product.sellPrice;
    final discounted = price != product.sellPrice;
    final belowCost = price < product.buyPrice;
    final total = qty == null ? 0 : (qty * price).round();
    final overStock = qty != null && qty > product.stock;
    return ListView(
      padding: AppShape.screenBody,
      children: [
        const _FieldLabel('PRODUCT — TAP TO CHANGE'),
        Pressable(
          onTap: () => _pickProduct(products),
          semanticLabel: 'Change product, currently ${product.name}',
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            decoration: BoxDecoration(
              color: AppColors.inputBg,
              borderRadius: BorderRadius.circular(AppShape.controlRadius),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(
                  child: Text(
                    // Wraps: the size is at the end of the name.
                    product.name,
                    style: AppText.style(
                      FontWeight.w700,
                      14,
                      AppColors.textPrimary,
                    ),
                  ),
                ),
                Row(
                  children: [
                    Text(
                      _productDeleted
                          ? 'Deleted'
                          : '${formatQty(product.stock)} in stock',
                      style: AppText.style(
                        FontWeight.w600,
                        12,
                        _productDeleted
                            ? AppColors.negative
                            : AppColors.positive,
                      ),
                    ),
                    const Icon(
                      Icons.arrow_drop_down,
                      size: 18,
                      color: AppColors.textSecondary,
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: AppShape.cardGap),
        Row(
          // The two boxes stay level when only one label wraps.
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const _FieldLabel('QTY — TAP TO TYPE'),
                  // Its own node, so a screen reader names the field rather
                  // than reading the QTY and PRICE labels.
                  Semantics(
                    container: true,
                    label: 'Quantity',
                    child: TextField(
                      controller: _qtyController,
                      textAlign: TextAlign.center,
                      keyboardType: const TextInputType.numberWithOptions(
                        decimal: true,
                      ),
                      inputFormatters: [
                        FilteringTextInputFormatter.allow(
                          RegExp(r'^\d{0,6}([.,]\d{0,2})?'),
                        ),
                      ],
                      // What's typed replaces the old number. Without this,
                      // typing 0.5 after the 1 already there sells 10.5.
                      onTap: _qtyController.selectAll,
                      onChanged: (text) =>
                          setState(() => _qty = parseQty(text)),
                      style: AppText.style(
                        FontWeight.w700,
                        16,
                        overStock ? AppColors.negative : AppColors.textPrimary,
                      ),
                      cursorColor: AppColors.textPrimary,
                      decoration: InputDecoration(
                        // No hint: a grey 0.5 in an empty box was taken for
                        // a typed one.
                        filled: true,
                        fillColor: AppColors.inputBg,
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 14,
                        ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(
                            AppShape.controlRadius,
                          ),
                          borderSide: BorderSide.none,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: AppShape.gridGap),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const _FieldLabel('PRICE/UNIT — TAP TO ADJUST'),
                  Pressable(
                    onTap: () => _adjustPrice(product),
                    semanticLabel: 'Adjust price',
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 14,
                      ),
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: AppColors.inputBg,
                        borderRadius: BorderRadius.circular(
                          AppShape.controlRadius,
                        ),
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Flexible(
                            child: Text(
                              formatNaira(price),
                              overflow: TextOverflow.ellipsis,
                              style: AppText.style(
                                FontWeight.w700,
                                16,
                                AppColors.textPrimary,
                              ),
                            ),
                          ),
                          if (discounted) ...[
                            const SizedBox(width: 6),
                            Flexible(
                              child: Text(
                                formatNaira(product.sellPrice),
                                overflow: TextOverflow.ellipsis,
                                style: AppText.cardMeta.copyWith(
                                  decoration: TextDecoration.lineThrough,
                                ),
                              ),
                            ),
                          ] else ...[
                            const SizedBox(width: 5),
                            const Icon(
                              Icons.edit_rounded,
                              size: 13,
                              color: AppColors.textSecondary,
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: AppShape.gapSm),
        Row(
          children: [
            for (final (index, (label, amount)) in _quickQtys.indexed) ...[
              if (index > 0) const SizedBox(width: AppShape.gapSm),
              Expanded(
                child: _QuickQtyButton(
                  label: label,
                  amount: amount,
                  selected: qty == amount,
                  onTap: amount <= product.stock
                      ? () {
                          AppHaptics.selection();
                          FocusScope.of(context).unfocus();
                          setState(() => _setQty(amount));
                        }
                      : null,
                ),
              ),
            ],
          ],
        ),
        if (qty == null) ...[
          const SizedBox(height: AppShape.gapSm),
          Text(
            '⚠ Type how many, like 1 or 0.5',
            style: AppText.style(FontWeight.w700, 12, AppColors.negative),
          ),
        ],
        if (overStock) ...[
          const SizedBox(height: AppShape.gapSm),
          Text(
            '⚠ Only ${formatQty(product.stock)} in stock',
            style: AppText.style(FontWeight.w700, 12, AppColors.negative),
          ),
        ],
        if (belowCost) ...[
          const SizedBox(height: AppShape.gapSm),
          Text(
            '⚠ Below cost — this sale loses '
            '${formatNaira(((product.buyPrice - price) * (qty ?? 0)).round())}',
            style: AppText.style(FontWeight.w700, 12, AppColors.negative),
          ),
        ],
        const SizedBox(height: AppShape.cardGap),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 18),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(AppShape.cardRadius),
            color: AppColors.positive,
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              // Expanded bounds the column's width so a huge total scales
              // down inside MoneyText instead of overflowing the row.
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'TOTAL',
                      style: AppText.style(
                        FontWeight.w700,
                        11,
                        Colors.white.withValues(alpha: 0.9),
                      ),
                    ),
                    const SizedBox(height: AppShape.gapXs),
                    MoneyText(total, style: AppText.moneyHero),
                  ],
                ),
              ),
              const Icon(
                Icons.account_balance_wallet_rounded,
                size: 32,
                color: Colors.white,
              ),
            ],
          ),
        ),
        const SizedBox(height: AppShape.cardGap),
        const _FieldLabel('PAYMENT METHOD'),
        GridView.count(
          crossAxisCount: 2,
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          mainAxisSpacing: 10,
          crossAxisSpacing: 10,
          childAspectRatio: 170 / 44,
          children: [
            for (final method in PaymentMethod.values)
              _PaymentPill(
                method: method,
                selected: _method == method,
                onTap: () => setState(() => _method = method),
              ),
          ],
        ),
        if (_method == PaymentMethod.credit) ...[
          const SizedBox(height: AppShape.cardGap),
          CustomerFields(
            name: _customerController,
            phone: _customerPhoneController,
          ),
          const SizedBox(height: AppShape.cardGap),
          const _FieldLabel('PAID NOW (₦), IF ANY'),
          FilledInput(
            key: const Key('paid-now'),
            hint: '0',
            controller: _paidNowController,
            groupThousands: true,
            textInputAction: TextInputAction.done,
            onChanged: (_) => setState(() {}),
          ),
          if (_paidNow > 0) ...[
            const SizedBox(height: AppShape.gapSm),
            PaidBy(
              method: _paidNowMethod,
              onChanged: (method) => setState(() => _paidNowMethod = method),
            ),
          ],
          const SizedBox(height: AppShape.gapSm),
          BalanceOwed(paidNow: _paidNow, total: total),
        ],
        const SizedBox(height: AppShape.cardGap),
        Row(
          children: [
            Expanded(
              child: _FulfilmentPill(
                icon: Icons.directions_walk_rounded,
                label: 'Walk-in',
                selected: _fulfilment == Fulfilment.walkIn,
                onTap: () => setState(() => _fulfilment = Fulfilment.walkIn),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _FulfilmentPill(
                icon: Icons.directions_car_rounded,
                label: 'Delivery',
                selected: _fulfilment == Fulfilment.delivery,
                onTap: () => setState(() => _fulfilment = Fulfilment.delivery),
              ),
            ),
          ],
        ),
        // A credit sale asks for it further up, with the rest of the credit.
        if (_method != PaymentMethod.credit) ...[
          const SizedBox(height: AppShape.cardGap),
          const _FieldLabel('CUSTOMER NAME'),
          FilledInput(
            hint: 'Chioma Ojo',
            controller: _customerController,
            textInputAction: TextInputAction.next,
          ),
        ],
        if (_fulfilment == Fulfilment.delivery) ...[
          const SizedBox(height: AppShape.cardGap),
          const _FieldLabel('DELIVERY LOCATION'),
          FilledInput(
            hint: 'Lekki Phase 1',
            controller: _locationController,
            textInputAction: TextInputAction.done,
          ),
        ],
        const SizedBox(height: 22),
        PrimaryButton(
          label: 'Record Sale',
          busy: _saving,
          onPressed: () => _submit(product),
        ),
      ],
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
            child: ScreenTitle('Record Sale', overflow: TextOverflow.ellipsis),
          ),
        ],
      ),
    );
  }
}

class _FieldLabel extends StatelessWidget {
  const _FieldLabel(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Text(text, style: AppText.fieldLabel),
    );
  }
}

/// The quantities sold most often, one tap each.
const _quickQtys = [('½', 0.5), ('1', 1.0), ('2', 2.0), ('3', 3.0)];

class _QuickQtyButton extends StatelessWidget {
  const _QuickQtyButton({
    required this.label,
    required this.amount,
    required this.selected,
    this.onTap,
  });

  final String label;
  final double amount;
  final bool selected;

  /// Null when there isn't enough stock.
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      selected: selected,
      child: Pressable(
        onTap: onTap,
        semanticLabel: 'Set quantity to ${formatQty(amount)}',
        child: Container(
          constraints: const BoxConstraints(minHeight: 44),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: selected ? AppColors.textPrimary : AppColors.inputBg,
            borderRadius: BorderRadius.circular(AppShape.controlRadius),
          ),
          child: Text(
            label,
            style: AppText.style(
              FontWeight.w700,
              16,
              selected
                  ? AppColors.appBg
                  : onTap == null
                  ? AppColors.placeholder
                  : AppColors.textPrimary,
            ),
          ),
        ),
      ),
    );
  }
}

class _PaymentPill extends StatelessWidget {
  const _PaymentPill({
    required this.method,
    required this.selected,
    required this.onTap,
  });

  final PaymentMethod method;
  final bool selected;
  final VoidCallback onTap;

  static const _specs = {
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
      AppColors.creditBorder,
    ),
  };

  @override
  Widget build(BuildContext context) {
    final (icon, label, color, tint) = _specs[method]!;
    return GestureDetector(
      onTap: onTap,
      child: Container(
        height: 44,
        decoration: BoxDecoration(
          color: selected ? color : AppColors.surface,
          borderRadius: BorderRadius.circular(100),
          border: Border.all(color: selected ? color : tint, width: 2),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 16, color: selected ? Colors.white : color),
            const SizedBox(width: 6),
            Text(
              label,
              style: AppText.style(
                selected ? FontWeight.w700 : FontWeight.w600,
                13,
                selected ? Colors.white : color,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _FulfilmentPill extends StatelessWidget {
  const _FulfilmentPill({
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        height: 40,
        decoration: BoxDecoration(
          color: selected ? AppColors.textPrimary : AppColors.inputBg,
          borderRadius: BorderRadius.circular(100),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              icon,
              size: 16,
              color: selected ? AppColors.appBg : AppColors.textSecondary,
            ),
            const SizedBox(width: 6),
            Text(
              label,
              style: AppText.style(
                FontWeight.w700,
                13,
                selected ? AppColors.appBg : AppColors.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Bottom sheet for a sale-time price override: type a custom price, or a
/// discount as % or amount off the normal price — all three drive the same
/// final price, previewed live. Warns (without blocking) below cost.
class _AdjustPriceSheet extends StatefulWidget {
  const _AdjustPriceSheet({
    required this.listPrice,
    required this.buyPrice,
    required this.currentPrice,
  });

  final int listPrice;
  final int buyPrice;
  final int currentPrice;

  @override
  State<_AdjustPriceSheet> createState() => _AdjustPriceSheetState();
}

class _AdjustPriceSheetState extends State<_AdjustPriceSheet> {
  late final TextEditingController _price;
  final _percent = TextEditingController();
  final _amount = TextEditingController();
  late int _final = widget.currentPrice;

  @override
  void initState() {
    super.initState();
    _price = TextEditingController(text: groupDigits('${widget.currentPrice}'));
  }

  @override
  void dispose() {
    _price.dispose();
    _percent.dispose();
    _amount.dispose();
    super.dispose();
  }

  void _fromPrice(String text) {
    final value = parseAmount(text);
    if (value == null || value < 0) return;
    setState(() {
      _final = value;
      _percent.clear();
      _amount.clear();
    });
  }

  void _fromPercent(String text) {
    final pct = int.tryParse(text.trim());
    if (pct == null || pct < 0 || pct > 100) return;
    setState(() {
      _final = widget.listPrice - (widget.listPrice * pct / 100).round();
      // Grouped explicitly: formatters don't run on programmatic writes.
      _price.text = groupDigits('$_final');
      _amount.clear();
    });
  }

  void _fromAmount(String text) {
    final off = parseAmount(text);
    if (off == null || off < 0 || off > widget.listPrice) return;
    setState(() {
      _final = widget.listPrice - off;
      _price.text = groupDigits('$_final');
      _percent.clear();
    });
  }

  @override
  Widget build(BuildContext context) {
    final discounted = _final != widget.listPrice;
    final belowCost = _final < widget.buyPrice;
    final pctOff = widget.listPrice == 0
        ? 0
        : (100 * (widget.listPrice - _final) / widget.listPrice).round();

    Widget label(String text) => Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Text(text, style: AppText.fieldLabel),
    );

    return Padding(
      padding: EdgeInsets.only(
        left: 20,
        right: 20,
        top: 18,
        bottom: MediaQuery.of(context).viewInsets.bottom + 20,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Adjust price', style: AppText.screenTitle),
          const SizedBox(height: AppShape.gapXs),
          Text(
            'Normal price ${formatNaira(widget.listPrice)}',
            style: AppText.cardMeta,
          ),
          const SizedBox(height: AppShape.gapLg),
          label('CUSTOM PRICE (₦)'),
          FilledInput(
            hint: groupDigits('${widget.listPrice}'),
            controller: _price,
            groupThousands: true,
            onChanged: _fromPrice,
          ),
          const SizedBox(height: AppShape.cardGap),
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    label('DISCOUNT (%)'),
                    FilledInput(
                      hint: '5',
                      controller: _percent,
                      digitsOnly: true,
                      onChanged: _fromPercent,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: AppShape.gridGap),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    label('DISCOUNT (₦)'),
                    FilledInput(
                      hint: '500',
                      controller: _amount,
                      groupThousands: true,
                      onChanged: _fromAmount,
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Text(
            discounted
                ? 'Final price: ${formatNaira(_final)} ($pctOff% off)'
                : 'Final price: ${formatNaira(_final)} (normal price)',
            style: AppText.listTitle,
          ),
          if (belowCost) ...[
            const SizedBox(height: 6),
            Text(
              '⚠ Below cost (${formatNaira(widget.buyPrice)}) — '
              'you will make a loss',
              style: AppText.style(FontWeight.w700, 12, AppColors.negative),
            ),
          ],
          const SizedBox(height: 18),
          PrimaryButton(
            label: 'Apply price',
            onPressed: () => Navigator.of(context).pop(_final),
          ),
          if (widget.currentPrice != widget.listPrice) ...[
            const SizedBox(height: AppShape.gapSm),
            Center(
              child: TextButton(
                onPressed: () => Navigator.of(context).pop(widget.listPrice),
                child: Text(
                  'Reset to normal price',
                  style: AppText.style(
                    FontWeight.w700,
                    13,
                    AppColors.textSecondary,
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// First-run state: recording a sale needs at least one product.
/// Product chooser for Record Sale: a scrollable list capped at 85% of the
/// screen, with a search box once the catalogue is long enough to need one.
class _ProductPickerSheet extends StatefulWidget {
  const _ProductPickerSheet({
    required this.products,
    required this.selectedId,
    required this.onPick,
  });

  final List<Product> products;
  final String? selectedId;
  final ValueChanged<Product> onPick;

  /// Below this many products the whole list fits comfortably, so the search
  /// box would only be clutter.
  static const searchThreshold = 8;

  @override
  State<_ProductPickerSheet> createState() => _ProductPickerSheetState();
}

class _ProductPickerSheetState extends State<_ProductPickerSheet> {
  final _scroll = ScrollController();
  String _query = '';

  /// True while products sit below the visible part of the list. Drives the
  /// "More products" hint so a trader can see the list continues instead of
  /// assuming the last visible row is the last product.
  bool _moreBelow = false;

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  bool _onScrollMetrics(ScrollMetrics m) {
    final more = m.extentAfter > 1;
    if (more != _moreBelow) setState(() => _moreBelow = more);
    return false;
  }

  void _scrollDownAPage() {
    if (!_scroll.hasClients) return;
    final pos = _scroll.position;
    final target = (pos.pixels + pos.viewportDimension * 0.8).clamp(
      0.0,
      pos.maxScrollExtent,
    );
    final duration = reducedMotion(context, const Duration(milliseconds: 250));
    if (duration == Duration.zero) {
      _scroll.jumpTo(target);
    } else {
      _scroll.animateTo(target, duration: duration, curve: Curves.easeOut);
    }
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final q = _query.trim().toLowerCase();
    final visible = q.isEmpty
        ? widget.products
        : widget.products
              .where((p) => p.name.toLowerCase().contains(q))
              .toList();
    final total = widget.products.length;
    final showSearch = total > _ProductPickerSheet.searchThreshold;
    final countLabel = q.isEmpty
        ? countNoun(total, 'product')
        : '${visible.length} of $total';

    return Padding(
      // Lift the sheet above the keyboard while searching.
      padding: EdgeInsets.only(bottom: media.viewInsets.bottom),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: media.size.height * 0.85),
        child: SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 18, 20, 8),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  children: [
                    Expanded(
                      child: Text('Choose product', style: AppText.screenTitle),
                    ),
                    Text(countLabel, style: AppText.cardMeta),
                  ],
                ),
              ),
              if (showSearch)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                  child: FilledInput(
                    hint: 'Search products',
                    textInputAction: TextInputAction.search,
                    onChanged: (v) {
                      setState(() => _query = v);
                      if (_scroll.hasClients) _scroll.jumpTo(0);
                    },
                  ),
                ),
              Flexible(
                child: visible.isEmpty
                    ? Padding(
                        padding: const EdgeInsets.all(20),
                        child: Text(
                          'No product matches "${_query.trim()}"',
                          style: AppText.style(
                            FontWeight.w500,
                            14,
                            AppColors.textSecondary,
                          ),
                        ),
                      )
                    : Stack(
                        children: [
                          NotificationListener<ScrollMetricsNotification>(
                            onNotification: (n) => _onScrollMetrics(n.metrics),
                            child: NotificationListener<ScrollNotification>(
                              onNotification: (n) =>
                                  _onScrollMetrics(n.metrics),
                              // Always-visible thumb: on Android the default
                              // scrollbar only appears mid-scroll, so a list
                              // that has not been touched looks complete.
                              child: Scrollbar(
                                controller: _scroll,
                                thumbVisibility: true,
                                child: ListView.builder(
                                  controller: _scroll,
                                  shrinkWrap: true,
                                  itemCount: visible.length,
                                  itemBuilder: (_, i) =>
                                      _productTile(visible[i]),
                                ),
                              ),
                            ),
                          ),
                          if (_moreBelow)
                            Positioned(
                              left: 0,
                              right: 0,
                              bottom: 0,
                              child: _MoreBelowHint(onTap: _scrollDownAPage),
                            ),
                        ],
                      ),
              ),
              const SizedBox(height: AppShape.gapSm),
            ],
          ),
        ),
      ),
    );
  }

  Widget _productTile(Product product) {
    return ListTile(
      onTap: () => widget.onPick(product),
      title: Text(
        product.name,
        style: AppText.style(FontWeight.w700, 14, AppColors.textPrimary),
      ),
      // Unit included so same-named products sold in different sizes
      // ("sahala" by jarka vs bottles) can be told apart. Kept under the
      // name rather than trailing: units are free text, and a long one
      // would squeeze the name on a narrow phone.
      subtitle: Text(
        '${formatQty(product.stock)} ${product.unit} in stock',
        style: AppText.style(FontWeight.w600, 12, AppColors.positive),
      ),
      selected: product.id == widget.selectedId,
      selectedTileColor: AppColors.positiveTint,
    );
  }
}

/// Fade plus "More products" chip pinned to the bottom of the picker list
/// while rows remain below the fold. Tapping it scrolls down a page.
class _MoreBelowHint extends StatelessWidget {
  const _MoreBelowHint({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [AppColors.surface.withValues(alpha: 0), AppColors.surface],
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.only(top: 28, bottom: 6),
        child: Center(
          child: Semantics(
            button: true,
            label: 'More products below',
            excludeSemantics: true,
            child: Material(
              color: AppColors.inputBg,
              shape: const StadiumBorder(),
              child: InkWell(
                customBorder: const StadiumBorder(),
                onTap: onTap,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 6,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text('More products', style: AppText.cardMeta),
                      const SizedBox(width: 4),
                      const Icon(
                        Icons.keyboard_arrow_down,
                        size: 18,
                        color: AppColors.textSecondary,
                      ),
                    ],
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

class _NoProductsState extends StatelessWidget {
  const _NoProductsState();

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(AppShape.screenPadding),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(
              Icons.inventory_2_outlined,
              size: 44,
              color: AppColors.placeholder,
            ),
            const SizedBox(height: AppShape.gapMd),
            Text('Add a product first', style: AppText.emptyTitle),
            const SizedBox(height: 6),
            Text(
              'Your sales start from your products — add\n'
              'one and it will appear here to sell.',
              textAlign: TextAlign.center,
              style: AppText.style(
                FontWeight.w600,
                13,
                AppColors.textSecondary,
              ),
            ),
            const SizedBox(height: 18),
            SizedBox(
              width: 260,
              child: PrimaryButton(
                label: 'Go to Products',
                onPressed: () =>
                    Navigator.of(context).pushReplacementNamed('/products'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
