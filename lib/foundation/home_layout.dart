class HomeLayout {
  static const titles = {
    'search': 'Search',
    'sync': 'Data Sync',
    'random': 'Random comic',
    'history': 'History',
    'readLater': 'Read later',
    'statistics': 'Reading statistics',
    'local': 'Local',
    'updates': 'Follow Updates',
    'sources': 'Comic Source',
    'images': 'Image Favorites',
  };

  final order = <String>[];
  final hidden = <String>{};
  final folders = <String, String>{};
  bool compact = false;

  HomeLayout.fromJson(Object? value) {
    final data = value is Map ? value : const {};
    compact = data['compact'] == true;
    final savedFolders = data['folders'];
    if (savedFolders is Map) {
      for (final entry in savedFolders.entries) {
        final name = entry.value;
        if (name is String && name.isNotEmpty && entry.key == 'folder:$name') {
          folders['folder:$name'] = name;
        }
      }
    }

    final valid = {...titles.keys, ...folders.keys};
    final savedOrder = data['order'];
    order.addAll({
      if (savedOrder is List)
        ...savedOrder.whereType<String>().where(valid.contains),
      ...titles.keys,
      ...folders.keys,
    });
    final savedHidden = data['hidden'];
    if (savedHidden is List) {
      hidden.addAll(savedHidden.whereType<String>().where(valid.contains));
    }
  }

  String title(String id) => folders[id] ?? titles[id] ?? id;

  void addFolder(String name) {
    if (name.isEmpty) return;
    final id = 'folder:$name';
    folders[id] = name;
    if (!order.contains(id)) order.add(id);
    hidden.remove(id);
  }

  void removeFolder(String id) {
    if (folders.remove(id) == null) return;
    order.remove(id);
    hidden.remove(id);
  }

  void move(String id, String to) {
    final destination = order.indexOf(to);
    if (id == to || destination < 0 || !order.remove(id)) return;
    order.insert(destination, id);
  }

  Map<String, dynamic> toJson() => {
    'compact': compact,
    'folders': Map.of(folders),
    'order': List.of(order),
    'hidden': hidden.toList(),
  };
}
