import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_edge/foundation/app.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/foundation/comic_source/source_library.dart';
import 'package:venera_edge/foundation/js_engine.dart';
import 'package:venera_edge/foundation/source_update_service.dart';
import 'package:venera_edge/src/rust/api/http.dart';
import 'package:venera_edge/src/rust/frb_generated.dart';
import 'package:venera_edge/utils/translations.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final library = Platform.environment['VENERA_BACKEND_LIBRARY'];
  test(
    'automatic and manual updates respect catalog binding across checks',
    () async {
      await RustLib.init(externalLibrary: ExternalLibrary.open(library!));
      final root = await Directory.systemTemp.createTemp(
        'venera-source-update-',
      );
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final base = 'http://127.0.0.1:${server.port}';
      final requests = <String>[];
      var version = '1.0.0';
      Completer<void>? arrived;
      Completer<void>? resume;
      String code(String key, String site, String version) =>
          "class Fixture extends ComicSource {key='$key';name='$site $key';version='$version';url='$base/$site/$key.js';}";
      server.listen((request) async {
        final path = request.uri.pathSegments;
        requests.add(request.uri.path);
        final site = path.first;
        final advertised = site == 'main' ? version : '9.0.0';
        if (path.last == 'index.json') {
          request.response.write(
            jsonEncode([
              for (final key in site == 'main' ? ['one', 'loose'] : ['one'])
                {
                  'key': key,
                  'name': key,
                  'version': advertised,
                  'fileName': '$key.js',
                },
            ]),
          );
        } else {
          if (site == 'main' &&
              path.last == 'one.js' &&
              arrived != null &&
              !arrived.isCompleted) {
            arrived.complete();
            await resume!.future;
          }
          request.response.write(
            code(path.last.split('.').first, site, advertised),
          );
        }
        await request.response.close();
      });
      App.dataPath = App.cachePath = root.path;
      final token = HttpCancellation();
      addTearDown(() async {
        if (resume != null && !resume.isCompleted) resume.complete();
        await server.close(force: true);
        await appdata.flushSaves();
        JsEngine().dispose();
        token.dispose();
        RustLib.dispose();
        await root.delete(recursive: true);
      });
      await File('${root.path}/appdata.json').writeAsString(
        jsonEncode({
          'settings': {
            'proxy': 'direct',
            'language': 'en-US',
            'comicSourceListUrls': [
              '$base/main/index.json',
              '$base/mirror/index.json',
            ],
          },
        }),
      );
      await appdata.init();
      await AppTranslation.init();
      await JsEngine().init();
      final manager = ComicSourceManager();
      await manager.init();
      final primary = ComicSourceLibraryManager.all().firstWhere(
        (e) => e.url.startsWith('$base/main/'),
      );
      await manager.applyProvider(
        primary.id,
        'one',
        'install',
        token,
        expectedUrl: '$base/main/one.js',
      );
      await manager.install(
        utf8.encode(code('loose', 'main', version)),
        'loose.js',
        token,
      );
      await manager.setOrder(['loose', 'one']);
      await manager.reload();
      expect(manager.all().map((s) => s.key), ['loose', 'one']);
      expect(manager.providerFor('one'), primary.id);

      final service = SourceUpdateService.instance;
      version = '2.0.0';
      requests.clear();
      await service.checkWhenDue(startup: true);
      expect(manager.availableUpdates, {'one': version, 'loose': version});
      expect(requests.where((p) => p.endsWith('.js')), isEmpty);
      expect(service.lastResult?['stage'], 'check');
      appdata.settings['autoUpdateComicSources'] = true;
      await appdata.saveData(false);
      await Future.wait([
        service.checkWhenDue(force: true),
        service.checkWhenDue(force: true),
      ]);
      expect(requests.where((p) => p.endsWith('.js')), ['/main/one.js']);
      expect(manager.find('one')!.version, version);
      expect(manager.find('loose')!.version, '1.0.0');
      expect(service.lastResult?['succeeded'], 1);
      final count = requests.length;
      await service.checkWhenDue();
      expect(requests.length, count);

      await service.check(token);
      final manual = await service.run(cancellation: token);
      expect(manual.succeeded, 1);
      expect(manual.errors, isEmpty);
      expect(manager.find('loose')!.version, version);
      expect(manager.providerFor('loose'), isNull);

      version = '3.0.0';
      arrived = Completer<void>();
      resume = Completer<void>();
      final automatic = service.checkWhenDue(force: true);
      await arrived.future.timeout(const Duration(seconds: 10));
      await ComicSourceLibraryManager.setEnabled(primary.id, false);
      expect(manager.availableUpdates, isEmpty);
      resume.complete();
      await automatic;
      expect(manager.find('one')!.version, '2.0.0');
      expect(service.lastResult?['errors'], isNotEmpty);
      expect(await service.check(token), 0);
      expect(requests, isNot(contains('/mirror/one.js')));
    },
    skip: library == null ? 'Set VENERA_BACKEND_LIBRARY' : false,
  );
}
