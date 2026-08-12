import 'dart:convert';
import 'dart:typed_data';

import 'package:sqlite3/sqlite3.dart';
import 'package:xplay_core/xplay_core.dart';

import 'passwords.dart';

/// A server-side account.
class User {
  const User({
    required this.id,
    required this.username,
    required this.quotaBytes,
    required this.isAdmin,
  });

  final int id;
  final String username;

  /// Blob storage budget in bytes. Zero disables uploads for this user.
  final int quotaBytes;

  final bool isAdmin;
}

/// All server persistence.
///
/// One SQLite file holds accounts, sessions and every user's library metadata.
/// Audio is not stored here: the whole point of the design is that a 2 GB VPS
/// can host a library far larger than its disk, because it keeps the track
/// list and the source links rather than the music.
class Store {
  Store._(this._db);

  final Database _db;

  static const int _schemaVersion = 1;

  /// Rows returned per sync page. Keeps a first sync of a huge library from
  /// building one enormous response in memory.
  static const int syncPageSize = 500;

  static Store open(String path) {
    final db = sqlite3.open(path);
    db.execute('PRAGMA journal_mode = WAL');
    db.execute('PRAGMA synchronous = NORMAL');
    db.execute('PRAGMA foreign_keys = ON');
    db.execute('PRAGMA busy_timeout = 5000');
    final store = Store._(db);
    store._migrate();
    return store;
  }

