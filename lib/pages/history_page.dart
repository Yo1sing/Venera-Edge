import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart' show RenderSliverGrid;
import 'package:venera_edge/components/components.dart';
import 'package:venera_edge/foundation/app.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/foundation/history.dart';
import 'package:venera_edge/foundation/log.dart';
import 'package:venera_edge/utils/translations.dart';

class HistoryPage extends StatefulWidget {
  const HistoryPage({super.key});

  @override
  State<HistoryPage> createState() => _HistoryPageState();
}

class _HistoryPageState extends State<HistoryPage> {
  final manager = HistoryManager();
  final scrollController = ScrollController();
  final gridKey = GlobalKey();
  final searchController = SearchBarController();
  final controller = FlyoutController();
  late List<History> allComics;
  late List<History> comics;
  List<String> queryWords = [];

  @override
  void initState() {
    super.initState();
    allComics = manager.getAll();
    comics = _filtered();
    manager.addListener(onUpdate);
    appdata.settings.addListener(_applyFilter);
  }

  @override
  void dispose() {
    manager.removeListener(onUpdate);
    appdata.settings.removeListener(_applyFilter);
    scrollController.dispose();
    super.dispose();
  }

  void onUpdate() {
    allComics = manager.getAll();
    _applyFilter();
  }

  void _applyFilter() {
    setState(() {
      comics = _filtered();
      if (multiSelectMode) {
        final visible = comics.toSet();
        selectedComics.removeWhere((comic, _) => !visible.contains(comic));
        if (selectedComics.isEmpty) {
          multiSelectMode = false;
        }
      }
    });
  }

  List<History> _filtered() => allComics
      .where(
        (comic) => isBlocked(comic) == null && comic.matchesKeywords(queryWords),
      )
      .toList();

  void _search(String value) {
    final query = value.trim().toLowerCase();
    setState(() {
      queryWords = query.isEmpty ? [] : query.split(RegExp(r'\s+'));
      comics = _filtered();
      selectedComics.clear();
      multiSelectMode = false;
    });
    if (scrollController.hasClients) scrollController.jumpTo(0);
  }

  String? _dragDate() {
    final grid = gridKey.currentContext?.findRenderObject();
    if (grid is! RenderSliverGrid || comics.isEmpty || grid.geometry == null) {
      return null;
    }
    final layout = grid.gridDelegate.getLayout(grid.constraints);
    // The pinned toolbar and search field cover the start of the grid.
    final offset = grid.constraints.scrollOffset + grid.constraints.overlap;
    final index = layout.getMinChildIndexForScrollOffset(
      offset.clamp(0.0, double.infinity),
    );
    return comics[index.clamp(0, comics.length - 1)].lastReadTime
        .split(' ')
        .first;
  }

  bool multiSelectMode = false;
  Map<History, bool> selectedComics = {};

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

  void _removeHistory(History comic) {
    manager.remove(comic.id, comic.type);
  }

  void _refreshHistory(History comic) async {
    try {
      final result = await HistoryManager().refreshHistoryInfo(comic);
      if (mounted) {
        App.rootContext.showMessage(
          message: result ? "Refresh Success".tl : "Refresh Failed".tl,
        );
      }
    } catch (error, stack) {
      Log.error('History', error, stack);
      if (mounted) App.rootContext.showMessage(message: error.toString());
    }
  }

  void _refreshAllHistories() async {
    final manager = HistoryManager();
    try {
      final task = await manager.startMetadataRefresh();
      if (!mounted) {
        task.dispose();
        return;
      }
      var cancelled = false;
      final loading = showLoadingDialog(
        App.rootContext,
        withProgress: true,
        cancelButtonText: "Cancel".tl,
        onCancel: () {
          cancelled = true;
          task.cancel();
        },
        message: "Refreshing Histories".tl,
      );

      var success = 0;
      var failed = 0;
      var skipped = 0;
      try {
        while (true) {
          final progress = await task.next();
          if (progress == null) break;
          if (!cancelled && progress.total > 0) {
            loading.setProgress(progress.current / progress.total);
          }
          success = progress.success;
          failed = progress.failed;
          skipped = progress.skipped;
        }
      } finally {
        task.dispose();
        loading.close();
        manager.notifyExternalChanges();
      }
      if (mounted && !cancelled) {
        App.rootContext.showMessage(
          message:
              "Refresh Completed: Success @success, Failed @failed, Skipped @skipped"
                  .tlParams({
                    'success': success,
                    'failed': failed,
                    'skipped': skipped,
                  }),
        );
      }
    } catch (error, stack) {
      Log.error('History', error, stack);
      if (mounted) App.rootContext.showMessage(message: error.toString());
    }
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
      IconButton(
        icon: const Icon(Icons.delete),
        tooltip: "Delete".tl,
        onPressed: selectedComics.isEmpty
            ? null
            : () {
                manager.batchDeleteHistories([
                  for (final comic in selectedComics.keys)
                    ComicID(comic.type, comic.id),
                ]);
              },
      ),
    ];

