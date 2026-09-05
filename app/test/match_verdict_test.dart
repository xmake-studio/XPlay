import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/sources/source_health.dart';
import 'package:xplay/sources/source_models.dart';
import 'package:xplay/sources/track_matcher.dart';
import 'package:xplay_core/xplay_core.dart';

import 'support/fakes.dart';

/// What the matcher says when it *cannot* decide, which is a different
/// question from what it picks when it can.
///
/// The distinction is the whole of this file. [NotFoundFailure] is terminal —
/// `isRetryable` is false, the download queue writes it to the row and the
/// track lands in the wrong-matches list — so it has to mean "this recording
/// is not on any source we asked". Every other reason for coming back
/// empty-handed is a wait, and saying "not found" instead buries a track that
/// nothing was ever wrong with.
///
/// This is not hypothetical. Fifty-two tracks were retried while YouTube was
/// sitting out a thirty-second strike; the matcher quietly dropped YouTube
/// from the sources it asked, SoundCloud answered with near-misses scoring in
/// the fifties, and all fifty-two were written off as "Nothing found" in
/// thirty-five seconds. Nineteen of them matched on the first attempt once
/// YouTube was actually asked, several at 100 and 115 against a threshold of
/// 60.
void main() {
  /// A track with a length, so the scoring has its strongest signal available.
  Track wanted() => Track(
        id: 't1',
        title: 'Wanted Song',
        artist: 'Wanted Artist',
        duration: const Duration(seconds: 200),
        addedAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
      );

  /// A candidate that is close enough to score but not to be accepted: the
  /// right title, an artist nobody can tie to the request. This is what the
  /// fallback source offers for the tracks in question, and its score being
  /// non-zero is exactly what used to defeat the old guard.
  ///
  /// Five seconds off the wanted length, and it has to be. An unnamed artist
  /// is no longer refused on its own — a title carried in full *and* a length
  /// that agrees to the second is now taken as identity, which is what stopped
  /// a transliterated artist burying a track. So "scores but is not accepted"
  /// needs one of those two to give, and the length is the one that leaves the
  /// title agreement these tests are built on intact.
  SourceTrack nearMiss() => const SourceTrack(
        ref: SourceRef(provider: 'soundcloud', id: 'near'),
        title: 'Wanted Song',
        artist: 'Somebody Else',
        duration: Duration(seconds: 205),
      );

  group('a source that never answered is not evidence of absence', () {
    test('a resting source makes the verdict a wait, not a miss', () async {
      final youtube = FakeAudioSource(key: 'youtube');
      final soundcloud = FakeAudioSource(key: 'soundcloud')
        ..searchResults = [nearMiss()];

      // YouTube is sitting out a refusal, so the matcher will not ask it at
      // all — the case the queue was actually in.
      final health = SourceHealth()
        ..noteRefusal('youtube', const RateLimitFailure(service: 'YouTube'));
      expect(health.isAvailable('youtube'), isFalse);

      final failure = await _refusalFrom(
        TrackMatcher.across([youtube, soundcloud], health: health),
        wanted(),
      );

      expect(
        youtube.searchCalls,
        isEmpty,
        reason: 'the premise: the resting source is not asked',
      );
      expect(
        failure,
        isA<XPlayFailure>().having((f) => f.isRetryable, 'isRetryable', isTrue),
        reason: 'a track nobody looked for must keep its retries',
      );
      expect(
        failure,
        isNot(isA<NotFoundFailure>()),
        reason: 'the one catalogue likely to hold this song was never opened, '
            'so "nothing found" is a claim nothing supports',
      );
    });

    test('a source that refused every query counts the same', () async {
      final youtube = FakeAudioSource(key: 'youtube')
        ..searchFailure = const RateLimitFailure(service: 'YouTube');
      final soundcloud = FakeAudioSource(key: 'soundcloud')
        ..searchResults = [nearMiss()];

      final failure = await _refusalFrom(
        // No health, so nothing is skipped: YouTube is asked and says no.
        TrackMatcher.across([youtube, soundcloud]),
        wanted(),
      );

      expect(youtube.searchCalls, isNotEmpty);
      expect(failure, isNot(isA<NotFoundFailure>()));
      expect(failure.isRetryable, isTrue);
    });

    test('a source that refused one query but answered another does not',
        () async {
      final youtube = FakeAudioSource(key: 'youtube')
        // Only the first, most specific query is refused. The looser ones are
        // answered, and an answer is evidence however poor it is.
        ..searchFailureQueue.add(const RateLimitFailure(service: 'YouTube'))
        ..searchResults = [nearMiss()];
      final soundcloud = FakeAudioSource(key: 'soundcloud')
        ..searchResults = [nearMiss()];

      final failure = await _refusalFrom(
        TrackMatcher.across([youtube, soundcloud]),
        wanted(),
      );

      expect(
        failure,
        isA<NotFoundFailure>(),
        reason: 'both catalogues were read; the song really is not in them',
      );
    });
  });

  group('when every source did answer, "not found" still means it', () {
    test('two sources, both searched, nothing good enough', () async {
      final youtube = FakeAudioSource(key: 'youtube')
        ..searchResults = [nearMiss()];
      final soundcloud = FakeAudioSource(key: 'soundcloud')
        ..searchResults = [nearMiss()];

      final failure = await _refusalFrom(
        TrackMatcher.across([youtube, soundcloud], health: SourceHealth()),
        wanted(),
      );

      expect(
        failure,
        isA<NotFoundFailure>().having(
          (f) => f.isRetryable,
          'isRetryable',
          isFalse,
        ),
        reason: 'retrying this changes nothing, and the user should be told '
            'to pick a version by hand',
      );
    });

    test('an empty answer is still an answer', () async {
      final youtube = FakeAudioSource(key: 'youtube');
      final soundcloud = FakeAudioSource(key: 'soundcloud');

      final failure = await _refusalFrom(
        TrackMatcher.across([youtube, soundcloud], health: SourceHealth()),
        wanted(),
      );

      expect(failure, isA<NotFoundFailure>());
    });
  });

  // What "this is the wrong recording" has to mean before the review screen
  // is worth anything. Re-matching used to put the track's ref back to its
  // origin and ask again — which asks the same question of the same catalogue
  // and gets the same answer, so the button deleted a file and downloaded the
  // identical bytes into its place.
  group('a recording that was rejected', () {
    SourceTrack exact(String id) => SourceTrack(
          ref: SourceRef(provider: 'youtube', id: id),
          title: 'Wanted Song',
          artist: 'Wanted Artist',
          duration: const Duration(seconds: 200),
        );

    test('is not offered again', () async {
      final youtube = FakeAudioSource(key: 'youtube')
        ..searchResults = [exact('rejected'), exact('other')];

      final match = await TrackMatcher.across([youtube]).findAudioFor(
        wanted(),
        exclude: {'youtube:rejected'},
      );

      expect(match.ref.id, 'other');
    });

    test('is refused outright when it was the only answer', () async {
      final youtube = FakeAudioSource(key: 'youtube')
        ..searchResults = [exact('rejected')];

      final failure = await _refusalFrom(
        TrackMatcher.across([youtube], health: SourceHealth()),
        wanted(),
        exclude: {'youtube:rejected'},
      );

      // Terminal, and correctly so: every source was asked and the only thing
      // any of them had is the recording that was turned down. That is the one
      // case where the review list is the right place for the row.
      expect(failure, isA<NotFoundFailure>());
    });

    test('does not strike the same id off another provider', () async {
      final youtube = FakeAudioSource(key: 'youtube');
      final soundcloud = FakeAudioSource(key: 'soundcloud')
        ..searchResults = [
          SourceTrack(
            ref: const SourceRef(provider: 'soundcloud', id: 'rejected'),
            title: 'Wanted Song',
            artist: 'Wanted Artist',
            duration: const Duration(seconds: 200),
          ),
        ];

      final match = await TrackMatcher.across(
        [youtube, soundcloud],
        health: SourceHealth(),
      ).findAudioFor(wanted(), exclude: {'youtube:rejected'});

      expect(match.ref.provider, 'soundcloud');
    });
  });

  group('pacing', () {
    test('every search waits its turn, and the matcher still matches',
        () async {
      final asked = <String>[];
      final youtube = FakeAudioSource(key: 'youtube')
        ..searchResults = [
          const SourceTrack(
            ref: SourceRef(provider: 'youtube', id: 'exact'),
            title: 'Wanted Song',
            artist: 'Wanted Artist',
            duration: Duration(seconds: 200),
          ),
        ];

      final match = await TrackMatcher.across(
        [youtube],
        pace: (provider) async => asked.add(provider),
      ).findAudioFor(wanted());

      expect(match.ref.id, 'exact');
      expect(
        asked,
        ['youtube'],
        reason: 'the pacer is consulted once per search, before it is sent — '
            'matching used to be the one part of an import that ran with no '
            'spacing at all',
      );
    });
  });
}

/// Runs [matcher] against [track] and returns the failure it refused with.
///
/// Fails the test if it matched instead: every case here is built so that
/// nothing clears the threshold, and a match would mean the fixture drifted
/// rather than that the behaviour is right.
Future<XPlayFailure> _refusalFrom(
  TrackMatcher matcher,
  Track track, {
  Set<String> exclude = const {},
}) async {
  try {
    final match = await matcher.findAudioFor(track, exclude: exclude);
    fail('expected a refusal, matched ${match.ref} instead');
  } on XPlayFailure catch (failure) {
    return failure;
  }
}
