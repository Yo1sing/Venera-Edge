import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:venera_edge/foundation/js_engine.dart';
import 'package:venera_edge/network/images.dart';
import 'package:venera_edge/utils/image_codec.dart';
import 'package:venera_edge/utils/translations.dart';

import 'comic_source.dart';

enum SourceCheckStage { catalog, details, pages, image }

extension SourceCheckStageLabel on SourceCheckStage {
  String get label => switch (this) {
    SourceCheckStage.catalog => 'Comic list'.tl,
    SourceCheckStage.details => 'Comic details'.tl,
    SourceCheckStage.pages => 'Chapter pages'.tl,
    SourceCheckStage.image => 'Comic image'.tl,
  };
}

class SourceCheckResult {
  const SourceCheckResult({
    required this.stage,
    this.error,
    this.comic,
    this.episode,
    this.imageKey,
    this.previewBytes,
  });

  final SourceCheckStage stage;
  final String? error;
  final Comic? comic;
  final String? episode;
  final String? imageKey;
  final Uint8List? previewBytes;
  bool get readable => previewBytes != null && error == null;
}

typedef SourceCheckImageLoader =
    Stream<ImageDownloadProgress> Function(
      String imageKey,
      String sourceKey,
      String comicId,
      String episode,
    );

class SourceCheckManager extends ChangeNotifier {
  SourceCheckManager({
    this.loadImage = ImageDownloader.probeComicImage,
    this.timeout = const Duration(seconds: 15),
  });

  static final instance = SourceCheckManager();
  final SourceCheckImageLoader loadImage;
  final Duration timeout;
  final _active = <String, _SourceProbe>{};
  final _results = <String, SourceCheckResult>{};
  final _cancelled = <String>{};

  SourceCheckResult? resultFor(ComicSource source) => _results[source.key];
  SourceCheckStage? stageFor(String key) => _active[key]?.stage;
  bool isChecking(String key) => _active.containsKey(key);
  bool wasCancelled(String key) => _cancelled.contains(key);

  Future<SourceCheckResult?> check(ComicSource source, {String? comicId}) {
    final key = source.key;
    final trimmed = comicId?.trim();
    final id = trimmed == null || trimmed.isEmpty ? null : trimmed;
    final previous = _active[key];
    if (previous != null) {
      if (previous.comicId == id) return previous.future;
      previous.cancel();
    }
    _results.remove(key);
    _cancelled.remove(key);
    final probe = _SourceProbe(source, id, loadImage, timeout, notifyListeners);
    _active[key] = probe;
    probe.future = Future.microtask(() async {
      final result = await probe.run();
      if (!identical(_active[key], probe)) return null;
      _active.remove(key);
      if (result != null) _results[key] = result;
      notifyListeners();
      return result;
    });
    notifyListeners();
    return probe.future;
  }

  void cancel(String key) {
    final probe = _active.remove(key);
    if (probe == null) return;
    probe.cancel();
    _cancelled.add(key);
    notifyListeners();
  }

  void clear(String key) {
    final probe = _active.remove(key);
    probe?.cancel();
    final result = _results.remove(key);
    final wasCancelled = _cancelled.remove(key);
    if (probe != null || result != null || wasCancelled) notifyListeners();
  }

  @override
  void dispose() {
    for (final probe in _active.values) {
      probe.cancel();
    }
    _active.clear();
    super.dispose();
  }
}

class _SourceProbe {
  _SourceProbe(
    this.source,
    this.comicId,
    this.loadImage,
    this.timeout,
    this.onStage,
  ) : stage = comicId == null
          ? SourceCheckStage.catalog
          : SourceCheckStage.details;

  final ComicSource source;
  final String? comicId;
  final SourceCheckImageLoader loadImage;
  final Duration timeout;
  final VoidCallback onStage;
  final _stopped = Completer<void>();
  late final Future<SourceCheckResult?> future;
  SourceCheckStage stage;

  void cancel() => _stopped.complete();

  void _ensureActive() {
    if (_stopped.isCompleted) throw const _Cancelled();
  }

  void _setStage(SourceCheckStage next) {
    _ensureActive();
    if (stage == next) return;
    stage = next;
    onStage();
  }

  // Source callbacks can finish after an update, timeout or cancellation.
  // Race each callback separately so its late reply never starts another stage.
  Future<T> _wait<T>(Future<T> Function() action) {
    _ensureActive();
    return Future.any([
      Future.sync(action),
      _stopped.future.then<T>((_) => throw const _Cancelled()),
    ]).timeout(timeout);
  }

  Future<SourceCheckResult?> run() async {
    try {
      _ensureActive();
      if (source.generation == null) return await _runStages();
      return await JsEngine().withSourceProbe(
        source.key,
        _runStages,
        cancelled: _stopped.future,
        timeout: timeout,
      );
    } on _Cancelled {
      return null;
    } catch (error) {
      return SourceCheckResult(stage: stage, error: _message(error));
    }
  }

