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
/// Announcements, probes and goodbyes go to the limited broadcast *and* to
/// the /24 directed broadcasts of every 192.168.x.x interface: a VPN client
/// usually owns the route for 255.255.255.255, and a broadcast that egresses
/// a tunnel is refused by the OS — the directed broadcast has a more specific
/// on-link route and reaches the LAN regardless. Every send happens on a
/// throwaway socket, because a refused send tears the socket down (the OS
/// reports it asynchronously) and the listen socket must never send, or one
/// bad target would take the whole discovery down with it.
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
        _explicitTarget = targetAddress,
        _port = discoveryPort ?? lanDiscoveryPort;

  static const String _tag = 'lan-discovery';

  final SettingsController _settings;
  final int Function() _syncPortProvider;
  final InternetAddress _listenAddress;
  final InternetAddress? _explicitTarget;
  final int _port;
  final Duration announceInterval;
  final Duration peerTtl;

  RawDatagramSocket? _socket;
  Timer? _announceTimer;
  Timer? _pruneTimer;
  final Map<String, LanPeer> _peers = {};
  bool _running = false;

  /// Where announcements, probes and goodbyes are sent. Set once in [start]:
  /// the injected target in tests, otherwise the LAN's directed broadcasts
  /// plus the limited broadcast (see [_computeTargets]).
  List<InternetAddress> _targets = const [];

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
    _targets =
        _explicitTarget != null ? [_explicitTarget] : await _computeTargets();
    // Stopped while the interfaces were being listed.
    if (!_running) return false;
    log.info(
      _tag,
      'announcing via ${_targets.map((t) => t.address).join(', ')}',
    );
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
    if (!_running) return;
    final port = _syncPortProvider();
    if (port == 0) return; // The sync endpoint is not bound yet; nothing to say.

    unawaited(
      _sendViaTempSocket(
        LanAnnounce(
          type: 'announce',
          deviceId: _settings.value.deviceId,
          deviceName: _settings.value.deviceName,
          port: port,
        ),
        null,
        null,
      ),
    );
  }

  /// Asks everyone on the discovery port to introduce themselves right now.
  /// Listeners answer with a unicast announcement, which is how a fresh
  /// instance learns about peers that started before it.
  ///
  /// Every target gets its own ephemeral socket, which sends the probe and
  /// listens for answers there: on Windows a second instance on the same
  /// machine can bind the shared discovery port but receives nothing on it —
  /// the first binder owns delivery — so a reply to the instance's own bound
  /// port could be swallowed by that first socket. A port this instance is
  /// certain to receive on fixes the handshake for every platform, degraded
  /// mode included. One socket per target also isolates refusals: a target
  /// whose route a VPN owns tears down its own socket alone, while the others
  /// stay alive to collect answers.
  void _probeNow() {
    if (!_running) return;
    for (final target in _targets) {
      unawaited(_probeOneTarget(target));
    }
  }

  Future<void> _probeOneTarget(InternetAddress target) async {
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

    final stream = probe.listen(
      (event) {
        if (event != RawSocketEvent.read) return;
        final datagram = probe.receive();
        if (datagram == null) return;
        final announce = LanAnnounce.tryParse(datagram.data);
        if (announce == null || announce.type != 'announce') return;
        // The answer carries the answering instance's sync port; its address
        // is where the datagram came from, never a field it claims to be.
        _remember(announce, datagram.address.address);
      },
      onError: (Object error, StackTrace stackTrace) {
        // This target refused the probe (a VPN-owned route, typically) and
        // tore the socket down. The other targets have their own sockets.
        log.debug(_tag, 'probe to ${target.address} refused: $error');
      },
    );
    final bytes = utf8.encode(
      jsonEncode(
        LanAnnounce(
          type: 'probe',
          deviceId: _settings.value.deviceId,
          deviceName: _settings.value.deviceName,
        ).toJson(),
      ),
    );
    try {
      probe.send(bytes, target, _port);
    } on Object catch (error) {
      log.debug(_tag, 'probe to ${target.address} failed: $error');
    }
    // Give the answers a moment to land, then drop the socket. Two seconds is
    // generous for a LAN round trip and keeps the window short.
    Timer(const Duration(seconds: 2), () {
      stream.cancel();
      try {
        probe.close();
      } on Object {
        // A refused send may already have torn the socket down.
      }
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
      // Best-effort goodbye so peers drop us at once rather than waiting out
      // the TTL — on a throwaway socket like every other send.
      unawaited(
        _sendViaTempSocket(
          LanAnnounce(
            type: 'bye',
            deviceId: _settings.value.deviceId,
            deviceName: _settings.value.deviceName,
          ),
          null,
          null,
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
    // away either way. stop() sends the bye on a throwaway socket.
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
        _sendUnicastAnnounce(datagram.address, datagram.port);
      case 'bye':
        forget(announce.deviceId);
    }
  }

  void _remember(LanAnnounce announce, String host) {
    // A probe listens for two seconds, and may outlive this being stopped.
    if (!_running) return;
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

  void _sendUnicastAnnounce(InternetAddress address, int port) {
    final syncPort = _syncPortProvider();
    if (syncPort == 0) return;
    unawaited(
      _sendViaTempSocket(
        LanAnnounce(
          type: 'announce',
          deviceId: _settings.value.deviceId,
          deviceName: _settings.value.deviceName,
          port: syncPort,
        ),
        address,
        port,
      ),
    );
  }

  /// The addresses announcements, probes and goodbyes are sent to.
  ///
  /// The injected target (tests) wins; otherwise every 192.168.x.x interface
  /// contributes its /24 directed broadcast — those reach the LAN even when a
  /// VPN adapter owns the route for the limited broadcast — and the limited
  /// broadcast comes last as the fallback for networks without a 192.168
  /// interface. Enumeration failures degrade to the limited broadcast alone,
  /// which is the pre-VPN-proof behaviour.
  Future<List<InternetAddress>> _computeTargets() async {
    final addresses = <String>[];
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      for (final interface in interfaces) {
        for (final address in interface.addresses) {
          addresses.add(address.address);
        }
      }
    } on Object catch (error) {
      log.debug(_tag, 'interface enumeration failed: $error');
    }
    return [
      for (final broadcast in lanDirectedBroadcasts(addresses))
        InternetAddress(broadcast),
      InternetAddress('255.255.255.255'),
    ];
  }

  /// Sends [announce] on a throwaway socket, to [target] and [targetPort] when
  /// given, or to every discovery target on [_port] otherwise.
  ///
  /// A send the OS refuses — typically a broadcast whose route belongs to a
  /// VPN adapter — surfaces as an error on the socket's stream and tears the
  /// socket down. That is harmless here, where the socket exists for this one
  /// send, and fatal on the listen socket, which is why nothing ever sends
  /// from it.
  Future<void> _sendViaTempSocket(
    LanAnnounce announce,
    InternetAddress? target,
    int? targetPort,
  ) async {
    final bytes = utf8.encode(jsonEncode(announce.toJson()));
    if (bytes.length > lanMaxDatagramBytes) return;

    final RawDatagramSocket sender;
    try {
      sender = await RawDatagramSocket.bind(_listenAddress, 0);
    } on SocketException catch (error) {
      log.debug(_tag, 'sender socket failed: ${error.osError?.message}');
      return;
    }
    sender.listen(
      (_) {},
      onError: (Object error, StackTrace stackTrace) {
        // At least one target refused the send (a VPN-owned route, typically);
        // the others may still have been reached, and the socket is
        // disposable either way.
        log.debug(_tag, 'send refused by a target: $error');
      },
    );

    final destinations = target != null ? [target] : _targets;
    final port = targetPort ?? _port;
    var sent = 0;
    for (final destination in destinations) {
      try {
        sent += sender.send(bytes, destination, port);
      } on Object catch (error) {
        log.debug(_tag, 'send to ${destination.address} failed: $error');
      }
    }
    if (sent == 0 && destinations.isNotEmpty) {
      log.debug(_tag, 'no target accepted the ${announce.type}');
    }
    sender.close();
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