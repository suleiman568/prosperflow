import 'package:flutter/material.dart';

import '../../data/app_scope.dart';
import '../../data/data_store.dart';
import '../../data/models.dart';
import '../../manager/manager_dialogs.dart';
import '../../theme/tokens.dart';
import '../../utils/haptics.dart';
import '../../utils/naira.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/choice_pill.dart';
import '../../widgets/discard_dialog.dart';
import '../../widgets/filled_input.dart';
import '../../widgets/money_text.dart';
import '../../widgets/paid_by.dart';
import '../../widgets/primary_button.dart';

/// Takes a payment, in full or in part, on [debts] of one customer: the
/// oldest is paid off first. Works offline and needs no PIN, because whoever
/// is in the shop has to be able to take the money.
///
/// [amount] and [method] fill in what is already known, and [note] is added to
/// the message once it is saved.
///
/// True once it is saved, false when closed without saving.
Future<bool> showRecordPayment(
  BuildContext context, {
  required String customer,
  required List<Credit> debts,
  int amount = 0,
  PaymentMethod method = PaymentMethod.cash,
  String? note,
}) async {
  final store = AppScope.of(context);
  final ids = {for (final c in debts) ...c.saleIds};
  final owed = debts.fold(0, (sum, c) => sum + c.balance);
  final paid = await _showSheet(
    context,
    _PaymentSheet(
      title: 'Record payment',
      customer: customer,
      detail: debts.length == 1
          ? debts.single.product
          : '${debts.length} debts, oldest paid first',
      figureLabel: 'Owes',
      figure: owed,
      most: owed,
      typed: amount > 0 ? amount : null,
      initialMethod: method,
      saveLabel: 'Save payment',
      onSave: (_, amount, method) async {
        await store.recordPayment(ids.toList(), amount, method: method);
        return true;
      },
    ),
  );
  if (paid == null) return false;
  final (received, by) = paid;
  // Read again: another phone's payment may have arrived meanwhile.
  // It is saved whether or not this can be read.
  int? left;
  var arriving = false;
  try {
    left = (await store.watchOwedCredits().first)
        .where((c) => c.saleIds.any(ids.contains))
        .fold<int>(0, (sum, c) => sum + c.balance);
    arriving = await store.watchArriving().first > 0;
  } catch (_) {
    left = null;
  }
  if (!context.mounted) return true;
  AppHaptics.success();
  showAppToast(
    context,
    '✅ ${formatNaira(received)} received from $customer'
    '${by == PaymentMethod.cash ? '' : ' by ${paymentMethodLabel(by)}'}'
    '${left == null
        ? ''
        : left > 0
        ? '. ${formatNaira(left)} left'
        // More of what they bought may still be on its way here.
        : arriving
        ? '. Nothing more owed on this phone yet'
        : '. Fully paid'}'
    '${note == null ? '' : '. $note'}',
  );
  return true;
}

/// Corrects the amount or method of [payment] on [credit], after the manager PIN.
Future<void> showEditPayment(
  BuildContext context,
  Credit credit,
  CreditPayment payment,
) async {
  if (!await requireManager(context) || !context.mounted) return;
  final saved = await _showSheet(
    context,
    _PaymentSheet(
      title: 'Change payment',
      customer: credit.customerName,
      detail: credit.product,
      figureLabel: 'Now',
      figure: payment.amount,
      most: mostForPayment(credit, payment),
      initial: payment.amount,
      initialMethod: payment.method,
      saveLabel: 'Save change',
      onSave: (sheet, amount, method) async {
        // Asks again only if the sheet was left open past the auto-lock.
        if (!await requireManager(sheet) || !sheet.mounted) return false;
        await AppScope.of(sheet).editPayment(payment, amount, method: method);
        return true;
      },
    ),
  );
  if (saved == null ||
      saved == (payment.amount, payment.method) ||
      !context.mounted) {
    return;
  }
  AppHaptics.success();
  showAppToast(context, '✅ Payment changed');
}

