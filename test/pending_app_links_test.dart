import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:venera_edge/utils/pending_app_links.dart';

void main() {
  test(
    'buffers launch duplicates and accepts later visits to the same link',
    () async {
      final opened = <Uri>[];
      final first = Uri.parse('https://example.org/book/1');
      final second = Uri.parse('https://example.org/book/2');
      final queue = PendingAppLinks(opened.add, (error, _) => fail('$error'));
      queue.add(first);
      queue.add(first);
      queue.add(second);
      queue.add(first);
      await Future<void>.delayed(Duration.zero);
      expect(opened, isEmpty);
      queue.setReady(true);
      queue.setReady(true);
      await Future<void>.delayed(Duration.zero);
      expect(opened, [first, second, first]);
      queue.add(first);
      await Future<void>.delayed(Duration.zero);
      expect(opened, [first, second, first, first]);
    },
  );

  test(
    'relocking pauses pending dispatch; one bad link does not block later ones',
    () async {
      final first = Completer<void>();
      final opened = <String>[];
      final errors = <Object>[];
      final queue = PendingAppLinks((uri) async {
        opened.add(uri.path);
        if (uri.path == '/first') await first.future;
        if (uri.path == '/bad') throw StateError('broken handler');
      }, (error, _) => errors.add(error));
      queue.setReady(true);
      queue.add(Uri.parse('https://example.org/first'));
      queue.add(Uri.parse('https://example.org/first'));
      queue.add(Uri.parse('https://example.org/bad'));
      queue.add(Uri.parse('https://example.org/last'));
      queue.setReady(false);
      first.complete();
      await Future<void>.delayed(Duration.zero);
      expect(opened, ['/first']);
      queue.setReady(true);
      await Future<void>.delayed(Duration.zero);
      expect(opened, ['/first', '/bad', '/last']);
      expect(errors.single, isA<StateError>());
    },
  );

  test(
    'gallery page normalization preserves the source URL query and fragment',
    () {
      for (final (gallery, suffix, page) in [
        ('https://nhentai.net/g/123/', '7', 7),
        ('https://nhentai.net/g/123/', '07/', 7),
        ('https://e-hentai.org/g/987/ab1234/', '30', 30),
        ('https://exhentai.org/g/987/12345/', '3/', 3),
      ]) {
        const query = '?lang=en&x=one%20two#section';
        expect(comicLinkTarget(Uri.parse('$gallery$suffix$query')), (
          uri: Uri.parse('$gallery$query'),
          page: page,
        ));
      }
    },
  );

  test(
    'ordinary numeric IDs and non-gallery paths are passed through intact',
    () {
      for (final raw in [
        'https://example.org/g/123/7',
        'https://nhentai.net.other/g/123/7',
        'https://nhentai.net/g/123/',
        'https://e-hentai.org/g/123/456/?p=1',
        'https://nhentai.net/g/123/0',
        'https://nhentai.net/g/123/-3',
        'https://nhentai.net/g/123/0xA',
        'https://nhentai.net/g/123/99999999999999999999999',
        'https://nhentai.net/g/not-a-number/7',
        'https://nhentai.net/g/123//7/',
        'https://exhentai.org/comic/123/abc/7',
        'custom://nhentai.net/g/123/7',
      ]) {
        final uri = Uri.parse(raw);
        expect(comicLinkTarget(uri), (uri: uri, page: null), reason: raw);
      }
    },
  );
}
