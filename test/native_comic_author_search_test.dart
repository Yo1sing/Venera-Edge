import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:venera_edge/components/comic_author_link.dart';
import 'package:venera_edge/components/components.dart'
    show ComicTile, OverlayWidget;
import 'package:venera_edge/foundation/app.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/foundation/favorites.dart';
import 'package:venera_edge/foundation/history.dart';
import 'package:venera_edge/foundation/js_engine.dart';
import 'package:venera_edge/foundation/local.dart';
import 'package:venera_edge/pages/category_comics_page.dart';
import 'package:venera_edge/pages/comic_details_page/comic_page.dart';
import 'package:venera_edge/pages/search_result_page.dart';
import 'package:venera_edge/src/rust/frb_generated.dart';
import 'package:venera_edge/utils/opencc.dart';
import 'package:venera_edge/utils/prism_localizations.dart';
import 'package:venera_edge/utils/translations.dart';

void main() {
  final dll = Platform.environment['VENERA_BACKEND_LIBRARY'];
  if (dll == null) {
    test('comic author search', () {}, skip: 'Set VENERA_BACKEND_LIBRARY');
    return;
  }
  LiveTestWidgetsFlutterBinding.ensureInitialized().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
  late Directory temp;
  const author = '作者 A:B / C';
  const namespace = ' ArtistS ';
  setUpAll(() async {
    await RustLib.init(externalLibrary: ExternalLibrary.open(dll));
    temp = await Directory.systemTemp.createTemp('venera-author-');
    App.dataPath = App.cachePath = temp.path;
    await appdata.init();
    appdata.settings['language'] = 'en-US';
    appdata.settings['proxy'] = 'direct';
    appdata.settings['autoAddLanguageFilter'] = 'none';
    await AppTranslation.init();
    await JsEngine().init();
    final sources = await Directory('${temp.path}/comic_source').create();
    final cover = File('assets/app_icon.png').absolute.path;
    for (final key in ['plain', 'rules', 'inert']) {
      await File('${sources.path}/$key.js').writeAsString('''
        class Fixture extends ComicSource {
          name='$key'; key='$key'; version='1.0.0';
          ${key == 'inert' ? '' : '''
          search={
            optionList:[{label:'Sort',options:['new-Newest','old-Oldest'],default:'new'}],
            load:(keyword,options)=>{globalThis.lastSearch=['$key',keyword];globalThis.lastSort=options[0];return {comics:[],maxPage:1};}
          };
          category={title:'Browse',parts:[]};
          categoryComics={load:(name,param)=>{globalThis.lastCategory=['$key',name,param];return {comics:[],maxPage:1};}};
          '''}
          comic={
            loadInfo: id => id==='original' ? {
              title:'龍門',subTitle:'畫師',description:'連載漫畫',cover:${jsonEncode('file://$cover')},
              tags:{'$namespace':['畫師'],genre:['龍']},chapters:{'龍門篇':{'first':'開門'}}
            } : ({title:'Author fixture',subTitle:'$author',cover:${jsonEncode('file://$cover')},
              tags:{'$namespace':['$author','No rule','Broken','Another artist'],genre:['Drama']}}),
            ${key != 'rules' ? '' : '''
            onClickTag:(namespace,tag)=>{
              globalThis.lastTag=[namespace,tag];
              if(tag==='No rule') return null;
              if(tag==='Broken') throw Error('Invalid source rule');
              if(tag==='Another artist') return {action:'category',keyword:'Works',param:tag};
              return {page:'search',attributes:{text:'artist:"'+tag+'"',options:['old']}};
            },
            '''}
          };
        }
      ''');
    }
    await ComicSourceManager().init();
    await LocalFavoritesManager().init();
    await HistoryManager().init();
    await LocalManager().init();
    await ComicSourceManager().setOrder(['plain', 'rules', 'inert']);
  });

  tearDownAll(() async {
    await appdata.flushSearchProgress();
    await appdata.flushSaves();
    LocalFavoritesManager().close();
    HistoryManager().close();
    LocalManager().dispose();
    JsEngine().dispose();
    RustLib.dispose();
    await temp.delete(recursive: true);
  });

  Future<void> open(
    WidgetTester tester,
    String source, {
    double width = 850,
    String id = 'one',
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = Size(width, 950);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: App.rootNavigatorKey,
        localizationsDelegates: const [PrismLocalizations.delegate],
        builder: (_, child) => ComicTextDisplay(child: OverlayWidget(child!)),
        home: ComicPage(id: id, sourceKey: source),
      ),
    );
    await tester.pumpAndSettle();
  }

  Finder getHeader() => find.descendant(
    of: find.byType(ComicAuthorLink),
    matching: find.byType(SelectableText),
  );
  Finder chip(String text) =>
      find.byWidgetPredicate((w) => w is Text && w.data == text);
  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Future<void> back(WidgetTester tester) async {
    App.rootNavigatorKey.currentState!.pop();
    await tester.pumpAndSettle();
  }

  Future<void> expectSearch(
    WidgetTester tester,
    String key,
    String query,
  ) async {
    final page = tester.widget<SearchResultPage>(find.byType(SearchResultPage));
    expect([page.sourceKey, page.text], [key, query]);
    expect(await JsEngine().runCode('globalThis.lastSearch'), [key, query]);
  }

  testWidgets(
    'author subtitle and tags respect source rules, options and category ownership',
    (tester) async {
      await open(tester, 'rules');
      await tap(tester, getHeader());
      await expectSearch(tester, 'rules', 'artist:"$author"');
      expect(await JsEngine().runCode('globalThis.lastSort'), 'old');
      expect(await JsEngine().runCode('globalThis.lastTag'), [
        namespace,
        author,
      ]);
      await back(tester);
      for (final name in ['No rule', 'Broken']) {
        await tap(tester, chip(name));
        await expectSearch(tester, 'rules', name);
        await back(tester);
      }
      await tap(tester, chip('Another artist'));
      expect(find.byType(CategoryComicsPage), findsOneWidget);
      expect(await JsEngine().runCode('globalThis.lastCategory'), [
        'rules',
        'Works',
        'Another artist',
      ]);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'plain searches stay on the current source and long presses preserve copying',
    (tester) async {
      await open(tester, 'plain', width: 390);
      String? copied;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = call.arguments['text'] as String;
        }
        if (call.method == 'Clipboard.hasStrings') {
          return {'value': copied != null};
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await tester.longPress(chip(author));
      await tester.pumpAndSettle();
      expect(copied, author);
      expect(find.byType(SearchResultPage), findsNothing);
      await tester.longPress(getHeader());
      await tester.pumpAndSettle();
      expect(find.byType(SearchResultPage), findsNothing);
      final field = tester.state<EditableTextState>(
        find.descendant(of: getHeader(), matching: find.byType(EditableText)),
      );
      expect(field.textEditingValue.selection.isCollapsed, isFalse);
      field.selectAll(SelectionChangedCause.toolbar);
      copied = null;
      field.copySelection(SelectionChangedCause.toolbar);
      await tester.pump();
      expect(copied, author);
      field.hideToolbar();
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle();
      await tap(tester, getHeader());
      await expectSearch(tester, 'plain', author);
      await back(tester);
      await tap(tester, chip('Drama'));
      expect(find.byType(SearchResultPage), findsNothing);
    },
  );

  testWidgets(
    'an author remains selectable on a source without search or tag rules',
    (tester) async {
      await open(tester, 'inert');
      expect(tester.widget<SelectableText>(getHeader()).onTap, isNull);
      await tap(tester, getHeader());
      expect(find.byType(ComicPage), findsOneWidget);
    },
  );

  testWidgets('comic cards update in place and keep their source metadata', (
    tester,
  ) async {
    final comic = Comic(
      '龍門',
      'file://${File('assets/app_icon.png').absolute.path}',
      'book/龍',
      '畫師',
      const ['genre:龍', ''],
      '連載漫畫',
      'rules',
      null,
      null,
    );
    final raw = jsonEncode(comic.toJson());
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: ComicTextDisplay(
              child: SizedBox(
                width: 420,
                height: 180,
                child: ComicTile(comic: comic),
              ),
            ),
          ),
        ),
      ),
    );
    for (final simplified in [true, false]) {
      appdata.settings['convertTraditionalToSimplified'] = simplified;
      await tester.pumpAndSettle();
      for (final (original, converted) in [
        ('龍門', '龙门'),
        ('畫師', '画师'),
        ('連載漫畫', '连载漫画'),
        ('龍', '龙'),
      ]) {
        expect(find.text(simplified ? converted : original), findsOneWidget);
      }
      expect(jsonEncode(comic.toJson()), raw);
    }
  });

  testWidgets(
    'live conversion preserves chapter IDs and author search arguments',
    (tester) async {
      await open(tester, 'rules', id: 'original');
      final details = tester
          .widget<ComicAuthorLink>(find.byType(ComicAuthorLink))
          .comic;
      final raw = jsonEncode(details.toJson());
      expect(details.chapters!.groups.toList(), ['龍門篇']);
      appdata.settings['convertTraditionalToSimplified'] = true;
      await tester.pumpAndSettle();
      for (final text in ['龙门', '画师', '连载漫画', '龙']) {
        expect(find.text(text), findsWidgets, reason: text);
      }
      String? copied;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = call.arguments['text'] as String;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await tester.longPress(chip('画师'));
      await tester.pumpAndSettle();
      expect(copied, '畫師');
      await tap(tester, getHeader());
      await expectSearch(tester, 'rules', 'artist:"畫師"');
      expect(await JsEngine().runCode('globalThis.lastTag'), [namespace, '畫師']);
      await back(tester);
      await tester.scrollUntilVisible(
        find.text('Chapters'),
        240,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(find.text('龙门篇'), findsOneWidget);
      expect(find.text('开门'), findsOneWidget);
      appdata.settings['convertTraditionalToSimplified'] = false;
      await tester.pumpAndSettle();
      expect(find.text('龍門篇'), findsOneWidget);
      expect(find.text('開門'), findsOneWidget);
      expect(details.chapters!.ids.single, 'first');
      expect(jsonEncode(details.toJson()), raw);
    },
  );
}
