import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:venera_edge/components/components.dart';
import 'package:venera_edge/foundation/app.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/foundation/favorites.dart';
import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/foundation/log.dart';
import 'package:venera_edge/utils/data_sync.dart';
import 'package:venera_edge/utils/translations.dart';
import '../foundation/global_state.dart';
import 'package:venera_edge/foundation/follow_updates.dart';

class FollowUpdatesWidget extends StatefulWidget {
  const FollowUpdatesWidget({super.key, this.compact = false});

  final bool compact;

  @override
  State<FollowUpdatesWidget> createState() => _FollowUpdatesWidgetState();
}

class _FollowUpdatesWidgetState
    extends AutomaticGlobalState<FollowUpdatesWidget> {
  int _count = 0;

  String? get folder => appdata.settings["followUpdatesFolder"];

  void getCount() {
    if (folder == null) {
      _count = 0;
      return;
    }
    if (!LocalFavoritesManager().folderNames.contains(folder)) {
      _count = 0;
      appdata.settings["followUpdatesFolder"] = null;
      Future.microtask(() {
        appdata.saveData();
      });
    } else {
      _count = LocalFavoritesManager().countUpdates(folder!);
    }
  }

  void updateCount() {
    setState(() {
      getCount();
    });
  }

  @override
  void initState() {
    super.initState();
    getCount();
    LocalFavoritesManager().addListener(updateCount);
  }

  @override
  void dispose() {
    LocalFavoritesManager().removeListener(updateCount);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SliverToBoxAdapter(
      child: Card(
        margin: EdgeInsets.symmetric(
          horizontal: 16,
          vertical: widget.compact ? 3 : 8,
        ),
        child: InkWell(
          onTap: () {
            context.to(() => FollowUpdatesPage());
          },
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                height: widget.compact ? 40 : 56,
                child: Row(
                  children: [
                    Center(
                      child: Text(
                        'Follow Updates'.tl,
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                    ),
                    const Spacer(),
                    const Icon(Icons.chevron_right_rounded),
                  ],
                ),
              ).paddingHorizontal(16),
              if (_count > 0)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 2,
                  ),
                  margin: const EdgeInsets.only(bottom: 16, left: 16),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(8),
                    color: Theme.of(context).colorScheme.primaryContainer,
                  ),
                  child: Text(
                    '@c updates'.tlParams({'c': _count}),
                    style: ts.s16,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Object? get key => 'FollowUpdatesWidget';
}

class FollowUpdatesPage extends StatefulWidget {
  const FollowUpdatesPage({super.key});

  @override
  State<FollowUpdatesPage> createState() => _FollowUpdatesPageState();
}

class _FollowUpdatesPageState extends AutomaticGlobalState<FollowUpdatesPage> {
  UpdateSession? _checkSession;
  String? _loadedFolder;
  static const _intervals = [1, 6, 12, 24, 48, 72, 168];

  @override
  void dispose() {
    appdata.settings.removeListener(_settingsChanged);
    LocalFavoritesManager().removeListener(updateComics);
    _checkSession?.cancel();
    super.dispose();
  }

  String? get folder => appdata.settings["followUpdatesFolder"];

  var updatedComics = <FavoriteItemWithUpdateInfo>[];
  var allComics = <FavoriteItemWithUpdateInfo>[];

  /// Sort comics by update time in descending order with nulls at the end.
  void sortComics() {
    allComics.sort((a, b) {
      if (a.updateTime == null && b.updateTime == null) {
        return 0;
      } else if (a.updateTime == null) {
        return -1;
      } else if (b.updateTime == null) {
        return 1;
      }
      try {
        var aNums = a.updateTime!.split('-').map(int.parse).toList();
        var bNums = b.updateTime!.split('-').map(int.parse).toList();
        for (int i = 0; i < aNums.length; i++) {
          if (aNums[i] != bNums[i]) {
            return bNums[i] - aNums[i];
          }
        }
        return 0;
      } catch (_) {
        return 0;
      }
    });
  }

  @override
  void initState() {
    super.initState();
    _loadComics();
    appdata.settings.addListener(_settingsChanged);
    LocalFavoritesManager().addListener(updateComics);
  }

  void _settingsChanged() {
    if (_loadedFolder != folder && !FollowUpdatesBackend.restoring) {
      _checkSession?.cancel();
      updateComics();
    } else {
      setState(() {});
    }
  }

  Future<void> _saveSetting(String key, Object value) async {
    appdata.settings[key] = value;
    await appdata.saveData();
  }

  String _intervalLabel(int hours) =>
      hours == 1 ? 'Every hour'.tl : 'Every @a hours'.tlParams({'a': hours});

  Future<void> _selectTime(String fixedTime) async {
    final initialTime = fixedTime.isEmpty
        ? TimeOfDay.now()
        : TimeOfDay(
            hour: int.parse(fixedTime.substring(0, 2)),
            minute: int.parse(fixedTime.substring(3)),
          );
    final selected = await showTimePicker(
      context: context,
      initialTime: initialTime,
    );
    if (!mounted || selected == null) return;
    final hour = selected.hour.toString().padLeft(2, '0');
    final minute = selected.minute.toString().padLeft(2, '0');
    await _saveSetting('followUpdatesCheckFixedTime', '$hour:$minute');
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SmoothCustomScrollView(
        slivers: [
          SliverAppbar(title: Text('Follow Updates'.tl)),
          if (folder == null)
            buildNotConfigured(context)
          else
            buildConfigured(context),
          SliverPadding(padding: const EdgeInsets.only(top: 8)),
          buildUpdatedComics(),
          buildAllComics(),
        ],
      ),
    );
  }

  Widget buildNotConfigured(BuildContext context) {
    return SliverToBoxAdapter(
      child: Card(
        margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ListTile(
              leading: Icon(Icons.info_outline),
              title: Text("Not Configured".tl),
            ),
            Text(
              "Choose a folder to follow updates.".tl,
              style: ts.s16,
            ).paddingHorizontal(16),
            const SizedBox(height: 8),
            FilledButton.tonal(
              onPressed: showSelector,
              child: Text("Choose Folder".tl),
            ).paddingHorizontal(16).toAlign(Alignment.centerRight),
            const SizedBox(height: 16),
          ],
        ),
      ),
    );
  }

  Widget buildConfigured(BuildContext context) {
    final interval = appdata.settings['followUpdatesCheckIntervalHours'] as int;
    final fixedTime = appdata.settings['followUpdatesCheckFixedTime'] as String;
    final checkOnStart = appdata.settings['followUpdatesCheckOnStart'] == true;
    return SliverToBoxAdapter(
      child: Card(
        margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ListTile(leading: Icon(Icons.stars_outlined), title: Text(folder!)),
            SwitchListTile(
              title: Text('Check follow updates on startup'.tl),
              subtitle: fixedTime.isEmpty || !checkOnStart
                  ? null
                  : Text(
                      'On startup, check due comics even before the daily check time.'
                          .tl,
                    ),
              value: checkOnStart,
              onChanged: (value) =>
                  _saveSetting('followUpdatesCheckOnStart', value),
            ),
            PopupMenuButton<int>(
              tooltip: 'Follow updates check interval'.tl,
              initialValue: interval,
              onSelected: (value) =>
                  _saveSetting('followUpdatesCheckIntervalHours', value),
              itemBuilder: (context) => [
                for (final hours in _intervals)
                  CheckedPopupMenuItem(
                    value: hours,
                    checked: hours == interval,
                    child: Text(_intervalLabel(hours)),
                  ),
              ],
              child: ListTile(
                title: Text('Follow updates check interval'.tl),
                subtitle: Text(_intervalLabel(interval)),
                trailing: const Icon(Icons.expand_more),
              ),
            ),
            ListTile(
              title: Text('Earliest daily check time'.tl),
              subtitle: Text(fixedTime.isEmpty ? 'Any time'.tl : fixedTime),
              onTap: () => _selectTime(fixedTime),
              trailing: fixedTime.isEmpty
                  ? const Icon(Icons.schedule)
                  : IconButton(
                      tooltip: 'Disable'.tl,
                      icon: const Icon(Icons.clear),
                      onPressed: () =>
                          _saveSetting('followUpdatesCheckFixedTime', ''),
                    ),
            ),
            Align(
              alignment: Alignment.centerRight,
              child: Wrap(
                alignment: WrapAlignment.end,
                children: [
                  TextButton(
                    onPressed: showSelector,
                    child: Text("Change Folder".tl),
                  ),
                  FilledButton.tonal(
                    onPressed: checkNow,
                    child: Text("Check Now".tl),
                  ),
                ],
              ).paddingHorizontal(16),
            ),
            const SizedBox(height: 16),
          ],
        ),
      ),
    );
  }

  Widget buildUpdatedComics() {
    final currentFolder = folder;
    return SliverMainAxisGroup(
      slivers: [
        SliverToBoxAdapter(
          child: Container(
            margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            padding: const EdgeInsets.symmetric(vertical: 4),
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(
                  color: Theme.of(context).colorScheme.outlineVariant,
                  width: 0.6,
                ),
              ),
            ),
            child: Row(
              children: [
                Icon(Icons.update),
                const SizedBox(width: 8),
                Text(
                  "Updates".tl,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const Spacer(),
                if (updatedComics.isNotEmpty)
                  IconButton(
                    icon: Icon(Icons.clear_all),
                    onPressed: () {
                      showConfirmDialog(
                        context: App.rootContext,
                        title: "Mark all as read".tl,
                        content: "Do you want to mark all as read?".tl,
                        onConfirm: () {
                          if (!mounted || currentFolder != folder) return;
                          for (var comic in updatedComics) {
                            LocalFavoritesManager().markAsRead(
                              comic.id,
                              comic.type,
                            );
                          }
                          LocalFavoritesManager().notifyChanges();
                        },
                      );
                    },
                  ),
              ],
            ),
          ),
        ),
        if (updatedComics.isNotEmpty)
          SliverToBoxAdapter(
            child: Text(
              "Read a comic or swipe left to mark its latest chapters as read. Following stays enabled."
                  .tl,
            ).paddingHorizontal(16).paddingVertical(4),
          ),
        if (updatedComics.isNotEmpty)
          SliverGridComics(
            comics: updatedComics,
            itemWrapper: (comic, tile) {
              final item = comic as FavoriteItemWithUpdateInfo;
              return Dismissible(
                key: ValueKey((currentFolder, item.type.value, item.id)),
                direction: DismissDirection.endToStart,
                background: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  alignment: AlignmentDirectional.centerEnd,
                  decoration: BoxDecoration(
                    color: context.colorScheme.secondaryContainer,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      Flexible(
                        child: Text(
                          'Mark latest as read'.tl,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: 6),
                      const Icon(Icons.done_all),
                    ],
                  ),
                ),
                onDismissed: (_) {
                  if (!mounted || currentFolder != folder) return;
                  final manager = LocalFavoritesManager();
                  manager.markAsRead(item.id, item.type);
                  manager.notifyChanges();
                },
                child: tile,
              );
            },
          )
        else
          SliverToBoxAdapter(
            child: Row(
              children: [
                Container(
                  margin: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 8,
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.surfaceContainerLow,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [Text("No updates found".tl, style: ts.s16)],
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }

  Widget buildAllComics() {
    return SliverMainAxisGroup(
      slivers: [
        SliverToBoxAdapter(
          child: Container(
            margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            padding: const EdgeInsets.symmetric(vertical: 4),
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(
                  color: Theme.of(context).colorScheme.outlineVariant,
                  width: 0.6,
                ),
              ),
            ),
            child: Row(
              children: [
                Icon(Icons.list),
                const SizedBox(width: 8),
                Text(
                  "All Comics".tl,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ],
            ),
          ),
        ),
        SliverGridComics(comics: allComics),
      ],
    );
  }

  void showSelector() {
    var folders = LocalFavoritesManager().folderNames;
    if (folders.isEmpty) {
      context.showMessage(message: "No folders available".tl);
      return;
    }
    String? selectedFolder;
    showDialog(
      context: App.rootContext,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setState) {
            return ContentDialog(
              title: "Choose Folder".tl,
              content: Column(
                children: [
                  Select(
                    title: Text("Folder".tl),
                    minWidth: 120,
                    current: selectedFolder,
                    values: folders,
                    onTap: (i) => setState(() => selectedFolder = folders[i]),
                  ),
                ],
              ),
              actions: [
                if (appdata.settings["followUpdatesFolder"] != null)
                  TextButton(
                    onPressed: () {
                      disable();
                      context.pop();
                    },
                    child: Text("Disable".tl),
                  ),
                FilledButton(
                  onPressed: selectedFolder == null
                      ? null
                      : () {
                          context.pop();
                          setFolder(selectedFolder!);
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

  void disable() {
    appdata.settings["followUpdatesFolder"] = null;
    appdata.saveData();
    updateFollowUpdatesUI();
  }

  void setFolder(String folder) async {
    final previous = this.folder;
    if (!await _runCheck(folder) ||
        !mounted ||
        this.folder != previous ||
        !LocalFavoritesManager().existsFolder(folder)) {
      return;
    }
    appdata.settings["followUpdatesFolder"] = folder;
    await appdata.saveData();
    updateFollowUpdatesUI();
  }

  void checkNow() {
    final selected = folder;
    if (selected != null) unawaited(_runCheck(selected));
  }

  Future<bool> _runCheck(String folder) async {
    if (_checkSession != null) return false;
    final session = UpdateSession(folder, true);
    _checkSession = session;
    var cancelled = false;
    final loadingController = showLoadingDialog(
      App.rootContext,
      withProgress: true,
      barrierDismissible: false,
      cancelButtonText: "Cancel".tl,
      onCancel: () {
        cancelled = true;
        session.cancel();
      },
      message: "Updating comics...".tl,
    );
    var completed = false;
    try {
      await for (final progress in session.progress) {
        if (!mounted) {
          session.cancel();
          break;
        }
        loadingController.setProgress(progress.fraction);
        completed = progress.status == 'completed';
      }
      return completed && !cancelled;
    } catch (error, stack) {
      Log.error('Check Updates', error, stack);
      if (mounted) context.showMessage(message: error.toString());
      return false;
    } finally {
      loadingController.close();
      _checkSession = null;
    }
  }

  void _loadComics() {
    _loadedFolder = folder;
    allComics = folder == null
        ? []
        : LocalFavoritesManager().getComicsWithUpdatesInfo(folder!);
    sortComics();
    updatedComics = allComics.where((c) => c.hasNewUpdate).toList();
  }

  void updateComics() => setState(_loadComics);

  @override
  Object? get key => 'FollowUpdatesPage';
}

/// Background service for checking updates
abstract class FollowUpdatesService {
  static bool _isInitialized = false;

  static void _configure() {
    FollowUpdatesBackend.automaticFolder =
        appdata.settings['followUpdatesFolder'];
    FollowUpdatesBackend.paused = DataSync().isDownloading;
    unawaited(
      FollowUpdatesBackend.configure().catchError((
        Object error,
        StackTrace stack,
      ) {
        Log.error('Check Updates', error, stack);
      }),
    );
  }

  /// Initialize the checker.
  static void initChecker() {
    if (_isInitialized) return;
    _isInitialized = true;
    appdata.settings.addListener(_configure);
    ComicSourceManager().addListener(_configure);
    DataSync().addListener(_configure);
    _configure();
  }
}

/// Update the UI of follow updates.
void updateFollowUpdatesUI() {
  GlobalState.findOrNull<_FollowUpdatesWidgetState>()?.updateCount();
  GlobalState.findOrNull<_FollowUpdatesPageState>()?.updateComics();
}
