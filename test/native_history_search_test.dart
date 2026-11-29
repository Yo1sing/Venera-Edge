import 'dart:convert';
import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:venera_edge/components/components.dart';
import 'package:venera_edge/foundation/app.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/foundation/history.dart';
import 'package:venera_edge/foundation/js_engine.dart';
import 'package:venera_edge/foundation/local.dart';
import 'package:venera_edge/pages/history_page.dart';
import 'package:venera_edge/src/rust/frb_generated.dart';
import 'package:venera_edge/utils/translations.dart';

void main() {
  final library = Platform.environment['VENERA_BACKEND_LIBRARY'];
  if (library == null) {
    test('history page', () {}, skip: 'Set VENERA_BACKEND_LIBRARY');
    return;
  }
  LiveTestWidgetsFlutterBinding.ensureInitialized().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
  late Directory temp;
  final manager = HistoryManager();

  setUpAll(() async {
    await RustLib.init(externalLibrary: ExternalLibrary.open(library));
    temp = await Directory.systemTemp.createTemp('venera-history-search-');
    App.dataPath = App.cachePath = temp.path;
    await appdata.init();
    appdata.settings['language'] = 'en-US';
    appdata.settings['proxy'] = 'direct';
    appdata.settings['comicDisplayMode'] = 'detailed';
    appdata.settings['showFavoriteStatusOnTile'] = false;
    appdata.settings['showHistoryStatusOnTile'] = false;
    appdata.settings['blockedWords'] = ['Masked'];
    await appdata.saveData(false);
    await AppTranslation.init();
    await JsEngine().init();
    await ComicSourceManager().init();
    await LocalManager().init();
    await manager.init();
    final cover = File('${temp.path}/cover.png')
      ..writeAsBytesSync(
        base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==',
        ),
      );
    for (var i = 0; i < 40; i++) {
      manager.addHistory(
        History.fromMap({
          'type': i == 1 ? 0 : 54321,
          'id': i < 2 ? 'shared' : 'id-$i',
          'title': i == 3
              ? 'Masked shelf'
              : i.isEven
              ? 'Shelf $i'
              : 'Other $i',
          'subtitle': 'Writer',
          'time': DateTime(2026, 10, 22 - i, 9, 5).millisecondsSinceEpoch,
          'ep': 2,
          'page': 3,
          'cover': 'file://${cover.path}',
        }),
      );
    }
  });
  tearDownAll(() async {
    manager.close();
    LocalManager().dispose();
    JsEngine().dispose();
    RustLib.dispose();
    await temp.delete(recursive: true);
  });

  testWidgets(
    'search uses cached metadata, dates track the visible filtered row, and deletion keeps other history',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(420, 800);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.rootNavigatorKey,
          home: const HistoryPage(),
        ),
      );
      await tester.pumpAndSettle();
      Future<void> search(String text) async {
        await tester.enterText(find.byType(TextField), text);
        await tester.pumpAndSettle();
      }

      Future<void> tap(Finder finder) async {
        await tester.tap(finder);
        await tester.pumpAndSettle();
      }

      expect(find.text('2026-10-22 09:05'), findsOneWidget);
      await search('shared LOCAL');
      expect(find.byType(ComicTile), findsOneWidget);
      expect(find.text('Other 1'), findsOneWidget);
      await search('writer absent');
      expect(find.text('No comics'), findsOneWidget);
      await search('   ShELF   wrITER ');
      expect(
        tester.widget<SliverGridComics>(find.byType(SliverGridComics)).comics,
        hasLength(20),
      );
      final renamed = manager.getAll().first..title = 'Shelf renamed';
      manager.addHistory(renamed);
      await tester.pumpAndSettle();
      expect(find.text('Shelf renamed'), findsOneWidget);

      Future<void> checkThumb() async {
        final handle = find.byIcon(Icons.arrow_drop_down);
        final gesture = await tester.startGesture(tester.getCenter(handle));
        final seen = <String>{};
        for (final distance in [56.0, 113.0, 117.0]) {
          await gesture.moveBy(Offset(0, distance));
          await tester.pumpAndSettle();
          final header = find
              .ancestor(of: find.byType(TextField), matching: find.byType(Row))
              .first;
          final headerBottom = tester.getBottomLeft(header).dy;
          final items = tester.widgetList<ComicTile>(find.byType(ComicTile));
          final first = items.firstWhere((tile) {
            final card = find.byKey(
              ValueKey((tile.comic.sourceKey, tile.comic.id)),
            );
            return tester.getBottomLeft(card).dy > headerBottom;
          });
          final date = (first.comic as History).lastReadTime.split(' ').first;
          expect(find.text(date), findsOneWidget);
          seen.add(date);
        }
        expect(seen.length, greaterThan(1));
        await gesture.up();
        await tester.pumpAndSettle();
        expect(find.text(seen.last), findsNothing);
      }

      await checkThumb();
      tester.view.physicalSize = const Size(820, 660);
      await tester.pumpAndSettle();
      await search('Shelf');
      await checkThumb();

      await tap(find.byTooltip('Multi-Select'));
      await tap(find.byTooltip('Select All'));
      expect(find.text('20'), findsOneWidget);
      appdata.settings['blockedWords'] = ['Masked', 'Shelf renamed'];
      await tester.pumpAndSettle();
      expect(find.text('19'), findsOneWidget);
      appdata.settings['blockedWords'] = ['Masked'];
      await tester.pumpAndSettle();
      expect(find.text('19'), findsOneWidget);
      await tap(find.byTooltip('Select All'));
      await tap(find.byTooltip('Delete'));
      expect(find.text('No comics'), findsOneWidget);
      expect(find.byTooltip('Multi-Select'), findsOneWidget);
      await tap(find.byIcon(Icons.clear));
      expect(
        tester.widget<SliverGridComics>(find.byType(SliverGridComics)).comics,
        hasLength(19),
      );
      final remaining = manager.getAll();
      expect(remaining, hasLength(20));
      expect(remaining.any((item) => item.title == 'Masked shelf'), isTrue);
      expect(
        remaining.singleWhere((item) => item.id == 'shared').type.value,
        0,
      );
      expect(tester.takeException(), isNull);
    },
    timeout: const Timeout(Duration(minutes: 1)),
  );
}
