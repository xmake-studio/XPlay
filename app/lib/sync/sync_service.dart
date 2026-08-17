import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:xplay_core/xplay_core.dart';

import '../core/app_log.dart';
import '../data/db/app_database.dart';
import '../data/db/playlist_dao.dart';
import '../data/db/track_dao.dart';
import '../data/settings/settings_controller.dart';

/// Where the sync process currently is.
enum SyncPhase { idle, connecting, pushing, pulling, done, failed }

@immutable
class SyncStatus {
  const SyncStatus({
    this.phase = SyncPhase.idle,
    this.pushed = 0,
    this.pulled = 0,
    this.queued = 0,
    this.lastSyncedAt,
    this.failure,
  });

  final SyncPhase phase;
  final int pushed;
  final int pulled;

  /// Downloads the pull started, for songs that arrived without their audio.
  final int queued;

  final DateTime? lastSyncedAt;
  final XPlayFailure? failure;

  bool get isRunning =>
      phase == SyncPhase.connecting ||
      phase == SyncPhase.pushing ||
      phase == SyncPhase.pulling;
}

/// Talks to the self-hosted sync server.
///
/// Only metadata travels: the track list, its details and the source links.
/// Audio files stay on each device, which is what lets a library far larger
/// than the server's disk sync happily through a 2 GB VPS.
class SyncService extends ChangeNotifier {
  SyncService({
    required AppDatabase database,
    required TrackDao tracks,
    required PlaylistDao playlists,
    required SettingsController settings,
    http.Client? client,
  })  : _database = database,
        _tracks = tracks,
        _playlists = playlists,
        _settings = settings,
        _client = client ?? http.Client();

  final AppDatabase _database;
  final TrackDao _tracks;
  final PlaylistDao _playlists;
  final SettingsController _settings;
  final http.Client _client;

  /// Told which tracks a pull brought in, so their audio can be fetched.
  ///
  /// A pull carries metadata only — that is what lets a library larger than the
  /// server's disk sync through it — so a song added on another device arrives
  /// here named and silent. Nothing downloaded it: the queue was only ever fed
  /// by an import or by the user picking tracks, which meant syncing a phone
  /// against a desktop produced a library of rows that would not play.
  ///
  /// A callback rather than a download queue held here, so this class keeps
  /// knowing nothing but the protocol. Wired in [AppServices]; answers with how
  /// many downloads it started.
  int Function(List<String> trackIds)? onTracksArrived;

  static const String _tag = 'sync';
  static const Duration _timeout = Duration(seconds: 30);
  static const String _cursorKey = 'cursor';

  SyncStatus _status = const SyncStatus();

  SyncStatus get status => _status;

  void _setStatus(SyncStatus status) {
    _status = status;
    notifyListeners();
  }

  // ------------------------------------------------------------------ auth

  /// Signs in and stores the returned token.
  ///
  /// Refuses to send a password over plain http unless the user has explicitly
  /// allowed it for a network they trust. Sending credentials in clear text by
  /// default would be indefensible, and a silent downgrade is worse than a
  /// clear refusal.
  Future<void> signIn({
    required String serverUrl,
    required String username,
    required String password,
  }) async {
    final base = _normaliseUrl(serverUrl);

    if (base.scheme != 'https' && !_settings.value.allowInsecureSync) {
      if (!_isLoopback(base.host)) {
        throw SyncFailure.insecureTransport(host: base.host);
      }
    }

    _setStatus(const SyncStatus(phase: SyncPhase.connecting));

    final response = await _post(
      base.replace(path: '${base.path}/v1/auth/login'),
      LoginRequest(
        username: username,
        password: password,
        deviceId: _settings.value.deviceId,
        deviceName: _settings.value.deviceName,
      ).toJson(),
    );

    final login = LoginResponse.fromJson(response);

    if (login.protocol != syncProtocolVersion) {
      throw SyncFailure.versionMismatch(
        serverVersion: login.protocol,
        clientVersion: syncProtocolVersion,
      );
    }

    _settings.update(
      (current) => current.copyWith(
        syncServerUrl: base.toString(),
        syncUsername: username,
        syncToken: login.token,
      ),
    );
    // A token is worth writing to disk immediately.
    _settings.flush();

    log.info(_tag, 'signed in to ${base.host} as $username');
    _setStatus(SyncStatus(phase: SyncPhase.done, lastSyncedAt: _lastSyncedAt));
  }

