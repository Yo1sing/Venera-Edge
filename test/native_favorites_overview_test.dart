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
import 'package:venera_edge/foundation/js_engine.dart';
import 'package:venera_edge/foundation/local.dart';
import 'package:venera_edge/pages/favorites/favorites_page.dart';
import 'package:venera_edge/pages/settings/settings_page.dart';
import 'package:venera_edge/src/rust/api/settings.dart' as settings;
import 'package:venera_edge/src/rust/frb_generated.dart';
import 'package:venera_edge/utils/prism_localizations.dart';
import 'package:venera_edge/utils/translations.dart';

void main() {
  final library = Platform.environment['VENERA_BACKEND_LIBRARY'];
  if (library == null) {
    test('favorites overview', () {}, skip: 'Set VENERA_BACKEND_LIBRARY');
    return;
  }
  LiveTestWidgetsFlutterBinding.ensureInitialized().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
  final favorites = LocalFavoritesManager();
  late Directory root;
  const shelf = 'Weekend shelf';
  const source = 'demo';
  const sourceName = 'Demo library';
  setUpAll(() async {
    await RustLib.init(externalLibrary: ExternalLibrary.open(library));
    root = await Directory.systemTemp.createTemp('venera-favorites-overview-');
    App.dataPath = App.cachePath = root.path;
    await appdata.init();
    appdata.settings['language'] = 'en-US';
    appdata.settings['proxy'] = 'direct';
    appdata.settings['showFavoriteStatusOnTile'] = false;
    appdata.settings['showHistoryStatusOnTile'] = false;
    appdata.settings['favorites'] = [
      sourceName,
    ]; // Older Edge installations stored the title.
    await appdata.saveData(false);
    await AppTranslation.init();
    final sourceDir = Directory('${root.path}/comic_source')..createSync();
    File('${sourceDir.path}/demo.js').writeAsStringSync('''
      class Demo extends ComicSource {
        name = '$sourceName'; key = '$source'; version = '1.0.0';
        favorites = {loadComics: () => ({comics: [], maxPage: 1})};
      }
    ''');
    await JsEngine().init();
    await ComicSourceManager().init();
    await LocalManager().init();
    await favorites.init();
    favorites.createFolder(shelf);
    favorites.addComic(
      shelf,
      FavoriteItem(
        id: 'book',
        name: 'Saved book',
        coverPath: '',
        author: '',
        type: ComicType.local,
        tags: [],
      ),
    );
  });

  tearDownAll(() async {
    await appdata.flushSaves();
    favorites.close();
    LocalManager().dispose();
    JsEngine().dispose();
    RustLib.dispose();
    await root.delete(recursive: true);
  });

  testWidgets('overview restores source keys, layout and title action', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 850);
    addTearDown(tester.view.reset);
    Future<void> open(Widget body) async {
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.rootNavigatorKey,
          localizationsDelegates: const [PrismLocalizations.delegate],
          home: Scaffold(body: body),
        ),
      );
      await tester.pumpAndSettle();
    }

    Future<void> tap(Finder finder) async {
      expect(finder.hitTestable(), findsWidgets);
      await tester.tap(finder.hitTestable().first);
      await tester.pumpAndSettle();
    }

    Finder key(String value) => find.byKey(ValueKey(value));
    final layout = key('favorites-overview-layout');
    final local = key('favorites-overview-local-$shelf');
    final network = key('favorites-overview-network-$source');
    expect(appdata.settings['favorites'], [source]);
    expect(appdata.settings['favoriteFolderTitleAction'], 'openSidebar');
    await open(const FavoritesPage());
    expect(local, findsOneWidget);
    expect(network, findsOneWidget);
    for (final count in [1, 2, 3, 4]) {
      await tap(layout);
      await tap(
        find.widgetWithText(
          CheckedPopupMenuItem<int>,
          count == 1 ? '1 column' : '$count columns',
        ),
      );
      final grid = tester.widget<SliverGrid>(
        find.ancestor(of: local, matching: find.byType(SliverGrid)),
      );
      expect(
        (grid.gridDelegate as SliverGridDelegateWithFixedCrossAxisCount)
            .crossAxisCount,
        count,
      );
    }
    await tap(key('favorites-overview-menu'));
    for (final label in [
      'Import from file',
      'Export',
      'Refresh all favorites',
    ]) {
      expect(find.text(label).hitTestable(), findsOneWidget);
    }
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tap(local);
    expect(find.byType(ComicTile), findsOneWidget);
    await tap(find.text(shelf));
    expect(find.byType(CloseButton).hitTestable(), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await open(const LocalFavoritesSettings());
    await tap(find.text('Tap favorite folder name'));
    await tap(find.text('Return to favorites overview'));
    await appdata.flushSaves();
    final saved = jsonDecode(await settings.loadAppData(directory: root.path));
    expect(saved['implicitData']['favoritesOverviewColumns'], 4);
    expect(saved['settings']['favoriteFolderTitleAction'], 'returnToOverview');
    await open(const FavoritesPage());
    await tester.longPress(find.byType(ComicTile));
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(ComicTile), findsOneWidget);
    await tap(find.text(shelf));
    expect(layout, findsOneWidget);
    await tap(network);
    expect(find.byType(NetworkFavoritePage), findsOneWidget);
    await tap(find.text(sourceName));
    expect(layout, findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
