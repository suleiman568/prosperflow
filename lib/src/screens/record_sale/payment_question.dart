import 'package:flutter/material.dart';

import '../../data/customers.dart';
import '../../theme/tokens.dart';
import '../../utils/naira.dart';
import '../../widgets/primary_button.dart';

enum PaymentAnswer { payment, newSale }

/// Asks whether a sale to somebody who owes is really them paying what they
/// owe. Saved as a sale it would take stock, add profit and leave the debt.
///
/// Null when closed without an answer: nothing should be saved then.
Future<PaymentAnswer?> askIfPayment(
  BuildContext context,
  List<CustomerAccount> owing, {
  required bool onCredit,
}) => showDialog<PaymentAnswer>(
  context: context,
  builder: (_) => _PaymentQuestion(owing, onCredit: onCredit),
);

class _PaymentQuestion extends StatefulWidget {
  const _PaymentQuestion(this.owing, {required this.onCredit});

  final List<CustomerAccount> owing;
  final bool onCredit;

  @override
  State<_PaymentQuestion> createState() => _PaymentQuestionState();
}

class _PaymentQuestionState extends State<_PaymentQuestion> {
  bool _closing = false;

  /// Waits out a double tap, whose second half would land outside the payment
  /// form that opens next, and close it.
  Future<void> _payment() async {
    setState(() => _closing = true);
    await Future<void>.delayed(const Duration(milliseconds: 350));
    // Closed meanwhile, it is still here while it fades: popping again would
    // take the sale form away.
    if (!mounted || !(ModalRoute.of(context)?.isCurrent ?? false)) return;
    Navigator.of(context).pop(PaymentAnswer.payment);
  }

  @override
  Widget build(BuildContext context) {
    final owing = widget.owing;
    final customer = owing.first;
    final phone = customer.phone;
    return AlertDialog(
      backgroundColor: AppColors.surface,
      scrollable: true,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppShape.cardRadius),
      ),
      title: Text('Is this a payment?', style: AppText.screenTitle),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            owing.length == 1
                ? '${customer.name}${phone == null ? '' : ' ($phone)'} already '
                      'owes ${formatNaira(customer.owed)}. Are they paying '
                      'what they owe, or taking new goods?'
                : '${owing.length} customers who owe you could be this one. '
                      'Are they paying what they owe, or taking new goods?',
            style: AppText.dialogBody,
          ),
          const SizedBox(height: AppShape.gapLg),
          PrimaryButton(
            label: 'Yes, a payment',
            busy: _closing,
            onPressed: _payment,
          ),
          const SizedBox(height: AppShape.gapMd),
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: AppColors.inputBg,
                foregroundColor: AppColors.textPrimary,
                minimumSize: const Size(0, 52),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(AppShape.controlRadius),
                ),
              ),
              onPressed: _closing
                  ? null
                  : () => Navigator.of(context).pop(PaymentAnswer.newSale),
              child: Text(
                widget.onCredit ? 'No, a new credit sale' : 'No, a new sale',
                textAlign: TextAlign.center,
                style: AppText.listTitle,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
