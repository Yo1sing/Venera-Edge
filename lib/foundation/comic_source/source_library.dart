import 'package:venera_edge/foundation/appdata.dart';

class ComicSourceLibrary {
  final String id;
  final String name;
  final String url;
  final bool enabled;
  final int priority;
  final int? lastChecked;

  ComicSourceLibrary.fromJson(Map<String, dynamic> entry)
    : id = entry['id'] as String,
      name = entry['name'] as String,
      url = entry['url'] as String,
      enabled = entry['enabled'] as bool,
      priority = entry['priority'] as int,
      lastChecked = entry['lastChecked'] as int?;
}

class ComicSourceLibraryManager {
  static List<ComicSourceLibrary> all() => [
    for (final entry
        in appdata.settings['comicSourceLibraries'] as List? ?? const [])
      ComicSourceLibrary.fromJson(entry),
  ];

  static List<ComicSourceLibrary> enabled() =>
      all().where((library) => library.enabled).toList();

  static ComicSourceLibrary? find(String id) =>
      all().where((library) => library.id == id).firstOrNull;

  static ComicSourceLibrary? originFor(String key) {
    final id = appdata.settings['comicSourceProvenance']?[key]?['originId'];
    return id is String ? find(id) : null;
  }

  static Future<ComicSourceLibrary> add(String name, String url) async {
    await appdata.settings.editSourceLibrary({
      'action': 'add',
      'name': name,
      'url': url,
    });
    return all().firstWhere((entry) => entry.url == url.trim());
  }

  static Future<void> edit(
    String id, {
    String? name,
    String? url,
    bool? enabled,
  }) => appdata.settings.editSourceLibrary({
    'action': 'edit',
    'id': id,
    'name': name,
    'url': url,
    'enabled': enabled,
  });

  static Future<void> setEnabled(String id, bool enabled) =>
      edit(id, enabled: enabled);

  static Future<void> remove(String id) =>
      appdata.settings.editSourceLibrary({'action': 'remove', 'id': id});

  static Future<void> reorder(int oldIndex, int newIndex) async {
    if (oldIndex == newIndex) return;
    final rows = all();
    final moved = rows.removeAt(oldIndex);
    await appdata.settings.editSourceLibrary({
      'action': 'move',
      'id': moved.id,
      'before': rows.elementAtOrNull(newIndex)?.id,
    });
  }
}
