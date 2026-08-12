import 'dart:math';

/// Identifier and filename helpers.
///
/// XPlay generates ids on the client rather than the server so the app works
/// fully offline and a track keeps the same identity once it syncs.
abstract final class Ids {
  static final Random _random = Random.secure();

  /// A random RFC 4122 version 4 UUID.
  ///
  /// Hand-rolled rather than pulling in a package: it is twenty lines and this
  /// is the only thing the app needed from one.
  static String uuid() {
    final bytes = List<int>.generate(16, (_) => _random.nextInt(256));
    // Version 4.
    bytes[6] = (bytes[6] & 0x0F) | 0x40;
    // Variant 10xx.
    bytes[8] = (bytes[8] & 0x3F) | 0x80;

    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
        '${hex.substring(12, 16)}-${hex.substring(16, 20)}-'
        '${hex.substring(20)}';
  }

  /// A short, URL-safe random token. Used for device ids and cache keys.
  static String token([int length = 16]) {
    const alphabet = 'abcdefghijklmnopqrstuvwxyz0123456789';
    return List.generate(
      length,
      (_) => alphabet[_random.nextInt(alphabet.length)],
    ).join();
  }

  /// Turns arbitrary text into something safe to use as a file name on both
  /// Windows and Android.
  ///
  /// Windows is the stricter of the two: it forbids `\ / : * ? " < > |`,
  /// trailing dots and spaces, and a set of reserved device names.
  static String safeFileName(String input, {int maxLength = 120}) {
    var name = input
        .replaceAll(RegExp(r'[\\/:*?"<>|]'), '-')
        .replaceAll(RegExp(r'[\x00-\x1F]'), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();

    // Windows reserved device names, with or without an extension.
    const reserved = {
      'CON', 'PRN', 'AUX', 'NUL',
      'COM1', 'COM2', 'COM3', 'COM4', 'COM5', 'COM6', 'COM7', 'COM8', 'COM9',
      'LPT1', 'LPT2', 'LPT3', 'LPT4', 'LPT5', 'LPT6', 'LPT7', 'LPT8', 'LPT9',
    };
    if (reserved.contains(name.toUpperCase())) name = '_$name';

    // Trailing dots and spaces are silently stripped by Windows, which would
    // make the stored path disagree with the real one.
    name = name.replaceAll(RegExp(r'[. ]+$'), '');

    if (name.length > maxLength) name = name.substring(0, maxLength).trim();
    return name.isEmpty ? 'untitled' : name;
  }

  /// Lowercase, punctuation-free key for fuzzy matching titles between
  /// services, e.g. matching a Spotify track to a YouTube result.
  static String matchKey(String input) => input
      .toLowerCase()
      // Drop bracketed qualifiers: "(Official Video)", "[HD]", "(Remastered)".
      .replaceAll(RegExp(r'[\(\[][^\)\]]*[\)\]]'), ' ')
      // Apostrophes are deleted rather than turned into spaces, so "Don't"
      // becomes "dont" and matches a provider that writes it without one.
      // Splitting it into "don t" would fail every such comparison.
      .replaceAll(RegExp("['’ʼ`]"), '')
      .replaceAll(RegExp(r'[^a-z0-9\s]'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
}
