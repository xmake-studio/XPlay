import 'package:meta/meta.dart';

import 'playlist.dart';
import 'track.dart';

/// Bumped whenever the wire format changes incompatibly. The server rejects a
/// mismatched client with a clear message rather than corrupting a library.
const String syncProtocolVersion = '1';

/// What the client sends to `POST /v1/auth/login`.
@immutable
class LoginRequest {
  const LoginRequest({
    required this.username,
    required this.password,
    required this.deviceId,
    required this.deviceName,
  });

  final String username;
  final String password;

  /// Stable per-install identifier, so the server can skip echoing a device's
  /// own changes back to it.
  final String deviceId;

  /// Human-readable, shown in the server's session list.
  final String deviceName;

  Map<String, Object?> toJson() => {
        'username': username,
        'password': password,
        'deviceId': deviceId,
        'deviceName': deviceName,
        'protocol': syncProtocolVersion,
      };

  static LoginRequest fromJson(Map<String, Object?> json) => LoginRequest(
        username: json['username']! as String,
        password: json['password']! as String,
        deviceId: json['deviceId']! as String,
        deviceName: json['deviceName'] as String? ?? 'Unknown device',
      );
}

/// Server response to a successful login.
@immutable
class LoginResponse {
  const LoginResponse({
    required this.token,
    required this.expiresAt,
    required this.serverVersion,
    required this.protocol,
    required this.quotaBytes,
    required this.usedBytes,
  });

  /// Bearer token for subsequent requests.
  final String token;
  final DateTime expiresAt;
  final String serverVersion;
  final String protocol;

  /// Blob storage budget for uploaded audio, in bytes. Zero disables uploads.
  final int quotaBytes;
  final int usedBytes;

  int get freeBytes => (quotaBytes - usedBytes).clamp(0, quotaBytes);

  Map<String, Object?> toJson() => {
        'token': token,
        'expiresAt': expiresAt.toUtc().toIso8601String(),
        'serverVersion': serverVersion,
        'protocol': protocol,
        'quotaBytes': quotaBytes,
        'usedBytes': usedBytes,
      };

  static LoginResponse fromJson(Map<String, Object?> json) => LoginResponse(
        token: json['token']! as String,
        expiresAt: DateTime.parse(json['expiresAt']! as String).toUtc(),
        serverVersion: json['serverVersion'] as String? ?? 'unknown',
        protocol: json['protocol'] as String? ?? syncProtocolVersion,
        quotaBytes: (json['quotaBytes'] as num?)?.toInt() ?? 0,
        usedBytes: (json['usedBytes'] as num?)?.toInt() ?? 0,
      );
}

/// Everything the client changed since its last successful sync.
@immutable
class SyncPush {
  const SyncPush({
    required this.deviceId,
    required this.cursor,
    this.tracks = const [],
    this.playlists = const [],
  });

  final String deviceId;

  /// The last cursor this client received, or null on first sync.
  final String? cursor;

  final List<Track> tracks;
  final List<Playlist> playlists;

  bool get isEmpty => tracks.isEmpty && playlists.isEmpty;

  Map<String, Object?> toJson() => {
        'deviceId': deviceId,
        if (cursor != null) 'cursor': cursor,
        'tracks': [for (final track in tracks) track.toSyncJson()],
        'playlists': [for (final playlist in playlists) playlist.toSyncJson()],
      };

  static SyncPush fromJson(Map<String, Object?> json) => SyncPush(
        deviceId: json['deviceId']! as String,
        cursor: json['cursor'] as String?,
        tracks: [
          for (final raw in (json['tracks'] as List<Object?>? ?? const []))
            Track.fromSyncJson((raw! as Map).cast<String, Object?>()),
        ],
        playlists: [
          for (final raw in (json['playlists'] as List<Object?>? ?? const []))
            Playlist.fromSyncJson((raw! as Map).cast<String, Object?>()),
        ],
      );
}

/// Everything that changed on the server since the client's cursor.
@immutable
class SyncPull {
  const SyncPull({
    required this.cursor,
    required this.serverTime,
    this.tracks = const [],
    this.playlists = const [],
    this.hasMore = false,
  });

  /// Opaque cursor to send back next time.
  final String cursor;

  final DateTime serverTime;
  final List<Track> tracks;
  final List<Playlist> playlists;

