import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/ids.dart';
import 'app_database.dart';

/// Tag kinds stored in `track_tags`.
///
/// Artists live here as well as in the `artist` column: the column drives
/// display, the tag rows drive filtering and the artist facet. [TrackDao.upsert]
/// is the only writer of both, so they cannot drift apart.
abstract final class TagKind {
  static const String genre = 'genre';
  static const String mood = 'mood';
  static const String artist = 'artist';
}

/// All reads and writes of the `tracks` table.
class TrackDao {
  TrackDao(this._db);

  final AppDatabase _db;

  Database get _raw => _db.raw;

  // ---------------------------------------------------------------- writing

  /// Inserts or replaces [track], marking it dirty so the next sync pushes it.
  ///
  /// Set [dirty] false when applying a change that came *from* the server,
  /// otherwise the client would immediately echo it back.
  void upsert(Track track, {bool dirty = true}) =>
      _db.transaction(() => _upsertInTransaction(track, dirty: dirty));

  void upsertAll(Iterable<Track> tracks, {bool dirty = true}) =>
      _db.transaction(() {
        for (final track in tracks) {
          _upsertInTransaction(track, dirty: dirty);
        }
      });

  void _upsertInTransaction(Track track, {required bool dirty}) {
    _raw.execute(
      '''
      INSERT INTO tracks (
        id, title, artist, additional_artists, album, track_number, year,
        duration_ms, variant, parent_track_id,
        source_provider, source_id, source_url,
        audio_path, audio_codec, audio_bitrate, audio_size, audio_quality,
        audio_sample_rate, audio_channels, audio_downloaded_at,
        audio_clip_start_ms, audio_clip_end_ms,
        audio_loudness_lufs, audio_peak,
        artwork_path, artwork_url,
        favorite, favorite_changed_at, play_count, last_played_at,
        added_at, updated_at, deleted, dirty
      ) VALUES (
        ?, ?, ?, ?, ?, ?, ?,
        ?, ?, ?,
        ?, ?, ?,
        ?, ?, ?, ?, ?,
        ?, ?, ?,
        ?, ?,
        ?, ?,
        ?, ?,
        ?, ?, ?, ?,
        ?, ?, ?, ?
      )
      ON CONFLICT (id) DO UPDATE SET
        title = excluded.title,
        artist = excluded.artist,
        additional_artists = excluded.additional_artists,
        album = excluded.album,
        track_number = excluded.track_number,
        year = excluded.year,
        duration_ms = excluded.duration_ms,
        variant = excluded.variant,
        parent_track_id = excluded.parent_track_id,
        source_provider = excluded.source_provider,
        source_id = excluded.source_id,
        source_url = excluded.source_url,
        audio_path = excluded.audio_path,
        audio_codec = excluded.audio_codec,
        audio_bitrate = excluded.audio_bitrate,
        audio_size = excluded.audio_size,
        audio_quality = excluded.audio_quality,
        audio_sample_rate = excluded.audio_sample_rate,
        audio_channels = excluded.audio_channels,
        audio_downloaded_at = excluded.audio_downloaded_at,
        audio_clip_start_ms = excluded.audio_clip_start_ms,
        audio_clip_end_ms = excluded.audio_clip_end_ms,
        audio_loudness_lufs = excluded.audio_loudness_lufs,
        audio_peak = excluded.audio_peak,
        artwork_path = excluded.artwork_path,
        artwork_url = excluded.artwork_url,
        favorite = excluded.favorite,
        favorite_changed_at = excluded.favorite_changed_at,
        play_count = excluded.play_count,
        last_played_at = excluded.last_played_at,
        -- Only ever earlier: an import can learn that a song was added long
        -- before this library existed.
        added_at = MIN(added_at, excluded.added_at),
        updated_at = excluded.updated_at,
        deleted = excluded.deleted,
        dirty = excluded.dirty
      ''',
      [
        track.id,
        track.title,
        track.artist,
        jsonEncode(track.additionalArtists),
        track.album,
        track.trackNumber,
        track.year,
        track.duration.inMilliseconds,
        track.variant.name,
        track.parentTrackId,
        track.source?.provider,
        track.source?.id,
        track.source?.url,
        track.audio?.relativePath,
        track.audio?.codec.name,
        track.audio?.bitrateKbps,
        track.audio?.sizeBytes,
        track.audio?.quality.id,
        track.audio?.sampleRate,
        track.audio?.channels,
        sqlTimeOrNull(track.audio?.downloadedAt),
        track.audio?.clipStart?.inMilliseconds,
        track.audio?.clipEnd?.inMilliseconds,
        track.audio?.loudnessLufs,
        track.audio?.peak,
        track.artworkPath,
        track.artworkUrl,
        track.favorite ? 1 : 0,
        sqlTimeOrNull(track.favoriteChangedAt),
        track.playCount,
        sqlTimeOrNull(track.lastPlayedAt),
        sqlTime(track.addedAt),
        sqlTime(track.updatedAt),
        track.deleted ? 1 : 0,
        dirty ? 1 : 0,
      ],
    );

    _rememberSource(track);
    _replaceTags(track);
  }

