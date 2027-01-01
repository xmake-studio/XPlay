import 'dart:convert';

import 'package:xplay_core/xplay_core.dart';

import '../core/app_log.dart';
import 'http_json.dart';
import 'source_models.dart';
import 'track_source.dart';

/// Reads playlists, albums and tracks from Spotify.
///
/// Spotify does not hand out downloadable audio, and XPlay does not try to
/// take any: this reads the *track list* only. The import pipeline then finds
/// each song on a source that does provide audio. That is the only way this
/// can work, and it is worth being explicit about.
///
/// Uses the Client Credentials flow, which needs an app id and secret from the
/// user's own Spotify developer dashboard but never asks for their password
/// and never touches their account.
class SpotifySource implements CollectionSource {
  SpotifySource({
    required String? clientId,
    required String? clientSecret,
    JsonHttp? http,
  })  : _clientId = clientId,
        _clientSecret = clientSecret,
        _http = http ?? JsonHttp(serviceName: 'Spotify');

  final String? _clientId;
  final String? _clientSecret;
  final JsonHttp _http;

  static const String _tag = 'spotify';
  static const String _api = 'api.spotify.com';

  String? _token;
  DateTime? _tokenExpiry;

  bool get isConfigured =>
      (_clientId?.isNotEmpty ?? false) && (_clientSecret?.isNotEmpty ?? false);

  @override
  bool handles(String url) => _parseLink(url) != null;

  @override
  Future<SourceCollection> collection(String url) async {
    final link = _parseLink(url);
    if (link == null) throw ImportFailure.unrecognisedLink(input: url);

    if (!isConfigured) {
      throw ImportFailure.credentialsMissing(service: 'Spotify');
    }

    return switch (link.kind) {
      _SpotifyKind.playlist => _playlist(link.id, url),
      _SpotifyKind.album => _album(link.id, url),
      _SpotifyKind.track => _singleTrack(link.id, url),
    };
  }

  // ------------------------------------------------------------------- auth

  Future<String> _accessToken() async {
    final existing = _token;
    final expiry = _tokenExpiry;
    if (existing != null && expiry != null && DateTime.now().isBefore(expiry)) {
      return existing;
    }

    final basic = base64Encode(utf8.encode('$_clientId:$_clientSecret'));
    final json = await _http.postForm(
      Uri.https('accounts.spotify.com', '/api/token'),
      const {'grant_type': 'client_credentials'},
      headers: {'Authorization': 'Basic $basic'},
    );

    final token = json?['access_token'] as String?;
    if (token == null) {
      throw ImportFailure.credentialsMissing(service: 'Spotify');
    }

    final expiresIn = (json?['expires_in'] as num?)?.toInt() ?? 3600;
    _token = token;
    // Refresh a minute early so a long import cannot expire mid-flight.
    _tokenExpiry = DateTime.now().add(Duration(seconds: expiresIn - 60));
    return token;
  }

  Future<Map<String, Object?>?> _get(String path, [Map<String, String>? query]) async {
    final token = await _accessToken();
    try {
      return await _http.getObject(
        Uri.https(_api, path, query),
        headers: {'Authorization': 'Bearer $token'},
      );
    } on XPlayFailure catch (failure) {
      // A 401 here means the token was rejected despite being fresh, which in
      // practice means the credentials themselves are wrong.
      if (failure.code == 'network.server.401') {
        throw ImportFailure.credentialsMissing(service: 'Spotify');
      }
      rethrow;
    }
  }

  // -------------------------------------------------------------- fetching

  Future<SourceCollection> _playlist(String id, String url) async {
    final header = await _get('/v1/playlists/$id', {'fields': 'name,description,owner(display_name),images'});
    if (header == null) throw ImportFailure.privatePlaylist(service: 'Spotify');

    final tracks = <SourceTrack>[];
    var offset = 0;

    // Spotify pages at 100; a large playlist needs several passes.
    while (true) {
      final page = await _get('/v1/playlists/$id/tracks', {
        'limit': '100',
        'offset': '$offset',
        'fields': 'items(added_at,track(id,name,duration_ms,artists(name),'
            'album(name,release_date,images))),next',
      });
      if (page == null) break;

      final items = page['items'];
      if (items is! List || items.isEmpty) break;

      for (final item in items) {
        if (item is! Map) continue;
        final track = item['track'];
        if (track is! Map) continue;
        final parsed = _toSourceTrack(
          track.cast<String, Object?>(),
          addedAt: spotifyDate(item['added_at']),
        );
        if (parsed != null) tracks.add(parsed);
      }

      if (page['next'] == null) break;
      offset += 100;
    }

    if (tracks.isEmpty) throw ImportFailure.privatePlaylist(service: 'Spotify');
    log.info(_tag, 'playlist "${header['name']}": ${tracks.length} tracks');

    return SourceCollection(
      title: header['name'] as String? ?? 'Spotify playlist',
      author: (header['owner'] as Map?)?['display_name'] as String?,
      description: header['description'] as String?,
      artworkUrl: _firstImage(header['images']),
      sourceUrl: url,
      tracks: tracks,
      origin: PlaylistOrigin.spotify,
    );
  }