  Future<void> signOut() async {
    final base = _baseUrl;
    final token = _settings.value.syncToken;

    if (base != null && token != null) {
      try {
        await _post(
          base.replace(path: '${base.path}/v1/auth/logout'),
          const {},
          token: token,
        );
      } on XPlayFailure {
        // Signing out locally matters more than telling the server.
      }
    }

    _settings.update(
      (current) => current.copyWith(syncToken: null),
    );
    _settings.flush();
    _writeCursor(null);
    _setStatus(const SyncStatus());
    log.info(_tag, 'signed out');
  }

  // ------------------------------------------------------------------ sync

  /// Pushes local changes and applies whatever came back.
  ///
  /// Repeats while the server reports more pages, so a first sync of a large
  /// library completes in one call.
  Future<void> synchronise() async {
    final base = _baseUrl;
    final token = _settings.value.syncToken;

    if (base == null) throw AuthFailure.notConfigured();
    if (token == null) throw AuthFailure.sessionExpired();
    if (_status.isRunning) return;

    var pushedTotal = 0;
    var pulledTotal = 0;
    var queuedTotal = 0;

    try {
      var more = true;
      while (more) {
        _setStatus(
          SyncStatus(
            phase: SyncPhase.pushing,
            pushed: pushedTotal,
            pulled: pulledTotal,
            queued: queuedTotal,
          ),
        );

        final dirtyTracks = _tracks.dirty();
        final dirtyPlaylists = _playlists.dirty();

        final push = SyncPush(
          deviceId: _settings.value.deviceId,
          cursor: _readCursor(),
          tracks: dirtyTracks,
          playlists: dirtyPlaylists,
        );

        final response = await _post(
          base.replace(path: '${base.path}/v1/sync'),
          push.toJson(),
          token: token,
        );

        _setStatus(
          SyncStatus(
            phase: SyncPhase.pulling,
            pushed: pushedTotal,
            pulled: pulledTotal,
            queued: queuedTotal,
          ),
        );

        final pull = SyncPull.fromJson(response);

        // The server accepted the push, so those rows are no longer dirty.
        _tracks.clearDirty(dirtyTracks.map((track) => track.id));
        _playlists.clearDirty(dirtyPlaylists.map((p) => p.id));
        pushedTotal += dirtyTracks.length + dirtyPlaylists.length;

        var applied = 0;
        // Ids of the tracks this page actually changed here, for the download
        // queue. Only the changed ones: the server echoes back rows this device
        // pushed itself, and those are already exactly as this device wants
        // them — including any the user has deliberately not downloaded.
        final arrived = <String>[];
        _database.transaction(() {
          for (final track in pull.tracks) {
            if (!_tracks.applyRemote(track)) continue;
            applied++;
            if (!track.deleted) arrived.add(track.id);
          }
          for (final playlist in pull.playlists) {
            if (_playlists.applyRemote(playlist)) applied++;
          }
          // A pulled track carries its star, written straight to the row. Liked
          // Songs is not synced — it is rebuilt from those stars, here.
          if (pull.tracks.isNotEmpty) _playlists.reconcileLiked();
        });
        pulledTotal += applied;

        _writeCursor(pull.cursor);

        // Per page rather than once at the end, and outside the transaction:
        // the first page of a first sync is hundreds of songs, and they can be
        // downloading while the remaining pages are still arriving. Queuing
        // writes rows and starts the runner, neither of which belongs inside an
        // open transaction. Which of these are actually missing is the queue's
        // decision, not this one's.
        final notify = onTracksArrived;
        if (notify != null && arrived.isNotEmpty) {
          queuedTotal += notify(arrived);
        }

        // Keep going while the server is paging, or while this device still
        // has changes the server has not seen.
        more = pull.hasMore ||
            (_tracks.dirty(limit: 1).isNotEmpty && dirtyTracks.isNotEmpty);
      }

      _writeLastSyncedAt(DateTime.now().toUtc());
      _setStatus(
        SyncStatus(
          phase: SyncPhase.done,
          pushed: pushedTotal,
          pulled: pulledTotal,
          queued: queuedTotal,
          lastSyncedAt: _lastSyncedAt,
        ),
      );
      log.info(
        _tag,
        'sync complete: pushed $pushedTotal, pulled $pulledTotal, '
        'queued $queuedTotal for download',
      );
    } on XPlayFailure catch (failure) {
      log.failure(_tag, failure);
      _setStatus(
        SyncStatus(
          phase: SyncPhase.failed,
          pushed: pushedTotal,
          pulled: pulledTotal,
          queued: queuedTotal,
          lastSyncedAt: _lastSyncedAt,
          failure: failure,
        ),
      );
      rethrow;
    }
  }

  // --------------------------------------------------------------- plumbing

