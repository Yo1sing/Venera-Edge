import 'dart:convert';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:venera_edge/components/components.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/foundation/js_engine.dart';

import 'package:flutter/widgets.dart' show ChangeNotifier;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:venera_edge/src/rust/api/history.dart' show ComicKey;
import 'package:venera_edge/src/rust/api/local.dart' as backend;
import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/foundation/comic_type.dart';
import 'package:venera_edge/foundation/favorites.dart';
import 'package:venera_edge/foundation/log.dart';
import 'package:venera_edge/network/download.dart';
import 'package:venera_edge/pages/reader/reader.dart';
import 'package:venera_edge/utils/io.dart';
import 'package:venera_edge/utils/translations.dart';

import 'app.dart';
import 'history.dart';

part 'local_library.dart';

typedef LocalChapter = ({
  String id,
  String title,
  int number,
  int chapter,
  int? group,
  String? groupName,
});

class LocalComic with HistoryMixin implements Comic {
  @override
  final String id;

  @override
  final String title;

  @override
  final String subtitle;

  @override
  final List<String> tags;

  /// The name of the directory where the comic is stored
  final String directory;

  /// key: chapter id, value: chapter title
  ///
  /// chapter id is the name of the directory in `LocalManager.path/$directory`
  final ComicChapters? chapters;

  bool get hasChapters => chapters != null;

  /// relative path to the cover image
  @override
  final String cover;

  final ComicType comicType;

  final List<String> downloadedChapters;

  final DateTime createdAt;

  final bool isMissing;
  @override
  final String description;

  const LocalComic({
    required this.id,
    required this.title,
    required this.subtitle,
    required this.tags,
    required this.directory,
    required this.chapters,
    required this.cover,
    required this.comicType,
    required this.downloadedChapters,
    required this.createdAt,
    this.isMissing = false,
    this.description = '',
  });

  LocalComic.fromBackend(Map<String, dynamic> row)
    : id = row['id'],
      isMissing = row['is_missing'] ?? false,
      description = row['description'] ?? '',
      title = row['title'],
      subtitle = row['subtitle'],
      tags = List<String>.from(row['tags']),
      directory = row['directory'],
      chapters = ComicChapters.fromJsonOrNull(row['chapters']),
      cover = row['cover'],
      comicType = ComicType(row['comic_type']),
      downloadedChapters = List<String>.from(row['downloaded_chapters']),
      createdAt = DateTime.fromMillisecondsSinceEpoch(row['created_at']);

  File get coverFile => File(FilePath.join(baseDir, cover));

  Future<int> get diskSize async {
    final path = baseDir;
    if (path.startsWith('android://')) {
      final bytes = await const MethodChannel(
        'venera/local_library',
      ).invokeMethod<int>('storageBytes', path);
      if (bytes == null || bytes < 0) {
        throw FileSystemException('File size unavailable', path);
      }
      return bytes;
    }
    final dir = Directory(path);
    if (!await dir.exists()) {
      throw FileSystemException('Directory unavailable', dir.path);
    }
    var bytes = 0;
    await for (final entry in dir.list(recursive: true, followLinks: false)) {
      if (entry is File) bytes += await entry.length();
    }
    return bytes;
  }

  String get baseDir =>
      (directory.startsWith('android://') ||
          directory.startsWith('/') ||
          directory.startsWith('\\') ||
          p.isAbsolute(directory))
      ? directory
      : FilePath.join(LocalManager().path, directory);

  @override
  String get sourceKey =>
      comicType == ComicType.local ? "local" : comicType.sourceKey;

  @override
  Map<String, dynamic> toJson() {
    return {
      "title": title,
      "cover": cover,
      "id": id,
      "subTitle": subtitle,
      "tags": tags,
      "description": description,
      "sourceKey": sourceKey,
      "chapters": chapters?.toJson(),
    };
  }

  @override
  int? get maxPage => null;