  Future<SourceCollection> _album(String id, String url) async {
    final album = await _get('/v1/albums/$id');
    if (album == null) throw NotFoundFailure(what: 'that Spotify album');

    final items = (album['tracks'] as Map?)?['items'];
    final albumName = album['name'] as String?;
    final releaseDate = album['release_date'] as String?;
    final artwork = _firstImage(album['images']);

    final tracks = <SourceTrack>[];
    if (items is List) {
      for (final item in items) {
        if (item is! Map) continue;
        final parsed = _toSourceTrack(
          item.cast<String, Object?>(),
          albumOverride: albumName,
          artworkOverride: artwork,
          releaseDateOverride: releaseDate,
        );
        if (parsed != null) tracks.add(parsed);
      }
    }

    return SourceCollection(
      title: albumName ?? 'Spotify album',
      author: _firstArtist(album['artists']),
      artworkUrl: artwork,
      sourceUrl: url,
      tracks: tracks,
      origin: PlaylistOrigin.spotify,
    );
  }

  Future<SourceCollection> _singleTrack(String id, String url) async {
    final track = await _get('/v1/tracks/$id');
    if (track == null) throw NotFoundFailure(what: 'that Spotify track');

    final parsed = _toSourceTrack(track);
    if (parsed == null) throw NotFoundFailure(what: 'that Spotify track');

    return SourceCollection(
      title: parsed.title,
      author: parsed.artist,
      artworkUrl: parsed.artworkUrl,
      sourceUrl: url,
      tracks: [parsed],
      origin: PlaylistOrigin.spotify,
    );
  }

  SourceTrack? _toSourceTrack(
    Map<String, Object?> json, {
    String? albumOverride,
    String? artworkOverride,
    String? releaseDateOverride,
    DateTime? addedAt,
  }) {
    final name = json['name'] as String?;
    if (name == null || name.isEmpty) return null;

    // Local files added to a Spotify playlist have no id and cannot be matched.
    final id = json['id'] as String?;
    if (id == null) return null;

    final album = json['album'] as Map?;
    final releaseDate =
        releaseDateOverride ?? album?['release_date'] as String?;

    return SourceTrack(
      ref: SourceRef(
        provider: 'spotify',
        id: id,
        url: 'https://open.spotify.com/track/$id',
      ),
      title: name,
      artist: _firstArtist(json['artists']) ?? 'Unknown artist',
      album: albumOverride ?? album?['name'] as String?,
      duration: Duration(
        milliseconds: (json['duration_ms'] as num?)?.toInt() ?? 0,
      ),
      artworkUrl: artworkOverride ?? _firstImage(album?['images']),
      year: releaseDate != null && releaseDate.length >= 4
          ? int.tryParse(releaseDate.substring(0, 4))
          : null,
      addedAt: addedAt,
    );
  }

  static String? _firstArtist(Object? artists) {
    if (artists is! List || artists.isEmpty) return null;
    final first = artists.first;
    return first is Map ? first['name'] as String? : null;
  }

  static String? _firstImage(Object? images) {
    if (images is! List || images.isEmpty) return null;
    final first = images.first;
    return first is Map ? first['url'] as String? : null;
  }

  // ------------------------------------------------------------ url parsing

  static ({_SpotifyKind kind, String id})? _parseLink(String url) {
    final trimmed = url.trim();

    // spotify:playlist:37i9dQ...
    final uri = RegExp(r'^spotify:(playlist|album|track):([A-Za-z0-9]+)')
        .firstMatch(trimmed);
    if (uri != null) {
      return (kind: _kindOf(uri.group(1)!), id: uri.group(2)!);
    }

    // https://open.spotify.com/playlist/37i9dQ...?si=...
    final web = RegExp(
      r'open\.spotify\.com/(?:intl-[a-z]{2}/)?(playlist|album|track)/([A-Za-z0-9]+)',
    ).firstMatch(trimmed);
    if (web != null) {
      return (kind: _kindOf(web.group(1)!), id: web.group(2)!);
    }

    return null;
  }

  static _SpotifyKind _kindOf(String raw) => switch (raw) {
        'album' => _SpotifyKind.album,
        'track' => _SpotifyKind.track,
        _ => _SpotifyKind.playlist,
      };

  @override
  void close() => _http.close();
}

enum _SpotifyKind { playlist, album, track }

/// Reads the date a song was added to a Spotify list.
///
/// Null for anything before Spotify existed: its own playlists and very old
/// entries report 1970, which means "unknown" and not fifty years ago.
DateTime? spotifyDate(Object? raw) {
  final date = raw is String ? DateTime.tryParse(raw)?.toUtc() : null;
  return date == null || date.year < 2006 ? null : date;
}
