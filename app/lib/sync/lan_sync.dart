import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:xplay_core/xplay_core.dart';

import '../core/app_log.dart';
import '../data/db/app_database.dart';
import '../data/db/lan_store.dart';
import '../data/db/playlist_dao.dart';
import '../data/db/track_dao.dart';
import '../data/settings/settings_controller.dart';
import '../data/storage/media_store.dart';
import 'lan_discovery.dart';
import 'lan_protocol.dart';

/// One peer, as the settings screen shows it.
@immutable
class LanPeerView {
  const LanPeerView({
    required this.deviceId,
    required this.deviceName,
    required this.lastSyncedAt,
    required this.lastError,
  });

  final String deviceId;
  final String deviceName;
  final DateTime? lastSyncedAt;
  final String lastError;
}

typedef LanBatch = ({
  int done, int count, int bytes, int elapsedMs, int failed, double fraction,
});

typedef LanTransfer = ({
  String title, bool sending, int bytes, int total, int speed,
});

/// Everything the settings screen needs to know about LAN sync at a glance.
@immutable
class LanSyncStatus {
  const LanSyncStatus({
    required this.enabled,
    required this.running,
    required this.degraded,
    required this.port,
    required this.syncing,
    required this.transfers,
    required this.batches,
    required this.peers,
  });

  /// The user's setting, whatever the runtime state happens to be.
  final bool enabled;

  /// The endpoint is bound and discovery is running.
  final bool running;

  /// The fixed discovery port was taken, so this instance announces only.
  final bool degraded;

  /// The HTTP port the sync endpoint listens on, for display.
  final int? port;

  /// An exchange is in progress right now.
  final bool syncing;
  final List<LanTransfer> transfers;
  final Map<String, LanBatch> batches;

  final List<LanPeerView> peers;
}

/// The outcome of one peer exchange, for the UI's "sync now" button.
@immutable
class LanSyncResult {
  const LanSyncResult({
    required this.deviceId,
    required this.ok,
    this.appliedTracks = 0,
    this.appliedPlaylists = 0,
    this.error,
  });

  final String deviceId;
  final bool ok;
  final int appliedTracks;
  final int appliedPlaylists;
  final String? error;
}

/// Keeps the library in step with other XPlay instances on the local network.
///
/// How it works:
///  - [LanDiscovery] announces this instance on the LAN; each instance also
///    runs a small HTTP server on an ephemeral port.
///  - When a peer appears, an exchange runs: this instance pushes the rows it
///    changed since it last synced with *that* peer (a per-peer watermark,
///    never the shared dirty flags — server sync owns those), and the peer
///    answers with everything its local journal holds past this instance's
///    cursor.
///  - Every row that crosses the wire is merged with [SyncMerge] — the same
///    last-writer-wins rules the hosted server uses — so LAN sync and server
///    sync converge on the same answer and cannot fight each other.
///
/// The journal ([LanStore]) is what makes repeated syncs cheap and loop-free:
/// a row is only journalled when it actually changes, so two peers exchanging
/// the same row never bump each other's sequence and never ping-pong.
class LanSyncService extends ChangeNotifier {
  LanSyncService({
    required AppDatabase database,
    required TrackDao tracks,
    required PlaylistDao playlists,
    required SettingsController settings,
    MediaStore? storage,
    LanStore? store,
    @visibleForTesting LanDiscovery? discovery,
    this.peerInterval = const Duration(seconds: 30),
  })  : _db = database,
        _tracks = tracks,
        _playlists = playlists,
        _settings = settings,
        _storage = storage,
        _store = store ?? LanStore(database) {
    // The announcement has to carry the endpoint's port, so the provider
    // closes over the server field — which is why this cannot live in the
    // initializer list.
    _discovery = discovery ??
        LanDiscovery(
          settings: settings,
          syncPortProvider: () => _server?.port ?? 0,
        );
  }

  static const String _tag = 'lan-sync';

  /// Caps. A first exchange of a very large library is paginated, so these
  /// only bound how much one round can carry; the journal pages through the
  /// rest.
  static const int _maxPushTracks = 20000;
  static const int _maxPushPlaylists = 5000;
  static const int _maxJournalTracks = 50000;
  static const int _maxJournalPlaylists = 10000;
  static const int _maxPages = 64;
  static const Duration _exchangeTimeout = Duration(seconds: 30);

  /// Audio files are far larger than metadata, so a peer handing one over gets
  /// more time than a JSON exchange does.
  static const Duration _fileTimeout = Duration(minutes: 2);

  final AppDatabase _db;
  final TrackDao _tracks;
  final PlaylistDao _playlists;
  final SettingsController _settings;
  final LanStore _store;

