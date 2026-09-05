import 'package:sqlite3/sqlite3.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../domain/match_report.dart';
import 'app_database.dart';

/// All reads and writes of `track_audit`: what each downloaded recording
/// turned out to be, and whether it was the right one.
///
/// Deliberately hands back ids rather than tracks. Turning rows into [Track]s
/// is a hundred lines of [TrackDao] with a second query for the tags, and a
/// second copy of it here would be a second copy to keep correct — so the
/// repository asks this for the order and [TrackDao] for the tracks.
class AuditDao {
  AuditDao(this._db);

  final AppDatabase _db;

  Database get _raw => _db.raw;

  /// Which audio ref an audit row has to name to still be about this track.
  ///
  /// A verdict is about a *recording*, not about a track: once the track has
  /// been re-matched, the row on file describes something that is no longer
  /// playing, and reading it as current would show the user a complaint about
  /// a file they have already replaced.
  static const String _currentRef =
      'a.source_provider = t.source_provider AND a.source_id = t.source_id';

  // ---------------------------------------------------------------- writing

  void save(MatchReport report) => _raw.execute(
        '''
        INSERT INTO track_audit (
          track_id, source_provider, source_id,
          upload_title, upload_artist, upload_uploader, upload_duration_ms,
          score, issues, accepted, checked_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT (track_id) DO UPDATE SET
          source_provider    = excluded.source_provider,
          source_id          = excluded.source_id,
          upload_title       = excluded.upload_title,
          upload_artist      = excluded.upload_artist,
          upload_uploader    = excluded.upload_uploader,
          upload_duration_ms = excluded.upload_duration_ms,
          score              = excluded.score,
          issues             = excluded.issues,
          accepted           = excluded.accepted,
          checked_at         = excluded.checked_at
        ''',
        [
          report.trackId,
          report.source.provider,
          report.source.id,
          report.uploadTitle,
          report.uploadArtist,
          report.uploadUploader,
          report.uploadDuration?.inMilliseconds,
          report.score,
          report.issues.map((issue) => issue.name).join(','),
          report.accepted ? 1 : 0,
          sqlTime(report.checkedAt),
        ],
      );

  void saveAll(Iterable<MatchReport> reports) => _db.transaction(() {
        for (final report in reports) {
          save(report);
        }
      });

  /// Records that the user has looked at this row and it is fine.
  void accept(String trackId) => _raw.execute(
        'UPDATE track_audit SET accepted = 1 WHERE track_id = ?',
        [trackId],
      );

  void acceptAll(Iterable<String> trackIds) => _db.transaction(() {
        for (final id in trackIds) {
          accept(id);
        }
      });

  /// Forgets the verdict for [trackId].
  ///
  /// Called when a track is re-matched or hand-picked. The row would expire on
  /// its own — its ref stops agreeing with the track's — but leaving it there
  /// means the review list has to filter it out on every read, and a user who
  /// re-matched a track expects it gone from the list, not filtered.
  void clear(String trackId) =>
      _raw.execute('DELETE FROM track_audit WHERE track_id = ?', [trackId]);

  void clearAll() => _raw.execute('DELETE FROM track_audit');

  // ---------------------------------------------------------------- reading

  MatchReport? byTrack(String trackId) {
    final rows = _raw.select(
      'SELECT a.* FROM track_audit AS a JOIN tracks AS t ON t.id = a.track_id '
      'WHERE a.track_id = ? AND $_currentRef',
      [trackId],
    );
    return rows.isEmpty ? null : _fromRow(rows.first);
  }

  /// Every open finding, worst first.
  ///
  /// Ordered in SQL by the position of the leading issue in [MatchIssue],
  /// which cannot be expressed in SQLite without repeating the enum here — so
  /// it is not attempted. The rows come back by score, which is a decent
  /// second-order sort, and [MatchAudit] puts them in issue order once they
  /// are objects and the enum is in reach.
  List<MatchReport> open() => [
        for (final row in _raw.select(
          '''
          SELECT a.* FROM track_audit AS a
          JOIN tracks AS t ON t.id = a.track_id
          WHERE a.issues != '' AND a.accepted = 0
            AND t.deleted = 0 AND $_currentRef
          ORDER BY a.score ASC
          ''',
        ))
          _fromRow(row),
      ];

