import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:venera_edge/components/components.dart';
import 'package:venera_edge/foundation/app.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/foundation/comic_type.dart';
import 'package:venera_edge/foundation/local.dart';
import 'package:venera_edge/foundation/log.dart';
import 'package:venera_edge/pages/downloading_page.dart';
import 'package:venera_edge/pages/favorites/favorites_page.dart';
import 'package:venera_edge/pages/local_chapter_picker.dart';
import 'package:venera_edge/utils/io.dart';
import 'package:venera_edge/utils/opencc.dart';
import 'package:venera_edge/utils/translations.dart';
import 'package:url_launcher/url_launcher_string.dart';

typedef _Category = ({int id, String name});

const _uncategorized = 0;

class LocalComicsPage extends StatefulWidget {
  const LocalComicsPage({super.key});

  @override
  State<LocalComicsPage> createState() => _LocalComicsPageState();
}

class _LocalComicsPageState extends State<LocalComicsPage> {
  late List<LocalComic> comics;

  late LocalSortType sortType;

  final searchController = TextEditingController();

  bool searchMode = false;

  bool multiSelectMode = false;

  Map<LocalComic, bool> selectedComics = {};

  final manager = LocalManager();
  int? category;
  List<_Category> folders = [];

  (String, int) comicKey(LocalComic comic) => (comic.id, comic.comicType.value);

  void loadComics() {
    folders = manager.library.folders;
    if (category != _uncategorized && !folders.any((f) => f.id == category)) {
      category = null;
    }
    final keyword = searchController.text;
    comics = manager.getComics(
      sortType,
      keyword: keyword.isEmpty ? null : keyword,
      folder: category == _uncategorized ? null : category,
      uncategorized: category == _uncategorized,
    );
    final selected = selectedComics.keys.map(comicKey).toSet();
    selectedComics = {
      for (final comic in comics)
        if (selected.contains(comicKey(comic))) comic: true,
    };
    if (selectedComics.isEmpty) multiSelectMode = false;
  }

  void update() {
    setState(loadComics);
  }

  @override
  void initState() {
    super.initState();
    var sort = appdata.implicitData["local_sort"] ?? "name";
    sortType = appdata.implicitData['local_custom_order'] == true
        ? LocalSortType.custom
        : LocalSortType.fromString(sort);
    loadComics();
    manager.addListener(update);
  }

  @override
  void dispose() {
    manager.removeListener(update);
    searchController.dispose();
    super.dispose();
  }

