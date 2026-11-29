import 'dart:convert';
import 'dart:io';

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
import 'package:venera_edge/foundation/local.dart';
import 'package:venera_edge/pages/follow_updates_page.dart';
import 'package:venera_edge/src/rust/api/settings.dart' as settings;
import 'package:venera_edge/src/rust/frb_generated.dart';
import 'package:venera_edge/utils/prism_localizations.dart';
import 'package:venera_edge/utils/translations.dart';

void main() {
  final library = Platform.environment['VENERA_BACKEND_LIBRARY'];
  if (library == null) {
    test('follow updates page', () {}, skip: 'Set VENERA_BACKEND_LIBRARY');
    return;
  }
  LiveTestWidgetsFlutterBinding.ensureInitialized().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
  final manager = LocalFavoritesManager();
  const first = 'Following';
  const second = 'Other shelf';
  const shared = 'shared';
  late Directory directory;

  setUpAll(() async {
    await RustLib.init(externalLibrary: ExternalLibrary.open(library));
    directory = await Directory.systemTemp.createTemp('venera-follow-page-');
    App.dataPath = App.cachePath = directory.path;
    await appdata.init();
    appdata.settings['language'] = 'en-US';
    appdata.settings['proxy'] = 'direct';
    appdata.settings['showFavoriteStatusOnTile'] = false;
    appdata.settings['showHistoryStatusOnTile'] = false;
    await appdata.saveData(false);
    await AppTranslation.init();
    await JsEngine().init();
    final sources = Directory('${directory.path}/comic_source')
      ..createSync(recursive: true);
    File('${sources.path}/slow.js').writeAsStringSync('''
class Slow extends ComicSource {
  name='Slow'; key='slow'; version='1.0.0';
  comic={loadInfo:async() => {await new Promise(()=>{});}};
}
''');
    await ComicSourceManager().init();
    await LocalManager().init();
    await manager.init();
    for (final folder in [first, second]) {
      manager.createFolder(folder);
      manager.prepareTableForFollowUpdates(folder, false);
      for (final id in [shared, 'another']) {
        manager.addComic(
          folder,
          FavoriteItem(
            id: id,
            name: 'Book $id',
            coverPath: '',
            author: '',
            type: ComicType.local,
            tags: [],
          ),
        );
        manager.updateUpdateTime(folder, id, ComicType.local, '2026-10-01');
        manager.updateUpdateTime(folder, id, ComicType.local, '2026-10-02');
      }
    }
    appdata.settings['followUpdatesFolder'] = first;
    await appdata.saveData(false);
  });

  tearDownAll(() async {
    await FollowUpdatesBackend.close();
    await appdata.flushSaves();
    manager.close();
    LocalManager().dispose();
    JsEngine().dispose();
    RustLib.dispose();
    await directory.delete(recursive: true);
  });

  testWidgets('startup, interval and daily time are editable and persisted', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: App.rootNavigatorKey,
        home: const FollowUpdatesPage(),
      ),
    );
    await tester.pumpAndSettle();

    Future<void> tap(Finder target) async {
      await tester.tap(target);
      await tester.pumpAndSettle();
    }

    Future<Map<String, dynamic>> savedSettings() async {
      await appdata.flushSaves();
      return jsonDecode(
        await settings.loadAppData(directory: directory.path),
      )['settings'];
    }

    expect(
      tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
      isTrue,
    );
    expect(find.text('Every 24 hours'), findsOneWidget);
    expect(find.text('Any time'), findsOneWidget);
    await tap(find.byType(SwitchListTile));
    await tap(find.byType(PopupMenuButton<int>));
    expect(find.byType(CheckedPopupMenuItem<int>), findsNWidgets(7));
    await tap(find.widgetWithText(CheckedPopupMenuItem<int>, 'Every 6 hours'));
    await tap(find.widgetWithText(ListTile, 'Earliest daily check time'));
    final initial = tester
        .widget<TimePickerDialog>(find.byType(TimePickerDialog))
        .initialTime;
    await tap(find.text('OK'));
    final clock =
        '${initial.hour.toString().padLeft(2, '0')}:${initial.minute.toString().padLeft(2, '0')}';
    expect(find.text(clock), findsOneWidget);
    final saved = await savedSettings();
    expect(saved['followUpdatesCheckOnStart'], isFalse);
    expect(saved['followUpdatesCheckIntervalHours'], 6);
    expect(saved['followUpdatesCheckFixedTime'], clock);
    final startupHint = find.text(
      'On startup, check due comics even before the daily check time.',
    );
    expect(startupHint, findsNothing);
    await tap(find.byType(SwitchListTile));
    expect(startupHint, findsOneWidget);
    await tap(find.byTooltip('Disable'));
    expect(find.text('Any time'), findsOneWidget);
    expect(startupHint, findsNothing);
    expect((await savedSettings())['followUpdatesCheckFixedTime'], '');
  });

  testWidgets('swiping acknowledges just this comic in the displayed folder', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(980, 1000);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: App.rootNavigatorKey,
        home: const FollowUpdatesPage(),
      ),
    );
    await tester.pumpAndSettle();
    final tile = find.ancestor(
      of: find.byWidgetPredicate(
        (widget) => widget is ComicTile && widget.comic.id == shared,
      ),
      matching: find.byType(Dismissible),
    );
    final staleDismiss = tester.widget<Dismissible>(tile).onDismissed!;
    final before = manager.getUpdates(first).firstWhere((c) => c.id == shared);
    await tester.drag(tile, Offset(-tester.getSize(tile).width, 0));
    await tester.pumpAndSettle();
    expect(tile, findsNothing);
    expect(manager.getUpdates(first).map((c) => c.id), ['another']);
    expect(manager.countUpdates(second), 2);
    expect(appdata.settings['followUpdatesFolder'], first);
    final acknowledged = manager
        .getComicsWithUpdatesInfo(first)
        .singleWhere((c) => c.id == shared);
    expect(acknowledged.hasNewUpdate, isFalse);
    expect(acknowledged.lastCheckTime, before.lastCheckTime);
    expect(acknowledged.updateTime, before.updateTime);

    appdata.settings['followUpdatesFolder'] = second;
    await tester.pumpAndSettle();
    staleDismiss(DismissDirection.endToStart);
    expect(manager.countUpdates(second), 2);
    expect(tile, findsOneWidget);
    const renamed = 'Renamed shelf';
    manager.rename(second, renamed);
    await tester.pumpAndSettle();
    expect(appdata.settings['followUpdatesFolder'], renamed);
    expect(find.text(renamed), findsOneWidget);
    expect(manager.countUpdates(renamed), 2);
    manager.deleteFolder(renamed);
    await tester.pumpAndSettle();
    expect(appdata.settings['followUpdatesFolder'], isNull);
    expect(find.text('Not Configured'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'cancelling folder selection keeps the previous folder and its unread items',
    (tester) async {
      const target = 'Pending shelf';
      final unreadBefore = manager
          .getUpdates(first)
          .map((comic) => comic.id)
          .toList();
      manager.createFolder(target);
      manager.addComic(
        target,
        FavoriteItem(
          id: 'pending',
          name: 'Pending request',
          author: '',
          coverPath: '',
          type: ComicType.fromKey('slow'),
          tags: [],
        ),
      );
      appdata.settings['followUpdatesFolder'] = first;
      await appdata.saveData(false);
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.rootNavigatorKey,
          localizationsDelegates: const [PrismLocalizations.delegate],
          home: const FollowUpdatesPage(),
        ),
      );
      await tester.pumpAndSettle();
      Future<void> tap(Finder target) async {
        await tester.tap(target);
        await tester.pumpAndSettle();
      }

      await tap(find.text('Change Folder'));
      await tap(find.text('Folder'));
      await tap(find.text(target));
      await tap(find.text('Confirm'));
      expect(find.text('Updating comics...'), findsOneWidget);
      await tap(find.text('Cancel'));
      await FollowUpdatesBackend.close();
      await tester.pumpAndSettle();
      expect(find.text('Updating comics...'), findsNothing);
      expect(appdata.settings['followUpdatesFolder'], first);
      expect(manager.getUpdates(first).map((comic) => comic.id), unreadBefore);
      expect(
        manager.getComicsWithUpdatesInfo(target).single.lastCheckTime,
        isNull,
      );
    },
  );
}
