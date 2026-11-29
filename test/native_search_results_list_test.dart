import 'dart:async';
import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:venera_edge/components/search_results_list.dart';
import 'package:venera_edge/foundation/app.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/foundation/comic_type.dart';
import 'package:venera_edge/foundation/local.dart';
import 'package:venera_edge/foundation/res.dart';
import 'package:venera_edge/src/rust/frb_generated.dart';
import 'package:venera_edge/utils/prism_localizations.dart';
import 'package:venera_edge/utils/translations.dart';

void main() {
  final library = Platform.environment['VENERA_BACKEND_LIBRARY'];
  if (library == null) {
    test(
      'search result restoration',
      () {},
      skip: 'Set VENERA_BACKEND_LIBRARY',
    );
    return;
  }
  LiveTestWidgetsFlutterBinding.ensureInitialized().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
  late Directory root;
  setUpAll(() async {
    await RustLib.init(externalLibrary: ExternalLibrary.open(library));
    root = await Directory.systemTemp.createTemp('venera-search-results-');
    App.dataPath = App.cachePath = root.path;
    await appdata.init();
    appdata.settings['language'] = 'en-US';
    appdata.settings['showFavoriteStatusOnTile'] = false;
    appdata.settings['showHistoryStatusOnTile'] = false;
    await AppTranslation.init();
  });
  tearDownAll(() async {
    await appdata.flushSaves();
    RustLib.dispose();
    await root.delete(recursive: true);
  });
  setUp(() => appdata.settings['comicListDisplayMode'] = 'paging');
  Widget host(SearchResultsList list) => MaterialApp(
    localizationsDelegates: const [PrismLocalizations.delegate],
    home: Scaffold(body: list),
  );
  testWidgets(
    'numbered restore requests P4 directly and records going back to P2',
    (tester) async {
      final requests = <int>[];
      final visible = <int>[];
      await tester.pumpWidget(
        host(
          SearchResultsList(
            header: const SizedBox(),
            initialPage: 4,
            onVisiblePage: visible.add,
            loadPage: (page) async {
              requests.add(page);
              return const Res(<Comic>[], subData: 8);
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(requests, [4]);
      expect(visible, [4]);
      await tester.tap(find.text('Back'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Back'));
      await tester.pumpAndSettle();
      expect(requests, [4, 3, 2]);
      expect(visible.last, 2);
    },
  );
  testWidgets('cursor restoration replays tokens, stops at source end', (
    tester,
  ) async {
    final requests = <String?>[];
    final visible = <int>[];
    await tester.pumpWidget(
      host(
        SearchResultsList(
          header: const SizedBox(),
          initialPage: 4,
          onVisiblePage: visible.add,
          loadNext: (cursor) async {
            requests.add(cursor);
            return Res(<Comic>[], subData: cursor == null ? 'second' : null);
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(requests, [null, 'second']);
    expect(visible, [2]);
    expect(
      find.text(
        'The saved page is no longer available. Showing the last page.',
      ),
      findsOneWidget,
    );
  });
  testWidgets('numbered restore falls back when the saved page disappeared', (
    tester,
  ) async {
    final requests = <int>[];
    final visible = <int>[];
    await tester.pumpWidget(
      host(
        SearchResultsList(
          header: const SizedBox(),
          initialPage: 9,
          onVisiblePage: visible.add,
          loadPage: (page) async {
            requests.add(page);
            return const Res(<Comic>[], subData: 3);
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(requests, [9, 3]);
    expect(visible, [3]);
    expect(find.text('P3 / 3'), findsOneWidget);
  });
  testWidgets('cursor replay retries failed token without advancing history', (
    tester,
  ) async {
    final requests = <String?>[];
    final visible = <int>[];
    var fail = true;
    await tester.pumpWidget(
      host(
        SearchResultsList(
          header: const SizedBox(),
          initialPage: 3,
          onVisiblePage: visible.add,
          loadNext: (cursor) async {
            requests.add(cursor);
            if (cursor == 'second' && fail) return const Res.error('offline');
            return Res(
              <Comic>[],
              subData: cursor == null
                  ? 'second'
                  : cursor == 'second'
                  ? 'third'
                  : null,
            );
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(visible, isEmpty);
    fail = false;
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(requests, [null, 'second', 'second', 'third']);
    expect(visible, [3]);
  });
  testWidgets(
    'cancel and start over while the next cursor response is still in flight',
    (tester) async {
      final pending = Completer<Res<List<Comic>>>();
      final requests = <String?>[];
      final visible = <int>[];
      await tester.pumpWidget(
        host(
          SearchResultsList(
            header: const SizedBox(),
            initialPage: 4,
            onVisiblePage: visible.add,
            loadNext: (cursor) async {
              requests.add(cursor);
              if (cursor == null) {
                return const Res(<Comic>[], subData: 'second');
              }
              return pending.future;
            },
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('Cancel'));
      await tester.pump();
      expect(visible, isEmpty);
      expect(find.text('Retry'), findsOneWidget);
      await tester.tap(find.text('Start from first page'));
      await tester.pumpAndSettle();
      expect(visible, [1]);
      pending.complete(const Res(<Comic>[], subData: 'third'));
      await tester.pumpAndSettle();
      expect(requests, [null, 'second']);
      expect(visible, [1]);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'continuous progress follows visible grids, not prefetched pages, and moves backwards',
    (tester) async {
      appdata.settings['comicListDisplayMode'] = 'Continuous';
      final requests = <int>[];
      final visible = <int>[];
      await tester.pumpWidget(
        host(
          SearchResultsList(
            header: const SizedBox(),
            initialPage: 4,
            onVisiblePage: visible.add,
            loadPage: (page) async {
              requests.add(page);
              return Res(
                List.generate(
                  12,
                  (i) => LocalComic(
                    id: '$page-$i',
                    title: 'Comic $page-$i',
                    subtitle: '',
                    tags: [],
                    directory: '',
                    chapters: null,
                    cover: '',
                    comicType: ComicType.local,
                    downloadedChapters: const [],
                    createdAt: DateTime(2025),
                    isMissing: true,
                  ),
                ),
                subData: 6,
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(visible, [4]);
      final scroll = tester
          .state<ScrollableState>(find.byType(Scrollable).first)
          .position;
      // Reach the first page's bottom cache region: the next page is built
      // before it becomes the top visible page.
      for (var i = 0; i < 30 && !requests.contains(5); i++) {
        scroll.jumpTo((scroll.pixels + 80).clamp(0, scroll.maxScrollExtent));
        await tester.pumpAndSettle();
      }
      expect(requests, contains(5));
      expect(visible.last, 4);
      for (var i = 0; i < 30 && visible.last != 5; i++) {
        scroll.jumpTo((scroll.pixels + 80).clamp(0, scroll.maxScrollExtent));
        await tester.pumpAndSettle();
      }
      expect(visible.last, 5);
      scroll.jumpTo(0);
      await tester.pumpAndSettle();
      expect(visible.last, 4);
      await tester.tap(find.text('Load previous page'));
      await tester.pumpAndSettle();
      expect(visible.last, 3);
      await tester.tap(find.text('Load previous page'));
      await tester.pumpAndSettle();
      expect(visible.last, 2);
      await tester.pumpWidget(const SizedBox());
      expect(tester.takeException(), isNull);
    },
  );
}
