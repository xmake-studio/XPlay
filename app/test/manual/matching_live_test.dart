@Tags(['manual'])
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/sources/audius_source.dart';
import 'package:xplay/sources/bandcamp_source.dart';
import 'package:xplay/sources/deezer_links.dart';
import 'package:xplay/sources/soundcloud_source.dart';
import 'package:xplay/sources/track_matcher.dart';
import 'package:xplay_core/xplay_core.dart';

/// How often the sources other than YouTube find a song on their own.
///
///   flutter test test/manual/matching_live_test.dart --run-skipped
///
/// Reads a real Deezer chart, then asks SoundCloud, Bandcamp and Audius for
/// each song through the matcher the download queue uses, and prints which of
/// them answered and how well. YouTube is left out deliberately: this measures
/// the fallbacks, which is what a track falls through to when YouTube has
/// nothing convincing or is refusing.
void main() {
  test('a Deezer chart, matched without YouTube',
      timeout: const Timeout(Duration(minutes: 10)), () async {
    final deezer = DeezerLinkSource();
    final sources = [SoundcloudSource(), BandcampSource(), AudiusSource()];
    addTearDown(() {
      deezer.close();
      for (final source in sources) {
        source.close();
      }
    });

    final chart =
        await deezer.collection('https://www.deezer.com/playlist/3155776842');
    final wanted = chart.tracks.take(15).toList();

    final byProvider = <String, int>{};
    var matched = 0;
    for (final entry in wanted) {
      final track = entry.toTrack(id: entry.ref.id);
      try {
        final match = await TrackMatcher.across(sources).findAudioFor(track);
        matched++;
        byProvider.update(match.ref.provider, (n) => n + 1, ifAbsent: () => 1);
        // ignore: avoid_print
        print('OK   ${track.artist} - ${track.title}  ->  '
            '${match.ref.provider}: ${match.artist} - ${match.title}');
      } on XPlayFailure catch (failure) {
        // ignore: avoid_print
        print('MISS ${track.artist} - ${track.title}  (${failure.code})');
      }
    }

    // ignore: avoid_print
    print('\n$matched of ${wanted.length} matched: $byProvider');
    expect(matched, greaterThan(0));
  });
}
