import 'dart:async';
import 'dart:io';

import 'package:xplay_core/xplay_core.dart';

import '../core/app_log.dart';

/// Lets a caller cancel an in-flight download.
class CancellationToken {
  bool _cancelled = false;

  bool get isCancelled => _cancelled;

  void cancel() => _cancelled = true;

  /// Throws if cancellation was requested. Checked at every chunk boundary.
  void throwIfCancelled() {
    if (_cancelled) throw const CancelledFailure(what: 'The download');
  }
}

/// Progress of a running transfer.
class DownloadProgress {
  const DownloadProgress({
    required this.bytesDone,
    required this.bytesTotal,
    required this.bytesPerSecond,
  });

  final int bytesDone;
  final int bytesTotal;
  final int bytesPerSecond;

  double? get fraction =>
      bytesTotal <= 0 ? null : (bytesDone / bytesTotal).clamp(0.0, 1.0);

  Duration? get remaining {
    if (bytesTotal <= 0 || bytesPerSecond <= 0) return null;
    final left = bytesTotal - bytesDone;
    return Duration(seconds: (left / bytesPerSecond).round());
  }
}

/// Writes a stream of bytes to a file, reporting progress.
///
/// The bytes come from the source adapter rather than from a URL fetched here:
/// providers have their own rules for reading their own URLs, and a generic
/// GET gets them wrong. This class owns only what is common to every download
/// — buffering to a `.part` file, progress, cancellation and mapping disk
/// errors to something readable.
///
/// Writing to `.part` and never touching the destination until the transfer
/// finishes means a killed app cannot leave a truncated file that looks
/// playable.
class FileDownloader {
  FileDownloader();

  static const String _tag = 'download';

  /// How often progress is reported, so a callback does not fire per packet.
  static const Duration _progressInterval = Duration(milliseconds: 250);

  /// Consumes [bytes], writing to [partialPath]. Returns the bytes written.
  ///
  /// Any existing partial file is discarded: the source streams from the
  /// start, so there is nothing to resume onto. Mid-transfer recovery is the
  /// source's job — the YouTube adapter, for one, retries and refreshes its
  /// URL internally without the transfer ever failing up here.
  Future<int> save({
    required Stream<List<int>> bytes,
    required String partialPath,
    required void Function(DownloadProgress progress) onProgress,
    CancellationToken? cancellation,
    int expectedBytes = 0,
  }) async {
    final token = cancellation ?? CancellationToken();
    final file = File(partialPath);

    await file.parent.create(recursive: true);
    if (file.existsSync()) await file.delete();

    final sink = file.openWrite();

    var written = 0;
    var lastReport = DateTime.now();
    var lastReportedBytes = 0;

    try {
      await for (final chunk in bytes) {
        token.throwIfCancelled();
        sink.add(chunk);
        written += chunk.length;

        final now = DateTime.now();
        final elapsed = now.difference(lastReport);
        if (elapsed >= _progressInterval) {
          final rate = elapsed.inMilliseconds <= 0
              ? 0
              : ((written - lastReportedBytes) * 1000) ~/ elapsed.inMilliseconds;
          onProgress(
            DownloadProgress(
              bytesDone: written,
              bytesTotal: expectedBytes,
              bytesPerSecond: rate,
            ),
          );
          lastReport = now;
          lastReportedBytes = written;
        }
      }
    } on CancelledFailure {
      await _closeQuietly(sink);
      rethrow;
    } on XPlayFailure {
      await _closeQuietly(sink);
      rethrow;
    } on FileSystemException catch (error, stackTrace) {
      await _closeQuietly(sink);
      throw _mapWriteError(error, stackTrace);
    } on SocketException catch (error, stackTrace) {
      await _closeQuietly(sink);
      throw NetworkFailure.offline(cause: error, stackTrace: stackTrace);
    } catch (error, stackTrace) {
      await _closeQuietly(sink);
      log.error(_tag, 'transfer failed after $written bytes', error, stackTrace);
      throw NetworkFailure.timeout(
        what: 'The download',
        cause: error,
        stackTrace: stackTrace,
      );
    }

    await sink.flush();
    await sink.close();

    onProgress(
      DownloadProgress(
        bytesDone: written,
        bytesTotal: written,
        bytesPerSecond: 0,
      ),
    );

    if (written == 0) {
      throw NetworkFailure.timeout(
        what: 'The download',
        cause: 'the source produced no data',
      );
    }

    // Guard against a silently truncated transfer. A small shortfall is
    // tolerated because reported sizes are occasionally a few bytes out.
    if (expectedBytes > 0 && written < expectedBytes * 0.98) {
      throw NetworkFailure.timeout(
        what: 'The download',
        cause: 'expected $expectedBytes bytes, received $written',
      );
    }

    return written;
  }

  static Future<void> _closeQuietly(IOSink sink) async {
    try {
      await sink.close();
    } on Object {
      // Already failing; a close error would only mask the real cause.
    }
  }

  static XPlayFailure _mapWriteError(
    FileSystemException error,
    StackTrace stackTrace,
  ) {
    final code = error.osError?.errorCode;
    // Windows ERROR_DISK_FULL (112) / ERROR_HANDLE_DISK_FULL (39); ENOSPC (28).
    if (code == 112 || code == 39 || code == 28) {
      return StorageFailure.diskFull(neededBytes: 0, availableBytes: 0);
    }
    // Windows ERROR_ACCESS_DENIED (5); EACCES (13) / EPERM (1).
    if (code == 5 || code == 13 || code == 1) {
      return StorageFailure.permissionDenied(path: error.path ?? 'unknown');
    }
    return StorageFailure.io(
      operation: 'save the downloaded audio',
      cause: error,
      stackTrace: stackTrace,
    );
  }
}