  /// Records the ref [track] currently carries as one of the names it answers
  /// to, without forgetting the ones it had before.
  ///
  /// A Spotify entry is imported under `spotify:<id>` and re-sourced to the
  /// YouTube or SoundCloud recording the audio actually came from. Only the
  /// latest ref fits in the row, so before this the earlier one was simply
  /// lost, and the next import of the same export could not tell that it had
  /// already imported the song: it made a second row, starred it and
  /// downloaded it all over again.
  ///
  /// `OR IGNORE` is what makes the first claimant the owner. If two rows
  /// somehow end up on one ref, the alias keeps pointing at the one that had
  /// it, rather than following whichever was written last.
  ///
  /// `local` is not recorded: every local file shares the one ref, so it
  /// identifies a track no better than "is a file" does.
  void _rememberSource(Track track) {
    final source = track.source;
    if (source == null || source.isLocal) return;
    _raw.execute(
      'INSERT OR IGNORE INTO track_sources (provider, id, track_id) '
      'VALUES (?, ?, ?)',
      [source.provider, source.id, track.id],
    );
  }

  void _replaceTags(Track track) {
    _raw.execute('DELETE FROM track_tags WHERE track_id = ?', [track.id]);
    final statement = _raw.prepare(
      'INSERT OR IGNORE INTO track_tags (track_id, kind, value) '
      'VALUES (?, ?, ?)',
    );
    try {
      for (final genre in track.genres) {
        statement.execute([track.id, TagKind.genre, genre]);
      }
      for (final mood in track.moods) {
        statement.execute([track.id, TagKind.mood, mood]);
      }
      for (final artist in {track.artist, ...track.additionalArtists}) {
        if (artist.trim().isEmpty) continue;
        statement.execute([track.id, TagKind.artist, artist]);
      }
    } finally {
      statement.close();
    }
  }

  /// Marks a track deleted without removing the row.
  ///
  /// The tombstone is what lets the delete propagate to other devices; the row
  /// is only truly removed by [purgeTombstones] once every device has synced.
  void softDelete(String trackId) {
    _raw.execute(
      'UPDATE tracks SET deleted = 1, dirty = 1, updated_at = ? WHERE id = ?',
      [sqlTime(DateTime.now().toUtc()), trackId],
    );
  }

  /// Records a measured loudness against a track's file.
  ///
  /// Deliberately does not touch `updated_at` or set `dirty`. The measurement
  /// is a fact about the file on this disk, not about the song: marking the
  /// row dirty would push it to the server and to every other device, which
  /// would then be carrying a number describing an audio file they do not
  /// have. It would also make a background scan of a ten-thousand track
  /// library look, to the sync protocol, exactly like the user having edited
  /// every track in it.
  void setLoudness(String trackId, {required double lufs, double? peak}) {
    _raw.execute(
      'UPDATE tracks SET audio_loudness_lufs = ?, audio_peak = ? '
      'WHERE id = ? AND audio_path IS NOT NULL',
      [lufs, peak, trackId],
    );
  }

  /// Forgets a track's measurement, for when its file is replaced.
  void clearLoudness(String trackId) {
    _raw.execute(
      'UPDATE tracks SET audio_loudness_lufs = NULL, audio_peak = NULL '
      'WHERE id = ?',
      [trackId],
    );
  }

  /// Downloaded tracks nobody has measured yet, oldest first.
  ///
  /// Oldest rather than newest, so a scan started on a large library works
  /// through it in a stable order and a stopped scan resumes where it was
  /// rather than starting again at whatever has just arrived.
  List<Track> needingLoudnessScan({int limit = 100}) => _hydrate(
        _raw.select(
          '''
          SELECT * FROM tracks
          WHERE deleted = 0
            AND audio_path IS NOT NULL
            AND audio_loudness_lufs IS NULL
          ORDER BY added_at
          LIMIT ?
          ''',
          [limit],
        ),
      );

  /// How many downloaded tracks are still unmeasured.
  int unmeasuredCount() =>
      (_raw.select(
                '''
                SELECT COUNT(*) AS n FROM tracks
                WHERE deleted = 0
                  AND audio_path IS NOT NULL
                  AND audio_loudness_lufs IS NULL
                ''',
              ).first['n'] as int?) ??
          0;

