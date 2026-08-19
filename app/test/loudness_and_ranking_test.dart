import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/sources/source_models.dart';
import 'package:xplay/sources/track_matcher.dart';
import 'package:xplay_core/xplay_core.dart';

import 'support/env.dart';
import 'support/fakes.dart';

/// The three things the last round of complaints were about: which recording
/// the source list puts first, whether Ё and Е are the same letter, and what a
/// measured loudness is worth.
void main() {
  SourceTrack upload({
    required String title,
    required String artist,
    required Duration duration,
    TrackVariant variant = TrackVariant.original,
    int? views,
    String? id,
  }) =>
      SourceTrack(
        ref: SourceRef(provider: 'youtube', id: id ?? '$artist-$title'),
        title: title,
        artist: artist,
        duration: duration,
        variant: variant,
        viewCount: views,
      );

  Track wanted({
    required String title,
    required String artist,
    required Duration duration,
    TrackVariant variant = TrackVariant.original,
  }) {
    final now = DateTime.utc(2026);
    return Track(
      id: 'wanted',
      title: title,
      artist: artist,
      duration: duration,
      variant: variant,
      addedAt: now,
      updatedAt: now,
    );
  }

  group('the recording the source list puts first', () {
    /// The reported case. The library holds the 4:31 album cut; the canonical
    /// upload is the 5:52 festival performance, which used to score 25 — no
    /// star, and below any remix that happened to be the album cut's length.
    test('a longer upload of the same song by the same act is accepted', () {
      final score = TrackMatcher.scoreCandidate(
        upload(
          title: 'Rasputin',
          artist: 'Boney M.',
          duration: const Duration(minutes: 5, seconds: 52),
        ),
        title: 'Rasputin',
        artist: 'Boney M.',
        duration: const Duration(minutes: 4, seconds: 31),
      );
      expect(score, greaterThanOrEqualTo(60));
    });

    test('an exact-length upload still beats it', () {
      int score(Duration length) => TrackMatcher.scoreCandidate(
            upload(title: 'Rasputin', artist: 'Boney M.', duration: length),
            title: 'Rasputin',
            artist: 'Boney M.',
            duration: const Duration(minutes: 4, seconds: 31),
          );
      expect(
        score(const Duration(minutes: 4, seconds: 31)),
        greaterThan(score(const Duration(minutes: 5, seconds: 52))),
      );
    });

    // The bound on the rescue above. These are not other edits of the song,
    // they are other kinds of thing, and they are what the big penalty is for.
    test('a full album or an hour-long loop is still refused', () {
      for (final length in [
        const Duration(minutes: 47),
        const Duration(hours: 1),
      ]) {
        expect(
          TrackMatcher.scoreCandidate(
            upload(title: 'Rasputin', artist: 'Boney M.', duration: length),
            title: 'Rasputin',
            artist: 'Boney M.',
            duration: const Duration(minutes: 4, seconds: 31),
          ),
          lessThan(60),
          reason: 'a ${length.inMinutes}-minute upload is not the single',
        );
      }
    });

    test('the original comes before a remix that happens to fit', () async {
      // Exactly the shape of the "билборды — Плачь" complaint: the library's
      // copy is the hardstyle remix's length, because the hardstyle remix is
      // what was downloaded, which makes the wrong answer self-reinforcing.
      final source = FakeAudioSource()
        ..searchResults = [
          upload(
            title: 'Плачь (Hardstyle Remix)',
            artist: 'билборды',
            duration: const Duration(minutes: 3),
            variant: TrackVariant.remix,
            id: 'remix',
          ),
          upload(
            title: 'Плачь',
            artist: 'билборды',
            duration: const Duration(minutes: 2, seconds: 20),
            id: 'original',
          ),
        ];

      final results = await TrackMatcher(source).rank(
        wanted(
          title: 'Плачь',
          artist: 'билборды',
          duration: const Duration(minutes: 3),
        ),
      );

      expect(results.candidates.first.candidate.ref.id, 'original');
    });

    test('asking for a remix still puts the remix first', () async {
      final source = FakeAudioSource()
        ..searchResults = [
          upload(
            title: 'Плачь',
            artist: 'билборды',
            duration: const Duration(minutes: 3),
            id: 'original',
          ),
          upload(
            title: 'Плачь (Hardstyle Remix)',
            artist: 'билборды',
            duration: const Duration(minutes: 3),
            variant: TrackVariant.remix,
            id: 'remix',
          ),
        ];

      final results = await TrackMatcher(source).rank(
        wanted(
          title: 'Плачь',
          artist: 'билборды',
          duration: const Duration(minutes: 3),
          variant: TrackVariant.remix,
        ),
      );

      expect(results.candidates.first.candidate.ref.id, 'remix');
    });

    test('an unrelated song is not lifted over the right remix', () async {
      // The guard on the rule above: "is an original" must not be worth
      // anything on its own, or every stray result in the list outranks the
      // remix that was asked for.
      final source = FakeAudioSource()
        ..searchResults = [
          upload(
            title: 'Плачь (Hardstyle Remix)',
            artist: 'билборды',
            duration: const Duration(minutes: 3),
            variant: TrackVariant.remix,
            id: 'remix',
          ),
          upload(
            title: 'Совсем другая песня',
            artist: 'Кто-то ещё',
            duration: const Duration(minutes: 3),
            id: 'unrelated',
          ),
        ];

      final results = await TrackMatcher(source).rank(
        wanted(
          title: 'Плачь',
          artist: 'билборды',
          duration: const Duration(minutes: 3),
          variant: TrackVariant.remix,
        ),
      );

      expect(results.candidates.first.candidate.ref.id, 'remix');
    });
  });

  group('Е and Ё are one letter', () {
    setUpTestEnv();

    test('the library finds either spelling from either', () {
      final env = testEnv;
      env.addTrack(title: 'Всё как ты хотела', artist: 'Ёлка');
      env.addTrack(title: 'Не моё', artist: 'Кто-то');

      for (final needle in ['ёлка', 'елка', 'ЕЛКА', 'всё', 'все']) {
        expect(
          env.library.search(LibraryQuery(text: needle)),
          isNotEmpty,
          reason: 'searching for "$needle" found nothing',
        );
      }
    });

    test('a playlist filtered in memory agrees with the library', () {
      final now = DateTime.utc(2026);
      final track = Track(
        id: 'a',
        title: 'Всё как ты хотела',
        artist: 'Ёлка',
        duration: const Duration(minutes: 3),
        addedAt: now,
        updatedAt: now,
      );
      // The in-memory filter and the SQL one are two implementations of one
      // rule; a spelling either of them disagreed about would show a playlist
      // and the library different answers to the same search.
      expect(const LibraryQuery(text: 'елка').matches(track), isTrue);
      expect(const LibraryQuery(text: 'Ёлка').matches(track), isTrue);
      expect(const LibraryQuery(text: 'все как').matches(track), isTrue);
    });

    test('an artist page collects both spellings', () {
      final env = testEnv;
      env.addTrack(title: 'One', artist: 'Ёлка');
      env.addTrack(title: 'Two', artist: 'Елка');
      expect(env.library.tracksByArtist('Ёлка'), hasLength(2));
      expect(env.library.tracksByArtist('елка'), hasLength(2));
    });
  });

  group('what a measured loudness is worth', () {
    test('a quiet track is brought up and a loud one down', () {
      expect(Loudness.gainDbFor(-20), closeTo(6, 1e-9));
      expect(Loudness.gainDbFor(-8), closeTo(-6, 1e-9));
      expect(Loudness.gainDbFor(-14), closeTo(0, 1e-9));
    });

    test('nonsense is left alone rather than amplified', () {
      expect(Loudness.gainDbFor(null), isNull);
      expect(Loudness.gainDbFor(-70), isNull, reason: 'silence');
      expect(Loudness.gainDbFor(3), isNull, reason: 'not a level');
      expect(Loudness.gainDbFor(double.nan), isNull);
    });

    test('nothing is moved further than the limit', () {
      expect(Loudness.gainDbFor(-45), closeTo(Loudness.maxGainDb, 1e-9));
    });

    test('a boost gives way to the file\'s own peak', () {
      // A quiet master that still touches full scale: the loudness asks for
      // +6, and there is nowhere to put it.
      expect(
        Loudness.safeGainDbFor(measuredLufs: -20, peak: 1),
        closeTo(0, 1e-9),
      );
      // Peaking at 0.4 leaves nearly 8 dB of room, so the whole boost fits.
      expect(
        Loudness.safeGainDbFor(measuredLufs: -20, peak: 0.4),
        closeTo(6, 1e-9),
      );
      // Half scale leaves a little under 6, and the boost is trimmed to it
      // rather than clipping the peak it does not fit under.
      expect(
        Loudness.safeGainDbFor(measuredLufs: -20, peak: 0.5),
        closeTo(5.845, 1e-3),
      );
      // Nobody measured a peak: boost conservatively rather than not at all.
      expect(Loudness.safeGainDbFor(measuredLufs: -20, peak: null), 3);
      // Attenuation never has to ask.
      expect(
        Loudness.safeGainDbFor(measuredLufs: -6, peak: 1),
        closeTo(-8, 1e-9),
      );
    });
  });
}
