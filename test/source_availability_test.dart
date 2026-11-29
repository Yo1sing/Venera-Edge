import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:venera_edge/foundation/comic_source/availability.dart';
import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/foundation/res.dart';
import 'package:venera_edge/network/images.dart';

import 'support/avif_fixtures.dart';

class _Source extends Fake implements ComicSource {
  _Source({
    this.explorePages = const [],
    this.loadComicInfo,
    this.loadComicPages,
  });

  @override
  final key = 'fixture';
  @override
  String? get generation => null;
  @override
  final List<ExplorePageData> explorePages;
  @override
  final LoadComicFunc? loadComicInfo;
  @override
  final LoadComicPagesFunc? loadComicPages;
}

Comic _comic(String id) =>
    Comic(id, '', id, null, null, '', 'fixture', null, null);

ComicDetails _details(String id, {Object? chapters}) => ComicDetails.fromJson({
  'title': 'Title $id',
  'cover': '',
  'tags': {},
  'comicId': id,
  'sourceKey': 'fixture',
  'chapters': chapters,
});

ImageDownloadProgress _downloaded(Uint8List bytes) => ImageDownloadProgress(
  currentBytes: bytes.length,
  totalBytes: bytes.length,
  imageBytes: bytes,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'tries another catalog and comic, then decodes a bounded sample',
    () async {
      final visits = <String>[];
      final source = _Source(
        explorePages: [
          ExplorePageData(
            'offline',
            ExplorePageType.multiPageComicList,
            (_) async => const Res.error('Unavailable'),
            null,
            null,
            null,
          ),
          ExplorePageData(
            'working',
            ExplorePageType.mixed,
            null,
            null,
            null,
            (_) async => Res([
              [_comic('removed')],
              ExplorePagePart('part', [_comic('sample')], null),
            ]),
          ),
        ],
        loadComicInfo: (id) async {
          visits.add(id);
          if (id == 'removed') return const Res.error('Removed');
          return Res(
            _details(
              id,
              chapters: {
                'group': {'ep': 'Chapter'},
              },
            ),
          );
        },
        loadComicPages: (id, ep) async {
          visits.add('$id/$ep');
          return const Res(['page', 'unused']);
        },
      );
      final page = await File('assets/app_icon.png').readAsBytes();
      final manager = SourceCheckManager(
        loadImage: (image, key, id, ep) {
          visits.add('$image/$key/$id/$ep');
          return Stream.value(_downloaded(page));
        },
      );
      addTearDown(manager.dispose);
      final result = (await manager.check(source))!;
      expect(result.readable, isTrue, reason: result.error);
      expect(result.comic!.title, 'Title sample');
      expect(result.episode, 'ep');
      expect(visits, [
        'removed',
        'sample',
        'sample/ep',
        'page/fixture/sample/ep',
      ]);
      final png = ByteData.sublistView(result.previewBytes!);
      expect(png.getUint32(0), 0x89504e47);
      expect(png.getUint32(16), 320);
      expect(png.getUint32(20), 320);
    },
  );

  test(
    'manual ID bypasses the catalog and decodes AVIF without a chapter',
    () async {
      final source = _Source(
        loadComicInfo: (id) async => Res(_details(id)),
        loadComicPages: (id, ep) async {
          expect(ep, isNull);
          return const Res(['avif']);
        },
      );
      final manager = SourceCheckManager(
        loadImage: (image, key, id, ep) {
          expect([image, key, id, ep], ['avif', 'fixture', '42', '0']);
          return Stream.value(_downloaded(opaqueAvif()));
        },
      );
      addTearDown(manager.dispose);
      final automatic = (await manager.check(source))!;
      expect(automatic.stage, SourceCheckStage.catalog);
      expect(automatic.error, contains('Enter a comic ID'));
      final manual = (await manager.check(source, comicId: ' 42 '))!;
      expect(manual.readable, isTrue, reason: manual.error);
      final preview = ByteData.sublistView(manual.previewBytes!);
      expect([preview.getUint32(16), preview.getUint32(20)], [48, 32]);
    },
  );

  test(
    'empty pages and invalid images report their respective stages',
    () async {
      var hasPages = false;
      final source = _Source(
        loadComicInfo: (id) async => Res(_details(id)),
        loadComicPages: (_, _) async => Res(hasPages ? ['broken'] : []),
      );
      final manager = SourceCheckManager(
        loadImage: (_, _, _, _) => Stream.value(
          _downloaded(Uint8List.fromList(utf8.encode('<html>Login</html>'))),
        ),
      );
      addTearDown(manager.dispose);
      final empty = (await manager.check(source, comicId: '1'))!;
      expect(empty.stage, SourceCheckStage.pages);
      expect(empty.error, 'No comic pages found');
      hasPages = true;
      final invalid = (await manager.check(source, comicId: '1'))!;
      expect(invalid.stage, SourceCheckStage.image);
      expect(invalid.readable, isFalse);
      expect(invalid.error, isNotEmpty);
      expect(invalid.previewBytes, isNull);
    },
  );

  test(
    'cancelling or timing out releases the in-flight image subscription',
    () async {
      for (final shouldCancel in [true, false]) {
        final listening = Completer<void>();
        final cancelled = Completer<void>();
        final transfer = StreamController<ImageDownloadProgress>(
          onListen: listening.complete,
          onCancel: cancelled.complete,
        );
        final manager = SourceCheckManager(
          loadImage: (_, _, _, _) => transfer.stream,
          timeout: const Duration(milliseconds: 50),
        );
        addTearDown(manager.dispose);
        final source = _Source(
          loadComicInfo: (id) async => Res(_details(id)),
          loadComicPages: (_, _) async => const Res(['pending']),
        );
        final seen = <SourceCheckStage?>[];
        manager.addListener(() => seen.add(manager.stageFor(source.key)));
        final check = manager.check(source, comicId: 'pending');
        expect(manager.check(source, comicId: 'pending'), same(check));
        await listening.future;
        expect(seen, [
          SourceCheckStage.details,
          SourceCheckStage.pages,
          SourceCheckStage.image,
        ]);
        if (shouldCancel) manager.cancel(source.key);
        final result = await check;
        expect(cancelled.isCompleted, isTrue);
        expect(manager.wasCancelled(source.key), shouldCancel);
        expect(manager.isChecking(source.key), isFalse);
        if (shouldCancel) {
          expect(result, isNull);
          expect(manager.resultFor(source), isNull);
        } else {
          expect(result!.stage, SourceCheckStage.image);
          expect(result.error, contains('timed out'));
        }
        await transfer.close();
      }
    },
  );

  test(
    'clearing a source stops its late callbacks from updating a replacement',
    () async {
      final entered = Completer<void>();
      final lateDetails = Completer<Res<ComicDetails>>();
      var oldPages = 0;
      final oldSource = _Source(
        loadComicInfo: (_) {
          entered.complete();
          return lateDetails.future;
        },
        loadComicPages: (_, _) async {
          oldPages++;
          return const Res(['old']);
        },
      );
      final replacement = _Source(
        loadComicInfo: (_) async => const Res.error('New failure'),
      );
      final manager = SourceCheckManager();
      addTearDown(manager.dispose);
      var updates = 0;
      manager.addListener(() => updates++);
      final old = manager.check(oldSource, comicId: 'old');
      await entered.future;
      manager.clear(oldSource.key);
      final current = (await manager.check(replacement, comicId: 'new'))!;
      expect(await old, isNull);
      expect(current.error, contains('New failure'));
      final count = updates;
      lateDetails.complete(Res(_details('old')));
      await Future<void>.delayed(Duration.zero);
      expect(oldPages, 0);
      expect(manager.resultFor(replacement), same(current));
      expect(updates, count);
    },
  );
}