Future<(int, PaymentMethod)?> _showSheet(
  BuildContext context,
  _PaymentSheet sheet,
) => showModalBottomSheet<(int, PaymentMethod)>(
  context: context,
  isScrollControlled: true,
  // enableDrag off so a drag-dismiss can't bypass the DiscardGuard.
  enableDrag: false,
  backgroundColor: AppColors.surface,
  shape: const RoundedRectangleBorder(
    borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
  ),
  builder: (_) => sheet,
);

/// One amount and how it was paid, with what it would leave to pay. Closes with
/// what was saved.
class _PaymentSheet extends StatefulWidget {
  const _PaymentSheet({
    required this.title,
    required this.customer,
    required this.detail,
    required this.figureLabel,
    required this.figure,
    required this.most,
    this.initial,
    this.typed,
    this.initialMethod = PaymentMethod.cash,
    required this.saveLabel,
    required this.onSave,
  });

  final String title;
  final String customer;
  final String detail;

  /// The amount the new one is judged against, at the top right.
  final String figureLabel;
  final int figure;

  /// The most that can be entered: what is owed without this payment.
  final int most;

  final int? initial;

  /// An amount staff typed before getting here, not saved anywhere yet.
  final int? typed;
  final PaymentMethod initialMethod;
  final String saveLabel;

  /// Saves it; false when the manager PIN was not given.
  final Future<bool> Function(
    BuildContext sheet,
    int amount,
    PaymentMethod method,
  )
  onSave;

  @override
  State<_PaymentSheet> createState() => _PaymentSheetState();
}

class _PaymentSheetState extends State<_PaymentSheet> {
  late final _amount = TextEditingController(
    text: switch (widget.typed ?? widget.initial) {
      null => '',
      final amount => groupDigits('$amount'),
    },
  );
  late PaymentMethod _method = widget.initialMethod;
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
    if (_tooMuch(amount)) return; // already said under the field
    final method = _method;
    final navigator = Navigator.of(context);
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      if (await widget.onSave(context, amount, method)) {
        navigator.pop((amount, method));
      } else if (mounted) {
        setState(() => _saving = false);
      }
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

  /// An amount left as it was is fine even on a credit two phones overpaid:
  /// only how it was paid is being corrected.
  bool _tooMuch(int amount) => amount > widget.most && amount != widget.initial;

  void _fail(String message) {
    if (!mounted) return;
    setState(() {
      _saving = false;
      _error = message;
    });
  }

  @override
  Widget build(BuildContext context) {
    final most = widget.most;
    final amount = parseAmount(_amount.text) ?? 0;
    final left = most - amount;
    final error = _tooMuch(amount)
        ? 'Too much. Only ${formatNaira(most)} is owed'
        : _error;
    return DiscardGuard(
      isDirty: () =>
          parseAmount(_amount.text) != widget.initial ||
          _method != widget.initialMethod,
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
                    Text(widget.title, style: AppText.screenTitle),
                    const SizedBox(height: AppShape.gapMd),
                    Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                widget.customer,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: AppText.cardTitle,
                              ),
                              Text(widget.detail, style: AppText.cardMeta),
                            ],
                          ),
                        ),
                        const SizedBox(width: AppShape.gapMd),
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                            Text(widget.figureLabel, style: AppText.cardMeta),
                            Text(
                              formatNaira(widget.figure),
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
                            _amount.text = groupDigits('$most');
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
            // how it was paid, what's wrong, or Save, off a small screen.
            const SizedBox(height: AppShape.gapSm),
            PaidBy(
              method: _method,
              onChanged: (method) => setState(() => _method = method),
            ),
            if (error != null) ...[
              const SizedBox(height: AppShape.gapSm),
              SheetError(error),
            ] else if (amount > 0 && left >= 0) ...[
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
              label: widget.saveLabel,
              busy: _saving,
              onPressed: _submit,
            ),
          ],
        ),
      ),
    );
  }
}
