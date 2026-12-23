import 'package:flutter/material.dart';

import '../theme/tokens.dart';

/// The app's delete confirmation dialog, shared by the swipe, long-press,
/// and overflow-menu paths.
Future<bool?> showDeleteConfirmDialog(
  BuildContext context, {
  required String title,
  required String message,
}) {
  return showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      backgroundColor: AppColors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppShape.cardRadius),
      ),
      title: Text(
        title,
        style: AppText.style(FontWeight.w800, 17, AppColors.textPrimary),
      ),
      content: Text(message, style: AppText.dialogBody),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: Text(
            'Cancel',
            style: AppText.style(FontWeight.w700, 13, AppColors.textSecondary),
          ),
        ),
        FilledButton(
          onPressed: () => Navigator.of(dialogContext).pop(true),
          style: FilledButton.styleFrom(
            backgroundColor: AppColors.negative,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(AppShape.controlRadius),
            ),
          ),
          child: Text(
            'Delete',
            style: AppText.style(FontWeight.w700, 13, Colors.white),
          ),
        ),
      ],
    ),
  );
}

/// Visible three-dot menu on a card offering Delete (and optionally Add stock
/// and Edit) —
/// the discoverable, mouse-friendly path (web/desktop) alongside swipe and
/// long-press.
class CardOverflowMenu extends StatelessWidget {
  const CardOverflowMenu({
    super.key,
    required this.title,
    required this.message,
    required this.onDelete,
    this.onEdit,
    this.onAddStock,
    this.onReduceStock,
    this.onStockHistory,
    this.guard,
  });

  /// Confirm-dialog title, e.g. 'Delete Palm Oil (25L)?'.
  final String title;

  /// Confirm-dialog body explaining the consequence.
  final String message;

  final Future<void> Function() onDelete;

  /// When set, the menu gains an Edit item above Delete.
  final VoidCallback? onEdit;

  /// When set, the menu gains an Add stock item at the top.
  final VoidCallback? onAddStock;

  /// When set, the menu gains a Reduce stock item under Add stock.
  final VoidCallback? onReduceStock;

  /// When set, the menu gains a Stock history item.
  final VoidCallback? onStockHistory;

  /// Asked before the delete confirmation and again after it; false stops
  /// there. Used for deletions that need the manager PIN.
  final Future<bool> Function(BuildContext context)? guard;

  @override
  Widget build(BuildContext context) {
    return PopupMenuButton<String>(
      tooltip: 'More',
      color: AppColors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppShape.controlRadius),
      ),
      onSelected: (value) async {
        if (value == 'edit') {
          onEdit?.call();
          return;
        }
        if (value == 'add-stock') {
          onAddStock?.call();
          return;
        }
        if (value == 'reduce-stock') {
          onReduceStock?.call();
          return;
        }
        if (value == 'stock-history') {
          onStockHistory?.call();
          return;
        }
        if (guard != null && !await guard!(context)) return;
        if (!context.mounted) return;
        final confirmed = await showDeleteConfirmDialog(
          context,
          title: title,
          message: message,
        );
        if (confirmed != true) return;
        if (guard != null && (!context.mounted || !await guard!(context))) {
          return;
        }
        await onDelete();
      },
      itemBuilder: (_) => [
        if (onAddStock != null)
          PopupMenuItem(
            value: 'add-stock',
            height: 40,
            child: Row(
              children: [
                const Icon(
                  Icons.add_box_rounded,
                  size: 16,
                  color: AppColors.positive,
                ),
                const SizedBox(width: 8),
                Text('Add stock', style: AppText.listTitle),
              ],
            ),
          ),
        if (onReduceStock != null)
          PopupMenuItem(
            value: 'reduce-stock',
            height: 40,
            child: Row(
              children: [
                const Icon(
                  Icons.indeterminate_check_box_rounded,
                  size: 16,
                  color: AppColors.credit,
                ),
                const SizedBox(width: 8),
                Text('Reduce stock', style: AppText.listTitle),
              ],
            ),
          ),
        if (onStockHistory != null)
          PopupMenuItem(
            value: 'stock-history',
            height: 40,
            child: Row(
              children: [
                const Icon(
                  Icons.history_rounded,
                  size: 16,
                  color: AppColors.textPrimary,
                ),
                const SizedBox(width: 8),
                Text('Stock history', style: AppText.listTitle),
              ],
            ),
          ),
        if (onEdit != null)
          PopupMenuItem(
            value: 'edit',
            height: 40,
            child: Row(
              children: [
                const Icon(
                  Icons.edit_rounded,
                  size: 16,
                  color: AppColors.textPrimary,
                ),
                const SizedBox(width: 8),
                Text('Edit', style: AppText.listTitle),
              ],
            ),
          ),
        PopupMenuItem(
          value: 'delete',
          height: 40,
          child: Row(
            children: [
              const Icon(
                Icons.delete_rounded,
                size: 16,
                color: AppColors.negative,
              ),
              const SizedBox(width: 8),
              Text(
                'Delete',
                style: AppText.style(FontWeight.w700, 13, AppColors.negative),
              ),
            ],
          ),
        ),
      ],
      // 44×44 hit area (touch guideline); the icon itself stays 18px.
      child: const SizedBox(
        width: 44,
        height: 44,
        child: Icon(Icons.more_vert, size: 18, color: AppColors.placeholder),
      ),
    );
  }
}

/// Swipe a card left — or long-press it — to delete it, with a confirmation
/// dialog in the app's design language. Long-press covers mouse-driven
/// platforms (web/desktop) where a swipe is awkward; on Android both work.
/// Used by the Products and Expenses lists; deletion is a soft delete in
/// the local store that syncs to Supabase like any update.
class DeletableCard extends StatelessWidget {
  const DeletableCard({
    super.key,
    required this.itemKey,
    required this.title,
    required this.message,
    required this.onDelete,
    required this.child,
    this.guard,
  });

  /// Stable identity for the dismissed row (the entity's id).
  final String itemKey;

  /// Dialog title, e.g. 'Delete Palm Oil (25L)?'.
  final String title;

  /// Dialog body explaining the consequence.
  final String message;

  final Future<void> Function() onDelete;
  final Widget child;

  /// See [CardOverflowMenu.guard].
  final Future<bool> Function(BuildContext context)? guard;

  Future<bool> _confirm(BuildContext context) async {
    if (guard != null && !await guard!(context)) return false;
    if (!context.mounted) return false;
    final confirmed = await showDeleteConfirmDialog(
      context,
      title: title,
      message: message,
    );
    if (confirmed != true) return false;
    // Again: the confirmation can outlast the manager's unlocked minutes.
    if (guard == null) return true;
    return context.mounted && await guard!(context);
  }

  Future<void> _longPressDelete(BuildContext context) async {
    if (await _confirm(context)) await onDelete();
  }

  @override
  Widget build(BuildContext context) {
    return Dismissible(
      key: ValueKey(itemKey),
      direction: DismissDirection.endToStart,
      confirmDismiss: (_) => _confirm(context),
      onDismissed: (_) => onDelete(),
      background: Container(
        alignment: Alignment.centerRight,
        padding: const EdgeInsets.only(right: 20),
        decoration: BoxDecoration(
          color: AppColors.negative,
          borderRadius: BorderRadius.circular(AppShape.cardRadius),
        ),
        child: const Icon(Icons.delete_rounded, size: 24, color: Colors.white),
      ),
      child: GestureDetector(
        onLongPress: () => _longPressDelete(context),
        child: child,
      ),
    );
  }
}
