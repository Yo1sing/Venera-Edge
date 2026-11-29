part of 'settings_page.dart';

class AppSettings extends StatefulWidget {
  const AppSettings({super.key});

  @override
  State<AppSettings> createState() => _AppSettingsState();
}

class _AppSettingsState extends State<AppSettings> {
  @override
  Widget build(BuildContext context) {
    return SmoothCustomScrollView(
      slivers: [
        SliverAppbar(title: Text("App".tl)),
        _SettingPartTitle(
          title: "Data".tl,
          icon: Icons.storage,
        ),
        ListTile(
          title: Text("Storage Path for local comics".tl),
          subtitle: Text(LocalManager().path, softWrap: false),
          trailing: IconButton(
            icon: const Icon(Icons.copy),
            onPressed: () {
              Clipboard.setData(ClipboardData(text: LocalManager().path));
              context.showMessage(message: "Path copied to clipboard".tl);
            },
          ),
        ).toSliver(),
        _CallbackSetting(
          title: "Set New Storage Path".tl,
          actionTitle: "Set".tl,
          callback: () async {
            String? result;
            if (App.isAndroid) {
              var picker = DirectoryPicker();
              result = (await picker.pickDirectory())?.path;
            } else if (App.isIOS) {
              result = await selectDirectoryIOS();
            } else {
              result = await selectDirectory();
            }
            if (result == null) return;
            var loadingDialog = showLoadingDialog(
              App.rootContext,
              barrierDismissible: false,
              allowCancel: false,
            );
            var res = await LocalManager().setNewPath(result);
            loadingDialog.close();
            if (!mounted) return;
            if (res != null) {
              context.showMessage(message: res);
            } else {
              context.showMessage(message: "Path set successfully".tl);
            }
            setState(() {});
          },
        ).toSliver(),
        _CallbackSetting(
          title: 'Refresh local library'.tl,
          actionTitle: 'Refresh'.tl,
          callback: LocalManager().refreshLibrary,
        ).toSliver(),
        ListTile(
          title: Text("Cache Size".tl),
          subtitle: ValueListenableBuilder<int>(
            valueListenable: CacheManager().sizeListenable,
            builder: (_, size, _) => Text(bytesToReadableString(size)),
          ),
        ).toSliver(),
        _CallbackSetting(
          title: "Clear Cache".tl,
          actionTitle: "Clear".tl,
          callback: () async {
            var loadingDialog = showLoadingDialog(
              App.rootContext,
              barrierDismissible: false,
              allowCancel: false,
            );
            await CacheManager().clear();
            loadingDialog.close();
            context.showMessage(message: "Cache cleared".tl);
            setState(() {});
          },
        ).toSliver(),
        _CallbackSetting(
          title: "Cache Limit".tl,
          subtitle: "${appdata.settings['cacheSize']} MB",
          callback: () {
            showInputDialog(
              context: context,
              title: "Set Cache Limit".tl,
              hintText: "Size in MB".tl,
              inputValidator: RegExp(r"^\d+$"),
              onConfirm: (value) {
                appdata.settings['cacheSize'] = int.parse(value);
                appdata.saveData();
                setState(() {});
                return null;
              },
            );
          },
          actionTitle: 'Set'.tl,
        ).toSliver(),
        const CacheRetentionSetting().toSliver(),
        _CallbackSetting(
          title: "Export App Data".tl,
          callback: () async {
            var controller = showLoadingDialog(context);
            var file = await exportAppData(false);
            await saveFile(filename: "data.venera", file: file);
            controller.close();
          },
          actionTitle: 'Export'.tl,
        ).toSliver(),
        _CallbackSetting(
          title: "Import App Data".tl,
          callback: () async {
            var controller = showLoadingDialog(context);
            var file = await selectFile(ext: ['venera', 'picadata']);
            if (file != null) {
              var cacheFile =
                  File(FilePath.join(App.cachePath, "import_data_temp"));
              await file.saveTo(cacheFile.path);
              try {
                if (file.name.endsWith('picadata')) {
                  await importPicaData(cacheFile);
                } else {
                  await importAppData(cacheFile);
                }
              } catch (e, s) {
                Log.error("Import data", e.toString(), s);
                context.showMessage(message: "Failed to import data".tl);
              } finally {
                cacheFile.deleteIgnoreError();
                App.forceRebuild();
              }
            }
            controller.close();
          },
          actionTitle: 'Import'.tl,
        ).toSliver(),
        _CallbackSetting(
          title: 'Reading statistics'.tl,
          actionTitle: 'View'.tl,
          callback: () => context.to(() => const ReadingStatisticsPage()),
        ).toSliver(),
        _CallbackSetting(
          title: "Data Sync".tl,
          callback: () async {
            showPopUpWidget(context, const _WebdavSetting());
          },
          actionTitle: 'Set'.tl,
        ).toSliver(),
        _SettingPartTitle(
          title: "User".tl,
          icon: Icons.person_outline,
        ),
        SelectSetting(
          title: "Language".tl,
          settingKey: "language",
          optionTranslation: {
            "system": "System".tl,
            "zh-CN": "简体中文",
            "zh-TW": "繁體中文",
            "en-US": "English",
          },
          onChanged: () {
            App.forceRebuild();
          },
        ).toSliver(),
        _SwitchSetting(
          title: 'Convert Traditional Chinese to Simplified'.tl,
          settingKey: 'convertTraditionalToSimplified',
        ).toSliver(),
        if (!App.isLinux)
          _SwitchSetting(
            title: "Authorization Required".tl,
            settingKey: "authorizationRequired",
            onChanged: () async {
              var current = appdata.settings['authorizationRequired'];
              if (current) {
                final auth = LocalAuthentication();
                final bool canAuthenticateWithBiometrics =
                    await auth.canCheckBiometrics;
                final bool canAuthenticate = canAuthenticateWithBiometrics ||
                    await auth.isDeviceSupported();
                if (!canAuthenticate) {
                  context.showMessage(message: "Biometrics not supported".tl);
                  setState(() {
                    appdata.settings['authorizationRequired'] = false;
                  });
                  appdata.saveData();
                  return;
                }
              }
            },
          ).toSliver(),
      ],
    );
  }
}

