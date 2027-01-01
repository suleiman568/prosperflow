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
}) {
  final name = owing.first.name;
  return showDialog<PaymentAnswer>(
    context: context,
    builder: (context) => AlertDialog(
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
                ? '$name already owes ${formatNaira(owing.single.owed)}. Are '
                      'they paying what they owe, or taking new goods?'
                : '${owing.length} customers called $name owe you. Is one of '
                      'them paying what they owe, or taking new goods?',
            style: AppText.dialogBody,
          ),
          const SizedBox(height: AppShape.gapLg),
          PrimaryButton(
            label: 'Yes, a payment',
            onPressed: () => Navigator.of(context).pop(PaymentAnswer.payment),
          ),
          const SizedBox(height: AppShape.gapMd),
          SizedBox(
            width: double.infinity,
            child: TextButton(
              style: TextButton.styleFrom(minimumSize: const Size(0, 48)),
              onPressed: () => Navigator.of(context).pop(PaymentAnswer.newSale),
              child: Text(
                onCredit ? 'No, a new credit sale' : 'No, a new sale',
                textAlign: TextAlign.center,
                style: AppText.listTitle,
              ),
            ),
          ),
        ],
      ),
    ),
  );
}
