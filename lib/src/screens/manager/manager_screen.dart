import 'package:flutter/material.dart';

import '../../data/app_scope.dart';
import '../../manager/manager_dialogs.dart';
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
    // Also the check for a phone whose PIN has not come down yet.
    if (!await requireManager(context) || !mounted) return;
    if (await chooseManagerPin(context)) _toast('✅ Manager PIN is on');
  }

  Future<void> _change() async {
    if (!await requireManager(context) || !mounted) return;
    if (await chooseManagerPin(context)) _toast('✅ Manager PIN changed');
  }

  Future<void> _forgot() async {
    if (await resetForgottenPin(context)) _toast('✅ Manager PIN changed');
  }

  Future<void> _turnOff() async {
    if (!await requireManager(context) || !mounted) return;
    final store = AppScope.of(context);
    final sure = await confirmDialog(
      context,
      title: 'Turn off the PIN?',
      message:
          'Anyone using your phones will be able to reduce stock, change '
          'prices, and edit or delete sales.',
      confirmLabel: 'Turn off',
      destructive: true,
    );
    if (!sure || !mounted || !await requireManager(context)) return;
    try {
      await store.saveManagerPinHash(null);
      _toast('Manager PIN is off');
    } catch (_) {
      _toast("⚠ Couldn't turn the PIN off. Please try again.");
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
                          'Delete a product',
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
                          'See prices, profit and stock history',
                        ],
                      ),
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
                      'phone has been online. It locks again 3 minutes after '
                      'you type it.'
                : 'Set one so only you can reduce stock, change prices, and '
                      'edit or delete sales. Keep your account password from '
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
