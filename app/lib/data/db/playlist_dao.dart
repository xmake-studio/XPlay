import 'dart:convert';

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
        // Liked Songs is never offered to the server. Its membership is the set
        // of starred tracks, and `tracks.favorite` already syncs — pushing the
        // list as well would send the same fact twice, and the two copies would
        // only have to disagree once for a star and a membership to contradict
        // each other. Enforced here rather than at each call site so no future
        // path can quietly make it dirty.
        final isLiked = playlist.id == Playlist.likedId;
        _raw.execute(
          '''
          INSERT INTO playlists (
            id, name, description, origin, source_url,
            artwork_path, artwork_url, created_at, updated_at, deleted, dirty
          ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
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
            dirty && !isLiked ? 1 : 0,
          ],
        );

        // Rewriting the membership wholesale is simpler and, at playlist
        // sizes, faster than diffing it.
        _raw.execute(
          'DELETE FROM playlist_tracks WHERE playlist_id = ?',
          [playlist.id],
        );
        final statement = _raw.prepare(
          'INSERT INTO playlist_tracks '
          '(playlist_id, position, track_id, added_at) VALUES (?, ?, ?, ?)',
        );
        try {
          for (var i = 0; i < playlist.trackIds.length; i++) {
            final id = playlist.trackIds[i];
            statement.execute([
              playlist.id,
              i,
              id,
              sqlTimeOrNull(playlist.addedDates[id]),
            ]);
          }
        } finally {
          statement.close();
        }
      });

  Playlist? byId(String id) {
    final rows = _raw.select('SELECT * FROM playlists WHERE id = ?', [id]);
    if (rows.isEmpty) return null;
    return _fromRow(rows.first, _membersOf(id));
  }

  /// The live playlist called [name], if there is one.
  ///
  /// For the manual archive, which has to decide whether a playlist arriving
  /// under an id this library has never seen is the one already sitting here
  /// under the same name. Deleted ones are excluded: a playlist the user threw
  /// away should not swallow an incoming one.
  Playlist? byName(String name) {
    final rows = _raw.select(
      'SELECT * FROM playlists WHERE deleted = 0 AND name = ? COLLATE NOCASE '
      'ORDER BY created_at, id LIMIT 1',
      [name.trim()],
    );
    if (rows.isEmpty) return null;
    final id = rows.first.string('id');
    return _fromRow(rows.first, _membersOf(id));
  }

  /// Every playlist, Liked Songs first and the rest most recently played first.
  ///
  /// A playlist that has never been played sorts by when it was created, which
  /// puts a fresh import at the top where the user is looking for it and lets
  /// one they have not touched in a year sink. `name` only ever breaks a tie
  /// between two that were created in the same millisecond.
  ///
  /// Liked Songs is pinned by the query rather than by a date, so no amount of
  /// listening to the others can push it down: it is the app's playlist, and it
  /// is where it always is.
  ///
  /// While it holds nothing it is left out entirely. A library where nobody has
  /// starred anything yet has no Liked Songs to show, and a permanent empty row
  /// at the top would take the place of the note explaining where playlists
  /// come from — which is the one thing that screen has to say to a new user.
  List<Playlist> all({bool includeDeleted = false}) {
    final rows = _raw.select(
      'SELECT * FROM playlists '
      '${includeDeleted ? 'WHERE 1 = 1 ' : 'WHERE deleted = 0 '}'
      'AND (id != ? OR EXISTS '
      '(SELECT 1 FROM playlist_tracks WHERE playlist_id = ?)) '
      "ORDER BY origin = 'liked' DESC, "
      'COALESCE(last_played_at, created_at) DESC, name COLLATE NOCASE',
      [Playlist.likedId, Playlist.likedId],
    );
    if (rows.isEmpty) return const [];

    // One query for every membership row, then group in Dart. Avoids a query
    // per playlist when rendering the sidebar.
    final membership = <String, _Members>{};
    for (final row in _raw.select(
      'SELECT playlist_id, track_id, added_at FROM playlist_tracks '
      'ORDER BY position',
    )) {
      membership
          .putIfAbsent(row.string('playlist_id'), _Members.new)
          .add(row);
    }

    return [
      for (final row in rows)
        _fromRow(row, membership[row.string('id')] ?? _Members()),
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

  /// Stamps [id] as played now, which is what puts it at the top of [all].
  ///
  /// `updated_at` and `dirty` are deliberately untouched: when a playlist was
  /// last listened to on this device is not a fact the other devices want, and
  /// pushing a playlist to the server every time it is started would turn
  /// pressing play into a sync.
  /// [at] is for tests, which need two plays a millisecond apart to be
  /// distinguishable; nothing in the app passes it.
  void markPlayed(String id, {DateTime? at}) {
    _raw.execute(
      'UPDATE playlists SET last_played_at = ? WHERE id = ?',
      [sqlTime(at?.toUtc() ?? DateTime.now().toUtc()), id],
    );
  }

  // ------------------------------------------------------------ liked songs

  /// Puts [trackIds] at the top of Liked Songs, skipping any it already holds.
  ///
  /// The top, not the bottom: the newest star is the one the user has just
  /// made and the one they are looking for, and appending it put it nine
  /// hundred rows down a list nobody scrolls to the end of. Spotify does the
  /// same, which is where most of these libraries came from.
  ///
  /// Positions therefore run *downwards* from whatever the first row holds,
  /// into negative numbers, and the read is still a plain `ORDER BY position`.
  /// A batch keeps its own order — star three tracks and they arrive at the
  /// top in the order they were given, not reversed.
  ///
  /// Incremental rather than a rewrite through [upsert]: a star is one row, and
  /// re-writing nine hundred membership rows every time somebody taps one is
  /// the sort of thing that makes a list stutter.
  void addToLiked(Iterable<String> trackIds) {
    final ids = trackIds.toList();
    if (ids.isEmpty) return;

    _db.transaction(() {
      final top = _raw
          .select(
            'SELECT COALESCE(MIN(position), 0) AS top '
            'FROM playlist_tracks WHERE playlist_id = ?',
            [Playlist.likedId],
          )
          .first
          .integer('top');

      final held = {
        for (final row in _raw.select(
          'SELECT track_id FROM playlist_tracks WHERE playlist_id = ?',
          [Playlist.likedId],
        ))
          row.string('track_id'),
      };

      // Only the ones actually going in are numbered, so a batch that is
      // mostly already starred does not leave a gap the size of itself.
      final incoming = [
        for (final id in ids)
          if (held.add(id)) id,
      ];

      final statement = _raw.prepare(
        'INSERT INTO playlist_tracks (playlist_id, position, track_id, added_at) '
        'VALUES (?, ?, ?, ?)',
      );
      try {
        final now = sqlTime(DateTime.now().toUtc());
        var position = top - incoming.length;
        for (final id in incoming) {
          statement.execute([Playlist.likedId, position++, id, now]);
        }
      } finally {
        statement.close();
      }
      _touchLiked();
    });
  }

  /// Rewrites the order of Liked Songs, [orderedIds] first.
  ///
  /// For the one thing that knows the real order: Spotify's own library
  /// endpoint, which reports each save with the moment it happened. Nothing
  /// else does — the account-data export has no dates in it and its order is
  /// not the library's — so this is the only way the list a user spent years
  /// building comes back in the shape they built it.
  ///
  /// Starred tracks that [orderedIds] does not mention keep their relative
  /// order and stay above it. They are the ones starred here rather than on
  /// Spotify, which by definition happened after the account was last read,
  /// and [addToLiked] has already put them at the top.
  ///
  /// Membership itself is not touched: this reorders what is in the playlist
  /// and never adds or removes, so an id that is not starred is skipped
  /// rather than quietly starred by a reordering.
  ///
  /// With [dates] — when each song was liked — the list is ordered by them
  /// instead, newest first, and a star made here takes its place among the
  /// rest by its own date. One from before stars were dated goes by when its
  /// track was added, the closest thing known.
  void setLikedOrder(
    Iterable<String> orderedIds, {
    Map<String, DateTime> dates = const {},
  }) =>
      _db.transaction(() {
        if (dates.isNotEmpty) {
          _writeLikedDates(dates);
          _raw.execute(
            'UPDATE playlist_tracks SET added_at = '
            '(SELECT t.added_at FROM tracks AS t WHERE t.id = track_id) '
            'WHERE playlist_id = ? AND added_at IS NULL',
            [Playlist.likedId],
          );
        }
        _writeLikedOrder(
          dates.isEmpty ? orderedIds : _likedByDate(orderedIds.toList(), dates),
        );
        final members = _membersOf(Playlist.likedId);
        _saveOrder({
          'at': sqlTime(DateTime.now().toUtc()),
          'ids': members.ids,
          if (dates.isNotEmpty)
            'dates': {
              for (final MapEntry(:key, :value) in members.dates.entries)
                key: sqlTime(value),
            },
        });
      });

  /// [orderedIds] by date, with the dated stars it does not mention among them.
  ///
  /// A song without a date keeps its place behind the one listed before it.
  List<String> _likedByDate(
    List<String> orderedIds,
    Map<String, DateTime> dates,
  ) {
    final listed = orderedIds.toSet();
    final all = <({String id, DateTime at, int index})>[];
    DateTime? previous;
    for (final id in listed) {
      final at = dates[id] ?? previous ?? DateTime.utc(9999);
      previous = at;
      all.add((id: id, at: at, index: all.length));
    }
    final held = _membersOf(Playlist.likedId);
    for (final id in held.ids) {
      if (listed.contains(id)) continue;
      if (held.dates[id] case final at?) {
        all.add((id: id, at: at, index: all.length));
      }
    }
    all.sort((a, b) {
      final byDate = b.at.compareTo(a.at);
      return byDate != 0 ? byDate : a.index.compareTo(b.index);
    });
    return [for (final entry in all) entry.id];
  }

  void _writeLikedDates(Map<String, DateTime> dates) {
    final statement = _raw.prepare(
      'UPDATE playlist_tracks SET added_at = ? '
      'WHERE playlist_id = ? AND track_id = ?',
    );
    try {
      for (final MapEntry(:key, :value) in dates.entries) {
        statement.execute([sqlTime(value), Playlist.likedId, key]);
      }
    } finally {
      statement.close();
    }
  }

  // Preserve a baseline across journal pages. Only explicit reordering (e.g.
  // Spotify import) advances its clock. Receiving a file or a star never does.
  void _saveOrder(Map<String, Object?> value) {
    _raw.execute(
      "INSERT OR REPLACE INTO settings(key,value) VALUES ('lan.likedOrder',?)",
      [jsonEncode(value)],
    );
  }

  Map<String, Object?> likedOrder() {
    final rows = _raw.select(
      "SELECT value FROM settings WHERE key='lan.likedOrder'",
    );
    if (rows.isNotEmpty) {
      return jsonDecode(rows.single.string('value')) as Map<String, Object?>;
    }
    final initial = {
      'at': sqlTime(DateTime.utc(1970)),
      'ids': _trackIdsFor(Playlist.likedId),
    };
    _saveOrder(initial);
    return initial;
  }

  /// Resolve order independently of membership. Undated legacy stars that
  /// are absent from the baseline go at the end, even on a later page.
  bool mergeLikedOrder(Object? incoming) {
    var base = likedOrder();
    if (incoming is Map && incoming['at'] is String && incoming['ids'] is List) {
      final time = DateTime.tryParse(incoming['at'] as String)?.toUtc();
      final ids = (incoming['ids'] as List).whereType<String>().toSet().toList();
      final localTime = DateTime.parse(base['at']! as String);
      final localIds = base['ids']! as List;
      if (time != null && (time.isAfter(localTime) ||
          (time == localTime && (ids.length > localIds.length ||
              (ids.length == localIds.length &&
                  jsonEncode(ids).compareTo(jsonEncode(localIds)) > 0))))) {
        final dates = Playlist.datesFromJson(incoming['dates']);
        base = {
          'at': sqlTime(time),
          'ids': ids,
          if (dates.isNotEmpty) 'dates': incoming['dates'],
        };
        _saveOrder(base);
      }
    }
    final aliases = {
      for (final row in _raw.select('SELECT * FROM lan_track_aliases'))
        row.string('remote_id'): row.string('local_id'),
    };
    final baseline = DateTime.parse(base['at']! as String);
    // Written on every pass rather than once: the tracks may arrive pages
    // after the order that dates them. A star made since has its own date.
    final dates = Playlist.datesFromJson(base['dates']);
    if (dates.isNotEmpty) {
      final held = _membersOf(Playlist.likedId).dates;
      _writeLikedDates({
        for (final MapEntry(:key, :value) in dates.entries)
          if (aliases[key] ?? key case final id)
            if (held[id] != value && !(held[id]?.isAfter(baseline) ?? false))
              id: value,
      });
    }
    final rank = <String, int>{};
    for (final id in (base['ids']! as List).cast<String>()) {
      rank[aliases[id] ?? id] = rank.length;
    }
    final recent = <String, DateTime>{};
    for (final row in _raw.select(
      'SELECT id, favorite_changed_at FROM tracks WHERE favorite = 1 '
      'AND deleted = 0 AND favorite_changed_at IS NOT NULL',
    )) {
      final changed = row.dateTime('favorite_changed_at');
      if (changed.isAfter(baseline)) recent[row.string('id')] = changed;
    }
    final held = _trackIdsFor(Playlist.likedId);
    final ordered = [...held]..sort((a, b) {
      final byTime = (recent[b] ?? baseline).compareTo(recent[a] ?? baseline);
      if (byTime != 0) return byTime;
      final byRank = (rank[a] ?? rank.length).compareTo(rank[b] ?? rank.length);
      return byRank != 0 ? byRank : a.compareTo(b);
    });
    for (var i = 0; i < held.length; i++) {
      if (ordered[i] != held[i]) {
        _writeLikedOrder(ordered);
        return true;
      }
    }
    return false;
  }

  void _writeLikedOrder(Iterable<String> orderedIds) => _db.transaction(() {
        final members = _membersOf(Playlist.likedId);
        final held = members.ids;
        if (held.isEmpty) return;

        final heldIds = held.toSet();
        final wanted = <String>[
          for (final id in orderedIds.toSet())
            if (heldIds.contains(id)) id,
        ];
        final known = wanted.toSet();
        final rest = [
          for (final id in held)
            if (!known.contains(id)) id,
        ];

        // Written as a delete and a rewrite rather than as an update per row:
        // `position` is half the primary key, so moving one row onto a number
        // another row still holds fails, and every safe update order is an
        // accident waiting to happen. The whole list is only rewritten when
        // the real order arrives, which is rare and worth one clean pass.
        _raw.execute(
          'DELETE FROM playlist_tracks WHERE playlist_id = ?',
          [Playlist.likedId],
        );
        final statement = _raw.prepare(
          'INSERT INTO playlist_tracks '
          '(playlist_id, position, track_id, added_at) VALUES (?, ?, ?, ?)',
        );
        try {
          // The unlisted block runs negative so the listed one can start at
          // zero, which keeps the numbers readable and matches what a fresh
          // import writes.
          var position = -rest.length;
          for (final id in [...rest, ...wanted]) {
            statement.execute([
              Playlist.likedId,
              position++,
              id,
              sqlTimeOrNull(members.dates[id]),
            ]);
          }
        } finally {
          statement.close();
        }
        _touchLiked();
      });

  void removeFromLiked(Iterable<String> trackIds) {
    final ids = trackIds.toList();
    if (ids.isEmpty) return;

    _db.transaction(() {
      final placeholders = List.filled(ids.length, '?').join(',');
      _raw.execute(
        'DELETE FROM playlist_tracks WHERE playlist_id = ? '
        'AND track_id IN ($placeholders)',
        [Playlist.likedId, ...ids],
      );
      _touchLiked();
    });
  }

  /// Makes Liked Songs agree with the stars again.
  ///
  /// Everything that stars a track goes through the repository, which keeps the
  /// two in step as it writes. This is for the paths that cannot: a sync pull
  /// applies a remote track's `favorite` straight to the row, and a restore or
  /// a hand-edited database has never been through either. Cheap enough to run
  /// at startup and after every pull, and it costs nothing when nothing drifted.
  ///
  /// Gaps in `position` are left alone: it only ever decides the order.
  void reconcileLiked() => _db.transaction(() {
        _raw.execute(
          '''
          DELETE FROM playlist_tracks
          WHERE playlist_id = ?
            AND track_id NOT IN (
              SELECT id FROM tracks WHERE favorite = 1 AND deleted = 0
            )
          ''',
          [Playlist.likedId],
        );
        final removed = _raw.updatedRows;

        // The first position is read first and passed in, rather than being a
        // subquery over the very table the statement is writing to: whether
        // that subquery is evaluated once or once per row is not something to
        // rely on, and getting it wrong means two rows claiming one position.
        final top = _raw
            .select(
              'SELECT COALESCE(MIN(position), 0) AS top '
              'FROM playlist_tracks WHERE playlist_id = ?',
              [Playlist.likedId],
            )
            .first
            .integer('top');

        // Above what is already there, newest first, for the same reason
        // [addToLiked] puts a new star at the top. Numbering runs downwards:
        // the oldest of the recovered stars sits just above the existing rows
        // and the newest ends up first in the list.
        _raw.execute(
          '''
          INSERT INTO playlist_tracks (playlist_id, position, track_id, added_at)
          SELECT
            ?,
            ? - ROW_NUMBER() OVER (ORDER BY t.added_at, t.id),
            t.id,
            t.favorite_changed_at
          FROM tracks AS t
          WHERE t.deleted = 0
            AND t.favorite = 1
            AND t.id NOT IN (
              SELECT track_id FROM playlist_tracks WHERE playlist_id = ?
            )
          ''',
          [Playlist.likedId, top, Playlist.likedId],
        );
        final added = _raw.updatedRows;

        if (removed > 0 || added > 0) _touchLiked();
      });

  /// Stamps Liked Songs as changed. Never dirty: see [upsert].
  void _touchLiked() {
    _raw.execute(
      'UPDATE playlists SET updated_at = ? WHERE id = ?',
      [sqlTime(DateTime.now().toUtc()), Playlist.likedId],
    );
  }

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
        _fromRow(row, _membersOf(row.string('id'))),
    ];
  }

  /// Dirty playlists newer than [since], oldest first.
  ///
  /// The LAN sync's push counterpart to [dirty]: a peer keeps a watermark of
  /// what it has already handed over, so a second device asks for "everything
  /// I changed since that point" instead of re-sending the same rows every
  /// round. The timestamps are ISO-8601 UTC strings, which sort correctly as
  /// text — the same comparison [dirty]'s ordering relies on.
  List<Playlist> dirtySince(DateTime since, {int limit = 200}) {
    final rows = _raw.select(
      'SELECT * FROM playlists WHERE dirty = 1 AND updated_at > ? '
      'ORDER BY updated_at LIMIT ?',
      [sqlTime(since), limit],
    );
    return [
      for (final row in rows)
        _fromRow(row, _membersOf(row.string('id'))),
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

  /// Applies a playlist received from the server, merging with any local copy.
  ///
  /// [pushBack] keeps the result dirty even when the incoming side won, for a
  /// manually imported archive: see `TrackDao.applyRemote`.
  bool applyRemote(Playlist remote, {bool pushBack = false}) {
    // Liked Songs is local: it is rebuilt from the stars that arrive with the
    // tracks in this same pull. A server that has an older client's copy of it
    // must not be allowed to write over that.
    if (remote.id == Playlist.likedId) return false;

    final local = byId(remote.id);
    if (local == null) {
      upsert(remote, dirty: pushBack);
      return true;
    }
    final merged = SyncMerge.playlist(local, remote);
    if (merged.updatedAt.isAtSameMomentAs(local.updatedAt) &&
        local.trackIds.length == merged.trackIds.length) {
      return false;
    }
    upsert(merged, dirty: pushBack || identical(merged, local));
    return true;
  }

  List<String> _trackIdsFor(String playlistId) => _membersOf(playlistId).ids;

  _Members _membersOf(String playlistId) {
    final members = _Members();
    for (final row in _raw.select(
      'SELECT track_id, added_at FROM playlist_tracks WHERE playlist_id = ? '
      'ORDER BY position',
      [playlistId],
    )) {
      members.add(row);
    }
    return members;
  }

  static Playlist _fromRow(Row row, _Members members) => Playlist(
        id: row.string('id'),
        name: row.string('name'),
        description: row.stringOrNull('description'),
        trackIds: members.ids,
        addedDates: members.dates,
        origin: PlaylistOrigin.fromName(row.stringOrNull('origin')),
        sourceUrl: row.stringOrNull('source_url'),
        artworkPath: row.stringOrNull('artwork_path'),
        artworkUrl: row.stringOrNull('artwork_url'),
        createdAt: row.dateTime('created_at'),
        updatedAt: row.dateTime('updated_at'),
        lastPlayedAt: row.dateTimeOrNull('last_played_at'),
        deleted: row.boolean('deleted'),
      );
}

/// What one playlist holds: its tracks in order, and when each was put in.
class _Members {
  final List<String> ids = [];
  final Map<String, DateTime> dates = {};

  void add(Row row) {
    final id = row.string('track_id');
    ids.add(id);
    if (row.dateTimeOrNull('added_at') case final at?) dates[id] = at;
  }
}
