import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/app_scope.dart';
import '../data/models.dart';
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
Future<bool> requireManager(BuildContext context) async {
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
  if (ManagerLock.of(context).isUnlocked) return true;
  return askManagerPin(context, pinHash);
}

/// Shows the PIN dialog; a right PIN unlocks this phone for a few minutes.
Future<bool> askManagerPin(BuildContext context, String pinHash) async {
  final lock = ManagerLock.of(context);
  final answer = await showDialog<_PinAnswer>(
    context: context,
    builder: (_) => _EnterPinDialog(pinHash: pinHash),
  );
  if (answer == _PinAnswer.right) {
    lock.unlock();
    return true;
  }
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
  return chooseManagerPin(context);
}

/// Asks for a new PIN twice, saves it, and leaves this phone unlocked. True
/// once saved.
Future<bool> chooseManagerPin(BuildContext context) async {
  final lock = ManagerLock.of(context);
  final store = AppScope.of(context);
  final saved = await showDialog<bool>(
    context: context,
    builder: (_) => _ChoosePinDialog(
      onChosen: (pin) async {
        await store.saveManagerPinHash(hashManagerPin(pin));
        await store.savePinAttempts(PinAttempts.none);
      },
    ),
  );
  if (saved != true) return false;
  lock.unlock();
  return true;
}

enum _PinAnswer { right, forgot }

class _EnterPinDialog extends StatefulWidget {
  const _EnterPinDialog({required this.pinHash});

  final String pinHash;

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
    try {
      final attempts = await store.pinAttempts();
      final now = DateTime.now();
      final wait = pinWait(attempts, now);
      if (wait > Duration.zero) {
        _reject(_waitMessage(wait));
        return;
      }
      if (checkManagerPin(_pin.text, widget.pinHash)) {
        await store.savePinAttempts(PinAttempts.none);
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
      extra: TextButton(
        onPressed: () => Navigator.of(context).pop(_PinAnswer.forgot),
        child: Text(
          'Forgot PIN?',
          style: AppText.style(FontWeight.w700, 13, AppColors.textSecondary),
        ),
      ),
    );
  }
}

class _ChoosePinDialog extends StatefulWidget {
  const _ChoosePinDialog({required this.onChosen});

  final Future<void> Function(String pin) onChosen;

  @override
  State<_ChoosePinDialog> createState() => _ChoosePinDialogState();
}

class _ChoosePinDialogState extends State<_ChoosePinDialog> {
  final _pin = TextEditingController();
  String? _first;
  String? _error;
  bool _saving = false;

  @override
  void dispose() {
    _pin.dispose();
    super.dispose();
  }

  Future<void> _entered() async {
    final typed = _pin.text;
    if (_saving || typed.length != managerPinLength) return;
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
    _saving = true;
    final navigator = Navigator.of(context);
    try {
      await widget.onChosen(typed);
      if (mounted) navigator.pop(true);
    } catch (_) {
      _saving = false;
      if (!mounted) return;
      setState(() {
        _error = "Couldn't save the PIN. Please try again.";
        _pin.clear();
      });
    }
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
