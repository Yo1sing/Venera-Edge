import 'dart:convert';
import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:prism_ui/color.dart' as prism;
import 'package:venera_edge/components/app_theme.dart';
import 'package:venera_edge/foundation/app.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/pages/settings/settings_page.dart';
import 'package:venera_edge/src/rust/api/settings.dart' as backend;
import 'package:venera_edge/src/rust/frb_generated.dart';
import 'package:venera_edge/utils/prism_localizations.dart';
import 'package:venera_edge/utils/translations.dart';

void main() {
  final library = Platform.environment['VENERA_BACKEND_LIBRARY'];
  if (library == null) {
    test(
      'reader appearance settings',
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
    root = await Directory.systemTemp.createTemp('venera-reader-appearance-');
    App.dataPath = App.cachePath = root.path;
    await appdata.init();
    appdata.settings['language'] = 'en-US';
    appdata.settings['disableSyncFields'] = 'language, proxy';
    await appdata.saveData(false);
    await AppTranslation.init();
  });
  tearDownAll(() async {
    await appdata.flushSaves();
    RustLib.dispose();
    await root.delete(recursive: true);
  });

  testWidgets(
    'custom, preset and system accents persist across settings reload',
    (tester) async {
      const size = Size(800, 1200);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      await tester.binding.setSurfaceSize(size);
      addTearDown(tester.view.reset);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        const MaterialApp(
          localizationsDelegates: [PrismLocalizations.delegate],
          home: Scaffold(body: AppearanceSettings()),
        ),
      );
      Future<void> tap(Finder finder) async {
        await tester.ensureVisible(finder);
        await tester.tap(finder);
        await tester.pumpAndSettle();
      }

      final custom = find.widgetWithText(ListTile, 'Custom theme color');
      final field = find.byType(TextField);
      final apply = find.widgetWithText(FilledButton, 'Apply');
      final slider = find.byType(Slider);
      await tap(custom);
      await tester.enterText(field, '#XYZ');
      await tester.pump();
      expect(tester.widget<FilledButton>(apply).onPressed, isNull);
      await tester.enterText(field, ' #aB1256 ');
      await tester.pump();
      expect(tester.widgetList<Slider>(slider).map((item) => item.value), [
        171,
        18,
        86,
      ]);
      tester.widget<Slider>(slider.at(1)).onChanged!(52);
      await tester.pump();
      expect(tester.widget<TextField>(field).controller!.text, '#AB3456');
      await tap(apply);
      await appdata.flushSaves();
      Future<Map<String, dynamic>> savedSettings() async => jsonDecode(
        await backend.loadAppData(directory: root.path),
      )['settings'];
      var saved = await savedSettings();
      expect(saved['color'], 'custom');
      expect(saved['customThemeColor'], 0xffab3456);
      final context = tester.element(custom);
      for (final brightness in Brightness.values) {
        final theme = AppTheme.resolve(
          seed: AppTheme.seedOf(
            context,
            saved['color'],
            brightness,
            custom: saved['customThemeColor'],
          ),
          brightness: brightness,
          locales: const [Locale('en')],
        );
        final expected = prism.seededColorScheme(
          seedColor: const Color(0xffab3456),
          brightness: brightness,
          style: prism.ColorStyle.vivid,
        );
        expect(theme.prismTheme.colorScheme.primary, expected.primary);
        expect(theme.material.colorScheme.primary, expected.primary);
      }
      await tap(custom);
      await tester.enterText(field, '000000');
      await tap(find.widgetWithText(TextButton, 'Cancel'));
      expect(appdata.settings['customThemeColor'], 0xffab3456);
      for (final (label, key) in [
        ('Deep purple', 'deepPurple'),
        ('Gray', 'gray'),
      ]) {
        await tap(
          find.byWidgetPredicate(
            (widget) => widget is Tooltip && widget.message == label,
          ),
        );
        expect(appdata.settings['color'], key);
      }
      await tap(find.widgetWithText(ListTile, 'System accent color'));
      await appdata.flushSaves();
      saved = await savedSettings();
      expect(saved['color'], 'system');
      expect(saved['customThemeColor'], 0xffab3456);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('scoped margin editor and WebDAV preference persist', (
    tester,
  ) async {
    const size = Size(800, 1600);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    await tester.binding.setSurfaceSize(size);
    addTearDown(tester.view.reset);
    addTearDown(() => tester.binding.setSurfaceSize(null));

    Future<void> show(Widget page) => tester.pumpWidget(
      MaterialApp(
        navigatorKey: App.rootNavigatorKey,
        localizationsDelegates: const [PrismLocalizations.delegate],
        home: Scaffold(body: page),
      ),
    );
    Future<void> tap(Finder finder) async {
      await Scrollable.ensureVisible(tester.element(finder), alignment: .5);
      await tester.pumpAndSettle();
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    Future<void> toggle(String title) async {
      final tile = tester.widget<ListTile>(
        find.widgetWithText(ListTile, title),
      );
      await tap(find.byWidget(tile.trailing!));
      await appdata.flushSaves();
      await tester.pumpAndSettle();
    }

    Future<void> enterMargin(String value, {bool invalidFirst = false}) async {
      await tap(
        find.descendant(
          of: find.byType(ReaderPageMarginSetting),
          matching: find.byType(TextButton),
        ),
      );
      if (invalidFirst) {
        await tester.enterText(find.byType(TextFormField), '41');
        await tap(find.widgetWithText(TextButton, 'Confirm'));
        expect(find.text('Enter a percentage from 0 to 40.'), findsOneWidget);
      }
      await tester.enterText(find.byType(TextFormField), value);
      await tap(find.widgetWithText(TextButton, 'Confirm'));
      await appdata.flushSaves();
    }

    await show(const ReaderSettings());
    await tap(find.text('Reader background'));
    await tap(find.text('Sepia'));
    await tap(find.text('Night mode'));
    await tap(find.text('Warm'));
    final intensity = find.descendant(
      of: find.widgetWithText(ListTile, 'Night mode intensity'),
      matching: find.byType(Slider),
    );
    await tester.ensureVisible(intensity);
    await tester.tapAt(tester.getCenter(intensity));
    await tester.pumpAndSettle();
    expect(appdata.settings['readerNightModeIntensity'], closeTo(.4, .001));
    await toggle('Page margin');
    await enterMargin('12,3', invalidFirst: true);
    expect(appdata.settings['readerPageMarginPercent'], 12.3);
    await tap(
      find.widgetWithText(
        SwitchListTile,
        'Sync white flash setting with WebDAV',
      ),
    );
    expect(
      appdata.settings['disableSyncFields'],
      'language, proxy, flashWhiteScreenOnPageTurn',
    );
    await toggle('Flash white screen on page turn');
    await appdata.flushSaves();
    final sync = jsonDecode(
      File('${root.path}/syncdata.json').readAsStringSync(),
    );
    expect(sync['settings'], isNot(contains('flashWhiteScreenOnPageTurn')));
    await tap(
      find.widgetWithText(
        SwitchListTile,
        'Sync white flash setting with WebDAV',
      ),
    );
    expect(appdata.settings['disableSyncFields'], 'language, proxy');

    Future<void> enableScope(String title) async {
      final tile = find.widgetWithText(SwitchListTile, title);
      await tester.scrollUntilVisible(tile, -450);
      await tap(tile);
    }

    await enableScope('Enable device specific settings');
    expect(appdata.settings.isDeviceSpecificSettingsEnabled(), isTrue);
    await enterMargin('40');
    await show(const ReaderSettings(comicId: 'book', comicSource: 'local'));
    await enableScope('Enable comic specific settings');
    expect(
      appdata.settings.isComicSpecificSettingsEnabled('book', 'local'),
      isTrue,
    );
    await enterMargin('0');
    final saved = jsonDecode(
      await backend.loadAppData(directory: root.path),
    )['settings'];
    expect(saved['readerBackground'], 'sepia');
    expect(saved['readerNightMode'], 'warm');
    expect(saved['readerPageMarginPercent'], 12.3);
    expect(
      saved['deviceSpecificSettings'][saved['deviceId']]['readerPageMarginPercent'],
      40,
    );
    expect(
      saved['comicSpecificSettings']['book@local']['readerPageMarginPercent'],
      0,
    );
    await show(const SizedBox());
    expect(tester.takeException(), isNull);
  });
}
