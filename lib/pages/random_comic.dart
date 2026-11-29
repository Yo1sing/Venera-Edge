import 'package:material_ui/material_ui.dart';
import 'package:venera_edge/foundation/app.dart';
import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/foundation/comic_type.dart';
import 'package:venera_edge/foundation/favorites.dart';
import 'package:venera_edge/foundation/local.dart';
import 'package:venera_edge/foundation/random_comic_picker.dart';
import 'package:venera_edge/pages/comic_details_page/comic_page.dart';
import 'package:venera_edge/utils/opencc.dart';
import 'package:venera_edge/utils/translations.dart';

class RandomComicCard extends StatelessWidget {
  const RandomComicCard({super.key, this.compact = false});

  final bool compact;

  Future<void> _openPicker(BuildContext context) async {
    final comic = await showDialog<Comic>(
      context: context,
      builder: (_) => const _RandomComicDialog(),
    );
    if (comic == null || !context.mounted) return;
    if (comic is LocalComic) {
      comic.read();
      return;
    }
    final type = ComicType.fromKey(comic.sourceKey);
    if (type == ComicType.local || type.comicSource == null) {
      final downloaded = LocalManager().find(comic.id, type);
      if (downloaded != null) {
        downloaded.read();
      } else {
        context.showMessage(
          message:
              (type == ComicType.local
                      ? 'Local comic not found'
                      : 'Comic source not found')
                  .tl,
        );
      }
      return;
    }
    context.to(
      () => ComicPage(
        id: comic.id,
        sourceKey: comic.sourceKey,
        title: comic.title,
        cover: comic.cover,
      ),
    );
  }

  @override
  Widget build(BuildContext context) => SliverToBoxAdapter(
    child: Card(
      margin: EdgeInsets.symmetric(horizontal: 16, vertical: compact ? 3 : 8),
      child: ListTile(
        leading: const Icon(Icons.shuffle),
        title: Text('Random comic'.tl),
        trailing: const Icon(Icons.chevron_right_rounded),
        onTap: () => _openPicker(context),
      ),
    ),
  );
}

class _RandomComicDialog extends StatefulWidget {
  const _RandomComicDialog();

  @override
  State<_RandomComicDialog> createState() => _RandomComicDialogState();
}

class _RandomComicDialogState extends State<_RandomComicDialog> {
  RandomComicCollection collection = RandomComicCollection.favorites;
  RandomComicStatus status = RandomComicStatus.any;
  String folder = '';
  Comic? result;
  String? message;
  bool busy = false;

  void _change(VoidCallback change) {
    setState(() {
      change();
      result = null;
      message = null;
    });
  }

  Future<void> _draw() async {
    if (busy) return;
    if (collection == RandomComicCollection.favorites &&
        folder.isNotEmpty &&
        !LocalFavoritesManager().counts.containsKey(folder)) {
      setState(() {
        result = null;
        message = 'Favorite folder unavailable'.tl;
      });
      return;
    }
    setState(() => busy = true);
    try {
      final next = await RandomComicPicker.draw(
        collection: collection,
        status: status,
        folder: folder.isEmpty ? null : folder,
        previous: result,
      );
      if (!mounted) return;
      setState(() {
        result = next;
        message = next == null ? 'No random comic candidate'.tl : null;
        busy = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        result = null;
        message = error.toString();
        busy = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final folders = LocalFavoritesManager().counts.keys;
    return AlertDialog(
      scrollable: true,
      title: Text('Random comic'.tl),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          DropdownButtonFormField<RandomComicCollection>(
            initialValue: collection,
            isExpanded: true,
            decoration: InputDecoration(labelText: 'From'.tl),
            items: [
              for (final entry in const {
                RandomComicCollection.favorites: 'Favorites',
                RandomComicCollection.history: 'History',
                RandomComicCollection.local: 'Local',
              }.entries)
                DropdownMenuItem(value: entry.key, child: Text(entry.value.tl)),
            ],
            onChanged: busy
                ? null
                : (value) => _change(() => collection = value!),
          ),
          if (collection == RandomComicCollection.favorites)
            DropdownButtonFormField<String>(
              initialValue: folder,
              isExpanded: true,
              decoration: InputDecoration(labelText: 'Folder'.tl),
              items: [
                DropdownMenuItem(value: '', child: Text('All'.tl)),
                for (final name in folders)
                  DropdownMenuItem(
                    value: name,
                    child: Text(name, overflow: TextOverflow.ellipsis),
                  ),
                if (folder.isNotEmpty && !folders.contains(folder))
                  DropdownMenuItem(
                    value: folder,
                    enabled: false,
                    child: Text('Favorite folder unavailable'.tl),
                  ),
              ],
              onChanged: busy
                  ? null
                  : (value) => _change(() => folder = value!),
            ),
          DropdownButtonFormField<RandomComicStatus>(
            initialValue: status,
            isExpanded: true,
            decoration: InputDecoration(labelText: 'Reading status'.tl),
            items: [
              for (final entry in const {
                RandomComicStatus.any: 'All',
                RandomComicStatus.notStarted: 'Not started',
                RandomComicStatus.inProgress: 'In progress',
                RandomComicStatus.completed: 'Finished reading',
              }.entries)
                DropdownMenuItem(value: entry.key, child: Text(entry.value.tl)),
            ],
            onChanged: busy ? null : (value) => _change(() => status = value!),
          ),
          if (busy)
            const LinearProgressIndicator()
          else if (result != null || message != null)
            Padding(
              padding: const EdgeInsets.only(top: 16),
              child: Text(
                result == null ? message! : context.comicText(result!.title),
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text('Close'.tl),
        ),
        TextButton.icon(
          icon: const Icon(Icons.shuffle),
          onPressed: busy ? null : _draw,
          label: Text((result == null ? 'Pick' : 'Pick again').tl),
        ),
        if (result != null)
          FilledButton(
            onPressed: busy ? null : () => Navigator.pop(context, result),
            child: Text('Open'.tl),
          ),
      ],
    );
  }
}