  Iterable<LocalChapter> get availableChapters sync* {
    final chapters = this.chapters;
    if (chapters == null) return;
    final downloaded = downloadedChapters.toSet();
    final Iterable<(String?, Map<String, String>)> groups = chapters.isGrouped
        ? chapters.groups.map((name) => (name, chapters.getGroup(name)))
        : [(null, chapters.allChapters)];
    var number = 0;
    var group = 0;
    for (final (name, entries) in groups) {
      group++;
      var chapter = 0;
      for (final entry in entries.entries) {
        number++;
        chapter++;
        if (downloaded.contains(entry.key)) {
          yield (
            id: entry.key,
            title: entry.value,
            number: number,
            chapter: chapter,
            group: name == null ? null : group,
            groupName: name,
          );
        }
      }
    }
  }

  void read({String? chapterId, String? groupName}) {
    final comic = LocalManager().find(id, comicType);
    if (comic == null || comic.isMissing) {
      App.rootContext.showMessage(message: 'Files missing'.tl);
      return;
    }
    final history = HistoryManager().find(id, comicType);
    final available = comic.availableChapters.toList();
    int chapter = 1;
    int? page = history?.page;
    if (comic.hasChapters) {
      LocalChapter? selected;
      if (chapterId != null) {
        selected = available.where((item) {
          return item.id == chapterId &&
              (groupName == null || item.groupName == groupName);
        }).firstOrNull;
        page = 1;
      } else {
        selected = available.where((item) {
          if (history == null) return false;
          if (history.group == null) return item.number == history.ep;
          return item.chapter == history.ep && item.group == history.group;
        }).firstOrNull;
        if (selected == null) {
          final start = LocalManager().readingStart(comic);
          selected = available.where((item) {
            return item.chapter == start?.chapter && item.group == start?.group;
          }).firstOrNull;
          page = 1;
        }
      }
      if (selected == null) {
        App.rootContext.showMessage(message: 'No downloaded chapters'.tl);
        return;
      }
      chapter = selected.number;
    }
    App.rootContext.to(
      () => Reader(
        type: comicType,
        cid: id,
        name: comic.title,
        chapters: comic.chapters,
        initialChapter: chapter,
        initialPage: page,
        offlineChapters: comic.hasChapters
            ? available.map((item) => item.number).toSet()
            : {1},
        history: history ?? History.fromModel(model: comic, ep: 0, page: 0),
        author: comic.subtitle,
        tags: comic.tags,
      ),
    );
  }

  @override
  HistoryType get historyType => comicType;

  @override
  String? get subTitle => subtitle;

  @override
  String? get language => null;

  @override
  String? get favoriteId => null;

  @override
  double? get stars => null;
}

class LocalManager with ChangeNotifier {
  static LocalManager? _instance;

  LocalManager._();

  factory LocalManager() {
    return _instance ??= LocalManager._();
  }

  late backend.LocalStore _store;
  late final library = LocalLibrary._(this, notifyListeners);

  /// path to the directory where all the comics are stored
  late String path;
  int refreshGeneration = 0;

  Directory get directory => Directory(path);

  Future<String?> setNewPath(String newPath) async {
    try {
      final result = await DownloadQueueView.moveStorage(newPath);
      path = result['path'] as String;
      notifyListeners();
      final warnings = List<String>.from(result['warnings']);
      return warnings.isEmpty ? null : warnings.join('\n');
    } catch (error, stack) {
      Log.error('Storage', error, stack);
      return error.toString();
    }
  }

  Future<String> _platformDefault() async {
    if (App.isAndroid) {
      final external = await getExternalStorageDirectories();
      if (external != null && external.isNotEmpty) {
        return FilePath.join(external.first.path, 'local');
      }
    } else if (App.isIOS) {
      final documents = await getApplicationDocumentsDirectory();
      return FilePath.join(documents.path, 'local');
    }
    return FilePath.join(App.dataPath, 'local');
  }

  Future<void> init() async {
    _store = await backend.LocalStore.open(path: '${App.dataPath}/local.db');
    await JsEngine().ensureInit();
    path = await backend.initializeStorage(
      runtime: JsEngine().runtime,
      dataPath: App.dataPath,
      defaultPath: await _platformDefault(),
      preferExistingInData: App.isIOS,
      android: App.isAndroid,
    );
    await ComicSourceManager().ensureInit();
  }

