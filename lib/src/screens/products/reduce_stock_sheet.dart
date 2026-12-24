import 'package:flutter/material.dart';

import '../../data/app_scope.dart';
import '../../data/models.dart';
import '../../manager/manager_dialogs.dart';
import '../../theme/tokens.dart';
import '../../utils/haptics.dart';
import '../../utils/qty.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/choice_pill.dart';
import '../../widgets/discard_dialog.dart';
import '../../widgets/filled_input.dart';
import '../../widgets/primary_button.dart';

/// Takes stock out of [product], after the manager PIN.
Future<void> showReduceStock(BuildContext context, Product product) async {
  if (!await requireManager(context) || !context.mounted) return;
  final left = await showModalBottomSheet<double>(
    context: context,
    isScrollControlled: true,
    // enableDrag off so a drag-dismiss can't bypass the DiscardGuard.
    enableDrag: false,
    backgroundColor: AppColors.surface,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
    ),
    builder: (_) => _ReduceStockSheet(product: product),
  );
  if (left == null || !context.mounted) return;
  AppHaptics.success();
  showAppToast(context, '✅ ${product.name} stock is now ${formatQty(left)}');
}

class _ReduceStockSheet extends StatefulWidget {
  const _ReduceStockSheet({required this.product});

  final Product product;

  @override
  State<_ReduceStockSheet> createState() => _ReduceStockSheetState();
}

class _ReduceStockSheetState extends State<_ReduceStockSheet> {
  final _quantity = TextEditingController();
  StockReduction? _reason;
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _quantity.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_saving) return;
    final quantity = parseQty(_quantity.text);
    final reason = _reason;
    if (quantity == null) {
      setState(() => _error = 'Type how many to take out, like 2 or 0.5');
      return;
    }
    if (reason == null) {
      setState(() => _error = 'Choose a reason');
      return;
    }
    final store = AppScope.of(context);
    final navigator = Navigator.of(context);
    // Asks again only if the sheet was left open past the auto-lock.
    if (!await requireManager(context) || !mounted || _saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await store.reduceStock(
        productId: widget.product.id,
        quantity: quantity,
        reason: reason,
      );
      final after = (await store.watchProducts().first)
          .where((p) => p.id == widget.product.id)
          .firstOrNull;
      navigator.pop(after?.stock ?? 0.0);
    } on NotEnoughStock catch (e) {
      _fail('Only ${formatQty(e.available)} in stock');
    } catch (_) {
      _fail("Couldn't reduce the stock. Please try again.");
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
    final product = widget.product;
    final error = _error;
    return DiscardGuard(
      isDirty: () => _quantity.text.trim().isNotEmpty || _reason != null,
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
              Text('Reduce stock', style: AppText.screenTitle),
              const SizedBox(height: AppShape.gapLg),
              Text(product.name, style: AppText.cardTitle),
              const SizedBox(height: 2),
              Text(
                'Current stock: ${formatQty(product.stock)} ${product.unit}',
                style: AppText.cardMeta,
              ),
              const SizedBox(height: AppShape.cardGap),
              Text('How many are you taking out?', style: AppText.fieldLabel),
              const SizedBox(height: 6),
              FilledInput(
                hint: '2',
                controller: _quantity,
                // Not digitsOnly: that drops the point, and 1.5 becomes 15.
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                textInputAction: TextInputAction.done,
              ),
              const SizedBox(height: AppShape.cardGap),
              Text('Why?', style: AppText.fieldLabel),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final reason in StockReduction.values)
                    ChoicePill(
                      label: reason.label,
                      selected: _reason == reason,
                      onTap: () => setState(() => _reason = reason),
                    ),
                ],
              ),
              if (error != null) ...[
                const SizedBox(height: AppShape.gapMd),
                SheetError(error),
              ],
              const SizedBox(height: 22),
              PrimaryButton(
                label: 'Reduce stock',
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