class LogsPage extends StatefulWidget {
  const LogsPage({super.key});

  @override
  State<LogsPage> createState() => _LogsPageState();
}

class _LogsPageState extends State<LogsPage> {
  LogLevel? logLevelToShow;

  @override
  Widget build(BuildContext context) {
    final levelLabels = <LogLevel?, String>{
      null: 'All'.tl,
      LogLevel.info: 'Information'.tl,
      LogLevel.warning: 'Warning'.tl,
      LogLevel.error: 'Error'.tl,
    };
    var logToShow = logLevelToShow == null
        ? Log.logs
        : Log.logs.where((log) => log.level == logLevelToShow).toList();
    return Scaffold(
      appBar: Appbar(
        title: Text("Logs".tl),
        actions: [
          prism.PopupAnchor(
            targetBuilder: (open) => prism.IconButton(
              onPressed: open,
              icon: const Icon(Icons.filter_list_outlined),
            ),
            popupBuilder: (_) => prism.PopupMenu(
              items: [
                for (final entry in levelLabels.entries)
                  prism.PopupMenuItem(
                    label: entry.value,
                    checked: entry.key == logLevelToShow,
                    onPressed: () => setState(() => logLevelToShow = entry.key),
                  ),
              ],
            ),
          ),
          prism.PopupAnchor(
            targetBuilder: (open) => prism.IconButton(
              onPressed: open,
              icon: const Icon(Icons.more_horiz),
            ),
            popupBuilder: (_) => prism.PopupMenu(
              items: [
                prism.PopupMenuItem(
                  label: "Clear".tl,
                  onPressed: () => setState(() => Log.clear()),
                ),
                prism.PopupMenuItem(
                  label: "Disable Length Limitation".tl,
                  onPressed: () {
                    Log.ignoreLimitation = true;
                    context.showMessage(message: "Only valid for this run".tl);
                  },
                ),
                prism.PopupMenuItem(
                  label: "Export".tl,
                  onPressed: () => saveLog(Log().toString()),
                ),
              ],
            ),
          ),
        ],
      ),
      body: ListView.builder(
        reverse: true,
        controller: ScrollController(),
        itemCount: logToShow.length,
        itemBuilder: (context, index) {
          index = logToShow.length - index - 1;
          final colors = context.colorScheme;
          final (background, foreground) = switch (logToShow[index].level) {
            LogLevel.error => (colors.error, colors.onError),
            LogLevel.warning => (colors.errorContainer, colors.onErrorContainer),
            LogLevel.info => (colors.primaryContainer, colors.onPrimaryContainer),
          };
          return Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: SelectionArea(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        decoration: BoxDecoration(
                          color: Theme.of(context)
                              .colorScheme
                              .surfaceContainerHighest,
                          borderRadius:
                              const BorderRadius.all(Radius.circular(16)),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(5, 0, 5, 1),
                          child: Text(logToShow[index].title),
                        ),
                      ),
                      const SizedBox(
                        width: 3,
                      ),
                      Container(
                        decoration: BoxDecoration(
                          color: background,
                          borderRadius:
                              const BorderRadius.all(Radius.circular(16)),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(5, 0, 5, 1),
                          child: Text(
                            levelLabels[logToShow[index].level]!,
                            style: TextStyle(color: foreground),
                          ),
                        ),
                      ),
                    ],
                  ),
                  Text(logToShow[index].content),
                  Text(logToShow[index].time
                      .toString()
                      .replaceAll(RegExp(r"\.\w+"), "")),
                  TextButton(
                    onPressed: () {
                      Clipboard.setData(
                          ClipboardData(text: logToShow[index].content));
                    },
                    child: Text("Copy".tl),
                  ),
                  const Divider(),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  void saveLog(String log) async {
    saveFile(data: utf8.encode(log), filename: 'log.txt');
  }
}

class CacheRetentionSetting extends StatelessWidget {
  const CacheRetentionSetting({super.key});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: appdata.settings,
    builder: (context, _) => ListTile(
      title: Text('Keep unused cache'.tl),
      subtitle: Text(
        'Opening a cached image restarts its timer. With Never selected, only the size limit applies. Downloads and local comics are kept.'.tl,
      ),
      trailing: ChoiceDropdown<int>(
        value: appdata.settings['cacheRetentionDays'] as int,
        options: {
          1: '1 day'.tl,
          for (final days in [3, 7, 30])
            days: '@days days'.tlParams({'days': days}),
          0: 'Never'.tl,
        },
        onChanged: (days) {
          appdata.settings['cacheRetentionDays'] = days;
          appdata.saveData();
        },
      ),
    ),
  );
}

class _WebdavSetting extends StatefulWidget {
  const _WebdavSetting();

