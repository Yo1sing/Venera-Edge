import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:venera_edge/foundation/app.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/foundation/comic_type.dart';
import 'package:venera_edge/foundation/favorites.dart';
import 'package:venera_edge/foundation/js_engine.dart';
import 'package:venera_edge/foundation/local.dart';
import 'package:venera_edge/foundation/read_later.dart';
import 'package:venera_edge/pages/read_later_page.dart';
import 'package:venera_edge/src/rust/frb_generated.dart';
import 'package:venera_edge/utils/translations.dart';

void main() {
  final library = Platform.environment['VENERA_BACKEND_LIBRARY'];
  if (library == null) {
    test('native read later', () {}, skip: 'Set VENERA_BACKEND_LIBRARY');
    return;
  }
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  final manager = ReadLaterManager();
  final favorites = LocalFavoritesManager();
  const fantasy = Comic(
    'First book',
    '',
    'first',
    'A',
    ['fantasy'],
    '',
    'local',
    null,
    null,
  );
  const mystery = Comic(
    'Second book',
    '',
    'second',
    'B',
    ['mystery'],
    '',
    'local',
    null,
    null,
  );
  setUpAll(() async {
    await RustLib.init(externalLibrary: ExternalLibrary.open(library));
    root = await Directory.systemTemp.createTemp('venera-read-later-');
    App.dataPath = App.cachePath = root.path;
    await appdata.init();
    appdata.settings['language'] = 'en-US';
    appdata.settings['proxy'] = 'direct';
    await appdata.saveData(false);
    await AppTranslation.init();
    await JsEngine().init();
    await ComicSourceManager().init();
    await LocalManager().init();
    await favorites.init();
    favorites.createFolder('Selected');
    await manager.init();
    manager.toggle(fantasy);
    manager.toggle(mystery);
  });
  tearDownAll(() async {
    manager.close();
    favorites.close();
    LocalManager().dispose();
    JsEngine().dispose();
    RustLib.dispose();
    await root.delete(recursive: true);
  });
  testWidgets(
    'search tags, select matching entries, favorite, remove and undo',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.rootNavigatorKey,
          home: const ReadLaterPage(),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('First book'), findsOneWidget);
      expect(find.text('Second book'), findsOneWidget);
      await tester.tap(find.byTooltip('Search'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'FANTASY');
      await tester.pump();
      expect(find.text('Second book'), findsNothing);
      await tester.tap(find.byTooltip('Multi-Select'));
      await tester.pump();
      await tester.tap(find.byTooltip('Select All'));
      await tester.pump();
      await tester.tap(find.byTooltip('Add to favorites'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Confirm'));
      await tester.pumpAndSettle();
      expect(
        favorites.comicExists('Selected', fantasy.id, ComicType.local),
        isTrue,
      );
      expect(
        favorites.comicExists('Selected', mystery.id, ComicType.local),
        isFalse,
      );
      await tester.tap(find.byTooltip('Delete'));
      await tester.pumpAndSettle();
      expect(manager.containsComic(fantasy), isFalse);
      expect(manager.containsComic(mystery), isTrue);
      await tester.tap(find.text('Undo'));
      await tester.pumpAndSettle();
      expect(find.text('First book'), findsOneWidget);
      await tester.tap(find.byTooltip('Cancel'));
      await tester.pumpAndSettle();
      expect(find.text('Second book'), findsOneWidget);
    },
  );
}
