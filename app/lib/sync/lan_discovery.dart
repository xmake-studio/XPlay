import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../core/app_log.dart';
import '../data/settings/settings_controller.dart';
import 'lan_protocol.dart';

/// A peer heard from recently on the local network.
@immutable
class LanPeer {
  const LanPeer({
    required this.deviceId,
    required this.deviceName,
    required this.host,
    required this.port,
    required this.seenAt,
  });

  final String deviceId;
  final String deviceName;

  /// Address the peer announced *from* — the datagram's source, never a field
  /// inside the announcement, so a peer cannot claim to be somewhere it is
  /// not. That is also the address the sync endpoint is called on.
  final String host;

  /// The peer's ephemeral HTTP port, carried in the announcement.
  final int port;

  final DateTime seenAt;

  LanPeer copyWith({String? deviceName, int? port, DateTime? seenAt}) => LanPeer(
        deviceId: deviceId,
        deviceName: deviceName ?? this.deviceName,
        host: host,
        port: port ?? this.port,
        seenAt: seenAt ?? this.seenAt,
      );
}

/// Finds other XPlay instances on the local network.
///
/// Every instance binds a UDP socket on [lanDiscoveryPort] and announces
/// itself every [announceInterval]; the announcement carries the instance's
/// id, name and the HTTP port its sync endpoint listens on. Peers are kept
/// for [peerTtl] and dropped after that, so a device that shuts down cleanly
/// (or crashes) simply stops appearing.
///
/// The listen address and target are injectable, which is what lets the tests
/// run two instances against each other on loopback instead of broadcasting
/// onto the real network.
class LanDiscovery extends ChangeNotifier {
  LanDiscovery({
    required SettingsController settings,
    required int Function() syncPortProvider,
    InternetAddress? listenAddress,
    InternetAddress? targetAddress,
    int? discoveryPort,
    this.announceInterval = const Duration(seconds: 15),
    this.peerTtl = const Duration(seconds: 45),
  })  : _settings = settings,
        _syncPortProvider = syncPortProvider,
        _listenAddress = listenAddress ?? InternetAddress.anyIPv4,
        _targetAddress = targetAddress ?? InternetAddress('255.255.255.255'),
        _port = discoveryPort ?? lanDiscoveryPort;

  static const String _tag = 'lan-discovery';

  final SettingsController _settings;
  final int Function() _syncPortProvider;
  final InternetAddress _listenAddress;
  final InternetAddress _targetAddress;
  final int _port;
  final Duration announceInterval;
  final Duration peerTtl;

  RawDatagramSocket? _socket;
  Timer? _announceTimer;
  Timer? _pruneTimer;
  final Map<String, LanPeer> _peers = {};
  bool _running = false;

  /// True when the fixed discovery port was taken and this instance fell back
  /// to an ephemeral one. It still announces — peers on the fixed port hear
  /// it — it just does not hear announcements itself. This is the normal
  /// state for a second instance on the same machine.
  bool get degraded => _socket != null && _socket!.port != _port;

  int? get boundPort => _socket?.port;

  bool get isRunning => _running;

  /// Peers seen recently, oldest first.
  List<LanPeer> get peers {
    final list = _peers.values.toList()
      ..sort((a, b) => a.seenAt.compareTo(b.seenAt));
    return list;
  }

  /// Forgets a peer by id. Used when a peer announces its own goodbye.
  void forget(String deviceId) {
    if (_peers.remove(deviceId) != null) _notifyIfSetChanged();
  }

  /// Starts listening and announcing. Returns false when even the fallback
  /// bind failed — the feature is then simply off, and nothing else changes.
  Future<bool> start() async {
    if (_running) return true;

    var socket = await _tryBind(_listenAddress, _port);
    if (socket == null) {
      // The fixed port is taken — another instance is already announcing on
      // it (two windows on one machine, typically). Announce anyway: they
      // hear us even though we cannot hear them.
      socket = await _tryBind(_listenAddress, 0);
      if (socket == null) {
        log.warn(_tag, 'could not bind a discovery socket; LAN sync is off');
        return false;
      }
      log.info(_tag, 'discovery port taken; announcing only');
    }

    _socket = socket;
    _running = true;
    socket.listen(
      _onSocketEvent,
      onError: (Object error, StackTrace stackTrace) {
        log.error(_tag, 'discovery socket error', error, stackTrace);
      },
    );
    _announceTimer = Timer.periodic(announceInterval, (_) => announceNow());
    _pruneTimer = Timer.periodic(
      const Duration(seconds: 10),
      (_) => _prune(),
    );
    announceNow();
    // The probe makes every instance already listening answer directly, so a
    // fresh launch learns about its peers in one round trip instead of
    // waiting out their announcement interval.
    _probeNow();
    return true;
  }

