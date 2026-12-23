import 'package:flutter/material.dart';

import '../theme/tokens.dart';

/// One option in a short list where only one can be picked.
class ChoicePill extends StatelessWidget {
  const ChoicePill({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      selected: selected,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(100),
        child: Container(
          constraints: const BoxConstraints(minHeight: 44),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          decoration: BoxDecoration(
            color: selected ? AppColors.textPrimary : AppColors.inputBg,
            borderRadius: BorderRadius.circular(100),
          ),
          child: Text(
            label,
            style: AppText.style(
              FontWeight.w700,
              13,
              selected ? AppColors.appBg : AppColors.textSecondary,
            ),
          ),
        ),
      ),
    );
  }
}

/// What is wrong with a sheet, said inside it. A toast would show underneath
/// the sheet, where the keyboard hides it.
class SheetError extends StatelessWidget {
  const SheetError(this.message, {super.key});

  final String message;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      liveRegion: true,
      child: Text(
        '⚠ $message',
        style: AppText.style(FontWeight.w700, 12, AppColors.negative),
      ),
    );
  }
}
