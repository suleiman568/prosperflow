import 'package:flutter/material.dart';

import '../../data/app_scope.dart';
import '../../data/models.dart' show ManagerPinChanged;
import '../../manager/manager_dialogs.dart';
import '../../manager/manager_lock.dart';
import '../../theme/tokens.dart';
import '../../widgets/app_card.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/confirm_dialog.dart';
import '../../widgets/header_back_button.dart';
import '../../widgets/primary_button.dart';
import '../../widgets/screen_title.dart';

/// Manager mode: set, change or turn off the PIN, and see what it covers.
class ManagerScreen extends StatefulWidget {
  const ManagerScreen({super.key});

  static const route = '/manager';

  @override
  State<ManagerScreen> createState() => _ManagerScreenState();
}

class _ManagerScreenState extends State<ManagerScreen> {
  /// Made once: a stream built in `build` would resubscribe, and flash the
  /// wrong state, on every rebuild.
  Stream<String?>? _pin;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _pin ??= AppScope.of(context).watchManagerPinHash();
  }

  void _toast(String message) {
    if (mounted) showAppToast(context, message);
  }

  Future<void> _set() async {
    if (await _choose()) _toast('✅ Manager PIN is on');
  }

  Future<void> _change() async {
    if (await _choose()) _toast('✅ Manager PIN changed');
  }

  Future<bool> _choose() async {
    // The server first, so it is the newest PIN that is asked for.
    final now = await latestManagerPin(context);
    if (now == null || !mounted) return false;
    if (!await requireManager(context, canReset: false) || !mounted) {
      return false;
    }
    return chooseManagerPin(context, replacing: _proven(now.hash));
  }

  Future<void> _forgot() async {
    if (await resetForgottenPin(context)) _toast('✅ Manager PIN changed');
  }

  /// What a change may replace: the PIN that was typed, never just whichever
  /// one is on the phone by now.
  String? _proven(String? now) =>
      now == null ? null : ManagerLock.of(context).pinHash;

  Future<void> _turnOff() async {
    final now = await latestManagerPin(context);
    if (now == null || !mounted) return;
    if (!await requireManager(context, canReset: false) || !mounted) return;
    final sure = await confirmDialog(
      context,
      title: 'Turn off the PIN?',
      message:
          'Anyone using your phones will be able to reduce stock, change '
          'prices, edit or delete sales, and delete expenses.',
      confirmLabel: 'Turn off',
      destructive: true,
    );
    if (!sure || !mounted) return;
    if (!await requireManager(context, canReset: false) || !mounted) return;
    try {
      await replaceManagerPin(context, from: _proven(now.hash), to: null);
      _toast('Manager PIN is off');
    } on ManagerPinChanged {
      if (mounted) showPinChangedElsewhere(context);
    } catch (_) {
      _toast('⚠ $pinChangeUnclear');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.appBg,
      body: SafeArea(
        child: Column(
          children: [
            Container(
              decoration: const BoxDecoration(
                color: AppColors.surface,
                border: Border(bottom: BorderSide(color: AppColors.divider)),
              ),
              padding: const EdgeInsets.fromLTRB(8, 4, 20, 4),
              child: const Row(
                children: [
                  HeaderBackButton(),
                  Expanded(
                    child: ScreenTitle(
                      'Manager PIN',
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: StreamBuilder<String?>(
                stream: _pin,
                builder: (context, snapshot) {
                  if (snapshot.connectionState == ConnectionState.waiting) {
                    return const SizedBox.shrink();
                  }
                  final isOn = snapshot.data != null;
                  return ListView(
                    padding: AppShape.screenBody,
                    children: [
                      _Status(isOn: isOn),
                      const SizedBox(height: AppShape.cardGap),
                      const _Rules(
                        title: 'Needs the PIN',
                        icon: Icons.lock_rounded,
                        color: AppColors.credit,
                        lines: [
                          'Reduce stock',
                          'Change buying or selling prices',
                          'Edit or delete a sale',
                          'Delete a product or an expense',
                        ],
                      ),
                      const SizedBox(height: AppShape.cardGap),
                      const _Rules(
                        title: 'Open to staff',
                        icon: Icons.check_rounded,
                        color: AppColors.positive,
                        lines: [
                          'Record sales',
                          'Add stock and new products',
                          'Add expenses and mark credits as paid. The '
                              'history shows each one and which phone',
                          'See prices, profit and history',
                        ],
                      ),
                      const SizedBox(height: AppShape.cardGap),
                      const _PhoneName(),
                      const SizedBox(height: AppShape.cardGap),
                      const _CrashReports(),
                      const SizedBox(height: 22),
                      if (!isOn)
                        PrimaryButton(
                          label: 'Set a PIN',
                          icon: Icons.lock_rounded,
                          onPressed: _set,
                        )
                      else ...[
                        PrimaryButton(
                          label: 'Change PIN',
                          icon: Icons.lock_rounded,
                          onPressed: _change,
                        ),
                        const SizedBox(height: AppShape.gapSm),
                        _TextAction(label: 'Forgot PIN?', onTap: _forgot),
                        _TextAction(
                          label: 'Turn off PIN',
                          color: AppColors.negative,
                          onTap: _turnOff,
                        ),
                      ],
                    ],
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// What this phone is called in the history, so an entry says "Front counter"
/// rather than a code.
class _PhoneName extends StatefulWidget {
  const _PhoneName();

  @override
  State<_PhoneName> createState() => _PhoneNameState();
}

class _PhoneNameState extends State<_PhoneName> {
  Future<String>? _name;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _name ??= AppScope.of(context).phoneName();
  }

  Future<void> _rename() async {
    final store = AppScope.of(context);
    // Behind the PIN: a renamed phone would sign its entries as another.
    if (!await requireManager(context) || !mounted) return;
    final name = await showDialog<String>(
      context: context,
      builder: (_) => const _PhoneNameDialog(),
    );
    if (name == null || !mounted || !await requireManager(context)) return;
    await store.savePhoneName(name);
    if (!mounted) return;
    setState(() {
      _name = store.phoneName();
    });
    showAppToast(context, '✅ This phone is now "$name"');
  }

  @override
  Widget build(BuildContext context) {
    return AppCard(
      padding: const EdgeInsets.fromLTRB(16, 8, 4, 8),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('This phone in the history', style: AppText.cardMeta),
                const SizedBox(height: 2),
                FutureBuilder<String>(
                  future: _name,
                  builder: (_, snapshot) =>
                      Text(snapshot.data ?? '', style: AppText.cardTitle),
                ),
              ],
            ),
          ),
          TextButton(
            onPressed: _rename,
            style: TextButton.styleFrom(minimumSize: const Size(64, 44)),
            child: Text('Rename', style: AppText.listTitle),
          ),
        ],
      ),
    );
  }
}

/// Says whether this build reports crashes, and lets the owner prove it.
///
/// A build made without the Sentry key looks the same as one with it, and an
/// empty Sentry page looks the same as an app that never crashes.
class _CrashReports extends StatefulWidget {
  const _CrashReports();

  @override
  State<_CrashReports> createState() => _CrashReportsState();
}

class _CrashReportsState extends State<_CrashReports> {
  bool _sending = false;

  Future<void> _sendTest() async {
    if (_sending) return;
    final reporter = AppScope.reporterOf(context);
    if (!await requireManager(context) || !mounted || _sending) return;
    setState(() => _sending = true);
    try {
      await reporter.reportIssue('test_report');
      // Handed over, not delivered: offline, it waits on the phone.
      if (mounted) {
        showAppToast(context, 'Test report on its way. Check Sentry soon');
      }
    } catch (_) {
      if (mounted) {
        showAppToast(context, "⚠ Couldn't send the test. Please try again.");
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isOn = AppScope.reporterOf(context).isOn;
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            isOn ? 'Crash reports are on' : 'Crash reports are off',
            style: AppText.cardTitle,
          ),
          const SizedBox(height: AppShape.gapXs),
          Text(
            isOn
                ? 'If the app has a problem, ProsperFlow is told what broke. '
                      "Customers' names and amounts are left out."
                : 'This version of the app does not send any.',
            style: AppText.dialogBody,
          ),
          if (isOn)
            TextButton(
              onPressed: _sending ? null : _sendTest,
              style: TextButton.styleFrom(
                minimumSize: const Size(64, 44),
                padding: EdgeInsets.zero,
                alignment: Alignment.centerLeft,
              ),
              child: Text('Send test report', style: AppText.listTitle),
            ),
        ],
      ),
    );
  }
}

class _PhoneNameDialog extends StatefulWidget {
  const _PhoneNameDialog();

  @override
  State<_PhoneNameDialog> createState() => _PhoneNameDialogState();
}

class _PhoneNameDialogState extends State<_PhoneNameDialog> {
  final _name = TextEditingController();

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _save() {
    final name = _name.text.trim();
    if (name.isNotEmpty) Navigator.of(context).pop(name);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: AppColors.surface,
      scrollable: true,
      title: Text('Name this phone', style: AppText.screenTitle),
      content: TextField(
        controller: _name,
        autofocus: true,
        maxLength: 24,
        textCapitalization: TextCapitalization.sentences,
        onSubmitted: (_) => _save(),
        style: AppText.input,
        decoration: InputDecoration(
          hintText: 'Front counter',
          hintStyle: AppText.inputHint,
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(
            'Cancel',
            style: AppText.style(FontWeight.w700, 13, AppColors.textSecondary),
          ),
        ),
        TextButton(
          onPressed: _save,
          child: Text('Save', style: AppText.listTitle),
        ),
      ],
    );
  }
}

class _Status extends StatelessWidget {
  const _Status({required this.isOn});

  final bool isOn;

  @override
  Widget build(BuildContext context) {
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(isOn ? 'PIN is on' : 'PIN is off', style: AppText.cardTitle),
          const SizedBox(height: AppShape.gapXs),
          Text(
            isOn
                ? 'It works on every phone signed in to your account, once the '
                      'phone has been online. Typing it needs no internet; '
                      'changing it does. It locks again 3 minutes after you '
                      'type it.'
                : 'Set one (you need internet for this) so only you can reduce stock, change prices, and '
                      'edit or delete sales and expenses. Keep your account password from '
                      'staff too, because it can reset the PIN.',
            style: AppText.dialogBody,
          ),
        ],
      ),
    );
  }
}

class _Rules extends StatelessWidget {
  const _Rules({
    required this.title,
    required this.icon,
    required this.color,
    required this.lines,
  });

  final String title;
  final IconData icon;
  final Color color;
  final List<String> lines;

  @override
  Widget build(BuildContext context) {
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: AppText.sectionHeading),
          for (final line in lines) ...[
            const SizedBox(height: AppShape.gapSm),
            Row(
              children: [
                Icon(icon, size: 16, color: color),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    line,
                    style: AppText.style(
                      FontWeight.w600,
                      13,
                      AppColors.textPrimary,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _TextAction extends StatelessWidget {
  const _TextAction({
    required this.label,
    required this.onTap,
    this.color = AppColors.textSecondary,
  });

  final String label;
  final VoidCallback onTap;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return TextButton(
      onPressed: onTap,
      style: TextButton.styleFrom(minimumSize: const Size.fromHeight(44)),
      child: Text(label, style: AppText.style(FontWeight.w700, 13, color)),
    );
  }
}
