import 'dart:io';

Future<void> deleteTempDirectory(Directory directory) async {
  for (var attempt = 0; ; attempt++) {
    try {
      await directory.delete(recursive: true);
      return;
    } on FileSystemException catch (error) {
      // Windows can briefly retain a sharing lock during native test teardown.
      if (!Platform.isWindows ||
          error.osError?.errorCode != 32 ||
          attempt >= 20) {
        rethrow;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }
}
