import 'dart:io';
import 'dart:ui';

import 'package:flutter/services.dart';
import 'package:venera_edge/utils/file_type.dart';
import 'package:venera_edge/utils/image_codec.dart';

Future<void> writeImageToClipboard(Uint8List imageBytes) async {
  const channel = MethodChannel("venera/clipboard");
  if (!(Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
    throw UnsupportedError("Clipboard image is not supported on this platform");
  }
  if (Platform.isMacOS && detectFileType(imageBytes).mime != 'image/avif') {
    await channel.invokeMethod('writeImageToClipboard', {'data': imageBytes});
    return;
  }
  final codec = await decodeImageBytes(imageBytes);
  FrameInfo? frame;
  try {
    frame = await codec.getNextFrame();
    final image = frame.image;
    final bytes = await image.toByteData(
      format: Platform.isMacOS
          ? ImageByteFormat.png
          : ImageByteFormat.rawStraightRgba,
    );
    if (bytes == null) {
      throw StateError('Could not read clipboard image pixels');
    }
    await channel.invokeMethod('writeImageToClipboard', {
      'width': image.width,
      'height': image.height,
      'data': Uint8List.sublistView(bytes),
    });
  } finally {
    frame?.image.dispose();
    codec.dispose();
  }
}