  /// Permanently removes tombstones older than [olderThan].
  int purgeTombstones({Duration olderThan = const Duration(days: 60)}) {
    final cutoff = DateTime.now().toUtc().subtract(olderThan);
    _raw.execute(
      'DELETE FROM tracks WHERE deleted = 1 AND dirty = 0 AND updated_at < ?',
      [sqlTime(cutoff)],
    );
    return _raw.updatedRows;
  }

  /// Records a play. Increments the count and stamps the time in one statement
  /// so two quick plays cannot race.
  void recordPlay(String trackId) {
    _raw.execute(
      '''
      UPDATE tracks
      SET play_count = play_count + 1,
          last_played_at = ?,
          updated_at = ?,
          dirty = 1
      WHERE id = ?
      ''',
      [
        sqlTime(DateTime.now().toUtc()),
        sqlTime(DateTime.now().toUtc()),
        trackId,
      ],
    );
  }

  // File availability is local. Preserve both the edit clock and pending push.
  void attachLanFiles(Track track) {
    final pending = _raw.select('SELECT dirty FROM tracks WHERE id = ?', [track.id]);
    if (pending.isNotEmpty) upsert(track, dirty: pending.first['dirty'] == 1);
  }

  // The server can clear dirty before LAN sync sees an edit.
  List<Track> pendingLanTracks(int limit) => _hydrate(_raw.select(
    '''
    SELECT t.* FROM tracks t LEFT JOIN lan_journal_tracks j ON t.id = j.id
    WHERE j.id IS NULL OR t.updated_at != j.updated_at OR t.dirty = 1
    ORDER BY j.id IS NULL DESC, t.updated_at LIMIT ?
    ''', [limit],
  ));

  Map<String, String> artworkPaths() => {
    for (final row in _raw.select(
      'SELECT id, artwork_path FROM tracks WHERE deleted = 0 AND artwork_path IS NOT NULL',
    ))
      row['id'] as String: row['artwork_path'] as String,
  };

  void setFavorite(String trackId, {required bool favorite}) =>
      setFavoriteAll([trackId], favorite: favorite);

  /// Stars or unstars many tracks in one transaction.
  ///
  /// Importing a Spotify export stars nine hundred songs in a row; one commit
  /// per track there is the difference between an import that takes a moment
  /// and one that takes a minute.
  void setFavoriteAll(Iterable<String> trackIds, {required bool favorite}) {
    final ids = trackIds.toList();
    if (ids.isEmpty) return;

    _db.transaction(() {
      final statement = _raw.prepare(
        'UPDATE tracks SET favorite = ?, favorite_changed_at = ?, updated_at = ?, dirty = 1 '
        'WHERE id = ? AND favorite != ?',
      );
      try {
        final now = DateTime.now().toUtc();
        // Keep the order of a batch when peers sort by the star clock.
        for (var i = 0; i < ids.length; i++) {
          final changed = sqlTime(now.subtract(Duration(microseconds: i)));
          statement.execute([favorite ? 1 : 0, changed, sqlTime(now), ids[i], favorite ? 1 : 0]);
        }
      } finally {
        statement.close();
      }
    });
  }

  // ---------------------------------------------------------------- reading

  Track? byId(String id) {
    final rows = _raw.select('SELECT * FROM tracks WHERE id = ?', [id]);
    if (rows.isEmpty) return null;
    return _hydrate(rows).single;
  }

  List<Track> byIds(Iterable<String> ids) {
    final list = ids.toList();
    if (list.isEmpty) return const [];
    final placeholders = List.filled(list.length, '?').join(',');
    final rows =
        _raw.select('SELECT * FROM tracks WHERE id IN ($placeholders)', list);
    final byId = {for (final track in _hydrate(rows)) track.id: track};
    // Preserve the caller's order, which is the playlist order.
    return [
      for (final id in list)
        if (byId[id] != null) byId[id]!,
    ];
  }

  /// Looks up a track by its source, used to avoid importing duplicates.
  ///
  /// The ref on the row is tried first, then every ref the track has ever been
  /// known by — see [_rememberSource]. That second lookup is what makes
  /// re-importing a Spotify export a no-op instead of a second copy of the
  /// library: by then the rows have been re-sourced to YouTube and SoundCloud
  /// and none of them carries the Spotify id the export is asking about.
  ///
  /// Live rows win over tombstones, and the oldest live row wins over a newer
  /// one, so a library that already holds duplicates resolves to the original
  /// rather than to whichever copy the query happened to return first. The
  /// tombstone is still returned when it is all there is: callers decide
  /// whether a deleted track counts as present, and
  /// [LibraryRepository.trackBySource] says it does not.
  ///
  /// A local ref identifies nothing — every file on disk shares the one — so
  /// it is answered with null rather than with an arbitrary local track.
  Track? bySource(SourceRef source) {
    if (source.isLocal) return null;
    final rows = _raw.select(
      '''
      SELECT t.* FROM tracks AS t
      WHERE (t.source_provider = ?1 AND t.source_id = ?2)
         OR t.id IN (
           SELECT s.track_id FROM track_sources AS s
           WHERE s.provider = ?1 AND s.id = ?2
         )
      ORDER BY
        t.deleted,
        -- The alias is the authority on who owns a ref. Two rows can carry the
        -- same one — that is what a duplicated import leaves behind — and the
        -- one that claimed it is the one that had it first.
        (SELECT 1 FROM track_sources AS s
         WHERE s.track_id = t.id AND s.provider = ?1 AND s.id = ?2) IS NULL,
        t.added_at,
        t.id
      LIMIT 1
      ''',
      [source.provider, source.id],
    );
    return rows.isEmpty ? null : _hydrate(rows).single;
  }

