import 'dart:async';

import 'package:http/http.dart' as http;
import 'package:xplay_core/xplay_core.dart';

import '../core/app_log.dart';
import 'http_json.dart';
import 'source_models.dart';
import 'title_parser.dart';
import 'track_source.dart';

/// Reads playlists, albums and tracks from a pasted Deezer link.
///
/// The Spotify import's twin, minus the part that makes Spotify's awkward:
/// Deezer's public API needs no app, no key and no sign-in to read a public
/// playlist, so a link simply works. Like Spotify, Deezer is a track list here
/// and never audio — each entry is matched to a source that serves audio when
/// its download starts, with the length Deezer reports to check it against.
class DeezerLinkSource implements CollectionSource {
  DeezerLinkSource({
    http.Client? httpClient,
    JsonHttp? json,
    Duration refusalPause = const Duration(milliseconds: 700),
  }) : _injectedHttp = httpClient,
       _json = json ?? JsonHttp(serviceName: 'Deezer', client: httpClient),
       _refusalPause = refusalPause;

  /// How long to wait before asking again after the CDN turned a request
  /// away, multiplied by the attempt. See [_fetch].
  final Duration _refusalPause;

  /// How many times one request is made before a refusal is believed.
  static const int _attempts = 4;

  static const String _tag = 'deezer';
  static const String _api = 'api.deezer.com';

  final http.Client? _injectedHttp;
  http.Client? _ownHttp;
  final JsonHttp _json;

  http.Client get _http => _injectedHttp ?? (_ownHttp ??= http.Client());

  /// Page size the API allows for a track list.
  static const int _page = 100;

  /// The most tracks one link imports. Deezer's own ceiling on a playlist is
  /// ten thousand, which this would page through at a hundred a request.
  static const int _maxTracks = 10000;

  @override
  bool handles(String url) => isLink(url);

  @override
  Future<SourceCollection> collection(String url) async {
    final link = parseLink(await _expandShortLink(url));
    if (link == null) throw ImportFailure.unrecognisedLink(input: url);

    return switch (link.kind) {
      'playlist' => _playlist(link.id, url),
      'album' => _album(link.id, url),
      'artist' => _artistTop(link.id, url),
      _ => _singleTrack(link.id, url),
    };
  }

  Future<SourceCollection> _playlist(String id, String url) async {
    final header = await _get('/playlist/$id');
    final tracks = await _pagedTracks('/playlist/$id/tracks');
    if (tracks.isEmpty) throw ImportFailure.privatePlaylist(service: 'Deezer');

    log.info(_tag, 'playlist "${header['title']}": ${tracks.length} tracks');
    return SourceCollection(
      title: (header['title'] as String?)?.trim() ?? 'Deezer playlist',
      author: (header['creator'] as Map?)?['name'] as String?,
      description: header['description'] as String?,
      artworkUrl: (header['picture_xl'] ?? header['picture_big']) as String?,
      sourceUrl: url,
      tracks: tracks,
      origin: PlaylistOrigin.deezer,
    );
  }

  Future<SourceCollection> _album(String id, String url) async {
    final album = await _get('/album/$id');
    final title = (album['title'] as String?)?.trim();
    final artwork = (album['cover_xl'] ?? album['cover_big']) as String?;
    final year = _yearOf(album['release_date'] as String?);

    // A track in an album's own list does not repeat the album it is in.
    final tracks = [
      for (final track in await _pagedTracks('/album/$id/tracks'))
        _withAlbum(track, album: title, artwork: artwork, year: year),
    ];
    if (tracks.isEmpty) throw NotFoundFailure(what: 'that Deezer album');

    return SourceCollection(
      title: title ?? 'Deezer album',
      author: (album['artist'] as Map?)?['name'] as String?,
      artworkUrl: artwork,
      sourceUrl: url,
      tracks: tracks,
      origin: PlaylistOrigin.deezer,
    );
  }

