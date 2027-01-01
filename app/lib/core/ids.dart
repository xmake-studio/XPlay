import 'dart:math';

import 'package:xplay_core/xplay_core.dart';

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
  ///
  /// Letters and digits of *every* script survive, not only ASCII ones. This
  /// was `[^a-z0-9\s]` until it was noticed what that does to a library that is
  /// half Cyrillic: "Целуй меня" reduces to the empty string, and so does every
  /// candidate it is compared against — so every candidate matched exactly,
  /// scoring full marks on title and artist alike. A track with a Russian name
  /// was therefore matched, and given cover art, on duration alone. The same
  /// held for Greek, Japanese, Hebrew and anything else outside ASCII.
  ///
  static String matchKey(String input) => fold(input)
      // Drop bracketed qualifiers: "(Official Video)", "[HD]", "(Remastered)".
      .replaceAll(RegExp(r'[\(\[][^\)\]]*[\)\]]'), ' ')
      // Apostrophes are deleted rather than turned into spaces, so "Don't"
      // becomes "dont" and matches a provider that writes it without one.
      // Splitting it into "don t" would fail every such comparison.
      .replaceAll(RegExp("['’ʼ`]"), '')
      .replaceAll(RegExp(r'[^\p{L}\p{N}\s]', unicode: true), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();

  /// [matchKey] with Latin diacritics dropped: "Hai Phút Hơn" and the
  /// "Hai Phut Hon" most uploads write become the same name.
  static String plainKey(String input) {
    final key = matchKey(input);
    final out = StringBuffer();
    for (final rune in key.runes) {
      // Combining marks, for text that arrives decomposed.
      if (rune >= 0x300 && rune <= 0x36F) continue;
      final char = String.fromCharCode(rune);
      out.write(_plainLetters[char] ?? char);
    }
    return out.toString();
  }

  static final Map<String, String> _plainLetters = {
    for (final MapEntry(key: plain, value: marked) in const {
      'a': 'àáâãäåāăąạảấầẩẫậắằẳẵặ',
      'c': 'çćč',
      'd': 'đď',
      'e': 'èéêëēęěẹẻẽếềểễệ',
      'g': 'ğ',
      'i': 'ìíîïīıỉịĩ',
      'l': 'ł',
      'n': 'ñńň',
      'o': 'òóôõöøōőơọỏốồổỗộớờởỡợ',
      'r': 'ř',
      's': 'śşšș',
      't': 'ťțţ',
      'u': 'ùúûüūůűưụủũứừửữự',
      'y': 'ýÿỳỵỷỹ',
      'z': 'źżž',
    }.entries)
      for (final char in marked.split('')) char: plain,
  };

  /// A spelling-independent form of a name for comparing one written in
  /// Cyrillic with its transliteration: "Юлия Савичева" and "Yulia Savicheva"
  /// give the same string.
  ///
  /// The soft letters are dropped rather than mapped, because that is where
  /// the romanisation systems disagree — Yulia, Iuliia, Yuliya.
  static String romanKey(String input) {
    final out = StringBuffer();
    for (final char in plainKey(input).split('')) {
      out.write(_cyrillic[char] ?? char);
    }
    return out
        .toString()
        .replaceAll('x', 'ks')
        .replaceAll(RegExp('[yj]'), '')
        .replaceAllMapped(RegExp(r'(\p{L})\1+', unicode: true), (m) => m[1]!);
  }

  static bool hasCyrillic(String input) =>
      RegExp(r'\p{Script=Cyrillic}', unicode: true).hasMatch(input);

  static const Map<String, String> _cyrillic = {
    'а': 'a', 'б': 'b', 'в': 'v', 'г': 'g', 'д': 'd', 'е': 'e', 'ж': 'zh',
    'з': 'z', 'и': 'i', 'й': '', 'к': 'k', 'л': 'l', 'м': 'm', 'н': 'n',
    'о': 'o', 'п': 'p', 'р': 'r', 'с': 's', 'т': 't', 'у': 'u', 'ф': 'f',
    'х': 'kh', 'ц': 'ts', 'ч': 'ch', 'ш': 'sh', 'щ': 'shch', 'ъ': '',
    'ы': '', 'ь': '', 'э': 'e', 'ю': 'u', 'я': 'a', 'і': 'i', 'ї': 'i',
    'є': 'e', 'ґ': 'g', 'ў': 'u',
  };

  /// Comparable form of [input], for holding text the user typed against text
  /// a provider or the database holds.
  ///
  /// The rule itself lives in [TextSearch.fold], which the shared package owns
  /// because the SQL search and the in-memory one both have to obey it. This
  /// is the app's name for it, and is what `AppDatabase` registers as a SQL
  /// function so a query can call it.
  static String fold(String input) => TextSearch.fold(input);
}
