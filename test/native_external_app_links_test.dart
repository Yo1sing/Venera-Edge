import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:venera_edge/components/components.dart'
    show SideBarRoute, showSideBar;
import 'package:venera_edge/components/rich_comment_content.dart';
import 'package:venera_edge/foundation/app.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/foundation/follow_updates.dart';
import 'package:venera_edge/foundation/home_layout.dart';
import 'package:venera_edge/foundation/js_engine.dart';
import 'package:venera_edge/foundation/read_later.dart';
import 'package:venera_edge/foundation/reading_statistics.dart';
import 'package:venera_edge/main.dart' show MyApp;
import 'package:venera_edge/pages/auth_page.dart';
import 'package:venera_edge/pages/comic_details_page/comic_page.dart';
import 'package:venera_edge/pages/main_page.dart';
import 'package:venera_edge/pages/reader/reader.dart';
import 'package:venera_edge/src/rust/frb_generated.dart';
import 'package:venera_edge/utils/app_links.dart';
import 'package:venera_edge/utils/translations.dart';

void main() {
  final library = Platform.environment['VENERA_BACKEND_LIBRARY'];
  if (library == null) {
    test('external app links', () {}, skip: 'Set VENERA_BACKEND_LIBRARY');
    return;
  }
  LiveTestWidgetsFlutterBinding.ensureInitialized().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
  late Directory root;
  late HttpServer server;
  setUpAll(() async {
    await RustLib.init(externalLibrary: ExternalLibrary.open(library));
    root = await Directory.systemTemp.createTemp('venera-external-link-');
    App.dataPath = App.cachePath = root.path;
    await appdata.init();
    appdata.settings['language'] = 'en-US';
    appdata.settings['proxy'] = 'direct';
    appdata.settings['authorizationRequired'] = true;
    appdata.settings['checkUpdateOnStart'] = false;
    appdata.setImplicitData('sourceUpdateResult', {
      'time': DateTime.now().millisecondsSinceEpoch,
    });
    appdata.settings['recordReadingStatistics'] = false;
    appdata.settings['enableClockAndBatteryInfoInReader'] = false;
    appdata.settings['readerMode'] = 'galleryLeftToRight';
    appdata.settings['readerScreenPicNumberForLandscape'] = 1;
    appdata.settings['homeLayout'] = {
      'hidden': HomeLayout.titles.keys.toList(),
    };
    await AppTranslation.init();
    await JsEngine().init();
    await App.history.init();
    await App.favorites.init();
    await ReadLaterManager().init();
    await ReadingStatisticsManager().init();
    final bytes = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==',
    );
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      request.response.headers.contentType = ContentType('image', 'png');
      request.response.add(bytes);
      await request.response.close();
    });
    final image = 'http://127.0.0.1:${server.port}/page';
    final directory = await Directory('${root.path}/comic_source').create();
    await File('${directory.path}/gallery.js').writeAsString('''
      class Gallery extends ComicSource {
        name='Gallery'; key='gallery'; version='1.0.0';
        comic={
          link:{domains:['nhentai.net','shelves.example'],linkToId: url=>{
            (globalThis.linkCalls ??= []).push(url);
            const path=url.split('?')[0];
            if(path==='https://nhentai.net/g/123/') return '123';
            if(path==='https://shelves.example/books/series/77') return 'series/77';
            return null;
          }},
          loadInfo: id=>({title:'Book '+id,cover:${jsonEncode(image)},tags:{}}),
          loadEp: ()=>({images:Array.from({length:6},(_,i)=>'$image?i='+i)})
        };
      }
    ''');
    await ComicSourceManager().init();
    await App.local.init();
  });
  tearDownAll(() async {
    await FollowUpdatesBackend.close();
    await appdata.flushSaves();
    ReadingStatisticsManager().close();
    ReadLaterManager().close();
    App.favorites.close();
    App.local.dispose();
    App.history.close();
    JsEngine().dispose();
    await server.close(force: true);
    RustLib.dispose();
    for (var attempt = 0; ; attempt++) {
      try {
        await root.delete(recursive: true);
        break;
      } on FileSystemException catch (error) {
        if (!Platform.isWindows ||
            error.osError?.errorCode != 32 ||
            attempt >= 20) {
          rethrow;
        }
        // The native image worker can briefly retain the final cache file.
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  });

  testWidgets(
    'cold intent waits for unlock and sources, then links open above the reader',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(900, 640);
      addTearDown(tester.view.reset);
      final messenger = tester.binding.defaultBinaryMessenger;
      for (final name in ['window_manager', 'flutter_memory_info']) {
        messenger.setMockMethodCallHandler(
          MethodChannel(name),
          (call) async => call.method == 'isMaximized' ? false : null,
        );
      }
      final authentication = Completer<bool>();
      messenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/local_auth'),
        (call) async => switch (call.method) {
          'getAvailableBiometrics' => ['fingerprint'],
          'isDeviceSupported' => true,
          'authenticate' => authentication.future,
          _ => null,
        },
      );
      const gallery = 'https://nhentai.net/g/123/4/?from=share';
      const ordinary = 'https://shelves.example/books/series/77';
      const commentUrl = '$ordinary?from=comment';
      const channel = EventChannel('com.llfbandit.app_links/events');
      late MockStreamHandlerEventSink intents;
      var listens = 0;
      messenger.setMockStreamHandler(
        channel,
        MockStreamHandler.inline(
          onListen: (_, events) {
            listens++;
            intents = events;
            events.success(gallery);
          },
        ),
      );
      final ready = Completer<void>();
      handleLinks(ready.future);
      handleLinks(ready.future);
      final originalErrorBuilder = ErrorWidget.builder;
      final reader = find.byType(Reader);
      final details = find.byType(ComicPage);
      Future<void> until(String label, bool Function() condition) async {
        for (var i = 0; i < 200; i++) {
          await tester.pump(const Duration(milliseconds: 25));
          if (condition()) return;
        }
        fail('Timed out waiting for $label');
      }

      Future<void> finishTransition() async {
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pump();
      }

      try {
        await tester.pumpWidget(const MyApp());
        await until(
          'locked login screen',
          () => find.byType(AuthPage).evaluate().isNotEmpty,
        );
        expect(listens, 1);
        intents.success(gallery);
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(ComicPage, skipOffstage: false), findsNothing);
        authentication.complete(true);
        await until(
          'mounted home navigator',
          () => App.mainNavigatorKey?.currentState != null,
        );
        expect(find.byType(MainPage), findsOneWidget);
        expect(find.byType(ComicPage, skipOffstage: false), findsNothing);

        ready.complete();
        await until(
          'six-page gallery reader',
          () =>
              reader.evaluate().length == 1 &&
              (tester.state(reader) as dynamic).maxPage == 6,
        );
        final galleryReader = tester.state(reader) as dynamic;
        expect(galleryReader.page, 4);
        expect(tester.widget<Reader>(reader).cid, '123');
        expect(find.byType(ComicPage, skipOffstage: false), findsOneWidget);
        expect(JsEngine().runCode('globalThis.linkCalls'), [
          'https://nhentai.net/g/123/?from=share',
        ]);
        await finishTransition();

        // A new intent while reading must be on the root stack above this
        // reader, and the numeric tail on an ordinary source is part of its ID.
        intents.success(ordinary);
        await until(
          'visible second comic',
          () =>
              details.evaluate().length == 1 &&
              tester.widget<ComicPage>(details).id == 'series/77',
        );
        await finishTransition();
        expect(reader, findsNothing);
        expect(find.byType(Reader, skipOffstage: false), findsOneWidget);
        expect(tester.widget<ComicPage>(details).initialReaderPage, isNull);
        expect(tester.widget<ComicPage>(details).sourceKey, 'gallery');
        expect(JsEngine().runCode('globalThis.linkCalls'), [
          'https://nhentai.net/g/123/?from=share',
          ordinary,
        ]);
        await tester.binding.handlePopRoute();
        await finishTransition();
        expect(tester.state(reader), same(galleryReader));
        expect(galleryReader.page, 4);

        unawaited(
          showSideBar(
            App.rootContext,
            const Center(
              child: RichCommentContent(
                text: '<a href="$commentUrl">Read linked book</a>',
              ),
            ),
          ),
        );
        await finishTransition();
        final comment = find.byType(RichCommentContent);
        final panel = ModalRoute.of(tester.element(comment))!;
        expect(panel, isA<SideBarRoute>());
        final label = tester
            .state<EditableTextState>(find.text('Read linked book'))
            .renderEditable;
        final hit = label.getLocalRectForCaret(const TextPosition(offset: 4));
        await tester.tapAt(label.localToGlobal(hit.center));
        await tester.pump();
        expect(JsEngine().runCode('globalThis.linkCalls'), [
          'https://nhentai.net/g/123/?from=share',
          ordinary,
          commentUrl,
        ]);
        await until(
          'comment link destination',
          () =>
              details.evaluate().length == 1 &&
              tester.widget<ComicPage>(details).id == 'series/77',
        );
        await finishTransition();
        expect(panel.isActive, isFalse);
        expect(
          find.byType(RichCommentContent, skipOffstage: false),
          findsNothing,
        );
        expect(find.byType(Reader, skipOffstage: false), findsOneWidget);
        await tester.binding.handlePopRoute();
        await finishTransition();
        expect(tester.state(reader), same(galleryReader));
        expect(galleryReader.page, 4);
        await until(
          'image decoding to finish',
          () => PaintingBinding.instance.imageCache.pendingImageCount == 0,
        );
      } finally {
        await tester.pumpWidget(const SizedBox());
        PaintingBinding.instance.imageCache.clear();
        PaintingBinding.instance.imageCache.clearLiveImages();
        ErrorWidget.builder = originalErrorBuilder;
      }
    },
  );
}
