import 'package:venera_edge/foundation/appdata.dart';
import 'chapter_title_sort.dart';

enum ChapterOrder {
  source('Source order'),
  reverse('Reversed source order'),
  titleAscending('Chapter title ascending'),
  titleDescending('Chapter title descending');

  const ChapterOrder(this.label);
  final String label;

  static ChapterOrder forComic(String id, String sourceKey) {
    final saved = appdata.settings['comicChapterOrder'];
    final value = saved is Map ? saved['$id@$sourceKey'] : null;
    return values.firstWhere(
      (order) => order.name == value,
      orElse: () =>
          appdata.settings['reverseChapterOrder'] == true ? reverse : source,
    );
  }

  void save(String id, String sourceKey) {
    appdata.settings.setChapterOrder(id, sourceKey, name);
    appdata.saveData();
  }

  /// Reorder raw indexes only; chapter IDs and stored history never change.
  List<int> apply(Iterable<int> indexes, Iterable<String> titles) {
    final result = indexes.toList();
    if (this == source) return result;
    if (this == reverse) return result.reversed.toList();
    final names = titles.toList();
    final keys = {
      for (final index in result) index: ChapterTitleSortKey(names[index]),
    };
    result.sort((a, b) {
      final compared = keys[a]!.compareTo(keys[b]!);
      if (compared == 0) return a.compareTo(b);
      return this == titleDescending ? -compared : compared;
    });
    return result;
  }
}
