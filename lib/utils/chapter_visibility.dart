import 'package:venera_edge/foundation/comic_source/comic_source.dart';

abstract final class ChapterVisibility {
  /// Returns zero-based indexes within each source group. Offline eligibility
  /// uses one-based original chapter numbers, just like the reader.
  static List<List<int>> grouped(
    ComicChapters chapters, {
    required bool hideDuplicates,
    Set<int>? allowed,
  }) {
    final groups = chapters.isGrouped
        ? chapters.groups.map(chapters.getGroup)
        : [chapters.allChapters];
    final seen = <(String, String)>{};
    final result = <List<int>>[];
    var raw = 0;
    for (final group in groups) {
      final visible = <int>[];
      for (final (index, entry) in group.entries.indexed) {
        raw++;
        if (allowed != null && !allowed.contains(raw)) continue;
        if (hideDuplicates) {
          final title = entry.value.trim().toLowerCase().replaceAll(
            RegExp(r'\s+'),
            ' ',
          );
          if (!seen.add((entry.key, title))) continue;
        }
        visible.add(index);
      }
      result.add(visible);
    }
    return result;
  }

  static List<int> flat(
    ComicChapters chapters, {
    required bool hideDuplicates,
    Set<int>? allowed,
  }) {
    final groups = grouped(
      chapters,
      hideDuplicates: hideDuplicates,
      allowed: allowed,
    );
    if (!chapters.isGrouped) return groups.single;
    final result = <int>[];
    var offset = 0;
    for (final (i, visible) in groups.indexed) {
      result.addAll(visible.map((index) => offset + index));
      offset += chapters.getGroupByIndex(i).length;
    }
    return result;
  }
}
