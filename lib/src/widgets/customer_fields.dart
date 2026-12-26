import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/app_scope.dart';
import '../data/customers.dart';
import '../data/models.dart';
import '../theme/tokens.dart';
import '../utils/naira.dart';
import 'filled_input.dart';

/// What is wrong with a customer's phone number as typed, or null. Leaving it
/// empty is fine.
String? phoneProblem(String typed) =>
    typed.trim().isEmpty || normalPhone(typed) != null
    ? null
    : 'Check the phone number, or leave it empty';

/// The customer of a credit sale: name, and a phone number if they give one.
///
/// Customers who took credit before are offered while typing. Picking one fills
/// in both, so a different spelling doesn't split their debt in two.
class CustomerFields extends StatefulWidget {
  const CustomerFields({
    super.key,
    required this.name,
    required this.phone,
    this.nameKey,
  });

  final TextEditingController name;
  final TextEditingController phone;
  final Key? nameKey;

  @override
  State<CustomerFields> createState() => _CustomerFieldsState();
}

class _CustomerFieldsState extends State<CustomerFields> {
  Stream<List<Credit>>? _credits;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _credits ??= AppScope.of(context).watchCredits();
  }

  void _pick(CustomerAccount customer) {
    FocusScope.of(context).unfocus();
    widget.name.text = customer.name;
    widget.phone.text = customer.phone ?? '';
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<List<Credit>>(
      stream: _credits,
      builder: (context, snapshot) {
        final customers = groupCustomers(snapshot.data ?? const []);
        return ListenableBuilder(
          listenable: Listenable.merge([widget.name, widget.phone]),
          builder: (context, _) {
            final matches = suggestCustomers(
              customers,
              name: widget.name.text,
              phone: widget.phone.text,
            );
            final problem = phoneProblem(widget.phone.text);
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('CUSTOMER NAME', style: AppText.fieldLabel),
                const SizedBox(height: 6),
                FilledInput(
                  key: widget.nameKey,
                  hint: 'Chioma Ojo',
                  controller: widget.name,
                  textInputAction: TextInputAction.next,
                ),
                for (final customer in matches)
                  _Suggestion(customer, onTap: () => _pick(customer)),
                const SizedBox(height: AppShape.cardGap),
                Text('PHONE NUMBER, IF ANY', style: AppText.fieldLabel),
                const SizedBox(height: 6),
                FilledInput(
                  key: const Key('customer-phone'),
                  hint: '0803 000 0000',
                  controller: widget.phone,
                  keyboardType: TextInputType.phone,
                  inputFormatters: [
                    FilteringTextInputFormatter.allow(RegExp('[0-9+ -]')),
                    LengthLimitingTextInputFormatter(20),
                  ],
                  textInputAction: TextInputAction.next,
                ),
                // Said once there are enough digits to be a whole number, not
                // from the first one typed.
                if (problem != null && widget.phone.text.length >= 8) ...[
                  const SizedBox(height: AppShape.gapSm),
                  Text(
                    '⚠ $problem',
                    style: AppText.style(
                      FontWeight.w700,
                      12,
                      AppColors.negative,
                    ),
                  ),
                ],
              ],
            );
          },
        );
      },
    );
  }
}

class _Suggestion extends StatelessWidget {
  const _Suggestion(this.customer, {required this.onTap});

  final CustomerAccount customer;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final phone = customer.phone;
    return Semantics(
      button: true,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(AppShape.controlRadius),
        child: Container(
          constraints: const BoxConstraints(minHeight: 48),
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 6),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      customer.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppText.listTitle,
                    ),
                    if (phone != null) Text(phone, style: AppText.caption),
                  ],
                ),
              ),
              const SizedBox(width: AppShape.gapSm),
              Text(
                customer.owed > 0
                    ? 'Owes ${formatNaira(customer.owed)}'
                    : 'Owes nothing',
                style: AppText.style(
                  FontWeight.w700,
                  12,
                  customer.owed > 0
                      ? AppColors.credit
                      : AppColors.textSecondary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
