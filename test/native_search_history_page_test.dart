import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:venera_edge/components/components.dart' show OverlayWidget;
import 'package:venera_edge/foundation/app.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/foundation/js_engine.dart';
import 'package:venera_edge/foundation/search_history.dart';
import 'package:venera_edge/pages/aggregated_search_page.dart';
import 'package:venera_edge/pages/search_page.dart';
import 'package:venera_edge/pages/search_result_page.dart';
import 'package:venera_edge/src/rust/frb_generated.dart';
import 'package:venera_edge/utils/prism_localizations.dart';
import 'package:venera_edge/utils/search_options.dart';
import 'package:venera_edge/utils/translations.dart';

void main() {
  final library = Platform.environment['VENERA_BACKEND_LIBRARY'];
  if (library == null) {
    test('search history page', () {}, skip: 'Set VENERA_BACKEND_LIBRARY');
    return;
  }
  LiveTestWidgetsFlutterBinding.ensureInitialized().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
  late Directory temp;

  setUpAll(() async {
    await RustLib.init(externalLibrary: ExternalLibrary.open(library));
    temp = await Directory.systemTemp.createTemp('venera-search-history-page-');
    App.dataPath = App.cachePath = temp.path;
    await appdata.init();
    appdata.settings['language'] = 'en-US';
    appdata.settings['proxy'] = 'direct';
    appdata.settings['comicListDisplayMode'] = 'paging';
    await appdata.saveData(false);
    await AppTranslation.init();
    await JsEngine().init();
    final sources = Directory('${temp.path}/comic_source')
      ..createSync(recursive: true);
    for (final key in ['alpha', 'bravo', 'disabled']) {
      await File('${sources.path}/$key.js').writeAsString('''
class Fixture extends ComicSource {
  name='$key library'; key='$key'; version='1.0.0';
  search = {
    optionList: [{label:'Sort',options:['new-Newest','old-Oldest'],default:'new'}],
    load: (keyword, options, page) => {
      globalThis.lastSearch = ['$key', keyword, options[0], page];
      return {comics: [], maxPage: 5};
    }
  };
}
''');
    }
    await ComicSourceManager().init();
    appdata.settings['searchSources'] = ['alpha', 'bravo'];
    appdata.settings['defaultSearchTarget'] = 'alpha';
    await appdata.saveData(false);
  });

  tearDownAll(() async {
    await appdata.flushSearchProgress();
    await appdata.flushSaves();
    JsEngine().dispose();
    RustLib.dispose();
    await temp.delete(recursive: true);
  });

  Future<void> openSearch(WidgetTester tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(820, 1000);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: App.rootNavigatorKey,
        localizationsDelegates: const [PrismLocalizations.delegate],
        builder: (_, child) => OverlayWidget(child!),
        home: const SearchPage(),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Future<void> back(WidgetTester tester) async {
    App.rootNavigatorKey.currentState!.pop();
    await tester.pumpAndSettle();
  }

  setUp(() {
    appdata.clearSearchHistory();
    appdata.setImplicitData('keywordOnlySearchHistory', false);
  });

  testWidgets(
    'detailed and keyword histories use the saved and current search configurations',
    (tester) async {
      final definitions = ComicSource.find(
        'bravo',
      )!.searchPageData!.searchOptions!;
      final entry = SearchHistoryEntry(
        keyword: 'comet',
        sourceKey: 'bravo',
        sourceName: 'bravo library',
        options: ['old'],
        labels: ['Sort: Oldest'],
        schema: searchOptionsSchema(definitions),
        page: 4,
      );
      appdata.rememberSearch(entry);
      await openSearch(tester);
      expect(find.text('P4'), findsOneWidget);
      await tap(tester, find.text('Sort: Oldest'));
      expect(await JsEngine().runCode('globalThis.lastSearch'), [
        'bravo',
        'comet',
        'old',
        4,
      ]);
      await back(tester);
      await tap(tester, find.byTooltip('Switch to keyword search history'));
      expect(find.text('P4'), findsNothing);
      await tap(tester, find.text('comet'));
      expect(await JsEngine().runCode('globalThis.lastSearch'), [
        'alpha',
        'comet',
        'new',
        1,
      ]);
      await back(tester);
      expect(find.text('comet'), findsOneWidget);
      await tap(tester, find.byTooltip('Switch to detailed search history'));
      expect(find.text('comet'), findsNWidgets(2));
      expect(find.text('P4'), findsOneWidget);

      await tester.longPress(find.text('Sort: Oldest'));
      await tester.pumpAndSettle();
      await tap(tester, find.text('Delete'));
      expect(find.text('comet'), findsOneWidget);
      expect(appdata.searchRecords.single.sourceKey, 'alpha');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'aggregate history previews only enabled sources and opens a separate single-source entry',
    (tester) async {
      // A legacy keyword starts a new search using the current target.
      appdata.addSearchHistory('meteor');
      await openSearch(tester);
      await tap(tester, find.byType(Checkbox));
      await tap(tester, find.text('meteor'));
      expect(find.byType(AggregatedSearchPage), findsOneWidget);
      expect(find.text('disabled library'), findsNothing);
      expect(appdata.searchRecords.single.isAggregate, isTrue);
      await tap(tester, find.text('bravo library'));
      expect(find.byType(SearchResultPage), findsOneWidget);
      expect(await JsEngine().runCode('globalThis.lastSearch'), [
        'bravo',
        'meteor',
        'new',
        1,
      ]);
      await back(tester);
      await back(tester);
      await tap(tester, find.byType(Checkbox));
      final aggregateRow = find
          .ancestor(
            of: find.text('Aggregated Search').last,
            matching: find.byType(InkWell),
          )
          .first;
      await tap(tester, aggregateRow);
      expect(find.byType(AggregatedSearchPage), findsOneWidget);
      expect(appdata.searchRecords.map((entry) => entry.sourceKey), [
        '',
        'bravo',
      ]);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'changed filter schema starts at page one with current defaults',
    (tester) async {
      appdata.rememberSearch(
        SearchHistoryEntry(
          keyword: 'orbit',
          sourceKey: 'bravo',
          options: ['old'],
          schema: '[["Sort","select",["old"]]]',
          page: 3,
        ),
      );
      await openSearch(tester);
      await tap(tester, find.text('orbit'));
      expect(
        find.text(
          'Search options have changed. Using current defaults from page 1.',
        ),
        findsOneWidget,
      );
      expect(await JsEngine().runCode('globalThis.lastSearch'), [
        'bravo',
        'orbit',
        'new',
        1,
      ]);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'unavailable historical source allows cancellation or replacement with current defaults',
    (tester) async {
      appdata.rememberSearch(
        SearchHistoryEntry(
          keyword: 'lost',
          sourceKey: 'removed',
          sourceName: 'Old library',
          options: ['invalid'],
          page: 4,
        ),
      );
      await openSearch(tester);
      await tap(tester, find.text('Old library'));
      expect(find.byType(SimpleDialogOption), findsNWidgets(2));
      await back(tester);
      expect(appdata.searchRecords.single.sourceKey, 'removed');
      await tap(tester, find.text('Old library'));
      await tap(
        tester,
        find.descendant(
          of: find.byType(SimpleDialog),
          matching: find.text('alpha library'),
        ),
      );
      expect(await JsEngine().runCode('globalThis.lastSearch'), [
        'alpha',
        'lost',
        'new',
        1,
      ]);
      await back(tester);
      expect(find.text('Old library'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
