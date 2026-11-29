import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:venera_edge/src/rust/api/cache.dart';
import 'app.dart';
import 'appdata.dart';
import 'log.dart';

/// UI adapter. Rust owns cache files, expiry, eviction and the SQLite index.
class CacheManager {
  static String get cachePath => '${App.cachePath}/cache';
  static CacheManager? instance;
  factory CacheManager() => instance ??= CacheManager._create();

  late final Future<CacheStore> _store;
  final _size = ValueNotifier(0);
  int get currentSize => _size.value;
  ValueListenable<int> get sizeListenable => _size;
  bool _watchingSettings = false;
  (int, int, DateTime)? _scheduledPolicy;
  Future<void> _maintenance = Future.value();

  CacheManager._create() {
    _store = CacheStore.open(dataPath: App.dataPath, cachePath: App.cachePath);
    _runAndLog(_refreshSize());
  }

  void _runAndLog(Future<void> operation) {
    unawaited(
      operation.catchError((Object error, StackTrace stack) {
        Log.error('Cache', error, stack);
      }),
    );
  }

  Future<void> _refreshSize() async {
    _size.value = await (await _store).size();
  }

  void startMaintenance() {
    if (!_watchingSettings) {
      _watchingSettings = true;
      appdata.settings.addListener(maintain);
    }
    maintain();
  }

  /// Check on startup, resume and hourly; revisit the index once per local
  /// day, or immediately when either stored policy changes (including sync).
  void maintain() {
    final now = DateTime.now();
    final limit = appdata.settings['cacheSize'] as int;
    final days = appdata.settings['cacheRetentionDays'] as int;
    final request = (limit, days, DateTime(now.year, now.month, now.day));
    if (_scheduledPolicy == request) return;
    _scheduledPolicy = request;
    _maintenance = _maintenance
        .then((_) async {
          if (_scheduledPolicy != request) return;
          await (await _store).setPolicy(megabytes: limit, retentionDays: days);
          await _refreshSize();
        })
        .catchError((Object error, StackTrace stack) {
          if (_scheduledPolicy == request) _scheduledPolicy = null;
          Log.error('Cache maintenance', error, stack);
        });
  }

  Future<void> writeCache(String key, List<int> data, [int? duration]) async {
    await (await _store).write(
      key: key,
      data: data is Uint8List ? data : Uint8List.fromList(data),
      durationMs: duration,
    );
    await _refreshSize();
  }

  Future<File?> findCache(String key) async {
    final path = await (await _store).find(key: key);
    await _refreshSize();
    return path == null ? null : File(path);
  }

  void checkCacheIfRequired() => _runAndLog(checkCache());

  Future<void> checkCache() async {
    await (await _store).prune();
    await _refreshSize();
  }

  Future<void> delete(String key) async {
    await (await _store).delete(key: key);
    await _refreshSize();
  }

  Future<void> clear() async {
    await (await _store).clear();
    await _refreshSize();
  }
}
