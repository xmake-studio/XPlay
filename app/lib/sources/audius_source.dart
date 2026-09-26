import 'dart:async';

import 'package:http/http.dart' as http;
import 'package:xplay_core/xplay_core.dart';

import '../core/app_log.dart';
import 'audio_fetch.dart';
import 'http_json.dart';
import 'source_models.dart';
import 'title_parser.dart';
import 'track_source.dart';

/// Audius, through the API it publishes for exactly this.
///
/// The one provider here that *wants* third-party players: the API is open,
/// needs no key and no sign-in, asks only that a client name itself, and
/// serves whole tracks as ordinary MP3. Its catalogue leans the same way
/// SoundCloud's does — electronic, hip-hop, remixes and edits, a lot of music
/// that exists as one person's upload and nowhere else — which makes it a
/// second chance at exactly the tracks YouTube handles worst.
///
/// ## Which host
///
/// Audius is served by a set of independently run nodes. `api.audius.co`
/// answers the API itself, and also lists the nodes behind it. The list is
/// only consulted when the front door stops answering, so the ordinary case
/// costs nothing extra.
///
/// ## What is left out
///
/// Tracks an artist has gated — behind a purchase, a follow or a token — are
/// not streamable to an anonymous client. Search drops them, and a download
/// that meets one reports no audio, which sends the queue elsewhere.
class AudiusSource implements AudioSource {
  AudiusSource({http.Client? httpClient, JsonHttp? json})
    : _injectedHttp = httpClient,
      _json = json ?? JsonHttp(serviceName: 'Audius', client: httpClient);

  static const String _tag = 'audius';

  /// How XPlay introduces itself. The API asks every client to.
  static const String appName = 'XPlay';

  static final Uri _frontDoor = Uri.parse('https://api.audius.co/v1');

  final http.Client? _injectedHttp;
  http.Client? _ownHttp;
  final JsonHttp _json;

  http.Client get _http => _injectedHttp ?? (_ownHttp ??= http.Client());

  /// The API base in use, once one has had to be chosen from the node list.
  Uri? _chosenBase;

  /// Page size for a profile's uploads.
  static const int _page = 100;

  /// The most uploads one profile link imports, for the same reason the
  /// Bandcamp adapter caps a discography.
  static const int _maxProfileTracks = 1000;

  @override
  String get key => 'audius';

  @override
  String get displayName => 'Audius';

  // --------------------------------------------------------------- searching

  @override
  Future<List<SourceTrack>> search(String query, {int limit = 20}) async {
    if (query.trim().isEmpty) return const [];
    final json = await _get('/tracks/search', {'query': query});
    return [
      for (final entry in _list(json?['data']))
        if (_isPlayable(entry)) ?_toSourceTrack(entry),
    ].take(limit).toList();
  }

  @override
  Future<SourceTrack> details(SourceRef ref) async {
    final json = await _get('/tracks/${ref.baseId}');
    final data = _single(json?['data']);
    final track = data == null ? null : _toSourceTrack(data);
    if (track == null) {
      throw SourceFailure.unavailable(title: ref.url ?? ref.id);
    }
    return track;
  }

  // -------------------------------------------------------------- streaming

  @override
  Future<List<StreamCandidate>> resolveStreams(SourceRef ref) async {
    final json = await _get('/tracks/${ref.baseId}');
    final data = _single(json?['data']);
    if (data == null) throw SourceFailure.unavailable(title: ref.url ?? ref.id);

    final title = data['title'] as String? ?? ref.id;
    if (!_isPlayable(data)) throw SourceFailure.noAudioStream(title: title);

    final seconds = (data['duration'] as num?)?.toInt() ?? 0;
    final url = await _streamUri(ref.baseId);

    // What the node will actually send, if it says. Kept as an estimate
    // rather than trusted as exact: the node that answers the download need
    // not be the one that answered this, and a length that disagrees by a
    // header's worth would otherwise read as a truncated file.
    final length = await _contentLength(url);
    final kbps = length != null && seconds > 0
        ? _nearestBitrate(length * 8 / seconds / 1000)
        : 320;

    return [
      StreamCandidate(
        url: url.toString(),
        codec: AudioCodec.mp3,
        bitrateKbps: kbps,
        sizeBytes: length ?? seconds * kbps * 125,
        container: 'mp3',
        isSizeExact: false,
        providerTag: 'stream',
      ),
    ];
  }

  @override
  Stream<List<int>> download(SourceRef ref, StreamCandidate stream) async* {
    // The stream endpoint answers with a redirect to whichever node holds the
    // file, freshly signed, so the URL never goes stale — it is the same one
    // every time, and the redirect is what changes.
    final url = stream.url.isNotEmpty
        ? Uri.parse(stream.url)
        : await _streamUri(ref.baseId);
    final Stream<List<int>> body;
    try {
      body = await AudioFetch.open(_http, url, service: displayName);
    } on NetworkFailure catch (failure) {
      // Gone from every node, or gated since it was listed.
      if (failure.code == 'network.server.404' ||
          failure.code == 'network.server.403') {
        throw SourceFailure.unavailable(title: ref.url ?? ref.id);
      }
      rethrow;
    }
    yield* body;
  }

