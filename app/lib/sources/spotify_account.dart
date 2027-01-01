import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:xplay_core/xplay_core.dart';

import '../core/app_log.dart';
import 'http_json.dart';
import 'source_models.dart';
import 'spotify_source.dart';

/// One song as Spotify's own library endpoint reports it.
///
/// The thing the account-data export does not have: [addedAt], the moment the
/// user liked the song. Liked Songs is that list in that order, and without
/// this it cannot be reproduced — `YourLibrary.json` carries no dates and its
/// order is not the library's.
@immutable
class SpotifySavedTrack {
  const SpotifySavedTrack({
    required this.track,
    this.addedAt,
    this.position = 0,
  });

  final SourceTrack track;

  /// Null when whatever listed the song did not say.
  final DateTime? addedAt;

  /// [track] carrying [addedAt], for the import.
  SourceTrack get dated => track.withAddedAt(addedAt);

  /// Where the song sits in the list, first at zero.
  ///
  /// Carried explicitly so a list that arrives out of order — a capture whose
  /// entries were written as they were seen — can be put back into it.
  final int position;
}

/// Where a connected account's tokens live between runs.
///
/// The refresh token is the only part worth keeping: access tokens last an
/// hour. It is stored with the rest of the settings, which is also where the
/// sync token and the Spotify secret already are.
@immutable
class SpotifyTokens {
  const SpotifyTokens({
    required this.accessToken,
    required this.refreshToken,
    required this.expiresAt,
  });

  final String accessToken;
  final String? refreshToken;
  final DateTime expiresAt;

  bool get isFresh => DateTime.now().isBefore(expiresAt);
}

/// Reads the signed-in user's own Spotify library.
///
/// Separate from [SpotifySource], which reads *public* playlists with the
/// Client Credentials flow and never involves the account at all. Liked Songs
/// is not public — no token that has not been authorised by the user can see
/// it — so this is the one part of XPlay that signs in.
///
/// The flow is Authorization Code with PKCE:
///
///  * the browser is sent to Spotify's own consent page, so the password is
///    typed into Spotify and never into XPlay;
///  * the redirect comes back to a one-request web server on the loopback
///    interface, which is why the port has to be registered on the developer
///    dashboard and cannot simply be picked at random;
///  * the code is exchanged for tokens using a verifier this process
///    generated, so an application that intercepted the redirect still could
///    not complete the exchange. No client secret is involved.
///
/// Only `user-library-read` is asked for: enough to list saved tracks, and not
/// enough to change anything in the account.
class SpotifyAccount {
  SpotifyAccount({JsonHttp? http})
      : _http = http ?? JsonHttp(serviceName: 'Spotify');

  final JsonHttp _http;

  static const String _tag = 'spotify-account';
  static const String _api = 'api.spotify.com';
  static const String _accounts = 'accounts.spotify.com';

  /// The only permission asked for: read the library, change nothing.
  static const String scope = 'user-library-read';

  /// The loopback port the consent page redirects back to.
  ///
  /// Fixed rather than chosen at run time because Spotify matches the redirect
  /// URI exactly against the one registered for the app, and a URI with a port
  /// that changes every run cannot be registered. `127.0.0.1` rather than
  /// `localhost`: Spotify rejects the latter for new applications.
  static const int redirectPort = 8888;

  static String get redirectUri => 'http://127.0.0.1:$redirectPort/callback';

  /// How long the user has to finish signing in before the server gives up.
  static const Duration consentTimeout = Duration(minutes: 5);

  // -------------------------------------------------------------------- auth

  /// Signs in, returning the tokens for the account that consented.
  ///
  /// [onUrl] is handed the consent URL. The browser is opened on it as well;
  /// the callback exists so the UI can show the link, which is the only way
  /// through if no browser can be launched.
  Future<SpotifyTokens> connect({
    required String clientId,
    void Function(String url)? onUrl,
    Duration timeout = consentTimeout,
  }) async {
    if (clientId.trim().isEmpty) {
      throw ImportFailure.credentialsMissing(service: 'Spotify');
    }

    final verifier = _randomVerifier();
    final challenge = base64Url
        .encode(sha256.convert(ascii.encode(verifier)).bytes)
        .replaceAll('=', '');
    final state = _randomVerifier(length: 16);

    final HttpServer server;
    try {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, redirectPort);
    } on SocketException catch (error, stackTrace) {
      throw NetworkFailure.offline(cause: error, stackTrace: stackTrace);
    }

