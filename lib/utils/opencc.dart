import 'package:flutter/widgets.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/src/rust/api/text.dart' as backend;

abstract class OpenCC {
  // Rust embeds the mapping table, so no asset loading is needed here.
  static Future<void> init() async {}

  static bool hasChineseSimplified(String text) =>
      backend.hasChineseSimplified(text: text);

  static bool hasChineseTraditional(String text) =>
      backend.hasChineseTraditional(text: text);

  static String simplifiedToTraditional(String text) =>
      backend.simplifiedToTraditional(text: text);

  static String traditionalToSimplified(String text) =>
      backend.traditionalToSimplified(text: text);
}

/// Makes the display preference available to comic labels in every route.
class ComicTextDisplay extends StatelessWidget {
  const ComicTextDisplay({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: appdata.settings,
    child: child,
    builder: (_, child) => _ComicTextPreference(
      simplified: appdata.settings['convertTraditionalToSimplified'] == true,
      child: child!,
    ),
  );
}

class _ComicTextPreference extends InheritedWidget {
  const _ComicTextPreference({required this.simplified, required super.child});

  final bool simplified;

  @override
  bool updateShouldNotify(_ComicTextPreference oldWidget) =>
      simplified != oldWidget.simplified;
}

extension ComicTextContext on BuildContext {
  /// Convert the visible label, leaving its source value available to actions.
  String comicText(String original) {
    final preference =
        dependOnInheritedWidgetOfExactType<_ComicTextPreference>();
    return preference?.simplified == true && original.isNotEmpty
        ? OpenCC.traditionalToSimplified(original)
        : original;
  }
}
