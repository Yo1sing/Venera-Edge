import 'package:material_ui/material_ui.dart';
import 'package:venera_edge/foundation/appdata.dart';

/// Shares resolved colors and sizing with every reader, including the waterfall.
class ReaderAppearance extends InheritedWidget {
  const ReaderAppearance._({
    required this.background,
    required this.nightOverlay,
    required this.margin,
    required this.limitImageWidth,
    required super.child,
  });

  final Color background;
  final Color? nightOverlay;

  /// Null uses the normal layout. Zero explicitly requests the full viewport.
  final double? margin;
  final bool limitImageWidth;

  factory ReaderAppearance.fromSettings({
    required BuildContext context,
    required String comicId,
    required String sourceKey,
    required Widget child,
  }) {
    dynamic setting(String key) =>
        appdata.settings.getReaderSetting(comicId, sourceKey, key);
    final background = switch (setting('readerBackground')) {
      'white' => Colors.white,
      'gray' => const Color(0xffd0d0d0),
      'black' => Colors.black,
      'sepia' => const Color(0xfff1e4c3),
      _ => Theme.of(context).scaffoldBackgroundColor,
    };
    final filter = switch (setting('readerNightMode')) {
      'warm' => Colors.orange,
      'dark' => Colors.black,
      'red' => Colors.red,
      _ => null,
    };
    return ReaderAppearance._(
      background: background,
      nightOverlay: filter?.withValues(
        alpha: (setting('readerNightModeIntensity') as num).toDouble(),
      ),
      margin: setting('readerPageMarginEnabled') == true
          ? (setting('readerPageMarginPercent') as num) / 100
          : null,
      limitImageWidth: setting('limitImageWidth') == true,
      child: child,
    );
  }

  static ReaderAppearance of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<ReaderAppearance>()!;

  @override
  bool updateShouldNotify(ReaderAppearance oldWidget) =>
      background != oldWidget.background ||
      nightOverlay != oldWidget.nightOverlay ||
      margin != oldWidget.margin ||
      limitImageWidth != oldWidget.limitImageWidth;
}
