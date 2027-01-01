import 'dart:async';

import 'package:flutter/widgets.dart';

import '../data/app_scope.dart';

/// Fetches what the other phones recorded while the app is on screen: as soon
/// as it is opened or come back to, and every [every] after that.
///
/// Nothing runs while the app is out of sight, to spare battery and data.
class KeepUpToDate extends StatefulWidget {
  const KeepUpToDate({
    super.key,
    this.every = const Duration(minutes: 5),
    required this.child,
  });

  final Duration every;
  final Widget child;

  @override
  State<KeepUpToDate> createState() => _KeepUpToDateState();
}

class _KeepUpToDateState extends State<KeepUpToDate>
    with WidgetsBindingObserver {
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // The first fetch of the day is the engine's own, when it starts.
    _start();
  }

  void _start() {
    _timer?.cancel();
    _timer = Timer.periodic(widget.every, (_) => _fetch());
  }

  void _fetch() => unawaited(AppScope.syncOf(context).catchUp());

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _fetch();
      _start();
    } else if (state != AppLifecycleState.inactive) {
      // Inactive is still on screen, such as behind a permission question.
      _timer?.cancel();
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
