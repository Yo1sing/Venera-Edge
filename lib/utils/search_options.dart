import 'dart:convert';

import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/utils/translations.dart';

List<ComicSource> enabledSearchSources() {
  final keys = appdata.settings['searchSources'] as List?;
  final sources = keys == null
      ? ComicSource.all()
      : keys.whereType<String>().map(ComicSource.find).whereType<ComicSource>();
  return sources.where((source) => source.searchPageData != null).toList();
}

String searchOptionsSchema(List<SearchOptions> definitions) => jsonEncode([
  for (final option in definitions)
    [option.label, option.type, option.options.keys.toList()],
]);

List<String>? validatedSearchOptions(
  List<SearchOptions> definitions,
  List<String> values,
) {
  if (definitions.length != values.length) return null;
  final result = <String>[];
  for (var i = 0; i < definitions.length; i++) {
    final definition = definitions[i];
    final value = values[i];
    if (definition.type == 'multi-select') {
      try {
        final keys = jsonDecode(value);
        if (keys is! List ||
            keys.any(
              (key) => key is! String || !definition.options.containsKey(key),
            )) {
          return null;
        }
        final sorted = keys.cast<String>().toSet().toList()..sort();
        result.add(jsonEncode(sorted));
      } on FormatException {
        return null;
      }
    } else if (definition.options.containsKey(value) ||
        (value.isEmpty && definition.options.isEmpty)) {
      result.add(value);
    } else {
      return null;
    }
  }
  return result;
}

List<String> searchOptionLabels(
  List<SearchOptions> definitions,
  List<String> values,
  String sourceKey,
) {
  final labels = <String>[];
  for (var i = 0; i < definitions.length; i++) {
    final definition = definitions[i];
    String label(String key) => (definition.options[key] ?? key).ts(sourceKey);
    final value = values[i];
    final display = definition.type == 'multi-select'
        ? (jsonDecode(value) as List).cast<String>().map(label).join(', ')
        : label(value);
    if (display.isNotEmpty) {
      labels.add('${definition.label.ts(sourceKey)}: $display');
    }
  }
  return labels;
}

List<String> defaultSearchOptions(List<SearchOptions> definitions) =>
    definitions.map(_defaultValue).toList();

String _defaultValue(SearchOptions definition) {
  final value = definition.defaultValue;
  if (definition.type == 'multi-select') {
    return validatedSearchOptions([definition], [value])?.single ?? '[]';
  }
  if (definition.options.containsKey(value)) return value;
  // Script sources may supply a JSON-encoded string as their default.
  try {
    final decoded = jsonDecode(value);
    if (decoded is String && definition.options.containsKey(decoded)) {
      return decoded;
    }
  } on FormatException {
    // An unrecognized plain string falls back to the first available option.
  }
  return definition.options.keys.firstOrNull ?? '';
}