    final url = Uri.https(_accounts, '/authorize', {
      'client_id': clientId,
      'response_type': 'code',
      'redirect_uri': redirectUri,
      'code_challenge_method': 'S256',
      'code_challenge': challenge,
      'state': state,
      'scope': scope,
    }).toString();

    onUrl?.call(url);
    unawaited(_openBrowser(url));

    try {
      final code = await _awaitCode(server, state).timeout(
        timeout,
        onTimeout: () => throw ImportFailure.credentialsMissing(
          service: 'Spotify',
        ),
      );
      return _exchange({
        'grant_type': 'authorization_code',
        'code': code,
        'redirect_uri': redirectUri,
        'client_id': clientId,
        'code_verifier': verifier,
      });
    } finally {
      await server.close(force: true);
    }
  }

  /// Trades a refresh token for a usable access token.
  ///
  /// Spotify may or may not issue a new refresh token here; when it does not,
  /// the old one stays valid, which is why [SpotifyTokens.refreshToken] is
  /// allowed to come back null and the caller keeps what it had.
  Future<SpotifyTokens> refresh({
    required String clientId,
    required String refreshToken,
  }) =>
      _exchange({
        'grant_type': 'refresh_token',
        'refresh_token': refreshToken,
        'client_id': clientId,
      });

  Future<SpotifyTokens> _exchange(Map<String, String> fields) async {
    final json = await _http.postForm(
      Uri.https(_accounts, '/api/token'),
      fields,
      headers: const {'Content-Type': 'application/x-www-form-urlencoded'},
    );

    final token = json?['access_token'] as String?;
    if (token == null) {
      log.warn(_tag, 'token exchange refused: ${json?['error']}');
      throw ImportFailure.credentialsMissing(service: 'Spotify');
    }

    return SpotifyTokens(
      accessToken: token,
      refreshToken: json?['refresh_token'] as String?,
      expiresAt: DateTime.now().add(
        // A minute early, so a pull of a thousand songs cannot expire midway.
        Duration(seconds: ((json?['expires_in'] as num?)?.toInt() ?? 3600) - 60),
      ),
    );
  }

  /// Serves the one request the consent page redirects to.
  ///
  /// Everything else that arrives — a favicon, a stray probe — is answered 404
  /// and ignored, so an unrelated request cannot end the wait.
  Future<String> _awaitCode(HttpServer server, String state) async {
    await for (final request in server) {
      if (request.uri.path != '/callback') {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        continue;
      }

      final code = request.uri.queryParameters['code'];
      final error = request.uri.queryParameters['error'];
      final returned = request.uri.queryParameters['state'];

      // The state proves the redirect belongs to the request this process
      // started, rather than to something else that reached the port.
      final ok = code != null && returned == state;
      request.response
        ..statusCode = HttpStatus.ok
        ..headers.contentType = ContentType.html
        ..write(_page(ok ? null : error ?? 'the response did not match'));
      await request.response.close();

      if (ok) return code;
      throw ImportFailure.credentialsMissing(service: 'Spotify');
    }
    throw ImportFailure.credentialsMissing(service: 'Spotify');
  }

  static String _page(String? error) => '''
<!doctype html><meta charset="utf-8">
<title>XPlay</title>
<body style="font:15px system-ui;padding:3rem;max-width:32rem;margin:auto">
<h2>${error == null ? 'XPlay is connected' : 'Sign-in did not finish'}</h2>
<p>${error == null ? 'Your Liked Songs can now be read, in the order you liked them. You can close this tab and go back to XPlay.' : 'Spotify said: ${const HtmlEscape().convert(error)}'}</p>
</body>''';

  static String _randomVerifier({int length = 64}) {
    const alphabet =
        'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~';
    final random = Random.secure();
    return String.fromCharCodes([
      for (var i = 0; i < length; i++)
        alphabet.codeUnitAt(random.nextInt(alphabet.length)),
    ]);
  }

  /// Opens [url] in whatever the desktop uses for links.
  ///
  /// Deliberately best-effort and deliberately not a new dependency: the UI
  /// shows the same URL for copying, and a failure here is a link that has to
  /// be pasted rather than a sign-in that cannot happen.
  Future<void> _openBrowser(String url) async {
    try {
      if (Platform.isWindows) {
        await Process.run('cmd', ['/c', 'start', '', url]);
      } else if (Platform.isMacOS) {
        await Process.run('open', [url]);
      } else if (Platform.isLinux) {
        await Process.run('xdg-open', [url]);
      }
    } on ProcessException catch (error) {
      log.warn(_tag, 'could not open a browser', error);
    }
  }

  // ------------------------------------------------------------------ library

  /// Every saved track, newest first, with the date it was saved.
  ///
  /// Spotify returns Liked Songs in exactly the order its own app shows them,
  /// fifty at a time. [onProgress] is called with how many have arrived and
  /// the total the first page reported, so a library of a few thousand can
  /// show where it is.
  Future<List<SpotifySavedTrack>> savedTracks({
    required String accessToken,
    void Function(int done, int total)? onProgress,
  }) async {
    final saved = <SpotifySavedTrack>[];
    var offset = 0;
    var total = 0;

    while (true) {
      final page = await _get(
        '/v1/me/tracks',
        {'limit': '50', 'offset': '$offset', 'market': 'from_token'},
        accessToken,
      );
      if (page == null) break;

      total = (page['total'] as num?)?.toInt() ?? total;
      final items = page['items'];
      if (items is! List || items.isEmpty) break;

      for (final item in items) {
        if (item is! Map) continue;
        final parsed = _savedTrack(item.cast<String, Object?>(), saved.length);
        if (parsed != null) saved.add(parsed);
      }

      offset += items.length;
      onProgress?.call(saved.length, total);
      if (page['next'] == null) break;
    }

    log.info(_tag, 'read ${saved.length} liked songs from the account');
    return saved;
  }

  Future<Map<String, Object?>?> _get(
    String path,
    Map<String, String> query,
    String accessToken,
  ) async {
    try {
      return await _http.getObject(
        Uri.https(_api, path, query),
        headers: {'Authorization': 'Bearer $accessToken'},
      );
    } on XPlayFailure catch (failure) {
      // 401 on a token this fresh means consent was withdrawn or the scope is
      // wrong; either way the answer is to connect the account again.
      if (failure.code == 'network.server.401' ||
          failure.code == 'network.server.403') {
        throw ImportFailure.credentialsMissing(service: 'Spotify');
      }
      rethrow;
    }
  }

  static SpotifySavedTrack? _savedTrack(Map<String, Object?> item, int position) {
    final track = item['track'];
    if (track is! Map) return null;

    final id = track['id'] as String?;
    final name = (track['name'] as String?)?.trim();
    if (id == null || name == null || name.isEmpty) return null;

    final album = track['album'];
    final albumName =
        album is Map ? (album['name'] as String?)?.trim() : null;
    final released = album is Map ? album['release_date'] as String? : null;

    return SpotifySavedTrack(
      // Read the same way [SpotifySource] reads a playlist entry, so a song
      // that arrives both ways is described identically. The length and the
      // cover come with it, which the export never carried: an imported
      // library used to sit at 0:00 until every song had been downloaded.
      track: SourceTrack(
        ref: SourceRef(
          provider: 'spotify',
          id: id,
          url: 'https://open.spotify.com/track/$id',
        ),
        title: name,
        artist: _firstArtist(track['artists']) ?? 'Unknown artist',
        album: albumName == null || albumName.isEmpty ? null : albumName,
        duration: Duration(
          milliseconds: (track['duration_ms'] as num?)?.toInt() ?? 0,
        ),
        artworkUrl: album is Map ? _artwork(album['images']) : null,
        year: released != null && released.length >= 4
            ? int.tryParse(released.substring(0, 4))
            : null,
      ),
      addedAt: spotifyDate(item['added_at']),
      position: position,
    );
  }

  static String? _firstArtist(Object? artists) {
    if (artists is! List || artists.isEmpty) return null;
    final first = artists.first;
    return first is Map ? first['name'] as String? : null;
  }

  /// The largest cover offered; Spotify lists them widest first.
  static String? _artwork(Object? images) {
    if (images is! List || images.isEmpty) return null;
    final first = images.first;
    return first is Map ? first['url'] as String? : null;
  }
}
