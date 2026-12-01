import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';
import 'package:venera_edge/components/window_frame.dart';
import 'package:venera_edge/foundation/app.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/foundation/comic_type.dart';
import 'package:venera_edge/foundation/favorites.dart';
import 'package:venera_edge/foundation/history.dart';
import 'package:venera_edge/foundation/js_engine.dart';
import 'package:venera_edge/foundation/local.dart';
import 'package:venera_edge/foundation/read_later.dart';
import 'package:venera_edge/pages/reader/reader.dart';
import 'package:venera_edge/src/rust/api/local.dart';
import 'package:venera_edge/src/rust/frb_generated.dart';
import 'package:venera_edge/utils/translations.dart';

void main() {
  final library = Platform.environment['VENERA_BACKEND_LIBRARY'];
  if (library == null) {
    test(
      'continuous viewport paging',
      () {},
      skip: 'Set VENERA_BACKEND_LIBRARY',
    );
    return;
  }
  LiveTestWidgetsFlutterBinding.ensureInitialized().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
  late Directory root;
  const chapters = ComicChapters({'tall': '1', 'wide': '2', 'tail': '3'});

  setUpAll(() async {
    await RustLib.init(externalLibrary: ExternalLibrary.open(library));
    root = await Directory.systemTemp.createTemp('venera-viewport-');
    App.dataPath = App.cachePath = root.path;
    await appdata.init();
    appdata.settings['language'] = 'en-US';
    appdata.settings['proxy'] = 'direct';
    appdata.settings['enablePageAnimation'] = false;
    appdata.settings['enableDoubleTapToZoom'] = false;
    appdata.settings['limitImageWidth'] = false;
    appdata.settings['enableClockAndBatteryInfoInReader'] = false;
    appdata.settings['recordReadingStatistics'] = false;
    await AppTranslation.init();
    await JsEngine().init();
    await ComicSourceManager().init();
    await LocalManager().init();
    await LocalFavoritesManager().init();
    await HistoryManager().init();
    await ReadLaterManager().init();
    // Chapter 1 is several screens high and chapter 2 several screens wide.
    for (final (id, w, h) in [
      ('tall', 32, 128),
      ('wide', 200, 32),
      ('tail', 32, 96),
    ]) {
      final dir = Directory('${LocalManager().path}/book/$id')
        ..createSync(recursive: true);
      final recorder = ui.PictureRecorder();
      Canvas(recorder).drawColor(Colors.blue, BlendMode.src);
      final picture = recorder.endRecording();
      final image = await picture.toImage(w, h);
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      File('${dir.path}/1.png').writeAsBytesSync(bytes!.buffer.asUint8List());
      image.dispose();
      picture.dispose();
    }
    final store = await LocalStore.open(path: '${root.path}/local.db');
    store.save(
      comicJson: jsonEncode({
        'id': 'viewport',
        'title': 'Viewport',
        'subtitle': '',
        'tags': [],
        'directory': 'book',
        'cover': 'tall/1.png',
        'chapters': chapters.toJson(),
        'comic_type': ComicType.local.value,
        'downloaded_chapters': chapters.ids.toList(),
        'created_at': 1,
      }),
    );
    store.close();
    store.dispose();
  });

  tearDownAll(() async {
    await appdata.flushSaves();
    HistoryManager().close();
    ReadLaterManager().close();
    LocalFavoritesManager().close();
    LocalManager().dispose();
    JsEngine().dispose();
    RustLib.dispose();
    await root.delete(recursive: true);
  });

  testWidgets(
    'edge taps and volume keys turn a viewport and stop at chapter boundaries',
    (tester) async {
      const size = Size(800, 600);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      await tester.binding.setSurfaceSize(size);
      addTearDown(tester.view.reset);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final messenger = tester.binding.defaultBinaryMessenger;
      for (final name in ['flutter_memory_info', 'window_manager']) {
        final channel = MethodChannel(name);
        messenger.setMockMethodCallHandler(
          channel,
          (call) async => call.method == 'isMaximized' ? false : null,
        );
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      }
      final comic = LocalManager().find('viewport', ComicType.local)!;
      final list = find.byType(ScrollablePositionedList);
      dynamic reader() => tester.state(find.byType(Reader));
      ScrollPosition position() => tester
          .state<ScrollableState>(
            find.descendant(of: list, matching: find.byType(Scrollable)).first,
          )
          .position;
      Future<void> until(String label, bool Function() ready) async {
        final elapsed = Stopwatch()..start();
        while (elapsed.elapsed < const Duration(seconds: 10)) {
          await tester.pump(const Duration(milliseconds: 20));
          if (ready()) return;
        }
        fail('Reader did not reach $label');
      }

      Future<void> loaded(int n) => until(
        'decoded chapter $n',
        () =>
            reader().chapter == n &&
            list.evaluate().length == 1 &&
            find
                .descendant(
                  of: find.byType(ComicImage),
                  matching: find.byType(RawImage),
                )
                .evaluate()
                .isNotEmpty,
      );
      Future<void> show(Widget page) => tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.rootNavigatorKey,
          builder: (_, child) => Material(child: WindowFrame(child!)),
          home: page,
        ),
      );
      Future<void> open(
        String mode,
        int chapter, {
        bool waterfall = false,
      }) async {
        await show(const SizedBox());
        appdata.settings['readerMode'] = mode;
        appdata.settings['readerWaterfall'] = waterfall;
        await show(
          Reader(
            type: comic.comicType,
            cid: comic.id,
            name: comic.title,
            chapters: chapters,
            initialChapter: chapter,
            initialPage: 1,
            history: History.fromModel(model: comic, ep: chapter, page: 1),
            author: '',
            tags: const [],
          ),
        );
        await loaded(chapter);
        await tester.pumpAndSettle();
      }

      Future<void> edgeTap(Alignment side) async {
        final point = side.alongSize(tester.getSize(list));
        await tester.tapAt(tester.getTopLeft(list) + point);
        await tester.pumpAndSettle();
      }

      Future<void> refreshInPlace(ScrollPosition scroll) async {
        final offset = scroll.pixels;
        final chapter = reader().chapter;
        final page = reader().page;
        final frames = find.descendant(
          of: find.byType(ComicImage),
          matching: find.byType(RawImage),
        );
        final viewport = tester.getRect(list);
        final visible = frames.evaluate().firstWhere(
          (item) => viewport.overlaps(
            tester.getRect(find.byElementPredicate((e) => identical(e, item))),
          ),
        );
        final before = (visible.widget as RawImage).image;
        await reader().reloadVisibleImages();
        await until('refreshed frame at the same offset', () {
          if (!visible.mounted) return false;
          final after = (visible.widget as RawImage).image;
          return after != null && !identical(after, before);
        });
        expect(position(), same(scroll));
        expect(scroll.pixels, closeTo(offset, 1));
        expect((reader().chapter, reader().page), (chapter, page));
      }

      await open('continuousTopToBottom', 2);
      reader().onUp();
      await loaded(1);
      await tester.pumpAndSettle();
      expect(
        position().extentAfter,
        closeTo(0, 1),
        reason:
            'The uncached previous image stays bottom-aligned after decoding',
      );
      expect(
        position().extentBefore,
        greaterThan(3 * position().viewportDimension),
      );

      await open('continuousTopToBottom', 1);
      final vertical = position();
      final step = vertical.viewportDimension * .9;
      expect(vertical.extentAfter, greaterThan(step * 3));
      final start = vertical.pixels;
      await edgeTap(const Alignment(0, .9));
      expect(vertical.pixels - start, closeTo(step, 1));
      await refreshInPlace(vertical);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(vertical.pixels - start, closeTo(2 * step, 1));
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();
      reader().onDown();
      await tester.pumpAndSettle();
      expect(vertical.pixels - start, closeTo(2 * step, 1));
      reader().onUp();
      await tester.pumpAndSettle();
      expect(vertical.pixels - start, closeTo(step, 1));
      while (vertical.extentAfter > .5) {
        expect(reader().turnPage(forward: true), isTrue);
        await tester.pumpAndSettle();
        expect(reader().chapter, 1);
      }
      reader().onDown();
      await loaded(2);
      expect(position().extentBefore + position().extentAfter, closeTo(0, 1));
      reader().onUp();
      await loaded(1);
      await tester.pumpAndSettle();
      expect(
        position().extentAfter,
        closeTo(0, 1),
        reason: 'Back opens the tail of the tall image',
      );
      expect(position().extentBefore, greaterThan(step * 3));

      for (final rtl in [false, true]) {
        await open(rtl ? 'continuousRightToLeft' : 'continuousLeftToRight', 2);
        final horizontal = position();
        final initial = horizontal.pixels;
        final horizontalStep = horizontal.viewportDimension * .9;
        expect(horizontal.extentAfter, greaterThan(horizontalStep * 3));
        await edgeTap(Alignment(rtl ? -.9 : .9, 0));
        expect(horizontal.pixels - initial, closeTo(horizontalStep, 1));
        reader().onUp();
        await tester.pumpAndSettle();
        expect(horizontal.pixels, closeTo(initial, 1));
        reader().onUp();
        await loaded(1);
        expect(position().extentBefore + position().extentAfter, closeTo(0, 1));
        reader().onDown();
        await loaded(2);
        expect(position().extentBefore, closeTo(0, 1));
      }

      await open('continuousTopToBottom', 1, waterfall: true);
      final waterfall = position();
      final initial = waterfall.pixels;
      await edgeTap(const Alignment(0, .9));
      expect(
        waterfall.pixels - initial,
        closeTo(waterfall.viewportDimension * .9, 1),
      );
      await refreshInPlace(waterfall);
      Future<void> advanceToChapter(int minimum) async {
        await until('waterfall chapter $minimum', () {
          if (reader().chapter >= minimum) return true;
          reader().onDown();
          return false;
        });
      }

      await advanceToChapter(2);
      expect(position(), same(waterfall));
      await advanceToChapter(3);
      expect(waterfall.extentAfter, greaterThan(step));
      expect(reader().widget.history.bookCompleted, isNot(true));
      while (waterfall.extentAfter > .5) {
        expect(reader().turnPage(forward: true), isTrue);
        await tester.pumpAndSettle();
        if (waterfall.extentAfter > .5) {
          expect(reader().widget.history.bookCompleted, isNot(true));
        }
      }
      await until(
        'completed book at image bottom',
        () => reader().widget.history.bookCompleted == true,
      );
      expect(reader().turnPage(forward: true), isFalse);
      await show(const SizedBox());
    },
  );
}
