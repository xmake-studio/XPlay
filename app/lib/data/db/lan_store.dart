import 'dart:convert';

import 'package:xplay_core/xplay_core.dart';

import 'app_database.dart';

/// One peer's record of the last exchange with us.
class LanPeerState {
  const LanPeerState({
    required this.deviceId,
    required this.deviceName,
    required this.syncedSeq,
    this.pushedBefore,
    this.lastSyncedAt,
    this.lastError = '',
  });

  final String deviceId;
  final String deviceName;

  /// The journal sequence this peer has consumed everything up to.
  final int syncedSeq;

  /// Rows updated on or before this moment were already handed to the peer.
  /// Later changes are sent; earlier ones are not re-sent. Null when nothing
  /// has been sent to this peer yet.
  final DateTime? pushedBefore;

  final DateTime? lastSyncedAt;
  final String lastError;
}

/// A device the user paired this one with.
class LanPairedDevice {
  const LanPairedDevice({
    required this.deviceId,
    required this.deviceName,
    required this.secret,
  });

  final String deviceId;
  final String deviceName;

  /// Signs every request between the two devices. Never logged or exported.
  final String secret;
}

/// One page out of the journal, ordered by sequence.
class LanJournalPage {
  const LanJournalPage({
    required this.tracks,
    required this.playlists,
    required this.cursor,
    required this.hasMore,
  });

  final List<Track> tracks;
  final List<Playlist> playlists;

  /// Sequence of the last row in the page, or the requested start when empty.
  final int cursor;

  /// True when the journal holds more rows past [cursor].
  final bool hasMore;
}

/// Owns every LAN sync table: the journals, the sequence counter and the
/// per-peer state.
///
/// The journal is a local mirror of "everything that changed here", with a
/// monotonic sequence per change, which gives peers the same incremental
/// cursor the hosted server uses. It deliberately outlives the rows it
/// refers to — a tombstone has no row behind it — so the tables carry no
/// foreign keys.
class LanStore {
  LanStore(AppDatabase database) : _db = database;

  /// Rows per journal page. Large enough that a fresh first sync of a real
  /// library usually fits in one round trip, small enough to keep a response
  /// bounded.
  static const int pageSize = 500;

  final AppDatabase _db;

  // ------------------------------------------------------------ journaling

  /// Records [known] in the track journal, returning whether that changed the
  /// journal — only real changes bump the sequence, which is what keeps two
  /// peers from trading the same row forever.
  bool journalTrack(Track known) {
    final encoded = jsonEncode(known.toSyncJson());
    final rows = _db.raw
        .select('SELECT payload FROM lan_journal_tracks WHERE id = ?', [known.id]);
    if (rows.isEmpty) {
      _writeJournalRow(
        'lan_journal_tracks',
        known.id,
        encoded,
        known.updatedAt,
      );
      return true;
    }

    final existingPayload = rows.first['payload'] as String;
    if (existingPayload == encoded) return false;

    // The journal may hold an older or newer version of the same row; merge
    // rather than overwrite so a late-arriving stale change cannot clobber a
    // fresh one.
    final existing = Track.fromSyncJson(_decodePayload(existingPayload));
    final merged = SyncMerge.track(existing, known);
    final mergedEncoded = jsonEncode(merged.toSyncJson());
    if (mergedEncoded == existingPayload) return false;
    _writeJournalRow('lan_journal_tracks', known.id, mergedEncoded, merged.updatedAt);
    return true;
  }

  /// The playlist counterpart of [journalTrack].
  bool journalPlaylist(Playlist known) {
    final encoded = jsonEncode(known.toSyncJson());
    final rows = _db.raw
        .select('SELECT payload FROM lan_journal_playlists WHERE id = ?', [known.id]);
    if (rows.isEmpty) {
      _writeJournalRow(
        'lan_journal_playlists',
        known.id,
        encoded,
        known.updatedAt,
      );
      return true;
    }

    final existingPayload = rows.first['payload'] as String;
    if (existingPayload == encoded) return false;

    final existing = Playlist.fromSyncJson(_decodePayload(existingPayload));
    final merged = SyncMerge.playlist(existing, known);
    final mergedEncoded = jsonEncode(merged.toSyncJson());
    if (mergedEncoded == existingPayload) return false;
    _writeJournalRow(
      'lan_journal_playlists',
      known.id,
      mergedEncoded,
      merged.updatedAt,
    );
    return true;
  }

