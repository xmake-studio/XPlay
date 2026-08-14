import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show ChangeNotifier, immutable;

import '../core/app_log.dart';

/// What a configured cookies file amounts to, for the settings screen to say.
enum YoutubeSessionStatus {
  /// No file configured. The app runs anonymously, as it always has.
  none('Not configured'),

  /// A path is set but the file could not be read.
  unreadable('File missing or unreadable'),

  /// Parsed, but without the cookies that make a request signed in. Usually an
  /// export taken while signed out, or from the wrong site.
  incomplete('No YouTube sign-in found in that file'),

  /// Every sign-in cookie has passed its expiry date.
  expired('Session expired — export a fresh file'),

  /// Usable.
  ready('Signed in');

  const YoutubeSessionStatus(this.label);

  final String label;

  bool get isUsable => this == YoutubeSessionStatus.ready;
}

/// A signed-in YouTube session, read from a `cookies.txt` export.
///
/// ## Why a file rather than reading the browser
///
/// Chrome 127 bound its cookie encryption key to the Chrome process itself, so
/// a copy of the cookie database decrypts to nothing outside it. That change
/// broke every external reader, yt-dlp's `--cookies-from-browser chrome`
/// included, and there is no clean local way around it. Edge is Chromium and
/// behaves the same. An exported file is the one route that works from any
/// browser, and it is also the only one that works on Android.
///
/// ## What the session is worth
///
/// It removes a class of failure rather than raising a ceiling. Anonymous
/// requests get told "sign in to confirm you're not a bot" on individual
/// videos, which is a hard refusal no amount of patience fixes. Signed in,
/// those become ordinary answers. The account is then metered in its own
/// right, which is why this ships alongside the pacing rather than instead of
/// it — the two solve different halves, and neither alone is enough.
@immutable
class YoutubeSession {
  const YoutubeSession._(this._cookies);

  /// Cookie name to value, already filtered to the live, relevant ones.
  final Map<String, String> _cookies;

  static const String _tag = 'youtube';

  static const String _origin = 'https://www.youtube.com';

  /// The cookie that authenticates an InnerTube request. Without it the rest
  /// are just a session id and the request is anonymous with extra steps.
  static const String _authCookie = 'SAPISID';

  /// The first-party and third-party variants Google now sends alongside
  /// [_authCookie]. Present on a current export; absent on an old one, which
  /// still works.
  static const String _authCookie1p = '__Secure-1PAPISID';
  static const String _authCookie3p = '__Secure-3PAPISID';

  /// Cookies worth carrying. Everything else in an export is analytics and
  /// preferences, and sending a hundred of them is its own fingerprint.
  static const Set<String> _wanted = {
    'SID',
    'HSID',
    'SSID',
    'APISID',
    'SAPISID',
    'LOGIN_INFO',
    'PREF',
    'VISITOR_INFO1_LIVE',
    'VISITOR_PRIVACY_METADATA',
    '__Secure-1PSID',
    '__Secure-3PSID',
    '__Secure-1PAPISID',
    '__Secure-3PAPISID',
    '__Secure-1PSIDTS',
    '__Secure-3PSIDTS',
    '__Secure-1PSIDCC',
    '__Secure-3PSIDCC',
  };

  /// Reads a session from the Netscape-format file at [path].
  ///
  /// Never throws: a session is an enhancement, and a bad file must leave the
  /// app exactly where it would have been without one.
  static (YoutubeSession?, YoutubeSessionStatus) load(String? path) {
    if (path == null || path.trim().isEmpty) {
      return (null, YoutubeSessionStatus.none);
    }

    final String contents;
    try {
      contents = File(path).readAsStringSync();
    } on Object catch (error) {
      log.info(_tag, 'could not read cookies file: $error');
      return (null, YoutubeSessionStatus.unreadable);
    }

    return parse(contents);
  }

