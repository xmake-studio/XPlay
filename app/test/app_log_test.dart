import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/core/app_log.dart';

void main() {
  group('the on-disk log', () {
    late Directory dir;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('xplay-log-test');
      log.clear();
    });

    tearDown(() {
      log.stopFileLogging();
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });

    File logFile() => File('${dir.path}${Platform.pathSeparator}xplay.log');

    /// The point of the file is to outlive the process. A buffered write is
    /// not on disk when the process is killed, so the line before a crash —
    /// the only one that matters — has to be readable without a clean close.
    test('is readable immediately, without closing the file', () {
      log.startFileLogging(dir.path);
      log.error('crashy', 'the last thing that happened');

      expect(logFile().readAsStringSync(), contains('the last thing that '
          'happened'));
    });

    test('records the level and the tag', () {
      log.startFileLogging(dir.path);
      log.warn('player', 'something odd');

      final text = logFile().readAsStringSync();
      expect(text, contains('WARN'));
      expect(text, contains('[player]'));
    });

    test('keeps the error and its stack trace', () {
      log.startFileLogging(dir.path);
      log.error('boot', 'failed', StateError('bad'), StackTrace.current);

      final text = logFile().readAsStringSync();
      expect(text, contains('Bad state: bad'));
      expect(text, contains('app_log_test.dart'));
    });

    test('appends across sessions rather than truncating', () {
      log.startFileLogging(dir.path);
      log.info('one', 'first session');
      log.stopFileLogging();

      log.startFileLogging(dir.path);
      log.info('two', 'second session');

      final text = logFile().readAsStringSync();
      expect(text, contains('first session'));
      expect(text, contains('second session'));
    });

    test('names the file it is writing to', () {
      log.startFileLogging(dir.path);
      expect(log.logFilePath, endsWith('xplay.log'));
    });

    test('a directory that cannot be used does not stop the app', () {
      final missing = '${dir.path}${Platform.pathSeparator}made'
          '${Platform.pathSeparator}up';
      expect(() => log.startFileLogging(missing), returnsNormally);
    });

    test('logging without a file still fills the in-memory buffer', () {
      log.info('nofile', 'still recorded');
      expect(log.dump(), contains('still recorded'));
    });
  });
}