  /// The track called [title] by [artist], if the library already has it.
  ///
  /// The last resort when a ref cannot answer: a Spotify export entry whose id
  /// was overwritten when the song was re-sourced, on a row imported before
  /// aliases were kept, has nothing else left to match on. It is the same key
  /// the export reader de-duplicates one file with, and [variant] is part of
  /// it so a slowed edit is never mistaken for the song it was made from.
  ///
  /// Tombstones are excluded: a track the user deleted should come back on the
  /// next import rather than silently resolve to a row that is not there.
  Track? byName({
    required String title,
    required String artist,
    TrackVariant variant = TrackVariant.original,
  }) {
    // `COLLATE NOCASE` rather than `lower()` on both sides: SQLite's `lower`
    // only knows ASCII, so CÉLINE and Смешарики would come back from the
    // database still capitalised and never match a Dart `toLowerCase`. The
    // collation compares the values as they are, which is exact for those and
    // case-insensitive for the rest.
    //
    // The columns are compared as they are stored rather than through `trim`,
    // so `idx_tracks_artist` — which is itself `COLLATE NOCASE` — can be used.
    // A preview of a thousand-track export asks this question once per track,
    // and wrapping the column in a function would turn each of those into a
    // scan of the whole library.
    final rows = _raw.select(
      'SELECT * FROM tracks WHERE deleted = 0 AND variant = ? '
      'AND artist = ? COLLATE NOCASE AND title = ? COLLATE NOCASE '
      'ORDER BY added_at, id LIMIT 1',
      [variant.name, artist.trim(), title.trim()],
    );
    return rows.isEmpty ? null : _hydrate(rows).single;
  }

  /// Records [source] as another name [trackId] answers to.
  ///
  /// Used when a track is recognised by something other than its ref, so the
  /// next lookup takes the fast path and the recognition is not re-derived
  /// from a guess every time.
  void claimSource(String trackId, SourceRef source) {
    if (source.isLocal) return;
    _raw.execute(
      // Taken over from a track that has been deleted, which would otherwise
      // keep the name for ever; never from one that is still here.
      'INSERT INTO track_sources (provider, id, track_id) VALUES (?, ?, ?) '
      'ON CONFLICT (provider, id) DO UPDATE SET track_id = excluded.track_id '
      'WHERE track_id NOT IN (SELECT id FROM tracks WHERE deleted = 0)',
      [source.provider, source.id, trackId],
    );
  }

