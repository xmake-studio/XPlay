@Tags(['manual'])
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:xplay/domain/download_job.dart';
import 'package:xplay/imports/import_service.dart';
import 'package:xplay/sources/chapter_parser.dart';
import 'package:xplay/sources/youtube_session.dart';
import 'package:xplay/sources/youtube_source.dart';
import 'package:xplay_core/xplay_core.dart';

import '../support/env.dart';

/// Live checks against YouTube. Excluded from the normal run because they need
/// a working connection and depend on a third party staying up.
///
/// Run explicitly with:
///   flutter test test/manual/youtube_download_test.dart --run-skipped
///
/// ## What these are for
///
/// Every download was failing, and the app said "YouTube is temporarily
/// limiting requests" on a machine that had downloaded nothing. Two separate
/// walls, neither of them a rate limit:
///
///  * the watch page, which the extractor fetches before resolving anything,
///    now answers a plain client with a captcha and HTTP 429;
///  * the stream URLs handed out to the phone clients serve roughly the first
///    megabyte and then answer 403 to every byte range past it.
///
/// The second one is why this file was rewritten rather than extended. The
/// tests it replaced read a 256 KB prefix of a 3 MB video and passed
/// throughout — a prefix is exactly the part that still worked. Every check
/// here therefore either reads past the wall or reads a file to its last byte,
/// and the fixtures are sized so that "it worked for a moment" cannot pass.
void main() {
  /// Three and a bit megabytes. Small enough to transfer whole in a couple of
  /// seconds, large enough that finishing it means clearing the wall.
  const shortVideo = 'dQw4w9WgXcQ';
  const shortRef = SourceRef(provider: 'youtube', id: shortVideo);

  /// An hour and ten minutes of music, about 67 MB of Opus, with a track list
  /// of twenty-one songs in the description — none of them findable by name.
  /// This is the import that was failing: one long recording, split into
  /// chapters, every chapter waiting on the same transfer.
  const compilation = 'h8nwTmCRD0E';
  const compilationRef = SourceRef(provider: 'youtube', id: compilation);
  const compilationUrl = 'https://youtu.be/h8nwTmCRD0E?si=ODg1a2Spiv_Q2C5e';

  late YoutubeSource source;

  setUp(() => source = YoutubeSource());
  tearDown(() => source.close());

  /// Reads a stream until [wanted] bytes have arrived, then stops.
  Future<int> readAtLeast(
    Stream<List<int>> bytes,
    int wanted, {
    Duration timeout = const Duration(minutes: 2),
  }) async {
    var received = 0;
    final done = Completer<void>();
    final subscription = bytes.listen(null);
    subscription
      ..onData((chunk) {
        received += chunk.length;
        if (received >= wanted && !done.isCompleted) done.complete();
      })
      ..onError((Object error) {
        if (!done.isCompleted) done.completeError(error);
      })
      ..onDone(() {
        if (!done.isCompleted) done.complete();
      });

    try {
      await done.future.timeout(timeout);
    } finally {
      await subscription.cancel();
    }
    return received;
  }

  group('resolving', () {
    test('a long compilation reports exact stream sizes', () async {
      final streams = await source.resolveStreams(compilationRef);

      expect(streams, isNotEmpty);
      expect(
        streams.every((s) => s.sizeBytes > 0 && s.isSizeExact),
        isTrue,
        reason: 'exact sizes are what make the pre-download total trustworthy',
      );
      expect(
        streams.any((s) => s.codec == AudioCodec.opus),
        isTrue,
        reason: 'Opus is the whole reason no transcoding is needed',
      );

      final chosen = StreamCandidate.pickBest(streams, AudioQuality.high)!;
      expect(
        chosen.sizeBytes,
        greaterThan(50 * 1024 * 1024),
        reason: 'an hour and ten minutes of Opus is tens of megabytes; '
            'a small answer here means a truncated manifest',
      );

      for (final stream in streams) {
        // ignore: avoid_print
        print('  $stream');
      }
    }, timeout: const Timeout(Duration(minutes: 2)));
  });

  group('past the first megabyte', () {
    test('a transfer keeps going well beyond the wall', () async {
      final streams = await source.resolveStreams(compilationRef);
      final chosen = StreamCandidate.pickBest(streams, AudioQuality.high)!;

      // Four megabytes: comfortably past the point where every download used
      // to stop, and cheap enough to run often.
      const target = 4 * 1024 * 1024;
      final received = await readAtLeast(
        source.download(compilationRef, chosen),
        target,
      );

      expect(
        received,
        greaterThanOrEqualTo(target),
        reason: 'the transfer stopped early — the symptom of stream URLs that '
            'serve a prefix and then refuse every later range',
      );
      // ignore: avoid_print
      print('  read $received bytes');
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('a byte range deep inside a long file is served', () async {
      // The check that would have caught this and did not exist: the previous
      // version of this test ranged over bytes 0-65535, which YouTube was
      // still happily serving the entire time downloads were broken.
      final streams = await source.resolveStreams(compilationRef);
      final chosen = StreamCandidate.pickBest(streams, AudioQuality.high)!;

      final from = chosen.sizeBytes - 512 * 1024;
      final client = http.Client();
      try {
        final request = http.Request('GET', Uri.parse(chosen.url))
          ..headers['Range'] = 'bytes=$from-${chosen.sizeBytes - 1}';

        final response =
            await client.send(request).timeout(const Duration(seconds: 60));
        final body = await response.stream.toBytes();

        // ignore: avoid_print
        print('  range at $from returned ${response.statusCode}, '
            '${body.length} bytes');
        expect(response.statusCode, inInclusiveRange(200, 299));
        expect(body, isNotEmpty);
      } finally {
        client.close();
      }
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('a whole file transfers, byte for byte', () async {
      // The short fixture, in full. Exact equality is the point: a transfer
      // that gives up partway is the failure being guarded against, and a
      // shortfall of any size is that failure.
      final streams = await source.resolveStreams(shortRef);
      final chosen = StreamCandidate.pickBest(streams, AudioQuality.high)!;

      var received = 0;
      final stopwatch = Stopwatch()..start();
      await for (final chunk in source.download(shortRef, chosen)) {
        received += chunk.length;
      }
      stopwatch.stop();

      expect(received, chosen.sizeBytes);
      // ignore: avoid_print
      print('  ${chosen.sizeBytes} bytes in ${stopwatch.elapsedMilliseconds} ms');
    }, timeout: const Timeout(Duration(minutes: 3)));
  });

  group('recovery', () {
    test('a stale URL still downloads, by re-resolving from its tag', () async {
      // A queued job stores the URL it resolved at import time; by the time it
      // runs — after a long import, or a restart — that URL has expired.
      // Downloading has to recover by asking for a fresh manifest rather than
      // giving up.
      final streams = await source.resolveStreams(shortRef);
      final chosen = StreamCandidate.pickBest(streams, AudioQuality.high)!;

      // A brand-new source has an empty stream cache, exactly as after a
      // restart, and the stored URL is corrupted to stand in for an expired
      // one.
      final restarted = YoutubeSource();
      addTearDown(restarted.close);

      final stale = StreamCandidate(
        url: '${chosen.url}&expired=1',
        codec: chosen.codec,
        bitrateKbps: chosen.bitrateKbps,
        sizeBytes: chosen.sizeBytes,
        container: chosen.container,
        providerTag: chosen.providerTag,
      );

      final received =
          await readAtLeast(restarted.download(shortRef, stale), 2 * 1024 * 1024);

      expect(received, greaterThanOrEqualTo(2 * 1024 * 1024));
      // ignore: avoid_print
      print('  recovered from a stale URL, read $received bytes');
    }, timeout: const Timeout(Duration(minutes: 3)));
  });

  group('the compilation, as a user imports it', () {
    test('its description splits into a track list', () async {
      final details = await source.details(compilationRef);

      expect(details.duration, greaterThan(const Duration(minutes: 30)));
      expect(details.description, isNotNull);

      final chapters = ChapterParser.fromDescription(
        details.description!,
        totalDuration: details.duration,
      );

      expect(
        chapters.length,
        greaterThanOrEqualTo(15),
        reason: 'the description lists every track against a timestamp',
      );
      expect(chapters.first.start, Duration.zero);
      expect(chapters.last.end, details.duration);
      for (final chapter in chapters) {
        expect(chapter.rawTitle.trim(), isNotEmpty);
        expect(chapter.duration, greaterThan(Duration.zero));
      }

      // ignore: avoid_print
      print('  "${details.title}" (${details.duration}) → '
          '${chapters.length} chapters');
      for (final chapter in chapters.take(3)) {
        // ignore: avoid_print
        print('    $chapter');
      }
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('every chapter ends up playable from one downloaded file', () async {
      // The whole failing scenario, start to finish: paste the link, split it,
      // let the queue run. Twenty-one tracks, one transfer, one file on disk.
      final env = await newTestEnv(
        retryDelay: const Duration(seconds: 1),
        liveAudio: YoutubeSource(),
      );

      final preview = await env.imports.preview(compilationUrl);
      expect(
        preview.canSplitChapters,
        isTrue,
        reason: 'without chapters this is one long track, not the import '
            'that was failing',
      );

      final result = await env.imports.commit(
        preview,
        quality: AudioQuality.high,
        mode: ChapterMode.splitInPlace,
      );
      expect(result.added, preview.chapterTracks.length);
      expect(result.queued, preview.chapterTracks.length);

      // ignore: avoid_print
      print('  queued ${result.queued} chapters of "${preview.title}"');

      await env.waitFor(
        () => env.downloads.jobs.every((job) => job.state.isTerminal),
        describe: 'every chapter to finish',
        // One 67 MB transfer, then twenty attachments to the file it produced.
        timeout: const Duration(minutes: 8),
      );

      final failed =
          env.downloads.jobs.where((job) => job.state != DownloadState.completed);
      expect(
        failed,
        isEmpty,
        reason: 'failed: ${failed.map((j) => j.failure?.message).join(' | ')}',
      );

      final tracks = [
        for (final source in preview.chapterTracks)
          env.library.trackBySource(source.ref)!,
      ];

      // One recording, downloaded once. Thirty copies of the same audio is
      // exactly what the shared-source path exists to prevent.
      final paths = {for (final track in tracks) track.audio!.relativePath};
      expect(paths, hasLength(1));

      final file = File(env.storage.absolutePath(paths.single));
      expect(file.existsSync(), isTrue);
      expect(file.lengthSync(), tracks.first.audio!.sizeBytes);
      expect(file.lengthSync(), greaterThan(50 * 1024 * 1024));

      // Each track is a window onto that file, and the windows run in order
      // without gaps.
      var previousEnd = Duration.zero;
      for (final track in tracks) {
        final audio = track.audio!;
        expect(audio.clipStart, isNotNull, reason: track.title);
        expect(audio.clipEnd, isNotNull, reason: track.title);
        expect(audio.clipStart, previousEnd, reason: track.title);
        expect(audio.clipEnd!, greaterThan(audio.clipStart!));
        expect(audio.codec.isPlayable, isTrue);
        previousEnd = audio.clipEnd!;
      }

      // ignore: avoid_print
      print('  ${tracks.length} tracks share '
          '${(file.lengthSync() / 1048576).toStringAsFixed(1)} MB '
          'at ${paths.single}');
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  // The gate on whether the signed-in half of the pacing work ships at all.
  //
  // Cookies force a different InnerTube client: `ANDROID_VR` does not work
  // with a logged-in session, so a session request goes out as `TVHTML5`
  // instead. That client is not the one the anonymous path was built around,
  // and the thing to prove is not that it answers — it is that its URLs serve
  // a *whole file*. A client that hands over the first megabyte and then 403s
  // passes every cheap check and fails every real download, which is exactly
  // the trap this file's header describes.
  //
  // Point it at an export and run:
  //   XPLAY_YT_COOKIES=C:/path/cookies.txt flutter test   //     test/manual/youtube_download_test.dart --run-skipped
  group('a signed-in session', () {
    final cookiesPath = Platform.environment['XPLAY_YT_COOKIES'];

    late YoutubeSource signedIn;

    setUp(() {
      signedIn = YoutubeSource(
        sessions: YoutubeSessionStore(cookiesPath),
      );
    });
    tearDown(() => signedIn.close());

    test('the cookies file parses to a usable session', () {
      final (session, status) = YoutubeSession.load(cookiesPath);
      expect(status, YoutubeSessionStatus.ready, reason: status.label);
      expect(session, isNotNull);
      // ignore: avoid_print
      print('  ${session!.cookieCount} cookies, '
          '${session.isModern ? 'current' : 'older'} export');
    });

    test('YouTube answers the session as the TV client', () async {
      // Without the anonymous fallback, deliberately: a broken session that
      // silently succeeds on the headset client is worse than a failure,
      // because it reports cookies as working when they are not.
      await signedIn.verifySession();
    }, timeout: const Timeout(Duration(minutes: 1)));

    test('a signed-in transfer delivers the whole file', () async {
      final streams = await signedIn.resolveStreams(shortRef);
      final chosen = StreamCandidate.pickBest(streams, AudioQuality.high)!;

      var received = 0;
      await for (final chunk in signedIn.download(shortRef, chosen)) {
        received += chunk.length;
      }

      // Exact equality. A shortfall of any size is the failure mode above, and
      // if this is what fails, the session path is the part to drop — the
      // pacing does not depend on it.
      expect(received, chosen.sizeBytes);
      // ignore: avoid_print
      print('  ${chosen.sizeBytes} bytes over a signed-in session');
    }, timeout: const Timeout(Duration(minutes: 3)));
  }, skip: (Platform.environment['XPLAY_YT_COOKIES'] ?? '').isEmpty
      ? 'set XPLAY_YT_COOKIES to an exported cookies.txt to run these'
      : null);
}
