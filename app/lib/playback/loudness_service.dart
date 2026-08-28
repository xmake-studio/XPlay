import 'dart:async';
import 'dart:io';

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

/// Measures the library in the background, several files at a time.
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
    LoudnessScanner Function()? newScanner,
    int? concurrency,
  })  : _library = library,
        _newScanner = newScanner ?? LoudnessScanner.new,
        _concurrency = concurrency ?? _defaultConcurrency;

  static const String _tag = 'loudness';

  /// How many files one worker is handed per trip to the database.
  ///
  /// Small enough that the list is re-read as tracks arrive rather than a
  /// snapshot of ten thousand rows held for an hour; large enough that the
  /// barrier at the end of a batch is not spent with most of the workers idle
  /// waiting on one long straggler.
  static const int _batchPerWorker = 24;

  /// How many files are measured at once by default.
  ///
  /// Decoding is the entire cost and it parallelises nearly linearly, because
  /// each worker is its own libmpv with its own threads: measured on twenty
  /// logical processors, forty files took 32s on one worker, 9.5s on four and
  /// 5.4s on eight. Half the machine, capped at eight — the other half is what
  /// plays the music, and past eight the returns fall off (sixteen bought a
  /// further 25%) while every extra worker is another decoder in memory.
  static int get _defaultConcurrency =>
      (Platform.numberOfProcessors / 2).round().clamp(1, 8);

  final LibraryRepository _library;
  final int _concurrency;
  final LoudnessScanner Function() _newScanner;

  /// One scanner per worker, built as workers are first needed: nothing pays
  /// for a decoder until something asks to measure, and a scan that only ever
  /// wants one worker never builds eight.
  final List<LoudnessScanner> _scanners = <LoudnessScanner>[];

  final ValueNotifier<LoudnessProgress> progress =
      ValueNotifier<LoudnessProgress>(const LoudnessProgress());

  bool _stopping = false;

  /// Whether this build can measure anything at all.
  Future<bool> get isSupported => _workerAt(0).isSupported;

  /// Downloaded tracks with no measurement yet.
  int get pendingCount => _library.unmeasuredLoudnessCount();

  /// Measures everything that has not been measured.
  ///
  /// Returns when there is nothing left, or when [stop] was called. Calling it
  /// while a scan is already running does nothing rather than starting a
  /// second one: the workers below already use as much of the machine as this
  /// is allowed to, and a second set would make both slower.
  Future<void> scanAll() async {
    if (progress.value.running) return;
    if (!await isSupported) {
      log.info(_tag, 'this backend cannot measure loudness; nothing to do');
      return;
    }

    _stopping = false;
    final total = _library.unmeasuredLoudnessCount();
    progress.value = LoudnessProgress(running: true, total: total);
    log.info(_tag, 'measuring $total track(s) on $_concurrency worker(s)');

    var done = 0;
    var failed = 0;
    try {
      while (!_stopping) {
        final batch = _library.tracksNeedingLoudnessScan(
          limit: _batchPerWorker * _concurrency,
        );
        if (batch.isEmpty) break;

        // Guards against a file that cannot be measured being handed back for
        // ever: a batch where nothing was recorded would be the same batch
        // next time round.
        var recorded = 0;
        // Taken from the front by whichever worker is free. Incrementing it is
        // safe without a lock because it happens between awaits, and an
        // isolate runs one of those stretches at a time — the parallelism is
        // in the decoders, not in this loop.
        var next = 0;

        await Future.wait(
          List<Future<void>>.generate(_concurrency, (worker) async {
            final scanner = _workerAt(worker);
            while (!_stopping && next < batch.length) {
              final track = batch[next++];
              if (await _measure(scanner, track)) {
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
              // A breath between files. The scan is the least important thing
              // the app is doing, and it is competing with the decoder that is
              // actually playing music.
              await Future<void>.delayed(const Duration(milliseconds: 20));
            }
          }),
        );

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

  /// The scanner for worker [index], building the ones not needed until now.
  LoudnessScanner _workerAt(int index) {
    while (_scanners.length <= index) {
      _scanners.add(_newScanner());
    }
    return _scanners[index];
  }

  /// Measures one track, and stores what it found. True when a number landed.
  Future<bool> _measure(LoudnessScanner scanner, Track track) async {
    final path = _library.audioPath(track);
    if (path == null) {
      // No file where the row says there is one. Recorded as an implausible
      // loudness rather than left null, or the scan hands it back next time
      // and every time after that.
      _library.setLoudness(track.id, lufs: Loudness.implausiblyQuietLufs);
      return false;
    }

    // Only the track's own span, for one cut out of a longer recording: its
    // loudness is its own, not the whole upload's, and the chapters of a
    // ninety-minute set then cost one decode between them rather than one
    // each.
    final audio = track.audio;
    final measured = await scanner.measure(
      path,
      start: audio?.clipStart,
      end: audio?.clipEnd,
    );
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
    await Future.wait(_scanners.map((scanner) => scanner.dispose()));
  }
}
