import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_edge/foundation/app.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/foundation/comic_source/availability.dart';
import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/foundation/comic_source/source_library.dart';
import 'package:venera_edge/foundation/js_engine.dart';
import 'package:venera_edge/src/rust/api/http.dart';
import 'package:venera_edge/src/rust/frb_generated.dart';
import 'package:venera_edge/utils/translations.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final library = Platform.environment['VENERA_BACKEND_LIBRARY'];
  test(
    'installed and replaced scripts are checked without blocking source management',
    () async {
      await RustLib.init(externalLibrary: ExternalLibrary.open(library!));
      final root = await Directory.systemTemp.createTemp(
        'venera-probe-lifecycle-',
      );
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final base = 'http://127.0.0.1:${server.port}';
      final waiting = Completer<void>();
      final png = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==',
      );
      var imageRequests = 0;
      var failImage = false;
      final code =
          '''
        class Fixture extends ComicSource {
          key='probe'; name='Probe'; version='1.0.0'; url='$base/probe.js';
          init() { this.ready = true; }
          explore=[{title:'Books',type:'mixed',load:async () => ({data:[
            {title:'Latest',viewMore:'search:latest',comics:[{id:'one',title:'One',cover:''}]}
          ],maxPage:1})}];
          comic={
            loadInfo: id => {
              if (!this.ready) throw Error('Uninitialized source');
              this.book=id;
              return {title:'Sample '+id,cover:'',tags:{},chapters:{ep:'Chapter'}};
            },
            loadEp: (id, ep) => {
              if (id !== this.book || ep !== 'ep') throw Error('Wrong chapter');
              this.image='$base/image';
              return {images:['page']};
            },
            onImageLoad: () => ({url:this.image})
          };
        }
      ''';
      server.listen((request) async {
        switch (request.uri.path) {
          case '/index.json':
            request.response.write(
              jsonEncode([
                {
                  'key': 'probe',
                  'name': 'Probe',
                  'version': '1.0.0',
                  'fileName': 'probe.js',
                },
              ]),
            );
          case '/probe.js':
            request.response.write(code);
          case '/waiting':
            if (!waiting.isCompleted) waiting.complete();
          case '/image':
            imageRequests++;
            if (failImage) {
              request.response.statusCode = HttpStatus.notFound;
            } else {
              request.response.add(png);
            }
          default:
            request.response.statusCode = HttpStatus.notFound;
        }
        await request.response.close();
      });
      App.dataPath = App.cachePath = root.path;
      final token = HttpCancellation();
      final checks = SourceCheckManager.instance;
      final manager = ComicSourceManager();
      addTearDown(() async {
        for (final source in manager.all()) {
          checks.clear(source.key);
        }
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
            'comicSourceListUrls': ['$base/index.json'],
          },
        }),
      );
      await appdata.init();
      await AppTranslation.init();
      await JsEngine().init();
      await manager.init();
      final catalog = ComicSourceLibraryManager.all().firstWhere(
        (entry) => entry.url == '$base/index.json',
      );

      Future<SourceCheckResult> automaticResult(String key) async {
        final done = Completer<SourceCheckResult>();
        void observe() {
          final source = manager.find(key);
          final result = source == null ? null : checks.resultFor(source);
          if (result != null && !done.isCompleted) done.complete(result);
        }

        checks.addListener(observe);
        try {
          observe();
          return await done.future.timeout(const Duration(seconds: 10));
        } finally {
          checks.removeListener(observe);
        }
      }

      await manager.install(utf8.encode(code), 'probe.js', token);
      final initial = await automaticResult('probe');
      expect(initial.error, isNull);
      expect(initial.previewBytes, isNotEmpty);
      expect(initial.comic?.title, 'Sample one');

      await manager.install(
        utf8.encode(
          "class Other extends ComicSource {key='other';name='Other';version='1.0.0';}",
        ),
        'other.js',
        token,
      );
      expect((await automaticResult('other')).stage, SourceCheckStage.catalog);
      await manager.applyProvider(
        catalog.id,
        'probe',
        'bind',
        token,
        expectedUrl: '$base/probe.js',
      );
      expect(checks.resultFor(manager.find('probe')!), same(initial));
      await expectLater(
        manager.save('probe', 'invalid script', token),
        throwsA(anything),
      );
      expect(checks.resultFor(manager.find('probe')!), same(initial));
      expect(imageRequests, 1);

      failImage = true;
      await manager.save('probe', code, token);
      final failed = await automaticResult('probe');
      expect(failed.stage, SourceCheckStage.image);
      expect(failed.error, contains('404'));
      expect(imageRequests, 2);

      await manager.save('probe', '''
        class Stuck extends ComicSource {
          key='probe'; name='Stuck'; version='1.0.0';
          explore=[{title:'Books',type:'multiPageComicList',load:async () => {
            await Network.get('$base/waiting');
            await new Promise(()=>{});
          }}];
        }
      ''', token);
      await waiting.future.timeout(const Duration(seconds: 5));
      final oldSource = manager.find('probe')!;
      expect(checks.isChecking('probe'), isTrue);
      await manager.remove('probe', token).timeout(const Duration(seconds: 5));
      expect(checks.isChecking('probe'), isFalse);
      expect(checks.resultFor(oldSource), isNull);
      await manager.reload();
      expect(checks.resultFor(manager.find('other')!), isNull);
      expect(checks.isChecking('other'), isFalse);
    },
    skip: library == null ? 'Set VENERA_BACKEND_LIBRARY' : false,
  );
}
