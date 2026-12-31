import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/app_scope.dart';
import '../data/models.dart';
import '../sync/sync_backend.dart' show TraderChanged;
import '../theme/tokens.dart';
import '../utils/haptics.dart';
import '../widgets/app_toast.dart';
import '../widgets/password_input.dart';
import 'manager_lock.dart';
import 'manager_pin.dart';

/// Asks for the manager PIN if this phone needs it, and answers whether to go
/// ahead. Call before anything only a manager may do.
///
/// Goes straight through when no PIN has been set, or when it was entered in
/// the last few minutes. Call it again after a confirmation or a form, right
/// before the change: either can sit open for longer than the lock does.
///
/// [canReset] false leaves "Forgot PIN?" out of the box, for a caller that is
/// itself about to change the PIN.
Future<bool> requireManager(
  BuildContext context, {
  bool canReset = true,
}) async {
  final store = AppScope.of(context);
  // Asked first: a PIN landing between the two reads is then still seen.
  final known = await store.managerPinKnown();
  final pinHash = await store.watchManagerPinHash().first;
  if (!context.mounted) return false;
  if (pinHash == null) {
    // No PIN on a phone that has never asked the server may only mean it has
    // not arrived. Waiting is what stops a fresh sign-in, or an update made
    // offline, being a way around it.
    if (known) return true;
    showAppToast(
      context,
      '📴 Connect to the internet so this phone can check for a manager PIN, '
      'then try again',
    );
    return false;
  }
  final lock = ManagerLock.of(context);
  if (lock.pinHash == pinHash) return true;
  // Opened with a PIN that has since been changed.
  lock.lock();
  final answer = await showDialog<_PinAnswer>(
    context: context,
    builder: (_) => _EnterPinDialog(canReset: canReset),
  );
  if (answer == _PinAnswer.right) return true;
  if (answer == _PinAnswer.forgot && context.mounted) {
    return resetForgottenPin(context);
  }
  return false;
}

/// Replaces a forgotten PIN after checking the account password, which the
/// manager has and staff should not. Needs internet. True once a new PIN is
/// set.
Future<bool> resetForgottenPin(BuildContext context) async {
  final proved = await showDialog<bool>(
    context: context,
    builder: (_) => const _AccountPasswordDialog(),
  );
  if (proved != true || !context.mounted) return false;
  final now = await latestManagerPin(context);
  if (now == null || !context.mounted) return false;
  return chooseManagerPin(context, replacing: now.hash);
}

/// Asks the server for the manager PIN before it is set, changed or turned
/// off, and answers its hash. Null, having said why, when it can't be asked.
///
/// The PIN on this phone may be an old one: made without asking, a change here
/// would replace the manager's newer PIN on every phone. Unlocking with the
/// PIN needs no internet; only this does.
Future<({String? hash})?> latestManagerPin(BuildContext context) async {
  final store = AppScope.of(context);
  final sync = AppScope.syncOf(context);
  final before = await store.watchManagerPinHash().first;
  if (!context.mounted) return null;

  var signedOut = false;
  if (sync.state.online) {
    try {
      await _whileWaiting(context, 'Checking the PIN…', sync.checkManagerPin);
      return (hash: await store.watchManagerPinHash().first);
    } catch (error) {
      signedOut = error is TraderChanged;
    }
  }

  final known = await store.managerPinKnown();
  if (!context.mounted) return null;
  await _tell(
    context,
    title: "📴 Can't do this yet",
    message: signedOut
        ? 'Your sign-in has ended. Sign out, sign in to this same account '
              'again, then try this.'
        : before != null
        ? 'Changing, resetting or turning off the PIN needs internet, so '
              'every phone gets the same one. The PIN you have now still '
              'works without internet.'
        : known
        ? 'Setting the PIN needs internet once, so every phone gets the same '
              'one. Until you set it, anyone using this phone can change '
              'prices, reduce stock, and edit or delete sales and expenses.'
        : 'This phone has not checked yet whether your shop has a PIN. '
              'Connect to the internet, then try again.',
  );
  return null;
}

/// Asks for a new PIN twice, puts it in place of the hash [replacing] on every
/// phone, and leaves this one unlocked. True once the server has it.
Future<bool> chooseManagerPin(
  BuildContext context, {
  required String? replacing,
}) async {
  final lock = ManagerLock.of(context);
  final pin = await showDialog<String>(
    context: context,
    builder: (_) => const _ChoosePinDialog(),
  );
  if (pin == null || !context.mounted) return false;
  final hash = hashManagerPin(pin);
  if (!await replaceManagerPin(context, from: replacing, to: hash)) {
    return false;
  }
  lock.unlock(hash);
  return true;
}