  /// Runs [query] against the database.
  ///
  /// This is the SQL counterpart of [LibraryQuery.matches], which is the
  /// reference implementation. The two must stay in agreement: any change to
  /// the filtering rules belongs in both, and `LibraryQuery.matches` is unit
  /// tested in `xplay_core`.
  List<Track> search(LibraryQuery query, {int? limit, int offset = 0}) {
    final where = <String>['t.deleted = 0'];
    final params = <Object?>[];

    if (query.downloadedOnly) where.add('t.audio_path IS NOT NULL');
    if (query.favouritesOnly) where.add('t.favorite = 1');

    if (query.variants.isNotEmpty) {
      final placeholders = List.filled(query.variants.length, '?').join(',');
      where.add('t.variant IN ($placeholders)');
      params.addAll(query.variants.map((variant) => variant.name));
    }

    void addTagFilter(String kind, Set<String> values) {
      if (values.isEmpty) return;
      final placeholders = List.filled(values.length, '?').join(',');
      where.add(
        'EXISTS (SELECT 1 FROM track_tags tt WHERE tt.track_id = t.id '
        "AND tt.kind = '$kind' "
        'AND tt.value COLLATE NOCASE IN ($placeholders))',
      );
      params.addAll(values);
    }

    addTagFilter(TagKind.genre, query.genres);
    addTagFilter(TagKind.mood, query.moods);
    addTagFilter(TagKind.artist, query.artists);

    // How the rows are ordered once the filtering is done. A search adds a
    // relevance pass in front of the user's sort; without one, "imagin" put a
    // track whose *twelfth* credited artist is "Re:Imagined" among the Imagine
    // Dragons songs with nothing to say why, because the chosen sort was the
    // only thing ordering them.
    var order = _orderBy(query.sort);

    final needle = query.text.trim();
    if (needle.isNotEmpty) {
      // `instr` over the folded columns rather than LIKE: SQLite's LIKE is
      // case-insensitive for ASCII only, so a Cyrillic or Greek title matched
      // only when the capitalisation was typed exactly right. See
      // [AppDatabase.foldFunction].
      //
      // Neither form can use an index — both wrap the column — so nothing is
      // lost by it. For a personal library this stays well under a
      // millisecond; if it ever matters, this is the one place to swap in FTS5.
      const fold = AppDatabase.foldFunction;
      // Numbered explicitly, because the needle is referenced five times and
      // the filters above have already claimed the anonymous slots before it.
      // (A bare `?1` here would have pointed at the first *filter's* value, so
      // searching while a genre or artist facet was ticked matched on the
      // facet's name.)
      params.add(Ids.fold(needle));
      final at = '?${params.length}';

      where.add(
        '(instr($fold(t.title), $at) > 0 '
        'OR instr($fold(t.artist), $at) > 0 '
        'OR instr($fold(COALESCE(t.album, \'\')), $at) > 0 '
        'OR instr($fold(t.additional_artists), $at) > 0)',
      );

      // Best match first: the title or the main artist starting with what was
      // typed, then containing it, then the album, and a hit that is only in
      // the list of featured artists last — which is where "Redo - Sati Acura"
      // belongs in a search for "imagin", rather than in the middle of the
      // band whose name it is.
      order = '''
        CASE
          WHEN instr($fold(t.artist), $at) = 1 THEN 0
          WHEN instr($fold(t.title), $at) = 1 THEN 1
          WHEN instr($fold(t.artist), $at) > 0 THEN 2
          WHEN instr($fold(t.title), $at) > 0 THEN 3
          WHEN instr($fold(COALESCE(t.album, '')), $at) > 0 THEN 4
          ELSE 5
        END, $order''';
    }

    final sql = StringBuffer('SELECT t.* FROM tracks t WHERE ')
      ..write(where.join(' AND '))
      ..write(' ORDER BY $order');
    if (limit != null) sql.write(' LIMIT $limit OFFSET $offset');

    return _hydrate(_raw.select(sql.toString(), params));
  }

  /// Everything credited to [artist], as a main or a featured artist.
  ///
  /// Read from `track_tags` rather than from the `artist` column, because the
  /// column holds one name and a song can have four: a track where somebody is
  /// the guest belongs on their page as much as one where they are the act.
  /// Ordered the way an artist page reads — by album, then track number, then
  /// title — rather than by whatever the library's own sort happens to be.
  ///
  /// Matched on the folded name rather than `COLLATE NOCASE`, which is
  /// ASCII-only: without it "ЁЛКА", "Ёлка" and "Елка" are three artists with
  /// three pages, and which one a track lands on is whatever its tagger typed.
  /// See [AppDatabase.foldFunction].
  List<Track> byArtist(String artist) => _hydrate(
        _raw.select(
          '''
          SELECT t.* FROM tracks t
          WHERE t.deleted = 0
            AND EXISTS (
              SELECT 1 FROM track_tags tt
              WHERE tt.track_id = t.id AND tt.kind = ?
                AND ${AppDatabase.foldFunction}(tt.value) = ?
            )
          ORDER BY t.album COLLATE NOCASE, t.track_number,
                   t.title COLLATE NOCASE
          ''',
          [TagKind.artist, Ids.fold(artist.trim())],
        ),
      );

  /// Everything on [album], in track order.
  ///
  /// [artist] narrows it, because "Greatest Hits" is the name of a great many
  /// different records. Left out, every album by that name is returned, which
  /// is what a track with no artist to disambiguate by has to settle for.
  List<Track> byAlbum(String album, {String? artist}) => _hydrate(
        _raw.select(
          '''
          SELECT t.* FROM tracks t
          WHERE t.deleted = 0
            AND ${AppDatabase.foldFunction}(t.album) = ?1
            ${artist == null ? '' : '''
            AND EXISTS (
              SELECT 1 FROM track_tags tt
              WHERE tt.track_id = t.id AND tt.kind = 'artist'
                AND ${AppDatabase.foldFunction}(tt.value) = ?2
            )'''}
          ORDER BY t.track_number, t.title COLLATE NOCASE
          ''',
          [
            Ids.fold(album.trim()),
            if (artist != null) Ids.fold(artist.trim()),
          ],
        ),
      );

