import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../../data/app_scope.dart';
import '../../receipts/receipt_header.dart';
import '../../theme/tokens.dart';
import '../../utils/haptics.dart';
import '../../widgets/app_card.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/filled_input.dart';
import '../../widgets/header_back_button.dart';
import '../../widgets/pressable.dart';
import '../../widgets/primary_button.dart';
import '../../widgets/screen_title.dart';

/// Picks a logo and returns its bytes, or null when the trader backs out.
typedef LogoPicker = Future<Uint8List?> Function();

/// Test seam: widget tests set this instead of opening the photo picker.
LogoPicker? debugLogoPicker;

Future<Uint8List?> _pickFromGallery() async {
  // Shrunk on the way in: a receipt prints the logo at 48 px, and a full
  // camera photo would bloat the database and the WhatsApp image for nothing.
  final file = await ImagePicker().pickImage(
    source: ImageSource.gallery,
    maxWidth: 512,
    maxHeight: 512,
    imageQuality: 85,
  );
  return file?.readAsBytes();
}

/// Test seam for [_recoverLostLogo].
LogoPicker? debugLostLogoRetriever;

/// A logo the trader picked just before Android closed the app.
///
/// Cheap phones short on memory can kill the app while the gallery is open.
/// The pick then has nowhere to return to, and Android holds it until it is
/// asked for — so the setup screen asks each time it opens.
Future<Uint8List?> _recoverLostLogo() async {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return null;
  final lost = await ImagePicker().retrieveLostData();
  return lost.file?.readAsBytes();
}

/// "Your business": the name, phone and logo printed at the top of every
/// receipt, with a live preview of that header.
class BusinessProfileScreen extends StatefulWidget {
  const BusinessProfileScreen({super.key});

  static const route = '/business-profile';

  /// Longest name that still fits on one or two lines of a 58 mm receipt.
  static const maxNameLength = 40;

  @override
  State<BusinessProfileScreen> createState() => _BusinessProfileScreenState();
}