  /// Sends an announcement now, and answers probes from anyone listening.
  ///
  /// Called on a timer and on startup; also what a test calls to make two
  /// instances see each other immediately instead of waiting for the interval.
  void announceNow() {
    final socket = _socket;
    if (socket == null || !_running) return;
    final port = _syncPortProvider();
    if (port == 0) return; // The sync endpoint is not bound yet; nothing to say.

    _sendDatagram(
      socket,
      _targetAddress,
      _port,
      LanAnnounce(
        type: 'announce',
        deviceId: _settings.value.deviceId,
        deviceName: _settings.value.deviceName,
        port: port,
      ),
    );
  }

  /// Asks everyone on the discovery port to introduce themselves right now.
  /// Listeners answer with a unicast announcement, which is how a fresh
  /// instance learns about peers that started before it.
  ///
  /// The probe goes out on a dedicated ephemeral socket, and the answer is
  /// heard there: on Windows a second instance on the same machine can bind
  /// the shared discovery port but receives nothing on it — the first binder
  /// owns delivery — so a reply to the instance's own bound port could be
  /// swallowed by that first socket. A port this instance is certain to
  /// receive on fixes the handshake for every platform, degraded mode
  /// included.
  void _probeNow() {
    final socket = _socket;
    if (socket == null || !_running) return;
    unawaited(_probeViaTempSocket());
  }

  Future<void> _probeViaTempSocket() async {
    final RawDatagramSocket probe;
    try {
      probe = await RawDatagramSocket.bind(_listenAddress, 0);
    } on SocketException catch (error) {
      log.debug(_tag, 'probe socket failed: ${error.osError?.message}');
      return;
    }
    if (!_running) {
      probe.close();
      return;
    }

    final stream = probe.listen((event) {
      if (event != RawSocketEvent.read) return;
      final datagram = probe.receive();
      if (datagram == null) return;
      final announce = LanAnnounce.tryParse(datagram.data);
      if (announce == null || announce.type != 'announce') return;
      // The answer carries the answering instance's sync port; its address is
      // where the datagram came from, never a field it claims to be.
      _remember(announce, datagram.address.address);
    });
    _sendDatagram(
      probe,
      _targetAddress,
      _port,
      LanAnnounce(
        type: 'probe',
        deviceId: _settings.value.deviceId,
        deviceName: _settings.value.deviceName,
      ),
    );
    // Give the answers a moment to land, then drop the socket. Two seconds is
    // generous for a LAN round trip and keeps the window short.
    Timer(const Duration(seconds: 2), () {
      stream.cancel();
      probe.close();
    });
  }

  /// Stops listening and tells peers we are gone, so they drop us at once
  /// rather than waiting out the TTL.
  Future<void> stop() async {
    if (!_running) return;
    _running = false;
    _announceTimer?.cancel();
    _announceTimer = null;
    _pruneTimer?.cancel();
    _pruneTimer = null;

    final socket = _socket;
    if (socket != null) {
      _sendDatagram(
        socket,
        _targetAddress,
        _port,
        LanAnnounce(
          type: 'bye',
          deviceId: _settings.value.deviceId,
          deviceName: _settings.value.deviceName,
        ),
      );
      socket.close();
      _socket = null;
    }
    _peers.clear();
    _notifyIfSetChanged(force: true);
  }

