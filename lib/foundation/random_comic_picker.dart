import 'dart:math';

import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/foundation/comic_type.dart';
import 'package:venera_edge/foundation/favorites.dart';
import 'package:venera_edge/foundation/history.dart';
import 'package:venera_edge/foundation/local.dart';

enum RandomComicCollection { favorites, history, local }

enum RandomComicStatus { any, notStarted, inProgress, completed }

abstract final class RandomComicPicker {
  static ComicID _key(Comic comic) => ComicID(switch (comic) {
    FavoriteItem item => item.type,
    History item => item.type,
    LocalComic item => item.comicType,
    _ => ComicType.fromKey(comic.sourceKey),
  }, comic.id);

  static RandomComicStatus _status(History? history, ComicChapters? chapters) {
    if (history == null) return RandomComicStatus.notStarted;
    final completed = history.bookCompleted;
    if (completed != null) {
      return completed
          ? RandomComicStatus.completed
          : RandomComicStatus.inProgress;
    }
    // Older records only store progress in the most recently opened chapter.
    final lastPage = history.maxPage;
    if (lastPage == null || lastPage <= 0 || history.page < lastPage) {
      return RandomComicStatus.inProgress;
    }
    if (chapters != null && chapters.ids.isNotEmpty) {
      final atLastChapter = chapters.isGrouped
          ? history.group == chapters.groupCount &&
                history.ep ==
                    chapters.getGroupByIndex(chapters.groupCount - 1).length
          : history.ep == chapters.length;
      if (!atLastChapter) return RandomComicStatus.inProgress;
    }
    return RandomComicStatus.completed;
  }

  static Future<Comic?> draw({
    required RandomComicCollection collection,
    required RandomComicStatus status,
    String? folder,
    Comic? previous,
  }) async {
    if (collection == RandomComicCollection.history &&
        status == RandomComicStatus.notStarted) {
      return null;
    }
    final history =
        status != RandomComicStatus.any ||
            collection == RandomComicCollection.history
        ? HistoryManager().getAll()
        : const <History>[];
    final needsChapterInfo =
        (status == RandomComicStatus.completed ||
            status == RandomComicStatus.inProgress) &&
        history.any((entry) => entry.bookCompleted == null);
    final local = collection == RandomComicCollection.local || needsChapterInfo
        ? LocalManager().getComics(LocalSortType.timeDesc)
        : const <LocalComic>[];
    final List<Comic> candidates = switch (collection) {
      RandomComicCollection.history => history,
      RandomComicCollection.local => local,
      RandomComicCollection.favorites =>
        folder == null
            ? await LocalFavoritesManager().getAllComicsAsync()
            : await LocalFavoritesManager().getFolderComicsAsync(folder),
    };
    return pick(
      candidates,
      status: status,
      history: history,
      local: local,
      previous: previous,
    );
  }

  static Comic? pick(
    Iterable<Comic> comics, {
    required RandomComicStatus status,
    Iterable<History> history = const [],
    Iterable<LocalComic> local = const [],
    Comic? previous,
  }) {
    final records = {for (final item in history) _key(item): item};
    final chapters = {for (final item in local) _key(item): item.chapters};
    final candidates = <ComicID, Comic>{};
    for (final comic in comics) {
      final key = _key(comic);
      if (status == RandomComicStatus.any ||
          _status(records[key], chapters[key]) == status) {
        candidates[key] = comic;
      }
    }
    if (previous != null && candidates.length > 1) {
      candidates.remove(_key(previous));
    }
    if (candidates.isEmpty) return null;
    return candidates.values.elementAt(Random().nextInt(candidates.length));
  }
}
