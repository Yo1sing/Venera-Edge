import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:venera_edge/components/components.dart';
import 'package:venera_edge/foundation/app.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/foundation/comic_type.dart';
import 'package:venera_edge/foundation/favorites.dart';
import 'package:venera_edge/foundation/follow_updates.dart';
import 'package:venera_edge/foundation/js_engine.dart';
import 'package:venera_edge/pages/favorites/favorites_page.dart';
import 'package:venera_edge/src/rust/frb_generated.dart';
import 'package:venera_edge/utils/translations.dart';

void main() {
  final library = Platform.environment['VENERA_BACKEND_LIBRARY'];
  if (library == null) {
    test(
      'favorite overview actions',
      () {},
      skip: 'Set VENERA_BACKEND_LIBRARY',
    );
    return;
  }
  LiveTestWidgetsFlutterBinding.ensureInitialized().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
  late Directory directory;
  final manager = LocalFavoritesManager();

  setUpAll(() async {
    await RustLib.init(externalLibrary: ExternalLibrary.open(library));
    directory = await Directory.systemTemp.createTemp(
      'venera-favorite-actions-',
    );
    App.dataPath = App.cachePath = directory.path;
    await appdata.init();
    appdata.settings['language'] = 'en-US';
    appdata.settings['proxy'] = 'direct';
    await appdata.saveData(false);
    await AppTranslation.init();
    await JsEngine().init();
    final sources = Directory('${directory.path}/comic_source')
      ..createSync(recursive: true);
    File('${sources.path}/overview.js').writeAsStringSync("""
class Overview extends ComicSource {
  name='Overview'; key='overview'; version='1.0.0';
  comic={loadInfo:async(id)=>{
    if(id==='wait') await new Promise(()=>{});
    return {title:'Updated '+id,cover:'cover',tags:{}};
  }};
}
""");
    await ComicSourceManager().init();
    await manager.init();
  });
  tearDownAll(() async {
    await FollowUpdatesBackend.close();
    manager.close();
    JsEngine().dispose();
    await appdata.flushSaves();
    RustLib.dispose();
    await directory.delete(recursive: true);
  });

  Future<void> openApp(WidgetTester tester) => tester.pumpWidget(
    MaterialApp(
      navigatorKey: App.rootNavigatorKey,
      home: const Scaffold(body: SizedBox()),
    ),
  );

  void add(String folder, String title, ComicType type) => manager.addComic(
    folder,
    FavoriteItem(
      id: title,
      name: title,
      author: '',
      coverPath: 'cover',
      type: type,
      tags: [],
    ),
  );

  testWidgets(
    'refresh reports every failed title, continues to the next folder and skips offline books',
    (tester) async {
      await openApp(tester);
      final source = ComicType.fromKey('overview');
      for (final folder in ['A', 'B']) {
        manager.createFolder(folder);
        add(folder, 'broken-$folder', const ComicType(-999));
        add(folder, 'readable-$folder', source);
      }
      add('B', 'offline', ComicType.local);

      await updateAllComicsInfo();
      await tester.pumpAndSettle();
      final report = tester.widget<Text>(find.textContaining('broken-A')).data!;
      expect(report, contains('A\nbroken-A'));
      expect(report, contains('B\nbroken-B'));
      expect(report, contains('Success 2, Failed 2, Skipped 1'));
      for (final folder in ['A', 'B']) {
        expect(
          manager.getFolderComics(folder).map((c) => c.name),
          contains('Updated readable-$folder'),
        );
      }
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      manager.deleteFolder('A');
      manager.deleteFolder('B');
    },
  );

  testWidgets('dismissing a running refresh stops before the next folder', (
    tester,
  ) async {
    await openApp(tester);
    manager.createFolder('First');
    manager.createFolder('Later');
    final source = ComicType.fromKey('overview');
    add('First', 'wait', source);
    add('Later', 'untouched', source);
    final job = updateAllComicsInfo();
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();
    await job.timeout(const Duration(seconds: 5));
    expect(manager.getFolderComics('Later').single.name, 'untouched');
    expect(find.text('Update Comics Info'), findsNothing);
    manager.deleteFolder('First');
    manager.deleteFolder('Later');
  });

  testWidgets(
    'folder picker exports one folder and the JSON can be imported again',
    (tester) async {
      await openApp(tester);
      manager.createFolder('Keep');
      manager.createFolder('Export me');
      add('Export me', 'saved title', ComicType.local);
      final output = File('${directory.path}/exported.json');
      const channel = MethodChannel('plugins.flutter.io/file_selector');
      final messenger = tester.binding.defaultBinaryMessenger;
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        if (call.method == 'openFile') return [output.path];
        return output.path;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final operation = exportFavoriteFolder();
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(SimpleDialogOption, 'Export me'));
      await tester.pumpAndSettle();
      await operation;
      expect(calls.single.method, 'getSavePath');
      expect(calls.single.arguments['suggestedName'], 'Export me.json');
      expect(jsonDecode(output.readAsStringSync())['name'], 'Export me');
      expect(await importFavoriteFolder(), isTrue);
      expect(calls.last.method, 'openFile');
      expect(
        manager.getFolderComics('Export me(0)').single.name,
        'saved title',
      );
      expect(manager.folderComics('Keep'), 0);
    },
  );

  testWidgets(
    'loading dialog cancels once per user dismissal and never on completion',
    (tester) async {
      await openApp(tester);
      var cancels = 0;
      LoadingDialogController open() => showLoadingDialog(
        App.rootContext,
        barrierDismissible: false,
        withProgress: true,
        onCancel: () => cancels++,
      );
      final completed = open();
      await tester.pumpAndSettle();
      completed.close();
      await tester.pumpAndSettle();
      expect(cancels, 0);
      open();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(cancels, 1);
      open();
      await tester.pumpAndSettle();
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(cancels, 2);
    },
  );
}
