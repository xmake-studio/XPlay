@Tags(['manual'])
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:xplay/downloads/rate_governor.dart';
import 'package:xplay/sources/soundcloud_source.dart';
import 'package:xplay/sources/source_health.dart';
import 'package:xplay/sources/source_models.dart';
import 'package:xplay/sources/track_matcher.dart';
import 'package:xplay/sources/track_source.dart';
import 'package:xplay/sources/youtube_source.dart';
import 'package:xplay_core/xplay_core.dart';

/// Replays the real download queue's failures through the real matcher.
///
/// `match_diagnosis_test.dart` prints one source's results for a handful of
/// tracks. This runs the whole failed queue through [TrackMatcher.findAudioFor]
/// the way the download runner does, and reports the verdict per track. Two
/// tests, answering two different questions:
///
///  * **per track** — what could each track have got, asked on its own with
///    both catalogues open? The ceiling, and the baseline to judge the rest by.
///  * **as a queue** — what does the queue actually get, with one shared
///    [SourceHealth] between the tracks, so a refusal collected by track 3
///    decides what tracks 4 to 52 are allowed to ask? That sharing is the
///    whole bug: a source resting is not a source that has no answer, and a
///    verdict of `not_found` on a catalogue nobody opened is terminal.
///
///   flutter test test/manual/queue_replay_test.dart --run-skipped \
///     --dart-define=library=C:\path\to\library.db
///
/// Optional: `--dart-define=limit=10` to cut the run short, and
/// `--dart-define=out=report.tsv` to write the per-track table for comparison.
void main() {
  const path = String.fromEnvironment('library');
  const limit = int.fromEnvironment('limit', defaultValue: 1000);
  const out = String.fromEnvironment('out');

  test('per track: what each one could have got', () async {
    final tracks = _load(path, limit);
    if (tracks == null) return;

    final youtube = YoutubeSource();
    final soundcloud = SoundcloudSource();
    addTearDown(youtube.close);
    addTearDown(soundcloud.close);

    final rows = <String>[];
    final tally = <String, int>{};

    for (final track in tracks) {
      // A health object per track, so one track's refusal cannot decide the
      // next track's verdict. This measures what was available, not what the
      // queue managed to ask for.
      final verdict = await _verdict(
        TrackMatcher.across([youtube, soundcloud], health: SourceHealth()),
        track,
      );
      final yt = await _bestOf(youtube, track);
      final sc = await _bestOf(soundcloud, track);

      tally.update(verdict.tag, (n) => n + 1, ifAbsent: () => 1);
      _print('\n==== ${track.searchKey}  (${track.duration.inSeconds}s)');
      _print('  verdict:    $verdict');
      _print('  youtube:    ${yt.$2.toString().padLeft(4)}  ${yt.$1}');
      _print('  soundcloud: ${sc.$2.toString().padLeft(4)}  ${sc.$1}');

      rows.add([
        track.artist,
        track.title,
        track.duration.inSeconds,
        verdict,
        yt.$2,
        yt.$1,
        sc.$2,
        sc.$1,
      ].join('\t'));
    }

    _summarise(tracks.length, tally);
    if (out.isNotEmpty) {
      File(out).writeAsStringSync(
        'artist\ttitle\tseconds\tverdict\tyt\tyt_title\tsc\tsc_title\n'
        '${rows.join('\n')}\n',
      );
      _print('wrote $out');
    }
  }, timeout: const Timeout(Duration(minutes: 30)));

  test('as a queue: one shared health, the way the runner does it', () async {
    final tracks = _load(path, limit);
    if (tracks == null) return;

    final youtube = YoutubeSource();
    final soundcloud = SoundcloudSource();
    addTearDown(youtube.close);
    addTearDown(soundcloud.close);

    // One health and one governor for the whole run, exactly as
    // [DownloadManager] holds them. This is the arrangement that turned 52
    // tracks into 52 "Nothing found" rows in thirty-five seconds.
    final health = SourceHealth();
    final governor = RateGovernor();
    final matcher = TrackMatcher.across(
      [youtube, soundcloud],
      health: health,
      pace: (provider) => governor.acquire(provider, DownloadLane.bulk),
    );

    final tally = <String, int>{};
    final buried = <String>[];
    final stopwatch = Stopwatch()..start();

    for (final track in tracks) {
      final verdict = await _verdict(matcher, track);
      tally.update(verdict.tag, (n) => n + 1, ifAbsent: () => 1);

      final resting = health.resting;
      _print('${verdict.tag.padRight(9)} ${track.searchKey}'
          '${resting.isEmpty ? '' : '   [resting: ${resting.join(', ')}]'}');

      // The verdict that costs a track its place in the queue. Every one of
      // these is a row the user has to deal with by hand, so a run that
      // produces them while a source was resting is producing them wrongly.
      if (verdict case _Refused(retryable: false)) buried.add(track.searchKey);
    }

    _print('\nin ${stopwatch.elapsed.inSeconds}s');
    _summarise(tracks.length, tally);
    _print('\nsources still resting at the end: ${health.resting}');
    _print('permanently failed (the wrong-matches list): ${buried.length}');
    for (final key in buried) {
      _print('  $key');
    }

    // The regression this file exists for. A track may legitimately end up as
    // `not_found` — plenty here genuinely are not on either source — but not
    // while the source that would have answered is sitting out a rest.
    if (health.resting.isNotEmpty) {
      expect(
        buried,
        isEmpty,
        reason: 'a source was resting, so nothing should have been written '
            'off as "not found" during this run',
      );
    }
  }, timeout: const Timeout(Duration(minutes: 30)));

  test('with YouTube resting, the way it actually went', () async {
    final tracks = _load(path, limit);
    if (tracks == null) return;

    final youtube = YoutubeSource();
    final soundcloud = SoundcloudSource();
    addTearDown(youtube.close);
    addTearDown(soundcloud.close);

    // The state the queue was in at 22:16:02 on the day this was reported:
    // one strike against YouTube, thirty seconds of rest, and fifty-two
    // tracks pumped through in the thirty-five seconds that followed. The
    // rest is real, so YouTube is genuinely not asked — reproducing the
    // condition rather than simulating it.
    final health = SourceHealth()
      ..noteRefusal('youtube', const RateLimitFailure(service: 'YouTube'));
    expect(health.isAvailable('youtube'), isFalse);

    final matcher = TrackMatcher.across(
      [youtube, soundcloud],
      health: health,
      // Deliberately unpaced: the point is to get through the whole queue
      // inside the thirty-second rest, which is exactly what happened.
    );

    final tally = <String, int>{};
    final buried = <String>[];

    for (final track in tracks) {
      if (!health.isAvailable('youtube')) {
        final verdict = await _verdict(matcher, track);
        tally.update(verdict.tag, (n) => n + 1, ifAbsent: () => 1);
        if (verdict case _Refused(retryable: false)) buried.add(track.searchKey);
      }
    }

    _summarise(tally.values.fold(0, (a, b) => a + b), tally);
    _print('permanently failed while YouTube rested: ${buried.length}');
    for (final key in buried) {
      _print('  $key');
    }

    // Every track judged during the rest was judged without YouTube. Not one
    // of them may be written off: "not found" is terminal, and the catalogue
    // that holds most of this library was closed the whole time.
    expect(
      buried,
      isEmpty,
      reason: 'these rows would land in the wrong-matches list under a '
          'verdict no search supports',
    );
    // Nothing is claimed about how many SoundCloud carries on its own. For
    // this particular queue the answer is none — these are the tracks that had
    // already failed once, so the easy ones are long gone — and asserting a
    // number here would be pinning a fact about one library rather than about
    // the behaviour under test.
    expect(
      tally.keys,
      everyElement(isNot('buried')),
      reason: 'every verdict reached without YouTube must be one the queue '
          'will revisit',
    );
  }, timeout: const Timeout(Duration(minutes: 30)));
}

