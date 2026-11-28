import 'dart:convert';
import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:venera_edge/foundation/app.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/foundation/history.dart';
import 'package:venera_edge/foundation/reading_statistics.dart';
import 'package:venera_edge/pages/reader/reading_time_tracker.dart';
import 'package:venera_edge/pages/reading_statistics_page.dart';
import 'package:venera_edge/src/rust/frb_generated.dart';
import 'package:venera_edge/utils/translations.dart';

History book(int type, String title) => History.fromMap({
  'type': type,
  'time': 0,
  'title': title,
  'subtitle': 'author',
  'cover': '',
  'ep': 1,
  'page': 1,
  'id': 'shared',
  'readEpisode': [],
});

void main() {
  final library = Platform.environment['VENERA_BACKEND_LIBRARY'];
  if (library == null) {
    test(
      'native reading statistics',
      () {},
      skip: 'Set VENERA_BACKEND_LIBRARY',
    );
    return;
  }
  LiveTestWidgetsFlutterBinding.ensureInitialized().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
  final stats = ReadingStatisticsManager();
  late Directory directory;
  final first = book(1, 'First');
  final second = book(2, 'Second');

  setUpAll(() async {
    await RustLib.init(externalLibrary: ExternalLibrary.open(library));
    directory = await Directory.systemTemp.createTemp(
      'venera-reading-statistics-',
    );
    App.dataPath = App.cachePath = directory.path;
    await appdata.init();
    appdata.settings['language'] = 'en-US';
    appdata.settings['proxy'] = 'direct';
    await appdata.saveData(false);
    await AppTranslation.init();
    await stats.init();
  });
  tearDownAll(() async {
    stats.close();
    RustLib.dispose();
    await directory.delete(recursive: true);
  });

  testWidgets(
    'calendar days, per-comic totals, deletion and local privacy preference',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 950);
      addTearDown(tester.view.reset);
      final today = DateUtils.dateOnly(DateTime.now());
      final old = DateTime(today.year, today.month, today.day - 14);
      stats.recordSession(first, old, old.add(const Duration(seconds: 15)));
      stats.recordSession(
        first,
        today.subtract(const Duration(seconds: 30)),
        today.add(const Duration(seconds: 60)),
      );
      stats.recordSession(second, today, today.add(const Duration(seconds: 9)));
      stats.close();
      await stats.init();
      final summary = stats.summary(today);
      expect(summary.today, 69);
      expect(summary.days[5], 30);
      expect(summary.week, 99);
      expect(summary.total, 114);
      expect(
        stats.comics.where((c) => c.title == 'First').single.durationSeconds,
        105,
      );
      expect(
        stats.comics.where((c) => c.title == 'Second').single.durationSeconds,
        9,
      );

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.rootNavigatorKey,
          home: const ReadingStatisticsPage(),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Record reading statistics'));
      await tester.pumpAndSettle();
      await appdata.flushSaves();
      expect(stats.isRecordingEnabled, isFalse);
      final snapshot = jsonDecode(
        File('${directory.path}/syncdata.json').readAsStringSync(),
      );
      expect(
        snapshot['settings'].containsKey('recordReadingStatistics'),
        isFalse,
      );
      final local = jsonDecode(
        File('${directory.path}/appdata.json').readAsStringSync(),
      );
      expect(local['settings']['recordReadingStatistics'], isFalse);

      await tester.scrollUntilVisible(find.text('Second'), 130);
      expect(find.text('Second'), findsOneWidget);
      await tester.ensureVisible(find.text('First'));
      await tester.tap(
        find.descendant(
          of: find.widgetWithText(ListTile, 'First'),
          matching: find.byTooltip('Delete statistics'),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
      await tester.pumpAndSettle();
      expect(stats.summary(today).total, 9);
      expect(stats.comics.single.title, 'Second');
      await tester.tap(find.byTooltip('Clear all statistics'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Clear'));
      await tester.pumpAndSettle();
      expect(stats.summary(today).total, 0);
      expect(find.text('No reading data'), findsOneWidget);
    },
  );

  testWidgets('hidden routes, background and paused recording are excluded', (
    tester,
  ) async {
    final navigator = GlobalKey<NavigatorState>();
    await stats.setRecordingEnabled(true);
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        home: ReadingTimeTracker(comic: first, child: const SizedBox()),
      ),
    );
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    // A paused Flutter application does not schedule frames.
    Future<void> spendTime() =>
        Future<void>.delayed(const Duration(milliseconds: 1150));
    int total() => stats.summary(DateTime.now()).total;

    await spendTime();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    final beforePause = total();
    expect(beforePause, greaterThan(0));
    await spendTime();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await stats.setRecordingEnabled(false);
    expect(total(), beforePause);
    await stats.setRecordingEnabled(true);
    navigator.currentState!.push(
      MaterialPageRoute<void>(builder: (_) => const SizedBox()),
    );
    await tester.pumpAndSettle();
    final beforeCovered = total();
    await spendTime();
    await stats.setRecordingEnabled(false);
    expect(total(), beforeCovered);
    await stats.setRecordingEnabled(true);
    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    expect(total(), beforeCovered);
    await spendTime();
    await stats.setRecordingEnabled(false);
    final beforeDisabled = total();
    expect(beforeDisabled, greaterThan(beforeCovered));
    await spendTime();
    await stats.setRecordingEnabled(true);
    await tester.pumpWidget(const SizedBox());
    expect(total(), beforeDisabled);
  });
}
