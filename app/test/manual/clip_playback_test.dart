@Tags(['manual'])
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:xplay/playback/audio_engine.dart';
import 'package:xplay/playback/media_kit_engine.dart';
import 'package:xplay/sources/youtube_source.dart';
import 'package:xplay_core/xplay_core.dart';

/// Playback through the real libmpv, on a real file.
///
/// Excluded from the normal run, and skipped even there unless the Windows app
/// has been built at least once — libmpv is downloaded by that build and is
/// not part of the pub cache.
///
///   flutter test test/manual/clip_playback_test.dart --run-skipped
///
/// This file exists because the fake engine cannot fail the way the real one
/// did. Tracks cut out of a long recording were being started with a `seek`
/// issued between opening the file and playing it, and libmpv discards a seek
/// at that moment: playback began at zero, so every chapter played the first
/// song in the recording, and the position bar sat at zero until the playhead
/// reached wherever the chapter was supposed to begin. Nothing above the
/// engine could notice — the controller asked for the right offset and the
/// fake obligingly honoured it.
void main() {
  /// libmpv, wherever the Windows build left it.
  String? findLibmpv() {
    if (!Platform.isWindows) return null;
    for (final candidate in [
      r'build\windows\x64\libmpv\libmpv-2.dll',
      r'build\windows\x64\runner\Release\libmpv-2.dll',
      r'build\windows\x64\runner\Debug\libmpv-2.dll',
      r'..\dist\windows\libmpv-2.dll',
    ]) {
      if (File(candidate).existsSync()) return File(candidate).absolute.path;
    }
    return null;
  }

  final libmpv = findLibmpv();

  /// Why these sat out, when they do.
  const note = 'libmpv was not found. Build the Windows app once '
      '(flutter build windows) so CMake downloads it, then run this again.';

  /// True when the test can go ahead; marks it skipped and explains when not.
  bool ready() {
    if (libmpv != null) return true;
    markTestSkipped(note);
    return false;
  }

  Directory? temp;
  late File audio;
  late MediaKitEngine engine;

  setUpAll(() async {
    if (libmpv == null) return;

    // A real file, because the defect is in how libmpv is handed one. Three
    // and a half minutes is long enough to hold a convincing clip.
    final source = YoutubeSource();
    addTearDown(source.close);
    const ref = SourceRef(provider: 'youtube', id: 'dQw4w9WgXcQ');
    final streams = await source.resolveStreams(ref);
    final chosen = StreamCandidate.pickBest(streams, AudioQuality.compact)!;

    final root = await Directory.systemTemp.createTemp('xplay_clip_');
    temp = root;
    audio = File('${root.path}${Platform.pathSeparator}clip.webm');
    final sink = audio.openWrite();
    await for (final chunk in source.download(ref, chosen)) {
      sink.add(chunk);
    }
    await sink.flush();
    await sink.close();
  });

  tearDownAll(() {
    // Deliberately tolerant of a setUpAll that never got this far: a network
    // failure while fetching the fixture must report itself, not be buried
    // under a second error from the cleanup.
    final root = temp;
    if (root == null || !root.existsSync()) return;
    try {
      root.deleteSync(recursive: true);
    } on FileSystemException {
      // Windows sometimes still holds the handle; it is a temp directory.
    }
  });

  setUp(() async {
    if (libmpv == null) return;
    MediaKit.ensureInitialized(libmpv: libmpv);
    engine = MediaKitEngine();
    await engine.initialize();
    // These tests really decode audio; nobody needs to hear them.
    await engine.setAmplitude(0);
  });

  tearDown(() async {
    if (libmpv == null) return;
    await engine.dispose();
  });

  /// Lets playback run, then reports where the engine says it is.
  Future<Duration> playFor(Duration howLong) async {
    await engine.play();
    await Future<void>.delayed(howLong);
    return engine.status.value.position;
  }

  const clipStart = Duration(minutes: 2);

  test('a clip begins where it was told to, not at the start of the file',
      () async {
    if (!ready()) return;
    await engine.load(audio.path, startAt: clipStart, title: 'chapter');
    final position = await playFor(const Duration(seconds: 2));

    expect(
      position,
      greaterThanOrEqualTo(clipStart),
      reason: 'playback restarted from the beginning of the file, so this '
          'track is playing the wrong audio',
    );
    expect(
      position,
      lessThan(clipStart + const Duration(seconds: 10)),
      reason: 'it should be a couple of seconds in, not somewhere else',
    );
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('the position moves while a clip plays', () async {
    if (!ready()) return;
    // The visible half of the same bug: with playback starting at zero, the
    // position bar of a clip stays pinned at zero for as long as it takes the
    // playhead to reach the clip.
    await engine.load(audio.path, startAt: clipStart, title: 'chapter');
    final first = await playFor(const Duration(seconds: 1));
    final second = await playFor(const Duration(seconds: 2));

    expect(second, greaterThan(first));
    expect(second - first, lessThan(const Duration(seconds: 10)));
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('a seek lands where the controller asks, offset and all', () async {
    if (!ready()) return;
    await engine.load(audio.path, startAt: clipStart, title: 'chapter');
    await engine.play();
    // What PlayerController.seek sends for "thirty seconds into the track".
    await engine.seek(clipStart + const Duration(seconds: 30));
    await Future<void>.delayed(const Duration(seconds: 1));

    final position = engine.status.value.position;
    expect(position, greaterThanOrEqualTo(clipStart + const Duration(seconds: 29)));
    expect(position, lessThan(clipStart + const Duration(seconds: 45)));
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('an ordinary track still starts at zero afterwards', () async {
    if (!ready()) return;
    // The start offset is a property of the file being loaded, and it has to
    // stop applying when the next file is not a clip.
    await engine.load(audio.path, startAt: clipStart, title: 'chapter');
    await playFor(const Duration(seconds: 1));

    await engine.load(audio.path, title: 'ordinary track');
    final position = await playFor(const Duration(seconds: 1));

    expect(position, lessThan(const Duration(seconds: 10)));
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('the engine reports the length of the file it loaded', () async {
    if (!ready()) return;
    await engine.load(audio.path, title: 'ordinary track');
    await playFor(const Duration(seconds: 1));

    expect(engine.status.value.duration, greaterThan(const Duration(minutes: 3)));
    expect(engine.status.value.state, EngineState.playing);
  }, timeout: const Timeout(Duration(minutes: 3)));
}
