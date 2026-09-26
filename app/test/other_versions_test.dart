import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/sources/source_models.dart';
import 'package:xplay/sources/title_parser.dart';
import 'package:xplay/sources/track_matcher.dart';
import 'package:xplay_core/xplay_core.dart';

/// Someone else's version of a song is not the song.
///
/// Every case here is from one live run: a Deezer chart of fifteen songs,
/// matched against SoundCloud, Bandcamp and Audius without YouTube. All
/// fifteen "matched", and four of them were somebody's flip, refix, edit or
/// remix — each accepted as the original.
void main() {
  group('what a title says about its version', () {
    test('a DJ\'s own words for a remix', () {
      const cases = {
        'Janice STFU (SPOONE Flip)': TrackVariant.remix,
        'JANICE STFU (AMAPIANO REFIX)': TrackVariant.remix,
        'Be By You (Mister Diesel Edit)': TrackVariant.remix,
        'Song (Bootleg)': TrackVariant.remix,
        'Song - Rework': TrackVariant.remix,
        'Song x Other Song (Mashup)': TrackVariant.remix,
        'Song (Re-Edit)': TrackVariant.remix,
        'Janice STFU (Chopped & Screwed)': TrackVariant.slowed,
        'Been By Now (Rendition)': TrackVariant.cover,
      };
      cases.forEach((input, expected) {
        expect(TitleParser.detectVariant(input), expected, reason: input);
      });
    });

    test('the release\'s own shorter cut is still the original', () {
      for (final input in [
        'Song (Radio Edit)',
        'Song - Single Edit',
        'Song (Album Edit)',
        'Song (Clean Edit)',
        'Editorial Board',
        'Flipside',
      ]) {
        expect(
          TitleParser.detectVariant(input),
          TrackVariant.original,
          reason: input,
        );
      }
    });
  });

  group('matching an original', () {
    int score(SourceTrack candidate, {Duration? wanted}) =>
        TrackMatcher.scoreCandidate(
          candidate,
          title: 'Mexico Honey',
          artist: 'Kacey Musgraves',
          duration: wanted ?? const Duration(seconds: 223),
        );

    SourceTrack upload(
      String title, {
      int seconds = 224,
      TrackVariant? variant,
    }) => SourceTrack(
      ref: const SourceRef(provider: 'soundcloud', id: '1'),
      title: title,
      artist: 'Kacey Musgraves',
      duration: Duration(seconds: seconds),
      variant: variant ?? TitleParser.detectVariant(title),
    );

    test('a remix with every other detail right is not taken unattended', () {
      final remix = upload('Mexico Honey (DJ Drug War and PRPL NRG Remix)');
      expect(remix.variant, TrackVariant.remix);
      expect(score(remix), lessThan(TrackMatcher.acceptThreshold));
    });

    test('the original still is', () {
      expect(
        score(upload('Mexico Honey')),
        greaterThanOrEqualTo(TrackMatcher.acceptThreshold),
      );
    });

    test('asking for the remix still finds it', () {
      final remix = upload('Mexico Honey (DJ Drug War and PRPL NRG Remix)');
      expect(
        TrackMatcher.scoreCandidate(
          remix,
          title: 'Mexico Honey',
          artist: 'Kacey Musgraves',
          duration: const Duration(seconds: 223),
          wantedVariant: TrackVariant.remix,
        ),
        greaterThanOrEqualTo(TrackMatcher.acceptThreshold),
      );
    });

    test('a candidate with no length ranks below one whose length agrees, '
        'and is still accepted on its names', () {
      final unknownLength = score(upload('Mexico Honey', seconds: 0));
      final agreeing = score(upload('Mexico Honey'));
      expect(unknownLength, lessThan(agreeing));
      expect(unknownLength, greaterThanOrEqualTo(TrackMatcher.acceptThreshold));
    });

    test(
      'a length-less bootleg with only its name going for it is refused',
      () {
        expect(
          score(upload('Mexico Honey (Club Refix)', seconds: 0)),
          lessThan(TrackMatcher.acceptThreshold),
        );
      },
    );

    test('a cover is the artist\'s own only when the artist uploaded it', () {
      SourceTrack rendition(String uploader) => SourceTrack(
        ref: const SourceRef(provider: 'soundcloud', id: '2'),
        title: 'Been By Now (Rendition)',
        artist: 'Morgan Wallen',
        duration: const Duration(seconds: 213),
        variant: TrackVariant.cover,
        uploaderName: uploader,
      );
      int scoreBy(String uploader) => TrackMatcher.scoreCandidate(
        rendition(uploader),
        title: 'Been By Now',
        artist: 'Morgan Wallen',
        duration: const Duration(seconds: 213),
      );

      expect(scoreBy('Ty Greene'), lessThan(TrackMatcher.acceptThreshold));
      expect(
        scoreBy('Morgan Wallen'),
        greaterThanOrEqualTo(TrackMatcher.acceptThreshold),
      );
    });

    test('a DJ tool is not the song', () {
      final tool = SourceTrack(
        ref: const SourceRef(provider: 'bandcamp', id: '3'),
        title: '116 - Been By Now (Intro & Outro)',
        artist: 'Morgan Wallen',
        duration: Duration.zero,
      );
      expect(
        TrackMatcher.scoreCandidate(
          tool,
          title: 'Been By Now',
          artist: 'Morgan Wallen',
          duration: const Duration(seconds: 213),
        ),
        lessThan(TrackMatcher.acceptThreshold),
      );
    });
  });
}