  void _migrate() {
    final current =
        _db.select('PRAGMA user_version').first.values.first! as int;
    if (current >= _schemaVersion) return;

    _db.execute('BEGIN');
    try {
      if (current < 1) {
        _db.execute('''
          CREATE TABLE users (
            id            INTEGER PRIMARY KEY AUTOINCREMENT,
            username      TEXT NOT NULL UNIQUE COLLATE NOCASE,
            password_hash TEXT NOT NULL,
            quota_bytes   INTEGER NOT NULL DEFAULT 0,
            is_admin      INTEGER NOT NULL DEFAULT 0,
            seq           INTEGER NOT NULL DEFAULT 0,
            created_at    TEXT NOT NULL
          )
        ''');

        // Tokens are stored hashed; see Passwords.hashToken.
        _db.execute('''
          CREATE TABLE tokens (
            token_hash   TEXT PRIMARY KEY,
            user_id      INTEGER NOT NULL REFERENCES users (id) ON DELETE CASCADE,
            device_id    TEXT NOT NULL,
            device_name  TEXT NOT NULL,
            created_at   TEXT NOT NULL,
            expires_at   TEXT NOT NULL,
            last_seen_at TEXT NOT NULL
          )
        ''');
        _db.execute('CREATE INDEX idx_tokens_user ON tokens (user_id)');

        // Records for throttling repeated failed logins.
        _db.execute('''
          CREATE TABLE login_failures (
            username TEXT NOT NULL,
            at       TEXT NOT NULL
          )
        ''');
        _db.execute(
          'CREATE INDEX idx_login_failures ON login_failures (username, at)',
        );

        // Payloads are stored as the JSON the client sent. The server does not
        // need to understand a track to sync it, so adding a field to the
        // client needs no server change at all.
        _db.execute('''
          CREATE TABLE tracks (
            user_id    INTEGER NOT NULL REFERENCES users (id) ON DELETE CASCADE,
            id         TEXT NOT NULL,
            payload    TEXT NOT NULL,
            updated_at TEXT NOT NULL,
            seq        INTEGER NOT NULL,
            PRIMARY KEY (user_id, id)
          )
        ''');
        _db.execute('CREATE INDEX idx_tracks_seq ON tracks (user_id, seq)');

        _db.execute('''
          CREATE TABLE playlists (
            user_id    INTEGER NOT NULL REFERENCES users (id) ON DELETE CASCADE,
            id         TEXT NOT NULL,
            payload    TEXT NOT NULL,
            updated_at TEXT NOT NULL,
            seq        INTEGER NOT NULL,
            PRIMARY KEY (user_id, id)
          )
        ''');
        _db.execute(
          'CREATE INDEX idx_playlists_seq ON playlists (user_id, seq)',
        );

        // Optional small uploads: a user's own files that exist nowhere else.
        _db.execute('''
          CREATE TABLE blobs (
            user_id      INTEGER NOT NULL REFERENCES users (id) ON DELETE CASCADE,
            track_id     TEXT NOT NULL,
            size         INTEGER NOT NULL,
            content_type TEXT NOT NULL,
            data         BLOB NOT NULL,
            created_at   TEXT NOT NULL,
            PRIMARY KEY (user_id, track_id)
          )
        ''');
      }
      _db.execute('PRAGMA user_version = $_schemaVersion');
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  // ------------------------------------------------------------------ users

  User createUser(
    String username, {
    required String password,
    int quotaBytes = 0,
    bool isAdmin = false,
  }) {
    final trimmed = username.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError('Username cannot be empty');
    }
    if (password.length < 8) {
      throw ArgumentError('Password must be at least 8 characters');
    }

    _db.execute(
      'INSERT INTO users (username, password_hash, quota_bytes, is_admin, '
      'created_at) VALUES (?, ?, ?, ?, ?)',
      [
        trimmed,
        Passwords.hash(password),
        quotaBytes,
        isAdmin ? 1 : 0,
        DateTime.now().toUtc().toIso8601String(),
      ],
    );
    return userByName(trimmed)!;
  }

  User? userByName(String username) {
    final rows = _db.select(
      'SELECT id, username, quota_bytes, is_admin FROM users '
      'WHERE username = ? COLLATE NOCASE',
      [username.trim()],
    );
    return rows.isEmpty ? null : _toUser(rows.first);
  }

  User? userById(int id) {
    final rows = _db.select(
      'SELECT id, username, quota_bytes, is_admin FROM users WHERE id = ?',
      [id],
    );
    return rows.isEmpty ? null : _toUser(rows.first);
  }

  List<User> allUsers() => [
        for (final row in _db.select(
          'SELECT id, username, quota_bytes, is_admin FROM users '
          'ORDER BY username',
        ))
          _toUser(row),
      ];

  void setPassword(String username, String password) {
    if (password.length < 8) {
      throw ArgumentError('Password must be at least 8 characters');
    }
    _db.execute(
      'UPDATE users SET password_hash = ? WHERE username = ? COLLATE NOCASE',
      [Passwords.hash(password), username.trim()],
    );
    // Signing out everywhere is the point of changing a password.
    _db.execute(
      'DELETE FROM tokens WHERE user_id = '
      '(SELECT id FROM users WHERE username = ? COLLATE NOCASE)',
      [username.trim()],
    );
  }

  void setQuota(String username, int bytes) => _db.execute(
        'UPDATE users SET quota_bytes = ? WHERE username = ? COLLATE NOCASE',
        [bytes, username.trim()],
      );

  void deleteUser(String username) => _db.execute(
        'DELETE FROM users WHERE username = ? COLLATE NOCASE',
        [username.trim()],
      );

  static User _toUser(Row row) => User(
        id: row['id']! as int,
        username: row['username']! as String,
        quotaBytes: row['quota_bytes']! as int,
        isAdmin: (row['is_admin']! as int) != 0,
      );

  /// Verifies credentials.
  ///
  /// Always runs a hash comparison, even for an unknown username, so response
  /// time does not reveal which accounts exist.
  User? authenticate(String username, String password) {
    final rows = _db.select(
      'SELECT id, username, password_hash, quota_bytes, is_admin FROM users '
      'WHERE username = ? COLLATE NOCASE',
      [username.trim()],
    );

    if (rows.isEmpty) {
      // Dummy verification against a real-shaped hash to keep timing flat.
      Passwords.verify(password, _dummyHash);
      return null;
    }

    final row = rows.first;
    if (!Passwords.verify(password, row['password_hash']! as String)) {
      return null;
    }
    return _toUser(row);
  }

  /// A valid PBKDF2 record used only to burn the same time on unknown users.
  static final String _dummyHash = Passwords.hash('unused-placeholder');

  // ------------------------------------------------------- login throttling

  void recordLoginFailure(String username) {
    _db.execute(
      'INSERT INTO login_failures (username, at) VALUES (?, ?)',
      [username.trim(), DateTime.now().toUtc().toIso8601String()],
    );
  }

  /// Recent failures for [username], used to lock out brute force attempts.
  int recentLoginFailures(String username, {Duration window = const Duration(minutes: 15)}) {
    final since = DateTime.now().toUtc().subtract(window).toIso8601String();
    final rows = _db.select(
      'SELECT COUNT(*) AS n FROM login_failures '
      'WHERE username = ? COLLATE NOCASE AND at > ?',
      [username.trim(), since],
    );
    return rows.first['n']! as int;
  }

  void clearLoginFailures(String username) => _db.execute(
        'DELETE FROM login_failures WHERE username = ? COLLATE NOCASE',
        [username.trim()],
      );

  // ----------------------------------------------------------------- tokens

  String issueToken({
    required int userId,
    required String deviceId,
    required String deviceName,
    required Duration lifetime,
  }) {
    final token = Passwords.newToken();
    final now = DateTime.now().toUtc();

    // One session per device: signing in again replaces the old token rather
    // than accumulating them.
    _db.execute(
      'DELETE FROM tokens WHERE user_id = ? AND device_id = ?',
      [userId, deviceId],
    );

    _db.execute(
      'INSERT INTO tokens (token_hash, user_id, device_id, device_name, '
      'created_at, expires_at, last_seen_at) VALUES (?, ?, ?, ?, ?, ?, ?)',
      [
        Passwords.hashToken(token),
        userId,
        deviceId,
        deviceName,
        now.toIso8601String(),
        now.add(lifetime).toIso8601String(),
        now.toIso8601String(),
      ],
    );
    return token;
  }

  /// Resolves a bearer token to a user, or null when invalid or expired.
  User? userForToken(String token) {
    final rows = _db.select(
      'SELECT user_id, expires_at FROM tokens WHERE token_hash = ?',
      [Passwords.hashToken(token)],
    );
    if (rows.isEmpty) return null;

    final expiresAt = DateTime.parse(rows.first['expires_at']! as String);
    if (DateTime.now().toUtc().isAfter(expiresAt)) {
      revokeToken(token);
      return null;
    }

    _db.execute(
      'UPDATE tokens SET last_seen_at = ? WHERE token_hash = ?',
      [
        DateTime.now().toUtc().toIso8601String(),
        Passwords.hashToken(token),
      ],
    );
    return userById(rows.first['user_id']! as int);
  }

  void revokeToken(String token) => _db.execute(
        'DELETE FROM tokens WHERE token_hash = ?',
        [Passwords.hashToken(token)],
      );

  int purgeExpiredTokens() {
    _db.execute(
      'DELETE FROM tokens WHERE expires_at < ?',
      [DateTime.now().toUtc().toIso8601String()],
    );
    return _db.updatedRows;
  }

  // ------------------------------------------------------------------- sync

  /// Applies a client push and returns the new cursor.
  ///
  /// Conflicts are resolved with the same [SyncMerge] rules the client uses,
  /// so both sides always converge on the same answer.
  int applyPush(int userId, SyncPush push) {
    var seq = _currentSeq(userId);

    _db.execute('BEGIN');
    try {
      for (final track in push.tracks) {
        final existing = _readTrack(userId, track.id);
        final winner =
            existing == null ? track : SyncMerge.track(existing, track);
        seq++;
        _db.execute(
          'INSERT INTO tracks (user_id, id, payload, updated_at, seq) '
          'VALUES (?, ?, ?, ?, ?) '
          'ON CONFLICT (user_id, id) DO UPDATE SET '
          'payload = excluded.payload, updated_at = excluded.updated_at, '
          'seq = excluded.seq',
          [
            userId,
            winner.id,
            jsonEncode(winner.toSyncJson()),
            winner.updatedAt.toIso8601String(),
            seq,
          ],
        );
      }

      for (final playlist in push.playlists) {
        final existing = _readPlaylist(userId, playlist.id);
        final winner = existing == null
            ? playlist
            : SyncMerge.playlist(existing, playlist);
        seq++;
        _db.execute(
          'INSERT INTO playlists (user_id, id, payload, updated_at, seq) '
          'VALUES (?, ?, ?, ?, ?) '
          'ON CONFLICT (user_id, id) DO UPDATE SET '
          'payload = excluded.payload, updated_at = excluded.updated_at, '
          'seq = excluded.seq',
          [
            userId,
            winner.id,
            jsonEncode(winner.toSyncJson()),
            winner.updatedAt.toIso8601String(),
            seq,
          ],
        );
      }

      _db.execute('UPDATE users SET seq = ? WHERE id = ?', [seq, userId]);
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }

    return seq;
  }

  /// Everything changed after [cursor].
  SyncPull readSince(int userId, int cursor) {
    final trackRows = _db.select(
      'SELECT payload, seq FROM tracks WHERE user_id = ? AND seq > ? '
      'ORDER BY seq LIMIT ?',
      [userId, cursor, syncPageSize],
    );
    final playlistRows = _db.select(
      'SELECT payload, seq FROM playlists WHERE user_id = ? AND seq > ? '
      'ORDER BY seq LIMIT ?',
      [userId, cursor, syncPageSize],
    );

    var highest = cursor;
    final tracks = <Track>[];
    for (final row in trackRows) {
      tracks.add(
        Track.fromSyncJson(
          (jsonDecode(row['payload']! as String) as Map).cast<String, Object?>(),
        ),
      );
      final seq = row['seq']! as int;
      if (seq > highest) highest = seq;
    }

    final playlists = <Playlist>[];
    for (final row in playlistRows) {
      playlists.add(
        Playlist.fromSyncJson(
          (jsonDecode(row['payload']! as String) as Map).cast<String, Object?>(),
        ),
      );
      final seq = row['seq']! as int;
      if (seq > highest) highest = seq;
    }

    final hasMore = trackRows.length == syncPageSize ||
        playlistRows.length == syncPageSize;

    return SyncPull(
      cursor: highest.toString(),
      serverTime: DateTime.now().toUtc(),
      tracks: tracks,
      playlists: playlists,
      hasMore: hasMore,
    );
  }

  int _currentSeq(int userId) {
    final rows = _db.select('SELECT seq FROM users WHERE id = ?', [userId]);
    return rows.isEmpty ? 0 : rows.first['seq']! as int;
  }

  Track? _readTrack(int userId, String id) {
    final rows = _db.select(
      'SELECT payload FROM tracks WHERE user_id = ? AND id = ?',
      [userId, id],
    );
    if (rows.isEmpty) return null;
    return Track.fromSyncJson(
      (jsonDecode(rows.first['payload']! as String) as Map)
          .cast<String, Object?>(),
    );
  }

  Playlist? _readPlaylist(int userId, String id) {
    final rows = _db.select(
      'SELECT payload FROM playlists WHERE user_id = ? AND id = ?',
      [userId, id],
    );
    if (rows.isEmpty) return null;
    return Playlist.fromSyncJson(
      (jsonDecode(rows.first['payload']! as String) as Map)
          .cast<String, Object?>(),
    );
  }

  ({int tracks, int playlists}) countsFor(int userId) => (
        tracks: _db
            .select('SELECT COUNT(*) AS n FROM tracks WHERE user_id = ?',
                [userId],).first['n']! as int,
        playlists: _db
            .select('SELECT COUNT(*) AS n FROM playlists WHERE user_id = ?',
                [userId],).first['n']! as int,
      );

  // ------------------------------------------------------------------ blobs

  int blobBytesUsed(int userId) {
    final rows = _db.select(
      'SELECT COALESCE(SUM(size), 0) AS n FROM blobs WHERE user_id = ?',
      [userId],
    );
    return rows.first['n']! as int;
  }

  /// Stores a small user-supplied file.
  ///
  /// Throws [SyncFailure] when it would exceed the account's quota, which is
  /// what keeps a 2 GB VPS from filling up.
  void putBlob({
    required int userId,
    required String trackId,
    required Uint8List data,
    required String contentType,
    required int quotaBytes,
  }) {
    final used = blobBytesUsed(userId);
    final existing = _db.select(
      'SELECT size FROM blobs WHERE user_id = ? AND track_id = ?',
      [userId, trackId],
    );
    final replacing = existing.isEmpty ? 0 : existing.first['size']! as int;

    if (used - replacing + data.length > quotaBytes) {
      throw SyncFailure.quotaExceeded(
        usedBytes: used,
        limitBytes: quotaBytes,
      );
    }

    _db.execute(
      'INSERT INTO blobs (user_id, track_id, size, content_type, data, '
      'created_at) VALUES (?, ?, ?, ?, ?, ?) '
      'ON CONFLICT (user_id, track_id) DO UPDATE SET '
      'size = excluded.size, content_type = excluded.content_type, '
      'data = excluded.data, created_at = excluded.created_at',
      [
        userId,
        trackId,
        data.length,
        contentType,
        data,
        DateTime.now().toUtc().toIso8601String(),
      ],
    );
  }

  ({Uint8List data, String contentType})? getBlob(int userId, String trackId) {
    final rows = _db.select(
      'SELECT data, content_type FROM blobs WHERE user_id = ? AND track_id = ?',
      [userId, trackId],
    );
    if (rows.isEmpty) return null;
    return (
      data: rows.first['data']! as Uint8List,
      contentType: rows.first['content_type']! as String,
    );
  }

  void deleteBlob(int userId, String trackId) => _db.execute(
        'DELETE FROM blobs WHERE user_id = ? AND track_id = ?',
        [userId, trackId],
      );

  void close() => _db.dispose();
}