  List<LocalComic> _comics(String json) => (jsonDecode(json) as List)
      .map((row) => LocalComic.fromBackend(Map<String, dynamic>.from(row)))
      .toList();
  List<LocalComic> getComics(
    LocalSortType sortType, {
    String? keyword,
    int? folder,
    bool uncategorized = false,
  }) => _comics(
    _store.listCategory(
      sort: sortType.value,
      keyword: keyword,
      folder: folder,
      uncategorized: uncategorized,
    ),
  );
  LocalComic? find(String id, ComicType comicType) {
    final json = _store.find(id: id, comicType: comicType.value);
    return json == null ? null : LocalComic.fromBackend(jsonDecode(json));
  }

  backend.ReadingStart? readingStart(LocalComic comic) =>
      _store.readingStart(id: comic.id, comicType: comic.comicType.value);

  @override
  void dispose() {
    _store.close();
    _store.dispose();
    super.dispose();
  }

  List<LocalComic> getRecent() =>
      _comics(_store.list(sort: 'time_desc', limit: 20));
  int get count => _store.count();
  List<LocalComic> search(String keyword) =>
      _comics(_store.list(sort: 'time_desc', keyword: keyword));

  Future<List<String>> getImages(String id, ComicType type, Object ep) async {
    final result = await runOperation({
      'mode': 'images',
      'id': id,
      'type': type.value,
      'episode': ep,
    }, showProgress: false);
    final errors = result['errors'] as List;
    if (errors.isNotEmpty) throw StateError(errors.first['error']);
    return List<String>.from(result['images']);
  }

  bool isDownloaded(
    String id,
    ComicType type, [
    int? ep,
    ComicChapters? chapters,
  ]) => _store.downloaded(
    id: id,
    comicType: type.value,
    episode: ep,
    chaptersJson: chapters == null ? null : jsonEncode(chapters.toJson()),
  );

  List<DownloadTask> downloadingTasks = [];

  bool isDownloading(String id, ComicType type) {
    return downloadingTasks.any(
      (element) => element.id == id && element.comicType == type,
    );
  }

  void applyDownloadSnapshot(List<DownloadTask> tasks) {
    downloadingTasks = tasks;
    notifyListeners();
  }

  void removeTask(DownloadTask task) => task.cancel();
  void moveToFirst(DownloadTask task) =>
      DownloadQueueView.command(task.queueKey, 'first');
  Future<void> restoreDownloadingTasks() => DownloadQueueView.initialize();
  void addTask(DownloadTask task) => DownloadQueueView.add(task);

  Future<void> refreshLibrary() async {
    try {
      final result = await runOperation({'mode': 'refresh'});
      final summary = result['refresh'];
      if (summary == null || result['cancelled'] == true) return;
      App.rootContext.showMessage(
        message: 'Discovered @new, updated @updated, missing @missing'
            .tlParams({
              'new': summary['discovered'],
              'updated': summary['updated'],
              'missing': summary['missing'],
            }),
      );
    } catch (error, stack) {
      Log.error('Local Comics', error, stack);
      App.rootContext.showMessage(message: error.toString());
    }
  }

