import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:xplay_core/xplay_core.dart';

import '../core/app_log.dart';
import '../data/repositories/library_repository.dart';
import 'loudness_scanner.dart';

/// Where a scan has got to, for anything that wants to draw it.
@immutable
class LoudnessProgress {
  const LoudnessProgress({
    this.running = false,
    this.done = 0,
    this.total = 0,
    this.failed = 0,
  });

  final bool running;

  /// Files measured in this run, successfully or not.
  final int done;

  /// Files this run set out to measure.
  final int total;

  /// How many produced no usable number.
  final int failed;

  double get fraction => total <= 0 ? 0 : (done / total).clamp(0.0, 1.0);
}

/// Measures the library, one file at a time, in the background.
///
/// Deliberately not automatic on startup. Measuring means decoding, and
/// decoding ten thousand files is minutes of every core the machine has — that
/// is a thing to ask for, not a thing to discover happening. It is offered
/// where the loudness switch is, and in the library's own menu, and it can be
/// stopped: the results are per file, so a scan that is stopped half way keeps
/// everything it measured and picks up there next time.
class LoudnessService {
  LoudnessService({
    required LibraryRepository library,
    LoudnessScanner? scanner,
  })  : _library = library,
        _scanner = scanner ?? LoudnessScanner();

  static const String _tag = 'loudness';

  /// A batch small enough that the list is re-read as tracks arrive, rather
  /// than a snapshot of ten thousand rows held for an hour.
  static const int _batch = 50;

  final LibraryRepository _library;
  final LoudnessScanner _scanner;

  final ValueNotifier<LoudnessProgress> progress =
      ValueNotifier<LoudnessProgress>(const LoudnessProgress());

  bool _stopping = false;

  /// Whether this build can measure anything at all.
  Future<bool> get isSupported => _scanner.isSupported;

  /// Downloaded tracks with no measurement yet.
  int get pendingCount => _library.unmeasuredLoudnessCount();

  /// Measures everything that has not been measured.
  ///
  /// Returns when there is nothing left, or when [stop] was called. Calling it
  /// while a scan is already running does nothing rather than starting a
  /// second one: two decoders competing for the same cores would make both
  /// slower and neither would finish sooner.
  Future<void> scanAll() async {
    if (progress.value.running) return;
    if (!await _scanner.isSupported) {
      log.info(_tag, 'this backend cannot measure loudness; nothing to do');
      return;
    }

    _stopping = false;
    final total = _library.unmeasuredLoudnessCount();
    progress.value = LoudnessProgress(running: true, total: total);
    log.info(_tag, 'measuring $total track(s)');

    var done = 0;
    var failed = 0;
    try {
      while (!_stopping) {
        final batch = _library.tracksNeedingLoudnessScan(limit: _batch);
        if (batch.isEmpty) break;

        // Guards against a file that cannot be measured being handed back for
        // ever: a batch where nothing was recorded would be the same batch
        // next time round.
        var recorded = 0;
        for (final track in batch) {
          if (_stopping) break;
          if (await _measure(track)) {
            recorded++;
          } else {
            failed++;
          }
          done++;
          progress.value = LoudnessProgress(
            running: true,
            done: done,
            total: total < done ? done : total,
            failed: failed,
          );
          // A breath between files. The scan is the least important thing the
          // app is doing, and it is competing with the decoder that is
          // actually playing music.
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        if (recorded == 0) {
          log.warn(_tag, 'nothing in the last batch could be measured');
          break;
        }
      }
    } finally {
      progress.value = LoudnessProgress(
        done: done,
        total: total,
        failed: failed,
      );
      log.info(_tag, 'measured $done track(s), $failed without a number');
    }
  }

  /// Measures one track, and stores what it found. True when a number landed.
  Future<bool> _measure(Track track) async {
    final path = _library.audioPath(track);
    if (path == null) {
      // No file where the row says there is one. Recorded as an implausible
      // loudness rather than left null, or the scan hands it back next time
      // and every time after that.
      _library.setLoudness(track.id, lufs: Loudness.implausiblyQuietLufs);
      return false;
    }

    final measured = await _scanner.measure(path);
    if (measured == null) {
      _library.setLoudness(track.id, lufs: Loudness.implausiblyQuietLufs);
      return false;
    }

    _library.setLoudness(
      track.id,
      lufs: measured.lufs,
      peak: measured.peak,
    );
    log.debug(_tag, '${track.title}: $measured');
    return true;
  }

  /// Asks a running scan to stop after the file it is on.
  void stop() => _stopping = true;

  Future<void> dispose() async {
    _stopping = true;
    progress.dispose();
    await _scanner.dispose();
  }
}
