import 'package:material_ui/material_ui.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/utils/chapter_navigation.dart';
import 'package:venera_edge/utils/chapter_order.dart';
import 'package:venera_edge/utils/chapter_visibility.dart';
import 'package:venera_edge/utils/translations.dart';

/// Numbers always index the original source (one-based), including offline books.
typedef ChapterDirectoryGroup = ({
  String? name,
  int groupIndex,
  int offset,
  List<int> numbers,
});

List<ChapterDirectoryGroup> chapterDirectoryGroups(
  ComicChapters chapters,
  String comicId,
  String sourceKey, {
  Set<int>? allowed,
}) {
  final order = ChapterOrder.forComic(comicId, sourceKey);
  final hide =
      appdata.settings.getReaderSetting(
        comicId,
        sourceKey,
        'hideDuplicateChapters',
      ) ==
      true;
  if (!chapters.isGrouped) {
    final visible = ChapterVisibility.flat(
      chapters,
      hideDuplicates: hide,
      allowed: allowed,
    );
    return [
      (
        name: null,
        groupIndex: 0,
        offset: 0,
        numbers: [for (final i in order.apply(visible, chapters.titles)) i + 1],
      ),
    ];
  }
  final visible = ChapterVisibility.grouped(
    chapters,
    hideDuplicates: hide,
    allowed: allowed,
  );
  final groups = <ChapterDirectoryGroup>[];
  var offset = 0;
  for (final (index, name) in chapters.groups.indexed) {
    final group = chapters.getGroup(name);
    if (visible[index].isNotEmpty) {
      groups.add((
        name: name,
        groupIndex: index,
        offset: offset,
        numbers: [
          for (final i in order.apply(visible[index], group.values))
            offset + i + 1,
        ],
      ));
    }
    offset += group.length;
  }
  return groups;
}

class ChapterOrderControls extends StatelessWidget {
  const ChapterOrderControls({
    super.key,
    required this.comicId,
    required this.sourceKey,
    required this.onChanged,
    this.onReadingOrderChanged,
  });

  final String comicId;
  final String sourceKey;
  final VoidCallback onChanged;
  final VoidCallback? onReadingOrderChanged;

  @override
  Widget build(BuildContext context) {
    final reading = ChapterReadingOrder.forComic(comicId, sourceKey);
    final display = ChapterOrder.forComic(comicId, sourceKey);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        PopupMenuButton<ChapterReadingOrder>(
          key: const Key('chapter-reading-order'),
          tooltip: 'Chapter reading order'.tl,
          icon: const Icon(Icons.swap_vert),
          initialValue: reading,
          itemBuilder: (_) => [
            for (final order in ChapterReadingOrder.values)
              CheckedPopupMenuItem(
                value: order,
                checked: reading == order,
                child: Text(order.label.tl),
              ),
          ],
          onSelected: (order) {
            if (order == reading) return;
            order.save(comicId, sourceKey);
            onReadingOrderChanged?.call();
            onChanged();
          },
        ),
        PopupMenuButton<ChapterOrder>(
          key: const Key('chapter-order'),
          tooltip: 'Directory display order'.tl,
          icon: const Icon(Icons.sort),
          initialValue: display,
          itemBuilder: (_) => [
            for (final order in ChapterOrder.values)
              CheckedPopupMenuItem(
                value: order,
                checked: display == order,
                child: Text(order.label.tl),
              ),
          ],
          onSelected: (order) {
            if (order == display) return;
            order.save(comicId, sourceKey);
            onChanged();
          },
        ),
      ],
    );
  }
}
