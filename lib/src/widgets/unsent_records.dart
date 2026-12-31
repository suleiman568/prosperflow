import 'package:flutter/material.dart';

import '../data/app_scope.dart';
import '../data/data_store.dart';
import '../theme/tokens.dart';
import '../utils/plural.dart';
import 'app_card.dart';
import 'primary_button.dart';
import 'stuck_sheet.dart';
import 'sync_widgets.dart';

/// "3 sales", or "2 changes" when no sale is among them.
String _countOf({required int sales, required int changes}) =>
    sales > 0 ? countNoun(sales, 'sale') : countNoun(changes, 'change');

/// Said wherever records stay on the phone: removing the app is the one thing
/// left that would lose them.
const _keepTheApp = "Don't uninstall the app before that.";

/// Asks before signing out while records are not backed up. True to sign out.
///
/// It warns rather than forbids. A refused record or an ended sign-in can't be
/// backed up from here, and signing out no longer loses anything: the records
/// stay on the phone for this account.
Future<bool> confirmSignOutUnsent(BuildContext context) async =>
    await showDialog<bool>(
      context: context,
      builder: (_) => const _SignOutUnsentDialog(),
    ) ??
    false;

class _SignOutUnsentDialog extends StatefulWidget {
  const _SignOutUnsentDialog();

  @override
  State<_SignOutUnsentDialog> createState() => _SignOutUnsentDialogState();
}

class _SignOutUnsentDialogState extends State<_SignOutUnsentDialog> {
  bool _busy = false;

  /// How the last attempt went wrong, or null.
  String? _problem;

