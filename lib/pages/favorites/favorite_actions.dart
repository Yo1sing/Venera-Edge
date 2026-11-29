part of 'favorites_page.dart';

Future<bool> importFavoriteFolder() async {
  try {
    final file = await selectFile(ext: ['json']);
    if (file == null) return false;
    LocalFavoritesManager().fromJson(utf8.decode(await file.readAsBytes()));
    return true;
  } catch (error, stack) {
    Log.error('Import favorite folder', error, stack);
    App.rootContext.showMessage(message: 'Failed to import'.tl);
    return false;
  }
}

Future<void> exportFavoriteFolder([String? folder]) async {
  final manager = LocalFavoritesManager();
  folder ??= await showDialog<String>(
    context: App.rootContext,
    builder: (context) => SimpleDialog(
      title: Text('Select a folder'.tl),
      children: [
        for (final name in manager.folderNames)
          SimpleDialogOption(
            onPressed: () => Navigator.of(context).pop(name),
            child: Text(name),
          ),
      ],
    ),
  );
  if (folder == null) return;
  try {
    await saveFile(
      data: utf8.encode(manager.folderToJson(folder)),
      filename: sanitizeFileName('$folder.json'),
    );
  } catch (error, stack) {
    Log.error('Export favorite folder', error, stack);
    App.rootContext.showMessage(message: 'Failed to export'.tl);
  }
}

/// Open a dialog to create a new favorite folder.
Future<void> newFolder() async {
  return showDialog(
    context: App.rootContext,
    builder: (context) {
      var controller = TextEditingController();
      String? error;

      return StatefulBuilder(
        builder: (context, setState) {
          return ContentDialog(
            title: "New Folder".tl,
            content: Column(
              children: [
                TextField(
                  controller: controller,
                  decoration: InputDecoration(
                    hintText: "Folder Name".tl,
                    errorText: error,
                  ),
                  onChanged: (s) {
                    if (error != null) {
                      setState(() {
                        error = null;
                      });
                    }
                  },
                ),
              ],
            ).paddingHorizontal(16),
            actions: [
              TextButton(
                child: Text("Import from file".tl),
                onPressed: () async {
                  if (await importFavoriteFolder() && context.mounted) {
                    context.pop();
                  }
                },
              ).paddingRight(4),
              FilledButton(
                onPressed: () {
                  var e = validateFolderName(controller.text);
                  if (e != null) {
                    setState(() {
                      error = e;
                    });
                  } else {
                    LocalFavoritesManager().createFolder(controller.text);
                    context.pop();
                  }
                },
                child: Text("Create".tl),
              ),
            ],
          );
        },
      );
    },
  );
}

String? validateFolderName(String newFolderName) {
  var folders = LocalFavoritesManager().folderNames;
  if (newFolderName.isEmpty) {
    return "Folder name cannot be empty".tl;
  } else if (newFolderName.length > 50) {
    return "Folder name is too long".tl;
  } else if (folders.contains(newFolderName)) {
    return "Folder already exists".tl;
  }
  return null;
}

