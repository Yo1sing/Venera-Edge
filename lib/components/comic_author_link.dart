import 'package:material_ui/material_ui.dart';
import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/foundation/log.dart';
import 'package:venera_edge/utils/opencc.dart';

PageJumpTarget? authorSearchTarget(
  ComicSource source,
  String author, {
  String? namespace,
}) {
  final query = author.trim();
  if (query.isEmpty) return null;
  if (namespace != null) {
    try {
      final target = source.handleClickTagEvent?.call(namespace, author);
      if (target?.page == 'category' &&
          source.categoryData != null &&
          source.categoryComicsData != null &&
          target!.attributes?['category'] is String) {
        return target;
      }
      if (target?.page == 'search' &&
          source.searchPageData != null &&
          (target!.attributes?['text'] ?? target.attributes?['keyword'])
              is String) {
        return target;
      }
    } catch (error, stack) {
      Log.error('Author search', error, stack);
    }
  }
  if (source.searchPageData == null) return null;
  return PageJumpTarget(source.key, 'search', {'text': query});
}

class ComicAuthorLink extends StatelessWidget {
  const ComicAuthorLink({super.key, required this.comic, this.style});

  final ComicDetails comic;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    final subtitle = comic.subTitle ?? '';
    final author = subtitle.trim();
    final source = ComicSource.find(comic.sourceKey);
    String? namespace;
    String? tag;
    for (final entry in comic.tags.entries) {
      if (!isAuthorNamespace(entry.key)) continue;
      for (final value in entry.value) {
        if (value.trim() == author) {
          namespace = entry.key;
          tag = value;
          break;
        }
      }
      if (tag != null) break;
    }
    final enabled =
        author.isNotEmpty &&
        source != null &&
        (source.searchPageData != null ||
            (namespace != null && source.handleClickTagEvent != null));
    return SelectableText(
      context.comicText(subtitle),
      style: enabled
          ? (style ?? const TextStyle()).copyWith(
              color: Theme.of(context).colorScheme.primary,
            )
          : style,
      onTap: enabled
          ? () => authorSearchTarget(
              source,
              tag ?? subtitle,
              namespace: namespace,
            )?.jump(context)
          : null,
    );
  }
}