  /// An artist link imports what Deezer calls their top tracks: the fifty
  /// most played, which is what "this artist" means to most people pasting
  /// one. Their whole catalogue is an album link at a time.
  Future<SourceCollection> _artistTop(String id, String url) async {
    final artist = await _get('/artist/$id');
    final top = await _get('/artist/$id/top', {'limit': '50'});
    final tracks = _tracksIn(top['data']);
    if (tracks.isEmpty) throw NotFoundFailure(what: 'tracks by that artist');

    return SourceCollection(
      title: (artist['name'] as String?)?.trim() ?? 'Deezer artist',
      author: 'Top tracks',
      artworkUrl: (artist['picture_xl'] ?? artist['picture_big']) as String?,
      sourceUrl: url,
      tracks: tracks,
      origin: PlaylistOrigin.deezer,
    );
  }

  Future<SourceCollection> _singleTrack(String id, String url) async {
    final json = await _get('/track/$id');
    final track = _toSourceTrack(json);
    if (track == null) throw NotFoundFailure(what: 'that Deezer track');
    return SourceCollection(
      title: track.title,
      author: track.artist,
      artworkUrl: track.artworkUrl,
      sourceUrl: url,
      tracks: [track],
      origin: PlaylistOrigin.deezer,
    );
  }

  /// Every page of a track list, following the API's own `next` links.
  Future<List<SourceTrack>> _pagedTracks(String path) async {
    final tracks = <SourceTrack>[];
    var index = 0;
    while (tracks.length < _maxTracks) {
      final page = await _get(path, {'index': '$index', 'limit': '$_page'});
      final data = page['data'];
      final batch = _tracksIn(data);
      tracks.addAll(batch);
      if (data is! List || data.isEmpty || page['next'] == null) break;
      index += data.length;
    }
    return tracks;
  }

  List<SourceTrack> _tracksIn(Object? data) => [
    if (data is List)
      for (final entry in data)
        if (entry is Map) ?_toSourceTrack(entry.cast<String, Object?>()),
  ];

  SourceTrack? _toSourceTrack(Map<String, Object?> json) {
    final id = json['id'];
    final full = (json['title'] as String?)?.trim();
    if (id == null || full == null || full.isEmpty) return null;
    // Podcast episodes and radio in a playlist are not songs to find.
    if (json['type'] != null && json['type'] != 'track') return null;

    // `title_short` is the song without the edition, and is what the rest of
    // the world calls it. The edition — "Remastered 2011", "Live" — is kept
    // for the variant, which is what it actually says.
    final short = (json['title_short'] as String?)?.trim();
    final base = short == null || short.isEmpty ? full : short;
    final parsed = TitleParser.parse(base);
    // A title that happens to contain " - " is still one title here: the
    // artist is stated separately, and is not guessed from the name.
    final split = parsed.artist != 'Unknown artist';

    final album = (json['album'] as Map?)?.cast<String, Object?>();
    final artist = ((json['artist'] as Map?)?['name'] as String?)?.trim();

    return SourceTrack(
      ref: SourceRef(
        provider: 'deezer',
        id: '$id',
        url: 'https://www.deezer.com/track/$id',
      ),
      title: split ? base : parsed.title,
      artist: artist == null || artist.isEmpty ? 'Unknown artist' : artist,
      featuring: split ? const [] : parsed.featuring,
      album: (album?['title'] as String?)?.trim(),
      duration: Duration(seconds: (json['duration'] as num?)?.toInt() ?? 0),
      artworkUrl: (album?['cover_xl'] ?? album?['cover_big']) as String?,
      variant: TitleParser.detectVariant(full),
    );
  }

  static SourceTrack _withAlbum(
    SourceTrack track, {
    String? album,
    String? artwork,
    int? year,
  }) => SourceTrack(
    ref: track.ref,
    title: track.title,
    artist: track.artist,
    featuring: track.featuring,
    album: track.album ?? album,
    duration: track.duration,
    artworkUrl: track.artworkUrl ?? artwork,
    year: track.year ?? year,
    variant: track.variant,
  );

  static int? _yearOf(String? date) => date == null || date.length < 4
      ? null
      : int.tryParse(date.substring(0, 4));