  /// Journal rows after [afterSeq], ordered by sequence, capped at
  /// [pageSize]. This is what a peer's cursor advances through.
  LanJournalPage page(int afterSeq) {
    final rows = _db.raw.select(
      '''
      SELECT 't' AS kind, payload, seq FROM lan_journal_tracks WHERE seq > ?
      UNION ALL
      SELECT 'p' AS kind, payload, seq FROM lan_journal_playlists WHERE seq > ?
      ORDER BY seq
      LIMIT ?
      ''',
      [afterSeq, afterSeq, pageSize + 1],
    );

    final hasMore = rows.length > pageSize;
    final tracks = <Track>[];
    final playlists = <Playlist>[];
    var cursor = afterSeq;
    for (final row in rows.take(pageSize)) {
      cursor = row['seq'] as int;
      final payload = _decodePayload(row['payload'] as String);
      if (row['kind'] == 't') {
        tracks.add(Track.fromSyncJson(payload));
      } else {
        playlists.add(Playlist.fromSyncJson(payload));
      }
    }
    return LanJournalPage(
      tracks: tracks,
      playlists: playlists,
      cursor: cursor,
      hasMore: hasMore,
    );
  }

  /// Highest sequence currently in either journal.
  int latestSeq() {
    final rows = _db.raw.select(
      '''
      SELECT MAX(seq) AS s FROM (
        SELECT seq FROM lan_journal_tracks
        UNION ALL
        SELECT seq FROM lan_journal_playlists
      )
      ''',
    );
    final value = rows.first['s'];
    return value == null ? 0 : (value as int);
  }

  void _writeJournalRow(String table, String id, String payload, DateTime updatedAt) {
    final seq = _nextSeq();
    _db.raw.execute(
      'INSERT INTO $table (id, payload, updated_at, seq) VALUES (?, ?, ?, ?) '
      'ON CONFLICT(id) DO UPDATE SET payload = excluded.payload, '
      'updated_at = excluded.updated_at, seq = excluded.seq',
      [id, payload, sqlTime(updatedAt), seq],
    );
  }

  /// Allocates the next journal sequence. The counter row is inserted lazily,
  /// so a fresh install starts at 1 without any migration backfill.
  int _nextSeq() {
    _db.raw.execute(
      'INSERT INTO lan_counter (id, seq) VALUES (1, 0) ON CONFLICT(id) DO NOTHING',
    );
    _db.raw.execute('UPDATE lan_counter SET seq = seq + 1 WHERE id = 1');
    final rows = _db.raw.select('SELECT seq FROM lan_counter WHERE id = 1');
    return rows.first['seq'] as int;
  }

  // --------------------------------------------------------------- pairing

  List<LanPairedDevice> pairedDevices() => [
        for (final row in _db.raw.select(
          'SELECT device_id, device_name, secret FROM lan_paired_devices '
          'ORDER BY device_name, device_id',
        ))
          LanPairedDevice(
            deviceId: row['device_id'] as String,
            deviceName: row['device_name'] as String,
            secret: row['secret'] as String,
          ),
      ];

  /// Remembers a pairing, replacing an earlier one with the same device.
  ///
  /// Progress with it is forgotten, so the first exchange covers everything:
  /// either side may have been reset since they last met.
  void savePairing(LanPairedDevice device) => _db.transaction(() {
        _db.raw.execute(
          'INSERT OR REPLACE INTO lan_paired_devices '
          '(device_id, device_name, secret, paired_at) VALUES (?, ?, ?, ?)',
          [
            device.deviceId,
            device.deviceName,
            device.secret,
            sqlTime(DateTime.now().toUtc()),
          ],
        );
        _forgetPeerState(device.deviceId);
      });