  /// Album names, with how many tracks each has, for the album facet.
  List<FacetCount> albums() {
    final rows = _raw.select(
      '''
      SELECT album AS value, COUNT(*) AS n
      FROM tracks
      WHERE deleted = 0 AND album IS NOT NULL AND album != ''
      GROUP BY album COLLATE NOCASE
      ORDER BY n DESC, album COLLATE NOCASE ASC
      ''',
    );
    return [
      for (final row in rows)
        FacetCount(value: row.string('value'), count: row.integer('n')),
    ];
  }

  /// Distinct values for a facet, with counts, most common first.
  List<FacetCount> facets(String kind) {
    final rows = _raw.select(
      '''
      SELECT tt.value AS value, COUNT(*) AS n
      FROM track_tags tt
      JOIN tracks t ON t.id = tt.track_id
      WHERE tt.kind = ? AND t.deleted = 0
      GROUP BY tt.value COLLATE NOCASE
      ORDER BY n DESC, tt.value COLLATE NOCASE ASC
      ''',
      [kind],
    );
    return [
      for (final row in rows)
        FacetCount(value: row.string('value'), count: row.integer('n')),
    ];
  }

  int countAll({bool downloadedOnly = false}) {
    final rows = _raw.select(
      'SELECT COUNT(*) AS n FROM tracks WHERE deleted = 0'
      '${downloadedOnly ? ' AND audio_path IS NOT NULL' : ''}',
    );
    return rows.first.integer('n');
  }

  /// Every audio file the library still points at, tombstones included.
  ///
  /// Tombstones count: a deleted row keeps its path until it is purged, and a
  /// file is only safe to reclaim once nothing at all refers to it.
  Set<String> allAudioPaths() => {
        for (final row in _raw.select(
          'SELECT DISTINCT audio_path FROM tracks WHERE audio_path IS NOT NULL',
        ))
          row.string('audio_path'),
      };

  /// Total bytes of downloaded audio, for the storage readout in Settings.
  ///
  /// Counts each file once. Tracks cut from one long recording all point at
  /// the same file, and summing their sizes naively would report a two-hour
  /// mix thirty times over.
  int totalAudioBytes() {
    final rows = _raw.select(
      '''
      SELECT COALESCE(SUM(audio_size), 0) AS n FROM (
        SELECT audio_path, MAX(audio_size) AS audio_size
        FROM tracks
        WHERE deleted = 0 AND audio_path IS NOT NULL
        GROUP BY audio_path
      )
      ''',
    );
    return rows.first.integer('n');
  }

  /// Ids of the tracks that have no audio on this device but could have.
  ///
  /// Ids rather than rows: this is handed to the download queue, which looks
  /// the rows up itself in batches, and a library with a thousand silent
  /// entries has no reason to hydrate a thousand tracks to be told their ids.
  ///
  /// Tombstones, local files and entries with no source at all are left out:
  /// there is nowhere to fetch any of those from, so queuing one can only fail.
  List<String> idsMissingAudio() => [
        for (final row in _raw.select(
          '''
          SELECT id FROM tracks
          WHERE deleted = 0
            AND audio_path IS NULL
            AND source_provider IS NOT NULL
            AND source_provider <> 'local'
          ORDER BY added_at DESC
          ''',
        ))
          row.string('id'),
      ];

  /// A downloaded track that shares [source]'s underlying recording.
  ///
  /// Used when importing chapters: the first chapter downloads the file, and
  /// every later one attaches to it instead of fetching the same two hours of
  /// audio again.
  Track? downloadedSharingSource(SourceRef source) {
    final rows = _raw.select(
      '''
      SELECT * FROM tracks
      WHERE source_provider = ?
        AND (source_id = ? OR source_id LIKE ?)
        AND audio_path IS NOT NULL
        AND deleted = 0
      LIMIT 1
      ''',
      [source.provider, source.baseId, '${source.baseId}#%'],
    );
    return rows.isEmpty ? null : _hydrate(rows).single;
  }

  /// Every ref [trackId] has ever been known by.
  ///
  /// See [_rememberSource]: a track imported from Spotify and then matched to a
  /// SoundCloud upload carries both, and the Spotify one is the only record of
  /// where the track came from before this app guessed. That is what makes a
  /// bad guess undoable.
  List<SourceRef> sourcesFor(String trackId) {
    final rows = _raw.select(
      'SELECT provider, id FROM track_sources WHERE track_id = ?',
      [trackId],
    );
    return [
      for (final row in rows)
        SourceRef(provider: row.string('provider'), id: row.string('id')),
    ];
  }

  /// How many live tracks reference [relativePath].
  ///
  /// The download is only safe to delete when this reaches zero.
  int countUsingAudioPath(String relativePath) {
    final rows = _raw.select(
      'SELECT COUNT(*) AS n FROM tracks '
      'WHERE audio_path = ? AND deleted = 0',
      [relativePath],
    );
    return rows.first.integer('n');
  }

