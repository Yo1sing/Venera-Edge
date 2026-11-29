import 'package:material_ui/material_ui.dart';
import 'package:venera_edge/components/chapter_directory.dart';
import 'package:venera_edge/foundation/app.dart';
import 'package:venera_edge/foundation/history.dart';
import 'package:venera_edge/foundation/local.dart';
import 'package:venera_edge/pages/comic_details_page/comic_page.dart';
import 'package:venera_edge/utils/opencc.dart';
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
      title: Text(context.comicText(comic.title)),
      content: SingleChildScrollView(
        child: SelectableText(
          [
            context.comicText(comic.subtitle),
            context.comicText(comic.description),
            context.comicText(comic.tags.join(', ')),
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
  final available = {
    if (!comic.isMissing)
      for (final chapter in comic.availableChapters) chapter.number: chapter,
  };
  final canRead =
      !comic.isMissing && (!comic.hasChapters || available.isNotEmpty);
  final hasHistory = HistoryManager().find(comic.id, comic.comicType) != null;
  return showDialog<void>(
    context: context,
    builder: (dialogContext) => StatefulBuilder(
      builder: (_, update) {
        final groups = available.isEmpty
            ? const <ChapterDirectoryGroup>[]
            : chapterDirectoryGroups(
                comic.chapters!,
                comic.id,
                comic.sourceKey,
                allowed: available.keys.toSet(),
              );
        return SimpleDialog(
          title: Row(
            children: [
              Expanded(child: Text(dialogContext.comicText(comic.title))),
              if (available.isNotEmpty)
                ChapterOrderControls(
                  comicId: comic.id,
                  sourceKey: comic.sourceKey,
                  onChanged: () => update(() {}),
                ),
            ],
          ),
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
            if (available.isNotEmpty) const Divider(),
            for (final group in groups) ...[
              if (group.name != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 12, 24, 4),
                  child: Text(
                    dialogContext.comicText(group.name!),
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
              for (final number in group.numbers)
                SimpleDialogOption(
                  child: Text(dialogContext.comicText(available[number]!.title)),
                  onPressed: () {
                    Navigator.pop(dialogContext);
                    comic.read(
                      chapterId: available[number]!.id,
                      groupName: group.name,
                    );
                  },
                ),
            ],
          ],
        );
      },
    ),
  );
}
