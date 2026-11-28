import 'package:material_ui/material_ui.dart';
import 'package:venera_edge/components/components.dart';
import 'package:venera_edge/foundation/app.dart';
import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/foundation/comic_type.dart';
import 'package:venera_edge/foundation/local.dart';
import 'package:venera_edge/foundation/read_later.dart';
import 'package:venera_edge/pages/comic_details_page/comic_page.dart';
import 'package:venera_edge/pages/favorites/favorites_page.dart';
import 'package:venera_edge/utils/translations.dart';

void openReadLaterComic(
  BuildContext context,
  ReadLaterComic comic, [
  int? heroId,
]) {
  final source = ComicSource.find(comic.sourceKey) ?? comic.type.comicSource;
  if (comic.type == ComicType.local || source == null) {
    final local = LocalManager().find(comic.id, comic.type);
    if (local != null) {
      local.read();
    } else {
      final message = comic.type == ComicType.local
          ? 'Local comic not found'
          : 'Comic source not found';
      context.showMessage(message: message.tl);
    }
    return;
  }
  context.to(
    () => ComicPage(
      id: comic.id,
      sourceKey: source.key,
      cover: comic.cover,
      title: comic.title,
      heroID: heroId,
    ),
  );
}

class ReadLaterPage extends StatefulWidget {
  const ReadLaterPage({super.key});

  @override
  State<ReadLaterPage> createState() => _ReadLaterPageState();
}

class _ReadLaterPageState extends State<ReadLaterPage> {
  final manager = ReadLaterManager();
  late List<ReadLaterComic> comics;
  final selected = <ReadLaterComic, bool>{};
  final search = TextEditingController();
  bool searching = false;
  bool selecting = false;

  @override
  void initState() {
    super.initState();
    comics = manager.getAll();
    manager.addListener(_refresh);
  }

  @override
  void dispose() {
    manager.removeListener(_refresh);
    search.dispose();
    super.dispose();
  }

  void _refresh() {
    setState(() {
      comics = manager.getAll(keyword: search.text);
      selected.removeWhere((comic, _) => !comics.contains(comic));
      if (selected.isEmpty) selecting = false;
    });
  }

  void _back() {
    if (selecting) {
      setState(() {
        selecting = false;
        selected.clear();
      });
    } else if (searching) {
      searching = false;
      search.clear();
      _refresh();
    } else {
      context.pop();
    }
  }

  void _select(ReadLaterComic comic) {
    setState(() {
      if (selected.remove(comic) == null) selected[comic] = true;
      selecting = selected.isNotEmpty;
    });
  }

  void _remove(Iterable<ReadLaterComic> entries) {
    final removed = entries.toList();
    if (removed.isEmpty) return;
    manager.removeMany(removed);
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            'Removed @count items'.tlParams({'count': removed.length}),
          ),
          action: SnackBarAction(
            label: 'Undo'.tl,
            onPressed: () => manager.restore(removed),
          ),
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !selecting && !searching,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _back();
      },
      child: Scaffold(
        body: SmoothCustomScrollView(
          slivers: [
            SliverAppbar(
              leading: IconButton(
                tooltip: (selecting || searching ? 'Cancel' : 'Back').tl,
                icon: Icon(
                  selecting || searching ? Icons.close : Icons.arrow_back,
                ),
                onPressed: _back,
              ),
              title: selecting
                  ? Text(selected.length.toString())
                  : searching
                  ? TextField(
                      controller: search,
                      autofocus: true,
                      decoration: InputDecoration(hintText: 'Search'.tl),
                      onChanged: (_) => _refresh(),
                    )
                  : Text('Read later'.tl),
              actions: selecting
                  ? [
                      IconButton(
                        icon: const Icon(Icons.select_all),
                        tooltip: 'Select All'.tl,
                        onPressed: () => setState(
                          () => selected.addAll({
                            for (final c in comics) c: true,
                          }),
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.favorite_border),
                        tooltip: 'Add to favorites'.tl,
                        onPressed: selected.isEmpty
                            ? null
                            : () => addFavorite(selected.keys.toList()),
                      ),
                      IconButton(
                        icon: const Icon(Icons.delete_outline),
                        tooltip: 'Delete'.tl,
                        onPressed: selected.isEmpty
                            ? null
                            : () => _remove(selected.keys),
                      ),
                    ]
                  : [
                      if (!searching)
                        IconButton(
                          icon: const Icon(Icons.search),
                          tooltip: 'Search'.tl,
                          onPressed: () => setState(() => searching = true),
                        ),
                      IconButton(
                        icon: const Icon(Icons.checklist),
                        tooltip: 'Multi-Select'.tl,
                        onPressed: comics.isEmpty
                            ? null
                            : () => setState(() => selecting = true),
                      ),
                      if (!searching)
                        IconButton(
                          icon: const Icon(Icons.delete_sweep_outlined),
                          tooltip: 'Clear'.tl,
                          onPressed: comics.isEmpty
                              ? null
                              : () => _remove(comics),
                        ),
                    ],
            ),
            if (comics.isEmpty)
              SliverFillRemaining(child: Center(child: Text('No comics'.tl)))
            else
              SliverGridComics(
                comics: comics,
                selections: selecting ? selected : null,
                onLongPressed: (comic, _) => _select(comic as ReadLaterComic),
                onTap: (comic, heroId) => selecting
                    ? _select(comic as ReadLaterComic)
                    : openReadLaterComic(
                        context,
                        comic as ReadLaterComic,
                        heroId,
                      ),
                badgeBuilder: (comic) => comic.sourceKey == 'local'
                    ? 'Local'.tl
                    : ComicSource.find(comic.sourceKey)?.name ??
                          'Unavailable'.tl,
              ),
          ],
        ),
      ),
    );
  }
}
