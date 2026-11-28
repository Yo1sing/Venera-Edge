part of 'local.dart';

class LocalLibrary {
  LocalLibrary._(this._manager, this._notify);

  final LocalManager _manager;
  final void Function() _notify;
  backend.LocalStore get _store => _manager._store;

  List<({int id, String name})> get folders => [
    for (final folder in _store.categories())
      (id: folder.id, name: folder.name),
  ];

  void createFolder(String name) {
    _store.createCategory(name: name);
    _notify();
  }

  void renameFolder(int id, String name) {
    _store.renameCategory(id: id, name: name);
    _notify();
  }

  void deleteFolder(int id) {
    _store.deleteCategory(id: id);
    _notify();
  }

  void reorderFolders(List<int> ids) {
    _store.orderCategories(ids: ids);
    _notify();
  }

  List<ComicKey> _keys(List<(String, int)> comics) => [
    for (final (id, type) in comics) ComicKey(id: id, comicType: type),
  ];

  void move(List<(String, int)> comics, int? folder) {
    _store.moveComics(keys: _keys(comics), folder: folder);
    _notify();
  }

  void reorderComics(List<(String, int)> comics) {
    _store.orderComics(keys: _keys(comics));
    _notify();
  }
}
