import 'dart:typed_data';
import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../../data/app_scope.dart';
import '../../data/models.dart';
import '../../export/share_export.dart';
import '../../sync/sync_engine.dart';
import '../../receipts/receipt_view.dart';
import '../../theme/tokens.dart';
import '../../utils/haptics.dart';
import '../../widgets/app_toast.dart';
import '../../widgets/header_back_button.dart';
import '../../widgets/pressable.dart';
import '../../widgets/primary_button.dart';
import '../../widgets/screen_title.dart';
import '../business_profile/business_profile_screen.dart';

/// One receipt, as the customer will see it, with Share for WhatsApp.
///
/// Opened straight after Record Sale (by [receiptId]) and from a sale in
/// Sales History (by [saleId], which also covers sales made before receipts
/// existed).
class ReceiptScreen extends StatefulWidget {
  const ReceiptScreen({super.key, this.receiptId, this.saleId, this.savedNote})
    : assert((receiptId == null) != (saleId == null));

  final String? receiptId;
  final String? saleId;

  /// "Sale saved" confirmation carried over from Record Sale, shown above the
  /// receipt rather than as a toast over the Share button.
  final String? savedNote;

  static const route = '/receipt';

  static Route<void> routeFor({
    String? receiptId,
    String? saleId,
    String? savedNote,
  }) => MaterialPageRoute(
    settings: const RouteSettings(name: route),
    builder: (_) => ReceiptScreen(
      receiptId: receiptId,
      saleId: saleId,
      savedNote: savedNote,
    ),
  );

  /// The shared image is the receipt at 3×: 1080 px wide, which WhatsApp
  /// sends without visibly softening the text.
  static const sharePixelRatio = 3.0;

  @override
  State<ReceiptScreen> createState() => _ReceiptScreenState();
}

class _ReceiptScreenState extends State<ReceiptScreen> {
  final _paperKey = GlobalKey();
  bool _sharing = false;

