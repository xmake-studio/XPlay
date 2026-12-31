import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/domain/download_job.dart';
import 'package:xplay/downloads/download_manager.dart';
import 'package:xplay/downloads/file_downloader.dart';
import 'package:xplay_core/xplay_core.dart';

import 'support/env.dart';

/// The download queue handing YouTube videos to the user's browser.
///
/// The situation it exists for: YouTube refuses this connection outright — a
/// VPN exit, most often — while the browser on the same connection plays the
/// same videos without complaint. These tests stand a fake browser in for the
/// extension and check that the queue goes to it, files what it delivers like
/// any other download, and stops bothering YouTube while the refusal lasts.
void main() {
  StreamCandidate delivered(int size) => StreamCandidate(
        url: 'browser:',
        codec: AudioCodec.opus,
        bitrateKbps: 135,
        sizeBytes: size,
        container: 'webm',
        providerTag: 'browser',
      );

  group('when YouTube refuses this connection', () {
    test('the browser fetches it and the track is filed as downloaded',
        () async {
      final env = await newTestEnv();
      addTearDown(env.dispose);
      final browser = _FakeBrowser(delivered);
      env.downloads.browserFetcher = browser;

      final track = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'refused'),
      );
      env.offerStream('refused');
      env.audio.resolveFailures['refused'] =
          SourceFailure.verificationRequired(title: 'Song');

      env.downloads.enqueue(track);
      await env.waitForIdle(timeout: const Duration(seconds: 10));

      expect(env.stateOf(track.id), DownloadState.completed);
      expect(browser.asked, ['refused']);
      final audio = env.library.track(track.id)!.audio!;
      expect(audio.codec, AudioCodec.opus);
      expect(audio.sizeBytes, _FakeBrowser.bytes.length);
      expect(audio.relativePath, endsWith('.webm'));
      expect(
        File(env.storage.absolutePath(audio.relativePath)).readAsBytesSync(),
        _FakeBrowser.bytes,
      );
    });

    test('later tracks go to the browser first instead of being refused '
        'again', () async {
      final env = await newTestEnv();
      addTearDown(env.dispose);
      final browser = _FakeBrowser(delivered);
      env.downloads.browserFetcher = browser;

      final first = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'one'),
      );
      env.audio.resolveFailures['one'] =
          SourceFailure.verificationRequired(title: 'One');
      env.downloads.enqueue(first);
      await env.waitForIdle(timeout: const Duration(seconds: 10));

      final second = env.addTrack(
        title: 'Two',
        source: const SourceRef(provider: 'youtube', id: 'two'),
      );
      env.offerStream('two');
      env.downloads.enqueue(second);
      await env.waitForIdle(timeout: const Duration(seconds: 10));

      expect(env.stateOf(second.id), DownloadState.completed);
      expect(browser.asked, ['one', 'two']);
      expect(env.audio.resolveCalls, ['one'],
          reason: 'YouTube was not asked about the second track at all');
    });

    test('with no browser connected, YouTube\'s refusal stands', () async {
      final env = await newTestEnv();
      addTearDown(env.dispose);
      final browser = _FakeBrowser(delivered)..available = false;
      env.downloads.browserFetcher = browser;

      final track = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'refused'),
      );
      env.audio.resolveFailures['refused'] =
          SourceFailure.verificationRequired(title: 'Song');

      env.downloads.enqueue(track);
      await env.waitForIdle(timeout: const Duration(seconds: 10));

      expect(env.stateOf(track.id), DownloadState.failed);
      expect(browser.asked, isEmpty);
      expect(env.jobFor(track.id)!.failure!.code,
          'source.verification_required');
    });

    test('when the browser cannot either, its reason is the one shown',
        () async {
      final env = await newTestEnv();
      addTearDown(env.dispose);
      final browser = _FakeBrowser(delivered)
        ..failure = SourceFailure.browserFailed(
          title: 'Song',
          reason: 'the player never started fetching this video.',
        );
      env.downloads.browserFetcher = browser;

      final track = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'refused'),
      );
      env.audio.resolveFailures['refused'] =
          SourceFailure.verificationRequired(title: 'Song');

      env.downloads.enqueue(track);
      await env.waitFor(
        () => env.jobFor(track.id)?.failure?.code == 'source.browser_failed',
        timeout: const Duration(seconds: 10),
      );
      expect(
        env.jobFor(track.id)!.failure!.message,
        contains('never started'),
      );
    });
  });

  test('a track YouTube serves directly never involves the browser', () async {
    final env = await newTestEnv();
    addTearDown(env.dispose);
    final browser = _FakeBrowser(delivered);
    env.downloads.browserFetcher = browser;

    final track = env.addTrack(
      source: const SourceRef(provider: 'youtube', id: 'fine'),
    );
    env.offerStream('fine');
    env.downloads.enqueue(track);
    await env.waitForIdle();

    expect(env.stateOf(track.id), DownloadState.completed);
    expect(browser.asked, isEmpty);
  });
}

class _FakeBrowser implements BrowserFetcher {
  _FakeBrowser(this.describe);

  static final List<int> bytes = List<int>.generate(3000, (i) => i * 31 & 0xff);

  final StreamCandidate Function(int size) describe;

  @override
  bool available = true;

  XPlayFailure? failure;

  final List<String> asked = [];

  @override
  Future<StreamCandidate> fetch({
    required String videoId,
    required String title,
    required String partialPath,
    required CancellationToken token,
    required void Function(int done, int total) onProgress,
  }) async {
    asked.add(videoId);
    if (failure != null) throw failure!;
    final file = File(partialPath);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes);
    onProgress(bytes.length, bytes.length);
    return describe(bytes.length);
  }
}