  void sort() {
    var pending = sortType;
    showDialog(
      context: context,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setState) {
            return ContentDialog(
              title: "Sort".tl,
              content: RadioGroup<LocalSortType>(
                groupValue: pending,
                onChanged: (v) {
                  setState(() {
                    pending = v ?? pending;
                  });
                },
                child: Column(
                  children: [
                    RadioListTile<LocalSortType>(
                      title: Text("Name".tl),
                      value: LocalSortType.name,
                    ),
                    RadioListTile<LocalSortType>(
                      title: Text("Date".tl),
                      value: LocalSortType.timeAsc,
                    ),
                    RadioListTile<LocalSortType>(
                      title: Text("Date Desc".tl),
                      value: LocalSortType.timeDesc,
                    ),
                    RadioListTile<LocalSortType>(
                      title: Text('Custom order'.tl),
                      value: LocalSortType.custom,
                    ),
                  ],
                ),
              ),
              actions: [
                FilledButton(
                  onPressed: () {
                    setSort(pending);
                    Navigator.pop(context);
                  },
                  child: Text("Confirm".tl),
                ),
              ],
            );
          },
        );
      },
    );
  }

  void setSort(LocalSortType value) {
    sortType = value;
    appdata.setImplicitData('local_sort', value.value);
    appdata.setImplicitData('local_custom_order', value == LocalSortType.custom);
    appdata.writeImplicitData();
    update();
  }

  void editFolder([_Category? folder]) {
    showInputDialog(
      context: context,
      title: (folder == null ? 'New category' : 'Rename category').tl,
      initialValue: folder?.name,
      onConfirm: (value) {
        final name = value.trim();
        if (name.isEmpty ||
            folders.any((f) => f.name == name && f.id != folder?.id)) {
          return 'Use a unique, non-empty category name'.tl;
        }
        try {
          if (folder == null) {
            manager.library.createFolder(name);
          } else {
            manager.library.renameFolder(folder.id, name);
          }
          return null;
        } catch (error) {
          return error.toString();
        }
      },
    );
  }

  void changeLibrary(VoidCallback change) {
    try {
      change();
    } catch (error) {
      context.showMessage(message: error.toString());
    }
  }

  Future<void> moveComics(List<LocalComic> books) async {
    final target = await showDialog<int>(
      context: context,
      builder: (context) => SimpleDialog(
        title: Text('Move to category'.tl),
        children: [
          for (final folder in [
            (id: _uncategorized, name: 'Uncategorized'.tl),
            ...folders,
          ])
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, folder.id),
              child: Text(folder.name),
            ),
        ],
      ),
    );
    if (!mounted || target == null) return;
    changeLibrary(() {
      manager.library.move(
        books.map(comicKey).toList(),
        target == _uncategorized ? null : target,
      );
      setState(() {
        selectedComics.clear();
        multiSelectMode = false;
      });
    });
  }

  Future<void> orderFolders() async {
    final ordered = await _chooseOrder(
      context,
      'Reorder categories'.tl,
      folders,
      (f) => f.id,
      (context, f) => f.name,
    );
    if (!mounted || ordered == null) return;
    changeLibrary(
      () => manager.library.reorderFolders(ordered.map((f) => f.id).toList()),
    );
  }

  Future<void> orderComics() async {
    final ordered = await _chooseOrder(
      context,
      'Reorder comics'.tl,
      comics,
      comicKey,
      (context, c) => context.comicText(c.title),
    );
    if (!mounted || ordered == null) return;
    changeLibrary(() {
      manager.library.reorderComics(ordered.map(comicKey).toList());
      setSort(LocalSortType.custom);
    });
  }

  Widget libraryMenu() {
    final folder = folders.where((f) => f.id == category).firstOrNull;
    return MenuButton(
      entries: [
        MenuEntry(
          icon: Icons.create_new_folder_outlined,
          text: 'New category'.tl,
          onClick: () => editFolder(),
        ),
        if (folder != null) ...[
          MenuEntry(
            icon: Icons.edit_outlined,
            text: 'Rename category'.tl,
            onClick: () => editFolder(folder),
          ),
          MenuEntry(
            icon: Icons.folder_delete_outlined,
            text: 'Remove category'.tl,
            onClick: () => showConfirmDialog(
              context: context,
              title: 'Remove category'.tl,
              content: 'Comics in this category will move to Uncategorized.'.tl,
              onConfirm: () =>
                  changeLibrary(() => manager.library.deleteFolder(folder.id)),
            ),
          ),
        ],
        if (folders.length > 1)
          MenuEntry(
            icon: Icons.folder_outlined,
            text: 'Reorder categories'.tl,
            onClick: orderFolders,
          ),
        if (comics.length > 1)
          MenuEntry(
            icon: Icons.reorder,
            text: 'Reorder comics'.tl,
            onClick: orderComics,
          ),
        MenuEntry(
          icon: Icons.refresh,
          text: 'Refresh local library'.tl,
          onClick: manager.refreshLibrary,
        ),
      ],
    );
  }

  Widget categoryBar() {
    final choices = <({int? id, String name})>[
      (id: null, name: 'All'.tl),
      (id: _uncategorized, name: 'Uncategorized'.tl),
      ...folders,
    ];
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Row(
        spacing: 8,
        children: [
          for (final choice in choices)
            ChoiceChip(
              label: Text(choice.name),
              selected: category == choice.id,
              onSelected: (_) {
                category = choice.id;
                selectedComics.clear();
                update();
              },
            ),
        ],
      ),
    );
  }

  void openComic(LocalComic entry) {
    final comic = manager.find(entry.id, entry.comicType);
    if (comic == null) {
      update();
      return;
    }
    showLocalChapterPicker(context, comic);
  }

  Widget buildMultiSelectMenu() {
    final books = selectedComics.keys.toList();
    return MenuButton(
      entries: [
        if (books.isNotEmpty)
          MenuEntry(
            icon: Icons.drive_file_move_outline,
            text: 'Move to category'.tl,
            onClick: () => moveComics(books),
          ),
        MenuEntry(
          icon: Icons.delete_outline,
          text: "Delete".tl,
          onClick: () {
            deleteComics(books).then((value) {
              if (value && mounted) {
                setState(() {
                  multiSelectMode = false;
                  selectedComics.clear();
                });
              }
            });
          },
        ),
        MenuEntry(
          icon: Icons.favorite_border,
          text: "Add to favorites".tl,
          onClick: () {
            addFavorite(books);
          },
        ),
        if (books.length == 1)
          MenuEntry(
            icon: Icons.folder_open,
            text: "Open Folder".tl,
            onClick: () {
              openComicFolder(books.first);
            },
          ),
        if (books.length == 1)
          MenuEntry(
            icon: Icons.chrome_reader_mode_outlined,
            text: "View Detail".tl,
            onClick: () => showLocalComicDetails(context, books.first),
          ),
        if (books.isNotEmpty) ...exportActions(books),
      ],
    );
  }

  void closeSelectionOrSearch() {
    setState(() {
      if (multiSelectMode) {
        multiSelectMode = false;
        selectedComics.clear();
      } else {
        searchMode = false;
        searchController.clear();
        loadComics();
      }
    });
  }

  void selectAll() {
    setState(() {
      selectedComics = comics.asMap().map((k, v) => MapEntry(v, true));
    });
  }

  void deSelect() {
    setState(() {
      selectedComics.clear();
    });
  }

  void invertSelection() {
    setState(() {
      comics.asMap().forEach((k, v) {
        selectedComics[v] = !selectedComics.putIfAbsent(v, () => false);
      });
      selectedComics.removeWhere((k, v) => !v);
    });
  }

  @override
  Widget build(BuildContext context) {
    List<Widget> selectActions = [
      IconButton(
        icon: const Icon(Icons.select_all),
        tooltip: "Select All".tl,
        onPressed: selectAll,
      ),
      IconButton(
        icon: const Icon(Icons.deselect),
        tooltip: "Deselect".tl,
        onPressed: deSelect,
      ),
      IconButton(
        icon: const Icon(Icons.flip),
        tooltip: "Invert Selection".tl,
        onPressed: invertSelection,
      ),
      buildMultiSelectMenu(),
    ];

    List<Widget> normalActions = [
      Tooltip(
        message: "Search".tl,
        child: IconButton(
          icon: const Icon(Icons.search),
          onPressed: () {
            setState(() {
              searchMode = true;
            });
          },
        ),
      ),
      Tooltip(
        message: "Sort".tl,
        child: IconButton(icon: const Icon(Icons.sort), onPressed: sort),
      ),
      Tooltip(
        message: "Downloading".tl,
        child: IconButton(
          icon: const Icon(Icons.download),
          onPressed: () {
            showPopUpWidget(context, const DownloadingPage());
          },
        ),
      ),
      libraryMenu(),
    ];

    var body = Scaffold(
      body: SmoothCustomScrollView(
        slivers: [
          SliverAppbar(
            leading: IconButton(
              tooltip: (multiSelectMode || searchMode ? 'Cancel' : 'Back').tl,
              icon: Icon(
                multiSelectMode || searchMode ? Icons.close : Icons.arrow_back,
              ),
              onPressed: multiSelectMode || searchMode
                  ? closeSelectionOrSearch
                  : () => context.pop(),
            ),
            title: multiSelectMode
                ? Text(selectedComics.length.toString())
                : searchMode
                    ? TextField(
                        controller: searchController,
                        autofocus: true,
                        decoration: InputDecoration(
                          hintText: 'Search'.tl,
                          border: InputBorder.none,
                        ),
                        onChanged: (_) => update(),
                      )
                    : Text('Local'.tl),
            actions: multiSelectMode
                ? selectActions
                : searchMode ? null : normalActions,
          ),
          SliverToBoxAdapter(child: categoryBar()),
          if (comics.isEmpty)
            SliverFillRemaining(
              hasScrollBody: false,
              child: Center(child: Text('No comics'.tl)),
            ),
          SliverGridComics(
            comics: comics,
            selections: selectedComics,
            footerBuilder: (c) => _LocalComicInfo(
              key: ValueKey((c as LocalComic).baseDir),
              comic: c,
              generation: manager.refreshGeneration,
            ),
            onLongPressed: (c, heroID) {
              setState(() {
                multiSelectMode = true;
                selectedComics[c as LocalComic] = true;
              });
            },
            onTap: (c, heroID) {
              if (multiSelectMode) {
                setState(() {
                  if (selectedComics.containsKey(c as LocalComic)) {
                    selectedComics.remove(c);
                  } else {
                    selectedComics[c] = true;
                  }
                  if (selectedComics.isEmpty) {
                    multiSelectMode = false;
                  }
                });
              } else {
                openComic(c as LocalComic);
              }
            },
            menuBuilder: (c) {
              return [
                MenuEntry(
                  icon: Icons.drive_file_move_outline,
                  text: 'Move to category'.tl,
                  onClick: () => moveComics([c as LocalComic]),
                ),
                MenuEntry(
                  icon: Icons.folder_open,
                  text: "Open Folder".tl,
                  onClick: () {
                    openComicFolder(c as LocalComic);
                  },
                ),
                MenuEntry(
                  icon: Icons.delete,
                  text: "Delete".tl,
                  onClick: () {
                    deleteComics([c as LocalComic]).then((value) {
                      if (value && multiSelectMode) {
                        setState(() {
                          multiSelectMode = false;
                          selectedComics.clear();
                        });
                      }
                    });
                  },
                ),
                ...exportActions([c as LocalComic]),
              ];
            },
          ),
        ],
      ),
    );

    return PopScope(
      canPop: !multiSelectMode && !searchMode,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop && (multiSelectMode || searchMode)) {
          closeSelectionOrSearch();
        }
      },
      child: body,
    );
  }

  Future<bool> deleteComics(List<LocalComic> comics) async {
    bool isDeleted = false;
    await showDialog(
      context: App.rootContext,
      builder: (context) {
        bool removeComicFile = true;
        bool removeFavoriteAndHistory = true;
        bool deleting = false;
        return StatefulBuilder(builder: (context, state) {
          return ContentDialog(
            title: "Delete".tl,
            content: Column(
              children: [
                CheckboxListTile(
                  title: Text("Remove local favorite and history".tl),
                  value: removeFavoriteAndHistory,
                  onChanged: (v) {
                    state(() {
                      removeFavoriteAndHistory = !removeFavoriteAndHistory;
                    });
                  },
                ),
                CheckboxListTile(
                  title: Text("Also remove files on disk".tl),
                  value: removeComicFile,
                  onChanged: (v) {
                    state(() {
                      removeComicFile = !removeComicFile;
                    });
                  },
                )
              ],
            ),
            actions: [
              if (comics.length == 1 && comics.first.hasChapters)
                TextButton(
                  child: Text("Delete Chapters".tl),
                  onPressed: () {
                    context.pop();
                    showDeleteChaptersPopWindow(context, comics.first);
                  },
                ),
              FilledButton(
                onPressed: deleting ? null : () async {
                  state(() => deleting = true);
                  try {
                    isDeleted = await LocalManager().batchDeleteComics(
                      comics,
                      removeComicFile,
                      removeFavoriteAndHistory,
                    );
                    if (context.mounted) context.pop();
                  } catch (error, stack) {
                    Log.error('Delete Local Comics', error, stack);
                    if (context.mounted) {
                      state(() => deleting = false);
                      context.showMessage(message: error.toString());
                    }
                  }
                },
                child: Text("Confirm".tl),
              ),
            ],
          );
        });
      },
    );
    return isDeleted;
  }

  List<MenuEntry> exportActions(List<LocalComic> comics) {
    return [
      MenuEntry(
        icon: Icons.outbox_outlined,
        text: "Export as cbz".tl,
        onClick: () {
          exportComics(comics, "cbz");
        },
      ),
      MenuEntry(
        icon: Icons.picture_as_pdf_outlined,
        text: "Export as pdf".tl,
        onClick: () async {
          exportComics(comics, "pdf");
        },
      ),
      MenuEntry(
        icon: Icons.import_contacts_outlined,
        text: "Export as epub".tl,
        onClick: () async {
          exportComics(comics, "epub");
        },
      )
    ];
  }

  Future<void> exportComics(List<LocalComic> comics, String format) async {
    try {
      await LocalManager().runOperation({
        'mode': 'export',
        'format': format,
        'keys': [
          for (final comic in comics) {'id': comic.id, 'type': comic.comicType.value},
        ],
      });
    } catch (error, stack) {
      Log.error('Export Comics', error, stack);
      if (mounted) context.showMessage(message: error.toString());
    }
  }
}

