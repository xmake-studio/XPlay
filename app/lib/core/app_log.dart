import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:xplay_core/xplay_core.dart';

enum LogLevel {
  debug('DEBUG'),
  info('INFO'),
  warn('WARN'),
  error('ERROR');

  const LogLevel(this.label);

  final String label;

  bool operator >=(LogLevel other) => index >= other.index;
}

@immutable
class LogEntry {
  const LogEntry({
    required this.at,
    required this.level,
    required this.tag,
    required this.message,
    this.error,
    this.stackTrace,
  });

  final DateTime at;
  final LogLevel level;
  final String tag;
  final String message;
  final Object? error;
  final StackTrace? stackTrace;

  String format() {
    final time = at.toLocal().toIso8601String().substring(11, 23);
    final buffer = StringBuffer('$time ${level.label.padRight(5)} [$tag] $message');
    if (error != null) buffer.write('\n    error: $error');
    if (stackTrace != null) buffer.write('\n$stackTrace');
    return buffer.toString();
  }

  @override
  String toString() => format();
}

/// Application log with an in-memory ring buffer.
///
/// Every user-facing error hint points at Settings > Diagnostics, so the app
/// must always have the recent history available without writing to disk on
/// every line. The buffer is capped, so memory stays flat during long sessions.
class AppLog {
  AppLog._();

  static final AppLog instance = AppLog._();

  static const int _capacity = 500;

  final Queue<LogEntry> _entries = Queue<LogEntry>();
  final StreamController<LogEntry> _controller =
      StreamController<LogEntry>.broadcast();

  /// Minimum level that is recorded. Debug is dropped in release builds.
  LogLevel minimumLevel = kReleaseMode ? LogLevel.info : LogLevel.debug;

  /// Recent entries, oldest first.
  List<LogEntry> get entries => List.unmodifiable(_entries);

  Stream<LogEntry> get stream => _controller.stream;

  void debug(String tag, String message) => _add(LogLevel.debug, tag, message);

  void info(String tag, String message) => _add(LogLevel.info, tag, message);

  void warn(String tag, String message, [Object? error]) =>
      _add(LogLevel.warn, tag, message, error);

  void error(
    String tag,
    String message, [
    Object? error,
    StackTrace? stackTrace,
  ]) =>
      _add(LogLevel.error, tag, message, error, stackTrace);

  /// Records a failure with its underlying cause, which is exactly the detail
  /// the user-facing message deliberately omits.
  void failure(String tag, XPlayFailure failure) => _add(
        LogLevel.error,
        tag,
        failure.toLogString(),
        failure.cause,
        failure.stackTrace,
      );

  void _add(
    LogLevel level,
    String tag,
    String message, [
    Object? error,
    StackTrace? stackTrace,
  ]) {
    if (!(level >= minimumLevel)) return;

    final entry = LogEntry(
      at: DateTime.now(),
      level: level,
      tag: tag,
      message: message,
      error: error,
      stackTrace: stackTrace,
    );

    _entries.addLast(entry);
    while (_entries.length > _capacity) {
      _entries.removeFirst();
    }
    if (!_controller.isClosed) _controller.add(entry);
    _writeToFile(entry);

    if (kDebugMode) {
      // ignore: avoid_print
      print(entry.format());
    }
  }

  /// The whole buffer as text, for the "copy diagnostics" button.
  String dump() => _entries.map((entry) => entry.format()).join('\n');

  void clear() => _entries.clear();

  // ------------------------------------------------------------- disk sink

  /// Open handle to the on-disk log, when one has been started.
  RandomAccessFile? _file;

  /// Where [startFileLogging] put the log, for the diagnostics screen to name.
  String? logFilePath;

  static const int _maxLogBytes = 2 * 1024 * 1024;

  /// Starts appending every entry to `xplay.log` in [directory].
  ///
  /// The ring buffer above lives in memory, which is exactly the wrong place
  /// for the last thing the app did before it died: a crash takes the evidence
  /// with it, and "it just closed" is all that is left to go on. Entries are
  /// written and flushed synchronously, because a buffered write is not on
  /// disk when the process is killed — and the line immediately before the
  /// crash is the one worth having.
  ///
  /// Failing to open the file is not worth failing to start over, so it is
  /// swallowed after being recorded in memory.
  void startFileLogging(String directory) {
    try {
      final dir = Directory(directory);
      if (!dir.existsSync()) dir.createSync(recursive: true);

      final path = '$directory${Platform.pathSeparator}xplay.log';
      final file = File(path);

      // One rotation, so a long-running install cannot grow the log without
      // limit while the previous session's tail stays available.
      if (file.existsSync() && file.lengthSync() > _maxLogBytes) {
        try {
          file.renameSync('$path.1');
        } on FileSystemException {
          file.writeAsStringSync('');
        }
      }

      _file = file.openSync(mode: FileMode.append);
      logFilePath = path;
      info('log', 'session started, logging to $path');
    } on FileSystemException catch (error) {
      _add(LogLevel.warn, 'log', 'could not open the log file', error);
    }
  }

  /// Closes the on-disk log. Used by tests; the app keeps it open for life.
  void stopFileLogging() {
    try {
      _file?.closeSync();
    } on FileSystemException {
      // Nothing useful to do while shutting down.
    }
    _file = null;
    logFilePath = null;
  }

  void _writeToFile(LogEntry entry) {
    final file = _file;
    if (file == null) return;
    try {
      file.writeStringSync('${entry.format()}\n');
      file.flushSync();
    } on FileSystemException {
      // A full or removed disk must not turn logging into the failure.
      _file = null;
    }
  }
}

/// Shorthand used throughout the app.
final AppLog log = AppLog.instance;
