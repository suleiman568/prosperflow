import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../brand/brand_colors.dart';
import '../data/models.dart';
import '../utils/dates.dart';
import '../utils/naira.dart';
import '../utils/qty.dart';
import 'receipt_header.dart';

/// A whole receipt, Design A ("classic till slip").
///
/// Always [width] wide and never scaled by the phone's text size, so the
/// screen, the WhatsApp image and a future print all lay out identically:
/// the screen shrinks it to fit instead. Pure black on white so it survives
/// a photocopy, a 1-bit thermal print or a cracked screen in the sun. All
/// figures are tabular so amounts line up down the right edge.
class ReceiptView extends StatelessWidget {
  const ReceiptView({
    super.key,
    required this.receipt,
    required this.businessName,
    this.phone,
    this.logo,
  });

  final Receipt receipt;
  final String businessName;
  final String? phone;
  final Uint8List? logo;

  /// Logical width. At 3× this is a 1080 px image, WhatsApp's sharp size.
  static const width = 360.0;

  static const _hPad = 24.0;

  @override
  Widget build(BuildContext context) {
    final r = receipt;
    final customer = r.customerName;
    return MediaQuery(
      data: MediaQuery.of(context).copyWith(textScaler: TextScaler.noScaling),
      child: DefaultTextStyle(
        style: _Type.body,
        child: Container(
          width: width,
          color: Colors.white,
          padding: const EdgeInsets.fromLTRB(_hPad, 28, _hPad, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ReceiptHeader(name: businessName, phone: phone, logo: logo),
              const _Gap(18),
              const DashedRule(),
              const _Gap(12),
              _MetaRow(label: 'Receipt No.', value: r.number, strong: true),
              _MetaRow(label: 'Date', value: formatDayMonthYear(r.soldAt)),
              _MetaRow(label: 'Time', value: formatTime(r.soldAt)),
              if (customer != null && customer.isNotEmpty)
                _MetaRow(label: 'Customer', value: customer),
              const _Gap(12),
              const DashedRule(),
              const _Gap(10),
              const _ColumnHeads(),
              const _Gap(6),
              for (final line in r.lines) _LineRow(line: line),
              const _Gap(6),
              const DashedRule(),
              const _Gap(10),
              if (r.discount > 0) ...[
                _SumRow(label: 'Subtotal', amount: formatNaira(r.subtotal)),
                _SumRow(
                  label: 'Discount',
                  amount: '-${formatNaira(r.discount)}',
                ),
                const _Gap(8),
              ],
              _TotalBand(total: r.total),
              const _Gap(12),
              if (r.isCredit) ...[
                _SumRow(
                  label: r.amountPaid > 0
                      ? 'Paid now · ${paymentMethodLabel(r.paidNowMethod)}'
                      : 'Paid now',
                  amount: formatNaira(r.amountPaid),
                ),
                if (r.paidLater > 0)
                  _SumRow(
                    label: 'Paid since',
                    amount: formatNaira(r.paidLater),
                  ),
                const _Gap(8),
                _BalanceBox(balance: r.balance),
              ] else
                for (final MapEntry(key: method, value: amount)
                    in r.paidBy.entries)
                  if (amount > 0)
                    _SumRow(
                      label: 'Paid · ${paymentMethodLabel(method)}',
                      amount: formatNaira(amount),
                    ),
              const _Gap(18),
              const DashedRule(),
              const _Gap(14),
              const Text(
                'Thank you for your patronage!',
                textAlign: TextAlign.center,
                style: _Type.thanks,
              ),
              const _Gap(6),
              const Text(
                'Powered by ProsperFlow',
                textAlign: TextAlign.center,
                style: _Type.powered,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

abstract final class _Type {
  static const _tabular = [FontFeature.tabularFigures()];

  static const body = TextStyle(
    fontFamily: 'Inter',
    fontWeight: FontWeight.w500,
    fontSize: 13,
    height: 1.35,
    color: BrandColors.ink,
    fontFeatures: _tabular,
  );

  static final label = body.copyWith(fontWeight: FontWeight.w500);
  static final value = body.copyWith(fontWeight: FontWeight.w600);
  static final valueStrong = body.copyWith(
    fontWeight: FontWeight.w800,
    fontSize: 14,
  );

  static final head = body.copyWith(
    fontWeight: FontWeight.w700,
    fontSize: 10.5,
    letterSpacing: 0.9,
  );

  static final itemName = body.copyWith(
    fontWeight: FontWeight.w600,
    fontSize: 14,
    height: 1.25,
  );
  static final itemPrice = body.copyWith(fontSize: 12);
  static final amount = body.copyWith(
    fontWeight: FontWeight.w600,
    fontSize: 14,
  );

  static const thanks = TextStyle(
    fontFamily: 'FamiljenGrotesk',
    fontWeight: FontWeight.w600,
    fontSize: 15,
    color: BrandColors.ink,
  );

  /// Ink, not grey: a 1-bit printer turns a light grey into nothing.
  static const powered = TextStyle(
    fontFamily: 'Inter',
    fontWeight: FontWeight.w500,
    fontSize: 10.5,
    letterSpacing: 0.3,
    color: BrandColors.ink,
  );
}

class _Gap extends StatelessWidget {
  const _Gap(this.height);

  final double height;

  @override
  Widget build(BuildContext context) => SizedBox(height: height);
}

/// The torn-paper dashes of a till slip, in solid ink so they print.
class DashedRule extends StatelessWidget {
  const DashedRule({super.key});

  @override
  Widget build(BuildContext context) {
    return const SizedBox(
      height: 1.5,
      width: double.infinity,
      child: CustomPaint(painter: _DashPainter()),
    );
  }
}

class _DashPainter extends CustomPainter {
  const _DashPainter();

  static const _dash = 5.0;
  static const _gap = 4.0;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = BrandColors.ink
      ..strokeWidth = size.height;
    final y = size.height / 2;
    for (var x = 0.0; x < size.width; x += _dash + _gap) {
      final end = (x + _dash).clamp(0.0, size.width);
      canvas.drawLine(Offset(x, y), Offset(end, y), paint);
    }
  }

  @override
  bool shouldRepaint(_DashPainter oldDelegate) => false;
}

class _MetaRow extends StatelessWidget {
  const _MetaRow({
    required this.label,
    required this.value,
    this.strong = false,
  });

  final String label;
  final String value;
  final bool strong;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: _Type.label),
          const SizedBox(width: 16),
          Expanded(
            child: Text(
              value,
              textAlign: TextAlign.right,
              style: strong ? _Type.valueStrong : _Type.value,
            ),
          ),
        ],
      ),
    );
  }
}

const _qtyWidth = 44.0;
const _amountWidth = 96.0;

class _ColumnHeads extends StatelessWidget {
  const _ColumnHeads();

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        SizedBox(
          width: _qtyWidth,
          child: Text('QTY', style: _Type.head),
        ),
        Expanded(child: Text('ITEM', style: _Type.head)),
        SizedBox(
          width: _amountWidth,
          child: Text('AMOUNT', textAlign: TextAlign.right, style: _Type.head),
        ),
      ],
    );
  }
}

