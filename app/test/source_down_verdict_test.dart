import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/sources/source_health.dart';
import 'package:xplay/sources/source_models.dart';
import 'package:xplay/sources/track_matcher.dart';
import 'package:xplay_core/xplay_core.dart';

import 'support/fakes.dart';

/// How long a source that will not answer may hold a verdict up.
///
/// `match_verdict_test.dart` pins the rule this bounds: a source nobody heard
/// from is not evidence that a song is missing, so the matcher reports a wait
/// rather than "not found". That is right for a source having a bad few
/// minutes. It is wrong for one that has stopped working — an endpoint that
/// moved, a page that was redesigned — because "wait" then means for ever:
/// every track no other source can find is deferred, retried and deferred
/// again, and the queue never drains.
///
/// So a secondary source that has refused its way to the top of the rest
/// ladder no longer counts. The primary source keeps the full protection: it
/// is the catalogue that holds most songs, and a long block there is exactly
/// the case the rule was written for.
void main() {
  Track wanted() => Track(
    id: 't1',
    title: 'Wanted Song',
    artist: 'Wanted Artist',
    duration: const Duration(seconds: 200),
    addedAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
  );

  /// Scores, but is not good enough to take.
  SourceTrack nearMiss(String provider) => SourceTrack(
    ref: SourceRef(provider: provider, id: 'near'),
    title: 'Wanted Song',
    artist: 'Somebody Else',
    duration: const Duration(seconds: 205),
  );

  /// A health record in which [key] has refused on every rung of the ladder.
  SourceHealth downFor(String key) {
    var now = DateTime.utc(2026);
    final health = SourceHealth(clock: () => now);
    for (var i = 0; i < SourceHealth.defaultLadder.length; i++) {
      health.noteRefusal(
        key,
        SourceFailure.extractorBroken(source: key, cause: 'moved'),
      );
      // Let the rest run out, so the next refusal is a new strike rather
      // than the same one arriving late.
      now = now.add(const Duration(hours: 1));
    }
    health.noteRefusal(
      key,
      SourceFailure.extractorBroken(source: key, cause: 'moved'),
    );
    return health;
  }

  Future<XPlayFailure> refusal(TrackMatcher matcher) async {
    try {
      final match = await matcher.findAudioFor(wanted());
      fail('expected a refusal, matched ${match.ref} instead');
    } on XPlayFailure catch (failure) {
      return failure;
    }
  }

  test('the ladder knows when a source is down, and a recovery undoes it', () {
    final health = downFor('bandcamp');
    expect(health.isDown('bandcamp'), isTrue);
    expect(health.isDown('youtube'), isFalse);

    health.clear();
    expect(health.isDown('bandcamp'), isFalse);
  });

  test(
    'a secondary source that is down does not keep a track waiting',
    () async {
      final youtube = FakeAudioSource()..searchResults = [nearMiss('youtube')];
      final bandcamp = FakeAudioSource(key: 'bandcamp');

      final failure = await refusal(
        TrackMatcher.across([youtube, bandcamp], health: downFor('bandcamp')),
      );

      expect(
        bandcamp.searchCalls,
        isEmpty,
        reason: 'the premise: it is resting, so it is not asked',
      );
      expect(
        failure,
        isA<NotFoundFailure>(),
        reason: 'a source that has stopped working is not about to answer',
      );
    },
  );

  test('a secondary source merely resting still does', () async {
    final youtube = FakeAudioSource()..searchResults = [nearMiss('youtube')];
    final bandcamp = FakeAudioSource(key: 'bandcamp');
    final health = SourceHealth()
      ..noteRefusal('bandcamp', const RateLimitFailure(service: 'Bandcamp'));

    final failure = await refusal(
      TrackMatcher.across([youtube, bandcamp], health: health),
    );

    expect(failure, isNot(isA<NotFoundFailure>()));
    expect(failure.isRetryable, isTrue);
  });

  test('the primary source keeps the full protection however long it is '
      'down', () async {
    final youtube = FakeAudioSource();
    final soundcloud = FakeAudioSource(key: 'soundcloud')
      ..searchResults = [nearMiss('soundcloud')];

    final failure = await refusal(
      TrackMatcher.across([youtube, soundcloud], health: downFor('youtube')),
    );

    expect(failure, isNot(isA<NotFoundFailure>()));
    expect(failure.isRetryable, isTrue);
  });
}