    List<Widget> normalActions = [
      IconButton(
        icon: const Icon(Icons.refresh),
        tooltip: 'Refresh All Histories'.tl,
        onPressed: _refreshAllHistories,
      ),
      IconButton(
        icon: const Icon(Icons.checklist),
        tooltip: multiSelectMode ? "Exit Multi-Select".tl : "Multi-Select".tl,
        onPressed: () {
          setState(() {
            multiSelectMode = !multiSelectMode;
          });
        },
      ),
      Tooltip(
        message: 'Clear History'.tl,
        child: Flyout(
          controller: controller,
          flyoutBuilder: (context) {
            return FlyoutContent(
              title: 'Clear History'.tl,
              content: Text('Are you sure you want to clear your history?'.tl),
              actions: [
                Button.outlined(
                  onPressed: () {
                    HistoryManager().clearUnfavoritedHistory();
                    context.pop();
                  },
                  child: Text('Clear Unfavorited'.tl),
                ),
                const SizedBox(width: 4),
                Button.filled(
                  color: context.colorScheme.error,
                  onPressed: () {
                    HistoryManager().clearHistory();
                    context.pop();
                  },
                  child: Text('Clear'.tl),
                ),
              ],
            );
          },
          child: IconButton(
            icon: const Icon(Icons.clear_all),
            onPressed: () {
              controller.show();
            },
          ),
        ),
      ),
    ];

    return PopScope(
      canPop: !multiSelectMode,
      onPopInvokedWithResult: (didPop, result) {
        if (multiSelectMode) {
          setState(() {
            multiSelectMode = false;
            selectedComics.clear();
          });
        }
      },
      child: Scaffold(
        body: AppScrollBar(
          controller: scrollController,
          topPadding: MediaQuery.paddingOf(context).top + 104,
          dragLabelBuilder: _dragDate,
          child: ScrollConfiguration(
            behavior: ScrollConfiguration.of(
              context,
            ).copyWith(scrollbars: false),
            child: SmoothCustomScrollView(
              controller: scrollController,
              slivers: [
                SliverAppbar(
                  leading: Tooltip(
                    message: multiSelectMode ? "Cancel".tl : "Back".tl,
                    child: IconButton(
                      onPressed: () {
                        if (multiSelectMode) {
                          setState(() {
                            multiSelectMode = false;
                            selectedComics.clear();
                          });
                        } else {
                          context.pop();
                        }
                      },
                      icon: multiSelectMode
                          ? const Icon(Icons.close)
                          : const Icon(Icons.arrow_back),
                    ),
                  ),
                  title: multiSelectMode
                      ? Text(selectedComics.length.toString())
                      : Text('History'.tl),
                  actions: multiSelectMode ? selectActions : normalActions,
                ),
                SliverSearchBar(
                  controller: searchController,
                  onChanged: _search,
                  embedded: true,
                ),
                if (comics.isEmpty)
                  SliverFillRemaining(
                    hasScrollBody: false,
                    child: Center(child: Text('No comics'.tl)),
                  ),
                SliverGridComics(
                  key: gridKey,
                  comics: comics,
                  footerBuilder: (c) => Tooltip(
                    message: 'Last Reading'.tl,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 2),
                      child: Text(
                        (c as History).lastReadTime,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                  ),
                  selections: selectedComics,
                  onLongPressed: null,
                  onTap: multiSelectMode
                      ? (c, heroID) {
                          setState(() {
                            if (selectedComics.containsKey(c as History)) {
                              selectedComics.remove(c);
                            } else {
                              selectedComics[c] = true;
                            }
                            if (selectedComics.isEmpty) {
                              multiSelectMode = false;
                            }
                          });
                        }
                      : null,
                  badgeBuilder: (c) {
                    return ComicSource.find(c.sourceKey)?.name;
                  },
                  menuBuilder: (c) {
                    return [
                      MenuEntry(
                        icon: Icons.refresh,
                        text: 'Refresh Info'.tl,
                        onClick: () {
                          _refreshHistory(c as History);
                        },
                      ),
                      MenuEntry(
                        icon: Icons.remove,
                        text: 'Remove'.tl,
                        color: context.colorScheme.error,
                        onClick: () {
                          _removeHistory(c as History);
                        },
                      ),
                    ];
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