  /// Parses the contents of a Netscape cookie file.
  ///
  /// The format is tab-separated: domain, whether subdomains are included,
  /// path, whether it is https-only, expiry as a unix timestamp, name, value.
  /// Comment lines start with `#`, with one exception — several exporters mark
  /// http-only cookies by prefixing the domain with `#HttpOnly_`, and dropping
  /// those would throw away the sign-in cookies, which are all http-only.
  static (YoutubeSession?, YoutubeSessionStatus) parse(
    String contents, {
    DateTime? now,
  }) {
    final at = now ?? DateTime.now();
    final cookies = <String, String>{};
    var sawSignIn = false;

    for (final raw in const LineSplitter().convert(contents)) {
      var line = raw.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('#HttpOnly_')) {
        line = line.substring('#HttpOnly_'.length);
      } else if (line.startsWith('#')) {
        continue;
      }

      final fields = line.split('\t');
      if (fields.length < 7) continue;

      final domain = fields[0].toLowerCase();
      if (!domain.endsWith('youtube.com') && !domain.endsWith('google.com')) {
        continue;
      }

      final name = fields[5];
      if (!_wanted.contains(name)) continue;

      final value = fields.sublist(6).join('\t');
      if (value.isEmpty) continue;

      // Zero means a session cookie, which has no expiry rather than one in
      // 1970. Those are the short-lived ones and they are still worth sending.
      final expirySeconds = int.tryParse(fields[4]) ?? 0;
      if (expirySeconds > 0) {
        final expiry =
            DateTime.fromMillisecondsSinceEpoch(expirySeconds * 1000, isUtc: true);
        if (expiry.isBefore(at.toUtc())) {
          if (name == _authCookie) sawSignIn = true;
          continue;
        }
      }

      if (name == _authCookie) sawSignIn = true;
      cookies[name] = value;
    }

    if (cookies.containsKey(_authCookie)) {
      log.info(_tag, 'loaded a signed-in session (${cookies.length} cookies)');
      return (YoutubeSession._(cookies), YoutubeSessionStatus.ready);
    }

    // Telling "you exported this signed out" apart from "this was fine last
    // month" is the difference between the user re-exporting and the user
    // signing in first, so the two are reported separately.
    return (
      null,
      sawSignIn ? YoutubeSessionStatus.expired : YoutubeSessionStatus.incomplete,
    );
  }

  /// Headers that make a request carry this session.
  ///
  /// Rebuilt per call because the authorisation is a hash over the current
  /// second; a cached one is refused as soon as it ages out.
  Map<String, String> headers() => {
        'Cookie': [
          for (final entry in _cookies.entries) '${entry.key}=${entry.value}',
        ].join('; '),
        'Authorization': _authorization(),
        'X-Goog-AuthUser': '0',
        'Origin': _origin,
        'Referer': '$_origin/',
      };

  /// Google's `SAPISIDHASH` scheme: a SHA-1 over the timestamp, the cookie and
  /// the origin, sent with the timestamp so the other end can recompute it.
  ///
  /// The first-party and third-party variants are appended when their cookies
  /// are present. A browser sends all three, and matching that costs one hash
  /// each.
  String _authorization() {
    final seconds = DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000;
    final parts = <String>[];

    for (final (scheme, cookie) in const [
      ('SAPISIDHASH', _authCookie),
      ('SAPISID1PHASH', _authCookie1p),
      ('SAPISID3PHASH', _authCookie3p),
    ]) {
      final value = _cookies[cookie];
      if (value == null) continue;
      final digest = sha1.convert(utf8.encode('$seconds $value $_origin'));
      parts.add('$scheme ${seconds}_$digest');
    }

    return parts.join(' ');
  }

  /// How many cookies are being carried, for the settings screen.
  int get cookieCount => _cookies.length;

  /// Whether the export came from a current browser, which is worth saying
  /// because an old one still authenticates but is refused more often.
  bool get isModern =>
      _cookies.containsKey(_authCookie1p) || _cookies.containsKey(_authCookie3p);
}

/// Holds the session in use, so a new cookies file takes effect at once.
///
/// The registry is built once at boot and handed to the download queue, the
/// importer and the matcher, all of which keep it. Rebuilding it to pick up a
/// new file would mean rebuilding those too, so the mutable part is put behind
/// this instead: the source asks the store on every request, and pointing the
/// store at a different file is the whole of "apply the change".
class YoutubeSessionStore extends ChangeNotifier {
  YoutubeSessionStore([String? path]) {
    load(path);
  }

  YoutubeSession? _session;
  YoutubeSessionStatus _status = YoutubeSessionStatus.none;

  YoutubeSession? get session => _session;
  YoutubeSessionStatus get status => _status;

  /// Reads [path], replacing whatever was loaded before.
  ///
  /// A path that does not parse leaves no session at all rather than the
  /// previous one: carrying on with cookies the user thinks they have replaced
  /// is the kind of thing that gets debugged for an hour.
  void load(String? path) {
    final (session, status) = YoutubeSession.load(path);
    _session = session;
    _status = status;
    notifyListeners();
  }
}
