import 'package:flutter/material.dart';

import '../data/app_scope.dart';
import '../sync/sync_engine.dart';
import '../theme/tokens.dart';
import '../utils/dates.dart';
import '../utils/naira.dart';
import '../utils/plural.dart';
import 'app_toast.dart';
import 'primary_button.dart';

/// Plain-language reason for a stuck change, from the code recorded with it.
String stuckReason(String code) {
  if (code == 'write_refused' || code == '42501') {
    return "Your account doesn't have permission to change this.";
  }
  if (code.startsWith('22') || code.startsWith('23')) {
    return 'The server rejected this value.';
  }
  return "This kept failing, and the server didn't say why.";
}

/// Opens the review sheet for changes the server would not take.
Future<void> showStuckSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: AppColors.surface,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
    ),
    builder: (_) => const StuckSheet(),
  );
}

/// Lists stuck changes with why each was refused, and lets the trader retry
/// them once whatever was wrong on the server has been fixed.
///
/// Retry is the only action. Nothing here discards a change: it is safe on the
/// phone either way, and the count stays visible until it is saved.
class StuckSheet extends StatefulWidget {
  const StuckSheet({super.key});

  @override
  State<StuckSheet> createState() => _StuckSheetState();
}

class _StuckSheetState extends State<StuckSheet> {
  /// The seq being retried, or -1 for "retry all"; null when idle.
  int? _busy;

  Future<void> _retry({int? seq}) async {
    if (_busy != null) return;
    final sync = AppScope.syncOf(context);
    setState(() => _busy = seq ?? -1);
    final result = await sync.retryStuck(seq: seq);
    if (!mounted) return;
    setState(() => _busy = null);
    // A retry that sent nothing still returns "not failed": offline, or
    // queued behind a sync already running. Only claim the save once the
    // outbox has nothing waiting.
    final after = sync.state;
    if (result.setAside > 0) {
      showAppToast(context, "⚠ Still couldn't save — the server refused it");
    } else if (result.failed) {
      showAppToast(context, "⚠ Backup didn't finish — will retry shortly");
    } else if (!after.online) {
      showAppToast(context, "📴 Offline — will save once you're back online");
    } else if (after.hasPending) {
      showAppToast(context, '🕓 Queued — will save shortly');
    } else {
      showAppToast(context, '✅ Saved to your account');
    }
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<List<StuckItem>>(
      stream: AppScope.syncOf(context).watchStuck(),
      builder: (context, snapshot) {
        final items = snapshot.data ?? const <StuckItem>[];
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 18, 20, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  "Couldn't save to your account",
                  style: AppText.screenTitle,
                ),
                const SizedBox(height: 6),
                Text(
                  'These are safe on this phone. They stay here until they '
                  'are saved.',
                  style: AppText.style(
                    FontWeight.w500,
                    13,
                    AppColors.textSecondary,
                  ),
                ),
                const SizedBox(height: AppShape.gapLg),
                if (snapshot.hasData && items.isEmpty)
                  // Only what this sheet knows. Whether everything is saved
                  // (online, nothing pending) is the status row's to say.
                  Text(
                    'Nothing stuck right now.',
                    style: AppText.style(
                      FontWeight.w700,
                      13,
                      AppColors.textSecondary,
                    ),
                  )
                else
                  Flexible(
                    child: ListView.separated(
                      shrinkWrap: true,
                      itemCount: items.length,
                      separatorBuilder: (_, _) =>
                          const SizedBox(height: AppShape.cardGap),
                      itemBuilder: (context, i) => _StuckTile(
                        item: items[i],
                        busy: _busy == items[i].seq || _busy == -1,
                        onRetry: _busy == null
                            ? () => _retry(seq: items[i].seq)
                            : null,
                      ),
                    ),
                  ),
                if (items.length > 1) ...[
                  const SizedBox(height: AppShape.gapLg),
                  PrimaryButton(
                    label: 'Retry all',
                    icon: Icons.refresh_rounded,
                    busy: _busy == -1,
                    onPressed: () => _retry(),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}

class _StuckTile extends StatelessWidget {
  const _StuckTile({
    required this.item,
    required this.busy,
    required this.onRetry,
  });

  final StuckItem item;
  final bool busy;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final amount = item.amount;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.creditTint,
        border: Border.all(color: AppColors.creditBorder),
        borderRadius: BorderRadius.circular(AppShape.cardRadius),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  item.title,
                  style: AppText.style(
                    FontWeight.w700,
                    14,
                    AppColors.textPrimary,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  [
                    if (amount != null) formatNaira(amount),
                    formatAgo(item.at),
                  ].join(' · '),
                  style: AppText.style(
                    FontWeight.w600,
                    12,
                    AppColors.textSecondary,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  stuckReason(item.errorCode),
                  style: AppText.style(FontWeight.w600, 12, AppColors.credit),
                ),
                if (item.blockedCount > 0) ...[
                  const SizedBox(height: 2),
                  Text(
                    '+ ${countNoun(item.blockedCount, 'change')} waiting on it',
                    style: AppText.style(
                      FontWeight.w500,
                      12,
                      AppColors.textSecondary,
                    ),
                  ),
                  // Each one by name: they go out when this one does, so
                  // Retry here is how they are retried too.
                  for (final waiting in item.blocked)
                    Padding(
                      padding: const EdgeInsets.only(left: 10, top: 2),
                      child: Text(
                        [
                          waiting.title,
                          if (waiting.amount != null)
                            formatNaira(waiting.amount!),
                        ].join(' · '),
                        style: AppText.style(
                          FontWeight.w600,
                          12,
                          AppColors.textSecondary,
                        ),
                      ),
                    ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 8),
          busy
              ? const Padding(
                  padding: EdgeInsets.all(12),
                  child: SizedBox.square(
                    dimension: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                )
              : TextButton(
                  onPressed: onRetry,
                  child: Text(
                    'Retry',
                    style: AppText.style(
                      FontWeight.w700,
                      13,
                      AppColors.textPrimary,
                    ),
                  ),
                ),
        ],
      ),
    );
  }
}
