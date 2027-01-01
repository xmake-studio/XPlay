import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/data/db/app_database.dart';
import 'package:xplay/data/db/attempt_dao.dart';
import 'package:xplay/domain/download_job.dart';
import 'package:xplay/domain/source_attempt.dart';
import 'package:xplay/sources/source_models.dart';
import 'package:xplay_core/xplay_core.dart';

import 'support/env.dart';

/// What each source has already said about each track, and what the queue does
/// with it.
///
/// The behaviour under test is "do not ask a second time". Everything here is
/// therefore an assertion about how many searches happened, not only about
/// what the answer was.
void main() {
  group('the attempt log', () {
    late AppDatabase database;
    late SourceAttemptDao dao;

    setUp(() {
      database = AppDatabase.openInMemory();
      dao = SourceAttemptDao(database);
      // The table has a foreign key onto `tracks`, so there has to be a row.
      database.raw.execute(
        'INSERT INTO tracks (id, title, artist, added_at, updated_at) '
        "VALUES ('t1', 'Song', 'Artist', '2026-01-01T00:00:00.000Z', "
        "'2026-01-01T00:00:00.000Z')",
      );
    });

    tearDown(() => database.close());

    SourceAttempt attempt(
      String provider,
      XPlayFailure failure, {
      DateTime? at,
    }) =>
        SourceAttempt.from(
          trackId: 't1',
          provider: provider,
          label: provider,
          failure: failure,
          at: at,
        );

    test('a catalogue saying it does not have the song stands indefinitely',
        () {
      dao.record(
        attempt(
          'soundcloud',
          const NotFoundFailure(what: 'x'),
          // Long enough ago that anything with an expiry would have expired.
          at: DateTime.utc(2020),
        ),
      );

      expect(dao.providersToSkip('t1'), {'soundcloud'});
    });

    test('a refusal expires, because it was never about this song', () {
      dao.record(
        attempt(
          'youtube',
          SourceFailure.signInRequired(title: 'x'),
          at: DateTime.now().toUtc().subtract(const Duration(days: 2)),
        ),
      );

      expect(
        dao.providersToSkip('t1'),
        isEmpty,
        reason: 'a bot check from two days ago says nothing about today',
      );
      expect(
        dao.forTrack('t1'),
        hasLength(1),
        reason: 'expired for the matcher, still on file for the user to read',
      );
    });

    test('a fresh refusal is respected until it ages out', () {
      dao.record(attempt('youtube', SourceFailure.signInRequired(title: 'x')));
      expect(dao.providersToSkip('t1'), {'youtube'});
    });

    test('being told again about the same source replaces the row', () {
      dao
        ..record(attempt('youtube', SourceFailure.signInRequired(title: 'x')))
        ..record(attempt('youtube', const NotFoundFailure(what: 'x')));

      final rows = dao.forTrack('t1');
      expect(rows, hasLength(1));
      expect(rows.single.permanent, isTrue);
    });

    test('clearing is what a user asking to try again means', () {
      dao.record(attempt('soundcloud', const NotFoundFailure(what: 'x')));
      dao.clear('t1');
      expect(dao.providersToSkip('t1'), isEmpty);
    });

    test('a network address problem is never permanent', () {
      // Not retryable, and still not a fact about the catalogue: it clears the
      // moment the user sets a proxy. Writing it off for good would bar a
      // source over something that has nothing to do with the song.
      expect(SourceAttempt.isPermanent('source.verification_required'), isFalse);
      expect(SourceAttempt.isPermanent('not_found'), isTrue);
    });
  });

  group('the queue', () {
    test('does not re-search a source that has already missed', () async {
      final env = await newTestEnv();
      addTearDown(env.dispose);

      // Nothing matches, from either source.
      env.audio.searchResults = const [];
      env.fallback.searchResults = const [];

      final track = env.addTrack(
        title: 'Nobody Has This',
        artist: 'Nobody',
        source: SourceRef.pending('needs-a-match'),
      );

      env.downloads.enqueue(track);
      await env.waitFor(
        () => env.stateOf(track.id) == DownloadState.failed,
        describe: 'the track to be written off',
      );

      final firstPass = env.audio.searchCalls.length;
      expect(firstPass, greaterThan(0));
      expect(
        env.downloads.attemptsFor(track.id).map((a) => a.provider),
        containsAll(<String>['youtube', 'soundcloud']),
        reason: 'the matcher asked both, so both are on record',
      );

      // Queue it again exactly as a restart or a stray "download" would.
      env.downloads.enqueue(track);
      await env.waitForIdle();

      expect(
        env.audio.searchCalls.length,
        firstPass,
        reason: 'both catalogues already answered; asking again is pure cost',
      );
    });

    test('"try again" is what puts the sources back in play', () async {
      final env = await newTestEnv();
      addTearDown(env.dispose);

      env.audio.searchResults = const [];
      env.fallback.searchResults = const [];

      final track = env.addTrack(
        title: 'Nobody Has This',
        artist: 'Nobody',
        source: SourceRef.pending('needs-a-match'),
      );

      env.downloads.enqueue(track);
      await env.waitFor(
        () => env.stateOf(track.id) == DownloadState.failed,
        describe: 'the track to be written off',
      );
      final firstPass = env.audio.searchCalls.length;

      // The song turns up after all — which is the case the button exists for.
      env.audio.searchResults = [
        SourceTrack(
          ref: const SourceRef(provider: 'youtube', id: 'found-it'),
          title: 'Nobody Has This',
          artist: 'Nobody',
          duration: const Duration(minutes: 3),
        ),
      ];
      env.offerStream('found-it');

      env.downloads.retry(env.jobFor(track.id)!.id);
      await env.waitForIdle();

      expect(env.audio.searchCalls.length, greaterThan(firstPass));
      expect(env.stateOf(track.id), DownloadState.completed);
      expect(
        env.downloads.attemptsFor(track.id),
        isEmpty,
        reason: 'the verdicts were about a search that has been overruled',
      );
    });

    test('a source that refuses the bytes is written off for that track',
        () async {
      final env = await newTestEnv();
      addTearDown(env.dispose);

      final track = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'vid1'),
      );
      // Listed, and then not served — the shape SoundCloud produces for a
      // label release, and the one that sends a track to the other source.
      env.audio.resolveFailures['vid1'] =
          SourceFailure.noAudioStream(title: 'x');

      env.downloads.enqueue(track);
      await env.waitFor(
        () => env.stateOf(track.id) == DownloadState.failed,
        describe: 'the track to fail',
      );

      final recorded = env.downloads.attemptsFor(track.id);
      expect(recorded.map((a) => a.provider), contains('youtube'));
      expect(
        recorded.firstWhere((a) => a.provider == 'youtube').permanent,
        isTrue,
      );
    });

    test('a refusal is not final while the other source is only resting',
        () async {
      final env = await newTestEnv(
        cooldownSteps: const [Duration(seconds: 30)],
      );
      addTearDown(env.dispose);

      final track = env.addTrack(
        source: const SourceRef(provider: 'soundcloud', id: 'sc1'),
      );
      env.fallback.resolveFailures['sc1'] =
          SourceFailure.noAudioStream(title: 'x');
      env.audio.searchFailure = const RateLimitFailure(service: 'YouTube');

      env.downloads.enqueue(track);
      await env.waitFor(
        () => env.downloads.attemptsFor(track.id).isNotEmpty,
        describe: 'SoundCloud to refuse the bytes',
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));

      expect(
        env.stateOf(track.id),
        DownloadState.queued,
        reason: 'YouTube was never asked, so there is no verdict yet',
      );
    });

    test('a video recorded through yt-dlp is fetched without it', () async {
      final env = await newTestEnv();
      addTearDown(env.dispose);

      final track = env.addTrack(
        source: const SourceRef(provider: 'ytdlp', id: 'vid1'),
      );
      env.offerStream('vid1');

      env.downloads.enqueue(track);
      await env.waitForIdle();

      expect(env.stateOf(track.id), DownloadState.completed);
      expect(env.audio.resolveCalls, ['vid1']);
      expect(env.audio.searchCalls, isEmpty);
    });

    test('a row nobody will retry does not promise a retry', () async {
      final env = await newTestEnv();
      addTearDown(env.dispose);

      final track = env.addTrack(
        source: const SourceRef(provider: 'youtube', id: 'vid1'),
      );
      // Retryable, and it never stops. The row the user is left looking at is
      // the one where every attempt has been used.
      env.audio.resolveFailures['vid1'] =
          SourceFailure.signInRequired(title: 'x');

      env.downloads.enqueue(track);
      await env.waitFor(
        () => env.stateOf(track.id) == DownloadState.failed,
        describe: 'the track to run out of attempts',
      );

      final hint = env.jobFor(track.id)!.failure!.hint!;
      expect(
        hint,
        isNot(contains('will be retried')),
        reason: 'nothing is going to retry it, so the row must not say so',
      );
      expect(hint, contains('stopped'));
    });
  });
}
