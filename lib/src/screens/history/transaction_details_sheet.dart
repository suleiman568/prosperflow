import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

import '../../data/models.dart';
import '../../theme/tokens.dart';
import '../../utils/dates.dart';
import '../../utils/naira.dart';
import '../../widgets/money_text.dart';

/// Opens the read-only details of one History row.
///
/// [updates] is the History screen's latest page. The sheet follows its own
/// row through it, so a row that finishes syncing — or whose credit is
/// collected on another device and synced down — changes in the sheet too,
/// not only in the list behind it.
Future<void> showTransactionDetails(
  BuildContext context,
  HistoryItem item, {
  ValueListenable<HistoryPage?>? updates,
}) {
  return showModalBottomSheet<void>(
    context: context,
    // Lets a long sheet scroll on a short landscape screen instead of
    // being cut off at half height.
    isScrollControlled: true,
    backgroundColor: AppColors.surface,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
    ),
    builder: (_) => updates == null
        ? TransactionDetailsSheet(item: item)
        : ValueListenableBuilder<HistoryPage?>(
            valueListenable: updates,
            builder: (_, page, _) =>
                TransactionDetailsSheet(item: _latest(page, item)),
          ),
  );
}

/// The newest version of [opened] in [page]. If it is no longer there,
/// the sheet keeps what it opened with rather than going blank.
HistoryItem _latest(HistoryPage? page, HistoryItem opened) {
  for (final candidate in page?.items ?? const <HistoryItem>[]) {
    if (candidate.id == opened.id &&
        (candidate is HistorySale) == (opened is HistorySale)) {
      return candidate;
    }
  }
  return opened;
}

/// Everything recorded about one sale or expense. Read-only on purpose:
/// nothing here changes the ledger.
class TransactionDetailsSheet extends StatelessWidget {
  const TransactionDetailsSheet({super.key, required this.item});

  final HistoryItem item;

  @override
  Widget build(BuildContext context) {
    final item = this.item;
    final (kind, title, amount, amountColor) = switch (item) {
      HistorySale(:final sale) => (
        'Sale',
        sale.productName,
        '+${formatNaira(sale.total)}',
        AppColors.positive,
      ),
      HistoryExpense(:final expense) => (
        'Expense',
        expense.description,
        '-${formatNaira(expense.amount)}',
        AppColors.textPrimary,
      ),
    };

    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.9,
        ),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(
            AppShape.screenPadding,
            AppShape.gapMd,
            AppShape.screenPadding,
            AppShape.gapLg,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: Container(
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(
                    color: AppColors.divider,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const SizedBox(height: AppShape.gapLg),
              Text(kind.toUpperCase(), style: AppText.fieldLabel),
              const SizedBox(height: AppShape.gapXs),
              Semantics(
                header: true,
                child: Text(title, style: AppText.screenTitle),
              ),
              const SizedBox(height: AppShape.gapSm),
              MoneyText.raw(
                amount,
                style: AppText.style(FontWeight.w900, 28, amountColor),
              ),
              const SizedBox(height: AppShape.gapMd),
              const Divider(height: 1, color: AppColors.divider),
              ...switch (item) {
                HistorySale() => _saleDetails(item),
                HistoryExpense(:final expense) => _expenseDetails(expense),
              },
              _SyncStatus(synced: item.synced),
              const SizedBox(height: AppShape.gapLg),
              SizedBox(
                height: 44,
                child: TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: Text(
                    'Close',
                    style: AppText.style(
                      FontWeight.w700,
                      14,
                      AppColors.textPrimary,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _saleDetails(HistorySale item) {
    final sale = item.sale;
    final credit = sale.method == PaymentMethod.credit;
    return [
      _Detail('Product', sale.productName),
      _Detail('Quantity', '${sale.qty}'),
      _Detail(
        'Price',
        '${formatNaira(sale.unitPrice)} each',
        // A discount shows the normal price struck through, as on Reports.
        struck: sale.discounted ? formatNaira(sale.listPrice!) : null,
      ),
      _Detail(
        'Payment',
        credit
            ? (item.creditCollected ? 'Credit, collected' : 'Credit, owed')
            : _methodLabel(sale.method),
        color: credit
            ? (item.creditCollected ? AppColors.positive : AppColors.credit)
            : null,
      ),
      if (credit) _Detail('Customer', sale.customerName ?? 'Not recorded'),
      _Detail('Date', formatFullDate(sale.soldAt)),
      _Detail('Time', formatTime(sale.soldAt)),
    ];
  }

  List<Widget> _expenseDetails(Expense expense) => [
    _Detail('Category', _categoryLabel(expense.category)),
    // No time: an expense's is only when it was typed in, or midnight when
    // a date was picked, so showing one would invent a fact.
    _Detail('Date', formatFullDate(expense.spentOn)),
  ];
}

String _methodLabel(PaymentMethod method) => switch (method) {
  PaymentMethod.cash => 'Cash',
  PaymentMethod.transfer => 'Transfer',
  PaymentMethod.pos => 'POS',
  PaymentMethod.credit => 'Credit',
};

String _categoryLabel(ExpenseCategory category) => switch (category) {
  ExpenseCategory.delivery => 'Delivery',
  ExpenseCategory.stock => 'Stock',
  ExpenseCategory.rent => 'Rent',
  ExpenseCategory.transport => 'Transport',
  ExpenseCategory.other => 'Other',
};

/// One labelled line: the label left, the value right.
class _Detail extends StatelessWidget {
  const _Detail(this.label, this.value, {this.struck, this.color});

  final String label;
  final String value;

  /// A previous figure shown struck through beside [value].
  final String? struck;

  final Color? color;

  @override
  Widget build(BuildContext context) {
    return MergeSemantics(
      child: Container(
        constraints: const BoxConstraints(minHeight: 44),
        padding: const EdgeInsets.symmetric(vertical: AppShape.gapSm),
        decoration: const BoxDecoration(
          border: Border(bottom: BorderSide(color: AppColors.divider)),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(width: 96, child: Text(label, style: AppText.fieldLabel)),
            const SizedBox(width: AppShape.gapMd),
            Expanded(
              child: Wrap(
                alignment: WrapAlignment.end,
                spacing: AppShape.gapSm,
                children: [
                  if (struck != null)
                    Text(
                      struck!,
                      style: AppText.caption.copyWith(
                        decoration: TextDecoration.lineThrough,
                      ),
                    ),
                  Text(
                    value,
                    textAlign: TextAlign.end,
                    style: AppText.style(
                      FontWeight.w700,
                      14,
                      color ?? AppColors.textPrimary,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SyncStatus extends StatelessWidget {
  const _SyncStatus({required this.synced});

  final bool synced;

  @override
  Widget build(BuildContext context) {
    return MergeSemantics(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: AppShape.gapSm),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(width: 96, child: Text('Sync', style: AppText.fieldLabel)),
            const SizedBox(width: AppShape.gapMd),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        synced
                            ? Icons.cloud_done_outlined
                            : Icons.cloud_upload_outlined,
                        size: 16,
                        color: synced
                            ? AppColors.positive
                            : AppColors.placeholder,
                      ),
                      const SizedBox(width: 6),
                      Text(
                        synced ? 'Synced' : 'Not synced yet',
                        style: AppText.style(
                          FontWeight.w700,
                          14,
                          AppColors.textPrimary,
                        ),
                      ),
                    ],
                  ),
                  if (!synced) ...[
                    const SizedBox(height: 2),
                    Text(
                      'Saved on this device. It uploads by itself '
                      'when the device is online.',
                      textAlign: TextAlign.end,
                      style: AppText.caption,
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