/// The failed queue, as tracks, or null when no library was named.
List<Track>? _load(String path, int limit) {
  if (path.isEmpty) {
    _print('pass --dart-define=library=<path to library.db>');
    return null;
  }
  final db = sqlite3.open(path, mode: OpenMode.readOnly);
  final rows = db.select('''
    SELECT t.id, t.artist, t.title, t.album, t.duration_ms, t.variant
    FROM downloads d JOIN tracks t ON t.id = d.track_id
    WHERE d.state = 'failed'
    ORDER BY d.updated_at
    LIMIT $limit
  ''');
  final tracks = [
    for (final row in rows)
      Track(
        id: row['id'] as String,
        title: row['title'] as String,
        artist: row['artist'] as String,
        album: row['album'] as String?,
        duration: Duration(milliseconds: (row['duration_ms'] as int?) ?? 0),
        variant: TrackVariant.values.firstWhere(
          (value) => value.name == row['variant'],
          orElse: () => TrackVariant.original,
        ),
        addedAt: DateTime.now(),
        updatedAt: DateTime.now(),
      ),
  ];
  db.close();
  return tracks;
}

void _summarise(int total, Map<String, int> tally) {
  _print('\n================ $total tracks');
  for (final entry in tally.entries) {
    _print('  ${entry.key.padRight(10)} ${entry.value}');
  }
}

