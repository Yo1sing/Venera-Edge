import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:photo_view/photo_view.dart';
import 'package:photo_view/photo_view_gallery.dart';
import 'package:venera_edge/components/components.dart'
    show NavigatorHostVisibility;
import 'package:venera_edge/components/window_frame.dart';
import 'package:venera_edge/foundation/app.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/foundation/comic_type.dart';
import 'package:venera_edge/foundation/favorites.dart';
import 'package:venera_edge/foundation/history.dart';
import 'package:venera_edge/foundation/image_provider/reader_image.dart';
import 'package:venera_edge/foundation/js_engine.dart';
import 'package:venera_edge/foundation/local.dart';
import 'package:venera_edge/foundation/read_later.dart';
import 'package:venera_edge/pages/comic_details_page/comic_page.dart';
import 'package:venera_edge/pages/reader/reader.dart';
import 'package:venera_edge/pages/settings/settings_page.dart';
import 'package:venera_edge/src/rust/api/local.dart';
import 'package:venera_edge/src/rust/api/settings.dart' as settings;
import 'package:venera_edge/src/rust/frb_generated.dart';
import 'package:venera_edge/utils/prism_localizations.dart';
import 'package:venera_edge/utils/translations.dart';

void main() {
  final library = Platform.environment['VENERA_BACKEND_LIBRARY'];
  if (library == null) {
    test('spread reader', () {}, skip: 'Set VENERA_BACKEND_LIBRARY');
    return;
  }
  LiveTestWidgetsFlutterBinding.ensureInitialized().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
  late Directory root;
  const book = 'spread-test';
  const chapters = ComicChapters({'a': 'Part A', 'b': 'Part B'});

  setUpAll(() async {
    await RustLib.init(externalLibrary: ExternalLibrary.open(library));
    root = await Directory.systemTemp.createTemp('venera-spread-');
    App.dataPath = App.cachePath = root.path;
    await appdata.init();
    appdata.settings['language'] = 'en-US';
    appdata.settings['proxy'] = 'direct';
    appdata.settings['enablePageAnimation'] = false;
    appdata.settings['enableClockAndBatteryInfoInReader'] = false;
    appdata.settings['recordReadingStatistics'] = false;
    await appdata.saveData(false);
    await AppTranslation.init();
    await JsEngine().init();
    final sources = await Directory(
      '${root.path}/comic_source',
    ).create(recursive: true);
    await File('${sources.path}/gallery.js').writeAsString('''
      class Gallery extends ComicSource {
        name='Gallery'; key='gallery'; version='1.0.0';
        comic={
          loadInfo: async id=>{
            if (id.startsWith('slow') && !globalThis.fast) await new Promise(r=>globalThis.releaseLoad=r);
            return {title:id,cover:globalThis.imageUrl,tags:{},chapters:{first:{a:'A'},second:{b:'B'}}};
          },
          loadEp: (id,ep)=>({images:Array.from({length:6},(_,i)=>globalThis.imageUrl+'?page='+i)})
        };
      }
    ''');
    await ComicSourceManager().init();
    await LocalManager().init();
    await LocalFavoritesManager().init();
    await HistoryManager().init();
    await ReadLaterManager().init();
    final store = await LocalStore.open(path: '${root.path}/local.db');
    try {
      for (final chapter in chapters.ids) {
        final dir = Directory('${LocalManager().path}/book/$chapter')
          ..createSync(recursive: true);
        final widths = chapter == 'a'
            ? [32, 56, 144, 32, 32, 32, 32, 32]
            : [32, 32];
        for (final (index, width) in widths.indexed) {
          final recorder = ui.PictureRecorder();
          Canvas(recorder).drawColor(Colors.blue, BlendMode.src);
          final picture = recorder.endRecording();
          final image = await picture.toImage(width, 80);
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          File(
            '${dir.path}/${index + 1}.png',
          ).writeAsBytesSync(bytes!.buffer.asUint8List());
          image.dispose();
          picture.dispose();
        }
      }
      store.save(
        comicJson: jsonEncode({
          'id': book,
          'title': 'Spread fixture',
          'subtitle': '',
          'tags': [],
          'directory': 'book',
          'cover': 'a/1.png',
          'chapters': chapters.toJson(),
          'comic_type': ComicType.local.value,
          'downloaded_chapters': chapters.ids.toList(),
          'created_at': 1,
        }),
      );
    } finally {
      store.close();
      store.dispose();
    }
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
    'refresh replaces a resized image while its old request is pending',
    (tester) async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final slow = Completer<void>();
      var requests = 0;
      final first = File(
        '${LocalManager().path}/book/a/1.png',
      ).readAsBytesSync();
      final fresh = File(
        '${LocalManager().path}/book/a/2.png',
      ).readAsBytesSync();
      server.listen((request) async {
        final index = ++requests;
        if (index == 1) await slow.future;
        if (index == 3) request.response.statusCode = 404;
        request.response.add(index == 1 ? first : fresh);
        await request.response.close();
      });
      final url = 'http://127.0.0.1:${server.port}/page';
      final sizes = <Size>[];
      Widget image() => MaterialApp(
        home: ComicImage(
          image: ReaderImageProvider(url, null, 'book', 'chapter', 1),
          cacheWidth: 28,
          onImageSize: sizes.add,
        ),
      );
      Future<void> until(bool Function() ready) async {
        for (var i = 0; i < 150; i++) {
          await tester.pump(const Duration(milliseconds: 20));
          if (ready()) return;
        }
        fail(
          'Image refresh timed out after $requests requests, decoded $sizes',
        );
      }

      dynamic state() => tester.state(find.byType(ComicImage));
      try {
        await tester.pumpWidget(image());
        await until(() => requests == 1);
        await state().reload();
        await until(() => sizes.isNotEmpty);
        expect(sizes.last, const Size(28, 40));
        slow.complete();
        await tester.pumpAndSettle();
        await tester.pumpWidget(const SizedBox());
        await tester.pumpWidget(image());
        await until(() => sizes.length > 1);
        expect(sizes, everyElement(const Size(28, 40)));
        expect(requests, 2);
        await state().reload();
        await until(() => find.text('Retry').evaluate().isNotEmpty);
        await state().reload();
        await until(() => sizes.length > 2);
        expect(requests, 4);
        expect(tester.takeException(), isNull);
      } finally {
        if (!slow.isCompleted) slow.complete();
        await tester.pumpWidget(const SizedBox());
        await server.close(force: true);
      }
    },
  );

  testWidgets(
    'spread controls, geometry and source page survive chapter changes, rotation and reopening',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      Future<void> resize(Size size) async {
        tester.view.physicalSize = size;
        await tester.binding.setSurfaceSize(size);
        await tester.pumpAndSettle();
      }

      await resize(const Size(1000, 680));
      addTearDown(tester.view.reset);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final messenger = tester.binding.defaultBinaryMessenger;
      for (final channelName in ['flutter_memory_info', 'window_manager']) {
        final channel = MethodChannel(channelName);
        messenger.setMockMethodCallHandler(
          channel,
          (call) async => call.method == 'isMaximized' ? false : null,
        );
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      }

      const viewportKey = ValueKey('reader-test-viewport');
      Future<void> show(Widget page) => tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.rootNavigatorKey,
          localizationsDelegates: const [PrismLocalizations.delegate],
          builder: (_, child) => Material(child: WindowFrame(child!)),
          home: Scaffold(key: viewportKey, body: page),
        ),
      );
      Future<void> until(String label, bool Function() ready) async {
        for (var i = 0; i < 100; i++) {
          await tester.pump(const Duration(milliseconds: 25));
          if (ready()) return;
        }
        fail('Reader did not reach $label');
      }

      Future<void> tap(Finder finder) async {
        await tester.tap(finder.first);
        await tester.pumpAndSettle();
      }

      Finder key(String name) => find.byKey(ValueKey(name));
      Finder image(int n) => key('reader-spread-image-$n');
      dynamic reader() => tester.state(find.byType(Reader));
      (int, int) range() => reader().imageLayout.range(reader().page);
      final menu = key('reader-spread-options');
      Future<void> toolbar() async {
        await tester.pumpAndSettle();
        if (menu.hitTestable().evaluate().isNotEmpty) return;
        await tester.tapAt(tester.getCenter(find.byType(PhotoViewGallery)));
        await until('toolbar', () => menu.hitTestable().evaluate().isNotEmpty);
        await tester.pumpAndSettle();
      }

      Future<void> chooseLayout(String label) async {
        await tap(menu);
        final item = find.ancestor(
          of: find.text(label),
          matching: find.byWidgetPredicate(
            (widget) => widget is PopupMenuItem<VoidCallback>,
          ),
        );
        await tester.ensureVisible(item);
        await tap(item);
      }

      await show(const ReaderSettings());
      final setting = find.widgetWithText(ListTile, 'Two-page spread');
      final toggle = find.byWidget(tester.widget<ListTile>(setting).trailing!);
      await tester.ensureVisible(toggle);
      await tap(toggle);
      expect(appdata.settings['readerTwoPageSpread'], true);
      await show(const ReaderWithLoading(id: book, sourceKey: 'local'));
      await until('decoded page proportions', () {
        if (image(1).evaluate().isEmpty || image(2).evaluate().isEmpty) {
          return false;
        }
        final size = tester.getSize(image(1));
        return (size.width / size.height - 0.4).abs() < .01;
      });
      final left = tester.getRect(image(1)), right = tester.getRect(image(2));
      expect(left.height, closeTo(right.height, 1));
      expect(left.right, closeTo(right.left, 1));
      expect(right.width / right.height, closeTo(.7, .01));
      ui.Image? decoded(int number) {
        final raw = find.descendant(
          of: image(number),
          matching: find.byType(RawImage),
        );
        return raw.evaluate().isEmpty
            ? null
            : tester.widget<RawImage>(raw.first).image;
      }

      final first = decoded(1), second = decoded(2);
      expect(first, isNotNull);
      expect(second, isNotNull);
      await toolbar();
      await tap(find.byTooltip('Reload'));
      await until(
        'both refreshed images',
        () =>
            decoded(1) != null &&
            !identical(decoded(1), first) &&
            decoded(2) != null &&
            !identical(decoded(2), second),
      );
      expect(range(), (0, 2));
      expect(reader().chapter, 1);
      await tester.tapAt(tester.getCenter(find.byType(PhotoViewGallery)));
      await tester.pumpAndSettle();
      PhotoViewController currentController() {
        final gallery = find.byType(PhotoViewGallery);
        return tester
            .widget<PhotoViewGallery>(gallery)
            .builder!(tester.element(gallery), reader().page)
            .controller!;
      }

      final controller = currentController();
      final initial = controller.getInitialScale!()!;
      Future<void> doubleTapAt(Offset at) async {
        await tester.tapAt(at);
        await tester.pump(const Duration(milliseconds: 45));
        await tester.tapAt(at);
        await tester.pumpAndSettle();
      }

      await doubleTapAt(right.center);
      expect(controller.scale, greaterThan(initial * 1.2));
      expect(reader().currentSourcePage, 2);
      final zoom = controller.scale!;
      appdata.settings['readerBackground'] = 'sepia';
      appdata.settings['readerNightMode'] = 'warm';
      appdata.settings['readerNightModeIntensity'] = 0.4;
      reader().update();
      await tester.pumpAndSettle();
      expect(
        (tester
                    .widget<PhotoViewGallery>(find.byType(PhotoViewGallery))
                    .backgroundDecoration
                as BoxDecoration)
            .color,
        const Color(0xfff1e4c3),
      );
      expect(
        tester.widget<ColoredBox>(key('reader-night-overlay')).color,
        Colors.orange.withValues(alpha: 0.4),
      );
      await toolbar();
      await tap(key('reader-page-margin-button'));
      final controls = key('reader-page-margin-controls');
      await tap(find.descendant(of: controls, matching: find.text('19.3%')));
      await tester.enterText(find.byType(TextFormField), '20');
      await tap(find.text('Confirm'));
      expect(appdata.settings['readerPageMarginEnabled'], true);
      expect(appdata.settings['readerPageMarginPercent'], 20);
      expect(reader().currentSourcePage, 2);
      expect(controller.scale, closeTo(zoom, .02));
      await doubleTapAt(right.center);
      expect(controller.scale, closeTo(initial, .02));
      expect(tester.getSize(image(2)).height, closeTo(right.height * .6, 1));
      await tap(key('reader-page-margin-button'));

      Future<void> goToImage(int page) async {
        reader().toPage(reader().imageLayout.pageForImage(page));
        await until(
          'image $page',
          () =>
              image(page).evaluate().isNotEmpty &&
              range().$1 < page &&
              range().$2 >= page,
        );
      }

      appdata.settings['flashWhiteScreenOnPageTurn'] = true;
      reader().toPage(reader().imageLayout.pageForImage(3));
      await tester.pump();
      expect(key('reader-page-flash'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 120));
      expect(key('reader-page-flash'), findsNothing);
      appdata.settings['flashWhiteScreenOnPageTurn'] = false;
      await goToImage(3);
      await until('wide image alone', () => range() == (2, 3));
      await toolbar();
      await chooseLayout('P3 · Treat image as one page');
      await until(
        'wide image paired as a regular page',
        () => range() == (2, 4),
      );
      await chooseLayout('P4 · Show image across both pages');
      await goToImage(4);
      expect(range(), (3, 4));
      await chooseLayout('Reset spread layout');
      await goToImage(3);
      await chooseLayout('Reset spread layout');
      await goToImage(3);
      await until('automatic wide image restored', () => range() == (2, 3));
      await goToImage(8);
      expect(range(), (7, 8));
      expect(key('reader-spread-blank'), findsWidgets);
      await goToImage(4);
      await toolbar();
      await tap(key('reader-next-image'));
      expect(range(), (4, 6));
      await tap(key('reader-previous-image'));
      expect(range(), (3, 5));
      await tap(key('reader-next-image'));
      await chooseLayout('Keep these pages as a spread');
      expect(reader().joinedSpreadPairs, contains(4));
      await appdata.flushSaves();
      final saved = jsonDecode(
        await settings.loadAppData(directory: root.path),
      );
      expect(
        saved['settings']['readerSpreadOverrides'][jsonEncode([
          'local',
          book,
          'a',
        ])]['4'],
        'pair',
      );

      reader().toChapter(2);
      await until(
        'second chapter',
        () =>
            reader().eid == 'b' &&
            !reader().isLoading &&
            image(1).evaluate().isNotEmpty,
      );
      expect(reader().joinedSpreadPairs, isEmpty);
      reader().toChapter(1);
      await until(
        'restored source image in first chapter',
        () => reader().eid == 'a' && !reader().isLoading && range() == (4, 6),
      );
      expect(reader().currentSourcePage, 5);
      final gallery = find.byType(PhotoViewGallery);
      final landscapeWidth = tester.getSize(gallery).width;
      await resize(const Size(430, 820));
      final portraitWidth = tester.getSize(gallery).width;
      expect(portraitWidth, lessThan(landscapeWidth));
      expect(portraitWidth, tester.getSize(find.byKey(viewportKey)).width);
      expect(reader().currentSourcePage, 5);
      expect(range(), (4, 6));
      await show(const SizedBox());
      await tester.pumpAndSettle();
      await until(
        'persisted source image',
        () => HistoryManager().find(book, ComicType.local)?.page == 5,
      );
      appdata.settings['readerMode'] = 'galleryRightToLeft';
      await appdata.saveData(false);
      await show(const ReaderWithLoading(id: book, sourceKey: 'local'));
      await until(
        'reopened right-to-left spread',
        () => image(5).evaluate().isNotEmpty && image(6).evaluate().isNotEmpty,
      );
      expect(
        tester.getRect(image(5)).left,
        closeTo(tester.getRect(image(6)).right, 1),
      );
      expect(reader().joinedSpreadPairs, contains(4));
      await toolbar();
      await chooseLayout('Reset spread layout');
      expect(reader().joinedSpreadPairs, isEmpty);
      appdata.settings['readerTwoPageSpread'] = false;
      appdata.settings['readerScreenPicNumberForPortrait'] = 3;
      appdata.settings['readerScreenPicNumberForLandscape'] = 1;
      appdata.settings['showSingleImageOnFirstPage'] = true;
      reader().update();
      await tester.pumpAndSettle();
      expect(menu, findsNothing);
      expect(range(), (4, 7));
      expect(reader().currentSourcePage, 5);
      await resize(const Size(1000, 680));
      expect(range(), (4, 5));
      expect(reader().currentSourcePage, 5);
      final single = currentController();
      await until(
        'single image scale',
        () => single.getInitialScale?.call() != null,
      );
      final resting = single.scale!;
      await doubleTapAt(tester.getCenter(find.byType(PhotoViewGallery)));
      final zoomed = single.scale!;
      expect(zoomed, greaterThan(resting));
      appdata.settings['readerPageMarginPercent'] = 30.0;
      reader().update();
      await tester.pumpAndSettle();
      expect(single.scale, closeTo(zoomed * .4 / .6, .02));
      expect(reader().currentSourcePage, 5);
      await resize(const Size(430, 820));
      reader().toPage(1);
      await until('single cover', () => range() == (0, 1));
      await show(const SizedBox());
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'page links survive a covered detail, clamp the image, and open once',
    (tester) async {
      final bytes = await File(
        '${LocalManager().path}/book/a/1.png',
      ).readAsBytes();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        request.response.headers.contentType = ContentType('image', 'png');
        request.response.add(bytes);
        await request.response.close();
      });
      addTearDown(() => server.close(force: true));
      JsEngine().runCode(
        "globalThis.imageUrl='http://127.0.0.1:${server.port}/page'",
      );
      appdata.settings['readerMode'] = 'galleryLeftToRight';
      appdata.settings['readerTwoPageSpread'] = true;
      final messenger = tester.binding.defaultBinaryMessenger;
      for (final name in ['flutter_memory_info', 'window_manager']) {
        final channel = MethodChannel(name);
        messenger.setMockMethodCallHandler(
          channel,
          (call) async => call.method == 'isMaximized' ? false : null,
        );
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      }
      final rootNav = App.rootNavigatorKey;
      final nested = GlobalKey<NavigatorState>();
      final readers = find.byType(Reader);
      Future<void> until(String label, bool Function() ready) async {
        for (var i = 0; i < 150; i++) {
          await tester.pump(const Duration(milliseconds: 20));
          if (ready()) return;
        }
        fail('Timed out waiting for $label');
      }

      void push(GlobalKey<NavigatorState> navigator, Widget child) {
        unawaited(
          navigator.currentState!.push(
            MaterialPageRoute<void>(builder: (_) => child),
          ),
        );
      }

      Future<dynamic> waitForReader(String id) async {
        await until(
          id,
          () =>
              readers.evaluate().length == 1 &&
              tester.widget<Reader>(readers).cid == id &&
              (tester.state(readers) as dynamic).images?.length == 6,
        );
        await tester.pumpAndSettle();
        return tester.state(readers);
      }

      Future<void> pendingDetails(String id) async {
        JsEngine().runCode('globalThis.releaseLoad=null');
        push(
          nested,
          ComicPage(id: id, sourceKey: 'gallery', initialReaderPage: 999),
        );
        await until(
          'pending $id',
          () =>
              JsEngine().runCode('typeof globalThis.releaseLoad') == 'function',
        );
      }

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: rootNav,
          localizationsDelegates: const [PrismLocalizations.delegate],
          builder: (_, child) => Material(child: WindowFrame(child!)),
          home: Builder(
            builder: (context) => NavigatorHostVisibility(
              isCurrent: ModalRoute.isCurrentOf(context) ?? true,
              child: Navigator(
                key: nested,
                onGenerateRoute: (_) =>
                    MaterialPageRoute<void>(builder: (_) => const Scaffold()),
              ),
            ),
          ),
        ),
      );
      try {
        final info = await ComicSource.find('gallery')!.loadComicInfo!(
          'previous',
        );
        final saved = History.fromModel(
          model: info.data,
          group: 2,
          ep: 1,
          page: 1,
        )..id = 'slow-open';
        App.history.addHistory(saved);
        await pendingDetails('slow-open');
        unawaited(
          rootNav.currentState!.push(
            PageRouteBuilder<void>(
              opaque: false,
              pageBuilder: (_, _, _) => const Center(child: Text('Covered')),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 350));
        JsEngine().runCode('globalThis.releaseLoad()');
        await until(
          'loaded hidden detail',
          () =>
              find.text('slow-open', skipOffstage: false).evaluate().isNotEmpty,
        );
        expect(find.byType(Reader, skipOffstage: false), findsNothing);
        rootNav.currentState!.pop();
        final original = await waitForReader('slow-open');
        expect(original.chapter, 1);
        expect(original.history.group, 1);
        expect(original.currentSourcePage, 6);
        expect(original.twoPageSpread, true);
        JsEngine().runCode('globalThis.fast=true');
        push(
          rootNav,
          const ComicPage(
            id: 'slow-open',
            sourceKey: 'gallery',
            initialReaderPage: 3,
          ),
        );
        await until(
          'second detail',
          () => find.byType(Reader, skipOffstage: false).evaluate().length == 2,
        );
        final second = await waitForReader('slow-open');
        expect(second.currentSourcePage, 3);
        expect(original.isCurrentReader, false);
        expect(second.toChapter(2), true);
        await until('second group recorded', () => second.history.group == 2);
        expect(second.history.readEpisode, containsAll(['1-1', '2-1']));
        rootNav.currentState!.pop();
        await tester.pumpAndSettle();
        expect(readers, findsNothing);
        History? stored() =>
            App.history.find('slow-open', ComicType.fromKey('gallery'));
        rootNav.currentState!.pop();
        await tester.pumpAndSettle();
        expect(tester.state(readers), same(original));
        expect(original.isCurrentReader, true);
        expect(original.currentSourcePage, 6);
        await until(
          'lower reader resumed',
          () => original.history.readEpisode.contains('2-1'),
        );
        expect(original.history.readEpisode, containsAll(['1-1', '2-1']));
        rootNav.currentState!.pop();
        await tester.pumpAndSettle();
        expect(readers, findsNothing);
        await until('original page saved', () => stored()?.page == 6);
        expect(stored()?.readEpisode, containsAll(['1-1', '2-1']));

        JsEngine().runCode('globalThis.fast=false');
        await pendingDetails('slow-cancel');
        nested.currentState!.pop();
        await tester.pumpAndSettle();
        JsEngine().runCode('globalThis.releaseLoad()');
        await tester.pump(const Duration(milliseconds: 250));
        expect(find.byType(Reader, skipOffstage: false), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox());
      }
    },
  );
}