  /// Variants recorded for [parentTrackId], so the versions screen can show
  /// which ones are already in the library.
  List<Track> variantsOf(String parentTrackId) => _hydrate(
        _raw.select(
          'SELECT * FROM tracks WHERE parent_track_id = ? AND deleted = 0',
          [parentTrackId],
        ),
      );

  // ------------------------------------------------------------------- sync

  /// Every row this library holds, tombstones included.
  ///
  /// The manual archive's counterpart to [dirty]: a hand-carried export is a
  /// full push rather than an incremental one, so it carries everything. The
  /// tombstones matter as much as the live rows — without them a track deleted
  /// here comes straight back from the other device's copy of the library.
  List<Track> all() => _hydrate(
        _raw.select('SELECT * FROM tracks ORDER BY added_at, id'),
      );

  /// Rows changed locally since the last successful push.
  List<Track> dirty({int limit = 500}) => _hydrate(
        _raw.select(
          'SELECT * FROM tracks WHERE dirty = 1 ORDER BY updated_at LIMIT ?',
          [limit],
        ),
      );

  /// Dirty tracks newer than [since], oldest first.
  ///
  /// The LAN sync's push counterpart to [dirty]: a peer keeps a watermark of
  /// what it has already handed over, so this asks for "everything I changed
  /// since that point" instead of re-sending the whole dirty set every round.
  /// ISO-8601 UTC strings sort correctly as text, the same ordering [dirty]
  /// relies on.
  List<Track> dirtySince(DateTime since, {int limit = 500}) => _hydrate(
        _raw.select(
          'SELECT * FROM tracks WHERE dirty = 1 AND updated_at > ? '
          'ORDER BY updated_at LIMIT ?',
          [sqlTime(since), limit],
        ),
      );

  void clearDirty(Iterable<String> ids) {
    final list = ids.toList();
    if (list.isEmpty) return;
    final placeholders = List.filled(list.length, '?').join(',');
    _raw.execute(
      'UPDATE tracks SET dirty = 0 WHERE id IN ($placeholders)',
      list,
    );
  }

  /// Applies a track received from the server, merging with any local copy.
  ///
  /// Returns true when the local row actually changed, so the caller knows
  /// whether to refresh the UI.
  ///
  /// [pushBack] leaves the result dirty even when the incoming side won. A
  /// pull does not want that — the server is where the change came from, and
  /// echoing it back is pure noise — but a manually imported archive is a
  /// change no server has seen, so it has to stay queued for the next sync.
  bool applyRemote(Track remote, {bool pushBack = false}) {
    final local = byId(remote.id);
    if (local == null) {
      // Preserve nothing: the file simply is not downloaded on this device.
      upsert(remote, dirty: pushBack);
      return true;
    }

    final merged = SyncMerge.track(local, remote);
    // File locations never travel between devices, so whatever this device
    // knows about local audio and artwork always wins.
    final withLocalFiles = merged.copyWith(
      audio: local.audio,
      artworkPath: local.artworkPath,
      updatedAt: merged.updatedAt,
    );

    // If the merge produced exactly what we already had, do not touch the row:
    // that would mark it dirty and cause a pointless push next sync.
    if (_isSameAs(local, withLocalFiles)) return false;

    // The merged result already reflects the server, so it is only dirty when
    // the local side won and therefore still needs pushing.
    final localWon = merged.updatedAt.isAtSameMomentAs(local.updatedAt) &&
        !local.updatedAt.isAtSameMomentAs(remote.updatedAt);
    upsert(withLocalFiles, dirty: pushBack || localWon ||
        merged.favoriteChangedAt != remote.favoriteChangedAt ||
        merged.favorite != remote.favorite);
    return true;
  }

  bool _isSameAs(Track a, Track b) =>
      a.title == b.title &&
      a.artist == b.artist &&
      a.album == b.album &&
      a.favorite == b.favorite &&
      a.favoriteChangedAt == b.favoriteChangedAt &&
      a.playCount == b.playCount &&
      a.deleted == b.deleted &&
      a.updatedAt.isAtSameMomentAs(b.updatedAt);

  // --------------------------------------------------------------- internal

