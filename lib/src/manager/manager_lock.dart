import 'dart:async';

import 'package:flutter/material.dart';

import '../theme/tokens.dart';

/// Whether the manager has entered the PIN recently on this phone.
///
/// Held in memory only, so closing the app locks it.
class ManagerLock extends ChangeNotifier {
  ManagerLock({DateTime Function()? now}) : _now = now ?? DateTime.now;

  /// Counted from the PIN, and deliberately not pushed back by use: a phone
  /// handed back to staff unlocked must not stay open for as long as they
  /// keep tapping.
  static const unlockedFor = Duration(minutes: 3);

  final DateTime Function() _now;
  DateTime? _unlockedAt;
  String? _pinHash;
  Timer? _timer;

  /// The hash of the PIN that opened this, or null while locked. A newer PIN
  /// can arrive from another phone meanwhile, and knowing the old one says
  /// nothing about knowing that.
  String? get pinHash => isUnlocked ? _pinHash : null;

  bool get isUnlocked {
    final at = _unlockedAt;
    if (at == null) return false;
    // The clock is read as well as the timer run: a sleeping phone holds
    // timers back. A clock put back counts as locked.
    final elapsed = _now().difference(at);
    return !elapsed.isNegative && elapsed < unlockedFor;
  }

  void unlock(String pinHash) {
    _pinHash = pinHash;
    _unlockedAt = _now();
    _timer?.cancel();
    _timer = Timer(unlockedFor, lock);
    notifyListeners();
  }

  void lock() {
    _timer?.cancel();
    _timer = null;
    if (_unlockedAt == null) return;
    _unlockedAt = null;
    _pinHash = null;
    notifyListeners();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  static ManagerLock of(BuildContext context) => maybeOf(context)!;

  static ManagerLock? maybeOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<_InheritedManagerLock>()
      ?.notifier;
}

class _InheritedManagerLock extends InheritedNotifier<ManagerLock> {
  const _InheritedManagerLock({required super.notifier, required super.child});
}

/// Holds the app's [ManagerLock] above every screen, and shows a bar on all of
/// them while it is open, so nobody hands over an unlocked phone unawares.
class ManagerScope extends StatefulWidget {
  const ManagerScope({super.key, this.now, required this.child});

  /// Test seam for the lock's clock.
  final DateTime Function()? now;
  final Widget child;

  @override
  State<ManagerScope> createState() => _ManagerScopeState();
}

class _ManagerScopeState extends State<ManagerScope>
    with WidgetsBindingObserver {
  late final _lock = ManagerLock(now: widget.now);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // The timer may have been asleep with the phone.
    if (state == AppLifecycleState.resumed && !_lock.isUnlocked) _lock.lock();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _lock.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return _InheritedManagerLock(
      notifier: _lock,
      child: ListenableBuilder(
        listenable: _lock,
        builder: (context, child) {
          final media = MediaQuery.of(context);
          final open = _lock.isUnlocked;
          // The same widgets either way, so opening the lock never rebuilds
          // the navigator from scratch.
          return Column(
            children: [
              if (open) _UnlockedBar(onLock: _lock.lock),
              Expanded(
                key: const ValueKey('app'),
                child: MediaQuery(
                  // The bar has taken the status bar's space.
                  data: open ? media.removePadding(removeTop: true) : media,
                  child: child!,
                ),
              ),
            ],
          );
        },
        child: widget.child,
      ),
    );
  }
}

class _UnlockedBar extends StatelessWidget {
  const _UnlockedBar({required this.onLock});

  final VoidCallback onLock;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppColors.textPrimary,
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.only(left: 20, right: 8),
          child: Row(
            children: [
              const Icon(
                Icons.lock_open_rounded,
                size: 16,
                color: AppColors.appBg,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Manager unlocked',
                  overflow: TextOverflow.ellipsis,
                  style: AppText.style(FontWeight.w700, 13, AppColors.appBg),
                ),
              ),
              TextButton(
                onPressed: onLock,
                style: TextButton.styleFrom(minimumSize: const Size(64, 44)),
                child: Text(
                  'Lock now',
                  style: AppText.style(FontWeight.w700, 13, AppColors.action),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
