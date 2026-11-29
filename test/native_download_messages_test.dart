import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/network/download.dart';
import 'package:venera_edge/src/rust/frb_generated.dart';
import 'package:venera_edge/utils/translations.dart';

void main() {
  final library = Platform.environment['VENERA_BACKEND_LIBRARY'];
  if (library == null) {
    test(
      'download message localization',
      () {},
      skip: 'Set VENERA_BACKEND_LIBRARY',
    );
    return;
  }
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await RustLib.init(externalLibrary: ExternalLibrary.open(library));
    await AppTranslation.init();
  });
  tearDownAll(RustLib.dispose);

  test(
    'restored queue messages follow the language and preserve source data',
    () {
      final snapshot = {
        'comicTitle': 'Paused',
        'message': 'Downloading archive...',
      };
      final task = DownloadTask.fromJson(snapshot)!;
      appdata.settings['language'] = 'zh-CN';
      expect(task.title, 'Paused');
      expect(task.message, '正在下载压缩包…');
      appdata.settings['language'] = 'zh-TW';
      expect(task.message, '正在下載壓縮檔…');
      appdata.settings['language'] = 'en-US';
      expect(task.message, snapshot['message']);
      expect(task.toJson(), snapshot);

      appdata.settings['language'] = 'zh-CN';
      task.apply({
        'message': 'Cleanup pending: My @error: 404. Resume to retry.',
      });
      expect(task.message, '清理未完成：My @error: 404。请恢复下载以重试。');
      expect(task.title, '正在加载…');
      task.apply({'message': 'Error: Filter\nchanged'});
      expect(task.message, '错误：Filter\nchanged');
      for (final opaque in ['4/10', 'Filter', 'New queue state']) {
        task.apply({'message': opaque});
        expect(task.message, opaque);
      }
    },
  );
}
