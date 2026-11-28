import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:venera_edge/components/window_frame.dart';
import 'package:venera_edge/foundation/app.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/foundation/comic_type.dart';
import 'package:venera_edge/foundation/favorites.dart';
import 'package:venera_edge/foundation/history.dart';
import 'package:venera_edge/foundation/js_engine.dart';
import 'package:venera_edge/foundation/local.dart';
import 'package:venera_edge/foundation/random_comic_picker.dart';
import 'package:venera_edge/pages/random_comic.dart';
import 'package:venera_edge/pages/reader/reader.dart';
import 'package:venera_edge/src/rust/api/local.dart';
import 'package:venera_edge/src/rust/frb_generated.dart';
import 'package:venera_edge/utils/translations.dart';

void main() {
  final library = Platform.environment['VENERA_BACKEND_LIBRARY'];
  if (library == null) {
    test(
      'random comic sources and filters',
      () {},
      skip: 'Set VENERA_BACKEND_LIBRARY',
    );
    return;
  }
  LiveTestWidgetsFlutterBinding.ensureInitialized().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
  late Directory directory;
  final local = LocalManager();
  final favorites = LocalFavoritesManager();
  final history = HistoryManager();

  setUpAll(() async {
    await RustLib.init(externalLibrary: ExternalLibrary.open(library));
    directory = await Directory.systemTemp.createTemp('venera-random-comic-');
    App.dataPath = App.cachePath = directory.path;
    await appdata.init();
    appdata.settings['language'] = 'en-US';
    appdata.settings['proxy'] = 'direct';
    appdata.settings['enableClockAndBatteryInfoInReader'] = false;
    await appdata.saveData(false);
    await AppTranslation.init();
    await JsEngine().init();
    await ComicSourceManager().init();
    await local.init();
    await favorites.init();
    await history.init();
    favorites.createFolder('Shelf');
    favorites.createFolder('Second');
    FavoriteItem favorite(int type, String title) => FavoriteItem(
      id: 'shared',
      name: title,
      coverPath: '',
      author: '',
      type: ComicType(type),
      tags: [],
    );
    favorites.addComic('Shelf', favorite(101, 'Started'));
    favorites.addComic('Shelf', favorite(102, 'Finished'));
    favorites.addComic('Shelf', favorite(103, 'Unopened'));
    favorites.addComic('Second', favorite(102, 'Finished'));

    final store = await LocalStore.open(path: '${directory.path}/local.db');
    final images = Directory('${local.path}/legacy/ep2')
      ..createSync(recursive: true);
    File('${images.path}/1.png').writeAsBytesSync(
      base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==',
      ),
    );
    store.save(
      comicJson: jsonEncode({
        'id': 'legacy',
        'title': 'Local book',
        'subtitle': '',
        'tags': [],
        'directory': 'legacy',
        'chapters': {'ep1': 'First', 'ep2': 'Last'},
        'cover': 'ep2/1.png',
        'comic_type': 0,
        'downloaded_chapters': ['ep2'],
        'created_at': 1,
      }),
    );
    store.close();
    store.dispose();
    for (final (id, kind, title, ep, page, completed) in [
      ('shared', 101, 'Started', 1, 10, false),
      ('shared', 102, 'Finished', 1, 1, true),
      ('legacy', 0, 'Local book', 1, 10, null),
    ]) {
      history.addHistory(
        History.fromMap({
          'id': id,
          'type': kind,
          'title': title,
          'subtitle': '',
          'cover': '',
          'time': 10,
          'ep': ep,
          'page': page,
          'max_page': 10,
          'readEpisode': ['1'],
          'book_completed': completed,
        }),
      );
    }
  });
  tearDownAll(() async {
    history.close();
    favorites.close();
    local.dispose();
    JsEngine().dispose();
    RustLib.dispose();
    await directory.delete(recursive: true);
  });

  test(
    'collections, filters, duplicate favorites and colliding source IDs',
    () async {
      Future<Comic?> draw(
        RandomComicCollection collection,
        RandomComicStatus status, {
        String? folder,
        Comic? previous,
      }) => RandomComicPicker.draw(
        collection: collection,
        status: status,
        folder: folder,
        previous: previous,
      );
      const f = RandomComicCollection.favorites;
      const h = RandomComicCollection.history;
      const l = RandomComicCollection.local;
      expect((await draw(f, RandomComicStatus.notStarted))?.title, 'Unopened');
      expect((await draw(f, RandomComicStatus.inProgress))?.title, 'Started');
      expect((await draw(f, RandomComicStatus.completed))?.title, 'Finished');
      final original = await draw(f, RandomComicStatus.any, folder: 'Second');
      expect(original?.title, 'Finished');
      expect(
        (await draw(
          f,
          RandomComicStatus.any,
          folder: 'Second',
          previous: original,
        ))?.title,
        'Finished',
      );
      expect(
        (await draw(f, RandomComicStatus.any, previous: original))?.title,
        isNot('Finished'),
      );
      expect(
        await draw(f, RandomComicStatus.notStarted, folder: 'Second'),
        isNull,
      );
      expect(await draw(h, RandomComicStatus.notStarted), isNull);
      expect((await draw(h, RandomComicStatus.completed))?.title, 'Finished');
      expect(await draw(l, RandomComicStatus.completed), isNull);
      expect(
        (await draw(l, RandomComicStatus.inProgress))?.title,
        'Local book',
      );
      final record = history.find('legacy', ComicType.local)!..ep = 2;
      history.addHistory(record);
      expect((await draw(l, RandomComicStatus.completed))?.title, 'Local book');
    },
  );

  testWidgets('choose a collection, reroll, and open the local result', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(380, 840);
    addTearDown(tester.view.reset);
    for (final name in ['flutter_memory_info', 'window_manager']) {
      final channel = MethodChannel(name);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        (call) async => call.method == 'isMaximized' ? false : null,
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );
    }
    final record = history.find('legacy', ComicType.local)!
      ..ep = 2
      ..page = 1;
    history.addHistory(record);
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: App.rootNavigatorKey,
        builder: (_, child) => Material(child: WindowFrame(child!)),
        home: const Scaffold(
          body: CustomScrollView(slivers: [RandomComicCard()]),
        ),
      ),
    );
    await tester.tap(find.text('Random comic'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Pick'));
    await tester.pumpAndSettle();
    final title = [
      'Started',
      'Finished',
      'Unopened',
    ].singleWhere((s) => find.text(s).evaluate().isNotEmpty);
    await tester.tap(find.text('Pick again'));
    await tester.pumpAndSettle();
    expect(find.text(title), findsNothing);
    await tester.tap(find.text('Favorites').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Local').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Pick'));
    await tester.pumpAndSettle();
    expect(find.text('Local book'), findsOneWidget);
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(tester.widget<Reader>(find.byType(Reader)).cid, 'legacy');
    // The last chapter has one image. Wait for the reader's debounced write.
    for (
      var i = 0;
      i < 50 && history.find('legacy', ComicType.local)!.bookCompleted != true;
      i++
    ) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(history.find('legacy', ComicType.local)!.bookCompleted, isTrue);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
