import 'package:flutter/material.dart';

import '../data/app_scope.dart';
import '../data/data_store.dart';
import '../sync/sync_engine.dart';
import '../theme/tokens.dart';
import '../utils/dates.dart';
import '../utils/plural.dart';
import 'app_card.dart';
import 'app_toast.dart';
import 'stuck_sheet.dart';

/// Rebuilds [builder] whenever the sync state changes.
///
/// Scoped on purpose: several parts of a screen depend on sync — the figures,
/// an alert, a banner — and wrapping each one keeps a restore's per-page
/// updates from rebuilding the whole screen for every page that lands.
class SyncStateBuilder extends StatelessWidget {
  const SyncStateBuilder({super.key, required this.builder});

  final Widget Function(BuildContext context, SyncState state) builder;

  @override
  Widget build(BuildContext context) {
    final sync = AppScope.syncOf(context);
    return StreamBuilder<SyncState>(
      stream: sync.watchState(),
      // The engine's current value stands in until the stream delivers, so
      // nothing renders a frame of "not restoring" before the truth arrives.
      builder: (context, snapshot) =>
          builder(context, snapshot.data ?? sync.state),
    );
  }
}

/// Gray strip under the app bar when offline (handoff §6):
/// "📴 Offline — sales save on your phone". Calm gray, never red.
class OfflinePill extends StatelessWidget {
  const OfflinePill({super.key, required this.state});

  final SyncState state;

  @override
  Widget build(BuildContext context) {
    if (state.online) return const SizedBox.shrink();
    return Container(
      width: double.infinity,
      color: AppColors.offlineBg,
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 7),
      child: Text(
        '📴 Offline — sales save on your phone',
        textAlign: TextAlign.center,
        style: AppText.style(FontWeight.w600, 12, AppColors.offlineFg),
      ),
    );
  }
}

/// Gray strip over a screen of totals or stock when they may not be the whole
/// shop's: this phone is offline, or has not heard from the server lately.
class TotalsNotice extends StatelessWidget {
  const TotalsNotice({super.key, this.what = 'sales'});

  /// What other devices record that this screen adds up.
  final String what;

  @override
  Widget build(BuildContext context) => Column(
    children: [_behind(), if (what != 'expenses') const _ArrivingNotice()],
  );

  Widget _behind() => SyncStateBuilder(
    builder: (context, state) {
      if (state.online && !state.behind) return const SizedBox.shrink();
      final waiting = state.unsentSales;
      final sales = countNoun(waiting, 'sale');
      final String lead;
      if (!state.online) {
        // Says they are safe, or a worried seller records them again.
        lead = waiting > 0
            ? '📴 Offline. $sales saved on this phone.'
            : '📴 Offline. Sales save on this phone.';
      } else if (state.signInEnded) {
        lead = '⚠ Sign-in ended. Sign out, then sign in again.';
      } else {
        lead = waiting > 0
            ? '⚠ Not up to date yet. $sales waiting to back up.'
            : '⚠ Not up to date yet.';
      }
      return _NoticeBand(
        lead: lead,
        detail: "Other devices' $what may be missing here.",
      );
    },
  );
}

/// Says that a sale with many products is only partly here, so the totals are
/// too low for now. Nothing when all of them are.
class _ArrivingNotice extends StatefulWidget {
  const _ArrivingNotice();

  @override
  State<_ArrivingNotice> createState() => _ArrivingNoticeState();
}

class _ArrivingNoticeState extends State<_ArrivingNotice> {
  DataStore? _store;
  Stream<int>? _arriving;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final store = AppScope.of(context);
    if (identical(store, _store)) return;
    _store = store;
    _arriving = store.watchArriving();
  }

  @override
  Widget build(BuildContext context) => StreamBuilder<int>(
    stream: _arriving,
    builder: (context, snapshot) {
      final sales = snapshot.data ?? 0;
      if (sales == 0) return const SizedBox.shrink();
      return _NoticeBand(
        lead:
            '⏳ ${countNoun(sales, 'sale')} '
            '${sales == 1 ? 'is' : 'are'} still arriving from another phone.',
        detail: 'Totals can change until all of it is here.',
      );
    },
  );
}

class _NoticeBand extends StatelessWidget {
  const _NoticeBand({required this.lead, required this.detail});

  final String lead;
  final String detail;

  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    color: AppColors.offlineBg,
    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 7),
    child: Text.rich(
      TextSpan(
        text: lead,
        style: AppText.style(FontWeight.w700, 12, AppColors.textPrimary),
        children: [
          TextSpan(
            text: '\n$detail',
            style: AppText.style(FontWeight.w600, 12, AppColors.offlineFg),
          ),
        ],
      ),
      textAlign: TextAlign.center,
    ),
  );
}

/// Dashboard sync status row: "✅ Backed up 2 min ago" (green tint) ↔
/// "🕓 3 sales waiting to sync" (gray tint). Tapping triggers manual sync —
/// except when changes are stuck (warning tint), where it opens the review
/// sheet instead.
class SyncStatusRow extends StatelessWidget {
  const SyncStatusRow({super.key, required this.state});

  final SyncState state;