  Future<Uri> _streamUri(String id) async {
    final base = await _base();
    return base.replace(
      path: '${base.path}/tracks/$id/stream',
      queryParameters: {'app_name': appName},
    );
  }

  Future<int?> _contentLength(Uri url) async {
    try {
      final response = await _http
          .head(url, headers: const {'User-Agent': JsonHttp.userAgent})
          .timeout(const Duration(seconds: 10));
      if (response.statusCode != 200) return null;
      final length = int.tryParse(response.headers['content-length'] ?? '');
      return length == null || length <= 0 ? null : length;
    } on Object catch (error) {
      log.debug(_tag, 'no length for $url: $error');
      return null;
    }
  }

  /// Rounds a measured rate to the encoding it almost certainly is.
  static int _nearestBitrate(double measured) {
    const ladder = [64, 96, 128, 160, 192, 256, 320];
    var best = ladder.first;
    for (final rate in ladder) {
      if ((rate - measured).abs() < (best - measured).abs()) best = rate;
    }
    return best;
  }

  // ------------------------------------------------------------- collections

  @override
  bool handles(String url) => isLink(url);

  @override
  Future<SourceCollection> collection(String url) async {
    if (!isLink(url)) throw ImportFailure.unrecognisedLink(input: url);

    final canonical = _canonical(url);
    final json = await _get('/resolve', {'url': canonical});
    final data = _single(json?['data']);
    if (data == null) {
      throw NotFoundFailure(
        what: 'that Audius link',
        hint: 'Check it opens in a browser, and that it is not private.',
      );
    }

    if (data.containsKey('playlist_name')) return _playlist(data, url);
    if (data.containsKey('title') && data.containsKey('duration')) {
      final track = _toSourceTrack(data);
      if (track == null) throw NotFoundFailure(what: 'that Audius track');
      return SourceCollection(
        title: track.title,
        author: track.artist,
        artworkUrl: track.artworkUrl,
        sourceUrl: url,
        tracks: [track],
        origin: PlaylistOrigin.audius,
      );
    }
    if (data.containsKey('handle')) return _profile(data, url);

    throw ImportFailure.unrecognisedLink(input: url);
  }

  Future<SourceCollection> _playlist(
    Map<String, Object?> playlist,
    String url,
  ) async {
    final id = playlist['id'] as String?;
    if (id == null) throw NotFoundFailure(what: 'that Audius playlist');

    final json = await _get('/playlists/$id/tracks');
    final tracks = [
      for (final entry in _list(json?['data'])) ?_toSourceTrack(entry),
    ];
    if (tracks.isEmpty) {
      throw ImportFailure.privatePlaylist(service: displayName);
    }

    log.info(
      _tag,
      'playlist "${playlist['playlist_name']}": '
      '${tracks.length} tracks',
    );
    return SourceCollection(
      title:
          (playlist['playlist_name'] as String?)?.trim() ?? 'Audius playlist',
      author: (playlist['user'] as Map?)?['name'] as String?,
      description: playlist['description'] as String?,
      artworkUrl: _artwork(playlist['artwork']),
      sourceUrl: url,
      tracks: tracks,
      origin: PlaylistOrigin.audius,
    );
  }

  Future<SourceCollection> _profile(
    Map<String, Object?> user,
    String url,
  ) async {
    final id = user['id'] as String?;
    if (id == null) throw NotFoundFailure(what: 'that Audius profile');

    final tracks = <SourceTrack>[];
    for (var offset = 0; offset < _maxProfileTracks; offset += _page) {
      final json = await _get('/users/$id/tracks', {
        'limit': '$_page',
        'offset': '$offset',
      });
      final page = _list(json?['data']);
      for (final entry in page) {
        final track = _toSourceTrack(entry);
        if (track != null) tracks.add(track);
      }
      if (page.length < _page) break;
    }

    if (tracks.isEmpty) {
      throw NotFoundFailure(what: 'any uploads on that Audius profile');
    }
    final name = (user['name'] as String?)?.trim() ?? user['handle'] as String?;
    return SourceCollection(
      title: name ?? 'Audius uploads',
      author: 'Uploads',
      artworkUrl: _artwork(user['profile_picture']),
      sourceUrl: url,
      tracks: tracks,
      origin: PlaylistOrigin.audius,
    );
  }

  /// Whether [input] is a link to something on Audius.
  static bool isLink(String input) {
    final uri = _uriOf(input);
    if (uri == null) return false;
    final host = uri.host.toLowerCase();
    if (host != 'audius.co' && host != 'www.audius.co') return false;
    final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    if (segments.isEmpty) return false;
    // The site's own sections, which share the address space with handles.
    return !const {
      'trending',
      'explore',
      'feed',
      'search',
      'library',
      'favorites',
      'history',
      'settings',
      'upload',
      'messages',
      'notifications',
      'signin',
      'signup',
      'app',
      'legal',
      'download',
    }.contains(segments.first.toLowerCase());
  }

