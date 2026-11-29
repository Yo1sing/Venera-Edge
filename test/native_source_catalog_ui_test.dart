import 'dart:convert';
import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:venera_edge/components/components.dart';
import 'package:venera_edge/foundation/app.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/foundation/comic_source/source_library.dart';
import 'package:venera_edge/foundation/js_engine.dart';
import 'package:venera_edge/pages/comic_source_page.dart';
import 'package:venera_edge/src/rust/frb_generated.dart';
import 'package:venera_edge/utils/prism_localizations.dart';
import 'package:venera_edge/utils/translations.dart';

void main() {
  final dll = Platform.environment['VENERA_BACKEND_LIBRARY'];
  if (dll == null) {
    test(
      'source catalog management',
      () {},
      skip: 'Set VENERA_BACKEND_LIBRARY',
    );
    return;
  }
  LiveTestWidgetsFlutterBinding.ensureInitialized().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
  late Directory temp;
  late HttpServer server;
  late String base;
  var failSwitch = true;
  var scriptRequests = 0;
  String script(String key, String name) =>
      "class Fixture extends ComicSource { key='$key';name='$name';version='1.0.0'; }";

  setUpAll(() async {
    await RustLib.init(externalLibrary: ExternalLibrary.open(dll));
    temp = await Directory.systemTemp.createTemp('edge-catalog-ui-');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = 'http://127.0.0.1:${server.port}';
    server.listen((request) async {
      if (request.uri.path.endsWith('.json')) {
        final mirror = request.uri.path.startsWith('/mirror');
        request.response.write(
          jsonEncode([
            {
              'key': 'alpha',
              'name': mirror ? 'Mirror edition' : 'Primary edition',
              'version': '1.0.0',
              'fileName': 'alpha.js',
            },
            if (mirror)
              {
                'key': 'alpha',
                'name': 'Alternative script',
                'version': '1.0.0',
                'fileName': 'alternative.js',
              },
          ]),
        );
      } else {
        scriptRequests++;
        request.response.write(
          script(
            failSwitch ? 'wrong' : 'alpha',
            request.uri.path.endsWith('/alternative.js')
                ? 'Alternative script'
                : 'Mirror edition',
          ),
        );
      }
      await request.response.close();
    });
    App.dataPath = App.cachePath = temp.path;
    await File('${temp.path}/appdata.json').writeAsString(
      jsonEncode({
        'settings': {
          'proxy': 'direct',
          'language': 'en-US',
          'comicSourceListUrls': [
            '$base/primary/index.json',
            '$base/mirror/index.json',
          ],
        },
      }),
    );
    final sources = await Directory('${temp.path}/comic_source').create();
    await File(
      '${sources.path}/alpha.js',
    ).writeAsString(script('alpha', 'Alpha'));
    await File('${sources.path}/beta.js').writeAsString(script('beta', 'Beta'));
    await appdata.init();
    await AppTranslation.init();
    await JsEngine().init();
    await ComicSourceManager().init();
  });

  tearDownAll(() async {
    await appdata.flushSaves();
    JsEngine().dispose();
    RustLib.dispose();
    await server.close(force: true);
    await temp.delete(recursive: true);
  });

  Future<void> open(WidgetTester tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 900);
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
  }

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.tap(target);
    await tester.pumpAndSettle();
    await appdata.flushSaves();
    await tester.pumpAndSettle();
  }

  Future<void> moveDown(WidgetTester tester, Finder row, Finder next) async {
    final handle = find.descendant(
      of: row,
      matching: find.byType(ReorderableDragStartListener),
    );
    expect(tester.widget<ReorderableDragStartListener>(handle).enabled, isTrue);
    final start = tester.getCenter(handle);
    final drop = Offset(start.dx, tester.getBottomLeft(next).dy + 12);
    final gesture = await tester.startGesture(start);
    for (var step = 1; step <= 8; step++) {
      await gesture.moveTo(Offset.lerp(start, drop, step / 8)!);
      await tester.pump(const Duration(milliseconds: 30));
    }
    await tester.pumpAndSettle();
    await gesture.up();
    await tester.pumpAndSettle();
    await appdata.flushSaves();
  }

  testWidgets(
    'rename, disable and reorder catalogs; reorder installed sources independently',
    (tester) async {
      await open(tester);
      final catalogs = ComicSourceLibraryManager.all();
      final first = catalogs.first;
      final second = catalogs.last;
      await tap(tester, find.byTooltip('Manage subscription URLs'));
      await tap(tester, find.byTooltip('Add subscription URL'));
      await tester.enterText(
        find.widgetWithText(TextField, 'Name'),
        'Temporary',
      );
      await tester.enterText(
        find.widgetWithText(TextField, 'URL of index.json'),
        '$base/new/index.json',
      );
      await tap(tester, find.text('Add'));
      final temporary = ComicSourceLibraryManager.all().singleWhere(
        (lib) => lib.name == 'Temporary',
      );
      final menu = find.descendant(
        of: find.byKey(ValueKey(temporary.id)),
        matching: find.byType(PopupMenuButton<String>),
      );
      await tap(tester, menu);
      await tap(tester, find.text('Remove'));
      expect(ComicSourceLibraryManager.find(temporary.id), isNull);
      await tap(tester, find.text(first.url));
      await tester.enterText(find.widgetWithText(TextField, 'Name'), 'Renamed');
      await tap(tester, find.text('Save'));
      final row = find.byKey(ValueKey(first.id));
      expect(
        find.descendant(of: row, matching: find.text('Renamed')),
        findsOneWidget,
      );
      final toggle = find.descendant(
        of: row,
        matching: find.byTooltip('Enable library'),
      );
      await tap(tester, toggle);
      expect(ComicSourceLibraryManager.find(first.id)!.enabled, isFalse);
      await tap(tester, toggle);
      expect(ComicSourceLibraryManager.find(first.id)!.enabled, isTrue);
      await moveDown(tester, row, find.byKey(ValueKey(second.id)));
      expect(ComicSourceLibraryManager.all().map((lib) => lib.id), [
        second.id,
        first.id,
      ]);
      App.rootPop();
      await tester.pumpAndSettle();
      await tap(tester, find.byTooltip('Reorder comic sources'));
      await tap(tester, find.text('Sort by name'));
      Finder orderRow(String key) => find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byKey(ValueKey(key)),
      );
      await moveDown(tester, orderRow('alpha'), orderRow('beta'));
      await tap(tester, find.text('Save'));
      expect(ComicSource.all().map((s) => s.key), ['beta', 'alpha']);
      await tap(tester, find.byTooltip('Reorder comic sources'));
      await tap(tester, find.text('Sort by name'));
      await tap(tester, find.text('Save'));
      expect(ComicSource.all().map((s) => s.key), ['alpha', 'beta']);
    },
  );

  testWidgets(
    'installed source binds without replacement and only switches after a valid replacement',
    (tester) async {
      await open(tester);
      final first = ComicSourceLibraryManager.all().singleWhere(
        (l) => l.url.contains('/primary/'),
      );
      final mirror = ComicSourceLibraryManager.all().singleWhere(
        (l) => l.url.contains('/mirror/'),
      );
      final sourceRow = find.widgetWithText(ListTile, 'Alpha');
      await tap(
        tester,
        find.descendant(of: sourceRow, matching: find.text('Bind source')),
      );
      final primaryEntry = find.widgetWithText(ListTile, 'Primary edition');
      await tap(
        tester,
        find.descendant(of: primaryEntry, matching: find.text('Bind source')),
      );
      await tap(tester, find.text('Confirm'));
      expect(ComicSourceLibraryManager.originFor('alpha')?.id, first.id);
      expect(scriptRequests, 0);
      final mirrorEntry = find.widgetWithText(ListTile, 'Mirror edition');
      final switchAction = find.descendant(
        of: mirrorEntry,
        matching: find.text('Switch provider'),
      );
      await tap(tester, switchAction);
      await tap(tester, find.text('Confirm'));
      expect(ComicSourceLibraryManager.originFor('alpha')?.id, first.id);
      expect(ComicSource.find('alpha')!.name, 'Alpha');
      failSwitch = false;
      await tap(tester, switchAction);
      await tap(tester, find.text('Confirm'));
      expect(ComicSourceLibraryManager.originFor('alpha')?.id, mirror.id);
      expect(ComicSource.find('alpha')!.name, 'Mirror edition');
      expect(find.text('Bound provider'), findsOneWidget);
      final alternative = find.widgetWithText(ListTile, 'Alternative script');
      await tap(
        tester,
        find.descendant(
          of: alternative,
          matching: find.text('Switch provider'),
        ),
      );
      await tap(tester, find.text('Confirm'));
      expect(ComicSource.find('alpha')!.name, 'Alternative script');
      expect(
        find.descendant(of: alternative, matching: find.text('Bound provider')),
        findsOneWidget,
      );
      expect(
        appdata.settings['comicSourceProvenance']['alpha']['sourceUrl'],
        '$base/mirror/alternative.js',
      );
      await ComicSourceLibraryManager.edit(
        mirror.id,
        url: '$base/mirror-moved/index.json',
      );
      await tester.pumpAndSettle();
      // The new catalog is fetched over HTTP after the settings edit completes.
      final relocatedBinding = find.descendant(
        of: alternative,
        matching: find.text('Bound provider'),
      );
      for (var i = 0; i < 100 && relocatedBinding.evaluate().isEmpty; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(relocatedBinding, findsOneWidget);
    },
  );
}
