import 'package:flutter/material.dart';

import '../data/app_scope.dart';
import '../data/data_store.dart';
import '../data/models.dart';
import '../manager/manager_dialogs.dart';
import '../screens/receipt/receipt_screen.dart';
import '../theme/tokens.dart';
import '../utils/dates.dart';
import '../utils/haptics.dart';
import '../utils/naira.dart';
import '../utils/qty.dart';
import 'app_toast.dart';
import 'balance_owed.dart';
import 'choice_pill.dart';
import 'customer_fields.dart';
import 'deletable_card.dart';
import 'discard_dialog.dart';
import 'filled_input.dart';
import 'large_qty_dialog.dart';
import 'paid_by.dart';
import 'primary_button.dart';

/// View receipt, Edit and Delete for one recorded sale. Edit and Delete need
/// the manager PIN; the receipt is open to staff.
class SaleMenu extends StatelessWidget {
  const SaleMenu({super.key, required this.saleId});

  final String saleId;

  Future<Credit?> _credit(DataStore store) async =>
      (await store.watchCredits().first)
          .where((c) => c.saleIds.contains(saleId))
          .firstOrNull;

  void _viewReceipt(BuildContext context) =>
      Navigator.of(context).push(ReceiptScreen.routeFor(saleId: saleId));

  Future<void> _edit(BuildContext context) async {
    if (!await requireManager(context) || !context.mounted) return;
    final store = AppScope.of(context);
    final sale = await store.sale(saleId);
    final credit = await _credit(store);
    if (sale == null || !context.mounted) return;
    final saved = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      // enableDrag off so a drag-dismiss can't bypass the DiscardGuard.
      enableDrag: false,
      backgroundColor: AppColors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (_) =>
          _EditSaleSheet(sale: sale, customerPhone: credit?.customerPhone),
    );
    if (saved != true || !context.mounted) return;
    AppHaptics.success();
    showAppToast(context, '✅ Sale updated');
  }

  Future<void> _delete(BuildContext context) async {
    if (!await requireManager(context) || !context.mounted) return;
    final store = AppScope.of(context);
    // Held now: once the sale is gone, so is the row this menu sits on.
    final host = Navigator.of(context).context;
    final sale = await store.sale(saleId);
    final credit = await _credit(store);
    final onBasket =
        ((await store.receiptForSale(saleId))?.lines.length ?? 1) > 1;
    final paid = sale == null || sale.method != PaymentMethod.credit
        ? 0
        : (credit?.paidNow ?? sale.paidNow) + (credit?.paid ?? 0);
    if (sale == null || !context.mounted) return;
    final confirmed = await showDeleteConfirmDialog(
      context,
      title: onBasket ? 'Delete this product?' : 'Delete this sale?',
      message:
          '${sale.productName} × ${formatQty(sale.qty)}, '
          '${formatNaira(sale.total)}. The stock goes back, and '
          '${onBasket ? 'it leaves the sale, ' : 'the sale leaves '}'
          'your reports'
          '${sale.method == PaymentMethod.credit ? ' and credits' : ''}. '
          '${paid == 0
              ? ''
              : onBasket
              ? 'The ${formatNaira(paid)} already paid stays, for the rest of the sale. '
              : 'The ${formatNaira(paid)} already paid on it goes too. '}'
          'Stock history will show it was deleted.',
    );
    if (confirmed != true || !context.mounted) return;
    if (!await requireManager(context)) return;
    try {
      await store.deleteSale(saleId);
      AppHaptics.warning();
      if (host.mounted) {
        showAppToast(host, onBasket ? '✅ Product deleted' : '✅ Sale deleted');
      }
    } catch (_) {
      if (host.mounted) {
        showAppToast(host, "⚠ Couldn't delete the sale. Please try again.");
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopupMenuButton<String>(
      tooltip: 'Receipt, edit or delete',
      color: AppColors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppShape.controlRadius),
      ),
      onSelected: (value) => switch (value) {
        'receipt' => _viewReceipt(context),
        'edit' => _edit(context),
        _ => _delete(context),
      },
      itemBuilder: (_) => [
        PopupMenuItem(
          value: 'receipt',
          child: Text('View receipt', style: AppText.listTitle),
        ),
        PopupMenuItem(
          value: 'edit',
          child: Text('Edit sale', style: AppText.listTitle),
        ),
        PopupMenuItem(
          value: 'delete',
          child: Text(
            'Delete sale',
            style: AppText.style(FontWeight.w700, 13, AppColors.negative),
          ),
        ),
      ],
      child: const SizedBox(
        width: 44,
        height: 44,
        child: Icon(Icons.more_vert, size: 18, color: AppColors.placeholder),
      ),
    );
  }
}

