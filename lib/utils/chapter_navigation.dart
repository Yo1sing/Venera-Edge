import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/foundation/comic_source/comic_source.dart';

enum ChapterReadingOrder {
  automatic('Automatic (chapter links)'),
  source('Source order (earliest first)'),
  reverse('Source order (latest first)');

  const ChapterReadingOrder(this.label);
  final String label;

  static ChapterReadingOrder forComic(String id, String sourceKey) {
    final saved = appdata.settings['comicChapterReadingOrder'];
    final name = saved is Map ? saved['$id@$sourceKey'] : null;
    return values.firstWhere(
      (order) => order.name == name,
      orElse: () => automatic,
    );
  }

  void save(String id, String sourceKey) {
    appdata.settings.setChapterOrder(id, sourceKey, name, reading: true);
    appdata.saveData();
  }
}

/// Neighbours in one group, expressed as original, one-based chapter numbers.
class ChapterNavigation {
  const ChapterNavigation({required this.previous, required this.next});
  final int? previous;
  final int? next;

  static ({int first, int last, String? name}) groupRange(
    ComicChapters chapters,
    int current,
  ) {
    if (!chapters.isGrouped) {
      return (first: 1, last: chapters.length, name: null);
    }
    var first = 1;
    for (final group in chapters.groups) {
      final end = first + chapters.getGroup(group).length - 1;
      if (first <= current && current <= end) {
        return (first: first, last: end, name: group);
      }
      first = end + 1;
    }
    return (first: 1, last: 0, name: null);
  }

  static String? _pageKey(String value) {
    final uri = Uri.tryParse(value);
    if (uri == null ||
        !(uri.isScheme('http') || uri.isScheme('https')) ||
        uri.host.isEmpty) {
      return null;
    }
    return uri
        .removeFragment()
        .replace(path: uri.path.replaceFirst(RegExp(r'/+$'), ''))
        .toString();
  }

  /// A null link is an explicitly disabled direction. An absent, foreign,
  /// ambiguous or self-referencing link supplies no usable navigation.
  static ChapterNavigation? fromLinks(
    ComicChapters chapters,
    int current,
    Object? links,
  ) {
    if (links is! Map ||
        !links.containsKey('previous') ||
        !links.containsKey('next')) {
      return null;
    }
    final (:first, :last, name: _) = groupRange(chapters, current);
    if (current < first || current > last) return null;
    final ids = chapters.ids.skip(first - 1).take(last - first + 1).toList();
    if (_pageKey(ids[current - first]) == null) return null;
    final matches = <int?>[];
    for (final link in [links['previous'], links['next']]) {
      if (link == null) {
        matches.add(null);
        continue;
      }
      final key = link is String ? _pageKey(link) : null;
      if (key == null) return null;
      int? target;
      for (final (i, id) in ids.indexed) {
        if (_pageKey(id) != key) continue;
        if (target != null || first + i == current) return null;
        target = first + i;
      }
      if (target == null) return null;
      matches.add(target);
    }
    if (matches[0] == matches[1]) return null;
    return ChapterNavigation(previous: matches[0], next: matches[1]);
  }

  /// Extrapolate only when the explicit links agree on adjacent source IDs.
  bool? descendingFrom(int current) {
    final deltas = [
      if (previous != null) current - previous!,
      if (next != null) next! - current,
    ];
    if (deltas.isEmpty ||
        deltas.any((d) => d.abs() != 1 || d != deltas.first)) {
      return null;
    }
    return deltas.first < 0;
  }

  static int? adjacent(
    ({int first, int last, String? name}) group,
    int current, {
    required bool forward,
    required bool descending,
    Set<int>? available,
  }) {
    final step = forward != descending ? 1 : -1;
    if (current < group.first || current > group.last) return null;
    for (
      var i = current + step;
      i >= group.first && i <= group.last;
      i += step
    ) {
      if (available == null || available.contains(i)) return i;
    }
    return null;
  }
}
