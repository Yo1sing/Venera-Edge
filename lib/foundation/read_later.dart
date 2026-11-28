import 'package:flutter/foundation.dart';
import 'package:venera_edge/foundation/app.dart';
import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/foundation/comic_type.dart';
import 'package:venera_edge/src/rust/api/history.dart' show ComicKey;
import 'package:venera_edge/src/rust/api/read_later.dart' as backend;
import 'package:venera_edge/utils/data_sync.dart';

class ReadLaterComic extends Comic {
  final backend.ReadLaterEntry entry;
  ComicType get type => ComicType(entry.comicType);

  ReadLaterComic(this.entry)
    : super(
        entry.title,
        entry.cover,
        entry.id,
        entry.subtitle,
        entry.tags,
        entry.description,
        entry.sourceKey,
        null,
        null,
      );

  @override
  bool operator ==(Object other) =>
      other is ReadLaterComic && other.id == id && other.type == type;

  @override
  int get hashCode => Object.hash(id, type);
}

class ReadLaterManager with ChangeNotifier {
  ReadLaterManager._();
  static final _instance = ReadLaterManager._();
  factory ReadLaterManager() => _instance;
  backend.ReadLaterStore? _store;

  Future<void> init() async {
    _store = await backend.ReadLaterStore.open(
      path: '${App.dataPath}/read_later.db',
    );
    notifyListeners();
  }

  List<ReadLaterComic> getAll({String keyword = ''}) =>
      _store?.list(keyword: keyword).map(ReadLaterComic.new).toList() ?? [];

  ComicType _typeFor(Comic comic) =>
      comic is ReadLaterComic ? comic.type : ComicType.fromKey(comic.sourceKey);

  bool containsComic(Comic comic) =>
      _store?.contains(id: comic.id, comicType: _typeFor(comic).value) ?? false;

  bool toggle(Comic comic) {
    final type = _typeFor(comic);
    if (containsComic(comic)) {
      remove(comic.id, type);
      return false;
    }
    final entry = backend.ReadLaterEntry(
      id: comic.id,
      comicType: type.value,
      sourceKey: comic.sourceKey,
      title: comic.title,
      subtitle: comic.subtitle ?? '',
      cover: comic.cover,
      tags: comic.tags ?? const [],
      description: comic.description,
      addedAt: DateTime.now().millisecondsSinceEpoch,
    );
    _changed(_store!.add(entries: [entry]));
    return true;
  }

  void restore(Iterable<ReadLaterComic> comics) =>
      _changed(_store!.add(entries: [for (final comic in comics) comic.entry]));

  void remove(String id, ComicType type) => _changed(
    _store?.remove(
          keys: [ComicKey(id: id, comicType: type.value)],
        ) ??
        false,
  );

  void removeMany(Iterable<ReadLaterComic> comics) => _changed(
    _store!.remove(
      keys: [
        for (final comic in comics)
          ComicKey(id: comic.id, comicType: comic.type.value),
      ],
    ),
  );

  void _changed(bool changed) {
    if (changed) {
      notifyListeners();
      DataSync().onDataChanged();
    }
  }

  void notifyExternalChanges() => notifyListeners();

  void close() {
    _store?.close();
    _store?.dispose();
    _store = null;
  }
}
