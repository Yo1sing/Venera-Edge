import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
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
import 'package:venera_edge/foundation/image_provider/image_favorites_provider.dart';
import 'package:venera_edge/foundation/js_engine.dart';
import 'package:venera_edge/foundation/local.dart';
import 'package:venera_edge/foundation/read_later.dart';
import 'package:venera_edge/pages/image_favorites_page/image_favorites_page.dart';
import 'package:venera_edge/pages/reader/reader.dart';
import 'package:venera_edge/src/rust/api/local.dart';
import 'package:venera_edge/src/rust/frb_generated.dart';
import 'package:venera_edge/utils/translations.dart';

void main() {
  final library = Platform.environment['VENERA_BACKEND_LIBRARY'];
  if (library == null) {
    test('offline favorite images', () {}, skip: 'Set VENERA_BACKEND_LIBRARY');
    return;
  }
  LiveTestWidgetsFlutterBinding.ensureInitialized().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
  late Directory root;
  final books = <LocalComic>[];
  final colors = <Uint8List>[];
  const last = 12;

  setUpAll(() async {
    await RustLib.init(externalLibrary: ExternalLibrary.open(library));
    root = await Directory.systemTemp.createTemp('venera-offline-favorite-');
    App.dataPath = App.cachePath = root.path;
    await appdata.init();
    appdata.settings['language'] = 'en-US';
    appdata.settings['readerMode'] = 'galleryLeftToRight';
    appdata.settings['enablePageAnimation'] = false;
    appdata.settings['showSingleImageOnFirstPage'] = true;
    appdata.settings['enableClockAndBatteryInfoInReader'] = false;
    appdata.settings['recordReadingStatistics'] = false;
    await AppTranslation.init();
    await JsEngine().init();
    await ComicSourceManager().init();
    await LocalManager().init();
    await LocalFavoritesManager().init();
    await HistoryManager().init();
    await ReadLaterManager().init();
    for (final color in [
      Colors.red,
      Colors.green,
      Colors.blue,
      Colors.yellow,
    ]) {
      final recorder = ui.PictureRecorder();
      Canvas(recorder).drawColor(color, BlendMode.src);
      final picture = recorder.endRecording();
      final image = await picture.toImage(12, 16);
      colors.add(
        (await image.toByteData(
          format: ui.ImageByteFormat.png,
        ))!.buffer.asUint8List(),
      );
      image.dispose();
      picture.dispose();
    }
    final store = await LocalStore.open(path: '${root.path}/local.db');
    for (final (i, id) in ['local-book', 'downloaded-book'].indexed) {
      final grouped = i == 1;
      final type = grouped ? const ComicType(12345) : ComicType.local;
      final directory = 'library/$id';
      final pages = Directory(
        '${LocalManager().path}/$directory${grouped ? '/chapter_2' : ''}',
      )..createSync(recursive: true);
      for (int page = 1; page <= last; page++) {
        File(
          '${pages.path}/$page.png',
        ).writeAsBytesSync(colors[2 * i + (page == last ? 1 : 0)]);
      }
      store.save(
        comicJson: jsonEncode({
          'id': id,
          'title': id,
          'subtitle': '',
          'tags': [],
          'directory': directory,
          'cover': '1.png',
          'comic_type': type.value,
          'chapters': grouped
              ? {
                  'Preview': {'preview': 'Preview'},
                  'Story': {'chapter/2': 'Story'},
                }
              : null,
          'downloaded_chapters': [if (grouped) 'chapter/2'],
          'created_at': 1,
        }),
      );
      books.add(LocalManager().find(id, type)!);
    }
    store.close();
    store.dispose();
  });
  tearDownAll(() async {
    await appdata.flushSaves();
    ReadLaterManager().close();
    LocalFavoritesManager().close();
    HistoryManager().close();
    LocalManager().dispose();
    JsEngine().dispose();
    RustLib.dispose();
    await root.delete(recursive: true);
  });

  testWidgets(
    'offline pages survive reopening and each desktop favorites row scrolls independently',
    (tester) async {
      tester.view.physicalSize = const Size(760, 660);
      tester.view.devicePixelRatio = 1;
      await tester.binding.setSurfaceSize(const Size(760, 660));
      addTearDown(tester.view.reset);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      for (final name in ['flutter_memory_info', 'window_manager']) {
        final channel = MethodChannel(name);
        final messenger = tester.binding.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(
          channel,
          (call) async => call.method == 'isMaximized' ? false : null,
        );
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      }
      Future<void> show(Widget page) => tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.rootNavigatorKey,
          builder: (_, child) => Material(child: WindowFrame(child!)),
          home: page,
        ),
      );
      dynamic reader() => tester.state(find.byType(Reader));
      Future<void> waitForPage(int chapter, int page) async {
        for (int i = 0; i < 120; i++) {
          await tester.pump(const Duration(milliseconds: 20));
          if (find.byType(Reader).evaluate().isNotEmpty &&
              reader().images != null &&
              reader().chapter == chapter &&
              reader().currentSourcePage == page) {
            return;
          }
        }
        fail('Reader did not open chapter $chapter page $page');
      }

      Future<void> collect() async {
        final button = find.byTooltip('Collect the image');
        if (button.hitTestable().evaluate().isEmpty) {
          await tester.tapAt(tester.getCenter(find.byType(Reader)));
          await tester.pumpAndSettle();
        }
        await tester.tap(button);
        await tester.pumpAndSettle();
      }

      final favorites = ImageFavoriteManager();
      for (final (i, book) in books.indexed) {
        final chapter = i + 1;
        await show(
          ReaderWithLoading(
            id: book.id,
            sourceKey: book.sourceKey,
            // The downloaded book's stored number is stale. Its ID locates chapter 2.
            initialEp: 1,
            initialChapterId: i == 0 ? '0' : 'chapter/2',
            initialPage: 1,
          ),
        );
        await waitForPage(chapter, 1);
        await collect();
        expect(favorites.find(book.id, book.sourceKey)?.images.single.page, 1);
        reader().toPage(last);
        await waitForPage(chapter, last);
        await collect();
        await show(const SizedBox());
        await tester.pumpAndSettle();
      }
      HistoryManager().close();
      await HistoryManager().init();
      for (final (i, book) in books.indexed) {
        final saved = favorites.find(book.id, book.sourceKey)!;
        final images = saved.images.toList();
        expect(images.map((f) => f.page), [1, last]);
        expect(images.every((f) => f.imageKey.isEmpty), true);
        expect(
          await ImageFavoritesProvider(images.first).load(null, null),
          colors[i * 2],
        );
        expect(
          await ImageFavoritesProvider(images.last).load(null, null),
          colors[i * 2 + 1],
        );
        // Fill both rows with real pages so each has its own scrollable extent.
        saved.imageFavoritesEp.single.imageFavorites.addAll([
          for (int page = 2; page < last; page++)
            images.first.copyWith(page: page),
        ]);
        favorites.addOrUpdateOrDelete(saved);
      }
      await show(const Scaffold(body: ImageFavoritesPage()));
      await tester.pumpAndSettle();
      final rows = find.byWidgetPredicate(
        (w) => w is ListView && w.scrollDirection == Axis.horizontal,
      );
      expect(rows, findsNWidgets(2));
      final controllers = tester
          .widgetList<ListView>(rows)
          .map((row) => row.controller!)
          .toList();
      expect(controllers[0], isNot(same(controllers[1])));
      final mouse = await tester.startGesture(
        tester.getCenter(rows.first),
        kind: PointerDeviceKind.mouse,
      );
      await mouse.moveBy(const Offset(-25, 0));
      await tester.pump();
      await mouse.moveBy(const Offset(-175, 0));
      await mouse.up();
      await tester.pumpAndSettle();
      expect(controllers[0].offset, greaterThan(0));
      expect(controllers[1].offset, 0);
      final firstOffset = controllers[0].offset;
      final bar = find.byWidgetPredicate(
        (w) => w is Scrollbar && w.controller == controllers[1],
      );
      expect(tester.widget<Scrollbar>(bar).thumbVisibility, true);
      final thumb = await tester.startGesture(
        tester.getBottomLeft(bar) + const Offset(40, -3),
        kind: PointerDeviceKind.mouse,
      );
      await thumb.moveBy(const Offset(25, 0));
      await tester.pump();
      await thumb.moveBy(const Offset(125, 0));
      await thumb.up();
      await tester.pumpAndSettle();
      expect(controllers[1].offset, greaterThan(0));
      expect(controllers[0].offset, firstOffset);
      // The first row is the grouped downloaded book. History already stores
      // group 2, while the favorite stores the raw chapter number plus its ID.
      controllers[0].jumpTo(controllers[0].position.maxScrollExtent);
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(of: rows.first, matching: find.text('$last')),
      );
      await waitForPage(2, last);
      expect(reader().eid, 'chapter/2');
      expect(reader().widget.offlineChapters, {2});
      App.rootNavigatorKey.currentState!.pop();
      await tester.pumpAndSettle();
      await show(const SizedBox());
      await tester.pumpAndSettle();
    },
  );
}