Future<void> addFavorite(List<Comic> comics) async {
  final manager = LocalFavoritesManager();
  var folders = manager.folderNames;
  if (folders.isEmpty) {
    await newFolder();
    folders = manager.folderNames;
    if (folders.isEmpty) return;
  }

  await showDialog<void>(
    context: App.rootContext,
    builder: (context) {
      final quick = appdata.settings['quickFavorite'];
      String? selectedFolder = folders.contains(quick)
          ? quick
          : folders.singleOrNull;

      return StatefulBuilder(
        builder: (context, setState) {
          return ContentDialog(
            title: "Select a folder".tl,
            content: Select(
              title: Text("Folder".tl),
              current: selectedFolder,
              values: folders,
              minWidth: 112,
              onTap: (v) => setState(() => selectedFolder = folders[v]),
            ),
            actions: [
              FilledButton(
                onPressed: () {
                  if (selectedFolder != null) {
                    for (var comic in comics) {
                      LocalFavoritesManager().addComic(
                        selectedFolder!,
                        FavoriteItem(
                          id: comic.id,
                          name: comic.title,
                          coverPath: comic.cover,
                          author: comic.subtitle ?? '',
                          type: comic is ReadLaterComic
                              ? comic.type
                              : ComicType.fromKey(comic.sourceKey),
                          tags: comic.tags ?? [],
                        ),
                      );
                    }
                    context.pop();
                  }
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

Future<void> updateComicsInfo(String folder) =>
    _refreshFavoriteFolders([folder]);

Future<void> updateAllComicsInfo() =>
    _refreshFavoriteFolders(LocalFavoritesManager().folderNames);

Future<void> _refreshFavoriteFolders(List<String> folders) async {
  if (folders.isEmpty) return;
  UpdateSession? active;
  var cancelled = false;
  final dialog = showLoadingDialog(
    App.rootContext,
    barrierDismissible: false,
    withProgress: true,
    onCancel: () {
      cancelled = true;
      active?.cancel();
    },
    message: folders.first,
  );
  var updated = 0;
  var skipped = 0;
  var errors = 0;
  final failures = <String>[];
  try {
    for (var i = 0; i < folders.length; i++) {
      if (cancelled || FollowUpdatesBackend.restoring) return;
      final folder = folders[i];
      dialog.setMessage(folder);
      active = UpdateSession(folder, true, metadataOnly: true);
      try {
        await for (final progress in active.progress) {
          if (cancelled || progress.status == 'cancelled') return;
          dialog.setProgress((i + progress.fraction) / folders.length);
          if (progress.isDone) {
            updated += progress.updated;
            skipped += progress.skipped;
            errors += progress.errors;
            if (progress.failedTitles.isNotEmpty) {
              failures.add('$folder\n${progress.failedTitles.join('\n')}');
            }
          }
        }
      } catch (error, stack) {
        Log.error('Favorite metadata', error, stack);
        errors++;
        failures.add('$folder\n$error');
      }
    }
  } finally {
    dialog.close();
  }
  if (cancelled || FollowUpdatesBackend.restoring) return;
  final summary =
      'Refresh Completed: Success @success, Failed @failed, Skipped @skipped'
          .tlParams({'success': updated, 'failed': errors, 'skipped': skipped});
  if (failures.isEmpty) {
    App.rootContext.showMessage(message: summary);
  } else {
    showInfoDialog(
      context: App.rootContext,
      title: 'Update Comics Info'.tl,
      content: [summary, ...failures].join('\n\n'),
    );
  }
}

Future<void> sortFolders() async {
  var folders = LocalFavoritesManager().folderNames;

  await showPopUpWidget(
    App.rootContext,
    StatefulBuilder(
      builder: (context, setState) {
        return PopUpWidgetScaffold(
          title: "Sort".tl,
          tailing: [
            Tooltip(
              message: "Help".tl,
              child: IconButton(
                icon: const Icon(Icons.help_outline),
                onPressed: () {
                  showInfoDialog(
                    context: context,
                    title: "Reorder".tl,
                    content: "Long press and drag to reorder.".tl,
                  );
                },
              ),
            ),
          ],
          body: ReorderableListView.builder(
            onReorderItem: (oldIndex, newIndex) {
              setState(() {
                var item = folders.removeAt(oldIndex);
                folders.insert(newIndex, item);
              });
            },
            itemCount: folders.length,
            itemBuilder: (context, index) {
              return ListTile(
                key: ValueKey(folders[index]),
                title: Text(folders[index]),
              );
            },
          ),
        );
      },
    ),
  );

  LocalFavoritesManager().updateOrder(folders);
}

Future<void> importNetworkFolder(
  String source,
  int updatePageNum,
  String? folder,
  String? folderID,
) async {
  final manager = LocalFavoritesManager();
  try {
    final task = await manager.backendStore.importNetwork(
      runtime: JsEngine().runtime,
      requestJson: jsonEncode({
        'source': source,
        'comic_type': source.hashCode,
        'page_limit': updatePageNum,
        'folder': folder,
        'remote_folder': folderID,
        'at_end': appdata.settings['newFavoriteAddTo'] == 'end',
        'traditional': App.locale.countryCode == 'TW',
      }),
    );
    final dialog = showLoadingDialog(
      App.rootContext,
      barrierDismissible: false,
      onCancel: task.cancel,
      message: "Importing".tl,
    );
    try {
      while (true) {
        final snapshot = await task.nextSnapshot();
        if (snapshot == null) break;
        final event = jsonDecode(snapshot) as Map<String, dynamic>;
        final message =
            "Imported @a comics, loaded @b pages, received @c comics".tlParams({
              'a': event['added'],
              'b': event['pages'],
              'c': event['received'],
            });
        dialog.setMessage(message);
        if (event['status'] != 'running') {
          if (!dialog.closed) {
            final error = event['error'] as String?;
            App.rootContext.showMessage(
              message: error == null
                  ? message
                  : error == 'Folder already exists'
                  ? error.tl
                  : '$message\n$error',
            );
          }
          break;
        }
      }
    } finally {
      task.dispose();
      dialog.close();
      if (!FollowUpdatesBackend.restoring) manager.initCounts();
    }
  } catch (error, stack) {
    Log.error('Import network favorites', error, stack);
    App.rootContext.showMessage(message: error.toString());
  }
}