  Future<SourceCheckResult> _runStages() async {
    _ensureActive();
    final id = comicId;
    final samples = id == null
        ? await _catalog()
        : [Comic(id, '', id, null, null, '', source.key, null, null)];
    SourceCheckResult? furthestFailure;
    for (final comic in samples) {
      final result = await _checkComic(comic);
      if (result.readable) return result;
      if (furthestFailure == null ||
          result.stage.index >= furthestFailure.stage.index) {
        furthestFailure = result;
      }
    }
    return furthestFailure!;
  }

  Future<List<Comic>> _catalog() async {
    Object? lastError;
    for (final page in source.explorePages.take(3)) {
      try {
        final samples = await _wait(() => _catalogPage(page));
        final comics = samples
            .where((comic) => comic.id.isNotEmpty)
            .take(3)
            .toList();
        if (comics.isNotEmpty) return comics;
      } on _Cancelled {
        rethrow;
      } catch (error) {
        lastError = error;
      }
    }
    throw lastError ??
        const _CheckFailure(
          'No sample comics found. Enter a comic ID to check.',
        );
  }

  Future<Iterable<Comic>> _catalogPage(ExplorePageData page) async {
    if (page.loadPage != null) return (await page.loadPage!(1)).data;
    if (page.loadNext != null) return (await page.loadNext!(null)).data;
    if (page.loadMultiPart != null) {
      return (await page.loadMultiPart!()).data.expand((part) => part.comics);
    }
    if (page.loadMixed != null) {
      return (await page.loadMixed!(1)).data.expand((part) {
        if (part is ExplorePagePart) return part.comics;
        if (part is List<Comic>) return part;
        return const <Comic>[];
      });
    }
    return const [];
  }

  Future<SourceCheckResult> _checkComic(Comic comic) async {
    var sample = comic;
    String? episode;
    String? imageKey;
    try {
      _setStage(SourceCheckStage.details);
      final loadInfo = source.loadComicInfo;
      if (loadInfo == null) {
        throw const _CheckFailure(
          'This source does not support online reading',
        );
      }
      final info = (await _wait(() => loadInfo(comic.id))).data;
      sample = Comic(
        info.title,
        info.cover,
        comic.id,
        info.subTitle,
        null,
        '',
        source.key,
        info.maxPage,
        null,
      );

      _setStage(SourceCheckStage.pages);
      final loadPages = source.loadComicPages;
      if (loadPages == null) {
        throw const _CheckFailure(
          'This source does not support online reading',
        );
      }
      episode = info.chapters?.ids.firstOrNull;
      if (info.chapters != null && episode == null) {
        throw const _CheckFailure('No readable chapters found');
      }
      final pages = (await _wait(() => loadPages(comic.id, episode))).data;
      imageKey = pages.firstOrNull;
      if (imageKey == null || imageKey.isEmpty) {
        throw const _CheckFailure('No comic pages found');
      }

      _setStage(SourceCheckStage.image);
      final bytes = await _download(imageKey, comic.id, episode ?? '0');
      final preview = await _wait(() => _decodePreview(bytes));
      return SourceCheckResult(
        stage: stage,
        comic: sample,
        episode: episode,
        imageKey: imageKey,
        previewBytes: preview,
      );
    } on _Cancelled {
      rethrow;
    } catch (error) {
      return SourceCheckResult(
        stage: stage,
        error: _message(error),
        comic: sample,
        episode: episode,
        imageKey: imageKey,
      );
    }
  }

  Future<Uint8List> _download(
    String imageKey,
    String id,
    String episode,
  ) async {
    _ensureActive();
    final stream = loadImage(imageKey, source.key, id, episode);
    final images = StreamIterator(
      stream.where((event) => event.imageBytes != null),
    );
    try {
      if (await _wait(images.moveNext)) {
        final bytes = images.current.imageBytes!;
        if (bytes.isNotEmpty) return bytes;
      }
      throw const _CheckFailure('Empty image response');
    } finally {
      await images.cancel();
    }
  }

  static String _message(Object error) {
    if (error is TimeoutException) return 'Readability check timed out';
    var message = error.toString().replaceFirst(RegExp(r'^Exception: '), '');
    const bridgePrefix = 'AnyhowException(';
    if (message.startsWith(bridgePrefix) && message.endsWith(')')) {
      message = message.substring(bridgePrefix.length, message.length - 1);
    }
    return message.split('\n\nStack backtrace:').first;
  }

  static Future<Uint8List> _decodePreview(Uint8List bytes) async {
    final codec = await decodeImageBytes(
      bytes,
      getTargetSize: (width, height) {
        final scale = math.min(1.0, 320 / math.max(width, height));
        return ui.TargetImageSize(
          width: math.max(1, (width * scale).round()),
          height: math.max(1, (height * scale).round()),
        );
      },
    );
    try {
      final image = (await codec.getNextFrame()).image;
      try {
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        if (data == null) {
          throw const _CheckFailure('Could not decode the sample image');
        }
        return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
      } finally {
        image.dispose();
      }
    } finally {
      codec.dispose();
    }
  }
}

class _Cancelled implements Exception {
  const _Cancelled();
}

class _CheckFailure implements Exception {
  const _CheckFailure(this.message);
  final String message;
  @override
  String toString() => message;
}