  @override
  Widget build(BuildContext context) {
    // Green is reserved for "your work is safe on the server". A restore in
    // flight has not earned it yet, so it takes the calm gray too.
    final pendingOrOffline =
        !state.online || state.hasPending || state.restoring || state.behind;
    // Stuck outranks everything but a restore: it is the one state the
    // trader has to act on, and waiting will not clear it.
    final stuck = state.hasStuck && !state.restoring;
    final String text;
    if (stuck) {
      final n = state.stuckSales;
      text = n > 0
          ? "⚠ ${countNoun(n, 'sale')} couldn't be saved to your account. "
                'Tap to review.'
          : "⚠ Some changes couldn't be saved to your account. Tap to review.";
    } else if (state.restoring) {
      // Ahead of everything else: until the ledger is here, what is queued or
      // when it last backed up is not the question the trader is asking.
      if (!state.online) {
        text = '📴 Offline — your data comes back when you are';
      } else {
        final n = state.restoredRows;
        text = n > 0
            ? '⏳ Restoring your data — ${countNoun(n, 'item')} so far'
            : '⏳ Restoring your data…';
      }
    } else if (state.hasPending) {
      final n = state.pendingSales;
      text = n > 0
          ? '🕓 ${countNoun(n, 'sale')} waiting to sync'
          : '🕓 Changes waiting to sync';
    } else if (!state.online) {
      text = '📴 Offline — sales save on your phone';
    } else if (state.behind) {
      text = state.lastSyncAt == null
          ? '🕓 Not up to date yet'
          : '🕓 Last backed up ${formatAgo(state.lastSyncAt!)}';
    } else if (state.lastSyncAt != null) {
      text = '✅ Backed up ${formatAgo(state.lastSyncAt!)}';
    } else {
      text = '✅ Saved on this phone';
    }
    final fg = stuck
        ? AppColors.credit
        : pendingOrOffline
        ? AppColors.offlineFg
        : AppColors.positive;
    final bg = stuck
        ? AppColors.creditTint
        : pendingOrOffline
        ? AppColors.offlineBg
        : AppColors.positiveTint;

    return AppCard.tinted(
      color: bg,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      onTap: () => stuck ? showStuckSheet(context) : runManualSync(context),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Flexible(
            child: Text(
              text,
              maxLines: stuck ? 2 : 1,
              overflow: TextOverflow.ellipsis,
              style: AppText.style(FontWeight.w700, 12, fg),
            ),
          ),
          Row(
            children: [
              Icon(
                stuck ? Icons.chevron_right_rounded : Icons.sync_rounded,
                size: 13,
                color: fg,
              ),
              if (!stuck) ...[
                const SizedBox(width: 3),
                Text('sync', style: AppText.style(FontWeight.w600, 11, fg)),
              ],
            ],
          ),
        ],
      ),
    );
  }
}

/// Wraps a scrollable in pull-to-refresh that runs a manual sync — the same
/// action (and toasts) as the header ↻ button, with the platform's standard
/// refresh spinner in the app's green.
///
/// A manual sync pushes pending local changes and then pulls down whatever
/// has changed elsewhere, so on a phone waiting to be restored this gesture is
/// also what fetches the ledger. The wording stays "sync/back up now" because
/// backing up is what a trader is usually reaching for.
class PullToSync extends StatelessWidget {
  const PullToSync({super.key, required this.child, this.onRefresh});

  final Widget child;

  /// Extra work to run alongside the manual sync. Used from the error panel
  /// to re-subscribe the failed stream (the same reset the "Try again" button
  /// does) — a pull there must recover the screen, not just back up pending
  /// changes.
  ///
  /// It runs *after* the sync, on purpose: [runManualSync] shows its
  /// completion toast via this [context], and a reset that re-keys the
  /// enclosing `StreamBuilder` would unmount that context first — dropping the
  /// toast. Syncing first keeps the context alive for the toast, then the
  /// reset recovers the view.
  final VoidCallback? onRefresh;

  @override
  Widget build(BuildContext context) {
    return RefreshIndicator(
      color: AppColors.textPrimary,
      onRefresh: () async {
        await runManualSync(context);
        onRefresh?.call();
      },
      child: child,
    );
  }
}

/// Makes non-scrolling content (an empty or error panel) fill the viewport so
/// it can still be pulled down to sync — [RefreshIndicator] needs a scrollable
/// child that can overscroll, which a bare centered panel isn't. Wrap this in
/// [PullToSync] to make those states refreshable, which is exactly when a user
/// most wants to retry a sync.
class RefreshableViewport extends StatelessWidget {
  const RefreshableViewport({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: constraints.maxHeight),
          child: child,
        ),
      ),
    );
  }
}

/// Manual sync with the design's toasts (handoff §6).
Future<void> runManualSync(BuildContext context) async {
  final engine = AppScope.syncOf(context);
  if (!engine.state.online) {
    showAppToast(context, '📴 No connection — will back up when online');
    return;
  }
  final result = await engine.syncNow();
  if (!context.mounted) return;
  // A sync can succeed while setting changes aside, and changes set aside
  // earlier stay put: neither is a complete backup.
  final stuck = engine.state.stuckTotal > 0
      ? engine.state.stuckTotal
      : result.setAside;
  if (result.signedOut) {
    showAppToast(
      context,
      '⚠ Not backed up. Your sign-in has ended: sign out, then sign in to the '
      'same account',
    );
  } else if (result.failed) {
    showAppToast(context, '⚠ Backup didn\'t finish — will retry shortly');
  } else if (stuck > 0) {
    showAppToast(
      context,
      "⚠ ${countNoun(stuck, 'change')} couldn't be saved — "
      'tap the warning to review',
    );
  } else if (engine.state.hasPending) {
    showAppToast(context, '🕓 Still backing up. Check again in a moment');
  } else if (result.pushedSales > 0) {
    final n = result.pushedSales;
    showAppToast(context, '✅ ${countNoun(n, 'sale')} backed up');
  } else {
    showAppToast(context, '✅ Everything is backed up');
  }
}
