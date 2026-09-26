@Tags(['manual'])
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/sources/audius_source.dart';
import 'package:xplay/sources/bandcamp_source.dart';
import 'package:xplay/sources/track_source.dart';
import 'package:xplay/sources/ytdlp_source.dart';
import 'package:xplay_core/xplay_core.dart';

/// Asks the new sources, live, whether they do what this app assumes.
///
/// Everything else about them is covered offline against fixed JSON, which
/// proves the parsing and proves nothing about the services. These are the
/// assertions that can only be made against the real thing: that the discovery
/// directory still answers, that a search still returns tracks, that a stream
/// endpoint still hands over audio, and — for yt-dlp — that this machine's
/// copy still speaks the JSON this adapter reads.
///
/// Run with:
///   flutter test test/manual/new_sources_live_test.dart --run-skipped
void main() {
  /// Reads the first part of a track and reports how much arrived.
  ///
  /// Only the first part: this is proving the endpoint serves audio, not
  /// downloading somebody's record in a test run.
  Future<int> firstBytesOf(
    TrackSource source,
    SourceRef ref,
    StreamCandidate stream,
  ) async {
    var read = 0;
    await for (final chunk in source.download(ref, stream)) {
      read += chunk.length;
      if (read > 64 * 1024) break;
    }
    return read;
  }

  group('Audius', () {
    late AudiusSource source;

    setUp(() => source = AudiusSource());
    tearDown(() => source.close());

    test('search returns real tracks with lengths', () async {
      final results = await source.search('phonk', limit: 10);

      expect(results, isNotEmpty, reason: 'the catalogue is not that small');
      for (final track in results) {
        expect(track.ref.provider, 'audius');
        expect(track.title, isNotEmpty);
        expect(
          track.duration,
          greaterThan(Duration.zero),
          reason: "length is the matcher's strongest signal",
        );
      }
      // ignore: avoid_print
      print('Audius: ${results.length} hits, first = ${results.first}');
    });

    test('a hit resolves to audio that actually transfers', () async {
      final results = await source.search('lofi', limit: 10);
      expect(results, isNotEmpty);

      // Walked rather than taking the first, because an artist may publish a
      // track and withhold the stream — a pre-release, or one gated behind a
      // purchase. That is a normal part of the catalogue, not a failure, and
      // the queue's answer to it is to try the next candidate.
      for (final candidate in results) {
        final List<StreamCandidate> streams;
        try {
          streams = await source.resolveStreams(candidate.ref);
        } on SourceFailure {
          continue;
        }

        final read = await firstBytesOf(source, candidate.ref, streams.first);
        expect(read, greaterThan(16 * 1024));
        // ignore: avoid_print
        print('Audius: ${candidate.title} served ${read ~/ 1024} KB');
        return;
      }
      fail('not one of ten results would hand over any audio');
    });
  });

  group('Bandcamp', () {
    late BandcampSource source;

    setUp(() => source = BandcampSource());
    tearDown(() => source.close());

    test('search answers with tracks that carry a page to fetch', () async {
      final results = await source.search('ambient', limit: 10);

      expect(results, isNotEmpty);
      for (final track in results) {
        expect(track.ref.provider, 'bandcamp');
        expect(track.title, isNotEmpty);
        expect(
          track.ref.url,
          isNotNull,
          reason: 'the page URL is the only way back to this track',
        );
      }
      // ignore: avoid_print
      print('Bandcamp: ${results.length} hits, first = ${results.first}');
    });

    test('a hit resolves to a length and audio that transfers', () async {
      final results = await source.search('lowercase noises', limit: 10);
      expect(results, isNotEmpty);

      for (final candidate in results) {
        final List<StreamCandidate> streams;
        try {
          streams = await source.resolveStreams(candidate.ref);
        } on SourceFailure {
          // Album-only, or withheld until purchase.
          continue;
        }

        // The length the search could not state is on the page, and this is
        // where the library finally gets it.
        final full = await source.details(candidate.ref);
        expect(full.duration, greaterThan(Duration.zero));

        final read = await firstBytesOf(source, candidate.ref, streams.first);
        expect(read, greaterThan(16 * 1024));
        // ignore: avoid_print
        print('Bandcamp: ${full.artist} - ${full.title} (${full.duration}) '
            'served ${read ~/ 1024} KB');
        return;
      }
      fail('not one of ten results would hand over any audio');
    });

    test('a dead link is reported as unavailable, not as a crash', () async {
      await expectLater(
        source.resolveStreams(
          const SourceRef(
            provider: 'bandcamp',
            id: 'nope',
            url: 'https://xplay-does-not-exist.bandcamp.com/track/nope',
          ),
        ),
        throwsA(isA<XPlayFailure>()),
      );
    });
  });

  group('yt-dlp', () {
    test('is installed, and its YouTube search still parses', () async {
      final binary = await YtDlpBinary.locate();
      if (binary == null) {
        // ignore: avoid_print
        print('yt-dlp is not installed here — nothing to check');
        return;
      }

      final source = YtDlpSource(site: YtDlpSite.youtube, binary: binary);
      addTearDown(source.close);

      final results = await source.search('kordhell murder in my mind',
          limit: 3);
      expect(results, isNotEmpty, reason: 'ytsearch returned nothing at all');
      for (final track in results) {
        expect(track.ref.provider, 'ytdlp');
        expect(track.ref.url, isNotNull);
        expect(
          track.duration,
          greaterThan(Duration.zero),
          reason: 'a flat YouTube search does state a length',
        );
      }
      // ignore: avoid_print
      print('yt-dlp: ${results.length} hits, first = ${results.first}');

      final streams = await source.resolveStreams(results.first.ref);
      expect(streams, isNotEmpty);
      expect(streams.first.providerTag, isNotNull);
      // ignore: avoid_print
      print('yt-dlp: ${streams.length} audio formats, '
          'best = ${streams.first}');

      // Deliberately *not* asserted. This is where a refused address answers
      // 403 no matter which extractor asked — see [YtDlpSite.youtube] — and a
      // test that failed on it would be reporting the network rather than the
      // code. What it prints is the useful part: whether this connection is
      // one of the refused ones today.
      try {
        final read =
            await firstBytesOf(source, results.first.ref, streams.first);
        // ignore: avoid_print
        print('yt-dlp: transferred ${read ~/ 1024} KB');
      } on XPlayFailure catch (failure) {
        // ignore: avoid_print
        print('yt-dlp: this address is refused the bytes — ${failure.code}');
      }
    });
  });
}
