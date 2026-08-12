import 'package:sqlite3/sqlite3.dart';
import 'package:xplay_core/xplay_core.dart';

import 'app_database.dart';

/// Persistence for playlists and their ordering.
class PlaylistDao {
  PlaylistDao(this._db);

  final AppDatabase _db;

  Database get _raw => _db.raw;

  void upsert(Playlist playlist, {bool dirty = true}) =>
      _db.transaction(() {
        _raw.execute(
          '''
          INSERT INTO playlists (
            id, name, description, origin, source_url,
            artwork_path, artwork_url, created_at, updated_at, deleted, dirty,
            sort_order
          ) VALUES (
            ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?,
            -- A new playlist lands at the end of the list. Existing rows keep
            -- the position they were dragged to: sort_order is absent from the
            -- update below on purpose.
            (SELECT COALESCE(MAX(sort_order), -1) + 1 FROM playlists)
          )
          ON CONFLICT (id) DO UPDATE SET
            name = excluded.name,
            description = excluded.description,
            origin = excluded.origin,
            source_url = excluded.source_url,
            artwork_path = excluded.artwork_path,
            artwork_url = excluded.artwork_url,
            updated_at = excluded.updated_at,
            deleted = excluded.deleted,
            dirty = excluded.dirty
          ''',
          [
            playlist.id,
            playlist.name,
            playlist.description,
            playlist.origin.name,
            playlist.sourceUrl,
            playlist.artworkPath,
            playlist.artworkUrl,
            sqlTime(playlist.createdAt),
            sqlTime(playlist.updatedAt),
            playlist.deleted ? 1 : 0,
            dirty ? 1 : 0,
          ],
        );

        // Rewriting the membership wholesale is simpler and, at playlist
        // sizes, faster than diffing it.
        _raw.execute(
          'DELETE FROM playlist_tracks WHERE playlist_id = ?',
          [playlist.id],
        );
        final statement = _raw.prepare(
          'INSERT INTO playlist_tracks (playlist_id, position, track_id) '
          'VALUES (?, ?, ?)',
        );
        try {
          for (var i = 0; i < playlist.trackIds.length; i++) {
            statement.execute([playlist.id, i, playlist.trackIds[i]]);
          }
        } finally {
          statement.close();
        }
      });

  Playlist? byId(String id) {
    final rows = _raw.select('SELECT * FROM playlists WHERE id = ?', [id]);
    if (rows.isEmpty) return null;
    return _fromRow(rows.first, _trackIdsFor(id));
  }

  List<Playlist> all({bool includeDeleted = false}) {
    final rows = _raw.select(
      'SELECT * FROM playlists '
      '${includeDeleted ? '' : 'WHERE deleted = 0 '}'
      'ORDER BY sort_order, name COLLATE NOCASE',
    );
    if (rows.isEmpty) return const [];

    // One query for every membership row, then group in Dart. Avoids a query
    // per playlist when rendering the sidebar.
    final membership = <String, List<String>>{};
    for (final row in _raw.select(
      'SELECT playlist_id, track_id FROM playlist_tracks ORDER BY position',
    )) {
      membership
          .putIfAbsent(row.string('playlist_id'), () => <String>[])
          .add(row.string('track_id'));
    }

    return [
      for (final row in rows)
        _fromRow(row, membership[row.string('id')] ?? const []),
    ];
  }

  /// Playlists that contain [trackId], for the "in playlists" section.
  List<String> playlistIdsContaining(String trackId) => [
        for (final row in _raw.select(
          'SELECT DISTINCT playlist_id FROM playlist_tracks WHERE track_id = ?',
          [trackId],
        ))
          row.string('playlist_id'),
      ];

  /// Writes [orderedIds] as the display order, first id first.
  ///
  /// Ids that are not in the table are simply skipped, so a stale list from a
  /// reorder that raced a deletion cannot resurrect anything.
  void setOrder(Iterable<String> orderedIds) => _db.transaction(() {
        final statement = _raw.prepare(
          'UPDATE playlists SET sort_order = ? WHERE id = ?',
        );
        try {
          var position = 0;
          for (final id in orderedIds) {
            statement.execute([position++, id]);
          }
        } finally {
          statement.close();
        }
      });

  void softDelete(String id) {
    _raw.execute(
      'UPDATE playlists SET deleted = 1, dirty = 1, updated_at = ? WHERE id = ?',
      [sqlTime(DateTime.now().toUtc()), id],
    );
  }

  /// Drops references to tracks that no longer exist.
  ///
  /// Playlist membership deliberately has no foreign key on `track_id`: an
  /// import creates the membership before every track row exists. This is the
  /// cleanup for that trade-off.
  int pruneMissingTracks() {
    _raw.execute(
      'DELETE FROM playlist_tracks WHERE track_id NOT IN '
      '(SELECT id FROM tracks WHERE deleted = 0)',
    );
    return _raw.updatedRows;
  }

  List<Playlist> dirty({int limit = 200}) {
    final rows = _raw.select(
      'SELECT * FROM playlists WHERE dirty = 1 ORDER BY updated_at LIMIT ?',
      [limit],
    );
    return [
      for (final row in rows)
        _fromRow(row, _trackIdsFor(row.string('id'))),
    ];
  }

  void clearDirty(Iterable<String> ids) {
    final list = ids.toList();
    if (list.isEmpty) return;
    final placeholders = List.filled(list.length, '?').join(',');
    _raw.execute(
      'UPDATE playlists SET dirty = 0 WHERE id IN ($placeholders)',
      list,
    );
  }

  bool applyRemote(Playlist remote) {
    final local = byId(remote.id);
    if (local == null) {
      upsert(remote, dirty: false);
      return true;
    }
    final merged = SyncMerge.playlist(local, remote);
    if (merged.updatedAt.isAtSameMomentAs(local.updatedAt) &&
        local.trackIds.length == merged.trackIds.length) {
      return false;
    }
    upsert(merged, dirty: identical(merged, local));
    return true;
  }

  List<String> _trackIdsFor(String playlistId) => [
        for (final row in _raw.select(
          'SELECT track_id FROM playlist_tracks WHERE playlist_id = ? '
          'ORDER BY position',
          [playlistId],
        ))
          row.string('track_id'),
      ];

  static Playlist _fromRow(Row row, List<String> trackIds) => Playlist(
        id: row.string('id'),
        name: row.string('name'),
        description: row.stringOrNull('description'),
        trackIds: trackIds,
        origin: PlaylistOrigin.fromName(row.stringOrNull('origin')),
        sourceUrl: row.stringOrNull('source_url'),
        artworkPath: row.stringOrNull('artwork_path'),
        artworkUrl: row.stringOrNull('artwork_url'),
        createdAt: row.dateTime('created_at'),
        updatedAt: row.dateTime('updated_at'),
        deleted: row.boolean('deleted'),
      );
}
