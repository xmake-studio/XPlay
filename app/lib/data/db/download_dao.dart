import 'package:sqlite3/sqlite3.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../domain/download_job.dart';
import 'app_database.dart';

/// Persistence for the download queue.
class DownloadDao {
  DownloadDao(this._db);

  final AppDatabase _db;

  Database get _raw => _db.raw;

  /// Queues [job], or leaves an existing job for the same track untouched.
  ///
  /// Re-queuing a track that is already downloading is a no-op rather than an
  /// error: the user pressing "download" twice should not produce two files.
  void enqueue(DownloadJob job) {
    _raw.execute(
      '''
      INSERT INTO downloads (
        id, track_id, quality, state, priority,
        bytes_total, bytes_done, attempts,
        error_code, error_message, error_hint,
        created_at, updated_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT (track_id) DO NOTHING
      ''',
      [
        job.id,
        job.trackId,
        job.quality.id,
        job.state.name,
        job.priority,
        job.bytesTotal,
        job.bytesDone,
        job.attempts,
        job.failure?.code,
        job.failure?.message,
        job.failure?.hint,
        sqlTime(job.createdAt),
        sqlTime(job.updatedAt),
      ],
    );
  }

  void enqueueAll(Iterable<DownloadJob> jobs) =>
      _db.transaction(() => jobs.forEach(enqueue));

  void update(DownloadJob job) {
    _raw.execute(
      '''
      UPDATE downloads SET
        state = ?, priority = ?, bytes_total = ?, bytes_done = ?, attempts = ?,
        error_code = ?, error_message = ?, error_hint = ?, updated_at = ?
      WHERE id = ?
      ''',
      [
        job.state.name,
        job.priority,
        job.bytesTotal,
        job.bytesDone,
        job.attempts,
        job.failure?.code,
        job.failure?.message,
        job.failure?.hint,
        sqlTime(job.updatedAt),
        job.id,
      ],
    );
  }

  /// Cheap progress write used on every chunk. Avoids rewriting the whole row.
  void updateProgress(String jobId, int bytesDone, int bytesTotal) {
    _raw.execute(
      'UPDATE downloads SET bytes_done = ?, bytes_total = ? WHERE id = ?',
      [bytesDone, bytesTotal, jobId],
    );
  }

  void remove(String jobId) =>
      _raw.execute('DELETE FROM downloads WHERE id = ?', [jobId]);

  void removeCompleted() => _raw.execute(
        "DELETE FROM downloads WHERE state IN ('completed', 'cancelled')",
      );

  DownloadJob? byId(String jobId) {
    final rows = _raw.select('SELECT * FROM downloads WHERE id = ?', [jobId]);
    return rows.isEmpty ? null : _fromRow(rows.first);
  }

  DownloadJob? byTrack(String trackId) {
    final rows =
        _raw.select('SELECT * FROM downloads WHERE track_id = ?', [trackId]);
    return rows.isEmpty ? null : _fromRow(rows.first);
  }

  /// Everything in the queue, ordered the way the downloads screen shows it:
  /// active first, then waiting, then failures, then finished.
  List<DownloadJob> all() => [
        for (final row in _raw.select(
          '''
          SELECT * FROM downloads
          ORDER BY CASE state
              WHEN 'downloading' THEN 0
              WHEN 'resolving'   THEN 0
              WHEN 'finishing'   THEN 0
              WHEN 'queued'      THEN 1
              WHEN 'paused'      THEN 2
              WHEN 'failed'      THEN 3
              ELSE 4
            END,
            priority DESC,
            created_at
          ''',
        ))
          _fromRow(row),
      ];

  /// The next jobs the runner should start, highest priority first.
  List<DownloadJob> nextPending(int count) => [
        for (final row in _raw.select(
          '''
          SELECT * FROM downloads
          WHERE state = 'queued'
          ORDER BY priority DESC, created_at
          LIMIT ?
          ''',
          [count],
        ))
          _fromRow(row),
      ];

  /// Resets jobs that were mid-flight when the app was killed.
  ///
  /// Called once at startup: without this, a job stuck in `downloading` would
  /// never be picked up again. `paused` is included because the pause itself
  /// lives only in memory — a job left paused when the app closed would
  /// otherwise sit in the queue with no way to start it.
  int recoverInterrupted() {
    _raw.execute(
      '''
      UPDATE downloads
      SET state = 'queued', bytes_done = 0, updated_at = ?
      WHERE state IN ('resolving', 'downloading', 'finishing', 'paused')
      ''',
      [sqlTime(DateTime.now().toUtc())],
    );
    return _raw.updatedRows;
  }

  DownloadQueueSummary summary() {
    final rows = _raw.select(
      '''
      SELECT
        SUM(state = 'queued' OR state = 'paused')                     AS pending,
        SUM(state IN ('resolving', 'downloading', 'finishing'))       AS active,
        SUM(state = 'failed')                                         AS failed,
        SUM(state = 'completed')                                      AS completed,
        COALESCE(SUM(CASE WHEN state NOT IN ('completed','cancelled')
                          THEN bytes_total ELSE 0 END), 0)            AS total,
        COALESCE(SUM(CASE WHEN state NOT IN ('completed','cancelled')
                          THEN bytes_done ELSE 0 END), 0)             AS done
      FROM downloads
      ''',
    );
    if (rows.isEmpty) return DownloadQueueSummary.empty;
    final row = rows.first;
    return DownloadQueueSummary(
      pending: row.integer('pending'),
      active: row.integer('active'),
      failed: row.integer('failed'),
      completed: row.integer('completed'),
      bytesTotal: row.integer('total'),
      bytesDone: row.integer('done'),
    );
  }

  static DownloadJob _fromRow(Row row) {
    final code = row.stringOrNull('error_code');
    return DownloadJob(
      id: row.string('id'),
      trackId: row.string('track_id'),
      quality: AudioQuality.fromId(row.stringOrNull('quality')),
      state: DownloadState.fromName(row.stringOrNull('state')),
      priority: row.integer('priority'),
      bytesTotal: row.integer('bytes_total'),
      bytesDone: row.integer('bytes_done'),
      attempts: row.integer('attempts'),
      failure: code == null
          ? null
          : StoredFailure(
              code: code,
              message: row.stringOrNull('error_message') ?? 'Download failed.',
              hint: row.stringOrNull('error_hint'),
            ),
      createdAt: row.dateTime('created_at'),
      updatedAt: row.dateTime('updated_at'),
    );
  }
}
