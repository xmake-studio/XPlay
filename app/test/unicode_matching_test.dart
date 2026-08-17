import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/core/ids.dart';
import 'package:xplay/sources/source_models.dart';
import 'package:xplay/sources/track_matcher.dart';
import 'package:xplay_core/xplay_core.dart';

import 'support/env.dart';

/// What happens to a library that is not written in ASCII.
///
/// The match key used to be `[^a-z0-9\s]` — every Cyrillic, Greek, Japanese or
/// Hebrew title reduced to the empty string, which then compared *equal* to
/// every candidate's equally empty key. So a track called "Целуй меня" matched
/// every search result perfectly on title and artist alike, and was chosen, and
/// given cover art, on duration alone. Both halves of that are tested here.
void main() {
  group('match keys', () {
    test('keep letters of any script', () {
      expect(Ids.matchKey('Целуй меня'), 'целуй меня');
      expect(Ids.matchKey('ΤΡΑΓΟΥΔΙ'), 'τραγουδι');
      expect(Ids.matchKey('残酷な天使のテーゼ'), '残酷な天使のテーゼ');
    });

    test('still drop punctuation and bracketed qualifiers', () {
      expect(
        Ids.matchKey("Don't Stop Me Now (Remastered 2011)"),
        'dont stop me now',
      );
      expect(Ids.matchKey('Прости — меня!'), 'прости меня');
    });

    test('two different Russian titles no longer collide', () {
      expect(
        Ids.matchKey('Целуй меня'),
        isNot(Ids.matchKey('Города-призраки')),
      );
    });
  });

  group('scoring a candidate', () {
    SourceTrack candidate({
      required String title,
      required String artist,
      Duration duration = const Duration(minutes: 3),
    }) =>
        SourceTrack(
          ref: SourceRef(provider: 'youtube', id: '$artist-$title'),
          title: title,
          artist: artist,
          duration: duration,
        );

    int score(SourceTrack track, String title, String artist) =>
        TrackMatcher.scoreCandidate(
          track,
          title: title,
          artist: artist,
          duration: const Duration(minutes: 3),
        );

    test('an unrelated Russian song is no longer a perfect match', () {
      // The exact shape of the bug: same length, nothing else in common.
      final wrong = candidate(title: 'Города-призраки', artist: 'Три дня дождя');
      expect(score(wrong, 'Целуй меня', 'BRZ'), lessThan(60));
    });

    test('the right Russian song still scores well', () {
      final right = candidate(title: 'Целуй меня', artist: 'BRZ');
      expect(score(right, 'Целуй меня', 'BRZ'), greaterThanOrEqualTo(60));
    });

    test('a title that reduces to nothing earns no title credit', () {
      final emoji = candidate(title: '???', artist: 'Nobody');
      expect(score(emoji, '!!!', 'Someone'), lessThan(60));
    });
  });

  group('searching the library', () {
    setUpTestEnv();

    test('is case-insensitive for Cyrillic, not only ASCII', () {
      final env = testEnv;
      env.addTrack(title: 'Целуй меня', artist: 'BRZ');

      for (final needle in ['целуй', 'ЦЕЛУЙ', 'Целуй', 'мЕнЯ']) {
        expect(
          env.library.search(LibraryQuery(text: needle)),
          hasLength(1),
          reason: 'searching for "$needle" found nothing',
        );
      }
    });

    test('puts the artist you typed ahead of an incidental match', () {
      final env = testEnv;
      // The reported case: searching "imagin" among Imagine Dragons tracks and
      // getting an unrelated song whose album happens to contain the word.
      env.addTrack(title: 'Redo', artist: 'Sati Akura', album: 'Re:Imagined');
      env.addTrack(title: 'Thunder', artist: 'Imagine Dragons');
      env.addTrack(title: 'Believer', artist: 'Imagine Dragons');

      final results = env.library.search(const LibraryQuery(text: 'imagin'));
      expect(results, hasLength(3));
      expect(
        results.take(2).map((track) => track.artist),
        everyElement('Imagine Dragons'),
      );
      expect(results.last.title, 'Redo');
    });

    test('a search combined with a facet filter matches both', () {
      final env = testEnv;
      env.addTrack(title: 'Thunder', artist: 'Imagine Dragons', genres: {'Pop'});
      env.addTrack(title: 'Thunder', artist: 'Gabry Ponte', genres: {'Dance'});

      // The needle and the facet used to share a parameter slot, so the search
      // text was matched against the genre's value instead.
      final results = env.library.search(
        const LibraryQuery(text: 'thunder', genres: {'Pop'}),
      );
      expect(results, hasLength(1));
      expect(results.single.artist, 'Imagine Dragons');
    });
  });

  group('artist and album pages', () {
    setUpTestEnv();

    test('an artist page collects their tracks in album order', () {
      final env = testEnv;
      env.addTrack(title: 'B side', artist: 'Zdob', album: 'Ω', trackNumber: 2);
      env.addTrack(title: 'A side', artist: 'Zdob', album: 'Ω', trackNumber: 1);
      env.addTrack(title: 'Elsewhere', artist: 'Someone else');

      final tracks = env.library.tracksByArtist('zdob');
      expect(tracks.map((track) => track.title), ['A side', 'B side']);
    });

    test('an album page is narrowed by artist', () {
      final env = testEnv;
      env.addTrack(title: 'One', artist: 'A band', album: 'Greatest Hits');
      env.addTrack(title: 'Two', artist: 'Another band', album: 'Greatest Hits');

      expect(env.library.tracksByAlbum('Greatest Hits'), hasLength(2));
      expect(
        env.library.tracksByAlbum('Greatest Hits', artist: 'A band').single.title,
        'One',
      );
    });
  });
}