  @override
  State<_WebdavSetting> createState() => _WebdavSettingState();
}

class _WebdavSettingState extends State<_WebdavSetting> {
  String url = "";
  String user = "";
  String pass = "";
  String disableSync = "";
  late List<dynamic> originalConfig;
  late String originalExclusions;

  bool autoSync = true;

  bool isTesting = false;
  bool upload = true;

  @override
  void initState() {
    super.initState();
    disableSync = originalExclusions = appdata.settings['disableSyncFields'];
    originalConfig = appdata.settings['webdav'];
    if (originalConfig.isEmpty) return;
    url = originalConfig[0];
    user = originalConfig[1];
    pass = originalConfig[2];
    autoSync = appdata.implicitData['webdavAutoSync'] ?? true;
  }

  void onAutoSyncChanged(bool value) {
    setState(() {
      autoSync = value;
      appdata.setImplicitData('webdavAutoSync', value);
      appdata.writeImplicitData();
    });
  }

  Future<void> _saveSettings() async {
    final oldConfig = originalConfig;
    final oldExclusions = originalExclusions;
    final oldAuto = appdata.implicitData['webdavAutoSync'];
    final clear = url.trim().isEmpty && user.trim().isEmpty && pass.trim().isEmpty;
    final config = clear ? <String>[] : [url.trim(), user, pass];
    final exclusions = clear ? oldExclusions : disableSync;
    final automatic = !clear && autoSync;
    var queued = false;

    setState(() => isTesting = true);
    try {
      appdata.settings.replaceWebDav(
        previous: oldConfig, previousExclusions: oldExclusions,
        config: config, exclusions: exclusions,
      );
      queued = true;
      appdata.setImplicitData('webdavAutoSync', automatic);
      await appdata.saveImplicitData();
      await appdata.saveData(false);
      if (automatic) {
        final result = upload
            ? await DataSync().uploadData()
            : await DataSync().downloadData();
        if (result.error) throw StateError(result.errorMessage!);
      }
      if (mounted) {
        context.showMessage(message: "Saved".tl);
        App.rootPop();
      }
    } catch (error) {
      if (queued) {
        try {
          appdata.settings.replaceWebDav(
            previous: config, previousExclusions: exclusions,
            config: oldConfig, exclusions: oldExclusions,
          );
          if (appdata.implicitData['webdavAutoSync'] == automatic) {
            appdata.setImplicitData('webdavAutoSync', oldAuto);
            await appdata.saveImplicitData();
          }
          await appdata.saveData(false);
        } catch (rollbackError, stack) {
          Log.error('WebDAV', rollbackError, stack);
        }
      }
      if (mounted) {
        context.showMessage(message: error.toString());
        setState(() => isTesting = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopUpWidgetScaffold(
      title: "Webdav",
      body: SingleChildScrollView(
        child: Column(
          children: [
            const SizedBox(height: 12),
            TextField(
              decoration: InputDecoration(
                labelText: "URL",
                hintText: "A valid WebDav directory URL".tl,
                border: OutlineInputBorder(),
              ),
              controller: TextEditingController(text: url),
              onChanged: (value) => url = value,
            ),
            const SizedBox(height: 12),
            TextField(
              decoration: InputDecoration(
                labelText: "Username".tl,
                border: const OutlineInputBorder(),
              ),
              controller: TextEditingController(text: user),
              onChanged: (value) => user = value,
            ),
            const SizedBox(height: 12),
            TextField(
              decoration: InputDecoration(
                labelText: "Password".tl,
                border: const OutlineInputBorder(),
              ),
              controller: TextEditingController(text: pass),
              onChanged: (value) => pass = value,
            ),
            const SizedBox(height: 12),
            TextField(
              decoration: InputDecoration(
                labelText: "Skip Setting Fields (Optional)".tl,
                hintText: "field0, field1, field2, ...",
                hintStyle: TextStyle(color: Theme.of(context).hintColor),
                border: OutlineInputBorder(),
                suffixIcon: IconButton(
                  icon: Icon(Icons.help_outline),
                  onPressed: () {
                    showDialog(
                      context: context,
                      builder: (_) => AlertDialog(
                        title: Text("Skip Setting Fields".tl),
                        content: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              "When sync data, skip certain setting fields, which means these won't be uploaded / override.".tl,
                            ),
                            const SizedBox(height: 12),
                            Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    "See source code for available fields.".tl,
                                  ),
                                ),
                                Align(
                                  alignment: Alignment.centerRight,
                                  child: IconButton(
                                    icon: const Icon(Icons.open_in_new),
                                    onPressed: () {
                                      launchUrlString("https://github.com/venera-app/venera/blob/b08f11f6ac49bd07d34b4fcde233ed07e86efbc9/lib/foundation/appdata.dart#L138");
                                    },
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
              controller: TextEditingController(text: disableSync),
              onChanged: (value) => disableSync = value,
            ),
            const SizedBox(height: 12),
            ListTile(
              leading: Icon(Icons.sync),
              title: Text("Auto Sync Data".tl),
              contentPadding: EdgeInsets.zero,
              trailing: prism.Switch(
                value: autoSync,
                onChanged: onAutoSyncChanged,
              ),
            ),
            const SizedBox(height: 12),
            RadioGroup<bool>(
              groupValue: upload,
              onChanged: (value) {
                setState(() {
                  upload = value ?? upload;
                });
              },
              child: Row(
                children: [
                  Text("Operation".tl),
                  Radio<bool>(
                    value: true,
                  ),
                  Text("Upload".tl),
                  Radio<bool>(
                    value: false,
                  ),
                  Text("Download".tl),
                ],
              ),
            ),
            const SizedBox(height: 16),
            AnimatedSize(
              duration: const Duration(milliseconds: 200),
              child: autoSync
                  ? Container(
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: Theme.of(context).colorScheme.primaryContainer,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Row(
                        children: [
                          const Icon(Icons.info_outline, size: 20),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                                "Once the operation is successful, app will automatically sync data with the server."
                                    .tl),
                          ),
                        ],
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
            const SizedBox(height: 16),
            Center(
              child: Button.filled(
                isLoading: isTesting,
                onPressed: _saveSettings,
                child: Text("Continue".tl),
              ),
            )
          ],
        ).paddingHorizontal(16),
      ),
    );
  }
}