class _LineRow extends StatelessWidget {
  const _LineRow({required this.line});

  final ReceiptLine line;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: _qtyWidth,
            child: Text(formatQty(line.qty), style: _Type.itemName),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Wraps rather than cuts: "Peak Milk Powder 400g Refill"
                // is how the trader names it and how the customer checks it.
                Text(line.name, style: _Type.itemName),
                Text(
                  '@ ${formatNaira(line.shownPrice)}',
                  style: _Type.itemPrice,
                ),
              ],
            ),
          ),
          SizedBox(
            width: _amountWidth,
            child: Text(
              formatNaira(line.shownTotal),
              textAlign: TextAlign.right,
              style: _Type.amount,
            ),
          ),
        ],
      ),
    );
  }
}

class _SumRow extends StatelessWidget {
  const _SumRow({required this.label, required this.amount});

  final String label;
  final String amount;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          Expanded(child: Text(label, style: _Type.label)),
          Text(amount, style: _Type.value),
        ],
      ),
    );
  }
}

/// TOTAL, reversed out of a solid band: the one thing a customer glancing at
/// the receipt must find. Solid black prints on every printer and photocopier.
class _TotalBand extends StatelessWidget {
  const _TotalBand({required this.total});

  final int total;

  @override
  Widget build(BuildContext context) {
    return Container(
      color: BrandColors.ink,
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          const Text(
            'TOTAL',
            style: TextStyle(
              fontFamily: 'Inter',
              fontWeight: FontWeight.w800,
              fontSize: 14,
              letterSpacing: 1.2,
              color: Colors.white,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: FittedBox(
              alignment: Alignment.centerRight,
              fit: BoxFit.scaleDown,
              child: Text(
                formatNaira(total),
                style: const TextStyle(
                  fontFamily: 'FamiljenGrotesk',
                  fontWeight: FontWeight.w600,
                  fontSize: 30,
                  height: 1.1,
                  color: Colors.white,
                  fontFeatures: [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// What a credit customer still owes, boxed so it can't be missed or
/// mistaken for money already paid.
class _BalanceBox extends StatelessWidget {
  const _BalanceBox({required this.balance});

  final int balance;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        border: Border.all(color: BrandColors.ink, width: 2),
      ),
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
      child: Row(
        children: [
          Text(
            'BALANCE OWED',
            style: _Type.head.copyWith(
              fontSize: 12,
              fontWeight: FontWeight.w800,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: FittedBox(
              alignment: Alignment.centerRight,
              fit: BoxFit.scaleDown,
              child: Text(
                formatNaira(balance),
                style: const TextStyle(
                  fontFamily: 'FamiljenGrotesk',
                  fontWeight: FontWeight.w600,
                  fontSize: 22,
                  color: BrandColors.ink,
                  fontFeatures: [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