  /// True when the server truncated the page and the client should sync again
  /// immediately with the new cursor.
  final bool hasMore;

  bool get isEmpty => tracks.isEmpty && playlists.isEmpty;

  Map<String, Object?> toJson() => {
        'cursor': cursor,
        'serverTime': serverTime.toUtc().toIso8601String(),
        'tracks': [for (final track in tracks) track.toSyncJson()],
        'playlists': [for (final playlist in playlists) playlist.toSyncJson()],
        'hasMore': hasMore,
      };

  static SyncPull fromJson(Map<String, Object?> json) => SyncPull(
        cursor: json['cursor']! as String,
        serverTime: DateTime.parse(json['serverTime']! as String).toUtc(),
        tracks: [
          for (final raw in (json['tracks'] as List<Object?>? ?? const []))
            Track.fromSyncJson((raw! as Map).cast<String, Object?>()),
        ],
        playlists: [
          for (final raw in (json['playlists'] as List<Object?>? ?? const []))
            Playlist.fromSyncJson((raw! as Map).cast<String, Object?>()),
        ],
        hasMore: json['hasMore'] as bool? ?? false,
      );
}

/// Conflict resolution, shared by client and server so both sides agree.
///
/// Last writer wins on [Track.updatedAt], with two deliberate exceptions:
///  - a tombstone always beats a non-tombstone of the same timestamp, so a
///    delete is never silently undone by a concurrent edit;
///  - [Track.playCount] takes the maximum rather than the winner's value, so
///    listening on two devices adds up instead of one device clobbering the
///    other.
abstract final class SyncMerge {
  static Track track(Track local, Track remote) {
    assert(local.id == remote.id, 'merging different tracks');
    final mergedPlayCount =
        local.playCount > remote.playCount ? local.playCount : remote.playCount;
    final mergedLastPlayed = _laterOf(local.lastPlayedAt, remote.lastPlayedAt);

    final winner = _pickWinner(
      local: local,
      remote: remote,
      localAt: local.updatedAt,
      remoteAt: remote.updatedAt,
      localDeleted: local.deleted,
      remoteDeleted: remote.deleted,
    );

    // Only explicit star changes can undo a star. Legacy rows have no
    // such clock, so keep a star on either side until an explicit edit.
    final changed = _laterOf(local.favoriteChangedAt, remote.favoriteChangedAt);
    final favorite =
        (local.favoriteChangedAt == changed && local.favorite) ||
        (remote.favoriteChangedAt == changed && remote.favorite);
    return winner.copyWith(
      favorite: favorite,
      favoriteChangedAt: changed,
      playCount: mergedPlayCount,
      lastPlayedAt: mergedLastPlayed,
      updatedAt: winner.updatedAt,
    );
  }

  static Playlist playlist(Playlist local, Playlist remote) {
    assert(local.id == remote.id, 'merging different playlists');
    final winner = _pickWinner(
      local: local,
      remote: remote,
      localAt: local.updatedAt,
      remoteAt: remote.updatedAt,
      localDeleted: local.deleted,
      remoteDeleted: remote.deleted,
    );
    // A client from before the dates existed sends none. Its edit wins, and
    // the dates this side knows are kept.
    if (!identical(winner, remote)) return winner;
    final known = {
      for (final id in remote.trackIds)
        if (!remote.addedDates.containsKey(id))
          if (local.addedDates[id] case final date?) id: date,
    };
    if (known.isEmpty) return winner;
    return remote.copyWith(
      addedDates: {...known, ...remote.addedDates},
      updatedAt: remote.updatedAt,
    );
  }

  static T _pickWinner<T>({
    required T local,
    required T remote,
    required DateTime localAt,
    required DateTime remoteAt,
    required bool localDeleted,
    required bool remoteDeleted,
  }) {
    if (localAt.isAfter(remoteAt)) return local;
    if (remoteAt.isAfter(localAt)) return remote;
    // Identical timestamps: a delete wins, otherwise prefer remote so all
    // clients converge on the same value.
    if (localDeleted && !remoteDeleted) return local;
    return remote;
  }

  static DateTime? _laterOf(DateTime? a, DateTime? b) {
    if (a == null) return b;
    if (b == null) return a;
    return a.isAfter(b) ? a : b;
  }
}
