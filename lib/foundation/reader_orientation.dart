import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/foundation/log.dart';

enum ReaderOrientationBehavior {
  keepAfterExit,
  sessionOnly,
  rememberGlobally,
  rememberPerComic;

  static const settingKey = 'readerOrientationBehavior';

  bool get remembers => this == rememberGlobally || this == rememberPerComic;

  static ReaderOrientationBehavior get current => values.firstWhere(
    (value) => value.name == appdata.settings[settingKey],
    orElse: () => keepAfterExit,
  );
}

enum ReaderOrientationMode {
  automatic,
  portrait,
  landscape;

  static ReaderOrientationMode fromStorage(Object? value) =>
      values.firstWhere((mode) => mode.name == value, orElse: () => automatic);
}

typedef _OrientationSnapshot = ({
  int requested,
  int display,
  ReaderOrientationMode mode,
});

/// Android has one orientation policy for the whole activity. Serialize reader
/// sessions so that a late capture or restore cannot rotate a newly opened book.
class ReaderOrientationSession {
  ReaderOrientationSession(String sourceKey, String comicId)
    : _comic = jsonEncode([sourceKey, comicId]);

  final String _comic;
  static const _channel = MethodChannel('venera/method_channel');
  static const _globalMode = 'readerOrientationMode';
  static const _comicModes = 'readerOrientationModesByComic';
  static Future<void> _operations = Future.value();
  static ReaderOrientationSession? _active;
  static _OrientationSnapshot? _restoring;
  static Timer? _release;

  _OrientationSnapshot? _entry;
  ReaderOrientationSession? _previous;
  _OrientationSnapshot? _previousState;
  bool _closed = false;
  bool _changed = false;
  ReaderOrientationBehavior _behavior = ReaderOrientationBehavior.keepAfterExit;
  ReaderOrientationMode mode = ReaderOrientationMode.automatic;

  static Future<void> _enqueue(FutureOr<void> Function() action) {
    _operations = _operations.then((_) => action()).catchError((
      Object error,
      StackTrace stack,
    ) {
      Log.error('Reader orientation', error, stack);
    });
    return _operations;
  }

  static Future<_OrientationSnapshot> _capture() async {
    final state = (await _channel.invokeMapMethod<String, Object?>(
      'getReaderOrientation',
    ))!;
    return (
      requested: state['requested'] as int,
      display: state['display'] as int,
      mode: ReaderOrientationMode.fromStorage(state['mode']),
    );
  }

  static Future<void> _request(Object value) =>
      _channel.invokeMethod<void>('setReaderOrientation', value);

  Future<void> open() => _enqueue(() async {
    // During a route replacement the outgoing reader can be disposed after the
    // incoming reader opens. Inherit its baseline rather than its temporary lock.
    final outgoing = _active;
    _previous = outgoing;
    if (outgoing != null) _previousState = await _capture();
    final baseline =
        outgoing?._behavior == ReaderOrientationBehavior.keepAfterExit
        ? null
        : outgoing?._entry;
    _active = this;
    _release?.cancel();
    _release = null;
    final pending = _restoring ?? baseline;
    _restoring = null;
    final entry = _entry = pending ?? _previousState ?? await _capture();
    _behavior = ReaderOrientationBehavior.current;
    mode = entry.mode;
    if (_behavior.remembers) {
      final stored = appdata.implicitData;
      final byComic = stored[_comicModes];
      mode = ReaderOrientationMode.fromStorage(
        _behavior == ReaderOrientationBehavior.rememberGlobally
            ? stored[_globalMode]
            : (byComic is Map ? byComic[_comic] : null),
      );
      _changed = true;
      await _request(mode.name);
    } else if (pending != null) {
      await _request(entry.requested);
    }
  });

  Future<void> rotate() => _enqueue(() async {
    if (_active != this) return;
    mode = switch (mode) {
      ReaderOrientationMode.automatic => ReaderOrientationMode.portrait,
      ReaderOrientationMode.portrait => ReaderOrientationMode.landscape,
      ReaderOrientationMode.landscape => ReaderOrientationMode.automatic,
    };
    _changed = true;
    await _request(mode.name);
    _remember();
  });

  Future<void> changeBehavior() => _enqueue(() {
    if (_active != this) return;
    _behavior = ReaderOrientationBehavior.current;
    _remember();
  });

  void _remember() {
    if (!_behavior.remembers) return;
    if (_behavior == ReaderOrientationBehavior.rememberGlobally) {
      appdata.setImplicitData(_globalMode, mode.name);
    } else {
      final stored = appdata.implicitData[_comicModes];
      final modes = <String, dynamic>{
        if (stored is Map<String, dynamic>) ...stored,
      };
      if (mode == ReaderOrientationMode.automatic) {
        modes.remove(_comic);
      } else {
        modes[_comic] = mode.name;
      }
      appdata.setImplicitData(_comicModes, modes);
    }
    appdata.writeImplicitData();
  }

  Future<void> close() => _enqueue(() async {
    _closed = true;
    if (_active != this) return;
    // A link can push another reader without disposing the previous one.
    // Skip any routes disposed in the meantime (e.g. a route replacement).
    var previous = _previous;
    var previousState = _previousState;
    while (previous != null && previous._closed) {
      previousState = previous._previousState;
      previous = previous._previous;
    }
    _active = previous;
    if (previous != null && previousState != null) {
      await _request(previousState.requested);
      return;
    }
    final entry = _entry;
    if (entry == null || _behavior == ReaderOrientationBehavior.keepAfterExit) {
      return;
    }
    if (!_changed && (await _capture()).display == entry.display) return;
    await _request(entry.display);
    // Android acknowledges a request before its display has finished turning.
    // Once settled, return the exact activity policy, including system auto-rotate.
    _restoring = entry;
    _releaseWhenRotated(entry);
  });

  static void _releaseWhenRotated(
    _OrientationSnapshot entry, [
    int retries = 4,
  ]) {
    late final Timer timer;
    _release = timer = Timer(const Duration(milliseconds: 200), () {
      _enqueue(() async {
        if (_release != timer) return;
        if (retries > 0 && (await _capture()).display != entry.display) {
          _releaseWhenRotated(entry, retries - 1);
          return;
        }
        _restoring = null;
        await _request(entry.requested);
      });
    });
  }
}