  /// GETs [path], translating the errors Deezer reports inside a 200.
  Future<Map<String, Object?>> _get(
    String path, [
    Map<String, String>? query,
  ]) async {
    final json = await _fetch(Uri.https(_api, path, query));
    if (json == null) throw NotFoundFailure(what: 'that Deezer link');

    final error = json['error'];
    if (error is Map) {
      final code = (error['code'] as num?)?.toInt();
      log.info(_tag, '$path: ${error['type']} ${error['message']}');
      // 4 is the API's own "quota exceeded" — fifty requests in five seconds.
      if (code == 4) throw const RateLimitFailure(service: 'Deezer');
      // An access error is a playlist its owner has not made public.
      if (error['type'] == 'OAuthException' || code == 200) {
        throw ImportFailure.privatePlaylist(service: 'Deezer');
      }
      throw NotFoundFailure(
        what: 'that Deezer link',
        hint: 'Check it opens in a browser, and that the playlist is public.',
      );
    }
    return json;
  }

  /// GETs [url], asking again when the CDN in front of the API refuses.
  ///
  /// Deezer's API sits behind Akamai, which answers a share of perfectly
  /// ordinary requests with a 403 "Access Denied" page — measured at about one
  /// in eight from a single address, at no particular rate, and gone on the
  /// very next request. It is not the API saying no: the API reports its own
  /// refusals inside a 200. But a thousand-track playlist is eleven requests,
  /// so taking each 403 at its word failed nearly every large import on one
  /// unlucky page. A 403 is retried after a short pause; one that persists
  /// through every attempt is reported as it is.
  Future<Map<String, Object?>?> _fetch(Uri url) async {
    for (var attempt = 1; ; attempt++) {
      try {
        return await _json.getObject(url);
      } on NetworkFailure catch (failure) {
        if (failure.code != 'network.server.403' || attempt >= _attempts) {
          rethrow;
        }
        log.debug(_tag, 'turned away by the CDN, asking again ($attempt)');
        await Future<void>.delayed(_refusalPause * attempt);
      }
    }
  }

  /// Follows the share links the apps hand out to the page they stand for.
  Future<String> _expandShortLink(String url) async {
    final uri = _uriOf(url);
    if (uri == null) return url;
    final host = uri.host.toLowerCase();
    if (host != 'deezer.page.link' && host != 'link.deezer.com') return url;
    try {
      final request = http.Request('GET', uri)
        ..headers['User-Agent'] = JsonHttp.userAgent;
      final response = await _http
          .send(request)
          .timeout(const Duration(seconds: 15));
      await response.stream.drain<void>();
      if (response case final http.BaseResponseWithUrl followed) {
        return followed.url.toString();
      }
    } on Object catch (error) {
      log.debug(_tag, 'could not expand $url: $error');
    }
    return url;
  }

  static Uri? _uriOf(String input) {
    var text = input.trim();
    if (!text.contains('deezer')) return null;
    if (!text.startsWith('http')) text = 'https://$text';
    return Uri.tryParse(text);
  }

  /// Whether [input] is a Deezer link this can read, share links included.
  static bool isLink(String input) {
    if (parseLink(input) != null) return true;
    final uri = _uriOf(input);
    if (uri == null) return false;
    final host = uri.host.toLowerCase();
    return (host == 'deezer.page.link' || host == 'link.deezer.com') &&
        uri.pathSegments.any((segment) => segment.isNotEmpty);
  }

  /// The kind and id in a Deezer page address, in any of its locales.
  static ({String kind, String id})? parseLink(String input) {
    final match = RegExp(
      r'deezer\.com/(?:[a-z]{2}(?:-[a-z]{2})?/)?(playlist|album|track|artist)/(\d+)',
      caseSensitive: false,
    ).firstMatch(input);
    if (match == null) return null;
    return (kind: match.group(1)!.toLowerCase(), id: match.group(2)!);
  }

  @override
  void close() {
    _json.close();
    _ownHttp?.close();
    _ownHttp = null;
  }
}