  @override
  void dispose() {
    // Best-effort goodbye without awaiting the timer; the process is going
    // away either way.
    final socket = _socket;
    if (socket != null && _running) {
      try {
        _sendDatagram(
          socket,
          _targetAddress,
          _port,
          LanAnnounce(
            type: 'bye',
            deviceId: _settings.value.deviceId,
            deviceName: _settings.value.deviceName,
          ),
        );
      } on Object {
        // Shutting down; a lost goodbye costs only a TTL wait on the peers.
      }
    }
    unawaited(stop());
    super.dispose();
  }

  // ------------------------------------------------------------- internals

  Future<RawDatagramSocket?> _tryBind(InternetAddress address, int port) async {
    try {
      return await RawDatagramSocket.bind(address, port);
    } on SocketException catch (error) {
      log.debug(_tag, 'bind $address:$port failed: ${error.osError?.message}');
      return null;
    }
  }

  void _onSocketEvent(RawSocketEvent event) {
    if (event != RawSocketEvent.read) return;
    final socket = _socket;
    if (socket == null) return;
    final datagram = socket.receive();
    if (datagram == null) return;

    final announce = LanAnnounce.tryParse(datagram.data);
    if (announce == null) return;
    // The peer's address is where the datagram came from, never what it
    // claims to be — that is what keeps the sync endpoint from being called
    // on an address a peer invented.
    final host = datagram.address.address;

    switch (announce.type) {
      case 'announce':
        _remember(announce, host);
      case 'probe':
        // Someone is asking the network to introduce itself right now: answer
        // them directly, and let the regular announcement reach everyone else.
        _remember(announce, host);
        _sendUnicastAnnounce(socket, datagram.address, datagram.port);
      case 'bye':
        forget(announce.deviceId);
    }
  }

  void _remember(LanAnnounce announce, String host) {
    if (announce.deviceId == _settings.value.deviceId) return; // Our own echo.
    if (!isTrustedLANAddress(host)) return; // Not on a private network.
    if (announce.port <= 0 || announce.port > 65535) return;

    final existing = _peers[announce.deviceId];
    final now = DateTime.now();
    if (existing == null) {
      _peers[announce.deviceId] = LanPeer(
        deviceId: announce.deviceId,
        deviceName: announce.deviceName,
        host: host,
        port: announce.port,
        seenAt: now,
      );
      _notifyIfSetChanged();
      return;
    }

    _peers[announce.deviceId] = existing.copyWith(
      deviceName: announce.deviceName.isEmpty ? existing.deviceName : announce.deviceName,
      port: announce.port,
      seenAt: now,
    );
  }

  void _sendUnicastAnnounce(
    RawDatagramSocket socket,
    InternetAddress address,
    int port,
  ) {
    final syncPort = _syncPortProvider();
    if (syncPort == 0) return;
    _sendDatagram(
      socket,
      address,
      port,
      LanAnnounce(
        type: 'announce',
        deviceId: _settings.value.deviceId,
        deviceName: _settings.value.deviceName,
        port: syncPort,
      ),
    );
  }

  void _sendDatagram(
    RawDatagramSocket socket,
    InternetAddress address,
    int port,
    LanAnnounce announce,
  ) {
    try {
      final bytes = utf8.encode(jsonEncode(announce.toJson()));
      if (bytes.length > lanMaxDatagramBytes) return;
      socket.send(bytes, address, port);
    } on Object catch (error) {
      log.debug(_tag, 'announcement send failed: $error');
    }
  }

  void _prune() {
    final cutoff = DateTime.now().subtract(peerTtl);
    var removed = false;
    for (final entry in _peers.entries.toList()) {
      if (entry.value.seenAt.isBefore(cutoff)) {
        _peers.remove(entry.key);
        removed = true;
      }
    }
    if (removed) _notifyIfSetChanged();
  }

  /// Listeners are told only when the *set* of peers changes — not on every
  /// announcement refresh — so a UI watching this does not rebuild fifteen
  /// times a minute for peers that have not changed.
  String? _lastSetKey;

  void _notifyIfSetChanged({bool force = false}) {
    final key = [
      for (final peer in peers) '${peer.deviceId}@${peer.host}:${peer.port}',
    ].join('|');
    if (!force && key == _lastSetKey) return;
    _lastSetKey = key;
    notifyListeners();
  }
}