/// Puts the PIN hash [to] in place of [from], on the server and then here;
/// null turns the PIN off. False, having said why, unless the server has it.
Future<bool> replaceManagerPin(
  BuildContext context, {
  required String? from,
  required String? to,
}) async {
  final store = AppScope.of(context);
  final sync = AppScope.syncOf(context);
  final lock = ManagerLock.of(context);
  try {
    await _whileWaiting(context, 'Saving the PIN…', () async {
      await sync.replaceManagerPin(from: from, to: to);
      await store.saveManagerPinHash(to);
      await store.savePinAttempts(PinAttempts.none);
    });
    // A download already under way may still bring the old PIN; the one after
    // it puts that right.
    unawaited(sync.syncNow());
    return true;
  } on ManagerPinChanged {
    // Somebody else got there first, or an earlier try from here did after all.
    lock.lock();
    if (!context.mounted) return false;
    await _tell(
      context,
      title: 'The PIN was already changed',
      message:
          'If you tried to change it just now, your new PIN may already be '
          'on: try that one. If not, it was changed on another phone. Use the '
          'newest PIN.',
    );
  } catch (_) {
    if (!context.mounted) return false;
    await _tell(
      context,
      title: "⚠ Couldn't confirm the change",
      message:
          'The internet dropped. Until you are back online, the PIN may be the '
          'old one or the new one. Connect, then try again.',
    );
  }
  return false;
}

/// Runs [work] behind a box that can't be closed: it would go on with nobody
/// told how it ended.
Future<void> _whileWaiting(
  BuildContext context,
  String message,
  Future<void> Function() work,
) async {
  final navigator = Navigator.of(context, rootNavigator: true);
  unawaited(
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _WaitingDialog(message: message),
    ),
  );
  try {
    await work();
  } finally {
    if (navigator.mounted) navigator.pop();
  }
}

/// A message that stays until it is read.
Future<void> _tell(
  BuildContext context, {
  required String title,
  required String message,
}) => showDialog<void>(
  context: context,
  builder: (context) => AlertDialog(
    backgroundColor: AppColors.surface,
    scrollable: true,
    title: Text(title, style: AppText.screenTitle),
    content: Text(message, style: AppText.dialogBody),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: Text('OK', style: AppText.listTitle),
      ),
    ],
  ),
);

enum _PinAnswer { right, forgot }

class _EnterPinDialog extends StatefulWidget {
  const _EnterPinDialog({required this.canReset});

  final bool canReset;

  @override
  State<_EnterPinDialog> createState() => _EnterPinDialogState();
}

class _EnterPinDialogState extends State<_EnterPinDialog> {
  final _pin = TextEditingController();
  bool _checking = false;
  String? _error;

  @override
  void dispose() {
    _pin.dispose();
    super.dispose();
  }

  Future<void> _check() async {
    if (_checking || _pin.text.length != managerPinLength) return;
    _checking = true;
    final navigator = Navigator.of(context);
    final store = AppScope.of(context);
    final lock = ManagerLock.of(context);
    try {
      final attempts = await store.pinAttempts();
      final now = DateTime.now();
      final wait = pinWait(attempts, now);
      if (wait > Duration.zero) {
        _reject(_waitMessage(wait));
        return;
      }
      // Read now, not when the box opened: a sync may have brought a new PIN.
      final pinHash = await store.watchManagerPinHash().first;
      if (pinHash == null || checkManagerPin(_pin.text, pinHash)) {
        await store.savePinAttempts(PinAttempts.none);
        if (pinHash != null) lock.unlock(pinHash);
        if (mounted) navigator.pop(_PinAnswer.right);
        return;
      }
      final failed = PinAttempts(wrong: attempts.wrong + 1, lastWrongAt: now);
      await store.savePinAttempts(failed);
      final next = pinWait(failed, now);
      _reject(next > Duration.zero ? _waitMessage(next) : 'Wrong PIN');
    } finally {
      _checking = false;
    }
  }

  void _reject(String message) {
    if (!mounted) return;
    AppHaptics.warning();
    setState(() {
      _error = message;
      _pin.clear();
    });
  }

  static String _waitMessage(Duration wait) {
    final minutes = (wait.inSeconds / 60).ceil();
    return 'Too many wrong PINs. Try again in '
        '${minutes == 1 ? '1 minute' : '$minutes minutes'}.';
  }

  @override
  Widget build(BuildContext context) {
    return _ManagerDialog(
      title: 'Manager PIN',
      message: 'This needs the manager.',
      error: _error,
      field: _PinField(controller: _pin, onComplete: _check),
      extra: !widget.canReset
          ? null
          : TextButton(
              onPressed: () => Navigator.of(context).pop(_PinAnswer.forgot),
              child: Text(
                'Forgot PIN?',
                style: AppText.style(
                  FontWeight.w700,
                  13,
                  AppColors.textSecondary,
                ),
              ),
            ),
    );
  }
}

class _ChoosePinDialog extends StatefulWidget {
  const _ChoosePinDialog();

  @override
  State<_ChoosePinDialog> createState() => _ChoosePinDialogState();
}

class _ChoosePinDialogState extends State<_ChoosePinDialog> {
  final _pin = TextEditingController();
  String? _first;
  String? _error;

  @override
  void dispose() {
    _pin.dispose();
    super.dispose();
  }

