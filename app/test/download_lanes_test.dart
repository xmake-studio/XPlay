import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/domain/download_job.dart';
import 'package:xplay/downloads/rate_governor.dart';
import 'package:xplay_core/xplay_core.dart';

import 'support/env.dart';

/// What the queue does when one source is having a bad afternoon.
///
/// All three of these came out of one overnight run on a real library. A
/// stretch of SoundCloud-matched tracks took every download slot, each one sat
/// out four fifteen-second segment timeouts, and for sixteen minutes not a
/// single YouTube track was started — every one of which would have downloaded
/// in seconds. Each timeout was also counted as "you are asking too fast", so
/// the pace was walked to its 45-second ceiling and then written to settings,
/// where it waited to slow down every future launch.
void main() {
  group('two sources at once', () {
    test('a stuck source cannot hold every slot', () async {
      final env = await newTestEnv();

      // Five SoundCloud tracks, queued first so they own the head of the
      // queue, and none of them will finish: the transfer opens and hangs,
      // which is what a stalled CDN connection looks like from here.
      final held = Completer<void>();
      env.fallback.gate = held;
      for (var i = 0; i < 5; i++) {
        final track = env.addTrack(
          title: 'Stuck $i',
          source: SourceRef(provider: 'soundcloud', id: 'sc$i'),
        );
        env.offerStream('sc$i', from: env.fallback);
        env.downloads.enqueue(track);
      }

      // One YouTube track, behind all of them, that would download instantly.
      final quick = env.addTrack(
        title: 'Quick',
        source: const SourceRef(provider: 'youtube', id: 'yt1'),
      );
      env.offerStream('yt1');
      env.downloads.enqueue(quick);

      await env.waitFor(
        () => env.stateOf(quick.id) == DownloadState.completed,
        describe: 'the YouTube track to download past the stuck SoundCloud ones',
      );

      expect(
        env.library.track(quick.id)!.audio,
        isNotNull,
        reason: 'it must really have a file, not just a completed row',
      );

      held.complete();
      await env.waitForIdle();
    });

    test('the slots are shared out while both sources have work', () async {
      final env = await newTestEnv();

      // Neither source finishes anything, so the queue settles on whatever
      // split it considers fair and stays there for the assertion.
      final held = Completer<void>();
      env.audio.gate = held;
      env.fallback.gate = held;

      for (var i = 0; i < 4; i++) {
        final soundcloud = env.addTrack(
          title: 'SoundCloud $i',
          source: SourceRef(provider: 'soundcloud', id: 'both-sc$i'),
        );
        env.offerStream('both-sc$i', from: env.fallback);
        env.downloads.enqueue(soundcloud);
      }
      for (var i = 0; i < 4; i++) {
        final youtube = env.addTrack(
          title: 'YouTube $i',
          source: SourceRef(provider: 'youtube', id: 'both-yt$i'),
        );
        env.offerStream('both-yt$i');
        env.downloads.enqueue(youtube);
      }

      await env.waitFor(
        // Transfers, not slots: a slot is taken before its transfer begins.
        () =>
            env.fallback.downloadCalls.length +
                env.audio.downloadCalls.length ==
            3,
        describe: 'the three slots to fill',
      );

      expect(env.fallback.downloadCalls, hasLength(2));
      expect(
        env.audio.downloadCalls,
        hasLength(1),
        reason: 'the source at the back of the queue still gets a slot',
      );

      held.complete();
      await env.waitForIdle();
    });

    test('one source with the queue to itself may use every slot', () async {
      final env = await newTestEnv();

      final held = Completer<void>();
      env.fallback.gate = held;
      for (var i = 0; i < 5; i++) {
        final track = env.addTrack(
          title: 'Only $i',
          source: SourceRef(provider: 'soundcloud', id: 'only$i'),
        );
        env.offerStream('only$i', from: env.fallback);
        env.downloads.enqueue(track);
      }

      // Nobody to hold a slot back for, so holding one back would only leave it
      // idle in front of work that could have used it.
      await env.waitFor(
        () => env.downloads.activeCount == 3,
        describe: 'all three slots to fill from the one source',
      );

      held.complete();
      await env.waitForIdle();
    });

    test('a track the user clicked starts even when its source is full',
        () async {
      final env = await newTestEnv();

      final held = Completer<void>();
      env.fallback.gate = held;
      for (var i = 0; i < 4; i++) {
        final track = env.addTrack(
          title: 'Import $i',
          source: SourceRef(provider: 'soundcloud', id: 'bulk$i'),
        );
        env.offerStream('bulk$i', from: env.fallback);
        env.downloads.enqueue(track);
      }

      // The cap is about sharing an import out fairly. Somebody is watching
      // this one, and making them wait because an import happens to be busy
      // with the same source is the cost the whole arrangement exists to avoid.
      final clicked = env.addTrack(
        title: 'Clicked',
        source: const SourceRef(provider: 'soundcloud', id: 'clicked'),
      );
      env.offerStream('clicked', from: env.fallback);
      env.downloads.enqueue(clicked, priority: 100);

      await env.waitFor(
        () => env.fallback.downloadCalls.contains('clicked'),
        describe: 'the clicked track to start despite the cap',
      );

      held.complete();
      await env.waitForIdle();
    });
  });

  group('the pace a provider is asked at', () {
    test('a transfer that stalls is not treated as being asked too often', () {
      // A SoundCloud track is forty small segment requests and several tracks
      // run at once, so a dropped connection says nothing whatever about how
      // often we are asking. Counting one as pressure doubled the spacing every
      // time, and a run of them walked a working source to its ceiling.
      expect(
        RateGovernor.isPressure(NetworkFailure.timeout(what: 'a segment')),
        isFalse,
      );
      expect(
        RateGovernor.isPressure(const RateLimitFailure(service: 'SoundCloud')),
        isTrue,
      );
    });

    test('a spacing at the ceiling is not carried into the next session', () {
      final governor = RateGovernor(
        initialSpacing: const Duration(milliseconds: 150),
        minSpacing: const Duration(milliseconds: 50),
      );

      governor.restore({'soundcloud': 45000, 'youtube': 400});

      expect(
        governor.spacingFor('soundcloud'),
        const Duration(milliseconds: 150),
        reason: 'a poisoned pace falls back to the starting point',
      );
      expect(governor.spacingFor('youtube'), const Duration(milliseconds: 400));
    });
  });

  group('tracks the library has but the device does not', () {
    test('every silent row is found, and only the ones worth fetching',
        () async {
      final env = await newTestEnv();

      final missing = env.addTrack(title: 'Missing');
      final downloaded = env.addTrack(title: 'Have it', downloaded: true);
      final local = env.addTrack(
        title: 'From this disk',
        source: SourceRef.local,
      );

      final ids = env.library.idsMissingAudio();
      expect(ids, contains(missing.id));
      expect(ids, isNot(contains(downloaded.id)));
      expect(
        ids,
        isNot(contains(local.id)),
        reason: 'there is nowhere to fetch a local file from',
      );
    });

    test('queuing them leaves a row the user already decided about alone',
        () async {
      final env = await newTestEnv();
      env.downloads.pause();

      final fresh = env.addTrack(title: 'Never tried');
      final cancelled = env.addTrack(title: 'Told to stop');
      env.seedQueuedJob(cancelled, state: DownloadState.cancelled);

      final queued = env.downloads.queueMissing(env.library.idsMissingAudio());

      expect(queued, 1);
      expect(env.stateOf(fresh.id), DownloadState.queued);
      expect(
        env.stateOf(cancelled.id),
        DownloadState.cancelled,
        reason: 'the user cancelled it; a sweep must not overrule them',
      );
    });
  });

  group('a track with no cover of its own', () {
    test('takes the one from the playlist it was split out of', () async {
      final env = await newTestEnv(autoFetchArtwork: true);

      // A chapter of a two-hour mix: no release to look up, and no thumbnail
      // of its own. Until the playlist's cover was allowed to stand in, every
      // one of these showed a placeholder note for good.
      final chapter = env.addTrack(
        title: 'Track eleven',
        source: const SourceRef(provider: 'youtube', id: 'mix#1320'),
      );
      env.library.createPlaylist(
        name: 'Two hours of phonk',
        trackIds: [chapter.id],
        origin: PlaylistOrigin.chapters,
        artworkUrl: 'https://example.invalid/mix.jpg',
      );

      await env.downloads.enrich(chapter, force: true, artworkOnly: true);

      expect(env.library.track(chapter.id)!.artworkPath, isNotNull);
      expect(env.artwork.requested, contains('https://example.invalid/mix.jpg'));
    });

    test('prefers anything it can find for itself', () async {
      final env = await newTestEnv(autoFetchArtwork: true);

      final track = env.addTrack(title: 'Has its own');
      env.library.save(
        env.library
            .track(track.id)!
            .copyWith(artworkUrl: 'https://example.invalid/own.jpg'),
      );
      env.library.createPlaylist(
        name: 'Somewhere it happens to be',
        trackIds: [track.id],
        artworkUrl: 'https://example.invalid/playlist.jpg',
      );

      await env.downloads.enrich(
        env.library.track(track.id)!,
        force: true,
        artworkOnly: true,
      );

      expect(env.artwork.requested, contains('https://example.invalid/own.jpg'));
      expect(
        env.artwork.requested,
        isNot(contains('https://example.invalid/playlist.jpg')),
        reason: 'the playlist cover is a last resort, not a first choice',
      );
    });
  });
}
