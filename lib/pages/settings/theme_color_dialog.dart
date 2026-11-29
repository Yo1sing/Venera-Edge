import 'package:material_ui/material_ui.dart';
import 'package:venera_edge/utils/translations.dart';

String themeColorHex(Color color) =>
    '#${(color.toARGB32() & 0xffffff).toRadixString(16).padLeft(6, '0').toUpperCase()}';

Color? _parseHex(String input) {
  final hex = input.trim().replaceFirst(RegExp(r'^#'), '');
  if (!RegExp(r'^[0-9a-fA-F]{6}$').hasMatch(hex)) return null;
  return Color(0xff000000 | int.parse(hex, radix: 16));
}

class ThemeColorDialog extends StatefulWidget {
  const ThemeColorDialog({super.key, required this.initialColor});
  final Color initialColor;

  @override
  State<ThemeColorDialog> createState() => _ThemeColorDialogState();
}

class _ThemeColorDialogState extends State<ThemeColorDialog> {
  late Color color = widget.initialColor;
  late final hex = TextEditingController(text: themeColorHex(color));
  bool valid = true;

  @override
  void dispose() {
    hex.dispose();
    super.dispose();
  }

  void setChannel(int shift, double value) {
    setState(() {
      color = Color(
        (color.toARGB32() & ~(255 << shift)) | (value.round() << shift),
      );
      hex.text = themeColorHex(color);
      valid = true;
    });
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      scrollable: true,
      title: Text('Custom theme color'.tl),
      content: SizedBox(
        width: 340,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                CircleAvatar(radius: 16, backgroundColor: color),
                const SizedBox(width: 12),
                Expanded(
                  child: TextField(
                    controller: hex,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: InputDecoration(
                      labelText: 'HEX',
                      hintText: '#2196F3',
                      errorText: valid
                          ? null
                          : 'Enter a six-digit HEX color'.tl,
                    ),
                    onChanged: (value) => setState(() {
                      final parsed = _parseHex(value);
                      valid = parsed != null;
                      if (parsed != null) color = parsed;
                    }),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            for (final (label, shift) in [('R', 16), ('G', 8), ('B', 0)])
              _channel(label, shift),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text('Cancel'.tl),
        ),
        FilledButton(
          onPressed: valid ? () => Navigator.pop(context, color) : null,
          child: Text('Apply'.tl),
        ),
      ],
    );
  }

  Widget _channel(String label, int shift) {
    final value = (color.toARGB32() >> shift) & 255;
    return Row(
      children: [
        Text(label),
        Expanded(
          child: Semantics(
            label: label,
            child: Slider(
              value: value.toDouble(),
              max: 255,
              divisions: 255,
              label: '$value',
              onChanged: (next) => setChannel(shift, next),
            ),
          ),
        ),
        SizedBox(width: 32, child: Text('$value', textAlign: TextAlign.end)),
      ],
    );
  }
}
