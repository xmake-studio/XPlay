import 'package:sqlite3/sqlite3.dart';

import '../../domain/source_attempt.dart';
import 'app_database.dart';

/// All reads and writes of `source_attempts`: what each source has already
/// said about each track.
///
/// See [SourceAttempt] for why the answers are worth keeping at all.
class SourceAttemptDao {
  SourceAttemptDao(this._db);

  final AppDatabase _db;

  Database get _raw => _db.raw;

  /// How long a refusal stands before the source is worth asking again.
  ///
  /// Only for the answers that were about the moment rather than the
  /// catalogue — a bot check, a rate limit, a timeout. Long enough that a bad
  /// afternoon is not re-fought every time the user opens the app, short
  /// enough that a block which has since lifted does not keep a song out of
  /// the library for a week. A permanent verdict ignores this entirely and
  /// stands until the user asks for a retry.
  static const Duration refusalTtl = Duration(hours: 12);

  // ---------------------------------------------------------------- writing

  void record(SourceAttempt attempt) => _raw.execute(
        '''
        INSERT INTO source_attempts (
          track_id, provider, label, code, message, permanent, at
        ) VALUES (?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT (track_id, provider) DO UPDATE SET
          label     = excluded.label,
          code      = excluded.code,
          message   = excluded.message,
          permanent = excluded.permanent,
          at        = excluded.at
        ''',
        [
          attempt.trackId,
          attempt.provider,
          attempt.label,
          attempt.code,
          attempt.message,
          attempt.permanent ? 1 : 0,
          sqlTime(attempt.at),
        ],
      );

  /// Records several at once.
  ///
  /// The matcher fails against every source it asked in one go, so this is the
  /// ordinary shape rather than the bulk-loading special case.
  void recordAll(Iterable<SourceAttempt> attempts) {
    final list = attempts.toList(growable: false);
    if (list.isEmpty) return;
    _db.transaction(() {
      for (final attempt in list) {
        record(attempt);
      }
    });
  }

  /// Forgets everything known about [trackId].
  ///
  /// What "Try again" means. The user is overruling every verdict on the
  /// track, which is exactly the right to reserve for them: the queue writes
  /// these off precisely so it will not spend an import re-asking, and a
  /// person who thinks it got one wrong needs a way to say so that actually
  /// reaches the matcher.
  void clear(String trackId) => _raw.execute(
        'DELETE FROM source_attempts WHERE track_id = ?',
        [trackId],
      );

  void clearAll(Iterable<String> trackIds) {
    final list = trackIds.toList(growable: false);
    if (list.isEmpty) return;
    _db.transaction(() {
      for (final id in list) {
        clear(id);
      }
    });
  }

  /// Forgets one source's verdict on [trackId], leaving the others standing.
  ///
  /// Used when the user hand-picks a recording from that source: they have
  /// just demonstrated it has the song, whatever the search concluded.
  void clearProvider(String trackId, String provider) => _raw.execute(
        'DELETE FROM source_attempts WHERE track_id = ? AND provider = ?',
        [trackId, provider],
      );

  // ---------------------------------------------------------------- reading

  /// Everything on file about [trackId], oldest answer first.
  List<SourceAttempt> forTrack(String trackId) => [
        for (final row in _raw.select(
          'SELECT * FROM source_attempts WHERE track_id = ? ORDER BY at',
          [trackId],
        ))
          _fromRow(row),
      ];

  /// The same, for a screenful of jobs at once.
  ///
  /// The downloads screen draws up to a hundred and fifty rows and rebuilds
  /// them several times a second while a transfer runs. One query for the
  /// visible set is the difference between that and a hundred and fifty.
  Map<String, List<SourceAttempt>> forTracks(Iterable<String> trackIds) {
    final ids = trackIds.toSet().toList(growable: false);
    if (ids.isEmpty) return const {};

    final byTrack = <String, List<SourceAttempt>>{};
    final placeholders = List.filled(ids.length, '?').join(',');
    for (final row in _raw.select(
      'SELECT * FROM source_attempts WHERE track_id IN ($placeholders) '
      'ORDER BY at',
      ids,
    )) {
      final attempt = _fromRow(row);
      (byTrack[attempt.trackId] ??= <SourceAttempt>[]).add(attempt);
    }
    return byTrack;
  }

  /// Providers not worth asking about [trackId] right now.
  ///
  /// A permanent verdict never expires here — only [clear] lifts it. A refusal
  /// expires after [refusalTtl], because it was never about this song.
  Set<String> providersToSkip(String trackId, {DateTime? now}) {
    final cutoff = (now ?? DateTime.now().toUtc()).subtract(refusalTtl);
    return {
      for (final row in _raw.select(
        'SELECT provider FROM source_attempts '
        'WHERE track_id = ? AND (permanent = 1 OR at > ?)',
        [trackId, sqlTime(cutoff)],
      ))
        row.string('provider'),
    };
  }

  /// How many tracks have been written off by at least one source.
  ///
  /// Diagnostics only: it is the one number that says whether the memo is
  /// doing anything, and it costs a count.
  int trackCount() => _raw
      .select('SELECT COUNT(DISTINCT track_id) AS n FROM source_attempts')
      .first
      .integer('n');

  static SourceAttempt _fromRow(Row row) => SourceAttempt(
        trackId: row.string('track_id'),
        provider: row.string('provider'),
        label: row.string('label'),
        code: row.string('code'),
        message: row.string('message'),
        permanent: row.boolean('permanent'),
        at: row.dateTime('at'),
      );
}