  /// How many findings are waiting to be looked at.
  int openCount() =>
      _raw.select(
        '''
        SELECT COUNT(*) AS n FROM track_audit AS a
        JOIN tracks AS t ON t.id = a.track_id
        WHERE a.issues != '' AND a.accepted = 0
          AND t.deleted = 0 AND $_currentRef
        ''',
      ).first.integer('n');

  /// Ids of tracks whose current recording has not been checked yet.
  ///
  /// The scope is "recordings XPlay chose", which is what the whole audit is
  /// about. A track has one of those when some source other than the one it
  /// plays from has a claim on it — a Spotify id, or the `lookup` placeholder
  /// a compilation's track list is imported under. A song added straight from
  /// a YouTube search has no such claim: the user picked that upload
  /// themselves and it is not the matcher's to second-guess.
  ///
  /// Clips are excluded. They share one long recording by design, which is the
  /// opposite of a mistake, and every rule here would fire on them at once.
  List<String> needingCheck({int? limit}) => [
        for (final row in _raw.select(
          '''
          SELECT t.id FROM tracks AS t
          WHERE t.deleted = 0
            AND t.audio_path IS NOT NULL
            AND t.audio_clip_start_ms IS NULL
            AND t.source_provider IS NOT NULL
            AND t.source_provider <> 'local'
            AND EXISTS (
              SELECT 1 FROM track_sources AS s
              WHERE s.track_id = t.id AND s.provider <> t.source_provider
            )
            AND NOT EXISTS (
              SELECT 1 FROM track_audit AS a
              WHERE a.track_id = t.id AND $_currentRef
            )
          ORDER BY t.added_at DESC
          ${limit == null ? '' : 'LIMIT $limit'}
          ''',
        ))
          row.string('id'),
      ];

  /// How many tracks a full scan would have to look at.
  int checkableCount() =>
      _raw.select(
        '''
        SELECT COUNT(*) AS n FROM tracks AS t
        WHERE t.deleted = 0
          AND t.audio_path IS NOT NULL
          AND t.audio_clip_start_ms IS NULL
          AND t.source_provider IS NOT NULL
          AND t.source_provider <> 'local'
          AND EXISTS (
            SELECT 1 FROM track_sources AS s
            WHERE s.track_id = t.id AND s.provider <> t.source_provider
          )
        ''',
      ).first.integer('n');

  /// Tracks that were matched to a recording another track already has.
  ///
  /// Two songs cannot both be one upload, so one of the pair is wrong. Answered
  /// in SQL over the whole library at once rather than per track, because it is
  /// a fact about the *set* and asking it a thousand times would be a thousand
  /// scans of the same table.
  ///
  /// Clips are excluded on both sides: chapters of one long video sharing that
  /// video is the arrangement working, not failing.
  Set<String> sharingAnUpload() => {
        for (final row in _raw.select(
          '''
          WITH candidates AS (
            SELECT id, source_provider AS provider, source_id AS sid
            FROM tracks
            WHERE deleted = 0
              AND audio_clip_start_ms IS NULL
              AND source_provider IS NOT NULL
              AND source_provider <> 'local'
          )
          SELECT c.id FROM candidates AS c
          JOIN (
            SELECT provider, sid FROM candidates
            GROUP BY provider, sid HAVING COUNT(*) > 1
          ) AS shared
            ON shared.provider = c.provider AND shared.sid = c.sid
          ''',
        ))
          row.string('id'),
      };

  static MatchReport _fromRow(Row row) {
    final rawIssues = row.string('issues');
    return MatchReport(
      trackId: row.string('track_id'),
      source: SourceRef(
        provider: row.string('source_provider'),
        id: row.string('source_id'),
      ),
      uploadTitle: row.stringOrNull('upload_title'),
      uploadArtist: row.stringOrNull('upload_artist'),
      uploadUploader: row.stringOrNull('upload_uploader'),
      uploadDuration: switch (row.integerOrNull('upload_duration_ms')) {
        final ms? => Duration(milliseconds: ms),
        null => null,
      },
      score: row.integer('score'),
      issues: [
        for (final name in rawIssues.split(',')) ?MatchIssue.fromName(name),
      ],
      accepted: row.boolean('accepted'),
      checkedAt: row.dateTime('checked_at'),
    );
  }
}
