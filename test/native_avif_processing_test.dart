import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_edge/foundation/rust_backend.dart';
import 'package:venera_edge/utils/image.dart';

import 'support/avif_fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final path = Platform.environment['VENERA_BACKEND_LIBRARY'];
  if (path == null) {
    test(
      'Rust AVIF image processing',
      () {},
      skip: 'Set VENERA_BACKEND_LIBRARY',
    );
    return;
  }
  setUpAll(() => initRustBackend(externalLibrary: ExternalLibrary.open(path)));

  test(
    'image scripts crop AVIF pixels with transparency and recover from a bad page',
    () async {
      const crop =
          'function modifyImage(i) { return i.copyRange(0, 0, 3, 1); }';
      await expectLater(
        modifyImageWithScript(Uint8List.sublistView(opaqueAvif(), 0, 40), crop),
        throwsA(anything),
      );
      for (final (input, firstPixel) in [
        (alphaAvif(), [100, 50, 20, 128]),
        (animatedAvif(), [220, 40, 20, 255]),
      ]) {
        final result = await modifyImageWithScript(input, crop);
        final codec = await ui.instantiateImageCodec(result);
        final frame = await codec.getNextFrame();
        try {
          expect((frame.image.width, frame.image.height), (3, 1));
          final pixels = (await frame.image.toByteData())!.buffer.asUint8List();
          expect(pixels.take(4), firstPixel);
          if (firstPixel.last == 128) expect(pixels[11], 0);
        } finally {
          frame.image.dispose();
          codec.dispose();
        }
      }
    },
  );
}
