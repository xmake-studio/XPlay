import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// Password hashing and verification.
///
/// PBKDF2-HMAC-SHA256, implemented directly because it is short, has no native
/// dependencies, and keeps the server a single self-contained binary. Argon2
/// would be stronger, but every Dart binding for it needs a native library,
/// which is a poor trade for something meant to be dropped onto a small VPS.
///
/// The stored format is `pbkdf2$<iterations>$<salt>$<hash>`, so the iteration
/// count can be raised later without invalidating existing passwords.
abstract final class Passwords {
  /// Deliberately expensive. Roughly 100 ms on a modest VPS core, which is
  /// unnoticeable for a login and painful for anyone guessing.
  static const int defaultIterations = 210000;

  static const int _saltBytes = 16;
  static const int _keyBytes = 32;

  static final Random _random = Random.secure();

  /// Hashes [password] with a fresh random salt.
  static String hash(String password, {int iterations = defaultIterations}) {
    final salt = Uint8List.fromList(
      List<int>.generate(_saltBytes, (_) => _random.nextInt(256)),
    );
    final derived = _pbkdf2(
      password: utf8.encode(password),
      salt: salt,
      iterations: iterations,
      length: _keyBytes,
    );
    return 'pbkdf2\$$iterations\$${base64Url.encode(salt)}\$'
        '${base64Url.encode(derived)}';
  }

  /// Verifies [password] against a stored hash.
  ///
  /// Returns false rather than throwing on a malformed record: a corrupt row
  /// must read as "wrong password", never as an unhandled error that leaks
  /// what went wrong.
  static bool verify(String password, String stored) {
    final parts = stored.split(r'$');
    if (parts.length != 4 || parts[0] != 'pbkdf2') return false;

    final iterations = int.tryParse(parts[1]);
    if (iterations == null || iterations <= 0) return false;

    Uint8List salt;
    Uint8List expected;
    try {
      salt = base64Url.decode(parts[2]);
      expected = base64Url.decode(parts[3]);
    } on FormatException {
      return false;
    }

    final derived = _pbkdf2(
      password: utf8.encode(password),
      salt: salt,
      iterations: iterations,
      length: expected.length,
    );
    return constantTimeEquals(derived, expected);
  }

  /// A cryptographically random opaque token.
  static String newToken([int bytes = 32]) {
    final raw = List<int>.generate(bytes, (_) => _random.nextInt(256));
    return base64Url.encode(raw).replaceAll('=', '');
  }

  /// Hashes a token for storage.
  ///
  /// Tokens are bearer credentials, so the database holds only their SHA-256.
  /// A leaked database then cannot be used to impersonate anyone. Unlike a
  /// password this needs no salt or stretching: the token already has 256 bits
  /// of entropy, so there is nothing to brute force.
  static String hashToken(String token) =>
      sha256.convert(utf8.encode(token)).toString();

  /// Compares two byte lists without leaking their contents through timing.
  static bool constantTimeEquals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var difference = 0;
    for (var i = 0; i < a.length; i++) {
      difference |= a[i] ^ b[i];
    }
    return difference == 0;
  }

  /// Constant-time comparison for strings, e.g. token hashes.
  static bool constantTimeEqualsString(String a, String b) =>
      constantTimeEquals(utf8.encode(a), utf8.encode(b));

  static Uint8List _pbkdf2({
    required List<int> password,
    required List<int> salt,
    required int iterations,
    required int length,
  }) {
    final hmac = Hmac(sha256, password);
    final blocks = (length / 32).ceil();
    final output = BytesBuilder();

    for (var block = 1; block <= blocks; block++) {
      // U1 = HMAC(password, salt || INT_32_BE(block))
      final input = <int>[
        ...salt,
        (block >> 24) & 0xFF,
        (block >> 16) & 0xFF,
        (block >> 8) & 0xFF,
        block & 0xFF,
      ];

      var u = Uint8List.fromList(hmac.convert(input).bytes);
      final accumulator = Uint8List.fromList(u);

      for (var i = 1; i < iterations; i++) {
        u = Uint8List.fromList(hmac.convert(u).bytes);
        for (var j = 0; j < accumulator.length; j++) {
          accumulator[j] ^= u[j];
        }
      }
      output.add(accumulator);
    }

    return Uint8List.fromList(output.toBytes().sublist(0, length));
  }
}
