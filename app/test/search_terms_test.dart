import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/sources/search_terms.dart';

/// The normalisation that decides whether a lookup finds anything.
///
/// These are not cosmetic: LRCLIB and Deezer both answer "nothing at all" for
/// a title carrying a qualifier they do not use, so every case here is the
/// difference between a track having lyrics and cover art and having neither.
void main() {
  group('stripping qualifiers', () {
    test('drops a bracketed remaster tag', () {
      expect(
        SearchTerms.stripQualifiers('Never Gonna Give You Up [4K Remaster]'),
        'Never Gonna Give You Up',
      );
    });

    test('drops several stacked brackets', () {
      expect(
        SearchTerms.stripQualifiers(
          'Feel Good Inc. (Official Video) [HD] [Remastered 2019]',
        ),
        'Feel Good Inc.',
      );
    });

    test('drops a bare trailing qualifier', () {
      expect(
        SearchTerms.stripQualifiers('Blue Monday - Official Video'),
        'Blue Monday',
      );
      expect(SearchTerms.stripQualifiers('Sexy Boy | 4K'), 'Sexy Boy');
    });

    test('leaves a title that has nothing to strip alone', () {
      expect(
        SearchTerms.stripQualifiers('Around the World'),
        'Around the World',
      );
    });
  });

  group('cleaning an artist', () {
    test('unglues a VEVO channel name', () {
      expect(SearchTerms.cleanArtist('RickAstleyVEVO'), 'RickAstley');
    });

    test('drops a Topic suffix', () {
      expect(SearchTerms.cleanArtist('Kavinsky - Topic'), 'Kavinsky');
    });

    test('drops trailing channel branding', () {
      expect(SearchTerms.cleanArtist('New Order Official'), 'New Order');
      expect(SearchTerms.cleanArtist('Warp Records'), 'Warp');
    });

    test('never returns an empty string', () {
      // Stripping "Official" from a channel called only that would leave
      // nothing to search for, which finds every song ever written.
      expect(SearchTerms.cleanArtist('Official'), 'Official');
    });
  });

  group('the variants a lookup tries', () {
    test('the first title tried is always the one it was given', () {
      final variants =
          SearchTerms.titleVariants('Song (Live at Wembley) feat. Someone');
      expect(variants.first, 'Song (Live at Wembley) feat. Someone');
    });

    test('a clean title produces exactly one attempt', () {
      // The common case must not cost three round trips.
      expect(SearchTerms.titleVariants('Nightcall'), ['Nightcall']);
      expect(SearchTerms.artistVariants('Kavinsky'), ['Kavinsky']);
    });

    test('a messy title loosens step by step, without repeats', () {
      final variants =
          SearchTerms.titleVariants('Feels [4K] (feat. Katy Perry)');
      expect(variants.first, 'Feels [4K] (feat. Katy Perry)');
      expect(variants.last, 'Feels');
      expect(variants.toSet().length, variants.length);
    });

    test('a collaboration falls back to the first artist named', () {
      expect(
        SearchTerms.artistVariants('Calvin Harris & Pharrell Williams').last,
        'Calvin Harris',
      );
    });
  });
}
