import 'dart:async';
import 'dart:collection';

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

    if (kDebugMode) {
      // ignore: avoid_print
      print(entry.format());
    }
  }

  /// The whole buffer as text, for the "copy diagnostics" button.
  String dump() => _entries.map((entry) => entry.format()).join('\n');

  void clear() => _entries.clear();
}

/// Shorthand used throughout the app.
final AppLog log = AppLog.instance;