/// What [matcher] says about [track], as a value rather than a throw.
Future<_Verdict> _verdict(TrackMatcher matcher, Track track) async {
  try {
    return _Accepted(await matcher.findAudioFor(track));
  } on XPlayFailure catch (failure) {
    return _Refused(
      code: failure.code,
      message: failure.message,
      retryable: failure.isRetryable,
    );
  }
}

/// The best-scoring thing one source offers for [track], asked directly.
Future<(String, int)> _bestOf(TrackSource source, Track track) async {
  final query = track.variant.isOriginal
      ? '${track.artist} ${track.title}'
      : '${track.artist} ${track.title} ${track.variant.searchTerm}';
  try {
    final results = await source.search(query, limit: 8);
    if (results.isEmpty) return ('(no results)', 0);
    var bestScore = -999;
    var bestTitle = '(nothing)';
    for (final candidate in results) {
      final score = TrackMatcher.scoreCandidate(
        candidate,
        title: track.title,
        artist: track.artist,
        duration: track.duration,
        wantedVariant: track.variant,
      );
      if (score > bestScore) {
        bestScore = score;
        bestTitle = '"${candidate.title}" by ${candidate.artist} '
            '(${candidate.duration.inSeconds}s, ${candidate.variant.name})';
      }
    }
    return (bestTitle, bestScore);
  } on XPlayFailure catch (failure) {
    return ('REFUSED ${failure.code}', 0);
  }
}

// ignore: avoid_print
void _print(String line) => print(line);

sealed class _Verdict {
  const _Verdict();

  /// One word for the summary table.
  String get tag;
}

final class _Accepted extends _Verdict {
  const _Accepted(this.match);
  final SourceTrack match;

  @override
  String get tag => 'matched';

  @override
  String toString() =>
      'ACCEPTED "${match.title}" by ${match.artist} (${match.ref.provider})';
}

final class _Refused extends _Verdict {
  const _Refused({
    required this.code,
    required this.message,
    required this.retryable,
  });

  final String code;
  final String message;

  /// Whether the queue will come back to this track on its own. The line
  /// between "wait" and "give up", and the only part of a refusal the user
  /// ever feels.
  final bool retryable;

  @override
  String get tag => retryable ? 'waiting' : 'buried';

  @override
  String toString() => 'REFUSED [$code] $message';
}