  /// Where audio files live. When null, LAN sync moves metadata only and audio
  /// always falls back to the download manager.
  final MediaStore? _storage;
  late final LanDiscovery _discovery;
  final Duration peerInterval;

  /// Called with the ids of tracks that arrived without local audio, so the
  /// download manager can queue them. Same wiring as server sync.
  int Function(List<String> trackIds)? onTracksArrived;

  final http.Client _http = http.Client();
  HttpServer? _server;
  Timer? _periodic;
  final Set<String> _knownPeerIds = {};
  Future<void> _syncChain = Future.value();
  int _inFlight = 0;
  bool _running = false;
  bool _disposed = false;
  int libraryRevision = 0;
  final _transfers = <Object, LanTransfer>{};
  final _pending = <(String, bool), String>{};
  final _batches = <String, LanBatch>{};
  final _expiry = <String, Timer>{};
  final _batchClock = Stopwatch();
  int _completed = 0;
  int _failed = 0;
  int _received = 0;
  double _fraction = 0;
  bool _draining = false;

  void _report(String key, LanBatch value) {
    if (_disposed) return;
    _batches[key] = value;
    _expiry.remove(key)?.cancel();
    if (value.done == value.count || key != 'Receiving') {
      _expiry[key] = Timer(Duration(seconds: value.done == value.count ? 5 : 30), () {
        _expiry.remove(key);
        _batches.remove(key);
        if (!_disposed) notifyListeners();
      });
    }
    notifyListeners();
  }

  LanBatch get _progress => (
    done: _completed, count: _completed + _pending.length,
    bytes: _received, elapsedMs: _batchClock.elapsedMilliseconds,
    failed: _failed, fraction: _fraction,
  );

  void _changed() {
    libraryRevision++;
    if (!_disposed) notifyListeners();
  }

  Stream<List<int>> _measure(Stream<List<int>> source, String title,
      int total, {required bool sending, void Function(int, int)? report}) async* {
    final key = Object();
    final clock = Stopwatch()..start();
    var bytes = 0;
    var last = -150;
    try {
      await for (final chunk in source) {
        bytes += chunk.length;
        final ms = clock.elapsedMilliseconds;
        if (ms - last >= 150 || bytes == total) {
          last = ms;
          report?.call(bytes, total);
          _transfers[key] = (
            title: title, sending: sending, bytes: bytes, total: total,
            speed: bytes * 1000 ~/ (ms + 1),
          );
          if (!_disposed) notifyListeners();
        }
        yield chunk;
      }
    } finally {
      _transfers.remove(key);
      if (!_disposed) notifyListeners();
    }
  }

  /// The exchange endpoint's port, zero until bound. Discovery reads this on
  /// every announcement, which is why the server is bound before discovery
  /// starts — a peer must never be told a port that is not listening yet.
  int get port => _server?.port ?? 0;

  bool get isRunning => _running;

  bool get degraded => _discovery.degraded;

  /// Live view of what the settings screen renders.
  LanSyncStatus get status {
    final peers = _discovery.peers;
    return LanSyncStatus(
      enabled: _settings.value.lanSyncEnabled,
      running: _running,
      degraded: degraded,
      port: port,
      syncing: _inFlight > 0 || _transfers.isNotEmpty || _draining,
      batches: Map.unmodifiable(_batches),
      transfers: List.unmodifiable(_transfers.values),
      peers: [
        for (final peer in peers)
          LanPeerView(
            deviceId: peer.deviceId,
            deviceName: peer.deviceName,
            lastSyncedAt: _store.peerState(peer.deviceId)?.lastSyncedAt,
            lastError: _store.peerState(peer.deviceId)?.lastError ?? '',
          ),
      ],
    );
  }

  /// Starts the service: watches the setting and reacts to it. Safe to call
  /// once; [dispose] reverses it.
  void start() {
    _settings.addListener(_onSettingsChanged);
    unawaited(_applySettings());
  }

