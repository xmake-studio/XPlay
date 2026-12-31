import 'dart:convert';

/// The LAN exchange wire format version.
///
/// Bumped whenever the discovery datagram or the sync endpoints change
/// incompatibly. A peer running a different version is ignored rather than
/// answered, so two app versions on one network cannot corrupt each other's
/// libraries.
const String lanProtocolVersion = '4';

/// The UDP port XPlay instances announce themselves on.
///
/// Fixed, so a device only has to know the port to find every other one;
/// the actual sync endpoint is an HTTP port chosen per instance and carried
/// inside the announcement.
const int lanDiscoveryPort = 50505;

/// The header both sides of an exchange check. Cheap version gate: a request
/// without it (or with a different one) is refused before anything is read.
const String lanProtocolHeader = 'x-xplay-lan';

/// The endpoint paths, relative to the instance's ephemeral HTTP port.
const String lanSyncPath = '/v1/lane/sync';

/// Opens a conversation with a paired device: proves it holds the shared
/// secret and hands over the session id later requests are signed with.
const String lanHelloPath = '/v1/lane/hello';

/// Pairing. The only endpoints an unpaired device may use.
const String lanPairStartPath = '/v1/lane/pair/start';
const String lanPairFinishPath = '/v1/lane/pair/finish';
const String lanPairCancelPath = '/v1/lane/pair/cancel';

/// Sent, signed, by a device that has just unpaired.
const String lanUnpairPath = '/v1/lane/unpair';

/// Who is asking, a random value used once, and the signature over both.
const String lanDeviceHeader = 'x-xplay-device';
const String lanNonceHeader = 'x-xplay-nonce';
const String lanSignatureHeader = 'x-xplay-signature';

/// The endpoint a peer asks for the audio bytes of one of its downloaded
/// tracks. The response body is the raw file; its audio metadata rides along
/// as response headers (see the `x-xplay-audio-*` names below) so the receiver
/// can rebuild a `LocalAudio` without a second round trip.
const String lanFilePath = '/v1/lane/file';

/// Response-header names that describe the file being sent. All carry small
/// scalars, so they stay well inside any header-size limit; the receiver falls
/// back to sensible defaults when one is absent.
const String lanAudioExtHeader = 'x-xplay-audio-ext';
const String lanAudioCodecHeader = 'x-xplay-audio-codec';
const String lanAudioBitrateHeader = 'x-xplay-audio-bitrate';
const String lanAudioQualityHeader = 'x-xplay-audio-quality';
const String lanAudioSampleRateHeader = 'x-xplay-audio-samplerate';
const String lanAudioChannelsHeader = 'x-xplay-audio-channels';
const String lanAudioClipStartHeader = 'x-xplay-audio-clip-start-ms';
const String lanAudioClipEndHeader = 'x-xplay-audio-clip-end-ms';

/// Largest request body accepted by the sync endpoint, in bytes.
///
/// A push carries library metadata only — never audio — but a first sync of a
/// large library can still be a few megabytes of JSON. Anything above this is
/// refused rather than buffered.
const int lanMaxBodyBytes = 64 * 1024 * 1024;

/// The same limit for pairing requests, which come from strangers.
const int lanMaxPairingBytes = 4096;

/// Largest announcement datagram we will send or parse.
const int lanMaxDatagramBytes = 2048;

/// A discovery datagram.
///
/// Sent as JSON over UDP: broadcast on the discovery port to announce, and
/// answered with a unicast announcement to the sender's address when the type
/// is [probe] — the "look for me now" nudge a fresh instance sends.
class LanAnnounce {
  const LanAnnounce({
    required this.type,
    required this.deviceId,
    required this.deviceName,
    this.port = 0,
  });

  /// One of `announce`, `probe` or `bye`.
  final String type;
  final String deviceId;
  final String deviceName;

  /// The HTTP port the sync endpoint listens on. Zero in a probe, which has
  /// nothing to announce.
  final int port;

  Map<String, Object?> toJson() => {
        'app': 'xplay',
        'v': lanProtocolVersion,
        'type': type,
        'deviceId': deviceId,
        'deviceName': deviceName,
        'port': port,
      };

