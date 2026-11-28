import 'package:venera_edge/foundation/comic_source/comic_source.dart';

class ComicType {
  final int value;

  const ComicType(this.value);

  @override
  bool operator ==(Object other) => other is ComicType && other.value == value;

  @override
  int get hashCode => value.hashCode;

  String get sourceKey {
    if(this == local) {
      return "local";
    } else {
      return comicSource?.key ?? "Unknown:$value";
    }
  }

  ComicSource? get comicSource {
    if(this == local) {
      return null;
    } else {
      return ComicSource.fromIntKey(value);
    }
  }

  static const local = ComicType(0);

  factory ComicType.fromKey(String key) {
    if(key == "local") {
      return local;
    }
    if (key.startsWith('Unknown:')) {
      final value = int.tryParse(key.substring(8));
      if (value != null) return ComicType(value);
    }
    return ComicType(key.hashCode);
  }
}
