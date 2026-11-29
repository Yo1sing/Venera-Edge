import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_edge/foundation/app.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/foundation/reader_orientation.dart';
import 'package:venera_edge/src/rust/frb_generated.dart';

void main() {
  final library = Platform.environment['VENERA_BACKEND_LIBRARY'];
  if (library == null) {
    test('reader orientation', () {}, skip: 'Set VENERA_BACKEND_LIBRARY');
    return;
  }
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('venera/method_channel');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final requests = <Object>[];
  const entryDisplay = 9; // Android reverse portrait.
  var display = entryDisplay;
  var requested = -1; // Android's original, unrestricted policy.
  Completer<void>? blockCapture;
  late final Directory root;

  setUpAll(() async {
    await RustLib.init(externalLibrary: ExternalLibrary.open(library));
    root = await Directory.systemTemp.createTemp('venera-orientation-');
    App.dataPath = App.cachePath = root.path;
    await appdata.init();
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'getReaderOrientation':
          if (blockCapture case final block?) await block.future;
          return {
            'requested': requested,
            'display': display,
            'mode': switch (requested) {
              12 => 'portrait',
              11 => 'landscape',
              _ => 'automatic',
            },
          };
        case 'setReaderOrientation':
          final value = call.arguments as Object;
          requests.add(value);
          requested = switch (value) {
            'automatic' => 13,
            'portrait' => 12,
            'landscape' => 11,
            int original => original,
            _ => throw StateError('Invalid orientation: $value'),
          };
          return null;
        default:
          throw StateError(call.method);
      }
    });
  });

  tearDownAll(() async {
    messenger.setMockMethodCallHandler(channel, null);
    await appdata.flushSaves();
    RustLib.dispose();
    await root.delete(recursive: true);
  });

  setUp(() {
    requests.clear();
    requested = -1;
    display = entryDisplay;
    blockCapture = null;
  });

  Future<void> waitForRestore(int expected) async {
    for (var i = 0; requested != expected && i < 60; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    expect(requested, expected);
  }

  void behavior(ReaderOrientationBehavior behavior) {
    appdata.settings[ReaderOrientationBehavior.settingKey] = behavior.name;
  }

  test(
    'keep preserves the lock and session restores the exact starting policy',
    () async {
      behavior(ReaderOrientationBehavior.keepAfterExit);
      final first = ReaderOrientationSession('source', 'comic');
      await first.open();
      await first.rotate();
      await first.rotate();
      await first.close();
      expect(requests, ['portrait', 'landscape']);

      display = 8; // Reverse landscape on entry to the next reader.
      behavior(ReaderOrientationBehavior.sessionOnly);
      final second = ReaderOrientationSession('source', 'second');
      await second.open();
      expect(second.mode, ReaderOrientationMode.landscape);
      await second.rotate();
      expect(second.mode, ReaderOrientationMode.automatic);
      display = 1;
      await second.close();
      expect(requested, 8);
      await Future<void>.delayed(const Duration(milliseconds: 245));
      expect(requested, 8); // Android is still rotating back.
      display = 8;
      await waitForRestore(
        11,
      ); // Previous landscape lock, not forced automatic.
    },
  );

  test(
    'a queued exit and the next reader cannot leave a stale orientation lock',
    () async {
      behavior(ReaderOrientationBehavior.sessionOnly);
      final first = ReaderOrientationSession('source', 'comic');
      blockCapture = Completer<void>();
      final open = first.open();
      final rotate = first.rotate();
      final leave = first.close();
      await Future<void>.delayed(Duration.zero);
      expect(requests, isEmpty);
      blockCapture!.complete();
      await Future.wait([open, rotate, leave]);
      expect(requests, ['portrait', entryDisplay]);

      final next = ReaderOrientationSession('source', 'other');
      await next.open();
      expect(requested, -1);
      await next.rotate();
      await Future<void>.delayed(const Duration(milliseconds: 275));
      expect(requested, 12); // No late release from the first session.
      final replacement = ReaderOrientationSession('another', 'replacement');
      await replacement.open();
      await replacement.rotate();
      await next.close();
      expect(requested, 12); // Flutter disposed the outgoing route last.
      await replacement.close();
      await waitForRestore(-1);
    },
  );

  test(
    'a stacked reader restores the previous reader and its controls',
    () async {
      behavior(ReaderOrientationBehavior.sessionOnly);
      final original = ReaderOrientationSession('source', 'first');
      await original.open();
      await original.rotate();
      final linked = ReaderOrientationSession('source', 'linked');
      await linked.open();
      await linked.rotate();
      await linked.rotate();
      expect(requested, 11);
      await linked.close();
      expect(requested, 12);
      await original.rotate();
      expect(requested, 11);
      await original.close();
      await waitForRestore(-1);
    },
  );

  test(
    'remembers different comics, reloads local records, and switches to shared memory',
    () async {
      behavior(ReaderOrientationBehavior.rememberPerComic);
      final first = ReaderOrientationSession('A', 'comic');
      await first.open();
      await first.rotate();
      await first.rotate();
      await first.close();
      final other = ReaderOrientationSession('B', 'comic');
      await other.open();
      expect(other.mode, ReaderOrientationMode.automatic);
      await other.rotate();
      await other.close();
      await waitForRestore(-1);
      await appdata.saveData(false);
      await appdata.flushSaves();
      await appdata.doInit();

      final reopened = ReaderOrientationSession('A', 'comic');
      await reopened.open();
      expect(reopened.mode, ReaderOrientationMode.landscape);
      await reopened.close();
      final reopenedOther = ReaderOrientationSession('B', 'comic');
      await reopenedOther.open();
      expect(reopenedOther.mode, ReaderOrientationMode.portrait);
      behavior(ReaderOrientationBehavior.rememberGlobally);
      await reopenedOther.changeBehavior();
      await reopenedOther.close();
      await waitForRestore(-1);
      await appdata.saveData(false);
      await appdata.flushSaves();
      await appdata.doInit();
      final third = ReaderOrientationSession('C', 'unseen');
      await third.open();
      expect(third.mode, ReaderOrientationMode.portrait);
      await third.close();
      await waitForRestore(-1);
    },
  );
}