  /// Parses a datagram, returning null for anything that is not one of ours —
  /// other software shares the port space, and must not be treated as a peer.
  static LanAnnounce? tryParse(List<int> bytes) {
    if (bytes.length > lanMaxDatagramBytes) return null;
    try {
      final json = jsonDecode(utf8.decode(bytes));
      if (json is! Map) return null;
      if (json['app'] != 'xplay') return null;
      if (json['v'] != lanProtocolVersion) return null;
      final type = json['type'] as String?;
      final deviceId = json['deviceId'] as String?;
      if (type == null || deviceId == null || deviceId.isEmpty) return null;
      return LanAnnounce(
        type: type,
        deviceId: deviceId,
        deviceName: json['deviceName'] as String? ?? '',
        port: (json['port'] as num?)?.toInt() ?? 0,
      );
    } on FormatException {
      return null;
    } on Object {
      return null;
    }
  }
}

/// Whether [address] is an address a peer on the user's own network can have.
///
/// The trust boundary of the whole feature: loopback (two instances on one
/// machine, and every test), the RFC 1918 private ranges, and IPv6 unique
/// local addresses. Public addresses are refused, so a machine that somehow
/// hears an announcement from beyond the network cannot be made to sync with
/// it. Link-local (169.254.x and fe80::) is deliberately excluded: it means
/// "no address assigned", not "on the network".
bool isTrustedLANAddress(String address) {
  if (address.isEmpty) return false;
  if (address.contains(':')) return _isTrustedIPv6(address);

  final parts = address.split('.');
  if (parts.length != 4) return false;
  final octets = [for (final part in parts) int.tryParse(part)];
  if (octets.any((o) => o == null || o < 0 || o > 255)) return false;

  final a = octets[0]!;
  final b = octets[1]!;
  if (a == 127) return true; // 127.0.0.0/8 loopback
  if (a == 10) return true; // 10.0.0.0/8
  if (a == 172 && b >= 16 && b <= 31) return true; // 172.16.0.0/12
  if (a == 192 && b == 168) return true; // 192.168.0.0/16
  return false;
}

bool _isTrustedIPv6(String address) {
  final lower = address.toLowerCase();
  if (lower == '::1') return true;
  // fc00::/7 — unique local addresses (fc… and fd…).
  final prefix = int.tryParse(lower.substring(0, 2), radix: 16);
  return prefix != null && (prefix & 0xfe) == 0xfc;
}

/// Formats a host for use inside a URL: bare for IPv4, bracketed for IPv6.
String lanHostForUrl(String host) =>
    host.contains(':') && !host.startsWith('[') ? '[$host]' : host;

/// The /24 directed broadcast addresses of the IPv4 addresses in [addresses],
/// restricted to the 192.168.0.0/16 range, deduplicated, in stable order.
///
/// Discovery sends these alongside the limited broadcast. A VPN client
/// usually owns the route for 255.255.255.255 — it registers its own
/// broadcast route at a lower metric than the physical LAN — so the limited
/// broadcast egresses the tunnel and the OS refuses the send. A directed
/// broadcast like 192.168.1.255 has a more specific on-link route on the LAN
/// adapter and reaches the peers regardless.
///
/// Only 192.168/16 is expanded: expanding VPN adapters or virtual switches
/// would push announcements into tunnels where no XPlay peer should live,
/// and 192.168.x.x covers essentially every home and small-office LAN.
/// Machines on other private ranges still discover through the limited
/// broadcast as long as no VPN hijacks it.
List<String> lanDirectedBroadcasts(Iterable<String> addresses) {
  final out = <String>[];
  final seen = <String>{};
  for (final address in addresses) {
    final parts = address.split('.');
    if (parts.length != 4) continue;
    final octets = [for (final part in parts) int.tryParse(part)];
    if (octets.any((o) => o == null || o < 0 || o > 255)) continue;
    if (octets[0] != 192 || octets[1] != 168) continue;
    final broadcast = '192.168.${octets[2]}.255';
    if (seen.add(broadcast)) out.add(broadcast);
  }
  return out;
}