import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

/// Pairing two devices with a short code, and signing what they say afterwards.
///
/// The code is six digits, and the LAN carries plain HTTP, so the code must
/// never be checkable by somebody who merely recorded the conversation: a
/// million guesses is nothing. Hence SPEKE — a Diffie-Hellman exchange whose
/// *generator* is derived from the code. Both sides reach the same key only
/// when they used the same code, a listener learns nothing it can test guesses
/// against, and an attacker who takes part gets exactly one guess per attempt.
///
/// The result is a random 256-bit secret both devices keep. Every later
/// request is authenticated with it. Contents are signed, not encrypted.
abstract final class LanPairing {
  static const int codeLength = 6;

  /// How long a displayed code stays valid.
  static const Duration codeLifetime = Duration(minutes: 2);

  /// Wrong codes accepted before the code is thrown away.
  static const int maxAttempts = 3;

  static final Random _random = Random.secure();

  static String newCode() =>
      List.generate(codeLength, (_) => _random.nextInt(10)).join();

  static String randomHex([int bytes = 16]) =>
      _hex(List.generate(bytes, (_) => _random.nextInt(256)));

  static bool isDeviceId(String value) =>
      RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(value);

  static bool isNonce(String? value) =>
      value != null && RegExp(r'^[0-9a-f]{32}$').hasMatch(value);

  /// HMAC over [parts]. The first part names the purpose, so a signature made
  /// for one message can never pass for another.
  static String sign(String secret, List<String> parts) =>
      Hmac(sha256, _unhex(secret)).convert(utf8.encode(parts.join('\n'))).toString();

  static String digest(List<int> bytes) => sha256.convert(bytes).toString();

  /// Compares without revealing, through timing, how much of it matched.
  static bool matches(String expected, String? actual) {
    if (actual == null || actual.length != expected.length) return false;
    var difference = 0;
    for (var i = 0; i < expected.length; i++) {
      difference |= expected.codeUnitAt(i) ^ actual.codeUnitAt(i);
    }
    return difference == 0;
  }
}

/// One side of the key exchange.
class LanPairingKey {
  LanPairingKey({
    required String code,
    required this.initiatorId,
    required this.responderId,
  }) : _private = BigInt.parse(LanPairing.randomHex(32), radix: 16) | BigInt.one {
    public = _generator(code, initiatorId, responderId)
        .modPow(_private, _prime)
        .toRadixString(16);
  }

  final String initiatorId;
  final String responderId;
  final BigInt _private;

  /// What the other side is sent, in hex.
  late final String public;

  /// The shared key, or null when [otherPublic] is not a usable value.
  LanPairingResult? combine(String otherPublic, {required bool initiator}) {
    if (otherPublic.length > 512) return null;
    final other = BigInt.tryParse(otherPublic, radix: 16);
    // 0, 1 and p-1 force a key the sender knows without knowing the code.
    if (other == null || other <= BigInt.one || other >= _prime - BigInt.one) {
      return null;
    }
    final theirs = other.toRadixString(16);
    final shared = other.modPow(_private, _prime).toRadixString(16);
    final key = LanPairing.digest(utf8.encode([
      'xplay-lan-key',
      initiatorId,
      responderId,
      if (initiator) ...[public, theirs] else ...[theirs, public],
      shared,
    ].join('\n')));
    return LanPairingResult._(key);
  }

  static BigInt _generator(String code, String initiatorId, String responderId) {
    final hex = StringBuffer();
    // 2048 bits, so the generator is spread over the whole group.
    for (var block = 0; block < 8; block++) {
      hex.write(LanPairing.digest(utf8.encode(
        ['xplay-lan-code', '$block', initiatorId, responderId, code].join('\n'),
      )));
    }
    // Squaring keeps it inside the prime-order subgroup.
    return BigInt.parse('$hex', radix: 16).modPow(BigInt.two, _prime);
  }

  /// The 2048-bit safe prime of RFC 3526, group 14.
  static final BigInt _prime = BigInt.parse(
    'FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74'
    '020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F1437'
    '4FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7ED'
    'EE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF05'
    '98DA48361C55D39A69163FA8FD24CF5F83655D23DCA3AD961C62F356208552BB'
    '9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3B'
    'E39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF695581718'
    '3995497CEA956AE515D2261898FA051015728E5A8AACAA68FFFFFFFFFFFFFFFF',
    radix: 16,
  );
}

/// What both sides hold after a completed exchange.
class LanPairingResult {
  LanPairingResult._(String key)
      : secret = LanPairing.sign(key, ['secret']),
        initiatorProof = LanPairing.sign(key, ['initiator']),
        responderProof = LanPairing.sign(key, ['responder']);

  /// The long-term secret, in hex. Only worth keeping once the other side's
  /// proof has been checked.
  final String secret;
  final String initiatorProof;
  final String responderProof;
}

/// Appends an HMAC tag to a file as it streams, so the receiver can tell the
/// file is whole and came from the paired device without the sender reading it
/// twice.
abstract final class LanSeal {
  static const int tagBytes = 32;

  static Stream<List<int>> seal(
    Stream<List<int>> source,
    String secret,
    List<String> context,
  ) async* {
    final mac = _Mac(secret, context);
    await for (final chunk in source) {
      mac.add(chunk);
      yield chunk;
    }
    yield mac.finish();
  }

  /// The first [length] bytes of a sealed body, as they arrive. Ends in a
  /// [FormatException] when the body is short or the tag does not match, so
  /// nothing may be kept until the stream has finished.
  static Stream<List<int>> open(
    Stream<List<int>> source,
    int length,
    String secret,
    List<String> context,
  ) async* {
    final mac = _Mac(secret, context);
    final tag = <int>[];
    var seen = 0;
    await for (final chunk in source) {
      final take = min(chunk.length, length - seen);
      if (take > 0) {
        final part = take == chunk.length ? chunk : chunk.sublist(0, take);
        seen += take;
        mac.add(part);
        yield part;
      }
      if (take < chunk.length) tag.addAll(chunk.sublist(take));
      if (tag.length > tagBytes) break;
    }
    if (seen != length || !LanPairing.matches(_hex(mac.finish()), _hex(tag))) {
      throw const FormatException('the file did not arrive intact');
    }
  }
}

class _Mac {
  _Mac(String secret, List<String> context) {
    _input = Hmac(sha256, _unhex(secret)).startChunkedConversion(
      ChunkedConversionSink.withCallback((digests) => _digest = digests.single),
    )..add(utf8.encode('${context.join('\n')}\n\n'));
  }

  late final ByteConversionSink _input;
  Digest? _digest;

  void add(List<int> chunk) => _input.add(chunk);

  List<int> finish() {
    _input.close();
    return _digest!.bytes;
  }
}

String _hex(List<int> bytes) =>
    bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();

List<int> _unhex(String hex) => [
      for (var i = 0; i + 1 < hex.length; i += 2)
        int.parse(hex.substring(i, i + 2), radix: 16),
    ];
