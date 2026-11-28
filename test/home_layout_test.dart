import 'package:flutter_test/flutter_test.dart';
import 'package:venera_edge/foundation/home_layout.dart';

void main() {
  test('empty layouts include the three reading modules in Prime order', () {
    for (final data in [
      null,
      {},
      {'order': false, 'hidden': 42},
    ]) {
      final layout = HomeLayout.fromJson(data);
      expect(layout.order, [
        'search',
        'sync',
        'random',
        'history',
        'readLater',
        'statistics',
        'local',
        'updates',
        'sources',
        'images',
      ]);
      expect(layout.hidden, isEmpty);
      expect(layout.compact, isFalse);
    }
  });

  test(
    'imported modules retain their positions and visibility until moved',
    () {
      final layout = HomeLayout.fromJson({
        'order': [
          'history',
          'statistics',
          'search',
          'search',
          'invalid',
          1,
          'readLater',
          'sync',
        ],
        'hidden': ['statistics', 'local', 'invalid', 1],
      });
      expect(layout.order, [
        'history',
        'statistics',
        'search',
        'readLater',
        'sync',
        'random',
        'local',
        'updates',
        'sources',
        'images',
      ]);
      expect(layout.hidden, {'local', 'statistics'});
      layout.move('readLater', 'history');
      expect(layout.order.take(3), ['readLater', 'history', 'statistics']);
      expect(HomeLayout.fromJson(layout.toJson()).toJson(), layout.toJson());
    },
  );

  test('old customized homes append the new modules after existing items', () {
    final layout = HomeLayout.fromJson({
      'order': [
        'images',
        'search',
        'updates',
        'local',
        'history',
        'sources',
        'sync',
      ],
      'hidden': ['search'],
    });
    expect(layout.order.sublist(7), ['random', 'readLater', 'statistics']);
    expect(layout.order.first, 'images');
    expect(layout.hidden, {'search'});
  });

  test(
    'adding an existing folder reveals it and removing it cleans its layout entries',
    () {
      final layout = HomeLayout.fromJson({
        'compact': true,
        'folders': {
          'folder:我的收藏': '我的收藏',
          'folder:mismatch': 'another',
          'folder:': '',
        },
        'order': ['folder:我的收藏', 'folder:absent'],
        'hidden': ['folder:我的收藏', 'folder:mismatch'],
      });
      expect(layout.compact, isTrue);
      expect(layout.hidden, {'folder:我的收藏'});
      layout.addFolder('我的收藏');
      expect(layout.hidden, isEmpty);
      expect(layout.order.where((id) => id == 'folder:我的收藏'), hasLength(1));
      expect(layout.folders, {'folder:我的收藏': '我的收藏'});
      layout.addFolder('New');
      expect(layout.order.last, 'folder:New');
      layout.hidden.add('folder:New');
      layout.removeFolder('folder:New');
      expect(layout.hidden, isEmpty);
      expect(layout.order, isNot(contains('folder:New')));
      expect(layout.folders, isNot(contains('folder:New')));
    },
  );
}
