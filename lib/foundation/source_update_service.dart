import 'package:flutter/foundation.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/foundation/comic_source/source_library.dart';
import 'package:venera_edge/foundation/log.dart';
import 'package:venera_edge/src/rust/api/http.dart';
import 'package:venera_edge/utils/translations.dart';

typedef _Candidate = ({String key, String version, String? provider});

class SourceUpdateResult {
  const SourceUpdateResult(
    this.total,
    this.succeeded,
    this.errors,
    this.cancelled,
  );

  final int total;
  final int succeeded;
  final List<String> errors;
  final bool cancelled;
}

/// Source checks and batch updates share a queue because each check replaces
/// the native manager's candidate set.
class SourceUpdateService with ChangeNotifier {
  SourceUpdateService._();
  static final instance = SourceUpdateService._();
  final _manager = ComicSourceManager();
  Future<void> _pending = Future.value();
  Future<void>? _background;
  int _queued = 0;

  Map<String, dynamic>? get lastResult {
    final record = appdata.implicitData['sourceUpdateResult'];
    return record is Map<String, dynamic> ? record : null;
  }

  Future<T> _enqueue<T>(Future<T> Function() action) {
    _queued++;
    final operation = _pending
        .then((_) => action())
        .whenComplete(() => _queued--);
    _pending = operation.then<void>((_) {}, onError: (Object _) {});
    return operation;
  }

  Future<void> _record(
    String stage,
    int available,
    SourceUpdateResult result,
  ) async {
    appdata.setImplicitData('sourceUpdateResult', {
      'stage': stage,
      'time': DateTime.now().millisecondsSinceEpoch,
      'available': available,
      'total': result.total,
      'succeeded': result.succeeded,
      'errors': result.errors,
      'cancelled': result.cancelled,
    });
    notifyListeners();
    await appdata.saveImplicitData();
  }

  Future<int> check(HttpCancellation cancellation) =>
      _enqueue(() => _check(cancellation));

  Future<int> _check(HttpCancellation cancellation) async {
    int available;
    try {
      available = await _manager.checkBoundUpdates(cancellation);
    } catch (error) {
      await _record(
        'check',
        0,
        SourceUpdateResult(0, 0, [error.toString()], false),
      );
      rethrow;
    }
    await _record(
      'check',
      available,
      SourceUpdateResult(0, 0, _manager.checkErrors, false),
    );
    return available;
  }

  Future<SourceUpdateResult> run({
    bool automatic = false,
    HttpCancellation? cancellation,
    bool Function()? isCancelled,
    void Function(int completed, int total)? onProgress,
  }) {
    final candidates = _candidates();
    return _enqueue(() async {
      final token = cancellation ?? HttpCancellation();
      try {
        return await _apply(
          candidates,
          automatic,
          token,
          isCancelled: isCancelled,
          onProgress: onProgress,
        );
      } finally {
        if (cancellation == null) token.dispose();
      }
    });
  }

  List<_Candidate> _candidates() => [
    for (final entry in _manager.availableUpdates.entries)
      (
        key: entry.key,
        version: entry.value,
        provider: _manager.updateLibraryFor(entry.key),
      ),
  ];

  bool _canAutoUpdate(_Candidate entry) =>
      entry.provider != null &&
      _manager.providerFor(entry.key) == entry.provider &&
      ComicSourceLibraryManager.find(entry.provider!)?.enabled == true;

  Future<SourceUpdateResult> _apply(
    List<_Candidate> candidates,
    bool automatic,
    HttpCancellation token, {
    bool Function()? isCancelled,
    void Function(int completed, int total)? onProgress,
  }) async {
    final batch = automatic
        ? candidates.where(_canAutoUpdate).toList()
        : candidates;
    var succeeded = 0;
    var completed = 0;
    final errors = <String>[];
    bool stopped() =>
        isCancelled?.call() == true ||
        (automatic && appdata.settings['autoUpdateComicSources'] != true);
    for (final entry in batch) {
      if (stopped()) break;
      final key = entry.key;
      try {
        if (_manager.availableUpdates[key] != entry.version ||
            _manager.updateLibraryFor(key) != entry.provider) {
          throw 'Source update candidates changed. Check again.'.tl;
        }
        if (entry.provider != null) {
          await _manager.applyProvider(
            entry.provider!,
            key,
            automatic ? 'autoUpdate' : 'update',
            token,
          );
        } else {
          await _manager.update(key, token);
        }
        succeeded++;
      } catch (error) {
        if (stopped()) break;
        errors.add('${_manager.find(key)?.name ?? key}: $error');
      }
      completed++;
      onProgress?.call(completed, batch.length);
    }
    final result = SourceUpdateResult(
      batch.length,
      succeeded,
      List.unmodifiable(errors),
      stopped(),
    );
    // Preserve errors from partially available catalogs when recording the
    // installs that could still be carried out.
    await _record(
      'update',
      candidates.length,
      SourceUpdateResult(result.total, result.succeeded, [
        ..._manager.checkErrors,
        ...result.errors,
      ], result.cancelled),
    );
    return result;
  }

  /// Startup still checks for manual updates. Automatic installation is opt-in.
  Future<void> checkWhenDue({bool startup = false, bool force = false}) {
    final active = _background;
    if (active != null) return active;
    if ((!startup && appdata.settings['autoUpdateComicSources'] != true) ||
        (_queued != 0 && !force) ||
        _manager.isEmpty) {
      return Future.value();
    }
    final last = lastResult;
    final time = last?['time'];
    if (!force && time is int) {
      final incomplete =
          last?['cancelled'] == true ||
          (last?['errors'] as List? ?? const []).isNotEmpty;
      final interval = incomplete
          ? const Duration(hours: 1)
          : const Duration(days: 1);
      final elapsed = DateTime.now().millisecondsSinceEpoch - time;
      if (elapsed >= 0 && elapsed < interval.inMilliseconds) {
        return Future.value();
      }
    }
    return _background = _enqueue(() async {
      final token = HttpCancellation();
      try {
        if (await _check(token) == 0 ||
            appdata.settings['autoUpdateComicSources'] != true) {
          return;
        }
        final candidates = _candidates();
        if (candidates.any(_canAutoUpdate)) {
          await _apply(candidates, true, token);
        }
      } catch (error, stack) {
        Log.error('Source updates', error, stack);
      } finally {
        token.dispose();
      }
    }).whenComplete(() => _background = null);
  }
}