  /// Null while loading, and while the receipt is not on this phone yet (made
  /// on another phone and not synced down). Each finished sync looks again,
  /// which also picks up a payment another phone took on it.
  Receipt? _receipt;
  bool _loaded = false;
  StreamSubscription<SyncState>? _syncSub;
  DateTime? _lastSyncAt;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_syncSub != null) return;
    final sync = AppScope.syncOf(context);
    _lastSyncAt = sync.state.lastSyncAt;
    _syncSub = sync.watchState().listen((state) {
      final at = state.lastSyncAt;
      if (at == _lastSyncAt) return;
      _lastSyncAt = at;
      _load();
    });
    _load();
  }

  Future<void> _load() async {
    try {
      await _refresh();
    } catch (_) {
      if (mounted) setState(() => _loaded = true);
    }
  }

  Future<void> _refresh() async {
    final store = AppScope.of(context);
    final receiptId = widget.receiptId;
    final receipt = receiptId != null
        ? await store.receipt(receiptId)
        : await store.receiptForSale(widget.saleId!);
    if (!mounted) return;
    setState(() {
      _receipt = receipt;
      _loaded = true;
    });
  }

  @override
  void dispose() {
    _syncSub?.cancel();
    super.dispose();
  }

  Future<void> _editBusiness() =>
      Navigator.of(context).pushNamed(BusinessProfileScreen.route);

  Future<void> _share(Receipt receipt, BusinessProfile? profile) async {
    if (_sharing) return;
    if (profile == null) {
      // A receipt with no business name tells the customer nothing about who
      // sold to them. Ask once, here, at the moment it matters.
      // Named routes in this app are untyped; a typed push would fail its
      // cast, so read the result as Object? and compare.
      final Object? saved = await Navigator.of(
        context,
      ).pushNamed(BusinessProfileScreen.route);
      if (saved != true || !mounted) return;
    }
    setState(() => _sharing = true);
    try {
      // What is owed may have changed since this opened.
      await _refresh();
      if (!mounted || _receipt?.arriving != null) return;
      final latest = await AppScope.of(context).watchBusinessProfile().first;
      final logo = latest?.logo;
      if (logo != null && mounted) {
        // A logo still decoding would come out as a blank circle.
        await precacheImage(MemoryImage(logo), context);
      }
      // Paint whatever just changed (a name saved a moment ago, the decoded
      // logo, the busy button) before taking the picture, so the image is
      // never a frame behind what the trader sees.
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
      final bytes = await _capture();
      await shareExportFile(
        bytes,
        'receipt-${receipt.number}.png',
        'image/png',
      );
    } catch (_) {
      if (mounted) {
        AppHaptics.warning();
        showAppToast(
          context,
          "⚠ Couldn't share the receipt. Please try again.",
        );
      }
    } finally {
      if (mounted) setState(() => _sharing = false);
    }
  }

  Future<Uint8List> _capture() async {
    var boundary = _boundary();
    // A change that landed after the last frame (a profile saved a moment
    // ago reaching the stream) leaves the receipt unpainted; give it a few
    // frames to catch up. Only debug builds can ask; release builds have
    // already waited a frame above.
    for (var i = 0; i < 5 && _needsPaint(boundary); i++) {
      WidgetsBinding.instance.scheduleFrame();
      await WidgetsBinding.instance.endOfFrame;
      boundary = _boundary();
    }
    final image = await boundary.toImage(
      pixelRatio: ReceiptScreen.sharePixelRatio,
    );
    try {
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      return data!.buffer.asUint8List();
    } finally {
      image.dispose();
    }
  }

  RenderRepaintBoundary _boundary() =>
      _paperKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;

  static bool _needsPaint(RenderRepaintBoundary boundary) {
    var needsPaint = false;
    assert(() {
      needsPaint = boundary.debugNeedsPaint;
      return true;
    }());
    return needsPaint;
  }

  void _done() {
    final navigator = Navigator.of(context);
    if (navigator.canPop()) {
      navigator.pop();
    } else {
      navigator.pushReplacementNamed('/dashboard');
    }
  }

  @override
  Widget build(BuildContext context) {
    final store = AppScope.of(context);
    return Scaffold(
      backgroundColor: AppColors.appBg,
      body: SafeArea(
        child: Column(
          children: [
            const _Header(),
            Expanded(
              child: Builder(
                builder: (context) {
                  if (!_loaded) {
                    return const Center(
                      child: CircularProgressIndicator.adaptive(),
                    );
                  }
                  final receipt = _receipt;
                  if (receipt == null) return const _NotHereYet();
                  return StreamBuilder<BusinessProfile?>(
                    stream: store.watchBusinessProfile(),
                    builder: (context, profileSnap) {
                      final profile = profileSnap.data;
                      return _Body(
                        paperKey: _paperKey,
                        savedNote: widget.savedNote,
                        receipt: receipt,
                        profile: profile,
                        sharing: _sharing,
                        onShare: () => _share(receipt, profile),
                        onEditBusiness: _editBusiness,
                        onDone: _done,
                      );
                    },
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

class _Body extends StatelessWidget {
  const _Body({
    required this.paperKey,
    this.savedNote,
    required this.receipt,
    required this.profile,
    required this.sharing,
    required this.onShare,
    required this.onEditBusiness,
    required this.onDone,
  });

  final GlobalKey paperKey;
  final String? savedNote;
  final Receipt receipt;
  final BusinessProfile? profile;
  final bool sharing;
  final VoidCallback onShare;
  final VoidCallback onEditBusiness;
  final VoidCallback onDone;

  @override
  Widget build(BuildContext context) {
    final profile = this.profile;
    final savedNote = this.savedNote;
    return Column(
      children: [
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(
              AppShape.gapLg,
              AppShape.gapLg + 4,
              AppShape.gapLg,
              AppShape.gapLg,
            ),
            child: Column(
              children: [
                if (savedNote != null) ...[
                  Text(
                    savedNote,
                    textAlign: TextAlign.center,
                    style: AppText.style(
                      FontWeight.w600,
                      13,
                      AppColors.positive,
                    ),
                  ),
                  const SizedBox(height: AppShape.gapMd),
                ],
                if (receipt.arriving case final arriving?) ...[
                  Text(
                    '⏳ Still arriving: ${arriving.here} of '
                    '${arriving.of} products.\n'
                    'You can share it once they are all here.',
                    textAlign: TextAlign.center,
                    style: AppText.style(
                      FontWeight.w700,
                      13,
                      AppColors.offlineFg,
                    ),
                  ),
                  const SizedBox(height: AppShape.gapMd),
                ],
                if (profile == null) ...[
                  _SetupNote(onTap: onEditBusiness),
                  const SizedBox(height: AppShape.gapMd),
                ],
                // Shrinks to fit a narrow phone instead of reflowing, so the
                // trader sees exactly the picture the customer gets.
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: DecoratedBox(
                    decoration: const BoxDecoration(
                      boxShadow: [
                        BoxShadow(
                          color: Color(0x1417150F),
                          blurRadius: 18,
                          offset: Offset(0, 6),
                        ),
                      ],
                    ),
                    child: RepaintBoundary(
                      key: paperKey,
                      child: Semantics(
                        label: 'Receipt ${receipt.number}',
                        child: ReceiptView(
                          receipt: receipt,
                          businessName: profile?.name ?? 'Your business name',
                          phone: profile?.phone,
                          logo: profile?.logo,
                        ),
                      ),
                    ),
                  ),
                ),
                if (profile != null) ...[
                  const SizedBox(height: AppShape.gapSm),
                  Pressable(
                    onTap: onEditBusiness,
                    semanticLabel: 'Edit business details',
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Text(
                        'Edit business details',
                        style: AppText.style(
                          FontWeight.w600,
                          13,
                          AppColors.textSecondary,
                        ).copyWith(decoration: TextDecoration.underline),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        Container(
          decoration: const BoxDecoration(
            color: AppColors.surface,
            border: Border(top: BorderSide(color: AppColors.divider)),
          ),
          padding: const EdgeInsets.fromLTRB(
            AppShape.screenPadding,
            AppShape.gapMd,
            AppShape.screenPadding,
            AppShape.gapMd,
          ),
          child: Row(
            children: [
              _DoneButton(onTap: onDone),
              const SizedBox(width: AppShape.gapMd),
              // Until it is whole, its totals are too low for a customer.
              if (receipt.arriving == null)
                Expanded(
                  child: PrimaryButton(
                    label: 'Share receipt',
                    icon: Icons.ios_share_rounded,
                    onPressed: onShare,
                    busy: sharing,
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _DoneButton extends StatelessWidget {
  const _DoneButton({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Pressable(
      onTap: onTap,
      semanticLabel: 'Done',
      child: Container(
        height: 52,
        padding: const EdgeInsets.symmetric(horizontal: 22),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: AppColors.inputBg,
          borderRadius: BorderRadius.circular(AppShape.controlRadius),
        ),
        child: Text('Done', style: AppText.listTitle),
      ),
    );
  }
}

/// Shown above an anonymous receipt until the business is set up.
class _SetupNote extends StatelessWidget {
  const _SetupNote({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Pressable(
      onTap: onTap,
      semanticLabel: 'Add your business name',
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
        decoration: BoxDecoration(
          color: AppColors.surface,
          borderRadius: BorderRadius.circular(AppShape.controlRadius),
          border: Border.all(color: AppColors.divider),
        ),
        child: Row(
          children: [
            const Icon(
              Icons.storefront_outlined,
              size: 20,
              color: AppColors.textPrimary,
            ),
            const SizedBox(width: AppShape.gapMd),
            Expanded(
              child: Text(
                'Add your business name so customers know who sold to them',
                style: AppText.style(
                  FontWeight.w600,
                  13,
                  AppColors.textPrimary,
                ),
              ),
            ),
            const SizedBox(width: AppShape.gapSm),
            const Icon(
              Icons.chevron_right_rounded,
              color: AppColors.textSecondary,
            ),
          ],
        ),
      ),
    );
  }
}

/// A sale synced from another phone before its receipt row arrived.
class _NotHereYet extends StatelessWidget {
  const _NotHereYet();

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(AppShape.screenPadding + 8),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const Icon(
            Icons.receipt_long_outlined,
            size: 40,
            color: AppColors.textSecondary,
          ),
          const SizedBox(height: AppShape.gapMd),
          Text(
            'This receipt is still coming',
            textAlign: TextAlign.center,
            style: AppText.screenTitle,
          ),
          const SizedBox(height: AppShape.gapSm),
          Text(
            'It was made on another phone. It will show here once this '
            'phone is online and has backed up.',
            textAlign: TextAlign.center,
            style: AppText.dialogBody,
          ),
        ],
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
            child: ScreenTitle('Receipt', overflow: TextOverflow.ellipsis),
          ),
        ],
      ),
    );
  }
}
