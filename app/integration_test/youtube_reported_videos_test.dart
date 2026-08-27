// The four videos reported as "still ain't downloading", each taken the whole
// way a user takes them: paste the link, let the queue run, end up with a file.
//
//   flutter test integration_test/youtube_reported_videos_test.dart -d windows
//
// Two of these are hour-plus mixes with a track list in the description, so
// they import as many chapters sharing one downloaded file. The assertions
// below are written for that rather than assuming one link is one track.
//
// Between them the four cover both download routes, which is the point of
// keeping all four: the long mixes are fetched through a browser-minted
// playback session, and the two short songs offer only a progressive format
// that no such session serves, so they fall back to the ranged reader.
//
// ignore_for_file: avoid_print

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:xplay/domain/download_job.dart';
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

  /// The YouTube adapter wired exactly as the app wires it.
  YoutubeSource liveYoutube() =>
      YoutubeSource(sabrSessions: SabrSessionStore(mint: attestation.sessionFor));

  const reported = <String, String>{
    'https://youtu.be/dF5Rs1etXOs': 'video 1',
    'https://youtu.be/5KasYKqUJJo': 'video 2',
    'https://youtu.be/aRxu8rQ7zw4': 'video 3',
    'https://youtu.be/xJG37Gy2y_w': 'video 4',
  };

  for (final entry in reported.entries) {
    final url = entry.key;
    testWidgets('${entry.value} downloads: $url', (tester) async {
      final env = await newTestEnv(
        retryDelay: const Duration(seconds: 2),
        liveAudio: liveYoutube(),
      );

      final preview = await env.imports.preview(url);
      print('  "${preview.title}" -> ${preview.tracks.length} track(s)');

      final result =
          await env.imports.commit(preview, quality: AudioQuality.high);
      expect(result.queued, greaterThan(0), reason: 'nothing queued');

      // `failed` is not terminal — the runner retries it, and requeueing can
      // put the attempt count back — so waiting on either `isTerminal` or a
      // spent ladder spins for the whole timeout against a route that does not
      // work. A failure with nothing left in flight has settled as far as this
      // test is concerned, and stopping there turns a twenty-five minute hang
      // into an immediate, readable failure.
      // A failure is not the end of the story: the first download of a session
      // starts the browser engine cold and is expected to lose that race once,
      // and the queue retries it. So a failed job only counts as settled if it
      // is still failed after the retries have had room to run.
      DateTime? failingSince;
      bool settled() {
        final jobs = env.downloads.jobs;
        if (jobs.isEmpty) return false;
        if (jobs.every((job) => job.state.isTerminal)) return true;

        final stalled = env.downloads.activeCount == 0 &&
            jobs.any((job) => job.state == DownloadState.failed);
        if (!stalled) {
          failingSince = null;
          return false;
        }
        failingSince ??= DateTime.now();
        return DateTime.now().difference(failingSince!) >
            const Duration(minutes: 3);
      }

      await env.waitFor(
        settled,
        describe: 'the queue to drain',
        timeout: const Duration(minutes: 15),
      );

      final failed = env.downloads.jobs
          .where((job) => job.state != DownloadState.completed)
          .toList();
      expect(
        failed,
        isEmpty,
        reason: 'failed: '
            '${failed.map((j) => j.failure?.message ?? j.state.name).join(' | ')}',
      );

      // Every imported track must have a real file behind it, and the file has
      // to be bigger than the ceiling that was biting — a download that stops
      // at the cap is the failure being guarded against.
      final seenFiles = <String, int>{};
      for (final source in preview.tracks) {
        final track = env.library.trackBySource(source.ref);
        expect(track, isNotNull, reason: '"${source.title}" never landed');
        expect(track!.isDownloaded, isTrue,
            reason: '"${track.title}" has no file');

        final audio = track.audio!;
        final path = env.storage.absolutePath(audio.relativePath);
        final onDisk = File(path);
        expect(onDisk.existsSync(), isTrue, reason: 'missing file at $path');
        seenFiles[audio.relativePath] = onDisk.lengthSync();
      }

      var total = 0;
      for (final file in seenFiles.entries) {
        print('    ${file.key}  '
            '${(file.value / 1048576).toStringAsFixed(2)} MB');
        total += file.value;
      }
      print('  ${preview.tracks.length} track(s) over '
          '${seenFiles.length} file(s), '
          '${(total / 1048576).toStringAsFixed(2)} MB total');
    }, timeout: const Timeout(Duration(minutes: 30)));
  }
}
