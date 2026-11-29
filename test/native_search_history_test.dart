import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_edge/foundation/app.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/foundation/search_history.dart';
import 'package:venera_edge/src/rust/api/backup.dart' as backup;
import 'package:venera_edge/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final library = Platform.environment['VENERA_BACKEND_LIBRARY'];
  test('search variants survive saves, restart, and backup export', () async {
    await RustLib.init(externalLibrary: ExternalLibrary.open(library!));
    final root = await Directory.systemTemp.createTemp(
      'venera-search-history-',
    );
    App.dataPath = App.cachePath = root.path;
    addTearDown(() async {
      await appdata.flushSaves();
      RustLib.dispose();
      await root.delete(recursive: true);
    });
    await File('${root.path}/appdata.json').writeAsString(
      jsonEncode({
        'settings': {},
        'searchHistory': ['旧关键词'],
      }),
    );
    await appdata.doInit();
    expect(appdata.searchHistoryEntries.single.isLegacy, isTrue);

    SearchHistoryEntry variant(String source, List<String> filters) =>
        SearchHistoryEntry(keyword: '银河', sourceKey: source, options: filters);
    final newest = variant('a', ['new']);
    final oldest = variant('a', ['old']);
    final other = variant('b', ['new']);
    final aggregate = variant('', []);
    for (final entry in [newest, oldest, other, aggregate]) {
      appdata.rememberSearch(entry);
    }
    appdata.updateSearchPage(newest.identity, 9);
    appdata.updateSearchPage(oldest.identity, 3);
    appdata.updateSearchPage(aggregate.identity, 4);
    appdata.setImplicitData('keywordOnlySearchHistory', true);
    await appdata.saveImplicitData();
    await appdata.flushSearchProgress();
    await appdata.doInit();
    expect(appdata.implicitData['keywordOnlySearchHistory'], isTrue);
    expect(appdata.searchHistory, ['银河', '旧关键词']);
    expect(appdata.searchHistoryEntries.last.keyword, '旧关键词');
    expect(
      {for (final e in appdata.searchRecords) e.identity: e.page},
      {
        aggregate.identity: 1,
        other.identity: 1,
        oldest.identity: 3,
        newest.identity: 9,
      },
    );

    for (final sync in [false, true]) {
      final path = await backup.exportAppData(
        directory: root.path,
        cache: root.path,
        sync_: sync,
      );
      final archive = ZipDecoder().decodeBytes(await File(path).readAsBytes());
      final data = jsonDecode(
        utf8.decode(archive.findFile('appdata.json')!.content),
      );
      expect(data['searchRecords'], appdata.toJson()['searchRecords']);
      expect(data['searchHistory'], appdata.searchHistory);
    }

    appdata.removeSearchEntry(oldest);
    appdata.updateSearchPage(oldest.identity, 7);
    expect(
      appdata.searchRecords.map((e) => e.identity),
      isNot(contains(oldest.identity)),
    );
    expect(appdata.searchHistory, contains('银河'));
    appdata.removeSearchHistory('银河');
    expect(appdata.searchRecords, isEmpty);
    expect(appdata.searchHistory, ['旧关键词']);
    appdata.clearSearchHistory();
    await appdata.flushSaves();
    await appdata.doInit();
    expect(appdata.searchHistoryEntries, isEmpty);
  }, skip: library == null ? 'Set VENERA_BACKEND_LIBRARY' : false);
}
