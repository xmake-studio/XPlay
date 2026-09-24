@Tags(['manual'])
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/sources/audius_source.dart';
import 'package:xplay/sources/bandcamp_source.dart';
import 'package:xplay/sources/deezer_links.dart';
import 'package:xplay/sources/internet_archive_source.dart';
import 'package:xplay/sources/soundcloud_source.dart';
import 'package:xplay/sources/track_source.dart';
import 'package:xplay_core/xplay_core.dart';

/// Bandcamp, Audius, the Internet Archive and the link imports, against the
/// real services.
///
///   flutter test test/manual/more_sources_live_test.dart --run-skipped
///
/// The offline suite pins each adapter to the shapes these services answered
/// with when it was written. Two of them are read off web pages rather than an
/// API — Bandcamp entirely, SoundCloud's client id — and pages are reshaped
/// without notice, so this is the test that says whether each one still works
/// today. Each case prints what it found, so a failure shows how far it got.
void main() {
  const long = Timeout(Duration(minutes: 3));

  /// Searches, resolves the first result that will serve audio, and reads
  /// enough of it to prove the bytes are real.
  Future<void> searchAndFetch(TrackSource source, String query) async {
    final results = await source.search(query, limit: 5);
    expect(results, isNotEmpty, reason: '${source.displayName} found nothing');
    for (final result in results) {
      // ignore: avoid_print
      print(
        '${result.artist} - ${result.title} '
        '(${result.duration.inSeconds}s, ${result.ref})',
      );
    }

    for (final result in results) {
      var received = 0;
      try {
        final streams = await source.resolveStreams(result.ref);
        final chosen = StreamCandidate.pickBest(streams, AudioQuality.high)!;
        // ignore: avoid_print
        print('chose $chosen');
        await for (final chunk in source.download(result.ref, chosen)) {
          received += chunk.length;
          if (received > 64 * 1024) break;
        }
      } on XPlayFailure catch (failure) {
        // ignore: avoid_print
        print('  skipped ${result.title}: ${failure.code}');
        continue;
      }
      expect(received, greaterThan(64 * 1024));
      return;
    }
    fail('no ${source.displayName} result offered a downloadable stream');
  }

  Future<void> importLink(CollectionSource source, String url) async {
    final collection = await source.collection(url);
    // ignore: avoid_print
    print(
      '"${collection.title}" by ${collection.author}: '
      '${collection.tracks.length} tracks',
    );
    for (final track in collection.tracks.take(5)) {
      // ignore: avoid_print
      print(
        '  ${track.artist} - ${track.title} '
        '(${track.duration.inSeconds}s, ${track.ref})',
      );
    }
    expect(collection.tracks, isNotEmpty);
  }

  group('Bandcamp', () {
    test('search, resolve and download', timeout: long, () async {
      final source = BandcampSource();
      addTearDown(source.close);
      await searchAndFetch(source, 'perturbator future club');
    });

    test('an album link', timeout: long, () async {
      final source = BandcampSource();
      addTearDown(source.close);
      await importLink(
        source,
        'https://perturbator.bandcamp.com/album/dangerous-days',
      );
    });
  });

  group('Audius', () {
    test('search, resolve and download', timeout: long, () async {
      final source = AudiusSource();
      addTearDown(source.close);
      await searchAndFetch(source, 'phonk');
    });
  });

  group('Internet Archive', () {
    test('search, resolve and download', timeout: long, () async {
      final source = InternetArchiveSource();
      addTearDown(source.close);
      await searchAndFetch(source, 'grateful dead scarlet begonias');
    });

    test('an item link', timeout: long, () async {
      final source = InternetArchiveSource();
      addTearDown(source.close);
      await importLink(
        source,
        'https://archive.org/details/gd1977-05-08.shure57.stevenson.29303.flac16',
      );
    });
  });

  group('link imports', () {
    test('a SoundCloud set', timeout: long, () async {
      final source = SoundcloudSource();
      addTearDown(source.close);
      await importLink(
        source,
        'https://soundcloud.com/soundcloud-the-peak/sets/the-peak-hot-new-electronic',
      );
    });

    test('a Deezer playlist', timeout: long, () async {
      final source = DeezerLinkSource();
      addTearDown(source.close);
      // Deezer's own "Top Worldwide" chart playlist.
      await importLink(source, 'https://www.deezer.com/playlist/3155776842');
    });
  });
}