  Uri? get _baseUrl {
    final raw = _settings.value.syncServerUrl;
    if (raw == null || raw.isEmpty) return null;
    return Uri.tryParse(raw);
  }

  /// Normalises what the user typed into a usable base URL.
  ///
  /// Accepts `example.com`, `example.com:8080` and full URLs, and strips any
  /// trailing slash so path joining never produces a double slash.
  static Uri _normaliseUrl(String input) {
    var text = input.trim();
    if (text.isEmpty) {
      throw const ValidationFailure(
        field: 'Server address',
        problem: 'is empty',
      );
    }
    if (!text.contains('://')) text = 'https://$text';

    final uri = Uri.tryParse(text);
    if (uri == null || uri.host.isEmpty) {
      throw const ValidationFailure(
        field: 'Server address',
        problem: 'is not a valid address',
        hint: 'Use something like https://music.example.com',
      );
    }

    final path = uri.path.endsWith('/')
        ? uri.path.substring(0, uri.path.length - 1)
        : uri.path;
    return uri.replace(path: path);
  }

  static bool _isLoopback(String host) =>
      host == 'localhost' || host == '127.0.0.1' || host == '::1';

  Future<Map<String, Object?>> _post(
    Uri url,
    Map<String, Object?> body, {
    String? token,
  }) async {
    try {
      final response = await _client
          .post(
            url,
            headers: {
              'content-type': 'application/json',
              if (token != null) 'authorization': 'Bearer $token',
            },
            body: jsonEncode(body),
          )
          .timeout(_timeout);

      final decoded = response.body.isEmpty
          ? const <String, Object?>{}
          : jsonDecode(response.body);

      final json = decoded is Map
          ? decoded.cast<String, Object?>()
          : const <String, Object?>{};

      if (response.statusCode >= 400) {
        throw _translate(response.statusCode, json, url.host);
      }
      return json;
    } on XPlayFailure {
      rethrow;
    } on SocketException catch (error, stackTrace) {
      log.error(_tag, 'could not reach ${url.host}', error, stackTrace);
      throw SyncFailure.unreachable(host: url.host);
    } on FormatException catch (error, stackTrace) {
      log.error(_tag, 'unreadable response from ${url.host}', error, stackTrace);
      throw SyncFailure.unreachable(host: url.host);
    } catch (error, stackTrace) {
      log.error(_tag, 'sync request failed', error, stackTrace);
      throw SyncFailure.unreachable(host: url.host);
    }
  }

  /// Turns the server's error envelope back into a failure.
  ///
  /// The server already words its errors for a person, so they are passed
  /// through rather than replaced with something vaguer.
  XPlayFailure _translate(
    int statusCode,
    Map<String, Object?> json,
    String host,
  ) {
    final error = json['error'];
    if (error is Map) {
      final code = error['code'] as String? ?? 'server.error';
      final message = error['message'] as String? ?? 'The server refused.';
      final hint = error['hint'] as String?;

      if (statusCode == 401) {
        return code == 'auth.bad_credentials'
            ? AuthFailure.badCredentials()
            : AuthFailure.sessionExpired();
      }
      return StoredFailure(code: code, message: message, hint: hint);
    }

    if (statusCode == 401) return AuthFailure.sessionExpired();
    return NetworkFailure.server(service: host, statusCode: statusCode);
  }

  String? _readCursor() => _readState(_cursorKey);

  void _writeCursor(String? cursor) => _writeState(_cursorKey, cursor);

  DateTime? get _lastSyncedAt {
    final raw = _readState('lastSyncedAt');
    return raw == null ? null : DateTime.tryParse(raw);
  }

  void _writeLastSyncedAt(DateTime at) =>
      _writeState('lastSyncedAt', at.toIso8601String());

  String? _readState(String key) {
    final rows = _database.raw
        .select('SELECT value FROM sync_state WHERE key = ?', [key]);
    return rows.isEmpty ? null : rows.first['value'] as String?;
  }

  void _writeState(String key, String? value) {
    if (value == null) {
      _database.raw.execute('DELETE FROM sync_state WHERE key = ?', [key]);
      return;
    }
    _database.raw.execute(
      'INSERT INTO sync_state (key, value) VALUES (?, ?) '
      'ON CONFLICT (key) DO UPDATE SET value = excluded.value',
      [key, value],
    );
  }

  bool _disposed = false;

  @override
  void dispose() {
    // Idempotent: owned by [AppServices] and also by a
    // `ChangeNotifierProvider`, either of which may tear it down first.
    if (_disposed) return;
    _disposed = true;
    _client.close();
    super.dispose();
  }
}
