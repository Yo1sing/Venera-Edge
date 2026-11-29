import 'dart:convert';
import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:venera_edge/components/choice_dropdown.dart';
import 'package:venera_edge/components/components.dart'
    show showInputDialog, showLoadingDialog;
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
    test('cache retention setting', () {}, skip: 'Set VENERA_BACKEND_LIBRARY');
    return;
  }
  LiveTestWidgetsFlutterBinding.ensureInitialized().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
  late Directory root;
  setUpAll(() async {
    await RustLib.init(externalLibrary: ExternalLibrary.open(library));
    root = await Directory.systemTemp.createTemp('venera-cache-retention-');
    App.dataPath = App.cachePath = root.path;
    await appdata.init();
    appdata.settings['language'] = 'en-US';
    await appdata.saveData(false);
    await AppTranslation.init();
  });
  tearDownAll(() async {
    await appdata.flushSaves();
    RustLib.dispose();
    await root.delete(recursive: true);
  });

  testWidgets('selecting an idle period persists the numeric policy', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        localizationsDelegates: [PrismLocalizations.delegate],
        home: Scaffold(body: CacheRetentionSetting()),
      ),
    );
    final selector = find.byType(ChoiceDropdown<int>);
    final dropdown = tester.widget<ChoiceDropdown<int>>(selector);
    expect(dropdown.value, 7);
    expect(dropdown.options.keys, [1, 3, 7, 30, 0]);
    for (final (label, value) in [('1 day', 1), ('Never', 0)]) {
      await tester.tap(selector);
      await tester.pumpAndSettle();
      await tester.tap(find.text(label).last);
      await tester.pumpAndSettle();
      await appdata.flushSaves();
      expect(tester.widget<ChoiceDropdown<int>>(selector).value, value);
      final saved = jsonDecode(await backend.loadAppData(directory: root.path));
      expect(saved['settings']['cacheRetentionDays'], value);
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('cache dialogs use the selected app language', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        localizationsDelegates: [PrismLocalizations.delegate],
        home: Scaffold(),
      ),
    );
    final context = tester.element(find.byType(Scaffold));
    for (final (language, loading, confirm, invalid) in [
      ('zh-CN', '正在加载', '确认', '输入无效'),
      ('zh-TW', '正在載入', '確認', '輸入無效'),
      ('en-US', 'Loading', 'Confirm', 'Invalid input'),
    ]) {
      appdata.settings['language'] = language;
      final progress = showLoadingDialog(context);
      await tester.pump();
      expect(find.text(loading), findsOneWidget);
      progress.close();
      await tester.pumpAndSettle();

      final input = showInputDialog(
        context: context,
        title: 'Set Cache Limit'.tl,
        inputValidator: RegExp(r'^\d+$'),
        onConfirm: (_) => null,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(confirm));
      await tester.pumpAndSettle();
      expect(find.text(invalid), findsOneWidget);
      Navigator.of(context).pop();
      await tester.pumpAndSettle();
      await input;
    }
  });
}
