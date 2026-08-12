import 'package:sqlite3/sqlite3.dart';
import 'package:xplay_core/xplay_core.dart';

import 'app_database.dart';

/// Persistence for lyrics.
///
/// Synced lyrics are stored as raw LRC text rather than exploded into rows:
/// it is what the provider returns, it round-trips exactly, and parsing a
/// few hundred lines is far cheaper than a join per track.
class LyricsDao {
  LyricsDao(this._db);

  final AppDatabase _db;

  Database get _raw => _db.raw;

  void upsert(
    Lyrics lyrics, {
    String? rawLrc,
    Duration offset = Duration.zero,
  }) {
    _raw.execute(
      '''
      INSERT INTO lyrics (track_id, source, plain_text, synced_lrc, offset_ms,
                          fetched_at)
      VALUES (?, ?, ?, ?, ?, ?)
      ON CONFLICT (track_id) DO UPDATE SET
        source = excluded.source,
        plain_text = excluded.plain_text,
        synced_lrc = excluded.synced_lrc,
        offset_ms = excluded.offset_ms,
        fetched_at = excluded.fetched_at
      ''',
      [
        lyrics.trackId,
        lyrics.source,
        lyrics.plainText,
        rawLrc ?? _toLrc(lyrics),
        offset.inMilliseconds,
        sqlTime(lyrics.fetchedAt),
      ],
    );
  }

  /// Records that a lookup found nothing, so the app does not re-query the
  /// network every time the track is played.
  void markNotFound(String trackId) {
    _raw.execute(
      '''
      INSERT INTO lyrics (track_id, source, plain_text, synced_lrc, offset_ms,
                          fetched_at)
      VALUES (?, 'none', NULL, NULL, 0, ?)
      ON CONFLICT (track_id) DO UPDATE SET
        source = 'none', fetched_at = excluded.fetched_at
      ''',
      [trackId, sqlTime(DateTime.now().toUtc())],
    );
  }

  /// Returns stored lyrics, or null when nothing has been looked up yet.
  ///
  /// A previous "not found" result comes back as an empty [Lyrics] rather than
  /// null, which is how the caller tells "never checked" from "checked, none".
  Lyrics? byTrack(String trackId) {
    final rows =
        _raw.select('SELECT * FROM lyrics WHERE track_id = ?', [trackId]);
    if (rows.isEmpty) return null;

    final row = rows.first;
    final source = row.string('source');
    final fetchedAt = row.dateTime('fetched_at');

    if (source == 'none') {
      return Lyrics(trackId: trackId, source: source, fetchedAt: fetchedAt);
    }

    final lrc = row.stringOrNull('synced_lrc');
    final offset = Duration(milliseconds: row.integer('offset_ms'));

    if (lrc == null || lrc.isEmpty) {
      return Lyrics(
        trackId: trackId,
        source: source,
        fetchedAt: fetchedAt,
        plainText: row.stringOrNull('plain_text'),
      );
    }

    final parsed = Lyrics.parseLrc(
      lrc,
      trackId: trackId,
      source: source,
      fetchedAt: fetchedAt,
      plainFallback: row.stringOrNull('plain_text'),
    );
    return offset == Duration.zero ? parsed : parsed.shifted(offset);
  }

  /// Whether a lookup has already been attempted, successful or not.
  bool hasBeenChecked(String trackId) => _raw
      .select('SELECT 1 FROM lyrics WHERE track_id = ? LIMIT 1', [trackId])
      .isNotEmpty;

  /// Stores the user's manual timing nudge for a track.
  void setOffset(String trackId, Duration offset) {
    _raw.execute(
      'UPDATE lyrics SET offset_ms = ? WHERE track_id = ?',
      [offset.inMilliseconds, trackId],
    );
  }

  void remove(String trackId) =>
      _raw.execute('DELETE FROM lyrics WHERE track_id = ?', [trackId]);

  /// Clears every cached "not found" so a bulk re-search can run.
  int clearNotFound() {
    _raw.execute("DELETE FROM lyrics WHERE source = 'none'");
    return _raw.updatedRows;
  }

  /// Serialises timed lines back to LRC, for lyrics that were built in memory
  /// rather than downloaded as a file.
  static String? _toLrc(Lyrics lyrics) {
    if (lyrics.lines.isEmpty) return null;
    final buffer = StringBuffer();
    for (final line in lyrics.lines) {
      final minutes =
          line.at.inMinutes.toString().padLeft(2, '0');
      final seconds =
          line.at.inSeconds.remainder(60).toString().padLeft(2, '0');
      final hundredths =
          (line.at.inMilliseconds.remainder(1000) ~/ 10).toString().padLeft(2, '0');
      buffer.writeln('[$minutes:$seconds.$hundredths]${line.text}');
    }
    return buffer.toString();
  }
}
