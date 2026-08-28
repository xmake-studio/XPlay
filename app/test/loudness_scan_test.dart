import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/playback/loudness_scanner.dart';
import 'package:xplay/playback/loudness_service.dart';

import 'support/env.dart';

/// What the library scan does with more than one decoder.
///
/// The scan used to be a single file at a time, and a real library took hours:
/// measuring is decode-bound, so the only way to make it quick is to run
/// several decoders at once. These are about the part of that which is not the
/// decoder — that every track is handed out exactly once, that the workers
/// really do overlap, and that stopping still keeps what was measured.
class FakeScanner implements LoudnessScanner {
  FakeScanner(this._state);

  final ScanState _state;

  @override
  Future<bool> get isSupported async => true;

  @override
  Future<LoudnessMeasurement?> measure(
    String path, {
    Duration? start,
    Duration? end,
  }) async {
    _state.started.add(path);
    _state.spans.add((path, start, end));
    _state.inFlight++;
    _state.peakInFlight =
        _state.peakInFlight < _state.inFlight ? _state.inFlight : _state.peakInFlight;
    try {
      await _state.onMeasure(path);
      return _state.fails.contains(path)
          ? null
          : const LoudnessMeasurement(lufs: -9.5, peak: 0.9);
    } finally {
      _state.inFlight--;
    }
  }

  @override
  Future<void> dispose() async => _state.disposed++;
}

/// Shared between the fake scanners the service builds, so a test can watch
/// all of them at once.
class ScanState {
  final List<String> started = <String>[];

  /// What each measure was asked for, so a test can see the clip bounds.
  final List<(String, Duration?, Duration?)> spans =
      <(String, Duration?, Duration?)>[];
  final Set<String> fails = <String>{};
  int inFlight = 0;
  int peakInFlight = 0;
  int disposed = 0;
  Future<void> Function(String path) onMeasure = (_) async {};
}

void main() {
  test('every track is measured exactly once, by several workers', () async {
    final env = await newTestEnv();
    addTearDown(env.dispose);

    for (var i = 0; i < 40; i++) {
      env.addTrack(id: 'track-$i', title: 'Song $i', downloaded: true);
    }

    final state = ScanState();
    // Every measure waits for the same tick, so the workers can only get
    // through the batch by overlapping.
    state.onMeasure = (_) => Future<void>.delayed(const Duration(milliseconds: 5));

    final service = LoudnessService(
      library: env.library,
      newScanner: () => FakeScanner(state),
      concurrency: 4,
    );

    expect(service.pendingCount, 40);
    await service.scanAll();

    expect(state.started.length, 40);
    expect(state.started.toSet().length, 40, reason: 'no file measured twice');
    expect(state.peakInFlight, 4, reason: 'all four workers were busy at once');
    expect(service.pendingCount, 0);
    expect(service.progress.value.done, 40);
    expect(service.progress.value.failed, 0);
    expect(service.progress.value.running, isFalse);
  });

  test('a scan that is stopped keeps what it measured', () async {
    final env = await newTestEnv();
    addTearDown(env.dispose);

    for (var i = 0; i < 40; i++) {
      env.addTrack(id: 'track-$i', title: 'Song $i', downloaded: true);
    }

    final state = ScanState();
    final service = LoudnessService(
      library: env.library,
      newScanner: () => FakeScanner(state),
      concurrency: 2,
    );
    state.onMeasure = (_) async {
      if (state.started.length >= 6) service.stop();
    };

    await service.scanAll();

    expect(state.started.length, lessThan(40));
    expect(state.started, isNotEmpty);
    // Everything measured before the stop is still measured; the rest is
    // waiting for the next run rather than lost.
    expect(service.pendingCount, 40 - state.started.length);
  });

  test('a batch nobody can measure ends the scan instead of repeating', () async {
    final env = await newTestEnv();
    addTearDown(env.dispose);

    final state = ScanState();
    for (var i = 0; i < 5; i++) {
      final track = env.addTrack(id: 'track-$i', downloaded: true);
      state.fails.add(env.library.audioPath(track)!);
    }

    final service = LoudnessService(
      library: env.library,
      newScanner: () => FakeScanner(state),
      concurrency: 2,
    );
    await service.scanAll();

    // Each one is written off with an implausible loudness rather than left
    // null, so the same five are not handed back for ever.
    expect(state.started.length, 5);
    expect(service.progress.value.failed, 5);
    expect(service.pendingCount, 0);
  });

  test('workers are built only as far as the concurrency asks', () async {
    final env = await newTestEnv();
    addTearDown(env.dispose);

    env.addTrack(downloaded: true);
    var built = 0;
    final state = ScanState();
    final service = LoudnessService(
      library: env.library,
      newScanner: () {
        built++;
        return FakeScanner(state);
      },
      concurrency: 3,
    );

    // Asking the question alone must not build a decoder per worker.
    expect(await service.isSupported, isTrue);
    expect(built, 1);

    await service.scanAll();
    expect(built, 3);

    await service.dispose();
    expect(state.disposed, 3);
  });

  test('a track cut out of a longer recording is measured over its own span',
      () async {
    final env = await newTestEnv();
    addTearDown(env.dispose);

    // Three chapters of one upload: same file on disk, different spans. The
    // whole file used to be decoded once per chapter, which was both three
    // times the work and one loudness where there should be three.
    const shared = 'audio/L/long-set.opus';
    for (var i = 0; i < 3; i++) {
      env.addTrack(
        id: 'chapter-$i',
        title: 'Chapter $i',
        downloaded: true,
        relativePath: shared,
        clipStart: Duration(minutes: i * 4),
        clipEnd: Duration(minutes: i * 4 + 3),
      );
    }
    // And one ordinary track, which must still be measured end to end.
    env.addTrack(id: 'whole', title: 'Whole', downloaded: true);

    final state = ScanState();
    final service = LoudnessService(
      library: env.library,
      newScanner: () => FakeScanner(state),
      concurrency: 2,
    );
    await service.scanAll();

    final clips = state.spans.where((s) => s.$1.endsWith('long-set.opus'));
    expect(clips, hasLength(3));
    expect(
      clips.map((s) => (s.$2, s.$3)),
      containsAll(<(Duration, Duration)>[
        (Duration.zero, const Duration(minutes: 3)),
        (const Duration(minutes: 4), const Duration(minutes: 7)),
        (const Duration(minutes: 8), const Duration(minutes: 11)),
      ]),
    );

    final whole = state.spans.firstWhere((s) => !s.$1.endsWith('long-set.opus'));
    expect(whole.$2, isNull);
    expect(whole.$3, isNull);
  });
}
