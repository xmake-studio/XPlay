import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/data/settings/app_settings.dart';
import 'package:xplay/domain/download_job.dart';
import 'package:xplay/downloads/download_manager.dart';
import 'package:xplay/downloads/rate_governor.dart';
import 'package:xplay/providers.dart';
import 'package:xplay/sources/source_models.dart';
import 'package:xplay/sources/track_source.dart';
import 'package:xplay_core/xplay_core.dart';

import 'support/env.dart';

/// End-to-end tests for the download queue.
///
/// These run the real runner against a real SQLite database, a real byte-level
/// downloader and a real media store on a throwaway directory. Only the
/// provider is faked, so a passing test means bytes really landed on disk and
/// the library row really points at them.
void main() {
  group('a successful download', () {
    test('writes the file, fills in the library row and completes the job',
        () async {
          final env = await newTestEnv();
      final track = env.addTrack(
        title: 'Breaking My Heart',
        artist: 'Lucas Laze',
        source: const SourceRef(provider: 'youtube', id: 'h8nwTmCRD0E'),
      );
      env.offerStream('h8nwTmCRD0E');

      env.downloads.enqueue(track);
      await env.waitForIdle();

      final stored = env.library.track(track.id)!;
      expect(stored.audio, isNotNull, reason: 'the row must point at a file');
      expect(
        File(env.storage.absolutePath(stored.audio!.relativePath)).existsSync(),
        isTrue,
        reason: 'the committed file must exist on disk',
      );
      expect(stored.audio!.sizeBytes, 1024);
      expect(stored.audio!.codec, AudioCodec.opus);
      expect(env.stateOf(track.id), DownloadState.completed);
      expect(env.library.audioPath(stored), isNotNull);
    });

    test('leaves no partial file behind', () async {
      final env = await newTestEnv();
      final track = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'vid1'),
      );
      env.offerStream('vid1');

      env.downloads.enqueue(track);
      await env.waitForIdle();

      final partials = Directory('${env.tempRoot.path}/partial')
          .listSync()
          .whereType<File>()
          .toList();
      expect(partials, isEmpty);
    });

    test('picks the stream closest to the configured quality', () async {
      final env = await newTestEnv(downloadQuality: AudioQuality.compact);
      final track = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'vid1'),
      );
      env.audio.streams['vid1'] = const [
        StreamCandidate(
          url: 'a',
          codec: AudioCodec.opus,
          bitrateKbps: 50,
          sizeBytes: 1024,
          container: 'webm',
        ),
        StreamCandidate(
          url: 'b',
          codec: AudioCodec.opus,
          bitrateKbps: 160,
          sizeBytes: 1024,
          container: 'webm',
        ),
      ];

      env.downloads.enqueue(track);
      await env.waitForIdle();

      expect(env.library.track(track.id)!.audio!.bitrateKbps, 50);
    });

    test('skips a track that is already downloaded', () async {
      final env = await newTestEnv();
      final track = env.addTrack(downloaded: true);
      expect(env.downloads.enqueue(track), isNull);
      expect(env.downloads.jobs, isEmpty);
    });

    test('enqueueing the same track twice keeps one job', () async {
      final env = await newTestEnv();
      final track = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'vid1'),
      );
      env.offerStream('vid1');

      final first = env.downloads.enqueue(track);
      final second = env.downloads.enqueue(track);

      expect(second?.id, first?.id);
      expect(env.downloads.jobs.length, 1);
      await env.waitForIdle();
    });
  });

  group('failures', () {
    test('a permanent source failure is reported once and not retried',
        () async {
          final env = await newTestEnv();
      final track = env.addTrack(
        title: 'Gone',
        source: const SourceRef(provider: 'youtube', id: 'dead'),
      );
      env.audio.resolveFailures['dead'] =
          SourceFailure.unavailable(title: 'Gone');

      env.downloads.enqueue(track);
      await env.waitFor(
        () => env.stateOf(track.id) == DownloadState.failed,
        describe: 'the job to fail',
      );

      final job = env.downloadDao.byTrack(track.id)!;
      expect(job.attempts, 1, reason: 'a permanent failure must not retry');
      expect(job.failure!.message, contains('no longer available'));
      expect(job.failure!.hint, isNotNull);
      expect(env.audio.resolveCalls, ['dead']);
    });

    test('a retryable failure is retried up to the attempt limit', () async {
      final env = await newTestEnv();
      final track = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'flaky'),
      );
      env.audio.resolveFailures['flaky'] =
          NetworkFailure.timeout(what: 'YouTube');

      env.downloads.enqueue(track);
      await env.waitFor(
        () => env.stateOf(track.id) == DownloadState.failed,
        describe: 'the job to exhaust its retries',
      );

      expect(
        env.downloadDao.byTrack(track.id)!.attempts,
        DownloadJob.maxAttempts,
      );
      expect(env.audio.resolveCalls.length, DownloadJob.maxAttempts);
    });

    test('being rate limited is retried, not reported as a bug', () async {
      // The report: "Something went wrong while trying to search YouTube ←
      // ClientException: Redirect limit exceeded ... google_abuse=...". That is
      // Google's bot check, not a fault, and the same search worked minutes
      // later — but as an unexpected failure it was never retried, so the
      // download died on the spot.
      final env = await newTestEnv();
      final track = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'limited'),
      );
      env.offerStream('limited');
      env.audio.resolveFailureQueue['limited'] = [
        const RateLimitFailure(service: 'YouTube'),
      ];

      env.downloads.enqueue(track);
      await env.waitForIdle(timeout: const Duration(seconds: 10));

      expect(env.stateOf(track.id), DownloadState.completed);
      expect(
        env.audio.resolveCalls,
        ['limited', 'limited'],
        reason: 'it backed off and tried again rather than giving up',
      );
    });

    test('a transient failure that clears succeeds on a later attempt',
        () async {
          final env = await newTestEnv();
      final track = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'blip'),
      );
      env.offerStream('blip');
      env.audio.transientFailures['blip'] = 1;

      env.downloads.enqueue(track);
      await env.waitForIdle();

      expect(env.stateOf(track.id), DownloadState.completed);
      expect(env.library.track(track.id)!.audio, isNotNull);
    });

    test('a truncated transfer is rejected rather than stored', () async {
      final env = await newTestEnv();
      final track = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'short'),
      );
      env.offerStream('short', sizeBytes: 100000);

      env.downloads.enqueue(track);
      await env.waitFor(
        () => env.stateOf(track.id) == DownloadState.failed,
        describe: 'the short transfer to fail',
      );

      expect(env.library.track(track.id)!.audio, isNull);
    });

    test('retry() clears the stored failure and runs again', () async {
      final env = await newTestEnv();
      final track = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'later'),
      );
      env.audio.resolveFailures['later'] =
          SourceFailure.unavailable(title: 'Later');

      env.downloads.enqueue(track);
      await env.waitFor(() => env.stateOf(track.id) == DownloadState.failed);

      env.audio.resolveFailures.remove('later');
      env.offerStream('later');
      env.downloads.retry(env.downloadDao.byTrack(track.id)!.id);
      await env.waitForIdle();

      expect(env.stateOf(track.id), DownloadState.completed);
      expect(env.downloadDao.byTrack(track.id)!.failure, isNull);
    });
  });

  group('the queue keeps moving', () {
    test('a track queued behind two failures still downloads', () async {
      // Exactly the situation in the bug report: the top of the queue throws,
      // and everything behind it must still be attempted.
      final env = await newTestEnv(maxConcurrentDownloads: 1);

      final broken1 = env.addTrack(
        title: 'Broken one',
        source: const SourceRef(provider: 'youtube', id: 'bad1'),
      );
      final broken2 = env.addTrack(
        title: 'Broken two',
        source: const SourceRef(provider: 'youtube', id: 'bad2'),
      );
      final good = env.addTrack(
        title: 'Fine',
        source: const SourceRef(provider: 'youtube', id: 'good'),
      );

      env.audio.resolveFailures['bad1'] =
          NetworkFailure.timeout(what: 'YouTube');
      env.audio.resolveFailures['bad2'] =
          SourceFailure.unavailable(title: 'Broken two');
      env.offerStream('good');

      env.downloads.enqueueAll([broken1, broken2, good]);
      await env.waitFor(
        () => env.stateOf(good.id) == DownloadState.completed,
        describe: 'the third track to download despite the two above it',
        timeout: const Duration(seconds: 10),
      );
      await env.waitForIdle(timeout: const Duration(seconds: 10));

      expect(env.stateOf(broken1.id), DownloadState.failed);
      expect(env.stateOf(broken2.id), DownloadState.failed);
    });

    test('pausing and resuming finishes the interrupted download', () async {
      final env = await newTestEnv(maxConcurrentDownloads: 1);
      final track = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'slow'),
      );
      env.offerStream('slow');

      final gate = Completer<void>();
      env.audio.gate = gate;

      env.downloads.enqueue(track);
      await env.waitFor(
        () => env.downloads.activeCount == 1,
        describe: 'the download to start',
      );

      env.downloads.pause();
      gate.complete();
      await env.waitFor(
        () => env.downloads.activeCount == 0,
        describe: 'the paused transfer to unwind',
      );

      // Nothing may be left parked in a state the runner cannot pick up again.
      expect(
        env.stateOf(track.id)!.isActive,
        isFalse,
        reason: 'a paused job must not stay in an active state',
      );

      env.audio.gate = null;
      env.downloads.resume();
      await env.waitForIdle(timeout: const Duration(seconds: 10));

      expect(env.stateOf(track.id), DownloadState.completed);
      expect(env.library.track(track.id)!.audio, isNotNull);
    });

    test('resuming re-queues everything the pause stopped', () async {
      final env = await newTestEnv(maxConcurrentDownloads: 3);
      final tracks = [
        for (var i = 0; i < 3; i++)
          env.addTrack(source: SourceRef(provider: 'youtube', id: 'v$i')),
      ];
      for (var i = 0; i < 3; i++) {
        env.offerStream('v$i');
      }

      final gate = Completer<void>();
      env.audio.gate = gate;

      env.downloads.enqueueAll(tracks);
      await env.waitFor(() => env.downloads.activeCount == 3);

      env.downloads.pause();
      gate.complete();
      await env.waitFor(() => env.downloads.activeCount == 0);

      env.audio.gate = null;
      env.downloads.resume();
      await env.waitForIdle(timeout: const Duration(seconds: 10));

      for (final track in tracks) {
        expect(env.stateOf(track.id), DownloadState.completed, reason: track.id);
      }
    });

    test('a job left paused when the app closed is re-queued at startup',
        () async {
      final env = await newTestEnv(maxConcurrentDownloads: 1);
      final track = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'crashed'),
      );
      env.offerStream('crashed');

      final gate = Completer<void>();
      env.audio.gate = gate;
      env.downloads.enqueue(track);
      await env.waitFor(() => env.downloads.activeCount == 1);
      env.downloads.pause();
      gate.complete();
      await env.waitFor(() => env.downloads.activeCount == 0);

      expect(env.stateOf(track.id), DownloadState.paused);

      // The pause flag only ever lived in memory, so the next launch has to
      // rescue the row itself.
      expect(env.downloadDao.recoverInterrupted(), 1);
      expect(env.stateOf(track.id), DownloadState.queued);
    });

    test('removing an in-flight job does not free its slot early', () async {
      final env = await newTestEnv(maxConcurrentDownloads: 1);
      final first = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'one'),
      );
      final second = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'two'),
      );
      env.offerStream('one');
      env.offerStream('two');

      final gate = Completer<void>();
      env.audio.gate = gate;
      final job = env.downloads.enqueue(first)!;
      env.downloads.enqueue(second);
      await env.waitFor(() => env.downloads.activeCount == 1);

      env.downloads.remove(job.id);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(
        env.downloads.activeCount,
        1,
        reason: 'the removed transfer is still unwinding and still holds the '
            'only slot',
      );

      gate.complete();
      env.audio.gate = null;
      await env.waitForIdle(timeout: const Duration(seconds: 10));
      expect(env.stateOf(second.id), DownloadState.completed);
    });

    test('a job cancelled by the user does not come back on its own',
        () async {
          final env = await newTestEnv();
      final track = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'nope'),
      );
      env.offerStream('nope');
      final gate = Completer<void>();
      env.audio.gate = gate;

      final job = env.downloads.enqueue(track)!;
      await env.waitFor(() => env.downloads.activeCount == 1);

      env.downloads.cancel(job.id);
      gate.complete();
      await env.waitFor(() => env.downloads.activeCount == 0);

      expect(env.stateOf(track.id), DownloadState.cancelled);
    });

    test('never starts more jobs than the concurrency limit', () async {
      final env = await newTestEnv(maxConcurrentDownloads: 2);
      final gate = Completer<void>();
      env.audio.gate = gate;

      final tracks = [
        for (var i = 0; i < 6; i++)
          env.addTrack(source: SourceRef(provider: 'youtube', id: 'c$i')),
      ];
      for (var i = 0; i < 6; i++) {
        env.offerStream('c$i');
      }

      env.downloads.enqueueAll(tracks);
      await env.waitFor(() => env.downloads.activeCount == 2);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(env.downloads.activeCount, 2);

      gate.complete();
      env.audio.gate = null;
      await env.waitForIdle(timeout: const Duration(seconds: 10));
      expect(env.downloads.summary.completed, 6);
    });
  });

  group('one long recording, many tracks', () {
    test('chapters share a single download', () async {
      final env = await newTestEnv();
      const base = 'mix1';
      env.offerStream(base, sizeBytes: 1024);

      final chapters = [
        for (var i = 0; i < 5; i++)
          env.addTrack(
            title: 'Chapter $i',
            duration: const Duration(minutes: 2),
            source: SourceRef(provider: 'youtube', id: '$base#${i * 120}'),
          ),
      ];

      env.downloads.enqueueAll(chapters);
      await env.waitForIdle(timeout: const Duration(seconds: 10));

      final paths = {
        for (final chapter in chapters)
          env.library.track(chapter.id)!.audio!.relativePath,
      };
      expect(paths.length, 1, reason: 'all five must point at the same file');
      expect(
        env.audio.downloadCalls.length,
        1,
        reason: 'the recording must be fetched exactly once',
      );

      for (var i = 0; i < chapters.length; i++) {
        final audio = env.library.track(chapters[i].id)!.audio!;
        expect(audio.clipStart, Duration(seconds: i * 120));
        expect(audio.clipEnd, Duration(seconds: i * 120 + 120));
      }
    });

    test('every finished chapter announces itself', () async {
      // The count the library views watch. They read the database once and
      // hold what they read; the runner writes the finished file straight into
      // it and has no way to tell them. Without a signal here, a track whose
      // row said Done was still reported as never downloaded when played, and
      // quietly queued all over again.
      final env = await newTestEnv();
      const base = 'mix2';
      env.offerStream(base, sizeBytes: 1024);

      final chapters = [
        for (var i = 0; i < 4; i++)
          env.addTrack(
            title: 'Chapter $i',
            duration: const Duration(minutes: 2),
            source: SourceRef(provider: 'youtube', id: '$base#${i * 120}'),
          ),
      ];

      expect(env.downloads.completions, 0);

      env.downloads.enqueueAll(chapters);
      await env.waitForIdle(timeout: const Duration(seconds: 10));

      expect(
        env.downloads.completions,
        chapters.length,
        reason: 'the three that attached to the shared file count too — they '
            'gained a playable track just as much as the one that pulled it',
      );
    });

    test('a broken recording fails its chapters without re-resolving each one',
        () async {
          final env = await newTestEnv();
      const base = 'deadmix';
      env.audio.resolveFailures[base] =
          SourceFailure.unavailable(title: 'Dead mix');

      final chapters = [
        for (var i = 0; i < 6; i++)
          env.addTrack(
            title: 'Chapter $i',
            source: SourceRef(provider: 'youtube', id: '$base#${i * 60}'),
          ),
      ];

      env.downloads.enqueueAll(chapters);
      await env.waitFor(
        () => chapters.every((c) => env.stateOf(c.id) == DownloadState.failed),
        describe: 'every chapter to fail',
        timeout: const Duration(seconds: 10),
      );

      expect(
        env.audio.resolveCalls,
        ['deadmix'],
        reason: 'the same dead recording must be looked up exactly once, not '
            'once per chapter',
      );
    });
  });

  group('what the screens are shown afterwards', () {
    test('a finished download refreshes the library the UI reads', () async {
      final env = await newTestEnv();
      final container = ProviderContainer(
        overrides: [servicesProvider.overrideWithValue(env.services)],
      );
      addTearDown(container.dispose);

      final track = env.addTrack(
        title: 'Waiting for its file',
        source: const SourceRef(provider: 'youtube', id: 'song'),
      );
      env.offerStream('song', sizeBytes: 1024);

      // A screen watching the list, as one always is in the running app, and
      // holding the answer it got — which at this point says no file.
      final subscription = container.listen(libraryTracksProvider, (_, _) {});
      addTearDown(subscription.close);
      expect(container.read(libraryTracksProvider).single.isDownloaded, isFalse);

      env.downloads.enqueue(track);
      await env.waitForIdle(timeout: const Duration(seconds: 10));

      expect(
        container.read(libraryTracksProvider).single.isDownloaded,
        isTrue,
        reason: 'the screen is still offering the copy it read before the file '
            'existed, which is what made a downloaded track unplayable',
      );
    });
  });

  group('removal', () {
    test('remove() takes the row out of the queue', () async {
      final env = await newTestEnv();
      final track = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'r1'),
      );
      env.offerStream('r1');
      final gate = Completer<void>();
      env.audio.gate = gate;

      final job = env.downloads.enqueue(track)!;
      await env.waitFor(() => env.downloads.activeCount == 1);

      env.downloads.remove(job.id);
      expect(env.downloadDao.byId(job.id), isNull);
      expect(env.downloads.jobs, isEmpty);

      gate.complete();
      await env.waitFor(() => env.downloads.activeCount == 0);
      expect(env.library.track(track.id)!.audio, isNull);
    });

    test('clearFinished keeps failures and pending work', () async {
      final env = await newTestEnv();
      final done = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'done'),
      );
      final broken = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'brk'),
      );
      env.offerStream('done');
      env.audio.resolveFailures['brk'] =
          SourceFailure.unavailable(title: 'Broken');

      env.downloads.enqueueAll([done, broken]);
      await env.waitFor(
        () =>
            env.stateOf(done.id) == DownloadState.completed &&
            env.stateOf(broken.id) == DownloadState.failed,
        timeout: const Duration(seconds: 10),
      );

      env.downloads.clearFinished();

      expect(env.downloadDao.byTrack(done.id), isNull);
      expect(env.stateOf(broken.id), DownloadState.failed);
    });

    test('a track deleted while queued drops its job silently', () async {
      final env = await newTestEnv(maxConcurrentDownloads: 1);
      final blocker = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'blocker'),
      );
      final doomed = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'doomed'),
      );
      env.offerStream('blocker');
      env.offerStream('doomed');

      final gate = Completer<void>();
      env.audio.gate = gate;
      env.downloads.enqueueAll([blocker, doomed]);
      await env.waitFor(() => env.downloads.activeCount == 1);

      // The row disappears entirely, as a purge would do.
      env.database.raw
          .execute('DELETE FROM tracks WHERE id = ?', [doomed.id]);

      gate.complete();
      env.audio.gate = null;
      await env.waitFor(
        () => env.downloadDao.byTrack(doomed.id) == null,
        describe: 'the orphaned job to be dropped',
        timeout: const Duration(seconds: 10),
      );
      expect(env.stateOf(blocker.id), DownloadState.completed);
    });
  });

  group('enrichment', () {
    test('artwork and lyrics are fetched after the audio lands', () async {
      final env = await newTestEnv(
        autoFetchArtwork: false,
        autoFetchLyrics: true,
      );
      final track = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'rich'),
      );
      env.offerStream('rich');
      env.lyrics.result = Lyrics(
        trackId: track.id,
        source: 'lrclib',
        fetchedAt: DateTime.now().toUtc(),
        plainText: 'la la la',
      );

      env.downloads.enqueue(track);
      await env.waitForIdle();
      await env.waitFor(
        () => env.library.lyrics(track.id) != null,
        describe: 'lyrics to be stored',
      );

      expect(env.library.lyrics(track.id)!.plainText, 'la la la');
    });

    test('the cover is cached even when the catalogue has never heard of it',
        () async {
      // The bug: artwork was only saved inside the "metadata came back" branch,
      // so anything Deezer does not know — self-released tracks, mixes, every
      // song cut out of a compilation — kept a perfectly good thumbnail URL
      // and showed the placeholder note forever.
      final env = await newTestEnv(autoFetchArtwork: true);
      final track = env.library.create(
        title: 'Something obscure',
        artist: 'Nobody in particular',
        duration: const Duration(minutes: 3),
        source: const SourceRef(provider: 'youtube', id: 'art1'),
        artworkUrl: 'https://img.invalid/thumb.jpg',
      );
      env.library.save(track);
      env.offerStream('art1');
      // Deezer knows nothing about it.
      env.metadata.result = null;

      env.downloads.enqueue(track);
      await env.waitForIdle();
      await env.waitFor(
        () => env.library.track(track.id)?.artworkPath != null,
        describe: 'the cover to be cached',
      );

      final stored = env.library.track(track.id)!;
      expect(env.artwork.requested, ['https://img.invalid/thumb.jpg']);
      expect(
        File(env.storage.absolutePath(stored.artworkPath!)).existsSync(),
        isTrue,
        reason: 'the bytes have to reach the disk, not just the row',
      );
    });

    test("the catalogue's cover wins over the source's thumbnail", () async {
      final env = await newTestEnv(autoFetchArtwork: true);
      final track = env.library.create(
        title: 'Known song',
        artist: 'Known artist',
        duration: const Duration(minutes: 3),
        source: const SourceRef(provider: 'youtube', id: 'art2'),
        artworkUrl: 'https://img.invalid/video-still.jpg',
      );
      env.library.save(track);
      env.offerStream('art2');
      env.metadata.result = const TrackMetadata(
        album: 'An Album',
        artworkUrl: 'https://img.invalid/album-cover.jpg',
      );

      env.downloads.enqueue(track);
      await env.waitForIdle();
      await env.waitFor(
        () => env.library.track(track.id)?.artworkPath != null,
        describe: 'the cover to be cached',
      );

      expect(
        env.artwork.requested,
        ['https://img.invalid/album-cover.jpg'],
        reason: 'square album art beats a video still with a face on it',
      );
    });

    test('a cover that cannot be fetched is not fatal', () async {
      final env = await newTestEnv(autoFetchArtwork: true);
      final track = env.library.create(
        title: 'Gone cover',
        artist: 'Someone',
        duration: const Duration(minutes: 3),
        source: const SourceRef(provider: 'youtube', id: 'art3'),
        artworkUrl: 'https://img.invalid/404.jpg',
      );
      env.library.save(track);
      env.offerStream('art3');
      env.artwork.status = 404;

      env.downloads.enqueue(track);
      await env.waitForIdle();

      expect(env.stateOf(track.id), DownloadState.completed);
      expect(env.library.track(track.id)!.artworkPath, isNull);
    });

    test('an enrichment bumps the counter the views watch', () async {
      // Artwork lands seconds after the download does, and nothing above the
      // queue is told. Without a counter of its own the library went on
      // drawing the placeholder until something unrelated forced a re-query.
      final env = await newTestEnv(autoFetchArtwork: true);
      final track = env.library.create(
        title: 'Late cover',
        artist: 'Someone',
        duration: const Duration(minutes: 3),
        source: const SourceRef(provider: 'youtube', id: 'art4'),
        artworkUrl: 'https://img.invalid/cover.jpg',
      );
      env.library.save(track);

      final before = env.downloads.enrichments;
      await env.downloads.enrich(track);

      expect(env.downloads.enrichments, greaterThan(before));
    });

    test('a second pass fills in what the first one missed', () async {
      final env = await newTestEnv(autoFetchArtwork: true);
      final track = env.library.create(
        title: 'Retried',
        artist: 'Someone',
        duration: const Duration(minutes: 3),
        source: const SourceRef(provider: 'youtube', id: 'art5'),
        artworkUrl: 'https://img.invalid/cover.jpg',
      );
      env.library.save(track);

      // The provider was down when the track was imported.
      env.artwork.status = 500;
      await env.downloads.enrich(track);
      expect(env.library.track(track.id)!.artworkPath, isNull);

      env.artwork.status = 200;
      final touched = await env.downloads.enrichMissing([track]);

      expect(touched, 1);
      expect(env.library.track(track.id)!.artworkPath, isNotNull);
    });

    group('find missing artwork', () {
      test('only the tracks without a cover are looked at', () async {
        final env = await newTestEnv(autoFetchArtwork: true);
        final withCover = env.library.create(
          title: 'Has one',
          artist: 'Someone',
          duration: const Duration(minutes: 3),
          source: const SourceRef(provider: 'youtube', id: 'miss1'),
          artworkUrl: 'https://img.invalid/have.jpg',
        );
        env.library.save(withCover);
        await env.downloads.enrich(withCover);
        expect(env.library.track(withCover.id)!.artworkPath, isNotNull);

        final without = env.library.create(
          title: 'Has none',
          artist: 'Someone',
          duration: const Duration(minutes: 3),
          source: const SourceRef(provider: 'youtube', id: 'miss2'),
          artworkUrl: 'https://img.invalid/want.jpg',
        );
        env.library.save(without);

        env.artwork.requested.clear();
        final found = await env.downloads.findMissingArtwork([
          env.library.track(withCover.id)!,
          without,
        ]);

        expect(found, 1);
        expect(env.artwork.requested, ['https://img.invalid/want.jpg']);
        expect(env.library.track(without.id)!.artworkPath, isNotNull);
      });

      test('a known cover URL is fetched without asking the catalogue',
          () async {
        // The usual reason a cover is missing: the lookup worked and stored the
        // URL, and only the image download failed. Asking Deezer again is two
        // requests spent to be told what is already in the row.
        final env = await newTestEnv(autoFetchArtwork: true);
        final track = env.library.create(
          title: 'Image failed',
          artist: 'Someone',
          duration: const Duration(minutes: 3),
          source: const SourceRef(provider: 'youtube', id: 'miss3'),
          artworkUrl: 'https://img.invalid/known.jpg',
        );
        env.library.save(track);

        final lookupsBefore = env.metadata.lookupCalls;
        final found = await env.downloads.findMissingArtwork([track]);

        expect(found, 1);
        expect(env.metadata.lookupCalls, lookupsBefore);
        expect(env.library.track(track.id)!.artworkPath, isNotNull);
      });

      test('no lyrics are searched for', () async {
        // The whole point of the narrow pass: a playlist where a few covers are
        // missing must not turn into a lyrics search over all of it.
        final env = await newTestEnv(autoFetchArtwork: true);
        final track = env.library.create(
          title: 'Covers only',
          artist: 'Someone',
          duration: const Duration(minutes: 3),
          source: const SourceRef(provider: 'youtube', id: 'miss4'),
          artworkUrl: 'https://img.invalid/cover.jpg',
        );
        env.library.save(track);

        await env.downloads.findMissingArtwork([track]);

        expect(env.lyrics.findCalls, 0);
      });

      test('progress is reported as it goes', () async {
        final env = await newTestEnv(autoFetchArtwork: true);
        final tracks = [
          for (var i = 0; i < 3; i++)
            env.library.create(
              title: 'Track $i',
              artist: 'Someone',
              duration: const Duration(minutes: 3),
              source: SourceRef(provider: 'youtube', id: 'prog$i'),
              artworkUrl: 'https://img.invalid/$i.jpg',
            ),
        ];
        for (final track in tracks) {
          env.library.save(track);
        }

        final seen = <String>[];
        await env.downloads.findMissingArtwork(
          tracks,
          onProgress: (done, total) => seen.add('$done/$total'),
        );

        expect(seen, ['0/3', '1/3', '2/3', '3/3']);
      });
    });

    test('the source thumbnail is used when the catalogue cover will not load',
        () async {
      // The catalogue's cover rightly wins the field, but if its image cannot
      // be fetched, the thumbnail the download already came with is a real
      // cover and the only one left. It used to be overwritten and lost.
      final env = await newTestEnv(autoFetchArtwork: true);
      final track = env.library.create(
        title: 'Fallback',
        artist: 'Someone',
        duration: const Duration(minutes: 3),
        source: const SourceRef(provider: 'youtube', id: 'fall1'),
        artworkUrl: 'https://img.invalid/thumbnail.jpg',
      );
      env.library.save(track);
      env.metadata.result = const TrackMetadata(
        artworkUrl: 'https://catalogue.invalid/cover.jpg',
      );
      // Only the catalogue's host is unreachable.
      env.artwork.failFor = (url) => url.contains('catalogue.invalid');

      await env.downloads.enrich(track);

      final stored = env.library.track(track.id)!;
      expect(stored.artworkPath, isNotNull);
      expect(
        env.artwork.requested,
        contains('https://img.invalid/thumbnail.jpg'),
      );
    });

    test("a playlist's own cover is cached beside the music", () async {
      // The thumbnail the playlist was imported with is a better preview than
      // any mosaic built out of its tracks, and it has to survive going
      // offline, so it is fetched once and stored like every other cover.
      final env = await newTestEnv(autoFetchArtwork: true);
      final playlist = env.library.createPlaylist(
        name: 'Imported set',
        origin: PlaylistOrigin.youtube,
        artworkUrl: 'https://img.invalid/playlist.jpg',
      );

      await env.downloads.cachePlaylistArtwork(playlist);

      final stored = env.library.playlist(playlist.id)!;
      expect(env.artwork.requested, ['https://img.invalid/playlist.jpg']);
      expect(stored.artworkPath, isNotNull);
      expect(
        File(env.storage.absolutePath(stored.artworkPath!)).existsSync(),
        isTrue,
      );
    });

    test('a playlist cover that will not download changes nothing', () async {
      final env = await newTestEnv(autoFetchArtwork: true);
      final playlist = env.library.createPlaylist(
        name: 'Imported set',
        artworkUrl: 'https://img.invalid/gone.jpg',
      );
      env.artwork.status = 404;

      await env.downloads.cachePlaylistArtwork(playlist);

      expect(env.library.playlist(playlist.id)!.artworkPath, isNull);
    });

    test('a cover that lands mid-download survives the download finishing',
        () async {
      // Imports now start the artwork lookup immediately rather than waiting
      // for the audio, so the two overlap. Each used to write the whole row
      // from the copy it began with, so whichever finished second undid the
      // other — usually leaving a downloaded track with no cover.
      final env = await newTestEnv(autoFetchArtwork: true);
      final track = env.library.create(
        title: 'Overlapping',
        artist: 'Someone',
        duration: const Duration(minutes: 3),
        source: const SourceRef(provider: 'youtube', id: 'race1'),
        artworkUrl: 'https://img.invalid/cover.jpg',
      );
      env.library.save(track);
      env.offerStream('race1');

      // The lookup wins the race, from the stale pre-download snapshot.
      await env.downloads.enrich(track);
      expect(env.library.track(track.id)!.artworkPath, isNotNull);

      env.downloads.enqueue(track);
      await env.waitForIdle();

      final stored = env.library.track(track.id)!;
      expect(stored.isDownloaded, isTrue);
      expect(stored.artworkPath, isNotNull, reason: 'the cover must survive');
    });

    group('searching again for a cover that is wrong', () {
      test('throws the stored one away and fetches a new one', () async {
        // `enrichMissing` skips anything that already has a cover, which is
        // right for the automatic pass and useless to someone looking at the
        // wrong picture: it did nothing at all for them.
        final env = await newTestEnv(autoFetchArtwork: true);
        final track = env.library.create(
          title: 'Murder In My Mind',
          artist: 'Kordhell',
          duration: const Duration(minutes: 3),
          source: const SourceRef(provider: 'youtube', id: 'again1'),
          artworkUrl: 'https://img.invalid/wrong.jpg',
        );
        env.library.save(track);
        await env.downloads.enrich(track);

        final wrongPath = env.library.track(track.id)!.artworkPath;
        expect(wrongPath, isNotNull);
        final wrongFile = File(env.storage.absolutePath(wrongPath!));
        expect(wrongFile.existsSync(), isTrue);

        env.metadata.result = const TrackMetadata(
          artworkUrl: 'https://img.invalid/right.jpg',
        );
        env.artwork.requested.clear();

        await env.downloads
            .refetchArtworkAndLyrics([env.library.track(track.id)!]);

        expect(env.artwork.requested, ['https://img.invalid/right.jpg']);
        expect(env.library.track(track.id)!.artworkPath, isNotNull);
      });

      test('a stale "no lyrics here" verdict is cleared too', () async {
        final env = await newTestEnv(autoFetchLyrics: true);
        final track = env.addTrack(title: 'Retry me');
        env.lyrics.result = null;
        await env.downloads.enrich(track);
        expect(env.library.lyricsChecked(track.id), isTrue);

        env.lyrics.result = Lyrics(
          trackId: track.id,
          source: 'lrclib',
          fetchedAt: DateTime.now().toUtc(),
          plainText: 'found at last',
        );
        await env.downloads.refetchArtworkAndLyrics([track]);

        expect(env.library.lyrics(track.id)?.plainText, 'found at last');
      });

      test('it runs even when the automatic lookups are switched off',
          () async {
        // The setting means "do this for me as tracks arrive". Someone who has
        // pressed the button has asked for this track, now.
        final env = await newTestEnv(
          autoFetchArtwork: false,
          autoFetchLyrics: false,
        );
        final track = env.library.create(
          title: 'Manual',
          artist: 'Someone',
          duration: const Duration(minutes: 3),
          source: const SourceRef(provider: 'youtube', id: 'manual1'),
          artworkUrl: 'https://img.invalid/cover.jpg',
        );
        env.library.save(track);

        await env.downloads.refetchArtworkAndLyrics([track]);

        expect(env.library.track(track.id)!.artworkPath, isNotNull);
      });
    });

    test('a lyrics lookup that throws does not fail the download', () async {
      final env = await newTestEnv(autoFetchLyrics: true);
      final track = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'nolyr'),
      );
      env.offerStream('nolyr');
      env.lyrics.throws = StateError('lrclib exploded');

      env.downloads.enqueue(track);
      await env.waitForIdle();

      expect(env.stateOf(track.id), DownloadState.completed);
    });
  });

  group('matching a metadata-only source', () {
    test('a Spotify track is matched to real audio before downloading',
        () async {
          final env = await newTestEnv();
      final track = env.addTrack(
        title: 'Around the World',
        artist: 'Daft Punk',
        duration: const Duration(minutes: 7, seconds: 9),
        source: const SourceRef(provider: 'spotify', id: 'sp1'),
      );
      env.audio.searchResults = [
        const SourceTrackFixture(
          id: 'ytmatch',
          title: 'Around the World',
          artist: 'Daft Punk',
          seconds: 429,
        ).build(),
      ];
      env.offerStream('ytmatch');

      env.downloads.enqueue(track);
      await env.waitForIdle(timeout: const Duration(seconds: 10));

      final stored = env.library.track(track.id)!;
      expect(stored.source!.provider, 'youtube');
      expect(stored.source!.id, 'ytmatch');
      expect(stored.audio, isNotNull);
    });

    test('a track with no confident match fails with an actionable hint',
        () async {
          final env = await newTestEnv();
      final track = env.addTrack(
        title: 'Very Obscure Song',
        artist: 'Nobody',
        source: const SourceRef(provider: 'spotify', id: 'sp2'),
      );
      env.audio.searchResults = const [];

      env.downloads.enqueue(track);
      await env.waitFor(
        () => env.stateOf(track.id) == DownloadState.failed,
        timeout: const Duration(seconds: 10),
      );

      expect(
        env.downloadDao.byTrack(track.id)!.failure!.hint,
        contains('Search for it manually'),
      );
    });
  });

  // The ref the matcher writes outlives the file it fetched, and the download
  // path only matches a track whose ref is *not* already an audio source. So a
  // track matched to the wrong recording was re-fetched from that same wrong
  // recording every time, and "re-download" could not change the one thing the
  // user wanted changed.
  group('undoing a bad match', () {
    test('re-downloading goes back to the source it was imported under',
        () async {
      final env = await newTestEnv();
      final track = env.addTrack(
        title: 'Dancing on the Edge',
        artist: 'Gaijin Entertainment',
        source: const SourceRef(provider: 'spotify', id: 'sp1'),
      );
      // What the queue writes once the matcher has chosen. Both refs are now
      // recorded against the track.
      env.library.save(
        track.copyWith(source: const SourceRef(provider: 'youtube', id: 'bad')),
      );

      final reset = env.downloads.forgetMatch(env.library.track(track.id)!);

      expect(reset.source, const SourceRef(provider: 'spotify', id: 'sp1'));
      expect(
        env.library.track(track.id)!.source,
        const SourceRef(provider: 'spotify', id: 'sp1'),
        reason: 'the reset has to be saved, not just returned',
      );
    });

    test('the next download then picks a different recording', () async {
      final env = await newTestEnv();
      final track = env.addTrack(
        title: 'Dancing on the Edge',
        artist: 'Gaijin Entertainment',
        duration: const Duration(seconds: 200),
        source: const SourceRef(provider: 'spotify', id: 'sp1'),
      );
      env.library.save(
        track.copyWith(source: const SourceRef(provider: 'youtube', id: 'bad')),
      );
      env.audio.searchResults = [
        const SourceTrackFixture(
          id: 'right',
          title: 'Dancing on the Edge',
          artist: 'Gaijin Entertainment',
          seconds: 200,
        ).build(),
      ];
      env.offerStream('right');

      env.downloads.enqueue(env.downloads.forgetMatch(env.library.track(track.id)!));
      await env.waitForIdle(timeout: const Duration(seconds: 10));

      final stored = env.library.track(track.id)!;
      expect(stored.source, const SourceRef(provider: 'youtube', id: 'right'));
      expect(stored.audio, isNotNull);
    });

    // The button's whole promise, and what it did not keep. Putting the ref
    // back to the origin makes the matcher run again; it does not make it
    // reach a different conclusion, so a search that still returns the
    // rejected upload — and it will, it is still the best-scoring thing there
    // — handed back the identical recording. The file was deleted and
    // downloaded again, byte for byte, and the row came straight back to the
    // review list.
    test('and never the recording that was just rejected', () async {
      final env = await newTestEnv();
      final track = env.addTrack(
        title: 'Dancing on the Edge',
        artist: 'Gaijin Entertainment',
        duration: const Duration(seconds: 200),
        source: const SourceRef(provider: 'spotify', id: 'sp1'),
      );
      env.library.save(
        track.copyWith(source: const SourceRef(provider: 'youtube', id: 'bad')),
      );
      // The rejected upload scores highest and is still first in the results.
      env.audio.searchResults = [
        const SourceTrackFixture(
          id: 'bad',
          title: 'Dancing on the Edge',
          artist: 'Gaijin Entertainment',
          seconds: 200,
        ).build(),
        const SourceTrackFixture(
          id: 'other',
          title: 'Dancing on the Edge',
          artist: 'Gaijin Entertainment',
          seconds: 200,
        ).build(),
      ];
      env.offerStream('other');

      env.downloads
          .enqueue(env.downloads.forgetMatch(env.library.track(track.id)!));
      await env.waitForIdle(timeout: const Duration(seconds: 10));

      expect(
        env.library.track(track.id)!.source,
        const SourceRef(provider: 'youtube', id: 'other'),
      );
    });

    test('choosing a recording downloads it and clears the failed row',
        () async {
      final env = await newTestEnv();
      final track = env.addTrack(
        title: 'Dancing on the Edge',
        artist: 'Gaijin Entertainment',
        duration: Duration.zero,
        source: const SourceRef(provider: 'spotify', id: 'sp1'),
      );
      // The queue tried and gave up, which is how the picker gets opened.
      env.audio.searchResults = const [];
      env.downloads.enqueue(track);
      await env.waitFor(
        () => env.stateOf(track.id) == DownloadState.failed,
        timeout: const Duration(seconds: 10),
      );

      env.offerStream('chosen');
      await env.downloads.useSource(
        env.library.track(track.id)!,
        const SourceTrackFixture(
          id: 'chosen',
          title: 'Dancing on the Edge',
          artist: 'War Thunder OST',
          seconds: 200,
        ).build(),
      );
      await env.waitForIdle(timeout: const Duration(seconds: 10));

      final stored = env.library.track(track.id)!;
      expect(stored.source, const SourceRef(provider: 'youtube', id: 'chosen'));
      expect(stored.audio, isNotNull);
      expect(
        stored.duration,
        const Duration(seconds: 200),
        reason: 'an import with no length takes the chosen upload\'s',
      );
      expect(env.stateOf(track.id), DownloadState.completed);
      expect(
        env.downloadDao.byTrack(track.id)!.failure,
        isNull,
        reason: 'the old error was about a recording nobody is fetching now',
      );
    });

    test('choosing replaces the file a wrong match already produced', () async {
      final env = await newTestEnv();
      final track = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'wrong'),
        downloaded: true,
      );
      env.offerStream('right');

      await env.downloads.useSource(
        track,
        const SourceTrackFixture(
          id: 'right',
          title: 'Song',
          artist: 'Artist',
          seconds: 180,
        ).build(),
      );
      await env.waitForIdle(timeout: const Duration(seconds: 10));

      final stored = env.library.track(track.id)!;
      expect(stored.source, const SourceRef(provider: 'youtube', id: 'right'));
      expect(stored.audio, isNotNull);
      expect(env.stateOf(track.id), DownloadState.completed);
    });

    test('a track the user picked out themselves is left alone', () async {
      // Added straight from a YouTube or SoundCloud search: that upload *is*
      // the track, and re-downloading must not go looking for a different one.
      final env = await newTestEnv();
      final track = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'chosen'),
      );

      expect(
        env.downloads.forgetMatch(track).source,
        const SourceRef(provider: 'youtube', id: 'chosen'),
      );
    });
  });

  group('a queue the size of an imported library', () {
    /// Roughly what a Spotify export produces: a metadata-only source and no
    /// length, because the export does not carry one.
    List<Track> exportTracks(TestEnv env, int count) => [
          for (var index = 0; index < count; index++)
            env.addTrack(
              title: 'Song $index',
              artist: 'Artist $index',
              duration: Duration.zero,
              source: SourceRef(provider: 'spotify', id: 'sp$index'),
            ),
        ];

    test('queuing hundreds of tracks announces itself once', () async {
      final env = await newTestEnv();
      env.downloads.pause();
      final tracks = exportTracks(env, 400);

      var notifications = 0;
      env.downloads.addListener(() => notifications++);

      env.downloads.enqueueAll(tracks);

      expect(env.downloads.summary.pending, 400);
      expect(
        notifications,
        1,
        reason: 'one write, one announcement — not one per track',
      );
    });

    test('re-queuing skips what is already in flight and replaces what is not',
        () async {
      final env = await newTestEnv();
      env.downloads.pause();
      final tracks = exportTracks(env, 5);

      env.downloads.enqueueAll(tracks);
      final firstIds = {
        for (final track in tracks) env.downloadDao.byTrack(track.id)!.id,
      };
      // One finished, one still waiting.
      final done = env.downloadDao.byTrack(tracks.first.id)!;
      env.downloadDao.update(done.copyWith(state: DownloadState.completed));

      env.downloads.enqueueAll(tracks);

      expect(env.downloadDao.all().length, 5, reason: 'no duplicate rows');
      expect(
        env.downloadDao.byTrack(tracks.first.id)!.id,
        isNot(firstIds.first),
        reason: 'the finished job was replaced by a fresh one',
      );
      expect(env.downloadDao.byTrack(tracks.first.id)!.state,
          DownloadState.queued);
    });

    test('the screen is handed the head of the queue, not all of it', () async {
      final env = await newTestEnv();
      env.downloads.pause();
      env.downloads.enqueueAll(exportTracks(env, 400));

      expect(env.downloads.jobs.length, DownloadManager.queueViewLimit);
      expect(env.downloads.allJobs.length, 400);
      // The summary still counts every row, which is what the screen reports.
      expect(env.downloads.summary.total, 400);
    });

    test('resuming a paused import is one statement, not one per track',
        () async {
      final env = await newTestEnv();
      env.downloads.pause();
      env.downloads.enqueueAll(exportTracks(env, 300));
      for (final job in env.downloadDao.all()) {
        env.downloadDao.update(job.copyWith(state: DownloadState.paused));
      }

      var notifications = 0;
      env.downloads.addListener(() => notifications++);
      env.downloads.resume();
      env.downloads.pause();

      expect(env.downloads.summary.pending, 300);
      // A handful — the resume itself, the jobs it started, the pause — and
      // crucially not one per row.
      expect(notifications, lessThan(10));

      // The jobs the resume started are still unwinding; let them, so none
      // lands on a database the teardown has already closed.
      await env.waitFor(() => env.downloads.activeCount == 0);
    });

    test('retrying every failure clears them in one pass', () async {
      final env = await newTestEnv();
      env.downloads.pause();
      env.downloads.enqueueAll(exportTracks(env, 200));
      for (final job in env.downloadDao.all()) {
        env.downloadDao.update(
          job.copyWith(
            state: DownloadState.failed,
            attempts: 3,
            failure: const StoredFailure(code: 'x', message: 'no'),
          ),
        );
      }

      var notifications = 0;
      env.downloads.addListener(() => notifications++);
      env.downloads.retryAllFailed();

      expect(env.downloads.summary.failed, 0);
      expect(env.downloads.summary.pending, 200);
      expect(env.downloadDao.all().first.attempts, 0);
      expect(env.downloadDao.all().first.failure, isNull);
      expect(notifications, 1);
    });

    test('finished rows are listed newest first, below the failures',
        () async {
      final env = await newTestEnv();
      env.downloads.pause();
      final tracks = exportTracks(env, 4);
      env.downloads.enqueueAll(tracks);

      // Queued in order 0..3, finished in the order 2, 0, 3, and 1 failed
      // between them.
      final base = DateTime.utc(2026, 1, 1);
      void finish(int index, int minute, {bool failed = false}) {
        final job = env.downloadDao.byTrack(tracks[index].id)!;
        env.downloadDao.update(
          job.copyWith(
            state: failed ? DownloadState.failed : DownloadState.completed,
            failure: failed
                ? const StoredFailure(code: 'x', message: 'no')
                : null,
            updatedAt: base.add(Duration(minutes: minute)),
          ),
        );
      }

      finish(2, 1);
      finish(1, 2, failed: true);
      finish(0, 3);
      finish(3, 4);

      expect(
        [
          for (final job in env.downloadDao.all())
            tracks.indexWhere((track) => track.id == job.trackId),
        ],
        [1, 3, 0, 2],
      );
    });

    test('a finished row never shows an earlier attempt\'s error', () async {
      final env = await newTestEnv();
      env.downloads.pause();
      final track = exportTracks(env, 1).single;
      env.downloads.enqueueAll([track]);

      // What older versions left behind: done, with the error still stored.
      final job = env.downloadDao.byTrack(track.id)!;
      env.downloadDao.update(
        job.copyWith(
          state: DownloadState.completed,
          failure: const StoredFailure(code: 'timeout', message: 'slow'),
        ),
      );

      expect(env.downloadDao.byTrack(track.id)!.failure, isNull);
    });

    test('a track with no length costs one search, not three', () async {
      final env = await newTestEnv();
      final track = env.addTrack(
        title: 'Nightcall',
        artist: 'Kavinsky',
        album: 'OutRun',
        // What an export gives us: a name and nothing to check it against.
        duration: Duration.zero,
        source: const SourceRef(provider: 'spotify', id: 'sp-nolength'),
      );
      env.audio.searchResults = [
        const SourceTrackFixture(
          id: 'ytnight',
          title: 'Nightcall',
          artist: 'Kavinsky',
          seconds: 258,
        ).build(),
      ];
      env.offerStream('ytnight');

      env.downloads.enqueue(track);
      await env.waitForIdle(timeout: const Duration(seconds: 10));

      expect(env.audio.searchCalls.length, 1);
    });

    test('a matched track finally learns how long it is', () async {
      final env = await newTestEnv();
      final track = env.addTrack(
        title: 'Nightcall',
        artist: 'Kavinsky',
        duration: Duration.zero,
        source: const SourceRef(provider: 'spotify', id: 'sp-len'),
      );
      env.audio.searchResults = [
        const SourceTrackFixture(
          id: 'ytlen',
          title: 'Nightcall',
          artist: 'Kavinsky',
          seconds: 258,
        ).build(),
      ];
      env.offerStream('ytlen');

      env.downloads.enqueue(track);
      await env.waitForIdle(timeout: const Duration(seconds: 10));

      expect(
        env.library.track(track.id)!.duration,
        const Duration(seconds: 258),
      );
    });

    test('a known length is kept, not overwritten by the match', () async {
      final env = await newTestEnv();
      final track = env.addTrack(
        title: 'Around the World',
        artist: 'Daft Punk',
        duration: const Duration(minutes: 7, seconds: 9),
        source: const SourceRef(provider: 'spotify', id: 'sp-keep'),
      );
      env.audio.searchResults = [
        const SourceTrackFixture(
          id: 'ytatw',
          title: 'Around the World',
          artist: 'Daft Punk',
          seconds: 427,
        ).build(),
      ];
      env.offerStream('ytatw');

      env.downloads.enqueue(track);
      await env.waitForIdle(timeout: const Duration(seconds: 10));

      expect(
        env.library.track(track.id)!.duration,
        const Duration(minutes: 7, seconds: 9),
      );
    });
  });

  group('being refused by the provider', () {
    test('the refused source rests, and the track is not blamed', () async {
      final env = await newTestEnv(
        cooldownSteps: const [Duration(seconds: 30)],
      );
      final track = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'limited'),
      );
      env.offerStream('limited');
      env.audio.resolveFailureQueue['limited'] = [
        const RateLimitFailure(service: 'YouTube'),
      ];

      env.downloads.enqueue(track);
      await env.waitFor(
        () => env.downloads.isThrottled,
        describe: 'the refused source to be rested',
      );

      final job = env.downloadDao.byTrack(track.id)!;
      expect(job.state, DownloadState.queued);
      expect(job.attempts, 0, reason: 'a refusal is not the track\'s fault');
      expect(job.failure, isNull, reason: 'nothing is wrong with this row');
      expect(env.downloads.health.isAvailable('youtube'), isFalse);
      expect(
        env.downloads.health.isAvailable('soundcloud'),
        isTrue,
        reason: 'one provider refusing says nothing about the other',
      );
      expect(
        env.downloads.isRateLimited,
        isFalse,
        reason: 'there is still somewhere to fetch from',
      );
    });

    test('work on another source carries on while one rests', () async {
      final env = await newTestEnv(
        cooldownSteps: const [Duration(seconds: 30)],
      );

      final blocked = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'limited'),
      );
      env.audio.resolveFailures['limited'] = const RateLimitFailure(
        service: 'YouTube',
      );
      env.downloads.enqueue(blocked);
      await env.waitFor(() => env.downloads.isThrottled);

      // The whole queue used to stop here, which meant a YouTube block took
      // the SoundCloud downloads down with it — for a quarter of an hour, at
      // the top of the ladder.
      final elsewhere = env.addTrack(
        source: const SourceRef(provider: 'soundcloud', id: 'sc1'),
      );
      env.offerStream('sc1', from: env.fallback);
      env.downloads.enqueue(elsewhere);

      await env.waitFor(
        () => env.stateOf(elsewhere.id) == DownloadState.completed,
        timeout: const Duration(seconds: 10),
        describe: 'the unaffected source to keep working',
      );
    });

    test('a rest can be cut short', () async {
      final env = await newTestEnv(
        cooldownSteps: const [Duration(seconds: 30)],
      );
      final track = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'limited'),
      );
      env.offerStream('limited');
      env.audio.resolveFailureQueue['limited'] = [
        const RateLimitFailure(service: 'YouTube'),
      ];

      env.downloads.enqueue(track);
      await env.waitFor(() => env.downloads.isThrottled);

      env.downloads.resumeNow();
      expect(env.downloads.health.isAvailable('youtube'), isTrue);

      await env.waitForIdle(timeout: const Duration(seconds: 10));
      expect(env.stateOf(track.id), DownloadState.completed);
    });

    test('repeated refusals never mark the track failed', () async {
      final env = await newTestEnv();
      final track = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'blocked'),
      );
      env.audio.resolveFailures['blocked'] = const RateLimitFailure(
        service: 'YouTube',
      );

      env.downloads.enqueue(track);
      // Three rounds of refusal, rest and retry. Quick alone, and slower than
      // the default five seconds when the whole suite shares the machine.
      await env.waitFor(
        () => env.audio.resolveCalls.length >= 3,
        timeout: const Duration(seconds: 20),
      );

      final job = env.downloadDao.byTrack(track.id)!;
      expect(job.state, isNot(DownloadState.failed));
      expect(job.attempts, 0);
    });

    test('the throttle eases after a run of clean downloads', () async {
      final env = await newTestEnv();
      final blocked = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'once'),
      );
      env.offerStream('once');
      env.audio.resolveFailureQueue['once'] = [
        const RateLimitFailure(service: 'YouTube'),
      ];
      env.downloads.enqueue(blocked);

      for (var index = 0; index < 6; index++) {
        final track = env.addTrack(
          source: SourceRef(provider: 'youtube', id: 'ok$index'),
        );
        env.offerStream('ok$index');
        env.downloads.enqueue(track);
      }

      await env.waitForIdle(timeout: const Duration(seconds: 20));

      expect(env.downloads.summary.completed, 7);
      expect(
        env.downloads.isThrottled,
        isFalse,
        reason: 'a run of clean downloads means the block has lifted',
      );
    });
  });

  group('a second source to fall back on', () {
    SourceTrack match(String id, {int seconds = 180}) => SourceTrackFixture(
          id: id,
          title: 'Nightcall',
          artist: 'Kavinsky',
          seconds: seconds,
        ).build();

    Track pending(TestEnv env) => env.addTrack(
          title: 'Nightcall',
          artist: 'Kavinsky',
          duration: const Duration(minutes: 3),
          source: const SourceRef(provider: 'spotify', id: 'sp-night'),
        );

    test('a refused search is answered by the next source', () async {
      final env = await newTestEnv();
      final track = pending(env);
      env.audio.searchResults = const [];
      env.audio.searchFailure = const RateLimitFailure(service: 'YouTube');
      env.fallback.searchResults = [
        SourceTrack(
          ref: const SourceRef(provider: 'soundcloud', id: 'sc1'),
          title: 'Nightcall',
          artist: 'Kavinsky',
          duration: const Duration(minutes: 3),
        ),
      ];
      env.offerStream('sc1', from: env.fallback);

      env.downloads.enqueue(track);
      await env.waitForIdle(timeout: const Duration(seconds: 10));

      final stored = env.library.track(track.id)!;
      expect(stored.source!.provider, 'soundcloud');
      expect(stored.audio, isNotNull);
      expect(
        env.fallback.resolveCalls,
        ['sc1'],
        reason: 'the source that matched is the one that serves the bytes',
      );
      expect(env.audio.resolveCalls, isEmpty);
    });

    test('the preferred source wins even when both answer', () async {
      final env = await newTestEnv();
      final track = pending(env);
      env.audio.searchResults = [match('ytnight')];
      env.fallback.searchResults = [
        SourceTrack(
          ref: const SourceRef(provider: 'soundcloud', id: 'scnight'),
          title: 'Nightcall',
          artist: 'Kavinsky',
          duration: const Duration(minutes: 3),
          // Scores a shade higher than the YouTube hit, and still loses: the
          // order in the registry is a preference, not a tiebreak.
          uploaderName: 'Kavinsky',
        ),
      ];
      env.offerStream('ytnight');

      env.downloads.enqueue(track);
      await env.waitForIdle(timeout: const Duration(seconds: 10));

      expect(env.library.track(track.id)!.source!.provider, 'youtube');
      expect(
        env.fallback.searchCalls,
        isNotEmpty,
        reason: 'both sources are asked at once — that is the speed-up',
      );
    });

    test('a source that will not serve the audio is not the last word',
        () async {
      // SoundCloud lists plenty of tracks it will not hand over — anything a
      // label distributes is encrypted-only — and that is precisely the
      // catalogue YouTube reliably has. Eleven tracks died here on a real
      // queue, Nightcall and sans. among them, each one a song YouTube would
      // have served without complaint.
      final env = await newTestEnv();
      final track = env.addTrack(
        title: 'Nightcall',
        artist: 'Kavinsky',
        duration: const Duration(minutes: 4, seconds: 20),
        source: const SourceRef(provider: 'soundcloud', id: 'sc-locked'),
      );
      env.fallback.resolveFailures['sc-locked'] =
          SourceFailure.noAudioStream(title: 'Nightcall');

      env.audio.searchResults = [
        SourceTrackFixture(
          id: 'yt-nightcall',
          title: 'Nightcall',
          artist: 'Kavinsky',
          seconds: 260,
        ).build(),
      ];
      env.offerStream('yt-nightcall');

      env.downloads.enqueue(track);
      await env.waitForIdle(timeout: const Duration(seconds: 10));

      expect(env.stateOf(track.id), DownloadState.completed);
      final stored = env.library.track(track.id)!;
      expect(stored.source!.provider, 'youtube');
      expect(stored.audio, isNotNull);
    });

    test('a source that lists the track and then refuses the bytes', () async {
      // Where it actually goes wrong: SoundCloud advertises the transcoding
      // and answers the media endpoint with `{}` when the bytes are asked for,
      // so the refusal lands during the transfer rather than at the resolve.
      final env = await newTestEnv();
      final track = env.addTrack(
        title: 'Nightcall',
        artist: 'Kavinsky',
        duration: const Duration(minutes: 4, seconds: 20),
        source: const SourceRef(provider: 'soundcloud', id: 'sc-empty'),
      );
      env.offerStream('sc-empty', from: env.fallback, isSizeExact: false);
      env.fallback.downloadFailures['sc-empty'] =
          SourceFailure.noAudioStream(title: 'Nightcall');

      env.audio.searchResults = [
        SourceTrackFixture(
          id: 'yt-nightcall',
          title: 'Nightcall',
          artist: 'Kavinsky',
          seconds: 260,
        ).build(),
      ];
      env.offerStream('yt-nightcall');

      env.downloads.enqueue(track);
      await env.waitForIdle(timeout: const Duration(seconds: 10));

      expect(env.stateOf(track.id), DownloadState.completed);
      expect(env.library.track(track.id)!.source!.provider, 'youtube');
      expect(env.library.track(track.id)!.audio, isNotNull);
    });

    test('a track no other source has reports the original refusal', () async {
      final env = await newTestEnv();
      final track = env.addTrack(
        title: 'Nightcall',
        artist: 'Kavinsky',
        duration: const Duration(minutes: 4, seconds: 20),
        source: const SourceRef(provider: 'soundcloud', id: 'sc-locked'),
      );
      env.fallback.resolveFailures['sc-locked'] =
          SourceFailure.noAudioStream(title: 'Nightcall');
      env.audio.searchResults = const [];

      env.downloads.enqueue(track);
      await env.waitFor(
        () => env.stateOf(track.id) == DownloadState.failed,
        timeout: const Duration(seconds: 10),
      );

      expect(
        env.downloadDao.byTrack(track.id)!.failure!.code,
        'source.no_audio_stream',
        reason: 'the refusal says more than "nothing found" would',
      );
    });

    test('a timeout does not move a track off its source', () async {
      // Only "this source cannot give you this track" is grounds to go
      // looking. A network hiccup says nothing about who has the song, and
      // re-matching on one would quietly walk tracks off the provider they
      // belong on.
      final env = await newTestEnv();
      final track = env.addTrack(
        title: 'Nightcall',
        artist: 'Kavinsky',
        duration: const Duration(minutes: 4, seconds: 20),
        source: const SourceRef(provider: 'soundcloud', id: 'sc-flaky'),
      );
      env.fallback.resolveFailures['sc-flaky'] =
          NetworkFailure.timeout(what: 'SoundCloud');
      env.audio.searchResults = [
        SourceTrackFixture(
          id: 'yt-nightcall',
          title: 'Nightcall',
          artist: 'Kavinsky',
          seconds: 260,
        ).build(),
      ];
      env.offerStream('yt-nightcall');

      env.downloads.enqueue(track);
      await env.waitFor(
        () => env.stateOf(track.id) == DownloadState.failed,
        timeout: const Duration(seconds: 10),
      );

      expect(env.library.track(track.id)!.source!.provider, 'soundcloud');
      expect(env.audio.searchCalls, isEmpty);
    });

    test('nothing good anywhere still reads as "not found"', () async {
      final env = await newTestEnv();
      final track = pending(env);
      env.audio.searchResults = const [];
      env.fallback.searchResults = const [];

      env.downloads.enqueue(track);
      await env.waitFor(
        () => env.stateOf(track.id) == DownloadState.failed,
        timeout: const Duration(seconds: 10),
      );

      expect(
        env.downloadDao.byTrack(track.id)!.failure!.hint,
        contains('Search for it manually'),
      );
    });

    test('every source refusing is a rate limit, not a missing song',
        () async {
      final env = await newTestEnv(
        cooldownSteps: const [Duration(seconds: 30)],
      );
      final track = pending(env);
      env.audio.searchFailure = const RateLimitFailure(service: 'YouTube');
      env.fallback.searchFailure = const RateLimitFailure(
        service: 'SoundCloud',
      );

      env.downloads.enqueue(track);
      await env.waitFor(
        () => env.downloads.isRateLimited,
        describe: 'the queue to back off',
      );

      final job = env.downloadDao.byTrack(track.id)!;
      expect(job.state, DownloadState.queued);
      expect(job.failure, isNull);
    });
  });

  group('queue summary', () {
    test('counts pending, active, failed and completed separately', () async {
      final env = await newTestEnv();
      final ok = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 's-ok'),
      );
      final bad = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 's-bad'),
      );
      env.offerStream('s-ok');
      env.audio.resolveFailures['s-bad'] =
          SourceFailure.unavailable(title: 'Bad');

      env.downloads.enqueueAll([ok, bad]);
      await env.waitFor(
        () => env.downloads.summary.completed == 1,
        timeout: const Duration(seconds: 10),
      );
      await env.waitFor(() => env.downloads.summary.failed == 1);

      final summary = env.downloads.summary;
      expect(summary.pending, 0);
      expect(summary.active, 0);
      expect(summary.isIdle, isTrue);
    });

    test('a source that only estimates its size never counts down past zero',
        () async {
      // What the downloads header showed: "639 tracks left · -1129179 B to go".
      // The transfer reports the total it was asked to verify against, which
      // is deliberately zero for SoundCloud — whose "size" is the bitrate times
      // the duration — and that zero was written over the row's estimate while
      // the byte count went on climbing.
      final env = await newTestEnv(maxConcurrentDownloads: 1);
      final track = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'estimated'),
      );
      // The estimate is a third of what actually arrives, which is the shape
      // of the error a derived size makes.
      env.offerStream('estimated', sizeBytes: 300, isSizeExact: false);
      env.audio.chunks = [List<int>.filled(512, 1), List<int>.filled(512, 1)];
      // Long enough for the transfer to report progress mid-flight, which is
      // the only moment the arithmetic can go wrong.
      env.audio.chunkDelay = const Duration(milliseconds: 300);

      var shortfall = 0;
      env.downloads.addListener(() {
        final summary = env.downloads.summary;
        final gap = summary.bytesTotal - summary.bytesDone;
        if (gap < shortfall) shortfall = gap;
      });

      env.downloads.enqueue(track);
      await env.waitForIdle(timeout: const Duration(seconds: 10));

      expect(env.stateOf(track.id), DownloadState.completed);
      expect(
        shortfall,
        0,
        reason: 'a row must never hold fewer total bytes than done bytes',
      );
      expect(env.downloads.summary.bytesRemaining, 0);
    });
  });

  group('recovering without being asked', () {
    test('transient failures are requeued by the sweep', () async {
      // A queue left running overnight ended with hundreds of rows marked
      // failed for timeouts that lasted seconds, and the only way to move them
      // was to be awake and press "Retry failed".
      final env = await newTestEnv(
        recoverySweep: const Duration(milliseconds: 50),
      );
      final track = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'flaky'),
      );
      env.audio.resolveFailures['flaky'] = NetworkFailure.timeout(
        what: 'The download',
      );

      env.downloads.enqueue(track);
      await env.waitFor(
        () => env.stateOf(track.id) == DownloadState.failed,
        timeout: const Duration(seconds: 10),
        describe: 'the attempts to run out',
      );

      // The next sweep finds it, and this time the source answers.
      env.audio.resolveFailures.remove('flaky');
      env.offerStream('flaky');

      await env.waitFor(
        () => env.stateOf(track.id) == DownloadState.completed,
        timeout: const Duration(seconds: 15),
        describe: 'the sweep to pick the failure back up',
      );
    });

    test('the sweep gives up eventually', () async {
      final env = await newTestEnv(
        recoverySweep: const Duration(milliseconds: 30),
      );
      final track = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'gone'),
      );
      env.audio.resolveFailures['gone'] = NetworkFailure.timeout(
        what: 'The download',
      );

      env.downloads.enqueue(track);
      await env.waitFor(
        () => env.stateOf(track.id) == DownloadState.failed,
        timeout: const Duration(seconds: 10),
      );

      // Five sweeps of three attempts, and then it stops. Left unbounded, a
      // track that fails the same way every time knocks on the same door every
      // few minutes for as long as the app is open.
      await Future<void>.delayed(const Duration(seconds: 1));
      final settled = env.audio.resolveCalls.length;
      await Future<void>.delayed(const Duration(milliseconds: 400));

      expect(env.stateOf(track.id), DownloadState.failed);
      expect(env.audio.resolveCalls.length, settled);
      expect(
        settled,
        lessThanOrEqualTo(3 * (5 + 1)),
        reason: 'three attempts, five second chances',
      );
    });

    test('a source resting through the search does not fail the track',
        () async {
      // A rest that outlives the search. The suite's default ladder is ten
      // milliseconds, which is right for tests about a cooldown ending and
      // useless for one about what happens *during* it.
      final env = await newTestEnv(
        cooldownSteps: const [Duration(seconds: 30)],
      );
      final track = env.addTrack(
        title: 'Wanted Song',
        artist: 'Wanted Artist',
        duration: const Duration(seconds: 200),
        source: const SourceRef(provider: 'spotify', id: 'sp-resting'),
      );

      // YouTube is sitting out a refusal, so the matcher will not ask it.
      // SoundCloud answers, with the sort of near-miss that scores well short
      // of the threshold — the exact arrangement that wrote off fifty-two
      // tracks as "Nothing found" in thirty-five seconds.
      env.downloads.health
          .noteRefusal('youtube', const RateLimitFailure(service: 'YouTube'));
      env.fallback.searchResults = [
        const SourceTrackFixture(
          id: 'sc-near',
          title: 'Wanted Song',
          artist: 'Somebody Else',
          // Five seconds out, which is what keeps this a near-miss. An
          // unnamed artist is no longer refused on its own: a title carried
          // in full and a length agreeing to the second is taken as identity.
          // At 200 this candidate is accepted, the track downloads, and the
          // test stops being about the verdict during a rest.
          seconds: 205,
        ).build(),
      ];

      env.downloads.enqueue(track);
      await Future<void>.delayed(const Duration(milliseconds: 400));

      expect(
        env.audio.searchCalls,
        isEmpty,
        reason: 'the premise: the resting source is never asked',
      );

      final job = env.downloadDao.byTrack(track.id)!;
      expect(
        job.state,
        isNot(DownloadState.failed),
        reason: 'a track nobody searched for has not failed at anything',
      );
      expect(
        job.failure?.code,
        isNot('not_found'),
        reason: 'this is the row that would show up in the wrong-matches list '
            'telling the user to go and find the song by hand',
      );
    });

    test('a song no source has is left alone', () async {
      final env = await newTestEnv(
        recoverySweep: const Duration(milliseconds: 50),
      );
      final track = env.addTrack(
        source: const SourceRef(provider: 'spotify', id: 'sp-nothing'),
      );
      env.audio.searchResults = const [];
      env.fallback.searchResults = const [];

      env.downloads.enqueue(track);
      await env.waitFor(
        () => env.stateOf(track.id) == DownloadState.failed,
        timeout: const Duration(seconds: 10),
      );

      final searchesWhenFailed = env.audio.searchCalls.length;
      await Future<void>.delayed(const Duration(milliseconds: 250));

      expect(env.stateOf(track.id), DownloadState.failed);
      expect(
        env.audio.searchCalls.length,
        searchesWhenFailed,
        reason: 'asking a fourth time will not make the song exist',
      );
    });
  });

  // The queue is allowed to be slow, because being slow is what stops it being
  // refused. What it is not allowed to do is be slow about something the user
  // is sitting and watching.
  group('pacing the queue', () {
    test('an imported track is governed, a clicked one is not', () async {
      final waits = <Duration>[];
      final env = await newTestEnv(
        bulkPace: BulkPace.balanced,
        governor: RateGovernor(
          // Longer than any machine takes over the first track, or the second
          // is due by the time it asks. Recorded, not slept through.
          initialSpacing: const Duration(seconds: 30),
          minSpacing: const Duration(seconds: 30),
          jitter: 0,
          sleep: (duration) async => waits.add(duration),
        ),
      );

      final imported = env.addTrack(
        title: 'Imported',
        source: const SourceRef(provider: 'youtube', id: 'bulk1'),
      );
      final alsoImported = env.addTrack(
        title: 'Imported two',
        source: const SourceRef(provider: 'youtube', id: 'bulk2'),
      );
      env.offerStream('bulk1');
      env.offerStream('bulk2');

      // Priority 10 is what the importer uses.
      env.downloads.enqueue(imported, priority: 10);
      env.downloads.enqueue(alsoImported, priority: 10);
      await env.waitForIdle(timeout: const Duration(seconds: 10));

      expect(waits, isNotEmpty, reason: 'imports wait their turn');

      waits.clear();
      final clicked = env.addTrack(
        title: 'Clicked',
        source: const SourceRef(provider: 'youtube', id: 'now1'),
      );
      env.offerStream('now1');

      // Priority 100 is what pressing play, or picking a source, uses.
      env.downloads.enqueue(clicked, priority: 100);
      await env.waitForIdle(timeout: const Duration(seconds: 10));

      expect(env.stateOf(clicked.id), DownloadState.completed);
      expect(waits, isEmpty, reason: 'a track you clicked never waits');
    });

    test('a clicked track always has a slot, however busy the import is',
        () async {
      final env = await newTestEnv(
        maxConcurrentDownloads: 2,
        bulkPace: BulkPace.balanced,
        governor: RateGovernor(
          initialSpacing: Duration.zero,
          minSpacing: Duration.zero,
          jitter: 0,
        ),
      );

      // Held open, so the bulk lane cannot drain and free a slot by finishing.
      final gate = Completer<void>();
      env.audio.gate = gate;

      final bulk = [
        for (var i = 0; i < 4; i++)
          env.addTrack(
            title: 'Bulk $i',
            source: SourceRef(provider: 'youtube', id: 'b$i'),
          ),
      ];
      for (var i = 0; i < 4; i++) {
        env.offerStream('b$i');
      }
      for (final track in bulk) {
        env.downloads.enqueue(track, priority: 10);
      }

      // One of the two slots is held back, so only one import runs.
      await env.waitFor(() => env.downloads.activeCount == 1);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(env.downloads.activeCount, 1);

      final clicked = env.addTrack(
        title: 'Clicked',
        source: const SourceRef(provider: 'youtube', id: 'now'),
      );
      env.offerStream('now');
      env.downloads.enqueue(clicked, priority: 100);

      // It starts straight away rather than queueing behind a paced transfer.
      await env.waitFor(() => env.downloads.activeCount == 2);

      gate.complete();
      env.audio.gate = null;
      await env.waitForIdle(timeout: const Duration(seconds: 10));
    });

    test('being rate limited slows the queue down for next time', () async {
      final governor = RateGovernor(
        initialSpacing: const Duration(milliseconds: 20),
        minSpacing: const Duration(milliseconds: 20),
        maxSpacing: const Duration(seconds: 1),
        jitter: 0,
        sleep: (_) async {},
      );
      final env = await newTestEnv(
        bulkPace: BulkPace.balanced,
        governor: governor,
        cooldownSteps: const [Duration(milliseconds: 10)],
      );

      final track = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'limited'),
      );
      env.offerStream('limited');
      env.audio.downloadFailures['limited'] =
          const RateLimitFailure(service: 'YouTube');

      env.downloads.enqueue(track, priority: 10);
      await env.waitFor(
        () => governor.spacingFor('youtube') > const Duration(milliseconds: 20),
        describe: 'the governor to back off',
      );

      // Learned the expensive way, so it is worth keeping for the next launch.
      expect(env.settings.value.learnedSpacing['youtube'], greaterThan(20));
    });

    test('an unpaced setting leaves the queue exactly as it was', () async {
      final waits = <Duration>[];
      final env = await newTestEnv(
        governor: RateGovernor(
          initialSpacing: const Duration(seconds: 30),
          sleep: (duration) async => waits.add(duration),
        ),
      );

      final track = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'free'),
      );
      env.offerStream('free');
      env.downloads.enqueue(track, priority: 10);
      await env.waitForIdle(timeout: const Duration(seconds: 10));

      expect(env.stateOf(track.id), DownloadState.completed);
      expect(waits, isEmpty);
    });
  });
}

/// Small builder so match tests read as data rather than constructor noise.
class SourceTrackFixture {
  const SourceTrackFixture({
    required this.id,
    required this.title,
    required this.artist,
    required this.seconds,
  });

  final String id;
  final String title;
  final String artist;
  final int seconds;

  SourceTrack build() => SourceTrack(
        ref: SourceRef(provider: 'youtube', id: id),
        title: title,
        artist: artist,
        duration: Duration(seconds: seconds),
      );
}
