import 'package:flutter/material.dart';

import '../../data/app_scope.dart';
import '../../data/models.dart';
import '../../theme/tokens.dart';
import '../../utils/haptics.dart';
import '../../utils/naira.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/choice_pill.dart';
import '../../widgets/discard_dialog.dart';
import '../../widgets/filled_input.dart';
import '../../widgets/money_text.dart';
import '../../widgets/primary_button.dart';

/// Takes a payment, in full or in part, on [credit]. Works offline and needs
/// no PIN: whoever is in the shop has to be able to take the money.
Future<void> showRecordPayment(BuildContext context, Credit credit) async {
  final store = AppScope.of(context);
  final paid = await showModalBottomSheet<int>(
    context: context,
    isScrollControlled: true,
    // enableDrag off so a drag-dismiss can't bypass the DiscardGuard.
    enableDrag: false,
    backgroundColor: AppColors.surface,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
    ),
    builder: (_) => _RecordPaymentSheet(credit: credit),
  );
  if (paid == null) return;
  // Read again: another phone's payment may have arrived meanwhile.
  final left = (await store.watchOwedCredits().first)
      .where((c) => c.saleId == credit.saleId)
      .fold(0, (sum, c) => sum + c.balance);
  if (!context.mounted) return;
  AppHaptics.success();
  showAppToast(
    context,
    '✅ ${formatNaira(paid)} received from ${credit.customerName}. '
    '${left > 0 ? '${formatNaira(left)} left' : 'Fully paid'}',
  );
}

class _RecordPaymentSheet extends StatefulWidget {
  const _RecordPaymentSheet({required this.credit});

  final Credit credit;

  @override
  State<_RecordPaymentSheet> createState() => _RecordPaymentSheetState();
}

class _RecordPaymentSheetState extends State<_RecordPaymentSheet> {
  final _amount = TextEditingController();
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _amount.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_saving) return;
    final amount = parseAmount(_amount.text) ?? 0;
    if (amount < 1) {
      setState(() => _error = 'Type how much was paid');
      return;
    }
    if (amount > widget.credit.balance) return; // already said under the field
    final navigator = Navigator.of(context);
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await AppScope.of(context).recordPayment(widget.credit.saleId, amount);
      navigator.pop(amount);
    } on PaymentTooLarge catch (e) {
      // Another phone's payment arrived while this sheet was open.
      _fail(
        e.most == 0
            ? 'Already fully paid, on another phone'
            : 'Only ${formatNaira(e.most)} is left now. Another phone '
                  'recorded a payment',
      );
    } catch (_) {
      _fail("Couldn't save the payment. Please try again.");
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
    final credit = widget.credit;
    final balance = credit.balance;
    final amount = parseAmount(_amount.text) ?? 0;
    final left = balance - amount;
    final error = left < 0
        ? 'Too much. Only ${formatNaira(balance)} is owed'
        : _error;
    return DiscardGuard(
      isDirty: () => _amount.text.isNotEmpty,
      busy: () => _saving,
      child: Padding(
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
            Flexible(
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Record payment', style: AppText.screenTitle),
                    const SizedBox(height: AppShape.gapMd),
                    Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                credit.customerName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: AppText.cardTitle,
                              ),
                              Text(
                                credit.product,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: AppText.cardMeta,
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: AppShape.gapMd),
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                            Text('Owes', style: AppText.cardMeta),
                            Text(
                              formatNaira(balance),
                              style: AppText.style(
                                FontWeight.w800,
                                17,
                                AppColors.credit,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                    const SizedBox(height: AppShape.gapLg),
                    Text('AMOUNT PAID (₦)', style: AppText.fieldLabel),
                    const SizedBox(height: 6),
                    FilledInput(
                      key: const Key('payment-amount'),
                      hint: '20,000',
                      controller: _amount,
                      groupThousands: true,
                      autofocus: true,
                      textInputAction: TextInputAction.done,
                      onChanged: (_) => setState(() => _error = null),
                      suffixIcon: Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: TextButton(
                          onPressed: () => setState(() {
                            _amount.text = groupDigits('$balance');
                            _error = null;
                          }),
                          child: Text(
                            'All of it',
                            style: AppText.style(
                              FontWeight.w700,
                              13,
                              AppColors.textPrimary,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            // From here on outside the scroll view, so the keyboard can't push
            // what's wrong, or Save, off a small screen.
            if (error != null) ...[
              const SizedBox(height: AppShape.gapSm),
              SheetError(error),
            ] else if (amount > 0) ...[
              const SizedBox(height: AppShape.gapSm),
              Semantics(
                liveRegion: true,
                child: MoneyText.raw(
                  left == 0 ? 'Fully paid' : '${formatNaira(left)} left to pay',
                  style: AppText.style(
                    FontWeight.w700,
                    14,
                    left == 0 ? AppColors.positive : AppColors.credit,
                  ),
                ),
              ),
            ],
            const SizedBox(height: AppShape.gapMd),
            PrimaryButton(
              label: 'Save payment',
              busy: _saving,
              onPressed: _submit,
            ),
          ],
        ),
      ),
    );
  }
}
