import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../brand/brand_colors.dart';
import 'initials.dart';

/// The top of a receipt (Design A, "classic till slip"): the business's mark,
/// its name and its phone number, centred.
///
/// Pure black on white by design. The same widget is drawn into the WhatsApp
/// image and has to survive a 1-bit thermal print, so nothing here relies on
/// colour or on a grey that a printer would drop.
class ReceiptHeader extends StatelessWidget {
  const ReceiptHeader({super.key, required this.name, this.phone, this.logo});

  final String name;
  final String? phone;
  final Uint8List? logo;

  static const markSize = 48.0;

  @override
  Widget build(BuildContext context) {
    final phone = this.phone;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        ReceiptMark(name: name, logo: logo),
        const SizedBox(height: 10),
        Text(
          name,
          textAlign: TextAlign.center,
          style: const TextStyle(
            fontFamily: 'FamiljenGrotesk',
            fontWeight: FontWeight.w600,
            fontSize: 22,
            height: 1.15,
            letterSpacing: -0.2,
            color: BrandColors.ink,
          ),
        ),
        if (phone != null && phone.isNotEmpty) ...[
          const SizedBox(height: 4),
          Text(
            phone,
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontFamily: 'Inter',
              fontWeight: FontWeight.w500,
              fontSize: 13,
              color: BrandColors.ink,
              fontFeatures: [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ],
    );
  }
}

/// The business's logo in a circle, or its initials when there is none.
///
/// Deliberately never the ProsperFlow P: a receipt that wears our mark reads
/// as ours, not the trader's. Ours appears only in the "Powered by" line.
class ReceiptMark extends StatelessWidget {
  const ReceiptMark({super.key, required this.name, this.logo});

  final String name;
  final Uint8List? logo;

  @override
  Widget build(BuildContext context) {
    const size = ReceiptHeader.markSize;
    final logo = this.logo;
    if (logo != null) {
      return ClipOval(
        child: Image.memory(
          logo,
          width: size,
          height: size,
          fit: BoxFit.cover,
          gaplessPlayback: true,
          semanticLabel: '$name logo',
          // A logo that no longer decodes falls back to the initials rather
          // than leaving a hole at the top of the receipt.
          errorBuilder: (_, _, _) => _Initials(name: name),
        ),
      );
    }
    return _Initials(name: name);
  }
}

class _Initials extends StatelessWidget {
  const _Initials({required this.name});

  final String name;

  @override
  Widget build(BuildContext context) {
    const size = ReceiptHeader.markSize;
    final initials = businessInitials(name);
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(color: BrandColors.ink, width: 2.5),
      ),
      child: ExcludeSemantics(
        child: Text(
          initials,
          style: const TextStyle(
            fontFamily: 'FamiljenGrotesk',
            fontWeight: FontWeight.w600,
            fontSize: 19,
            height: 1,
            color: BrandColors.ink,
          ),
        ),
      ),
    );
  }
}
