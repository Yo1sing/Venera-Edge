import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:venera_edge/components/components.dart' show OverlayWidget;
import 'package:venera_edge/foundation/app.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/foundation/js_engine.dart';
import 'package:venera_edge/pages/comic_source_page.dart';
import 'package:venera_edge/src/rust/frb_generated.dart';
import 'package:venera_edge/utils/prism_localizations.dart';
import 'package:venera_edge/utils/translations.dart';

void main() {
  final library = Platform.environment['VENERA_BACKEND_LIBRARY'];
  if (library == null) {
    test('source check dialog', () {}, skip: 'Set VENERA_BACKEND_LIBRARY');
    return;
  }
  LiveTestWidgetsFlutterBinding.ensureInitialized().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
  late Directory temp;
  late HttpServer server;
  final slowRequest = Completer<void>();
  final releaseResponse = Completer<void>();
  final requests = <String>[];
  setUpAll(() async {
    await RustLib.init(externalLibrary: ExternalLibrary.open(library));
    temp = await Directory.systemTemp.createTemp('edge-source-check-ui-');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final base = 'http://127.0.0.1:${server.port}';
    final png = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==',
    );
    server.listen((request) async {
      final path = request.uri.path;
      requests.add(path);
      if (path == '/slow') {
        if (!slowRequest.isCompleted) slowRequest.complete();
        await releaseResponse.future;
      }
      if (path == '/broken') {
        request.response.statusCode = HttpStatus.notFound;
      } else {
        request.response.headers.contentType = ContentType('image', 'png');
        request.response.add(png);
      }
      await request.response.close();
    });
    App.dataPath = App.cachePath = temp.path;
    final sources = await Directory('${temp.path}/comic_source').create();
    await File('${sources.path}/probe.js').writeAsString('''
      class Fixture extends ComicSource {
        key='probe'; name='Probe fixture'; version='1.0';
        comic={
          loadInfo:id=>({title:'Book '+id,cover:'',tags:{},chapters:{a:'Chapter'}}),
          loadEp:(id,ep)=>({images:['$base/'+id]})
        };
      }
    ''');
    await appdata.init();
    appdata.settings['language'] = 'en-US';
    appdata.settings['proxy'] = 'direct';
    await appdata.saveData(false);
    await AppTranslation.init();
    await JsEngine().init();
    await ComicSourceManager().init();
  });
  tearDownAll(() async {
    if (!releaseResponse.isCompleted) releaseResponse.complete();
    await appdata.flushSaves();
    JsEngine().dispose();
    RustLib.dispose();
    await server.close(force: true);
    await temp.delete(recursive: true);
  });

  testWidgets(
    'source dialog checks a manual ID, cancels in-flight work, and previews the checked image',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(880, 900);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.rootNavigatorKey,
          localizationsDelegates: const [PrismLocalizations.delegate],
          builder: (_, child) => OverlayWidget(child!),
          home: const ComicSourcePage(),
        ),
      );
      await tester.pumpAndSettle();
      final tile = find.widgetWithText(ListTile, 'Check readability');
      final dialog = find.byType(AlertDialog);
      Finder label(String value) =>
          find.descendant(of: dialog, matching: find.text(value));
      Future<void> waitFor(Finder target) async {
        for (var i = 0; i < 100 && target.evaluate().isEmpty; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(target, findsOneWidget);
      }

      await tester.tap(tile);
      await tester.pumpAndSettle();
      await tester.tap(label('Check'));
      await waitFor(label('Check failed at Comic list'));
      await tester.enterText(find.byType(TextField), 'slow');
      await tester.tap(label('Check again'));
      await slowRequest.future.timeout(const Duration(seconds: 8));
      await waitFor(label('Continue in background'));
      await tester.tap(label('Continue in background'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(dialog, findsNothing);
      await tester.tap(tile);
      await waitFor(label('Cancel'));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(label('Cancel'));
      await waitFor(label('Cancelled'));
      releaseResponse.complete();
      await tester.pump(const Duration(milliseconds: 200));
      expect(label('Cancelled'), findsOneWidget);

      await tester.enterText(find.byType(TextField), 'broken');
      await tester.tap(label('Check again'));
      await waitFor(label('Check failed at Comic image'));
      expect(label('Book broken'), findsOneWidget);
      expect(
        find.descendant(of: dialog, matching: find.byType(SelectableText)),
        findsOneWidget,
      );
      await tester.enterText(find.byType(TextField), 'ok');
      await tester.tap(label('Check again'));
      await waitFor(label('Readable'));
      expect(label('Book ok'), findsOneWidget);
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is Image &&
              w.semanticLabel == 'Sample image' &&
              w.image is MemoryImage,
        ),
        findsOneWidget,
      );
      expect(requests.where((path) => path == '/ok'), hasLength(1));
      await tester.tap(label('Close'));
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: tile, matching: find.text('Readable')),
        findsOneWidget,
      );
    },
  );
}
