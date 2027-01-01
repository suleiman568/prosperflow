import 'package:flutter/material.dart';

import '../../data/app_scope.dart';
import '../../data/customers.dart';
import '../../data/models.dart';
import '../../manager/manager_dialogs.dart';
import '../../theme/tokens.dart';
import '../../utils/dates.dart';
import '../../utils/haptics.dart';
import '../../utils/naira.dart';
import '../../widgets/app_card.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/deletable_card.dart';
import '../../widgets/empty_state.dart';
import '../../widgets/error_state.dart';
import '../../widgets/header_back_button.dart';
import '../../widgets/money_text.dart';
import '../../widgets/primary_button.dart';
import '../../widgets/screen_title.dart';
import '../../widgets/sync_widgets.dart';
import 'payment_sheet.dart';

/// One customer's credits: what they owe in all, each debt, and every payment
/// they made.
class CustomerScreen extends StatefulWidget {
  const CustomerScreen({super.key, required this.customer});

  final CustomerAccount customer;

  static const route = '/credits/customer';

  static Route<void> routeFor(CustomerAccount customer) => MaterialPageRoute(
    settings: const RouteSettings(name: route),
    builder: (_) => CustomerScreen(customer: customer),
  );

  @override
  State<CustomerScreen> createState() => _CustomerScreenState();
}

class _CustomerScreenState extends State<CustomerScreen> {
  int _retryTick = 0;