class _EditSaleSheet extends StatefulWidget {
  const _EditSaleSheet({required this.sale, this.customerPhone});

  final Sale sale;
  final String? customerPhone;

  @override
  State<_EditSaleSheet> createState() => _EditSaleSheetState();
}

class _EditSaleSheetState extends State<_EditSaleSheet> {
  late final _qty = TextEditingController(text: formatQty(widget.sale.qty));
  late final _price = TextEditingController(
    text: groupDigits('${widget.sale.unitPrice}'),
  );
  late final _customer = TextEditingController(
    text: widget.sale.customerName ?? '',
  );
  late final _phone = TextEditingController(text: widget.customerPhone ?? '');
  late final _paidNow = TextEditingController(
    text: widget.sale.paidNow > 0 ? groupDigits('${widget.sale.paidNow}') : '',
  );
  late PaymentMethod _method = widget.sale.method;
  late PaymentMethod _paidNowMethod = widget.sale.paidNowMethod;
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _qty.dispose();
    _price.dispose();
    _customer.dispose();
    _phone.dispose();
    _paidNow.dispose();
    super.dispose();
  }

  bool get _isDirty =>
      parseQty(_qty.text) != widget.sale.qty ||
      parseAmount(_price.text) != widget.sale.unitPrice ||
      _method != widget.sale.method ||
      _customer.text.trim() != (widget.sale.customerName ?? '') ||
      _phone.text.trim() != (widget.customerPhone ?? '') ||
      (parseAmount(_paidNow.text) ?? 0) != widget.sale.paidNow ||
      _paidNowMethod != widget.sale.paidNowMethod;

  Future<void> _submit() async {
    if (_saving) return;
    final qty = parseQty(_qty.text);
    final price = parseAmount(_price.text);
    final customer = _customer.text.trim();
    if (qty == null) {
      setState(() => _error = 'Type the quantity, like 2 or 0.5');
      return;
    }
    if (price == null || price < 1) {
      setState(() => _error = 'Type the price');
      return;
    }
    if (_method == PaymentMethod.credit && customer.isEmpty) {
      setState(() => _error = "Type the customer's name for a credit sale");
      return;
    }
    final onCredit = _method == PaymentMethod.credit;
    final phoneError = onCredit ? phoneProblem(_phone.text) : null;
    if (phoneError != null) {
      setState(() => _error = phoneError);
      return;
    }
    final paidNow = onCredit ? parseAmount(_paidNow.text) ?? 0 : 0;
    final paidNowError = paidNowProblem(paidNow, (qty * price).round());
    if (paidNowError != null) {
      setState(() => _error = paidNowError);
      return;
    }
    final store = AppScope.of(context);
    final navigator = Navigator.of(context);
    if (!_isDirty) {
      navigator.pop(false);
      return;
    }
    if (qty != widget.sale.qty) {
      final meant = await confirmLargeQty(
        context,
        qty: qty,
        productName: widget.sale.productName,
        total: (qty * price).round(),
        confirmLabel: 'Yes, save',
      );
      if (!meant || !mounted) return;
    }
    // Asks again only if the sheet was left open past the auto-lock.
    if (!await requireManager(context) || !mounted || _saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await store.updateSale(
        saleId: widget.sale.id,
        qty: qty,
        unitPrice: price,
        method: _method,
        customerName: onCredit ? customer : null,
        // These three only when changed here, so a correction from another phone
        // that arrives while the sheet is open is kept. A sale only now put on
        // credit takes the number as shown: one saved from an earlier time on
        // credit may be another customer's.
        customerPhone:
            onCredit &&
                (widget.sale.method != PaymentMethod.credit ||
                    _phone.text.trim() != (widget.customerPhone ?? ''))
            ? _phone.text.trim()
            : null,
        paidNow: onCredit && paidNow != widget.sale.paidNow ? paidNow : null,
        paidNowMethod: _paidNowMethod != widget.sale.paidNowMethod
            ? _paidNowMethod
            : null,
      );
      navigator.pop(true);
    } on NotEnoughStock catch (e) {
      _fail('Only ${formatQty(e.available)} available for this sale');
    } on LessThanPaid catch (e) {
      _fail(
        'The customer already paid ${formatNaira(e.paid)} on this sale. '
        "It can't be less than that",
      );
    } catch (_) {
      _fail("Couldn't save the sale. Please try again.");
    }
  }

  void _fail(String message) {
    if (!mounted) return;
    setState(() {
      _saving = false;
      _error = message;
    });
  }

  @override
  Widget build(BuildContext context) {
    final sale = widget.sale;
    final qty = parseQty(_qty.text);
    final price = parseAmount(_price.text);
    final error = _error;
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
              Text('Edit sale', style: AppText.screenTitle),
              const SizedBox(height: AppShape.gapXs),
              Text(
                '${sale.productName} · ${formatDayMonthYear(sale.soldAt)}, '
                '${formatTime(sale.soldAt)}',
                style: AppText.cardMeta,
              ),
              const SizedBox(height: AppShape.gapLg),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: _Field(
                      label: 'QTY',
                      child: FilledInput(
                        key: const Key('edit-sale-qty'),
                        hint: '', // a grey 1 would look typed
                        controller: _qty,
                        onTap: _qty.selectAll,
                        keyboardType: const TextInputType.numberWithOptions(
                          decimal: true,
                        ),
                        textInputAction: TextInputAction.next,
                        onChanged: (_) => setState(() {}),
                      ),
                    ),
                  ),
                  const SizedBox(width: AppShape.gridGap),
                  Expanded(
                    child: _Field(
                      label: 'PRICE EACH (₦)',
                      child: FilledInput(
                        key: const Key('edit-sale-price'),
                        hint: '1,600',
                        controller: _price,
                        groupThousands: true,
                        textInputAction: TextInputAction.done,
                        onChanged: (_) => setState(() {}),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: AppShape.cardGap),
              _Field(
                label: 'PAYMENT',
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final (method, label) in const [
                      (PaymentMethod.cash, 'Cash'),
                      (PaymentMethod.transfer, 'Transfer'),
                      (PaymentMethod.pos, 'POS'),
                      (PaymentMethod.credit, 'Credit'),
                    ])
                      ChoicePill(
                        label: label,
                        selected: _method == method,
                        onTap: () => setState(() => _method = method),
                      ),
                  ],
                ),
              ),
              if (_method == PaymentMethod.credit) ...[
                const SizedBox(height: AppShape.cardGap),
                CustomerFields(
                  name: _customer,
                  phone: _phone,
                  nameKey: const Key('edit-sale-customer'),
                ),
                const SizedBox(height: AppShape.cardGap),
                _Field(
                  label: 'PAID WHEN SOLD (₦), IF ANY',
                  child: FilledInput(
                    key: const Key('edit-sale-paid-now'),
                    hint: '0',
                    controller: _paidNow,
                    groupThousands: true,
                    textInputAction: TextInputAction.done,
                    onChanged: (_) => setState(() {}),
                  ),
                ),
                if ((parseAmount(_paidNow.text) ?? 0) > 0) ...[
                  const SizedBox(height: AppShape.gapSm),
                  PaidBy(
                    method: _paidNowMethod,
                    onChanged: (method) =>
                        setState(() => _paidNowMethod = method),
                  ),
                ],
              ],
              const SizedBox(height: AppShape.cardGap),
              Text(
                'Total: ${qty == null || price == null ? '—' : formatNaira((qty * price).round())}',
                style: AppText.cardTitle,
              ),
              const SizedBox(height: 2),
              Text(
                'Stock, reports and the receipt change too. If you already '
                'sent the receipt, send it again.',
                style: AppText.caption,
              ),
              if (error != null) ...[
                const SizedBox(height: AppShape.gapMd),
                SheetError(error),
              ],
              const SizedBox(height: 22),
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

class _Field extends StatelessWidget {
  const _Field({required this.label, required this.child});

  final String label;
  final Widget child;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(label, style: AppText.fieldLabel),
      const SizedBox(height: 6),
      child,
    ],
  );
}