class _BusinessProfileScreenState extends State<BusinessProfileScreen> {
  final _name = TextEditingController();
  final _phone = TextEditingController();
  Uint8List? _logo;
  bool _loaded = false;
  bool _saving = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_loaded) return;
    _loaded = true;
    _prefill();
  }

  Future<void> _prefill() async {
    final profile = await AppScope.of(context).watchBusinessProfile().first;
    if (!mounted) return;
    if (profile != null) {
      setState(() {
        _name.text = profile.name;
        _phone.text = profile.phone ?? '';
        _logo = profile.logo;
      });
    }
    // After the saved values, and separately: the picker answers on its own
    // time, and the saved details shouldn't wait on it.
    Uint8List? recovered;
    try {
      recovered = await (debugLostLogoRetriever ?? _recoverLostLogo)();
    } catch (_) {
      // Nothing to recover is the usual case; a failure here just means the
      // trader picks again.
    }
    if (!mounted || recovered == null) return;
    // Newer than what was saved: it was being picked when the app closed.
    // Shown, not saved, until the trader taps Save.
    setState(() => _logo = recovered);
  }

  @override
  void dispose() {
    _name.dispose();
    _phone.dispose();
    super.dispose();
  }

  Future<void> _pickLogo() async {
    try {
      final bytes = await (debugLogoPicker ?? _pickFromGallery)();
      if (bytes == null || !mounted) return;
      setState(() => _logo = bytes);
    } catch (_) {
      if (mounted) showAppToast(context, "⚠ Couldn't open that picture");
    }
  }

  Future<void> _save() async {
    if (_saving) return;
    final name = _name.text.trim();
    final phone = _phone.text.trim();
    if (name.isEmpty) {
      showAppToast(context, '⚠ Enter your business name');
      return;
    }
    if (name.length > BusinessProfileScreen.maxNameLength) {
      showAppToast(
        context,
        '⚠ Keep the name under ${BusinessProfileScreen.maxNameLength} '
        'letters so it fits on a receipt',
      );
      return;
    }
    setState(() => _saving = true);
    final navigator = Navigator.of(context);
    try {
      await AppScope.of(context).saveBusinessProfile(
        name: name,
        phone: phone.isEmpty ? null : phone,
        logo: _logo,
      );
    } catch (_) {
      if (mounted) {
        setState(() => _saving = false);
        AppHaptics.warning();
        showAppToast(context, "⚠ Couldn't save. Please try again.");
      }
      return;
    }
    if (!mounted) return;
    AppHaptics.success();
    showAppToast(context, '✅ Saved. Your receipts will show this.');
    if (navigator.canPop()) navigator.pop(true);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.appBg,
      body: SafeArea(
        child: Column(
          children: [
            const _Header(),
            Expanded(
              child: ListView(
                padding: AppShape.screenBody,
                children: [
                  Text(
                    'Customers see this at the top of every receipt.',
                    style: AppText.dialogBody,
                  ),
                  const SizedBox(height: AppShape.gapMd),
                  _Preview(name: _name, phone: _phone, logo: _logo),
                  const SizedBox(height: AppShape.gapLg + 4),
                  const _FieldLabel('BUSINESS NAME'),
                  FilledInput(
                    hint: 'e.g. Mama Ngozi Drinks',
                    controller: _name,
                    keyboardType: TextInputType.text,
                    textInputAction: TextInputAction.next,
                  ),
                  const SizedBox(height: AppShape.gapLg),
                  const _FieldLabel('PHONE NUMBER (OPTIONAL)'),
                  FilledInput(
                    hint: 'e.g. 0803 412 7781',
                    controller: _phone,
                    keyboardType: TextInputType.phone,
                    textInputAction: TextInputAction.done,
                  ),
                  const SizedBox(height: AppShape.gapLg),
                  const _FieldLabel('LOGO (OPTIONAL)'),
                  _LogoRow(
                    hasLogo: _logo != null,
                    onPick: _pickLogo,
                    onRemove: () => setState(() => _logo = null),
                  ),
                  const SizedBox(height: AppShape.gapSm),
                  Text(
                    'No logo? Your initials are used instead. The logo stays '
                    'on this phone; your name and number go to all your '
                    'phones.',
                    style: AppText.caption,
                  ),
                  const SizedBox(height: AppShape.gapLg + 8),
                  PrimaryButton(label: 'Save', onPressed: _save, busy: _saving),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header();

  @override
  Widget build(BuildContext context) {
    return Container(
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
              'Your business',
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }
}

/// The receipt header as it will print, updating as the trader types.
class _Preview extends StatelessWidget {
  const _Preview({required this.name, required this.phone, this.logo});

  final TextEditingController name;
  final TextEditingController phone;
  final Uint8List? logo;

  @override
  Widget build(BuildContext context) {
    return AppCard(
      padding: const EdgeInsets.fromLTRB(20, 22, 20, 20),
      child: ListenableBuilder(
        listenable: Listenable.merge([name, phone]),
        builder: (context, _) {
          final typed = name.text.trim();
          return Semantics(
            label: 'Receipt preview',
            child: ReceiptHeader(
              name: typed.isEmpty ? 'Your business name' : typed,
              phone: phone.text.trim(),
              logo: logo,
            ),
          );
        },
      ),
    );
  }
}

class _LogoRow extends StatelessWidget {
  const _LogoRow({
    required this.hasLogo,
    required this.onPick,
    required this.onRemove,
  });

  final bool hasLogo;
  final VoidCallback onPick;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: _OutlineButton(
            icon: Icons.image_outlined,
            label: hasLogo ? 'Change logo' : 'Add logo',
            onTap: onPick,
          ),
        ),
        if (hasLogo) ...[
          const SizedBox(width: AppShape.gapMd),
          Expanded(
            child: _OutlineButton(
              icon: Icons.close_rounded,
              label: 'Remove logo',
              onTap: onRemove,
            ),
          ),
        ],
      ],
    );
  }
}

class _OutlineButton extends StatelessWidget {
  const _OutlineButton({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Pressable(
      onTap: onTap,
      semanticLabel: label,
      child: Container(
        height: 48,
        decoration: BoxDecoration(
          color: AppColors.inputBg,
          borderRadius: BorderRadius.circular(AppShape.controlRadius),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 18, color: AppColors.textPrimary),
            const SizedBox(width: AppShape.gapSm),
            Flexible(
              child: Text(
                label,
                overflow: TextOverflow.ellipsis,
                style: AppText.listTitle,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _FieldLabel extends StatelessWidget {
  const _FieldLabel(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Text(text, style: AppText.fieldLabel),
    );
  }
}
