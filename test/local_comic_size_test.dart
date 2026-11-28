import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_edge/foundation/local.dart';

LocalComic comicAt(String path) => LocalComic.fromBackend({
  'id': 'comic',
  'title': 'Comic',
  'subtitle': '',
  'tags': <String>[],
  'directory': path,
  'chapters': null,
  'cover': 'cover.jpg',
  'comic_type': 0,
  'downloaded_chapters': <String>[],
  'created_at': 0,
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('disk size counts nested files in an ordinary directory', () async {
    final book = await Directory.systemTemp.createTemp('local_comic_size');
    addTearDown(() => book.delete(recursive: true));
    final chapter = await Directory('${book.path}/chapter').create();
    await File('${book.path}/cover.jpg').writeAsBytes([1, 2]);
    await File('${chapter.path}/page.png').writeAsBytes([3, 4, 5]);
    expect(await comicAt(book.path).diskSize, 5);

    await expectLater(
      comicAt('${book.path}/missing').diskSize,
      throwsA(isA<FileSystemException>()),
    );
  });

  test(
    'SAF sizes support large files and distinguish empty from unavailable',
    () async {
      const path = 'android://primary:library/book';
      const channel = MethodChannel('venera/local_library');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      int? bytes = 5 * 1024 * 1024 * 1024;
      var denied = false;
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'storageBytes');
        expect(call.arguments, path);
        if (denied) throw PlatformException(code: 'providerError');
        return bytes;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final comic = comicAt(path);
      expect(await comic.diskSize, bytes);
      bytes = 0;
      expect(await comic.diskSize, 0);
      bytes = null;
      await expectLater(comic.diskSize, throwsA(isA<FileSystemException>()));
      denied = true;
      await expectLater(comic.diskSize, throwsA(isA<PlatformException>()));
    },
  );
}
