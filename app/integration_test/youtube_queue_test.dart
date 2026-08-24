// The user's actual scenario: put tracks in the download queue and let it run,
// with nothing set up by hand and no browser extension involved.
//
//   flutter test integration_test/youtube_queue_test.dart -d windows
//
// ignore_for_file: avoid_print

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:xplay/domain/download_job.dart';
import 'package:xplay/imports/import_service.dart';
import 'package:xplay/sources/youtube_attestation.dart';
import 'package:xplay/sources/youtube_sabr.dart';
import 'package:xplay/sources/youtube_source.dart';
import 'package:xplay_core/xplay_core.dart';

import '../test/support/env.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  late YoutubeAttestation attestation;

  setUpAll(() => attestation = YoutubeAttestation());
  tearDownAll(() => attestation.dispose());

  /// The YouTube adapter wired exactly as the app wires it: a session store
  /// that can mint its own sessions through the built-in engine.
  YoutubeSource liveYoutube() =>
      YoutubeSource(sabrSessions: SabrSessionStore(mint: attestation.sessionFor));

  testWidgets('a queued track downloads to a real file', (tester) async {
    final env = await newTestEnv(
      retryDelay: const Duration(seconds: 2),
      liveAudio: liveYoutube(),
    );

    // A four-minute song, which is the ordinary case and the one that was
    // failing: long enough to be well past the megabyte ceiling.
    const url = 'https://www.youtube.com/watch?v=kJQP7kiw5Fk';
    final preview = await env.imports.preview(url);
    final result = await env.imports.commit(preview, quality: AudioQuality.high);
    expect(result.queued, greaterThan(0));
    print('queued ${result.queued} track(s) from "${preview.title}"');

    await env.waitFor(
      () => env.downloads.jobs.every((job) => job.state.isTerminal),
      describe: 'the queue to drain',
      timeout: const Duration(minutes: 10),
    );

    final failed = env.downloads.jobs
        .where((job) => job.state != DownloadState.completed)
        .toList();
    expect(
      failed,
      isEmpty,
      reason: 'failed: ${failed.map((j) => j.failure?.message).join(' | ')}',
    );

    for (final source in preview.tracks) {
      final track = env.library.trackBySource(source.ref);
      expect(track, isNotNull);
      expect(track!.isDownloaded, isTrue);
      final audio = track.audio!;
      print('  "${track.title}" -> '
          '${(audio.sizeBytes / 1048576).toStringAsFixed(2)} MB '
          '${audio.codec.label} at ${audio.relativePath}');
      // Anything at or under the ceiling means the old cap is still biting.
      expect(audio.sizeBytes, greaterThan(1048576));
    }
  }, timeout: const Timeout(Duration(minutes: 15)));

  testWidgets('a playlist queues and downloads', (tester) async {
    final env = await newTestEnv(
      retryDelay: const Duration(seconds: 2),
      liveAudio: liveYoutube(),
    );

    // YouTube's own "YouTube Rewind" playlist is small and has been up for
    // years; any short public playlist would do.
    const playlist =
        'https://www.youtube.com/playlist?list=UUSMOQeBJ2RAnuFungnQOxLg';
    final preview = await env.imports.preview(playlist);
    print('playlist "${preview.title}" has ${preview.tracks.length} tracks');
    expect(preview.tracks, isNotEmpty);

    // Enough to prove the queue works without downloading an hour of audio.
    final wanted = preview.tracks.take(3).toList();
    final trimmed = ImportPreview(
      title: preview.title,
      kind: preview.kind,
      origin: preview.origin,
      tracks: wanted,
      alreadyInLibrary: 0,
      sourceUrl: preview.sourceUrl,
      author: preview.author,
    );
    final result =
        await env.imports.commit(trimmed, quality: AudioQuality.high);
    print('queued ${result.queued} of them');

    await env.waitFor(
      () => env.downloads.jobs.every((job) => job.state.isTerminal),
      describe: 'the playlist to drain',
      timeout: const Duration(minutes: 12),
    );

    final failed = env.downloads.jobs
        .where((job) => job.state != DownloadState.completed)
        .toList();
    expect(
      failed,
      isEmpty,
      reason: 'failed: ${failed.map((j) => j.failure?.message).join(' | ')}',
    );

    for (final source in wanted) {
      final track = env.library.trackBySource(source.ref);
      expect(track?.isDownloaded, isTrue, reason: '${source.title} has no file');
      print('  "${track!.title}" '
          '${(track.audio!.sizeBytes / 1048576).toStringAsFixed(2)} MB');
    }
  }, timeout: const Timeout(Duration(minutes: 20)));
}