  void _entered() {
    final typed = _pin.text;
    if (typed.length != managerPinLength) return;
    final first = _first;
    if (first == null) {
      setState(() {
        _first = typed;
        _error = null;
        _pin.clear();
      });
      return;
    }
    if (first != typed) {
      setState(() {
        _first = null;
        _error = "Those two PINs didn't match. Choose one again.";
        _pin.clear();
      });
      return;
    }
    Navigator.of(context).pop(typed);
  }

  @override
  Widget build(BuildContext context) {
    return _ManagerDialog(
      title: _first == null ? 'Choose a manager PIN' : 'Type it once more',
      message: _first == null
          ? '4 digits. Pick one your staff would not guess.'
          : 'The same 4 digits, to be sure.',
      error: _error,
      field: _PinField(controller: _pin, onComplete: _entered),
    );
  }
}

class _AccountPasswordDialog extends StatefulWidget {
  const _AccountPasswordDialog();

  @override
  State<_AccountPasswordDialog> createState() => _AccountPasswordDialogState();
}

class _AccountPasswordDialogState extends State<_AccountPasswordDialog> {
  final _password = TextEditingController();
  bool _checking = false;
  String? _error;

  @override
  void dispose() {
    _password.dispose();
    super.dispose();
  }

  Future<void> _check() async {
    if (_checking || _password.text.isEmpty) return;
    final navigator = Navigator.of(context);
    setState(() => _checking = true);
    final error = await AppScope.authOf(context).checkPassword(_password.text);
    if (!mounted) return;
    if (error == null) {
      navigator.pop(true);
      return;
    }
    setState(() {
      _checking = false;
      _error = error;
    });
  }

  @override
  Widget build(BuildContext context) {
    return _ManagerDialog(
      title: 'Forgot PIN',
      message:
          'Type the password you sign in to ProsperFlow with, then choose a '
          'new PIN. You need internet for this.',
      error: _error,
      field: PasswordInput(
        hint: 'Account password',
        controller: _password,
        textInputAction: TextInputAction.done,
      ),
      confirmLabel: _checking ? 'Checking…' : 'Continue',
      onConfirm: _checking ? null : _check,
    );
  }
}

class _WaitingDialog extends StatelessWidget {
  const _WaitingDialog({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      child: AlertDialog(
        backgroundColor: AppColors.surface,
        content: Row(
          children: [
            const SizedBox.square(
              dimension: 22,
              child: CircularProgressIndicator(strokeWidth: 3),
            ),
            const SizedBox(width: AppShape.gapLg),
            Expanded(child: Text(message, style: AppText.dialogBody)),
          ],
        ),
      ),
    );
  }
}

/// The look the three manager dialogs share.
class _ManagerDialog extends StatelessWidget {
  const _ManagerDialog({
    required this.title,
    required this.message,
    required this.field,
    this.error,
    this.extra,
    this.confirmLabel,
    this.onConfirm,
  });

  final String title;
  final String message;
  final Widget field;
  final String? error;
  final Widget? extra;
  final String? confirmLabel;
  final VoidCallback? onConfirm;

  @override
  Widget build(BuildContext context) {
    final error = this.error;
    final confirmLabel = this.confirmLabel;
    return AlertDialog(
      backgroundColor: AppColors.surface,
      scrollable: true,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppShape.cardRadius),
      ),
      title: Text(title, style: AppText.screenTitle),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(message, style: AppText.dialogBody),
          const SizedBox(height: AppShape.gapLg),
          field,
          if (error != null) ...[
            const SizedBox(height: AppShape.gapSm),
            Semantics(
              liveRegion: true,
              child: Text(
                error,
                style: AppText.style(FontWeight.w700, 12, AppColors.negative),
              ),
            ),
          ],
        ],
      ),
      actions: [
        ?extra,
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(
            'Cancel',
            style: AppText.style(FontWeight.w700, 13, AppColors.textSecondary),
          ),
        ),
        if (confirmLabel != null)
          TextButton(
            onPressed: onConfirm,
            child: Text(
              confirmLabel,
              style: AppText.style(FontWeight.w700, 13, AppColors.textPrimary),
            ),
          ),
      ],
    );
  }
}

/// Four hidden digits; acts by itself once the last one is typed.
class _PinField extends StatelessWidget {
  const _PinField({required this.controller, required this.onComplete});

  final TextEditingController controller;
  final VoidCallback onComplete;

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: controller,
      autofocus: true,
      obscureText: true,
      enableSuggestions: false,
      autocorrect: false,
      keyboardType: TextInputType.number,
      textAlign: TextAlign.center,
      inputFormatters: [
        FilteringTextInputFormatter.digitsOnly,
        LengthLimitingTextInputFormatter(managerPinLength),
      ],
      onChanged: (text) {
        if (text.length == managerPinLength) onComplete();
      },
      style: AppText.style(
        FontWeight.w800,
        24,
        AppColors.textPrimary,
      ).copyWith(letterSpacing: 12),
      cursorColor: AppColors.textPrimary,
      decoration: InputDecoration(
        filled: true,
        fillColor: AppColors.inputBg,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(AppShape.controlRadius),
          borderSide: BorderSide.none,
        ),
      ),
    );
  }
}
