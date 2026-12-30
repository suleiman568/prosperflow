import 'dart:async';

import 'package:flutter/widgets.dart';

import '../utils/dates.dart';

/// Builds with the start of today in Lagos, and again when a new day starts,
/// so a screen left open overnight doesn't go on calling yesterday "Today".
class DayRollover extends StatefulWidget {
  const DayRollover({
    super.key,
    this.clock = DateTime.now,
    required this.builder,
  });

  final DateTime Function() clock;
  final Widget Function(BuildContext context, DateTime today) builder;

  @override
  State<DayRollover> createState() => _DayRolloverState();
}

class _DayRolloverState extends State<DayRollover> with WidgetsBindingObserver {
  late DateTime _today;
  Timer? _midnight;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _today = startOfToday(widget.clock());
    _schedule();
  }

  void _schedule() {
    _midnight?.cancel();
    final now = widget.clock();
    _midnight = Timer(startOfNextDay(now).difference(now), _check);
  }

  void _check() {
    final today = startOfToday(widget.clock());
    if (today != _today) setState(() => _today = today);
    _schedule();
  }

  // A timer may not run on time while the phone sleeps, so coming back to the
  // app checks too.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _check();
  }

  @override
  void dispose() {
    _midnight?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _today);
}