  static Uri? _uriOf(String input) {
    var text = input.trim();
    if (!text.contains('audius.co')) return null;
    if (!text.startsWith('http')) text = 'https://$text';
    return Uri.tryParse(text);
  }

  /// The link as the resolver expects it: the site's own host, no tracking.
  static String _canonical(String input) {
    final uri = _uriOf(input)!;
    final path = uri.pathSegments.where((s) => s.isNotEmpty).join('/');
    return 'https://audius.co/$path';
  }

  // ---------------------------------------------------------------- parsing

  static bool _isPlayable(Map<String, Object?> json) =>
      json['is_streamable'] != false &&
      json['is_stream_gated'] != true &&
      json['is_delete'] != true &&
      json['is_unlisted'] != true;

  SourceTrack? _toSourceTrack(Map<String, Object?> json) {
    final id = json['id'] as String?;
    final rawTitle = (json['title'] as String?)?.trim();
    if (id == null || rawTitle == null || rawTitle.isEmpty) return null;

    final user = (json['user'] as Map?)?.cast<String, Object?>();
    final uploader = (user?['name'] as String?)?.trim();

    // Uploaders here are artists and reposting accounts in roughly the
    // proportions SoundCloud's are, and they title things the same way. Read
    // the same way, too — see `SoundcloudSource._toSourceTrack`.
    final parsed = TitleParser.parse(rawTitle);
    final artist = parsed.artist != 'Unknown artist'
        ? parsed.artist
        : (uploader == null || uploader.isEmpty ? 'Unknown artist' : uploader);

    final permalink = json['permalink'] as String?;
    return SourceTrack(
      ref: SourceRef(
        provider: key,
        id: id,
        url: permalink == null ? null : 'https://audius.co$permalink',
      ),
      title: parsed.title,
      artist: artist,
      featuring: parsed.featuring,
      duration: Duration(seconds: (json['duration'] as num?)?.toInt() ?? 0),
      artworkUrl: _artwork(json['artwork']),
      description: json['description'] as String?,
      year: _yearIn(json['release_date'] as String?),
      variant: parsed.variant,
      uploaderName: uploader,
      viewCount: (json['play_count'] as num?)?.toInt(),
    );
  }

  static String? _artwork(Object? sizes) {
    if (sizes is! Map) return null;
    for (final size in const ['1000x1000', '480x480', '150x150']) {
      final url = sizes[size];
      if (url is String && url.isNotEmpty) return url;
    }
    return null;
  }

  static int? _yearIn(String? text) {
    if (text == null) return null;
    final match = RegExp(r'\b(19|20)\d{2}\b').firstMatch(text);
    return match == null ? null : int.parse(match.group(0)!);
  }

  static List<Map<String, Object?>> _list(Object? data) => [
    if (data is List)
      for (final entry in data)
        if (entry is Map) entry.cast<String, Object?>(),
  ];

  /// The API answers some lookups with an object and others with a list of
  /// one — a playlist by id is the latter — so both are read the same way.
  static Map<String, Object?>? _single(Object? data) {
    if (data is Map) return data.cast<String, Object?>();
    if (data is List && data.isNotEmpty && data.first is Map) {
      return (data.first as Map).cast<String, Object?>();
    }
    return null;
  }

  // ---------------------------------------------------------------- hosting

  Future<Map<String, Object?>?> _get(
    String path, [
    Map<String, String> query = const {},
  ]) async {
    final base = await _base();
    Uri at(Uri base) => base.replace(
      path: '${base.path}$path',
      queryParameters: {...query, 'app_name': appName},
    );

    try {
      return await _json.getObject(at(base));
    } on XPlayFailure catch (failure) {
      // Only an outage of the front door is worth routing around. A 4xx, a
      // rate limit or a malformed answer would be the same from any node.
      final outage =
          failure.code == 'network.timeout' ||
          failure.code.startsWith('network.server.5');
      if (!outage || _chosenBase != null) rethrow;

      final node = await _discover();
      if (node == null) rethrow;
      _chosenBase = node;
      log.info(_tag, 'front door not answering, using ${node.host}');
      return _json.getObject(at(node));
    }
  }

  Future<Uri> _base() async => _chosenBase ?? _frontDoor;

  /// The first node the front door lists, or null if it lists none.
  Future<Uri?> _discover() async {
    try {
      final json = await _json.getObject(Uri.https('api.audius.co', '/'));
      final hosts = json?['data'];
      if (hosts is! List) return null;
      for (final host in hosts) {
        if (host is! String) continue;
        final uri = Uri.tryParse(host);
        if (uri == null || uri.host.isEmpty) continue;
        return uri.replace(path: '/v1');
      }
    } on XPlayFailure catch (failure) {
      log.debug(_tag, 'node list unavailable (${failure.code})');
    }
    return null;
  }

  @override
  void close() {
    _json.close();
    _ownHttp?.close();
    _ownHttp = null;
  }
}
