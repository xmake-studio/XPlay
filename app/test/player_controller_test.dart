import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/playback/audio_engine.dart';
import 'package:xplay_core/xplay_core.dart';

import 'support/env.dart';

/// Playback orchestration, against a fake audio backend.
void main() {
  group('transport', () {
    test('playing a list loads the first track and starts it', () async {
      final env = await newTestEnv();
      final tracks = [
        env.addTrack(title: 'One', downloaded: true),
        env.addTrack(title: 'Two', downloaded: true),
      ];

      await env.player.playAll(tracks);

      expect(env.player.currentTrack?.title, 'One');
      expect(env.engine.loaded.length, 1);
      expect(env.engine.playCalls, 1);
      expect(env.player.isPlaying, isTrue);
    });

    test('starting in the middle of a list respects the index', () async {
      final env = await newTestEnv();
      final tracks = [
        for (var i = 0; i < 4; i++)
          env.addTrack(title: 'Track $i', downloaded: true),
      ];

      await env.player.playAll(tracks, startIndex: 2);
      expect(env.player.currentTrack?.title, 'Track 2');
    });

    test('next moves forward, previous goes back within the first seconds',
        () async {
      final env = await newTestEnv();
      final tracks = [
        env.addTrack(title: 'One', downloaded: true),
        env.addTrack(title: 'Two', downloaded: true),
      ];

      await env.player.playAll(tracks);
      await env.player.next();
      expect(env.player.currentTrack?.title, 'Two');

      await env.player.previous();
      expect(env.player.currentTrack?.title, 'One');
    });

    test('previous restarts the track once past the first few seconds',
        () async {
      final env = await newTestEnv();
      final tracks = [
        env.addTrack(title: 'One', downloaded: true),
        env.addTrack(title: 'Two', downloaded: true),
      ];

      await env.player.playAll(tracks, startIndex: 1);
      env.engine.emitPosition(const Duration(seconds: 30));
      await env.player.previous();

      expect(env.player.currentTrack?.title, 'Two');
      expect(env.engine.seeks.last, Duration.zero);
    });

    test('the end of the queue wraps around to the start', () async {
      final env = await newTestEnv();
      final tracks = [
        env.addTrack(title: 'One', downloaded: true),
        env.addTrack(title: 'Two', downloaded: true),
      ];

      await env.player.playAll(tracks, startIndex: 1);
      await env.player.next();

      expect(env.engine.pauseCalls, 0);
      expect(env.player.currentTrack?.title, 'One');
    });

    test('repeat-one replays the same track when it ends', () async {
      final env = await newTestEnv();
      final tracks = [
        env.addTrack(title: 'One', downloaded: true),
        env.addTrack(title: 'Two', downloaded: true),
      ];

      await env.player.playAll(tracks);
      env.player.cycleRepeat(); // all -> one

      env.engine.emitCompletion();
      await pumpEventQueue();

      expect(env.player.currentTrack?.title, 'One');
      expect(env.engine.seeks.last, Duration.zero);
    });

    test('repeat-one ends when the user skips to another track', () async {
      final env = await newTestEnv();
      final tracks = [
        env.addTrack(title: 'One', downloaded: true),
        env.addTrack(title: 'Two', downloaded: true),
      ];

      await env.player.playAll(tracks);
      env.player.cycleRepeat(); // all -> one
      await env.player.next();

      expect(env.player.repeat, RepeatMode.all);
      expect(env.settings.value.repeat, RepeatMode.all);
    });

    test('repeat-one ends when another track is picked from a list', () async {
      final env = await newTestEnv();
      final tracks = [
        env.addTrack(title: 'One', downloaded: true),
        env.addTrack(title: 'Two', downloaded: true),
      ];

      await env.player.playAll(tracks);
      env.player.cycleRepeat(); // all -> one
      await env.player.playAll(tracks, startIndex: 1);

      expect(env.player.currentTrack?.title, 'Two');
      expect(env.player.repeat, RepeatMode.all);

      env.engine.emitCompletion();
      await pumpEventQueue();
      expect(env.player.currentTrack?.title, 'One');
    });

    test('picking the track that is looping again keeps the loop', () async {
      final env = await newTestEnv();
      final tracks = [
        env.addTrack(title: 'One', downloaded: true),
        env.addTrack(title: 'Two', downloaded: true),
      ];

      await env.player.playAll(tracks);
      env.player.cycleRepeat(); // all -> one
      await env.player.playAll(tracks);

      expect(env.player.repeat, RepeatMode.one);
    });

    test('repeat-all wraps around at the end of the queue', () async {
      final env = await newTestEnv();
      final tracks = [
        env.addTrack(title: 'One', downloaded: true),
        env.addTrack(title: 'Two', downloaded: true),
      ];

      await env.player.playAll(tracks, startIndex: 1);

      env.engine.emitCompletion();
      await pumpEventQueue();

      expect(env.player.currentTrack?.title, 'One');
    });

    test('a completed track advances to the next one', () async {
      final env = await newTestEnv();
      final tracks = [
        env.addTrack(title: 'One', downloaded: true),
        env.addTrack(title: 'Two', downloaded: true),
      ];

      await env.player.playAll(tracks);
      env.engine.emitCompletion();
      await pumpEventQueue();

      expect(env.player.currentTrack?.title, 'Two');
    });

    test('seeking never asks the engine for a negative position', () async {
      final env = await newTestEnv();
      await env.player.playAll([env.addTrack(downloaded: true)]);

      await env.player.seek(const Duration(seconds: -30));
      expect(env.engine.seeks.last, Duration.zero);
    });
  });

  group('a track that cannot be played', () {
    test('naming the track the user actually clicked', () async {
      final env = await newTestEnv();
      final tracks = [
        env.addTrack(title: 'Not downloaded'),
        env.addTrack(title: 'Also missing'),
        env.addTrack(title: 'Perfectly fine', downloaded: true),
      ];

      await env.player.playAll(tracks);

      final failure = env.player.lastFailure.value;
      expect(failure, isNotNull);
      expect(
        failure!.message,
        contains('Not downloaded'),
        reason: 'the message must be about the track the user chose, not '
            'about some other track further down the queue',
      );
    });

    test('does not wander off and start playing something else', () async {
      final env = await newTestEnv();
      final tracks = [
        env.addTrack(title: 'Not downloaded'),
        env.addTrack(title: 'Also missing'),
        env.addTrack(title: 'Perfectly fine', downloaded: true),
      ];

      await env.player.playAll(tracks);

      expect(
        env.engine.loaded,
        isEmpty,
        reason: 'clicking one track must never silently start a different one',
      );
      expect(env.player.isPlaying, isFalse);
    });

    test('a track downloaded since the queue was built plays', () async {
      // What the user saw: every row said Done, and pressing play on one
      // answered "has not been downloaded yet" and queued it all over again.
      // The screen had handed the player the copies it read before the files
      // existed, and the player believed them over the database.
      final env = await newTestEnv();
      final stale = env.addTrack(title: 'Finished while you were looking');

      // The download lands: the row on disk now has audio, the copy the UI is
      // holding does not.
      final downloaded = env.addTrack(
        id: stale.id,
        title: stale.title,
        source: stale.source,
        downloaded: true,
      );
      expect(stale.audio, isNull);
      expect(env.library.track(stale.id)!.audio, isNotNull);

      await env.player.playAll([stale]);

      expect(
        env.player.lastFailure.value,
        isNull,
        reason: 'the file is right there: ${downloaded.audio!.relativePath}',
      );
      expect(env.engine.loaded, hasLength(1));
      expect(env.player.currentTrack?.audio, isNotNull);
    });

    test('queues the missing track for download', () async {
      final env = await newTestEnv();
      final track = env.addTrack(
        title: 'Wanted',
        source: const SourceRef(provider: 'youtube', id: 'want'),
      );
      env.offerStream('want');

      await env.player.playTrack(track);

      expect(env.downloadDao.byTrack(track.id), isNotNull);
      await env.waitForIdle();
    });

    test('reports the problem exactly once', () async {
      final env = await newTestEnv();
      final reported = <XPlayFailure>[];
      env.player.lastFailure.addListener(() {
        final failure = env.player.lastFailure.value;
        if (failure != null) reported.add(failure);
      });

      await env.player.playTrack(env.addTrack(title: 'Only one'));

      expect(reported.length, 1);
      expect(reported.single.code, 'playback.not_downloaded');
    });

    test('a row whose file went missing is reported as missing, not undownloaded',
        () async {
      final env = await newTestEnv();
      final track = env.addTrack(title: 'Vanished', downloaded: true);
      env.storage;
      // Delete the file behind the row, as an external cleanup would.
      final path = env.storage.absolutePath(track.audio!.relativePath);
      await env.library.storage.deleteRelative(track.audio!.relativePath);
      expect(path, isNotEmpty);

      await env.player.playTrack(track);

      expect(env.player.lastFailure.value?.code, 'playback.file_missing');
    });

    test('auto-advance skips past unplayable tracks and keeps going', () async {
      final env = await newTestEnv();
      final tracks = [
        env.addTrack(title: 'Fine', downloaded: true),
        env.addTrack(title: 'Broken'),
        env.addTrack(title: 'Also fine', downloaded: true),
      ];

      await env.player.playAll(tracks);
      env.engine.emitCompletion();
      await pumpEventQueue();

      expect(env.player.currentTrack?.title, 'Also fine');
      expect(env.player.isPlaying, isTrue);
    });

    test('a run of skips produces one message, not one per track', () async {
      final env = await newTestEnv();
      final reported = <XPlayFailure>[];
      final tracks = [
        env.addTrack(title: 'Fine', downloaded: true),
        env.addTrack(title: 'Broken one'),
        env.addTrack(title: 'Broken two'),
        env.addTrack(title: 'Broken three'),
        env.addTrack(title: 'Also fine', downloaded: true),
      ];

      await env.player.playAll(tracks);
      env.player.lastFailure.addListener(() {
        final failure = env.player.lastFailure.value;
        if (failure != null) reported.add(failure);
      });

      env.engine.emitCompletion();
      await pumpEventQueue();

      expect(env.player.currentTrack?.title, 'Also fine');
      expect(reported.length, 1, reason: 'three skips, one message');
      expect(reported.single.message, contains('3'));
    });

    test('a queue with nothing playable stops rather than spinning', () async {
      final env = await newTestEnv();
      final tracks = [
        for (var i = 0; i < 3; i++) env.addTrack(title: 'Missing $i'),
      ];

      await env.player.playAll(tracks);
      await env.player.next();
      await pumpEventQueue();

      expect(env.player.currentTrack, isNull);
      expect(env.player.isPlaying, isFalse);
    });

    test('an engine failure on load is surfaced', () async {
      final env = await newTestEnv();
      env.engine.loadFailure =
          PlaybackFailure.unsupportedFormat(title: 'Weird file');

      await env.player.playTrack(env.addTrack(downloaded: true));

      expect(env.player.lastFailure.value?.code, 'playback.unsupported_format');
    });

    test('an error from the backend reaches the UI', () async {
      final env = await newTestEnv();
      await env.player.playAll([env.addTrack(downloaded: true)]);

      env.engine.emitError(PlaybackFailure.audioDevice());
      await pumpEventQueue();

      expect(env.player.lastFailure.value?.code, 'playback.audio_device');
    });
  });

  group('tracks cut from one long recording', () {
    test('position and length are the clip, not the whole file', () async {
      final env = await newTestEnv();
      final track = env.addTrack(
        title: 'Chapter 2',
        downloaded: true,
        duration: const Duration(minutes: 3),
        clipStart: const Duration(minutes: 10),
        clipEnd: const Duration(minutes: 13),
      );

      await env.player.playTrack(track);
      expect(env.engine.seeks.isEmpty, isTrue);
      expect(env.player.duration, const Duration(minutes: 3));

      env.engine.emitPosition(const Duration(minutes: 11));
      expect(env.player.position, const Duration(minutes: 1));
    });

    test('seeking is relative to the clip, not the file', () async {
      final env = await newTestEnv();
      final track = env.addTrack(
        downloaded: true,
        clipStart: const Duration(minutes: 10),
        clipEnd: const Duration(minutes: 13),
      );

      await env.player.playTrack(track);
      await env.player.seek(const Duration(seconds: 30));

      expect(
        env.engine.seeks.last,
        const Duration(minutes: 10, seconds: 30),
      );
    });

    test('the clip offset is handed to the engine, not seeked to afterwards',
        () async {
      // Not a stylistic preference. libmpv discards a seek issued between
      // opening a file and starting it, and playback then begins at zero —
      // which for a chapter means the wrong song, and a position bar stuck at
      // zero until the playhead reaches where the track was meant to start.
      final env = await newTestEnv();
      final track = env.addTrack(
        downloaded: true,
        clipStart: const Duration(minutes: 40),
        clipEnd: const Duration(minutes: 43),
      );

      await env.player.playTrack(track);

      expect(env.engine.startedAt.last, const Duration(minutes: 40));
      expect(
        env.engine.seeks,
        isEmpty,
        reason: 'a seek here is the bug, not the fix',
      );
    });

    test('a media key moves by its own step, not by the clip offset too',
        () async {
      final env = await newTestEnv();
      final track = env.addTrack(
        downloaded: true,
        clipStart: const Duration(minutes: 40),
        clipEnd: const Duration(minutes: 43),
      );

      await env.player.playTrack(track);
      env.engine.emitPosition(const Duration(minutes: 40, seconds: 20));
      await env.player.seekBy(const Duration(seconds: 10));

      expect(
        env.engine.seeks.last,
        const Duration(minutes: 40, seconds: 30),
        reason: 'the offset was added twice, landing eighty minutes in',
      );
    });

    test('previous goes back a track within the first seconds of the clip',
        () async {
      final env = await newTestEnv();
      const shared = 'audio/M/mix.opus';
      final first = env.addTrack(
        title: 'Chapter 1',
        downloaded: true,
        relativePath: shared,
        clipStart: Duration.zero,
        clipEnd: const Duration(minutes: 40),
      );
      final second = env.addTrack(
        title: 'Chapter 2',
        downloaded: true,
        relativePath: shared,
        clipStart: const Duration(minutes: 40),
        clipEnd: const Duration(minutes: 43),
      );

      await env.player.playAll([first, second], startIndex: 1);
      // Two seconds into the chapter, forty minutes into the file.
      env.engine.emitPosition(const Duration(minutes: 40, seconds: 2));
      await env.player.previous();

      expect(env.player.currentTrack?.title, 'Chapter 1');
    });

    test('a clip is not counted as played the moment it loads', () async {
      final env = await newTestEnv();
      final track = env.addTrack(
        downloaded: true,
        duration: const Duration(minutes: 3),
        clipStart: const Duration(minutes: 40),
        clipEnd: const Duration(minutes: 43),
      );

      await env.player.playTrack(track);
      env.engine.emitPosition(const Duration(minutes: 40, seconds: 5));

      expect(env.library.track(track.id)!.playCount, 0);

      env.engine.emitPosition(const Duration(minutes: 40, seconds: 31));
      expect(env.library.track(track.id)!.playCount, 1);
    });

    test('playback stops at the clip boundary instead of running on',
        () async {
      final env = await newTestEnv();
      const shared = 'audio/M/mix.opus';
      final first = env.addTrack(
        title: 'Chapter 1',
        downloaded: true,
        relativePath: shared,
        source: const SourceRef(provider: 'youtube', id: 'mix#0'),
        clipStart: Duration.zero,
        clipEnd: const Duration(minutes: 3),
      );
      final second = env.addTrack(
        title: 'Chapter 2',
        downloaded: true,
        relativePath: shared,
        source: const SourceRef(provider: 'youtube', id: 'mix#180'),
        clipStart: const Duration(minutes: 3),
        clipEnd: const Duration(minutes: 6),
      );

      await env.player.playAll([first, second]);
      env.engine.emitPosition(const Duration(minutes: 3, seconds: 1));
      await pumpEventQueue();

      expect(env.player.currentTrack?.title, 'Chapter 2');
    });
  });

  group('two track changes at once', () {
    // The symptom, as reported: "still playing, but the playback time slider
    // stays at 0, and the track name and author are wrong". One load overtook
    // another, so the fields described one track while the engine held the
    // other's file — and [position] then subtracted a clip offset belonging to
    // a different recording from the playhead, which clamps to zero and stays
    // there.
    test('the track that wins the fields is the one the engine holds',
        () async {
      final env = await newTestEnv();
      final chapter = env.addTrack(
        title: 'Chapter of a long mix',
        artist: 'Someone',
        downloaded: true,
        duration: const Duration(minutes: 3),
        relativePath: 'audio/M/mix.opus',
        clipStart: const Duration(minutes: 40),
        clipEnd: const Duration(minutes: 43),
      );
      final ordinary = env.addTrack(
        title: 'An ordinary song',
        artist: 'Someone Else',
        downloaded: true,
        duration: const Duration(minutes: 3),
        relativePath: 'audio/O/ordinary.opus',
      );

      // Hold the chapter's file open, then ask for the ordinary track while
      // the first change is still in flight — a second tap before the first
      // finished. Only the slow one is gated, so the fast one gets there
      // first and the slow one lands afterwards, which is the ordering that
      // produced the reported state.
      final gate = Completer<void>();
      env.engine.loadGates['mix.opus'] = gate;

      final first = env.player.playTrack(chapter);
      final second = env.player.playTrack(ordinary);

      await Future<void>.delayed(Duration.zero);
      gate.complete();
      await first;
      await second;
      await Future<void>.delayed(Duration.zero);

      expect(env.player.currentTrack?.title, 'An ordinary song');
      expect(
        env.engine.loaded.last,
        endsWith('ordinary.opus'),
        reason: 'the engine must hold the track the player is naming',
      );
      expect(
        env.engine.startedAt.last,
        Duration.zero,
        reason: "the abandoned chapter's offset must not travel with it",
      );

      // The playhead the engine reports is now in the same coordinates the
      // player is reading it in, so the position moves instead of sticking.
      env.engine.emitPosition(const Duration(seconds: 30));
      expect(env.player.position, const Duration(seconds: 30));
    });

    test('the overtaken load never reaches the engine at all', () async {
      final env = await newTestEnv();
      final first = env.addTrack(
        title: 'First',
        downloaded: true,
        relativePath: 'audio/F/first.opus',
      );
      final second = env.addTrack(
        title: 'Second',
        downloaded: true,
        relativePath: 'audio/S/second.opus',
      );

      final gate = Completer<void>();
      env.engine.loadGates['first.opus'] = gate;
      final a = env.player.playTrack(first);
      final b = env.player.playTrack(second);
      await Future<void>.delayed(Duration.zero);
      gate.complete();
      await a;
      await b;
      await Future<void>.delayed(Duration.zero);

      // Queued rather than merely ignored: a load that has been superseded by
      // the time its turn comes is dropped before it opens anything, so the
      // engine is never left holding a file nobody asked for.
      expect(env.engine.loaded, [env.storage.absolutePath('audio/S/second.opus')]);
      expect(env.engine.playCalls, 1);
    });

    test('a track ending while the user picks another does not win', () async {
      final env = await newTestEnv();
      final tracks = [
        env.addTrack(title: 'One', downloaded: true),
        env.addTrack(title: 'Two', downloaded: true),
      ];
      final picked = env.addTrack(title: 'Picked by hand', downloaded: true);

      await env.player.playAll(tracks);

      final gate = Completer<void>();
      env.engine.loadGates['audio/A/${tracks[1].id}'] = gate;
      // The queue advances by itself at the same moment as a click.
      env.engine.emitCompletion();
      final chosen = env.player.playTrack(picked);
      await Future<void>.delayed(Duration.zero);
      gate.complete();
      await chosen;
      await Future<void>.delayed(Duration.zero);

      expect(env.player.currentTrack?.title, 'Picked by hand');
      expect(
        env.engine.loaded.last,
        env.storage.absolutePath(picked.audio!.relativePath),
        reason: 'the automatic advance must not land after the manual choice',
      );
    });
  });

  group('play counts', () {
    test('a play is counted after thirty seconds', () async {
      final env = await newTestEnv();
      final track = env.addTrack(downloaded: true);

      await env.player.playTrack(track);
      env.engine.emitDuration(const Duration(minutes: 4));
      env.engine.emitPosition(const Duration(seconds: 29));
      expect(env.library.track(track.id)!.playCount, 0);

      env.engine.emitPosition(const Duration(seconds: 31));
      expect(env.library.track(track.id)!.playCount, 1);
    });

    test('scrubbing back and forth does not count twice', () async {
      final env = await newTestEnv();
      final track = env.addTrack(downloaded: true);

      await env.player.playTrack(track);
      env.engine.emitDuration(const Duration(minutes: 4));
      env.engine.emitPosition(const Duration(seconds: 31));
      env.engine.emitPosition(const Duration(seconds: 5));
      env.engine.emitPosition(const Duration(seconds: 45));

      expect(env.library.track(track.id)!.playCount, 1);
    });

    test('a short track counts at its halfway point', () async {
      final env = await newTestEnv();
      final track = env.addTrack(
        downloaded: true,
        duration: const Duration(seconds: 20),
      );

      await env.player.playTrack(track);
      env.engine.emitDuration(const Duration(seconds: 20));
      env.engine.emitPosition(const Duration(seconds: 11));

      expect(env.library.track(track.id)!.playCount, 1);
    });
  });

  group('queue editing', () {
    test('play next lands directly after the current track', () async {
      final env = await newTestEnv();
      final tracks = [
        env.addTrack(title: 'One', downloaded: true),
        env.addTrack(title: 'Two', downloaded: true),
      ];
      final jumper = env.addTrack(title: 'Jumper', downloaded: true);

      await env.player.playAll(tracks);
      env.player.playNext(jumper);

      expect(env.player.queuedTracks.map((t) => t.title),
          ['One', 'Jumper', 'Two']);
    });

    test('add to queue goes to the end', () async {
      final env = await newTestEnv();
      final tracks = [env.addTrack(title: 'One', downloaded: true)];
      final extra = env.addTrack(title: 'Extra', downloaded: true);

      await env.player.playAll(tracks);
      env.player.addToQueue(extra);

      expect(env.player.queuedTracks.map((t) => t.title), ['One', 'Extra']);
    });

    test('removing an entry keeps the rest in order', () async {
      final env = await newTestEnv();
      final tracks = [
        for (var i = 0; i < 4; i++)
          env.addTrack(title: 'Track $i', downloaded: true),
      ];

      await env.player.playAll(tracks);
      env.player.removeFromQueue(2);

      expect(env.player.queuedTracks.map((t) => t.title),
          ['Track 0', 'Track 1', 'Track 3']);
    });
  });

  group('audio settings', () {
    test('volume is stored as a slider position and sent as an amplitude',
        () async {
      final env = await newTestEnv();
      await env.player.setVolume(0.5);

      expect(env.settings.value.volume, 0.5);
      expect(
        env.engine.amplitudes.last,
        closeTo(env.settings.value.volumeCurve.amplitudeFor(0.5), 1e-9),
      );
    });

    test('nudging past the ends clamps instead of overshooting', () async {
      final env = await newTestEnv();
      await env.player.setVolume(0.95);
      await env.player.nudgeVolume(0.2);
      expect(env.player.volume, 1.0);

      await env.player.nudgeVolume(-5);
      expect(env.player.volume, 0.0);
    });

    test('the equaliser and tempo reach the engine together', () async {
      final env = await newTestEnv();
      final eq = EqualizerSettings.flat.applyPreset('Bass boost');

      await env.player.setEqualizer(eq);
      await env.player.setTempo(const TempoSettings(speed: 1.25));

      final last = env.engine.dsp.last;
      expect(last.tempo.speed, 1.25);
      expect(last.equalizer.bands.first.gainDb, 7);
      expect(env.settings.value.equalizer, isNotNull);
    });

    test('restoring settings applies the stored volume and DSP', () async {
      final env = await newTestEnv();
      env.settings.update(
        (current) => current.copyWith(
          volume: 0.3,
          tempo: const TempoSettings(speed: 0.9),
        ),
      );

      await env.player.restoreSettings();

      expect(env.engine.amplitudes, isNotEmpty);
      expect(env.engine.dsp.last.tempo.speed, 0.9);
    });

    test('repeat and shuffle survive as settings', () async {
      final env = await newTestEnv();
      env.player.cycleRepeat();
      env.player.setShuffle(ShuffleMode.spread);

      expect(env.settings.value.repeat, RepeatMode.one);
      expect(env.settings.value.shuffle, ShuffleMode.spread);
    });

    test('toggling shuffle off returns to the listed order', () async {
      final env = await newTestEnv();
      final tracks = [
        for (var i = 0; i < 6; i++)
          env.addTrack(title: 'Track $i', downloaded: true),
      ];

      await env.player.playAll(tracks);
      env.player.setShuffle(ShuffleMode.random);
      env.player.toggleShuffle();

      expect(
        env.player.queuedTracks.map((t) => t.title),
        [for (var i = 0; i < 6; i++) 'Track $i'],
      );
    });

    test('turning shuffle on keeps the current track playing', () async {
      final env = await newTestEnv();
      final tracks = [
        for (var i = 0; i < 8; i++)
          env.addTrack(title: 'Track $i', downloaded: true),
      ];

      await env.player.playAll(tracks, startIndex: 5);
      final before = env.player.currentTrack!.id;
      env.player.setShuffle(ShuffleMode.random);

      expect(env.player.currentTrack!.id, before);
    });
  });

  group('engine status', () {
    test('an idle player reports no track and no progress', () async {
      final env = await newTestEnv();
      expect(env.player.hasTrack, isFalse);
      expect(env.player.position, Duration.zero);
      expect(env.player.engineStatus.state, EngineState.idle);
    });

    test('play/pause toggles the backend', () async {
      final env = await newTestEnv();
      await env.player.playAll([env.addTrack(downloaded: true)]);

      await env.player.togglePlayPause();
      expect(env.engine.pauseCalls, 1);

      await env.player.togglePlayPause();
      expect(env.engine.playCalls, 2);
    });
  });
}