  /// SQL counterpart of [LibraryQuery.comparator].
  ///
  /// Every ordering ends in the same tie-break on title as the comparator
  /// does, so the two produce identical lists for a library full of tracks
  /// with the same length, play count or import date.
  static String _orderBy(TrackSort sort) => switch (sort) {
        TrackSort.recentlyAdded =>
          't.added_at DESC, t.title COLLATE NOCASE ASC',
        TrackSort.titleAsc =>
          't.title COLLATE NOCASE ASC, t.artist COLLATE NOCASE ASC',
        TrackSort.artistAsc =>
          't.artist COLLATE NOCASE ASC, t.title COLLATE NOCASE ASC',
        TrackSort.albumAsc => 't.album COLLATE NOCASE ASC, '
            't.track_number ASC, t.title COLLATE NOCASE ASC',
        // NULLs last: never-played tracks belong at the bottom, not the top.
        TrackSort.recentlyPlayed => 't.last_played_at IS NULL, '
            't.last_played_at DESC, t.title COLLATE NOCASE ASC',
        TrackSort.mostPlayed => 't.play_count DESC, t.title COLLATE NOCASE ASC',
        TrackSort.longest => 't.duration_ms DESC, t.title COLLATE NOCASE ASC',
        TrackSort.shortest => 't.duration_ms ASC, t.title COLLATE NOCASE ASC',
      };

  /// Turns rows into [Track]s, fetching all their tags in one extra query
  /// rather than one query per track.
  List<Track> _hydrate(ResultSet rows) {
    if (rows.isEmpty) return const [];

    final ids = [for (final row in rows) row.string('id')];
    final placeholders = List.filled(ids.length, '?').join(',');
    final tagRows = _raw.select(
      'SELECT track_id, kind, value FROM track_tags '
      'WHERE track_id IN ($placeholders)',
      ids,
    );

    final genres = <String, Set<String>>{};
    final moods = <String, Set<String>>{};
    for (final row in tagRows) {
      final trackId = row.string('track_id');
      final value = row.string('value');
      switch (row.string('kind')) {
        case TagKind.genre:
          genres.putIfAbsent(trackId, () => <String>{}).add(value);
        case TagKind.mood:
          moods.putIfAbsent(trackId, () => <String>{}).add(value);
        // Artist tags exist for filtering only; the columns drive display.
      }
    }

    return [
      for (final row in rows)
        _fromRow(
          row,
          genres: genres[row.string('id')] ?? const {},
          moods: moods[row.string('id')] ?? const {},
        ),
    ];
  }

  static Track _fromRow(
    Row row, {
    required Set<String> genres,
    required Set<String> moods,
  }) {
    final audioPath = row.stringOrNull('audio_path');
    final provider = row.stringOrNull('source_provider');

    return Track(
      id: row.string('id'),
      title: row.string('title'),
      artist: row.string('artist'),
      additionalArtists: _decodeArtists(row.stringOrNull('additional_artists')),
      album: row.stringOrNull('album'),
      trackNumber: row.integerOrNull('track_number'),
      year: row.integerOrNull('year'),
      duration: Duration(milliseconds: row.integer('duration_ms')),
      genres: genres,
      moods: moods,
      variant: TrackVariant.fromName(row.stringOrNull('variant')),
      parentTrackId: row.stringOrNull('parent_track_id'),
      source: provider == null
          ? null
          : SourceRef(
              provider: provider,
              id: row.stringOrNull('source_id') ?? '',
              url: row.stringOrNull('source_url'),
            ),
      audio: audioPath == null
          ? null
          : LocalAudio(
              relativePath: audioPath,
              codec: AudioCodec.fromName(row.stringOrNull('audio_codec')),
              bitrateKbps: row.integer('audio_bitrate'),
              sizeBytes: row.integer('audio_size'),
              quality: AudioQuality.fromId(row.stringOrNull('audio_quality')),
              downloadedAt: row.dateTimeOrNull('audio_downloaded_at') ??
                  DateTime.now().toUtc(),
              sampleRate: row.integerOrNull('audio_sample_rate') ?? 48000,
              channels: row.integerOrNull('audio_channels') ?? 2,
              clipStart: _durationOrNull(row.integerOrNull('audio_clip_start_ms')),
              clipEnd: _durationOrNull(row.integerOrNull('audio_clip_end_ms')),
              loudnessLufs: row.doubleOrNull('audio_loudness_lufs'),
              peak: row.doubleOrNull('audio_peak'),
            ),
      artworkPath: row.stringOrNull('artwork_path'),
      artworkUrl: row.stringOrNull('artwork_url'),
      favorite: row.boolean('favorite'),
      favoriteChangedAt: row.dateTimeOrNull('favorite_changed_at'),
      playCount: row.integer('play_count'),
      lastPlayedAt: row.dateTimeOrNull('last_played_at'),
      addedAt: row.dateTime('added_at'),
      updatedAt: row.dateTime('updated_at'),
      deleted: row.boolean('deleted'),
    );
  }

  static Duration? _durationOrNull(int? milliseconds) =>
      milliseconds == null ? null : Duration(milliseconds: milliseconds);

  static List<String> _decodeArtists(String? raw) {
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) return decoded.cast<String>();
    } on FormatException {
      // A corrupt value should not take down the whole library view.
    }
    return const [];
  }
}
