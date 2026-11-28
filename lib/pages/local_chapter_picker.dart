import 'package:material_ui/material_ui.dart';
import 'package:venera_edge/foundation/app.dart';
import 'package:venera_edge/foundation/history.dart';
import 'package:venera_edge/foundation/local.dart';
import 'package:venera_edge/pages/comic_details_page/comic_page.dart';
import 'package:venera_edge/utils/translations.dart';

Future<void> showLocalComicDetails(
  BuildContext context,
  LocalComic comic,
) async {
  if (!comic.isMissing && comic.comicType.comicSource != null) {
    await context.to(() => ComicPage(id: comic.id, sourceKey: comic.sourceKey));
    return;
  }
  await showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(comic.title),
      content: SingleChildScrollView(
        child: SelectableText(
          [
            comic.subtitle,
            comic.description,
            comic.tags.join(', '),
            comic.baseDir,
          ].where((value) => value.isNotEmpty).join('\n\n'),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text('Close'.tl),
        ),
      ],
    ),
  );
}

Future<void> showLocalChapterPicker(BuildContext context, LocalComic comic) {
  final chapters = comic.isMissing
      ? const <LocalChapter>[]
      : comic.availableChapters.toList();
  final canRead =
      !comic.isMissing && (!comic.hasChapters || chapters.isNotEmpty);
  final hasHistory = HistoryManager().find(comic.id, comic.comicType) != null;
  return showDialog<void>(
    context: context,
    builder: (dialogContext) => SimpleDialog(
      title: Text(comic.title),
      children: [
        SimpleDialogOption(
          onPressed: canRead
              ? () {
                  Navigator.pop(dialogContext);
                  comic.read();
                }
              : null,
          child: Text(
            comic.isMissing
                ? 'Files missing'.tl
                : canRead
                ? (hasHistory ? 'Continue'.tl : 'Read'.tl)
                : 'No downloaded chapters'.tl,
          ),
        ),
        SimpleDialogOption(
          child: Text('View Detail'.tl),
          onPressed: () {
            Navigator.pop(dialogContext);
            showLocalComicDetails(context, comic);
          },
        ),
        if (chapters.isNotEmpty) const Divider(),
        for (var i = 0; i < chapters.length; i++) ...[
          if (chapters[i].groupName != null &&
              (i == 0 || chapters[i].group != chapters[i - 1].group))
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 12, 24, 4),
              child: Text(
                chapters[i].groupName!,
                style: Theme.of(context).textTheme.titleSmall,
              ),
            ),
          SimpleDialogOption(
            child: Text(chapters[i].title),
            onPressed: () {
              Navigator.pop(dialogContext);
              comic.read(
                chapterId: chapters[i].id,
                groupName: chapters[i].groupName,
              );
            },
          ),
        ],
      ],
    ),
  );
}
