import 'dart:convert';
import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:venera_edge/components/components.dart';
import 'package:venera_edge/foundation/app.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/foundation/js_engine.dart';
import 'package:venera_edge/foundation/local.dart';
import 'package:venera_edge/pages/local_comics_page.dart';
import 'package:venera_edge/src/rust/api/local.dart';
import 'package:venera_edge/src/rust/frb_generated.dart';
import 'package:venera_edge/utils/translations.dart';

void main() {
  final library = Platform.environment['VENERA_BACKEND_LIBRARY'];
  if (library == null) {
    test('local library page', () {}, skip: 'Set VENERA_BACKEND_LIBRARY');
    return;
  }
  LiveTestWidgetsFlutterBinding.ensureInitialized().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
  late Directory temp;
  final manager = LocalManager();
  final cover = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==',
  );

  setUpAll(() async {
    await RustLib.init(externalLibrary: ExternalLibrary.open(library));
    temp = await Directory.systemTemp.createTemp('venera-library-page-');
    App.dataPath = App.cachePath = temp.path;
    await appdata.init();
    appdata.settings['language'] = 'en-US';
    appdata.settings['proxy'] = 'direct';
    appdata.settings['showFavoriteStatusOnTile'] = false;
    appdata.settings['showHistoryStatusOnTile'] = false;
    await appdata.saveData(false);
    await AppTranslation.init();
    await JsEngine().init();
    await ComicSourceManager().init();
    await manager.init();
    final store = await LocalStore.open(path: '${temp.path}/local.db');
    for (final title in ['Alpha', 'Beta', 'Gamma']) {
      final dir = Directory('${temp.path}/$title')..createSync();
      File('${dir.path}/cover.png').writeAsBytesSync(cover);
      File('${dir.path}/001.png').writeAsBytesSync(cover);
      store.save(
        comicJson: jsonEncode({
          'id': title,
          'title': title,
          'subtitle': '',
          'tags': [],
          'directory': dir.path,
          'chapters': null,
          'cover': 'cover.png',
          'comic_type': 0,
          'downloaded_chapters': [],
          'created_at': 0,
        }),
      );
    }
    store.close();
    store.dispose();
  });

  tearDownAll(() async {
    await appdata.flushSaves();
    manager.dispose();
    JsEngine().dispose();
    RustLib.dispose();
    await temp.delete(recursive: true);
  });

  testWidgets('manage, reorder and search categories from the local library', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 820);
    addTearDown(tester.view.reset);
    final page = MaterialApp(
      navigatorKey: App.rootNavigatorKey,
      home: const LocalComicsPage(),
    );
    await tester.pumpWidget(page);
    await tester.pumpAndSettle();
    Future<void> tap(Finder finder) async {
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    Future<void> menu(String action) async {
      await tap(find.byIcon(Icons.more_horiz));
      await tap(find.text(action));
    }

    Iterable<String> titles() => tester
        .widgetList<ComicTile>(find.byType(ComicTile))
        .map((w) => w.comic.title);
    expect(titles(), ['Gamma', 'Beta', 'Alpha']);
    expect(find.text('Local · ${cover.length * 2} B'), findsNWidgets(3));
    await menu('New category');
    await tester.enterText(find.byType(TextField), 'Shelf');
    await tap(find.text('Confirm'));
    await tester.longPress(find.byType(ComicTile).first);
    await tester.pumpAndSettle();
    await tap(find.byType(ComicTile).at(2));
    await menu('Move to category');
    await tap(find.widgetWithText(SimpleDialogOption, 'Shelf'));
    await tap(find.widgetWithText(ChoiceChip, 'Shelf'));
    expect(titles(), ['Gamma', 'Alpha']);

    await menu('Reorder comics');
    final handles = find.byType(ReorderableDragStartListener);
    final start = tester.getCenter(handles.first);
    final end = tester.getCenter(handles.last);
    expect(handles.hitTestable(), findsNWidgets(2));
    final gesture = await tester.startGesture(start);
    final distance = end.dy - start.dy;
    for (var offset = 6.0; offset < distance + 24; offset += 6) {
      await gesture.moveTo(start + Offset(0, offset));
      await tester.pump(const Duration(milliseconds: 24));
    }
    await tester.pumpAndSettle();
    await gesture.up();
    await tester.pumpAndSettle();
    final rows = tester.widgetList<ListTile>(
      find.descendant(
        of: find.byType(ReorderableListView),
        matching: find.byType(ListTile),
      ),
    );
    expect(rows.map((row) => (row.title! as Text).data), ['Alpha', 'Gamma']);
    await tap(find.text('Confirm'));
    expect(titles(), ['Alpha', 'Gamma']);
    await tap(find.byIcon(Icons.search));
    await tester.enterText(find.byType(TextField), 'Beta');
    await tester.pumpAndSettle();
    expect(titles(), isEmpty);
    await tap(find.byIcon(Icons.close));
    await menu('Rename category');
    await tester.enterText(find.byType(TextField), 'Finished');
    await tap(find.text('Confirm'));
    expect(find.widgetWithText(ChoiceChip, 'Finished'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(page);
    await tester.pumpAndSettle();
    await tap(find.widgetWithText(ChoiceChip, 'Finished'));
    expect(titles(), ['Alpha', 'Gamma']);
    await menu('Remove category');
    await tap(find.text('Confirm'));
    await tap(find.widgetWithText(ChoiceChip, 'Uncategorized'));
    expect(titles().toSet(), {'Alpha', 'Beta', 'Gamma'});
    expect(File('${temp.path}/Alpha/cover.png').existsSync(), isTrue);

    final newBook = Directory('${manager.path}/New book')
      ..createSync(recursive: true);
    File('${newBook.path}/001.png').writeAsBytesSync(cover);
    File(
      '${temp.path}/Gamma/001.png',
    ).renameSync('${temp.path}/Gamma/page-moved');
    await menu('Refresh local library');
    for (
      var attempt = 0;
      attempt < 60 && !titles().contains('New book');
      attempt++
    ) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(titles().toSet(), {'Alpha', 'Beta', 'Gamma', 'New book'});
    expect(find.text('Local · Files missing'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