Future<List<T>?> _chooseOrder<T>(
  BuildContext context,
  String title,
  List<T> original,
  Object Function(T) key,
  String Function(BuildContext, T) label,
) {
  final items = List.of(original);
  return showDialog<List<T>>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: SizedBox(
        width: 400,
        height: 320,
        child: StatefulBuilder(
          builder: (context, setState) => ReorderableListView.builder(
            itemCount: items.length,
            buildDefaultDragHandles: false,
            onReorderItem: (from, to) =>
                setState(() => items.insert(to, items.removeAt(from))),
            itemBuilder: (context, index) => ListTile(
              key: ValueKey(key(items[index])),
              title: Text(
                label(context, items[index]),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: ReorderableDragStartListener(
                index: index,
                child: Tooltip(
                  message: 'Reorder'.tl,
                  child: const SizedBox.square(
                    dimension: 48,
                    child: ColoredBox(
                      color: Colors.transparent,
                      child: Icon(Icons.drag_handle),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text('Cancel'.tl),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, items),
          child: Text('Confirm'.tl),
        ),
      ],
    ),
  );
}

class _LocalComicInfo extends StatefulWidget {
  const _LocalComicInfo({super.key, required this.comic, required this.generation});

  final LocalComic comic;
  final int generation;

  @override
  State<_LocalComicInfo> createState() => _LocalComicInfoState();
}

class _LocalComicInfoState extends State<_LocalComicInfo> {
  Future<int>? size;

  void readSize() {
    size = widget.comic.isMissing ? null : widget.comic.diskSize;
  }

  @override
  void initState() {
    super.initState();
    readSize();
  }

  @override
  void didUpdateWidget(_LocalComicInfo oldWidget) {
    super.didUpdateWidget(oldWidget);
    final old = oldWidget.comic;
    final comic = widget.comic;
    if (widget.generation != oldWidget.generation ||
        comic.baseDir != old.baseDir ||
        comic.isMissing != old.isMissing ||
        !listEquals(comic.downloadedChapters, old.downloadedChapters)) {
      readSize();
    }
  }

  @override
  Widget build(BuildContext context) {
    final comic = widget.comic;
    final source =
        comic.comicType.comicSource?.name ??
        (comic.comicType == ComicType.local ? 'Local'.tl : comic.sourceKey);
    return FutureBuilder<int>(
      future: size,
      builder: (context, snapshot) {
        final detail = comic.isMissing
            ? 'Files missing'.tl
            : snapshot.hasError
            ? 'Size unavailable'.tl
            : snapshot.connectionState == ConnectionState.done &&
                  snapshot.hasData
            ? bytesToReadableString(snapshot.data!)
            : '…';
        final text = '$source · $detail';
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          child: Tooltip(
            message: text,
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: comic.isMissing
                    ? Theme.of(context).colorScheme.error
                    : null,
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Opens the folder containing the comic in the system file explorer
Future<void> openComicFolder(LocalComic comic) async {
  try {
    final folderPath = comic.baseDir;

    if (App.isWindows) {
      await Process.run('explorer', [folderPath]);
    } else if (App.isMacOS) {
      await Process.run('open', [folderPath]);
    } else if (App.isLinux) {
      // Try different file managers commonly found on Linux
      try {
        await Process.run('xdg-open', [folderPath]);
      } catch (e) {
        // Fallback to other common file managers
        try {
          await Process.run('nautilus', [folderPath]);
        } catch (e) {
          try {
            await Process.run('dolphin', [folderPath]);
          } catch (e) {
            try {
              await Process.run('thunar', [folderPath]);
            } catch (e) {
              // Last resort: use the URL launcher with file:// protocol
              await launchUrlString('file://$folderPath');
            }
          }
        }
      }
    } else {
      // For mobile platforms, use the URL launcher with file:// protocol
      await launchUrlString('file://$folderPath');
    }
  } catch (e, s) {
    Log.error("Open Folder", "Failed to open comic folder: $e", s);
    // Show error message to user
    if (App.rootContext.mounted) {
      App.rootContext.showMessage(
        message: 'Failed to open folder: @error'.tlParams({'error': e}),
      );
    }
  }
}

void showDeleteChaptersPopWindow(BuildContext context, LocalComic comic) {
  var chapters = <String>[];
  bool deleting = false;

  showPopUpWidget(
    context,
    PopUpWidgetScaffold(
      title: "Delete Chapters".tl,
      body: StatefulBuilder(builder: (context, setState) {
        return Column(
          children: [
            Expanded(
              child: ListView.builder(
                itemCount: comic.downloadedChapters.length,
                itemBuilder: (context, index) {
                  var id = comic.downloadedChapters[index];
                  var chapter = comic.chapters?[id] ?? 'Unknown Chapter'.tl;
                  return CheckboxListTile(
                    title: Text(chapter),
                    value: chapters.contains(id),
                    onChanged: (v) {
                      setState(() {
                        if (v == true) {
                          chapters.add(id);
                        } else {
                          chapters.remove(id);
                        }
                      });
                    },
                  );
                },
              ),
            ),
            Padding(
              padding: const EdgeInsets.all(8.0),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  FilledButton(
                    onPressed: deleting ? null : () async {
                      setState(() => deleting = true);
                      try {
                        await LocalManager().deleteComicChapters(comic, chapters);
                        if (context.mounted) context.pop();
                      } catch (error, stack) {
                        Log.error('Delete Comic Chapters', error, stack);
                        if (context.mounted) {
                          setState(() => deleting = false);
                          context.showMessage(message: error.toString());
                        }
                      }
                    },
                    child: Text("Submit".tl),
                  )
                ],
              ),
            )
          ],
        );
      }),
    ),
  );
}
