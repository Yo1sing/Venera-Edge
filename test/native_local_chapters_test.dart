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
import 'package:venera_edge/pages/local_chapter_picker.dart';
import 'package:venera_edge/pages/reader/reader.dart';
import 'package:venera_edge/src/rust/api/local.dart';
import 'package:venera_edge/src/rust/frb_generated.dart';
import 'package:venera_edge/utils/translations.dart';

void main() {
  final library = Platform.environment['VENERA_BACKEND_LIBRARY'];
  if (library == null) {
    test('offline library chapters', () {}, skip: 'Set VENERA_BACKEND_LIBRARY');
    return;
  }
  LiveTestWidgetsFlutterBinding.ensureInitialized().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
  final local = LocalManager();
  final history = HistoryManager();
  late Directory directory;
  late LocalComic comic;

  Future<void> chooseOrder(
    WidgetTester tester,
    String menu,
    String label,
  ) async {
    await tester.tap(find.byKey(Key(menu)));
    await tester.pumpAndSettle();
    await tester.tap(
      find.ancestor(
        of: find.text(label),
        matching: find.byWidgetPredicate(
          (widget) => widget is CheckedPopupMenuItem,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  setUpAll(() async {
    await RustLib.init(externalLibrary: ExternalLibrary.open(library));
    directory = await Directory.systemTemp.createTemp(
      'venera-offline-chapters-',
    );
    App.dataPath = App.cachePath = directory.path;
    await appdata.init();
    appdata.settings['language'] = 'en-US';
    appdata.settings['proxy'] = 'direct';
    appdata.settings['readerMode'] = 'galleryLeftToRight';
    appdata.settings['enableClockAndBatteryInfoInReader'] = false;
    await appdata.saveData(false);
    await AppTranslation.init();
    await JsEngine().init();
    await ComicSourceManager().init();
    await local.init();
    await LocalFavoritesManager().init();
    await history.init();
    final png = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==',
    );
    for (final id in ['ep1', 'ep3']) {
      final folder = Directory('${local.path}/partial/$id')
        ..createSync(recursive: true);
      for (var i = 1; i <= 2; i++) {
        File('${folder.path}/$i.png').writeAsBytesSync(png);
      }
    }
    final store = await LocalStore.open(path: '${directory.path}/local.db');
    store.save(
      comicJson: jsonEncode({
        'id': 'partial',
        'title': 'Partial download',
        'subtitle': '',
        'tags': [],
        'directory': 'partial',
        'chapters': {
          'Preview': {'p': 'Unavailable preview'},
          'Story': {'ep1': 'First', 'ep2': 'Second', 'ep3': 'Third'},
        },
        'cover': 'ep1/1.png',
        'comic_type': 12345,
        'downloaded_chapters': ['ep3', 'ep1'],
        'created_at': 1,
      }),
    );
    store.close();
    store.dispose();
    // The original online source is absent for the entire test.
    comic = local.find('partial', const ComicType(12345))!;
  });

  tearDownAll(() async {
    await appdata.flushSaves();
    history.close();
    LocalFavoritesManager().close();
    local.dispose();
    JsEngine().dispose();
    RustLib.dispose();
    await directory.delete(recursive: true);
  });

  testWidgets(
    'offline directory sorts titles and hides exact duplicates per book',
    (tester) async {
      final book = LocalComic(
        id: 'directory',
        title: 'Grouped directory',
        subtitle: '',
        tags: [],
        directory: comic.directory,
        cover: comic.cover,
        comicType: comic.comicType,
        chapters: const ComicChapters.grouped({
          'Story': {'ten': '第十话', 'two': '第２话', 'one': '第1话'},
          'Mirror': {'ten': '第十话'},
          'Extras': {'other': '第十话'},
        }),
        downloadedChapters: ['ten', 'two', 'other'],
        createdAt: comic.createdAt,
      );
      appdata.settings.setEnabledComicSpecificSettings(
        book.id,
        book.sourceKey,
        true,
      );
      appdata.settings.setReaderSetting(
        book.id,
        book.sourceKey,
        'hideDuplicateChapters',
        true,
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showLocalChapterPicker(context, book),
                child: const Text('Open book'),
              ),
            ),
          ),
        ),
      );
      Future<void> open() async {
        await tester.tap(find.text('Open book'));
        await tester.pumpAndSettle();
      }

      await open();
      expect(find.text('Mirror'), findsNothing);
      expect(find.text('第1话'), findsNothing);
      expect(find.text('第十话'), findsNWidgets(2));
      await chooseOrder(tester, 'chapter-order', 'Chapter title ascending');
      expect(
        tester.getTopLeft(find.text('第２话')).dy,
        lessThan(tester.getTopLeft(find.text('第十话').first).dy),
      );
      Navigator.of(tester.element(find.byType(SimpleDialog))).pop();
      await tester.pumpAndSettle();
      appdata.settings.setReaderSetting(
        book.id,
        book.sourceKey,
        'hideDuplicateChapters',
        false,
      );
      await open();
      expect(find.text('Mirror'), findsOneWidget);
      expect(find.text('第十话'), findsNWidgets(3));
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('a missing book still has readable cached details', (
    tester,
  ) async {
    final missing = LocalComic(
      id: comic.id,
      title: comic.title,
      subtitle: 'Artist',
      description: 'Cached synopsis',
      tags: ['Adventure'],
      directory: comic.directory,
      chapters: comic.chapters,
      cover: comic.cover,
      comicType: comic.comicType,
      downloadedChapters: comic.downloadedChapters,
      createdAt: comic.createdAt,
      isMissing: true,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: TextButton(
                onPressed: () => showLocalChapterPicker(context, missing),
                child: const Text('Open book'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open book'));
    await tester.pumpAndSettle();
    expect(find.text('Read'), findsNothing);
    expect(find.text('First'), findsNothing);
    final status = tester.widget<SimpleDialogOption>(
      find.widgetWithText(SimpleDialogOption, 'Files missing'),
    );
    expect(status.onPressed, isNull);
    await tester.tap(find.text('View Detail'));
    await tester.pumpAndSettle();
    final details = tester
        .widget<SelectableText>(find.byType(SelectableText))
        .data!;
    for (final value in [
      'Artist',
      'Cached synopsis',
      'Adventure',
      missing.baseDir,
    ]) {
      expect(details, contains(value));
    }
  });

  testWidgets(
    'resume, change chapter and select in a partially downloaded group',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(420, 840);
      addTearDown(tester.view.reset);
      for (final name in ['flutter_memory_info', 'window_manager']) {
        final channel = MethodChannel(name);
        final messenger = tester.binding.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(
          channel,
          (call) async => call.method == 'isMaximized' ? false : null,
        );
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      }
      history.addHistory(
        History.fromModel(
          model: comic,
          group: 2,
          ep: 2,
          page: 7,
          readChapters: {'2-2'},
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.rootNavigatorKey,
          builder: (_, child) => Material(child: WindowFrame(child!)),
          home: Scaffold(
            body: Builder(
              builder: (context) => Center(
                child: TextButton(
                  onPressed: () => showLocalChapterPicker(context, comic),
                  child: const Text('Open library book'),
                ),
              ),
            ),
          ),
        ),
      );
      Future<void> pick(String label) async {
        await tester.tap(find.text('Open library book'));
        await tester.pumpAndSettle();
        expect(find.text('Preview'), findsNothing);
        expect(find.text('Second'), findsNothing);
        expect(find.text('First'), findsOneWidget);
        expect(find.text('Third'), findsOneWidget);
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
      }

      Reader reader() => tester.widget<Reader>(find.byType(Reader));
      Future<void> leave() async {
        App.rootNavigatorKey.currentState!.pop();
        await tester.pumpAndSettle();
      }

      await pick('Continue');
      expect(reader().offlineChapters, {2, 4});
      expect(reader().initialChapter, 2);
      expect(reader().initialPage, 1);
      expect(reader().history.readEpisode, containsAll(['2-2', '2-1']));
      final nextChapter = tester.widget<IconButton>(
        find.widgetWithIcon(IconButton, Icons.last_page),
      );
      nextChapter.onPressed!();
      await tester.pumpAndSettle();
      expect(reader().history.group, 2);
      expect(reader().history.ep, 3);
      await leave();

      final saved = history.find(comic.id, comic.comicType)!..page = 2;
      history.addHistory(saved);
      await pick('Continue');
      expect(reader().initialChapter, 4);
      expect(reader().initialPage, 2);
      await leave();
      await pick('Third');
      expect(reader().initialChapter, 4);
      expect(reader().initialPage, 1);
      expect(reader().history.readEpisode, containsAll(['2-1', '2-2', '2-3']));
      tester
          .widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.library_books),
          )
          .onPressed!();
      await tester.pumpAndSettle();
      expect(find.text('Preview'), findsNothing);
      expect(find.text('Second'), findsNothing);
      await chooseOrder(tester, 'chapter-order', 'Reversed source order');
      Finder drawerChapter(String title) => find.descendant(
        of: find.byType(SliverList),
        matching: find.text(title),
      );
      expect(
        tester.getTopLeft(drawerChapter('Third')).dy,
        lessThan(tester.getTopLeft(drawerChapter('First')).dy),
      );
      await chooseOrder(
        tester,
        'chapter-reading-order',
        'Source order (latest first)',
      );
      expect(reader().history.ep, 3);
      await tester.tap(drawerChapter('First'));
      await tester.pumpAndSettle();
      expect(reader().history.group, 2);
      expect(reader().history.ep, 1);
      await leave();
      await tester.tap(find.text('Open library book'));
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.text('Third')).dy,
        lessThan(tester.getTopLeft(find.text('First')).dy),
      );
      await tester.tap(find.text('Third'));
      await tester.pumpAndSettle();
      tester
          .widget<IconButton>(find.widgetWithIcon(IconButton, Icons.last_page))
          .onPressed!();
      await tester.pumpAndSettle();
      expect(reader().history.group, 2);
      expect(reader().history.ep, 1);
      await leave();
      await tester.pumpWidget(const SizedBox());
    },
  );
}