  void removePairing(String deviceId) => _db.transaction(() {
        _db.raw.execute(
          'DELETE FROM lan_paired_devices WHERE device_id = ?',
          [deviceId],
        );
        _forgetPeerState(deviceId);
      });

  void renamePairing(String deviceId, String deviceName) => _db.raw.execute(
        'UPDATE lan_paired_devices SET device_name = ? WHERE device_id = ?',
        [deviceName, deviceId],
      );

  void _forgetPeerState(String deviceId) => _db.raw
      .execute('DELETE FROM lan_peer_state WHERE device_id = ?', [deviceId]);

  // ------------------------------------------------------------ peer state

  LanPeerState? peerState(String deviceId) {
    final rows = _db.raw.select(
      '''
      SELECT device_id, device_name, synced_seq, pushed_before, last_synced_at, last_error
      FROM lan_peer_state WHERE device_id = ?
      ''',
      [deviceId],
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    return LanPeerState(
      deviceId: row['device_id'] as String,
      deviceName: row['device_name'] as String,
      syncedSeq: row['synced_seq'] as int,
      pushedBefore: _parseTime(row['pushed_before'] as String?),
      lastSyncedAt: _parseTime(row['last_synced_at'] as String?),
      lastError: row['last_error'] as String? ?? '',
    );
  }

  List<LanPeerState> peerStates() {
    final rows = _db.raw.select(
      '''
      SELECT device_id, device_name, synced_seq, pushed_before, last_synced_at, last_error
      FROM lan_peer_state ORDER BY device_name
      ''',
    );
    return [
      for (final row in rows)
        LanPeerState(
          deviceId: row['device_id'] as String,
          deviceName: row['device_name'] as String,
          syncedSeq: row['synced_seq'] as int,
          pushedBefore: _parseTime(row['pushed_before'] as String?),
          lastSyncedAt: _parseTime(row['last_synced_at'] as String?),
          lastError: row['last_error'] as String? ?? '',
        ),
    ];
  }

  /// Records a finished, successful exchange.
  void writePeerState({
    required String deviceId,
    required String deviceName,
    required int syncedSeq,
    DateTime? pushedBefore,
    required DateTime lastSyncedAt,
  }) {
    _db.raw.execute(
      '''
      INSERT INTO lan_peer_state (device_id, device_name, synced_seq, pushed_before, last_synced_at)
      VALUES (?, ?, ?, ?, ?)
      ON CONFLICT(device_id) DO UPDATE SET
        device_name = excluded.device_name,
        synced_seq = excluded.synced_seq,
        pushed_before = excluded.pushed_before,
        last_synced_at = excluded.last_synced_at,
        last_error = ''
      ''',
      [
        deviceId,
        deviceName,
        syncedSeq,
        pushedBefore == null ? null : sqlTime(pushedBefore),
        sqlTime(lastSyncedAt),
      ],
    );
  }

  /// Records a failed exchange without disturbing the progress already made:
  /// the cursor and watermark stay where they were, so the next attempt picks
  /// up exactly where this one stopped.
  void recordPeerError(String deviceId, String deviceName, String error) {
    _db.raw.execute(
      '''
      INSERT INTO lan_peer_state (device_id, device_name, synced_seq, last_error)
      VALUES (?, ?, 0, ?)
      ON CONFLICT(device_id) DO UPDATE SET
        device_name = excluded.device_name,
        last_error = excluded.last_error
      ''',
      [deviceId, deviceName, error],
    );
  }

  static DateTime? _parseTime(String? value) {
    if (value == null || value.isEmpty) return null;
    return DateTime.tryParse(value);
  }

  static Map<String, Object?> _decodePayload(String payload) =>
      (jsonDecode(payload) as Map).cast<String, Object?>();
}