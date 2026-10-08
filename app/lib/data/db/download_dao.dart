import 'package:sqlite3/sqlite3.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../domain/download_job.dart';
import 'app_database.dart';

/// A queued row together with the provider its audio will come from.
typedef PendingDownload = ({DownloadJob job, String? provider});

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

  /// Queues many jobs as one transaction.
  ///
  /// One statement per row inside a single commit rather than one commit per
  /// row: importing a Spotify export queues four figures of tracks at once, and
  /// a thousand separate transactions means a thousand disk flushes.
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

  /// The jobs for [trackIds], keyed by track.
  ///
  /// One query per batch instead of one per track, which is what makes queuing
  /// a whole imported library a single pass rather than a thousand round trips
  /// through SQLite.
  Map<String, DownloadJob> byTracks(Iterable<String> trackIds) {
    final found = <String, DownloadJob>{};
    for (final chunk in _chunked(trackIds)) {
      final placeholders = List.filled(chunk.length, '?').join(',');
      for (final row in _raw.select(
        'SELECT * FROM downloads WHERE track_id IN ($placeholders)',
        chunk,
      )) {
        final job = _fromRow(row);
        found[job.trackId] = job;
      }
    }
    return found;
  }

  void removeAll(Iterable<String> jobIds) {
    final chunks = _chunked(jobIds);
    if (chunks.isEmpty) return;
    _db.transaction(() {
      for (final chunk in chunks) {
        final placeholders = List.filled(chunk.length, '?').join(',');
        _raw.execute('DELETE FROM downloads WHERE id IN ($placeholders)', chunk);
      }
    });
  }

  /// Splits [values] into batches SQLite will accept as bound parameters.
  ///
  /// The default limit is 999 per statement, which a queue this size passes
  /// comfortably.
  static List<List<String>> _chunked(Iterable<String> values, [int size = 500]) {
    final all = values.toList(growable: false);
    return [
      for (var start = 0; start < all.length; start += size)
        all.sublist(start, (start + size).clamp(0, all.length)),
    ];
  }

  /// Everything in the queue, ordered the way the downloads screen shows it:
  /// active first, then waiting, then failures, then finished.
  ///
  /// Within the waiting groups the order is the queue's own — priority, then
  /// arrival — because that is the order they will run in. Failures and
  /// finished rows are newest first instead: their queue position means
  /// nothing any more, and sorted by when they were queued a long import put
  /// the track that just finished somewhere in the middle of hundreds of
  /// older ones.
  ///
  /// [limit] caps how many rows are built. The screen only ever draws a
  /// window's worth, and a queue holding a whole imported Spotify library is
  /// four figures long — rebuilding all of it several times a second while
  /// three transfers report progress is pure waste. The ordering is what makes
  /// a limited read useful: what a limit drops is the tail of the queue, which
  /// is exactly the part nobody is looking at.
  List<DownloadJob> all({int? limit}) => [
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
            CASE WHEN state IN ('failed', 'completed', 'cancelled')
              THEN updated_at
            END DESC,
            priority DESC,
            created_at
          ${limit == null ? '' : 'LIMIT ?'}
          ''',
          [?limit],
        ))
          _fromRow(row),
      ];

  /// The next jobs the runner should start, highest priority first.
  ///
  /// Each row carries the provider its track will be fetched from, because the
  /// runner decides how many slots one provider may hold and cannot afford a
  /// separate lookup per candidate. Null for a track that has been deleted
  /// underneath the queue, which the runner drops when it starts it.
  ///
  /// [skipProviders] leaves out the providers that are already at their limit.
  /// Filtering afterwards would not do: a queue can hold five hundred
  /// SoundCloud rows ahead of the first YouTube one, and a runner that reads
  /// the head of the queue and discards it never reaches the work it is free to
  /// start. This is the difference between the two sources downloading side by
  /// side and one of them starving behind the other.
  List<PendingDownload> nextPending(
    int count, {
    Set<String> skipProviders = const {},
  }) {
    final skip = skipProviders.toList(growable: false);
    final placeholders = List.filled(skip.length, '?').join(',');
    final rows = _raw.select(
      '''
      SELECT d.*, t.source_provider AS provider
      FROM downloads d
      LEFT JOIN tracks t ON t.id = d.track_id
      WHERE d.state = 'queued'
      ${skip.isEmpty ? '' : '''
        AND (t.source_provider IS NULL
             OR t.source_provider NOT IN ($placeholders))'''}
      ORDER BY d.priority DESC, d.created_at
      LIMIT ?
      ''',
      [...skip, count],
    );
    return [
      for (final row in rows)
        (job: _fromRow(row), provider: row.stringOrNull('provider')),
    ];
  }

  /// Which providers have queued work waiting right now.
  ///
  /// What tells the runner whether holding a slot back for somebody else costs
  /// anything: with only one provider in the queue there is nobody to hold it
  /// for, and the reservation would be a slot spent on nothing.
  Set<String> pendingProviders() => {
        for (final row in _raw.select(
          '''
          SELECT DISTINCT t.source_provider AS provider
          FROM downloads d
          JOIN tracks t ON t.id = d.track_id
          WHERE d.state = 'queued' AND t.source_provider IS NOT NULL
          ''',
        ))
          row.string('provider'),
      };

  /// Puts every job in one of [from] back in the queue, in one statement.
  ///
  /// Resuming after a pause, or retrying every failure, used to be a loop that
  /// read, rewrote and announced one row at a time. On a queue holding a whole
  /// imported library that is thousands of transactions and thousands of UI
  /// rebuilds for what is one decision by the user.
  ///
  /// [clearFailure] also resets the attempt count and the stored error, which
  /// is what "try again" means as opposed to "carry on".
  int requeue(Iterable<DownloadState> from, {bool clearFailure = false}) {
    final states = from.map((state) => "'${state.name}'").join(',');
    if (states.isEmpty) return 0;
    _raw.execute(
      '''
      UPDATE downloads SET
        state = 'queued',
        bytes_done = 0,
        ${clearFailure ? '''
        attempts = 0,
        error_code = NULL,
        error_message = NULL,
        error_hint = NULL,''' : ''}
        updated_at = ?
      WHERE state IN ($states)
      ''',
      [sqlTime(DateTime.now().toUtc())],
    );
    return _raw.updatedRows;
  }

  /// Track ids of every job currently in one of [states].
  ///
  /// Asked before a bulk requeue, because the rows are about to stop saying
  /// what they said and something else needs to act on the same set — see
  /// [DownloadManager.retryAllFailed], which forgets what the sources said
  /// about exactly these tracks.
  List<String> trackIdsIn(Iterable<DownloadState> states) {
    final names = states.map((state) => "'${state.name}'").join(',');
    if (names.isEmpty) return const [];
    return [
      for (final row in _raw.select(
        'SELECT track_id FROM downloads WHERE state IN ($names)',
      ))
        row.string('track_id'),
    ];
  }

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
    final state = DownloadState.fromName(row.stringOrNull('state'));
    // A finished row has no failure, whatever an earlier attempt left behind.
    // Rows written before the manager started clearing it on success still
    // carry one, and drew as "Done" with an error and "Try again" under it.
    final code = state == DownloadState.completed
        ? null
        : row.stringOrNull('error_code');
    return DownloadJob(
      id: row.string('id'),
      trackId: row.string('track_id'),
      quality: AudioQuality.fromId(row.stringOrNull('quality')),
      state: state,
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