  /// The credits this screen was last seen showing. They find the customer
  /// again after a change, which can alter the name or number they go by.
  late Set<String> _saleIds = {
    for (final c in widget.customer.credits) ...c.saleIds,
  };

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<List<Credit>>(
      key: ValueKey(_retryTick),
      stream: AppScope.of(context).watchCredits(),
      builder: (context, snapshot) {
        final credits = snapshot.data;
        final customer = credits == null
            ? widget.customer
            : groupCustomers(credits)
                  .where(
                    (a) =>
                        a.credits.any((c) => c.saleIds.any(_saleIds.contains)),
                  )
                  .firstOrNull;
        if (customer != null) {
          _saleIds = {for (final c in customer.credits) ...c.saleIds};
        }
        return Scaffold(
          backgroundColor: AppColors.appBg,
          body: SafeArea(
            child: Column(
              children: [
                _Header(customer: customer),
                const TotalsNotice(what: 'sales and payments'),
                Expanded(
                  child: PullToSync(
                    child: snapshot.hasError
                        ? RefreshableViewport(
                            child: ErrorState(
                              onRetry: () => setState(() => _retryTick++),
                            ),
                          )
                        : customer == null
                        ? const RefreshableViewport(
                            child: EmptyState(
                              icon: Icons.receipt_long_rounded,
                              title: 'No credits here now',
                              message:
                                  'The sale was deleted, or is no longer on '
                                  'credit.',
                            ),
                          )
                        : _Account(customer),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _Header extends StatelessWidget {
  const _Header({required this.customer});

  final CustomerAccount? customer;

  @override
  Widget build(BuildContext context) {
    final phone = customer?.phone;
    return Container(
      decoration: const BoxDecoration(
        color: AppColors.surface,
        border: Border(bottom: BorderSide(color: AppColors.divider)),
      ),
      padding: const EdgeInsets.fromLTRB(8, 4, 20, 4),
      child: Row(
        children: [
          const HeaderBackButton(),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ScreenTitle(
                  customer?.name ?? 'Customer',
                  overflow: TextOverflow.ellipsis,
                ),
                if (phone != null) Text(phone, style: AppText.cardMeta),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _Account extends StatelessWidget {
  const _Account(this.customer);

  final CustomerAccount customer;

  @override
  Widget build(BuildContext context) {
    final debts = customer.debts;
    final payments = customer.payments;
    // Paid at the till, which has no payment row: listed with the payments, so
    // the history adds up to the price.
    final history = [
      for (final (payment, credit) in payments)
        (at: payment.paidAt, credit: credit, payment: payment),
      for (final credit in customer.credits)
        if (credit.paidNow > 0)
          (at: credit.soldAt, credit: credit, payment: null),
    ]..sort((a, b) => b.at.compareTo(a.at));
    return ListView(
      padding: AppShape.screenBody,
      physics: const AlwaysScrollableScrollPhysics(),
      children: [
        _OwedCard(customer),
        if (customer.overpaid > 0) ...[
          const SizedBox(height: AppShape.cardGap),
          OverpaidNote(
            customer.overpaid,
            onBasket: customer.credits.any(
              (c) => c.overpaid > 0 && !_changeable(c),
            ),
          ),
        ],
        const SizedBox(height: 22),
        Text('On credit', style: AppText.sectionHeading),
        const SizedBox(height: AppShape.gapSm),
        for (final credit in [
          ...debts.reversed,
          ...customer.credits.where((c) => c.isPaid),
        ]) ...[
          _CreditRow(
            credit,
            // With a single debt the button at the top already does this.
            onPay: credit.isPaid || debts.length < 2
                ? null
                : () => showRecordPayment(
                    context,
                    customer: customer.name,
                    debts: [credit],
                  ),
          ),
          const SizedBox(height: AppShape.gapSm),
        ],
        const SizedBox(height: AppShape.gapLg),
        Text('Payments', style: AppText.sectionHeading),
        const SizedBox(height: AppShape.gapSm),
        if (history.isEmpty)
          Text('Nothing paid yet.', style: AppText.cardMeta)
        else
          for (final entry in history) ...[
            _PaymentRow(
              credit: entry.credit,
              payment: entry.payment,
              at: entry.at,
            ),
            const SizedBox(height: AppShape.gapSm),
          ],
      ],
    );
  }
}

class _OwedCard extends StatelessWidget {
  const _OwedCard(this.customer);

  final CustomerAccount customer;

  @override
  Widget build(BuildContext context) {
    final owed = customer.owed;
    final debts = customer.debts;
    if (owed == 0) {
      return AppCard.tinted(
        color: AppColors.positiveTint,
        child: Row(
          children: [
            const Icon(
              Icons.check_circle_rounded,
              size: 20,
              color: AppColors.positive,
            ),
            const SizedBox(width: AppShape.gapSm),
            Expanded(
              child: Text(
                'Fully paid. Nothing owed.',
                style: AppText.style(FontWeight.w700, 14, AppColors.positive),
              ),
            ),
          ],
        ),
      );
    }
    return AppCard.tinted(
      color: AppColors.creditTint,
      borderColor: AppColors.creditBorder,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            debts.length == 1 ? 'OWES' : 'OWES ON ${debts.length} DEBTS',
            style: AppText.style(FontWeight.w700, 12, AppColors.credit),
          ),
          const SizedBox(height: AppShape.gapXs),
          MoneyText(
            owed,
            style: AppText.style(FontWeight.w900, 28, AppColors.credit),
          ),
          const SizedBox(height: AppShape.gapMd),
          PrimaryButton(
            label: 'Record payment',
            icon: null,
            onPressed: () => showRecordPayment(
              context,
              customer: customer.name,
              debts: debts,
            ),
          ),
        ],
      ),
    );
  }
}

/// Whether the payments on [credit] are all rows of its one sale.
bool _changeable(Credit credit) =>
    credit.saleIds.length == 1 &&
    credit.payments.every((p) => p.saleId == credit.saleId);

/// Two phones each took a payment while offline, or the sale was corrected
/// meanwhile. The money is real, so nothing is dropped; someone has to look.
class OverpaidNote extends StatelessWidget {
  const OverpaidNote(this.amount, {super.key, this.onBasket = false});

  final int amount;

  /// A product taken off a paid basket is the likely cause there, and its
  /// payments can't be deleted one by one.
  final bool onBasket;

  @override
  Widget build(BuildContext context) {
    return AppCard.tinted(
      color: AppColors.negativeTint,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      child: Text(
        onBasket
            ? '⚠ Paid ${formatNaira(amount)} more than the goods cost now. '
                  'Give the money back, or agree with the customer.'
            : '⚠ Paid ${formatNaira(amount)} too much. Two phones may have '
                  'recorded the same payment. Delete the extra one, or give '
                  'the money back.',
        style: AppText.style(FontWeight.w700, 12, AppColors.negative),
      ),
    );
  }
}

class _CreditRow extends StatelessWidget {
  const _CreditRow(this.credit, {this.onPay});

  final Credit credit;
  final VoidCallback? onPay;

  @override
  Widget build(BuildContext context) {
    final paid = credit.paid + credit.paidNow;
    final price = credit.amount + credit.paidNow;
    final onPay = this.onPay;
    return AppCard(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: Text(credit.product, style: AppText.listTitle)),
              const SizedBox(width: AppShape.gapMd),
              Text(
                credit.isPaid ? 'Paid' : formatNaira(credit.balance),
                style: AppText.style(
                  FontWeight.w800,
                  15,
                  credit.isPaid ? AppColors.positive : AppColors.credit,
                ),
              ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            'Sold ${formatDayMonthYear(credit.soldAt)}',
            style: AppText.caption,
          ),
          if (paid > 0 || credit.isPaid) ...[
            const SizedBox(height: 2),
            Text(
              credit.isPaid
                  ? 'Price ${formatNaira(price)}'
                  : '${formatNaira(paid)} paid of ${formatNaira(price)}',
              style: AppText.caption,
            ),
          ],
          if (onPay != null)
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: TextButton(
                onPressed: onPay,
                style: TextButton.styleFrom(
                  minimumSize: const Size(44, 44),
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppShape.gapSm,
                  ),
                ),
                child: Text(
                  'Pay this one',
                  style: AppText.style(FontWeight.w700, 13, AppColors.positive),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// A payment, or, with no [payment], what was paid when the goods were sold.
class _PaymentRow extends StatelessWidget {
  const _PaymentRow({
    required this.credit,
    required this.payment,
    required this.at,
  });

  final Credit credit;
  final CreditPayment? payment;
  final DateTime at;

  /// A payment on a basket is a row per product, which have to change together.
  bool _canChange(CreditPayment payment) =>
      payment.parts.isEmpty &&
      credit.saleIds.length == 1 &&
      credit.saleId == payment.saleId;

  @override
  Widget build(BuildContext context) {
    final payment = this.payment;
    final where = payment == null
        ? 'Paid when sold'
        : payment.phone.isEmpty
        ? 'Phone not recorded'
        : payment.phone;
    return AppCard(
      padding: EdgeInsets.fromLTRB(
        14,
        10,
        payment == null || !_canChange(payment) ? 14 : 2,
        10,
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text.rich(
                  TextSpan(
                    text: formatNaira(payment?.amount ?? credit.paidNow),
                    style: AppText.style(
                      FontWeight.w800,
                      15,
                      AppColors.positive,
                    ),
                    children: [
                      TextSpan(
                        text:
                            '  ${payment == null ? paymentMethodsLabel(credit.paidNowBy.keys) : paymentMethodLabel(payment.method)}',
                        style: AppText.cardMeta,
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '${formatDayMonthYear(at)}, ${formatTime(at)}',
                  style: AppText.cardMeta,
                ),
                const SizedBox(height: 2),
                Text('$where · ${credit.product}', style: AppText.caption),
              ],
            ),
          ),
          if (payment != null && _canChange(payment))
            CardOverflowMenu(
              title: 'Delete this payment?',
              message:
                  '${formatNaira(payment.amount)} from ${credit.customerName}. '
                  'They will owe it again. The history will show it was '
                  'deleted.',
              guard: requireManager,
              onEdit: () => showEditPayment(context, credit, payment),
              onDelete: () async {
                final store = AppScope.of(context);
                // Held now: once the payment is gone, so is this row.
                final host = Navigator.of(context).context;
                try {
                  await store.deletePayment(payment);
                  AppHaptics.warning();
                  if (host.mounted) showAppToast(host, '✅ Payment deleted');
                } catch (_) {
                  if (host.mounted) {
                    showAppToast(
                      host,
                      "⚠ Couldn't delete the payment. Please try again.",
                    );
                  }
                }
              },
            ),
        ],
      ),
    );
  }
}
