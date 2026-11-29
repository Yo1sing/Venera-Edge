import 'package:flutter_test/flutter_test.dart';
import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/utils/chapter_navigation.dart';
import 'package:venera_edge/utils/chapter_order.dart';
import 'package:venera_edge/utils/chapter_visibility.dart';

void main() {
  const chapters = ComicChapters.grouped({
    'Empty': {},
    'Main': {
      'https://example.org/b': '第2话',
      'https://example.org/c': '第3话',
      'https://example.org/a': 'Chapter 2',
    },
    'Extras': {
      'https://example.org/a': ' chapter   2 ',
      'https://example.org/b': 'Extra',
    },
  });

  test('directory keeps original indexes and filters eligibility first', () {
    expect(ChapterVisibility.grouped(chapters, hideDuplicates: true), [
      <int>[],
      [0, 1, 2],
      [1],
    ]);
    expect(
      ChapterVisibility.flat(
        chapters,
        hideDuplicates: true,
        allowed: {2, 4, 5},
      ),
      [1, 3, 4],
    );
    expect(ChapterVisibility.flat(chapters, hideDuplicates: false), [
      0,
      1,
      2,
      3,
      4,
    ]);
    expect(ChapterOrder.titleAscending.apply([0, 1, 2], chapters.titles), [
      0,
      2,
      1,
    ]);
    expect(ChapterOrder.titleDescending.apply([0, 1, 2], chapters.titles), [
      1,
      0,
      2,
    ]);
    expect(ChapterOrder.reverse.apply([0, 1, 2], chapters.titles), [2, 1, 0]);
  });

  test('manual movement stays in the group and skips unavailable chapters', () {
    final group = ChapterNavigation.groupRange(chapters, 3);
    expect(group, (first: 1, last: 3, name: 'Main'));
    expect(
      ChapterNavigation.adjacent(
        group,
        3,
        forward: true,
        descending: true,
        available: {1, 3, 4},
      ),
      1,
    );
    expect(
      ChapterNavigation.adjacent(group, 3, forward: true, descending: false),
      isNull,
    );
    expect(
      ChapterNavigation.adjacent(group, 1, forward: false, descending: true),
      2,
    );
  });

  test(
    'automatic order accepts only unambiguous neighbours from the same group',
    () {
      ChapterNavigation? parse(int current, Object? previous, Object? next) =>
          ChapterNavigation.fromLinks(chapters, current, {
            'previous': previous,
            'next': next,
          });
      final descending = parse(
        2,
        'https://example.org/a',
        'https://example.org/b/#page',
      )!;
      expect((descending.previous, descending.next), (3, 1));
      expect(descending.descendingFrom(2), true);
      final last = parse(1, 'https://example.org/c', null)!;
      expect(last.next, isNull);
      expect(last.descendingFrom(1), true);
      final nonSequential = parse(1, null, 'https://example.org/a')!;
      expect(nonSequential.next, 3);
      expect(nonSequential.descendingFrom(1), isNull);
      expect(parse(4, null, 'https://example.org/c'), isNull);
      expect(
        parse(2, 'https://example.org/a', 'https://example.org/a'),
        isNull,
      );
      expect(parse(2, 'https://example.org/c', null), isNull);
      expect(parse(2, '/a', null), isNull);
      expect(parse(2, null, null), isNull);
      expect(
        ChapterNavigation.fromLinks(chapters, 2, {
          'next': 'https://example.org/a',
        }),
        isNull,
      );
      const ambiguous = ComicChapters({
        'https://example.org/a': 'A',
        'https://example.org/b': 'B',
        'https://example.org/b/': 'B mirror',
      });
      expect(
        ChapterNavigation.fromLinks(ambiguous, 1, {
          'previous': null,
          'next': 'https://example.org/b',
        }),
        isNull,
      );
    },
  );
}
