import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/foundation/history.dart';
import 'package:venera_edge/foundation/log.dart';
import 'package:venera_edge/foundation/reading_statistics.dart';

/// Mounted only while a loaded chapter is on screen.
class ReadingTimeTracker extends StatefulWidget {
  const ReadingTimeTracker({
    required this.comic,
    required this.child,
    super.key,
  });
  final History comic;
  final Widget child;

  @override
  State<ReadingTimeTracker> createState() => _ReadingTimeTrackerState();
}

class _ReadingTimeTrackerState extends State<ReadingTimeTracker>
    with WidgetsBindingObserver {
  final manager = ReadingStatisticsManager();
  bool _visible = false;
  late bool _foreground;
  DateTime? _start;
  final _elapsed = Stopwatch();
  int _savedSeconds = 0;
  Timer? _checkpoint;

  @override
  void initState() {
    super.initState();
    final binding = WidgetsBinding.instance;
    _foreground = binding.lifecycleState == AppLifecycleState.resumed;
    binding.addObserver(this);
    appdata.settings.addListener(_update);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final current = ModalRoute.isCurrentOf(context) ?? true;
    _visible = TickerMode.valuesOf(context).enabled && current;
    _update();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    _update();
  }

  void _update() {
    if (_visible &&
        _foreground &&
        manager.isInitialized &&
        manager.isRecordingEnabled) {
      if (_start != null) return;
      _start = DateTime.now();
      _savedSeconds = 0;
      _elapsed
        ..reset()
        ..start();
      _checkpoint = Timer.periodic(const Duration(minutes: 1), (_) => _save());
    } else {
      _stop();
    }
  }

  void _save() {
    final start = _start;
    if (start == null) return;
    final seconds = _elapsed.elapsed.inSeconds;
    if (seconds <= _savedSeconds) return;
    try {
      manager.recordSession(
        widget.comic,
        start.add(Duration(seconds: _savedSeconds)),
        start.add(Duration(seconds: seconds)),
      );
      _savedSeconds = seconds;
    } catch (error, stack) {
      Log.error('Reading statistics', error, stack);
    }
  }

  void _stop() {
    _checkpoint?.cancel();
    _checkpoint = null;
    _elapsed.stop();
    _save();
    _start = null;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    appdata.settings.removeListener(_update);
    _stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
