import 'package:flutter/material.dart';

import '../data/models.dart';
import '../theme/tokens.dart';
import 'choice_pill.dart';

/// How money from a credit customer was paid.
class PaidBy extends StatelessWidget {
  const PaidBy({super.key, required this.method, required this.onChanged});

  final PaymentMethod method;
  final ValueChanged<PaymentMethod> onChanged;

  @override
  Widget build(BuildContext context) => Wrap(
    spacing: AppShape.gapSm,
    runSpacing: AppShape.gapSm,
    children: [
      for (final option in PaymentMethod.values)
        if (option != PaymentMethod.credit)
          ChoicePill(
            label: paymentMethodLabel(option),
            selected: option == method,
            onTap: () => onChanged(option),
          ),
    ],
  );
}