  Future<Map<String, dynamic>> runOperation(
    Map<String, dynamic> request, {
    bool showProgress = true,
  }) async {
    final mode = request['mode'];
    final operation = await backend.LocalOperation.start(
      runtime: JsEngine().runtime,
      optionsJson: jsonEncode({
        'data_path': App.dataPath,
        'cache_path': App.cachePath,
        'local_path': path,
        'traditional': App.locale.countryCode == 'TW',
        'at_end': appdata.settings['newFavoriteAddTo'] == 'end',
      }),
      requestJson: jsonEncode(request),
    );
    final controller = showProgress
        ? showLoadingDialog(
            App.rootContext,
            barrierDismissible: false,
            onCancel: operation.cancel,
            message: mode == 'refresh'
                ? 'Refresh local library'.tl
                : mode == 'export'
                ? 'Exporting'.tl
                : null,
            withProgress: mode == 'export',
          )
        : null;
    try {
      while (true) {
        final encoded = await operation.next();
        if (encoded == null) throw StateError('Missing local operation result');
        final event = jsonDecode(encoded);
        if (event['kind'] == 'progress') {
          if (mode == 'export') {
            controller?.setProgress(event['current'] / event['total']);
          } else {
            controller?.setMessage(event['path']);
          }
          continue;
        }
        final result = Map<String, dynamic>.from(event['result']);
        if (mode == 'refresh') {
          if (result['refresh'] != null) {
            refreshGeneration++;
            notifyListeners();
          }
        } else if (mode != 'images' && mode != 'recover' && mode != 'export') {
          notifyListeners();
          LocalFavoritesManager().initCounts();
          HistoryManager().notifyExternalChanges();
        }
        final errors = (result['errors'] as List).cast<Map<String, dynamic>>();
        if (errors.isNotEmpty) {
          String messages({required bool localized}) => errors.map((error) {
            final target = error['path'] ?? error['id'];
            final raw = error['error'] as String;
            final detail = localized ? _localOperationError(raw) : raw;
            return target == null ? detail : '$target\n$detail';
          }).join('\n');
          Log.error('Local Comics', messages(localized: false));
          if (showProgress) {
            controller?.close();
            App.rootContext.showMessage(message: messages(localized: true));
          }
        }
        final export = result['export_path'] as String?;
        if (export != null && result['cancelled'] != true) {
          controller?.close();
          final file = File(export);
          await saveFile(file: file, filename: file.name);
        }
        return result;
      }
    } finally {
      controller?.close();
      operation.cancel();
      operation.dispose();
    }
  }

  Future<bool> deleteComic(
    LocalComic comic, [
    bool removeFileOnDisk = true,
  ]) async {
    final result = await runOperation({
      'mode': 'delete',
      'keys': [
        {'id': comic.id, 'type': comic.comicType.value},
      ],
      'remove_files': removeFileOnDisk,
      'local_only': true,
    });
    return (result['removed'] as List).isNotEmpty;
  }

  Future<bool> deleteComicChapters(
    LocalComic comic,
    List<String> chapters,
  ) async {
    if (chapters.isEmpty) return false;
    final result = await runOperation({
      'mode': 'chapters',
      'keys': [
        {'id': comic.id, 'type': comic.comicType.value},
      ],
      'chapters': chapters,
    });
    return (result['removed'] as List).isNotEmpty;
  }

  Future<bool> batchDeleteComics(
    List<LocalComic> comics, [
    bool removeFileOnDisk = true,
    bool removeFavoriteAndHistory = true,
  ]) async {
    if (comics.isEmpty) return false;
    final result = await runOperation({
      'mode': 'delete',
      'keys': comics
          .map((comic) => {'id': comic.id, 'type': comic.comicType.value})
          .toList(),
      'remove_files': removeFileOnDisk,
      'clear_associations': removeFavoriteAndHistory,
    });
    return (result['removed'] as List).isNotEmpty;
  }
}

String _localOperationError(String error) {
  if (error == 'No images found in comic directory') return error.tl;
  const emptyChapter = 'Chapter has no images: ';
  if (error.startsWith(emptyChapter)) {
    return 'Chapter has no images: @path'.tlParams({
      'path': error.substring(emptyChapter.length),
    });
  }
  const nestedChapter = 'Nested chapter directory: ';
  if (error.startsWith(nestedChapter)) {
    return 'Nested chapter directory: @path'.tlParams({
      'path': error.substring(nestedChapter.length),
    });
  }
  return error;
}

enum LocalSortType {
  custom("custom"),
  name("name"),
  timeAsc("time_asc"),
  timeDesc("time_desc");

  final String value;

  const LocalSortType(this.value);

  static LocalSortType fromString(String value) {
    for (var type in values) {
      if (type.value == value) {
        return type;
      }
    }
    return name;
  }
}