  /// Runs an exchange with every known peer now, in sequence. Used by the
  /// settings button; the periodic timer and new-peer events use the same
  /// queue.
  Future<List<LanSyncResult>> syncAllPeers() async {
    if (!_running) return const [];
    final results = <LanSyncResult>[];
    for (final peer in _discovery.peers) {
      results.add(await _queueSync(peer));
    }
    return results;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final timer in _expiry.values) {
      timer.cancel();
    }
    _settings.removeListener(_onSettingsChanged);
    _periodic?.cancel();
    _periodic = null;
    unawaited(_stopRunning());
    _http.close();
    super.dispose();
  }

  // ------------------------------------------------------------- lifecycle

  void _onSettingsChanged() => unawaited(_applySettings());

  Future<void> _applySettings() async {
    final enabled = _settings.value.lanSyncEnabled;
    if (enabled && !_running) {
      await _startRunning();
      if (!_disposed) notifyListeners();
    } else if (!enabled && _running) {
      await _stopRunning();
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> _startRunning() async {
    if (_running) return;
    try {
      _server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
    } on Object catch (error) {
      log.error(_tag, 'could not bind the sync endpoint', error);
      _server = null;
      return;
    }
    final server = _server!;
    server.listen(
      _handleRequest,
      onError: (Object error, StackTrace stackTrace) {
        log.error(_tag, 'sync endpoint error', error, stackTrace);
      },
    );

    _discovery.addListener(_onPeersChanged);
    final discoveryOk = await _discovery.start();
    if (!discoveryOk) {
      // Without discovery there is nobody to find; tear the endpoint down so
      // the state stays honest.
      await _stopRunning();
      return;
    }
    _running = true;
    _periodic = Timer.periodic(peerInterval, (_) => unawaited(syncAllPeers()));
    log.info(_tag, 'listening on port $port');
  }

  Future<void> _stopRunning() async {
    if (!_running && _server == null) return;
    _running = false;
    _periodic?.cancel();
    _periodic = null;

    final server = _server;
    _server = null;
    if (server != null) await server.close(force: true);

    _discovery.removeListener(_onPeersChanged);
    await _discovery.stop();
    _knownPeerIds.clear();
    log.info(_tag, 'stopped');
  }

  // ------------------------------------------------------------- discovery

  void _onPeersChanged() {
    final current = {for (final peer in _discovery.peers) peer.deviceId};
    final added = current.difference(_knownPeerIds);
    _knownPeerIds
      ..retainAll(current)
      ..addAll(added);

    for (final peer in _discovery.peers) {
      if (added.contains(peer.deviceId)) unawaited(_queueSync(peer));
    }
    if (!_disposed) notifyListeners();
  }

  /// Serialises exchanges so a periodic tick and a new-peer event cannot run
  /// two exchanges with the same peer at once.
  Future<LanSyncResult> _queueSync(LanPeer peer) {
    final completer = Completer<LanSyncResult>();
    _syncChain = _syncChain.then((_) async {
      _inFlight++;
      if (!_disposed) notifyListeners();
      try {
        final result = await _syncPeer(peer);
        completer.complete(result);
      } catch (error, stackTrace) {
        log.error(_tag, 'exchange crashed', error, stackTrace);
        completer.complete(
          LanSyncResult(deviceId: peer.deviceId, ok: false, error: '$error'),
        );
      } finally {
        _inFlight--;
        if (!_disposed) notifyListeners();
      }
    });
    return completer.future;
  }

  // ------------------------------------------------------------- exchange

  Future<LanSyncResult> _syncPeer(LanPeer peer) async {
    final state = _store.peerState(peer.deviceId);
    final watermark = state?.pushedBefore;
    var cursor = state?.syncedSeq ?? 0;

    var sentAnything = false;
    DateTime? newestSent;
    var appliedTracks = 0;
    var appliedPlaylists = 0;
    var pages = 0;
    final arrivedIds = <String>{};
    final covers = <String>{};

    try {
      while (true) {
        // Only the first page carries our changes; later pages just walk the
        // peer's journal forward. That is what stops a peer from re-journalling
        // (and bumping) rows we already handed it.
        final tracks = pages == 0 ? _dirtyTracksSince(watermark) : const <Track>[];
        final playlists =
            pages == 0 ? _dirtyPlaylistsSince(watermark) : const <Playlist>[];
        if (tracks.isNotEmpty || playlists.isNotEmpty) {
          sentAnything = true;
          for (final track in tracks) {
            if (newestSent == null || track.updatedAt.isAfter(newestSent)) {
              newestSent = track.updatedAt;
            }
          }
          for (final playlist in playlists) {
            if (newestSent == null || playlist.updatedAt.isAfter(newestSent)) {
              newestSent = playlist.updatedAt;
            }
          }
        }

        final payload = <String, Object?>{
          ...SyncPush(
            deviceId: _settings.value.deviceId,
            cursor: '$cursor',
            tracks: tracks,
            playlists: playlists,
          ).toJson(),
          'deviceName': _settings.value.deviceName,
          'protocol': lanProtocolVersion,
          if (pages == 0) 'likedOrder': _playlists.likedOrder(),
          if (pages == 0 && _storage != null) 'covers': _tracks.artworkPaths().keys.toList(),
        };
        final (pull, order) = await _exchange(peer, payload, covers);

        _db.transaction(() {
          for (final track in pull.tracks) {
            if (_applyIncomingTrack(track, arrivedIds)) appliedTracks++;
          }
          for (final playlist in pull.playlists) {
            if (playlist.id == Playlist.likedId) continue;
            if (_applyIncomingPlaylist(playlist)) appliedPlaylists++;
          }
          if (pull.tracks.isNotEmpty) _playlists.reconcileLiked();
          if ((order != null || pull.tracks.isNotEmpty) &&
              _playlists.mergeLikedOrder(order)) {
            appliedPlaylists++;
          }
        });

        cursor = int.tryParse(pull.cursor) ?? cursor;
        if (!pull.hasMore) break;
        pages++;
        if (pages >= _maxPages) break;
      }

      _store.writePeerState(
        deviceId: peer.deviceId,
        deviceName: peer.deviceName,
        syncedSeq: cursor,
        pushedBefore: sentAnything ? newestSent : watermark,
        lastSyncedAt: DateTime.now().toUtc(),
      );

      // Arrived tracks with no local audio: try to pull the file straight off a
      // peer over the LAN first (far faster than re-downloading from the source
      // provider); whatever no peer can supply falls back to the download
      // manager. Fire-and-forget so the exchange itself stays fast.
      if (appliedTracks + appliedPlaylists > 0) _changed();
      unawaited(_deliverAudio(arrivedIds, covers));

      log.info(
        _tag,
        'synced with ${peer.deviceName.isEmpty ? peer.deviceId : peer.deviceName}: '
        '$appliedTracks tracks, $appliedPlaylists playlists',
      );
      return LanSyncResult(
        deviceId: peer.deviceId,
        ok: true,
        appliedTracks: appliedTracks,
        appliedPlaylists: appliedPlaylists,
      );
    } on Object catch (error) {
      log.warn(_tag, 'exchange with ${peer.deviceName} failed: $error');
      _store.recordPeerError(peer.deviceId, peer.deviceName, '$error');
      return LanSyncResult(
        deviceId: peer.deviceId,
        ok: false,
        appliedTracks: appliedTracks,
        appliedPlaylists: appliedPlaylists,
        error: '$error',
      );
    }
  }

  List<Track> _dirtyTracksSince(DateTime? since) => since == null
      ? _tracks.dirty(limit: _maxPushTracks)
      : _tracks.dirtySince(since, limit: _maxPushTracks);

  List<Playlist> _dirtyPlaylistsSince(DateTime? since) {
    final rows = since == null
        ? _playlists.dirty(limit: _maxPushPlaylists)
        : _playlists.dirtySince(since, limit: _maxPushPlaylists);
    // Liked Songs is derived from favourite tracks, never exchanged directly;
    // every device rebuilds it from the tracks it receives.
    return rows.where((playlist) => playlist.id != Playlist.likedId).toList();
  }

  Future<(SyncPull, Object?)> _exchange(LanPeer peer, Map<String, Object?> payload, Set<String> covers) async {
    final url = Uri.parse(
      'http://${lanHostForUrl(peer.host)}:${peer.port}$lanSyncPath',
    );
    final response = await _http
        .post(
          url,
          headers: {lanProtocolHeader: lanProtocolVersion},
          body: jsonEncode(payload),
        )
        .timeout(_exchangeTimeout);
    if (response.statusCode != 200) {
      throw StateError('peer answered ${response.statusCode}');
    }
    final decoded = jsonDecode(response.body);
    if (decoded is! Map) throw StateError('unreadable exchange response');
    if (decoded['covers'] is List) {
      covers.addAll((decoded['covers'] as List).whereType<String>());
    }
    return (SyncPull.fromJson(decoded.cast<String, Object?>()), decoded['likedOrder']);
  }

  // ---------------------------------------------------------- inbound side

  Future<void> _handleRequest(HttpRequest request) async {
    try {
      if (request.method == 'GET' && request.uri.path == lanWhoamiPath) {
        _respondJson(request.response, 200, {
          'app': 'xplay',
          'v': lanProtocolVersion,
          'deviceId': _settings.value.deviceId,
          'deviceName': _settings.value.deviceName,
        });
        return;
      }

      if (request.method == 'POST' && request.uri.path == lanFilePath) {
        await _handleFileRequest(request);
        return;
      }

      if (request.method != 'POST' || request.uri.path != lanSyncPath) {
        await request.drain<void>();
        _respondJson(request.response, 404, {'error': 'unknown endpoint'});
        return;
      }

      if (request.headers.value(lanProtocolHeader) != lanProtocolVersion) {
        await request.drain<void>();
        _respondJson(request.response, 426, {'error': 'unsupported protocol version'});
        return;
      }

      final remote = request.connectionInfo?.remoteAddress.address;
      if (remote == null || !isTrustedLANAddress(remote)) {
        log.warn(_tag, 'refused an exchange from untrusted address $remote');
        await request.drain<void>();
        _respondJson(request.response, 403, {'error': 'not a trusted network address'});
        return;
      }

      if (request.contentLength > lanMaxBodyBytes) {
        await request.drain<void>();
        _respondJson(request.response, 413, {'error': 'request too large'});
        return;
      }

      final body = await _readBody(request);
      if (body == null) {
        _respondJson(request.response, 400, {'error': 'unreadable request body'});
        return;
      }

      final SyncPush push;
      try {
        push = SyncPush.fromJson(body);
      } on Object {
        _respondJson(request.response, 400, {'error': 'unreadable request body'});
        return;
      }
      if (push.deviceId.isEmpty || push.deviceId == _settings.value.deviceId) {
        _respondJson(request.response, 409, {'error': 'refusing to sync with self'});
        return;
      }

      final arrived = <String>{};
      var reordered = false;
      if (body.containsKey('likedOrder')) _playlists.likedOrder();
      _db.transaction(() {
        // Our own changes join the journal first, so the page we answer with
        // already includes them; the peer gets them whether or not it had
        // asked for them specifically.
        _journalOwnDirty();
        for (final track in push.tracks) {
          _applyIncomingTrack(track, arrived);
        }
        for (final playlist in push.playlists) {
          if (playlist.id == Playlist.likedId) continue;
          _applyIncomingPlaylist(playlist);
        }
        // A starred track that arrived changes what Liked Songs holds here.
        // Rebuild it before answering, so the list is right even if this
        // device is never the one to initiate an exchange of its own.
        if (push.tracks.isNotEmpty) _playlists.reconcileLiked();
        if (body.containsKey('likedOrder') || push.tracks.isNotEmpty) {
          reordered = _playlists.mergeLikedOrder(body['likedOrder']);
        }
      });

      final requested = int.tryParse(push.cursor ?? '') ?? 0;
      final page = _store.page(requested);
      _respondJson(
        request.response,
        200,
        {
          ...SyncPull(
            cursor: '${page.cursor}',
            serverTime: DateTime.now().toUtc(),
            tracks: page.tracks,
            playlists: page.playlists,
            hasMore: page.hasMore,
          ).toJson(),
          if (body.containsKey('likedOrder')) 'likedOrder': _playlists.likedOrder(),
          if (body.containsKey('covers') && _storage != null)
            'covers': _tracks.artworkPaths().keys.toList(),
        },
      );

      // This device just gained tracks with no local audio. Answer first (the
      // peer is waiting on the page), then pull the files from whoever has them.
      if (reordered || push.tracks.isNotEmpty || push.playlists.isNotEmpty) {
        _changed();
      }
      final covers = body['covers'];
      unawaited(_deliverAudio(arrived,
          covers is List ? covers.whereType<String>().toSet() : <String>{}));
    } on Object catch (error, stackTrace) {
      log.error(_tag, 'request handling failed', error, stackTrace);
      try {
        _respondJson(request.response, 500, {'error': 'internal error'});
      } on Object {
        // The connection may already be gone; nothing more to do.
      }
    }
  }

  String _localId(String remoteId) {
    final rows = _db.raw.select(
      'SELECT local_id FROM lan_track_aliases WHERE remote_id = ?', [remoteId],
    );
    return rows.isEmpty ? remoteId : rows.first['local_id'] as String;
  }

  Track _resolveTrack(Track remote) {
    var id = _localId(remote.id);
    if (id == remote.id) {
      if (remote.deleted || _tracks.byId(id) != null) return remote;
      final source = remote.source;
      Track? match;
      if (source != null && !source.isLocal && !source.needsMatching) {
        match = _tracks.bySource(source);
        if (match?.deleted == true || match?.variant != remote.variant) match = null;
      }
      if (match == null && remote.artist.trim().isNotEmpty &&
          remote.title.trim().isNotEmpty && remote.duration > Duration.zero) {
        final named = _tracks.byName(title: remote.title, artist: remote.artist,
            variant: remote.variant);
        if (named != null && named.duration > Duration.zero &&
            (named.duration - remote.duration).abs() <= const Duration(seconds: 2)) {
          match = named;
        }
      }
      if (match == null) return remote;
      id = match.id;
      _db.raw.execute(
        'INSERT INTO lan_track_aliases(remote_id, local_id) VALUES (?, ?)',
        [remote.id, id],
      );
      // A playlist can precede its tracks on a different journal page.
      _db.raw.execute('UPDATE playlist_tracks SET track_id = ? WHERE track_id = ?',
          [id, remote.id]);
      if (source != null && !source.isLocal && !source.needsMatching) {
        _tracks.claimSource(id, source);
      }
    }
    return Track.fromSyncJson({...remote.toSyncJson(), 'id': id});
  }

  bool _applyIncomingTrack(Track incoming, Set<String> arrived) {
    final remote = _resolveTrack(incoming);
    final local = _tracks.byId(remote.id);
    final merged = local == null ? remote : SyncMerge.track(local, remote);
    _store.journalTrack(merged);
    final changed = _tracks.applyRemote(remote);
    if (!merged.deleted && local?.audio == null &&
        (changed || incoming.id != remote.id)) {
      arrived.add(incoming.id);
    }
    return changed;
  }

  bool _applyIncomingPlaylist(Playlist incoming) {
    final remote = incoming.copyWith(
      trackIds: incoming.trackIds.map(_localId).toList(),
      updatedAt: incoming.updatedAt,
    );
    final local = _playlists.byId(remote.id);
    final merged = local == null ? remote : SyncMerge.playlist(local, remote);
    _store.journalPlaylist(merged);
    return _playlists.applyRemote(remote);
  }

  void _journalOwnDirty() {
    for (final track in _tracks.pendingLanTracks(_maxJournalTracks)) {
      _store.journalTrack(track);
    }
    for (final playlist in _playlists.dirty(limit: _maxJournalPlaylists)) {
      if (playlist.id == Playlist.likedId) continue;
      _store.journalPlaylist(playlist);
    }
  }

  // ------------------------------------------------------ audio file transfer

  /// For tracks that arrived without local audio, try to pull the file itself
  /// from a peer on the LAN — far faster than re-downloading from the source
  /// provider. Whatever no peer can supply is handed to [onTracksArrived] so
  /// the download manager queues it the normal way.
  Future<void> _deliverAudio(Iterable<String> trackIds, Set<String> covers) async {
    final storage = _storage;
    if (storage == null) {
      if (trackIds.isNotEmpty) onTracksArrived?.call(trackIds.map(_localId).toList());
      return;
    }
    // Reserve all missing files before starting the first one. Simultaneous
    // pushes and pulls share this queue, including the currently active item.
    final jobs = <(String, bool), String>{};
    for (final remote in trackIds) {
      final id = _localId(remote);
      if (_tracks.byId(id)?.audio == null) jobs[(id, false)] = remote;
    }
    if (covers.isNotEmpty) {
      final paths = _tracks.artworkPaths();
      for (final remote in covers) {
        if (_disposed || !_running) return;
        final id = _localId(remote);
        final path = paths[id];
        if (path == null || !await File(storage.absolutePath(path)).exists()) {
          jobs[(id, true)] = remote;
        }
      }
    }
    if (_disposed || !_running) return;
    for (final entry in jobs.entries) {
      if (_pending.containsKey(entry.key)) continue;
      final (id, cover) = entry.key;
      final track = _tracks.byId(id);
      if (track == null || track.deleted || (!cover && track.isDownloaded)) continue;
      if (cover && track.artworkPath != null &&
          File(storage.absolutePath(track.artworkPath!)).existsSync()) {
        continue;
      }
      _pending[entry.key] = entry.value;
    }
    if (_pending.isEmpty) return;
    if (_draining) {
      _report('Receiving', _progress);
      return;
    }
    _draining = true;
    _completed = _failed = _received = 0;
    _fraction = 0;
    _batchClock..reset()..start();
    _report('Receiving', _progress);
    final unresolved = <String>[];
    try {
      while (_pending.isNotEmpty && !_disposed && _running) {
        final job = _pending.entries.first;
        final (id, cover) = job.key;
        final track = _tracks.byId(id);
        if (track != null && !track.deleted &&
            (cover ? track.artworkPath == null ||
                !File(storage.absolutePath(track.artworkPath!)).existsSync()
                : !track.isDownloaded)) {
          var got = false;
          for (final peer in _discovery.peers) {
            if (await _fetchFile(peer, track, cover: cover, remoteId: job.value)) {
              got = true;
              break;
            }
          }
          if (!got) {
            _failed++;
            if (!cover) unresolved.add(id);
          }
        }
        _pending.remove(job.key);
        _fraction = 0;
        _completed++;
        _report('Receiving', _progress);
      }
    } finally {
      _batchClock.stop();
      _draining = false;
      _pending.clear();
      if (!_disposed) {
        if (!_running) _batches.remove('Receiving');
        notifyListeners();
      }
    }
    if (!_disposed && _running && unresolved.isNotEmpty) {
      onTracksArrived?.call(unresolved);
    }
  }

  /// Asks every known peer for [track]'s audio bytes. Returns true as soon as
  /// one peer supplies a file that lands on disk and is recorded on the track.
  Future<bool> fetchAudioFromPeers(Track track) async {
    if (_storage == null || track.isDownloaded) return false;
    for (final peer in _discovery.peers) {
      if (peer.deviceId == _settings.value.deviceId) continue;
      if (await _fetchFile(peer, track, cover: false)) return true;
    }
    return false;
  }

  Future<bool> _fetchFile(LanPeer peer, Track track, {required bool cover, String? remoteId}) async {
    final storage = _storage;
    if (storage == null) return false;
    try {
      final url = Uri.parse(
        'http://${lanHostForUrl(peer.host)}:${peer.port}$lanFilePath',
      );
      final request = http.Request('POST', url)
        ..headers[lanProtocolHeader] = lanProtocolVersion
        ..body = jsonEncode({
          'trackId': remoteId ?? track.id, 'cover': cover,
          if (remoteId != null) ...{
            'deviceId': _settings.value.deviceId,
            'done': _completed, 'count': _progress.count,
            'bytes': _received, 'elapsed': _progress.elapsedMs, 'failed': _failed,
          },
        });
      final response = await _http.send(request).timeout(_fileTimeout);
      final total = response.contentLength ?? 0;
      if (response.statusCode != 200 || total <= 0) {
        await response.stream.drain<void>().timeout(_fileTimeout);
        return false;
      }
      final data = BytesBuilder(copy: false);
      final title = cover ? 'Cover · ${track.title}' : track.title;
      await for (final chunk in _measure(response.stream.timeout(_fileTimeout),
          title, total, sending: false)) {
        data.add(chunk);
        if (remoteId != null) {
          _received += chunk.length;
          _fraction = data.length / total;
          if (_progress.elapsedMs - (_batches['Receiving']?.elapsedMs ?? 0) >= 200) {
            _report('Receiving', _progress);
          }
        }
      }
      if (_disposed || data.length != total) return false;
      final bytes = data.takeBytes();
      if (cover) {
        final path = storage.artworkPathFor(track);
        await storage.writeBytes(path, bytes);
        if (_disposed) return false;
        final current = _tracks.byId(track.id);
        if (current == null || current.deleted) return false;
        _tracks.attachLanFiles(current.copyWith(
          artworkPath: path, updatedAt: current.updatedAt,
        ));
        _changed();
        return true;
      }

      // package:http hands back response headers as a plain map with lower-cased
      // keys, so they are read by index rather than through an HttpHeaders.
      String? header(String name) => response.headers[name];
      final ext = header(lanAudioExtHeader) ?? 'bin';
      if (!RegExp(r'^[a-zA-Z0-9]{1,12}$').hasMatch(ext)) return false;
      final relativePath =
          storage.audioPathFor(track, ext);
      await storage.writeBytes(relativePath, bytes);

      final audio = LocalAudio(
        relativePath: relativePath,
        codec: AudioCodec.fromName(header(lanAudioCodecHeader)),
        bitrateKbps: int.tryParse(header(lanAudioBitrateHeader) ?? '') ?? 0,
        sizeBytes: bytes.length,
        quality: AudioQuality.fromId(header(lanAudioQualityHeader)),
        downloadedAt: DateTime.now().toUtc(),
        sampleRate: int.tryParse(header(lanAudioSampleRateHeader) ?? '') ?? 48000,
        channels: int.tryParse(header(lanAudioChannelsHeader) ?? '') ?? 2,
        clipStart: _durationFromHeader(header(lanAudioClipStartHeader)),
        clipEnd: _durationFromHeader(header(lanAudioClipEndHeader)),
      );
      if (_disposed) return false;
      final current = _tracks.byId(track.id);
      if (current == null || current.deleted) return false;
      _tracks.attachLanFiles(current.copyWith(audio: audio, updatedAt: current.updatedAt));
      _changed();
      log.info(
        _tag,
        'received audio for "${track.title}" from ${peer.deviceName} over LAN '
        '(${bytes.length} bytes)',
      );
      return true;
    } on Object catch (error) {
      log.warn(_tag, 'could not fetch file from ${peer.deviceName}: $error');
      return false;
    }
  }

  /// Serves the audio bytes of one of this device's downloaded tracks.
  Future<void> _handleFileRequest(HttpRequest request) async {
    // Whether the file bytes have started flowing. Once they have, the response
    // can no longer be swapped for a JSON error, so the catch below checks it.
    var committed = false;
    try {
      if (request.headers.value(lanProtocolHeader) != lanProtocolVersion) {
        await request.drain<void>();
        _respondJson(request.response, 426, {'error': 'unsupported protocol version'});
        return;
      }
      final remote = request.connectionInfo?.remoteAddress.address;
      if (remote == null || !isTrustedLANAddress(remote)) {
        log.warn(_tag, 'refused a file request from untrusted address $remote');
        await request.drain<void>();
        _respondJson(request.response, 403, {'error': 'not a trusted network address'});
        return;
      }
      final storage = _storage;
      if (storage == null) {
        await request.drain<void>();
        _respondJson(request.response, 404, {'error': 'no audio available'});
        return;
      }
      final body = await _readBody(request);
      if (body == null) {
        _respondJson(request.response, 400, {'error': 'unreadable request body'});
        return;
      }
      final trackId = body['trackId'] as String? ?? '';
      if (trackId.isEmpty) {
        _respondJson(request.response, 400, {'error': 'missing trackId'});
        return;
      }
      final track = _tracks.byId(_localId(trackId));
      final done = body['done'];
      final count = body['count'];
      final key = 'Sending · ${body['deviceId']}';
      final timer = Stopwatch()..start();
      void sent(int size, int total) {
        if (done is! int || count is! int || done < 0 || count <= done) return;
        _report(key, (
          fraction: size == total ? 0 : size / total,
          done: size == total ? done + 1 : done,
          count: count, bytes: (body['bytes'] as int) + size,
          elapsedMs: (body['elapsed'] as int) + timer.elapsedMilliseconds, failed: body['failed'] as int,
        ));
      }
      if (body['cover'] == true) {
        final path = track?.artworkPath;
        if (track == null || track.deleted || path == null ||
            !File(storage.absolutePath(path)).existsSync()) {
          _respondJson(request.response, 404, {'error': 'no cover'});
          return;
        }
        final file = File(storage.absolutePath(path));
        final length = await file.length();
        request.response.contentLength = length;
        committed = true;
        await request.response.addStream(_measure(file.openRead(),
            'Cover · ${track.title}', length, sending: true, report: sent));
        await request.response.close();
        return;
      }
      final audio = track?.audio;
      if (track == null || track.deleted || audio == null || !storage.exists(audio)) {
        _respondJson(request.response, 404, {'error': 'no local file for this track'});
        return;
      }
      final file = File(storage.absolutePath(audio.relativePath));
      final response = request.response;
      response.statusCode = HttpStatus.ok;
      response.headers.contentType = ContentType.binary;
      response.headers.set(lanAudioExtHeader, _extensionOf(audio.relativePath));
      response.headers.set(lanAudioCodecHeader, audio.codec.name);
      response.headers.set(lanAudioBitrateHeader, '${audio.bitrateKbps}');
      response.headers.set(lanAudioQualityHeader, audio.quality.id);
      response.headers.set(lanAudioSampleRateHeader, '${audio.sampleRate}');
      response.headers.set(lanAudioChannelsHeader, '${audio.channels}');
      final clipStart = audio.clipStart;
      if (clipStart != null) {
        response.headers.set(lanAudioClipStartHeader, '${clipStart.inMilliseconds}');
      }
      final clipEnd = audio.clipEnd;
      if (clipEnd != null) {
        response.headers.set(lanAudioClipEndHeader, '${clipEnd.inMilliseconds}');
      }
      response.contentLength = await file.length();
      committed = true;
      await response.addStream(_measure(file.openRead(), track.title,
          response.contentLength, sending: true, report: sent));
      await response.close();
    } on Object catch (error, stackTrace) {
      log.error(_tag, 'file request handling failed', error, stackTrace);
      if (committed) return; // bytes already flowing; nothing sane to send now
      try {
        _respondJson(request.response, 500, {'error': 'internal error'});
      } on Object {
        // The connection may already be gone; nothing more to do.
      }
    }
  }

  static Duration? _durationFromHeader(String? raw) {
    final ms = int.tryParse(raw ?? '');
    return ms == null ? null : Duration(milliseconds: ms);
  }

  /// Extension of a stored relative path. Its directories never contain dots,
  /// so the last one is the file's.
  static String _extensionOf(String relativePath) {
    final dot = relativePath.lastIndexOf('.');
    return (dot == -1 || dot == relativePath.length - 1)
        ? 'bin'
        : relativePath.substring(dot + 1);
  }

  /// Reads the request body with a hard cap. Returns null when the body is
  /// over the limit or is not valid JSON.
  Future<Map<String, Object?>?> _readBody(HttpRequest request) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in request) {
      builder.add(chunk);
      if (builder.length > lanMaxBodyBytes) return null;
    }
    if (builder.isEmpty) return const {};
    try {
      final decoded = jsonDecode(utf8.decode(builder.takeBytes()));
      return decoded is Map ? decoded.cast<String, Object?>() : null;
    } on FormatException {
      return null;
    }
  }

  void _respondJson(HttpResponse response, int status, Map<String, Object?> body) {
    response.statusCode = status;
    response.headers.contentType = ContentType.json;
    response.write(jsonEncode(body));
    response.close();
  }
}