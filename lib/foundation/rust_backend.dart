import 'dart:ffi';

import 'package:avif_native/avif_native.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:venera_edge/src/rust/frb_generated.dart';

typedef _FunctionAddress = Pointer<NativeFunction<Void Function()>>;
typedef _RegisterDecoder =
    Void Function(
      _FunctionAddress,
      _FunctionAddress,
      _FunctionAddress,
      _FunctionAddress,
    );

/// Use the same bundled AVIF decoder for Flutter frames and Rust image scripts.
Future<void> initRustBackend({ExternalLibrary? externalLibrary}) async {
  final library =
      externalLibrary ??
      await loadExternalLibrary(RustLib.kDefaultExternalLibraryLoaderConfig);
  await RustLib.init(externalLibrary: library);
  final register = library.ffiDynamicLibrary
      .lookupFunction<
        _RegisterDecoder,
        void Function(
          _FunctionAddress,
          _FunctionAddress,
          _FunctionAddress,
          _FunctionAddress,
        )
      >('venera_register_avif_decoder');
  final decoder = avifDecoderAddresses;
  register(
    Pointer.fromAddress(decoder.create),
    Pointer.fromAddress(decoder.next),
    Pointer.fromAddress(decoder.destroy),
    Pointer.fromAddress(decoder.free),
  );
}