  Future<void> _backUp() async {
    final sync = AppScope.syncOf(context);
    if (!sync.state.online) {
      setState(() => _problem = 'No internet. Connect, then try again.');
      return;
    }
    setState(() {
      _busy = true;
      _problem = null;
    });
    final result = await sync.syncNow();
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (result.signedOut) {
        _problem =
            'Your sign-in has ended, so nothing can be sent. Sign out, then '
            'sign in to this same account to back up.';
      } else if (sync.state.hasPending) {
        _problem = "The backup didn't finish. Try again.";
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return SyncStateBuilder(
      builder: (context, state) {
        final done = !state.hasPending && !state.hasStuck;
        final problem = _problem;
        final note = AppText.style(FontWeight.w700, 12, AppColors.credit);
        return AlertDialog(
          backgroundColor: AppColors.surface,
          scrollable: true,
          title: Text(
            done
                ? '✅ Everything is backed up'
                : '${_countOf(sales: state.unsentSales, changes: state.pendingTotal + state.stuckTotal)} '
                      'not backed up',
            style: AppText.screenTitle,
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (done)
                Text(
                  "You'll need to sign in again to use ProsperFlow.",
                  style: AppText.dialogBody,
                )
              else ...[
                Text(
                  'Only this device has them. If you sign out, they stay here '
                  'until you sign in to this same account again. $_keepTheApp',
                  style: AppText.dialogBody,
                ),
                if (!state.online) ...[
                  const SizedBox(height: AppShape.gapMd),
                  Text(
                    '📴 You are offline. Signing in again needs internet, so '
                    'you could not sell until then.',
                    style: note,
                  ),
                ],
                if (state.hasStuck) ...[
                  const SizedBox(height: AppShape.gapMd),
                  Text(
                    '⚠ The server refused '
                    '${countNoun(state.stuckTotal, 'change')}. Trying again '
                    'may not help. Take a photo of the list and show it to '
                    'whoever gave you ProsperFlow.',
                    style: note,
                  ),
                  TextButton(
                    onPressed: _busy ? null : () => showStuckSheet(context),
                    child: Text(
                      'See what was refused',
                      style: AppText.style(
                        FontWeight.w700,
                        13,
                        AppColors.transfer,
                      ),
                    ),
                  ),
                ],
                if (problem != null) ...[
                  const SizedBox(height: AppShape.gapMd),
                  Semantics(
                    liveRegion: true,
                    child: Text(
                      '⚠ $problem',
                      style: AppText.style(
                        FontWeight.w700,
                        12,
                        AppColors.negative,
                      ),
                    ),
                  ),
                ],
              ],
              const SizedBox(height: 18),
              if (state.hasPending)
                PrimaryButton(
                  label: 'Back up now',
                  icon: Icons.sync_rounded,
                  busy: _busy,
                  onPressed: _backUp,
                )
              else
                PrimaryButton(
                  label: 'Stay signed in',
                  onPressed: () => Navigator.of(context).pop(false),
                ),
              const SizedBox(height: AppShape.gapSm),
              if (state.hasPending)
                TextButton(
                  onPressed: () => Navigator.of(context).pop(false),
                  child: Text(
                    'Stay signed in',
                    style: AppText.style(
                      FontWeight.w700,
                      14,
                      AppColors.textPrimary,
                    ),
                  ),
                ),
              TextButton(
                onPressed: _busy ? null : () => Navigator.of(context).pop(true),
                child: Text(
                  done ? 'Sign out' : 'Sign out anyway',
                  style: AppText.style(FontWeight.w700, 14, AppColors.negative),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// Asks before another account takes over a phone that still holds somebody's
/// unsent records. True to go ahead, and at once when there are none.
///
/// Going ahead is allowed, because the first account may be one nobody can get
/// into any more. The records are set aside, not cleared.
Future<bool> confirmOtherShop(
  BuildContext context,
  DataStore store, {
  required String? signedInAs,
}) async {
  final others = [
    for (final records in await store.unsentOnPhone())
      if (!records.setAside && records.traderId != signedInAs) records,
  ];
  if (others.isEmpty || !context.mounted) return others.isEmpty;
  final goAhead = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (context) => AlertDialog(
      backgroundColor: AppColors.surface,
      scrollable: true,
      title: Text(
        'This device has records from another account',
        style: AppText.screenTitle,
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final records in others)
            Padding(
              padding: const EdgeInsets.only(bottom: AppShape.gapSm),
              child: Text(_line(records), style: AppText.cardTitle),
            ),
          Text(
            'It is best to sign in to that account first and back them up. If '
            'you carry on, they stay safe on this device and come back when '
            'that account signs in here. $_keepTheApp',
            style: AppText.dialogBody,
          ),
          const SizedBox(height: 18),
          PrimaryButton(
            label: 'Go back',
            icon: Icons.arrow_back_rounded,
            onPressed: () => Navigator.of(context).pop(false),
          ),
          const SizedBox(height: AppShape.gapSm),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(
              'Use this account anyway',
              style: AppText.style(FontWeight.w700, 14, AppColors.textPrimary),
            ),
          ),
        ],
      ),
    ),
  );
  return goAhead ?? false;
}

String _line(UnsentRecords records) =>
    '${records.shopName == null ? '' : '${records.shopName}: '}'
    '${_countOf(sales: records.sales, changes: records.changes)} '
    'not backed up';

/// On the sign-in screen: whose records are waiting on this phone, and what to
/// do about them. Nothing at all when everything is backed up.
class UnsentNotice extends StatefulWidget {
  const UnsentNotice({super.key});

  @override
  State<UnsentNotice> createState() => _UnsentNoticeState();
}

class _UnsentNoticeState extends State<UnsentNotice> {
  Future<List<UnsentRecords>>? _unsent;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _unsent ??= AppScope.of(context).unsentOnPhone();
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<List<UnsentRecords>>(
      future: _unsent,
      builder: (context, snapshot) {
        final unsent = snapshot.data ?? const <UnsentRecords>[];
        if (unsent.isEmpty) return const SizedBox.shrink();
        return Padding(
          padding: const EdgeInsets.only(bottom: AppShape.gapLg),
          child: AppCard.tinted(
            color: AppColors.creditTint,
            borderColor: AppColors.creditBorder,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final records in unsent)
                  Padding(
                    padding: const EdgeInsets.only(bottom: AppShape.gapXs),
                    child: Text(
                      '⚠ ${_line(records)}',
                      style: AppText.style(
                        FontWeight.w700,
                        13,
                        AppColors.credit,
                      ),
                    ),
                  ),
                Text(
                  'They are safe on this device. Sign in to the account '
                  'that made them to back them up. $_keepTheApp Forgot the password? Ask '
                  'whoever gave you ProsperFlow.',
                  style: AppText.style(
                    FontWeight.w600,
                    12,
                    AppColors.textPrimary,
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
