@Tags(['manual'])
library;

// Printing is the point of this file: it is run by hand to find out what
// YouTube is doing today, and what it prints — the format list, the sizes, the
// route each video took — is the result. A pass or fail alone would not say
// which of the paths worked.
// ignore_for_file: avoid_print


import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/sources/youtube_source.dart';
import 'package:xplay_core/xplay_core.dart';

/// Live checks against YouTube, run by hand.
///
/// Tagged `manual` so an ordinary `flutter test` run skips them: they need the
/// network, they are slow, and they fail for reasons that are about YouTube
/// rather than about this repository. Run them when downloads have stopped
/// working and you need to know *which* step stopped:
///
/// ```
/// flutter test test/manual/youtube_live_test.dart --tags manual
/// ```
///
/// The three tests below are deliberately one per step, because the steps fail
/// independently and the fix is different for each. Metadata failing points at
/// the client version pinned in [YoutubeSource]; resolving failing points at
/// the same place; the transfer failing while the first two pass is the
/// address, not the code.
void main() {
  // Google has hosted this since 2009 and is not going to delete it, so a
  // failure here is about the extractor rather than about the video. Its audio
  // is also comfortably under a megabyte, which matters: it is the one video
  // that still transfers whole from an address that has not proved itself.
  const shortVideo = 'jNQXAC9IVRw';

  // A ten-minute Creative Commons film from the Blender Foundation. Long
  // enough that its audio is well past any cap, which is the point.
  const longVideo = 'aqz-KE-bpKQ';

  late YoutubeSource source;

  setUp(() => source = YoutubeSource());
  tearDown(() => source.close());

  SourceRef refTo(String id) => SourceRef(
        provider: 'youtube',
        id: id,
        url: 'https://www.youtube.com/watch?v=$id',
      );

  test('reads metadata', () async {
    final track = await source.details(refTo(shortVideo));
    print('title:    ${track.title}');
    print('artist:   ${track.artist}');
    print('duration: ${track.duration}');
    expect(track.title, isNotEmpty);
    expect(track.duration, greaterThan(Duration.zero));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('resolves audio streams', () async {
    final streams = await source.resolveStreams(refTo(longVideo));
    for (final stream in streams) {
      print('itag=${stream.providerTag} ${stream.codec.name} '
          '${stream.bitrateKbps}kbps ${stream.sizeBytes} bytes');
    }
    expect(streams, isNotEmpty);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('transfers a whole short file', () async {
    final streams = await source.resolveStreams(refTo(shortVideo));
    final pick = streams.reduce(
      (a, b) => a.bitrateKbps >= b.bitrateKbps ? a : b,
    );
    print('picked itag=${pick.providerTag}, ${pick.sizeBytes} bytes');

    var received = 0;
    await for (final chunk in source.download(refTo(shortVideo), pick)) {
      received += chunk.length;
    }
    print('received $received of ${pick.sizeBytes}');
    expect(received, pick.sizeBytes);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('transfers a whole file through the playlist path', () async {
    // Chosen because it offers HLS audio; not every upload does, and a video
    // without it would make this test look broken when it is only unlucky.
    const withPlaylist = 'dQw4w9WgXcQ';
    final ref = refTo(withPlaylist);

    final candidates = await source.playlistCandidates(ref);
    for (final candidate in candidates) {
      print('  offered: $candidate');
    }
    if (candidates.isEmpty) {
      print('SKIPPED: YouTube offered no HLS audio for $withPlaylist today');
      return;
    }

    final pick = candidates.reduce(
      (a, b) => a.bitrateKbps >= b.bitrateKbps ? a : b,
    );
    print('picked ${pick.providerTag}, ${pick.sizeBytes} bytes, '
        '${pick.codec.label}, .${pick.container}');

    final sw = Stopwatch()..start();
    var received = 0;
    var firstChunk = <int>[];
    await for (final chunk in source.download(ref, pick)) {
      if (firstChunk.isEmpty) firstChunk = chunk;
      received += chunk.length;
    }
    sw.stop();

    print('received $received of ${pick.sizeBytes} in '
        '${(sw.elapsedMilliseconds / 1000).toStringAsFixed(1)}s');

    // The ID3 tags must be gone and the audio must start on a frame header,
    // or the file is the right length and unplayable.
    expect(firstChunk.length, greaterThan(2));
    expect(firstChunk[0], 0xFF, reason: 'first byte should be an ADTS sync');
    expect(firstChunk[1] & 0xF0, 0xF0, reason: 'ADTS sync is twelve bits');

    expect(received, greaterThanOrEqualTo((pick.sizeBytes * 0.98).round()));
  }, timeout: const Timeout(Duration(minutes: 8)));

  // A video with no route left on a refused address: its progressive streams
  // are all under the budget and it offers no playlist audio. yt-dlp cannot
  // fetch it from here either, so this is not something the app is getting
  // wrong — but *how* it gives up is, and that is what is asserted.
  //
  // The wrong answer is "XPlay could not read data from YouTube", which reads
  // as a broken app and sends the user looking for an update. The right one
  // names the address and points at the two settings that move it.
  test('gives a refused video the right diagnosis', () async {
    final streams = await source.resolveStreams(refTo(longVideo));
    for (final stream in streams) {
      print('  offered: $stream');
    }
    final pick = StreamCandidate.pickBest(streams, AudioQuality.high);
    expect(pick, isNotNull);
    print('picked itag=${pick!.providerTag}, ${pick.sizeBytes} bytes, '
        '${pick.codec.label}, .${pick.container}');

    var received = 0;
    Object? failure;
    try {
      await for (final chunk in source.download(refTo(longVideo), pick)) {
        received += chunk.length;
      }
    } on Object catch (error) {
      failure = error;
    }
    print('received $received of ${pick.sizeBytes}');

    if (failure == null) {
      // The address is in favour again, or YouTube changed its mind about
      // this video. Either way the transfer is the thing that mattered.
      print('downloaded in full — nothing to diagnose today');
      expect(received, greaterThanOrEqualTo((pick.sizeBytes * 0.98).round()));
      return;
    }

    print('stopped with: $failure');
    expect(failure, isA<XPlayFailure>());
    expect(
      (failure as XPlayFailure).code,
      'source.verification_required',
      reason: 'a refused address must not be reported as a broken extractor',
    );
  }, timeout: const Timeout(Duration(minutes: 8)));
}
