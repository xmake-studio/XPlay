@Tags(['manual'])
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:xplay/sources/soundcloud_source.dart';
import 'package:xplay/sources/source_models.dart';
import 'package:xplay/sources/track_matcher.dart';
import 'package:xplay/sources/track_source.dart';
import 'package:xplay/sources/youtube_source.dart';
import 'package:xplay_core/xplay_core.dart';

/// Prints what the matcher actually saw for the tracks it gave up on.
///
/// Not an assertion — a way of reading a "nothing found" verdict against the
/// live catalogues, so the difference between "this song is not there" and
/// "the scoring rejected it" is visible rather than guessed at. It is how the
/// five-point gap that refused 97 tracks with an exact title match was found,
/// which no amount of reading [TrackMatcher.scoreCandidate] had turned up.
///
///   flutter test test/manual/match_diagnosis_test.dart --run-skipped
///
/// Reads the real library, whose location differs per machine and per
/// platform, so it is named rather than assumed:
///
///   flutter test ... --dart-define=library=C:\path\to\library.db
void main() {
  test('why the failures failed', () async {
    const path = String.fromEnvironment('library');
    if (path.isEmpty) {
      // ignore: avoid_print
      print('pass --dart-define=library=<path to library.db>');
      return;
    }

    final db = sqlite3.open(path, mode: OpenMode.readOnly);

    final failed = db.select('''
      SELECT t.artist, t.title, t.duration_ms, t.variant
      FROM downloads d JOIN tracks t ON t.id = d.track_id
      WHERE d.state = 'failed' AND d.error_code = 'not_found'
      LIMIT 8
    ''');

    final youtube = YoutubeSource();
    final soundcloud = SoundcloudSource();
    addTearDown(youtube.close);
    addTearDown(soundcloud.close);

    for (final row in failed) {
      final artist = row['artist'] as String;
      final title = row['title'] as String;
      final variant = TrackVariant.values.firstWhere(
        (value) => value.name == row['variant'],
        orElse: () => TrackVariant.original,
      );
      final duration = Duration(milliseconds: (row['duration_ms'] as int?) ?? 0);

      // ignore: avoid_print
      print('\n==== $artist - $title  '
          '(variant=${variant.name}, ${duration.inSeconds}s)');

      for (final source in <TrackSource>[youtube, soundcloud]) {
        final query = variant.isOriginal
            ? '$artist $title'
            : '$artist $title ${variant.searchTerm}';

        List<SourceTrack> results;
        try {
          results = await source.search(query, limit: 6);
        } on Object catch (error) {
          // ignore: avoid_print
          print('  ${source.key}: refused — $error');
          continue;
        }

        final scored = [
          for (final candidate in results)
            (
              candidate,
              TrackMatcher.scoreCandidate(
                candidate,
                title: title,
                artist: artist,
                duration: duration,
                wantedVariant: variant,
              ),
            ),
        ]..sort((a, b) => b.$2.compareTo(a.$2));

        // ignore: avoid_print
        print('  ${source.key}: ${results.length} results');
        for (final (candidate, score) in scored.take(3)) {
          // ignore: avoid_print
          print('   ${score.toString().padLeft(4)}  "${candidate.title}" '
              'by ${candidate.artist} '
              '(${candidate.duration.inSeconds}s, ${candidate.variant.name})');
        }
      }
    }

    db.close();
  }, timeout: const Timeout(Duration(minutes: 5)));
}
