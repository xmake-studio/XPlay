import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:http/http.dart' as http;
import 'package:xplay_core/xplay_core.dart';

import '../core/app_log.dart';
import 'http_json.dart';
import 'source_models.dart';
import 'title_parser.dart';
import 'track_source.dart';

/// Audius, through the public API its own web player uses.
///
/// Here because it is the one catalogue in the registry with no bot check to
/// lose a race against. YouTube spends a two-thousand-line extractor and a
/// browser engine on proving this device is a person, and still stops serving
/// after a run of tracks; SoundCloud wants a client id lifted out of a
/// JavaScript bundle. Audius wants an `app_name` query parameter and nothing
/// else — no key, no account, no session, no signature — and it answers with a
/// whole-file MP3 rather than a manifest.
///
/// What it does not have is the label catalogue, so it is a fallback and not a
/// replacement: it covers electronic music, remixes, DJ sets and independent
/// releases, which is a different quarter of a real library from the one
/// SoundCloud misses. The value of adding it is that it never breaks — a
/// source that answers a fifth of a queue every time is worth more than one
/// that answers nearly all of it until it stops.
///
/// ## Why the host is looked up
///
/// Audius has no single API host: `api.audius.co` is a directory that answers
/// with the discovery nodes currently in service, and the real requests go to
/// one of those. Nodes come and go, so the choice is made per session and
/// remade once when a node stops answering.
class AudiusSource implements TrackSource {
  AudiusSource({http.Client? httpClient, JsonHttp? json})
      : _injectedHttp = httpClient,
        _json = json ?? JsonHttp(serviceName: 'Audius', client: httpClient);

  static const String _tag = 'audius';

  /// The directory that names the discovery nodes.
  static const String _directory = 'https://api.audius.co';

  /// Identifies the caller. Audius asks every client to send one and answers
  /// nothing useful without it; there is nothing to register.
  static const String _appName = 'XPlay';

  /// Everything Audius serves is transcoded to this.
  ///
  /// Not reported per track, so the number is fixed here and the byte count is
  /// derived from it. See [StreamCandidate.isSizeExact] for what that costs.
  static const int _bitrateKbps = 320;

  /// Below this, an upload is a teaser rather than the song. Same reasoning as
  /// SoundCloud's preview filter, and the same catalogue habit behind it.
  static const Duration _shortestRealTrack = Duration(seconds: 45);

  final http.Client? _injectedHttp;
  http.Client? _ownHttp;
  final JsonHttp _json;

  http.Client get _http => _injectedHttp ?? (_ownHttp ??= http.Client());

  /// The discovery node in use, or null before one has been chosen.
  String? _host;

  @override
  String get key => 'audius';

  @override
  String get displayName => 'Audius';

  // --------------------------------------------------------------- searching

  @override
  Future<List<SourceTrack>> search(String query, {int limit = 20}) async {
    if (query.trim().isEmpty) return const [];

    final json = await _get('/v1/tracks/search', {
      'query': query,
      'limit': '$limit',
    });

    final data = json?['data'];
    if (data is! List) return const [];

    return [
      for (final entry in data)
        if (entry is Map) ?_toSourceTrack(entry.cast<String, Object?>()),
    ];
  }

  @override
  Future<SourceTrack> details(SourceRef ref) async {
    final json = await _get('/v1/tracks/${ref.baseId}');
    final data = json?['data'];
    final track = data is Map
        ? _toSourceTrack(data.cast<String, Object?>(), keepShort: true)
        : null;
    if (track == null) throw SourceFailure.unavailable(title: ref.id);
    return track;
  }

  // --------------------------------------------------------------- streaming

  @override
  Future<List<StreamCandidate>> resolveStreams(SourceRef ref) async {
    final json = await _get('/v1/tracks/${ref.baseId}');
    final data = json?['data'];
    if (data is! Map) throw SourceFailure.unavailable(title: ref.id);

    final track = data.cast<String, Object?>();
    final title = track['title'] as String? ?? ref.id;

    // An artist can publish a track and withhold the stream — a pre-release,
    // or one gated behind a purchase. It is listed, it is public, and asking
    // for the audio answers 403, so it is refused here by the flag rather than
    // by waiting for the status code.
    if (track['is_streamable'] == false) {
      throw SourceFailure.regionBlocked(title: title);
    }

    final duration =
        Duration(seconds: (track['duration'] as num?)?.toInt() ?? 0);

    return [
      StreamCandidate(
        // The stream endpoint itself, not a resolved file URL. It answers with
        // a redirect to whichever content node is holding the audio, and that
        // target is short-lived — so it is followed at download time rather
        // than baked into a candidate that may sit in the queue for an hour.
        url: _streamUrl(ref.baseId),
        codec: AudioCodec.mp3,
        bitrateKbps: _bitrateKbps,
        sizeBytes: duration <= Duration.zero
            ? 0
            : (duration.inMilliseconds / 1000 * _bitrateKbps * 125).round(),
        container: 'mp3',
        // Derived from the bitrate, so the import estimate stays honest and
        // the downloader does not read a slightly smaller file as truncated.
        isSizeExact: false,
        providerTag: 'stream',
      ),
    ];
  }

  @override
  Stream<List<int>> download(SourceRef ref, StreamCandidate stream) async* {
    // Built from the ref rather than taken from `stream.url`, which is what
    // makes a stale candidate harmless: the endpoint is derived from the track
    // id, and the redirect behind it is followed fresh on every attempt.
    final host = await _requireHost();
    final url = Uri.parse('$host/v1/tracks/${ref.baseId}/stream')
        .replace(queryParameters: {'app_name': _appName});

    final request = http.Request('GET', url)
      ..headers['User-Agent'] = JsonHttp.userAgent;

    final http.StreamedResponse response;
    try {
      response = await _http.send(request).timeout(const Duration(seconds: 30));
    } on TimeoutException catch (error, stackTrace) {
      throw NetworkFailure.timeout(
        what: displayName,
        cause: error,
        stackTrace: stackTrace,
      );
    } on SocketException catch (error, stackTrace) {
      throw NetworkFailure.offline(cause: error, stackTrace: stackTrace);
    }

    if (response.statusCode == 429) {
      await response.stream.drain<void>();
      throw const RateLimitFailure(service: 'Audius');
    }
    if (response.statusCode == 404) {
      await response.stream.drain<void>();
      throw SourceFailure.unavailable(title: ref.id);
    }
    if (response.statusCode >= 400) {
      await response.stream.drain<void>();
      throw NetworkFailure.server(
        service: displayName,
        statusCode: response.statusCode,
      );
    }

    yield* response.stream;
  }

  String _streamUrl(String id) =>
      '${_host ?? _directory}/v1/tracks/$id/stream?app_name=$_appName';

  // ----------------------------------------------------------------- parsing

  /// [keepShort] switches off the preview filter, for the same reason
  /// SoundCloud's does: describing an upload the library already downloaded is
  /// not the same job as offering one to download.
  SourceTrack? _toSourceTrack(
    Map<String, Object?> json, {
    bool keepShort = false,
  }) {
    final id = json['id'] as String?;
    final rawTitle = (json['title'] as String?)?.trim();
    if (id == null || id.isEmpty || rawTitle == null || rawTitle.isEmpty) {
      return null;
    }

    final duration = Duration(seconds: (json['duration'] as num?)?.toInt() ?? 0);
    if (!keepShort && duration < _shortestRealTrack) return null;

    final user = json['user'] as Map?;
    final uploader = (user?['name'] ?? user?['handle']) as String?;

    // Audius titles follow the SoundCloud house style rather than the tidy
    // catalogue one — "Artist - Song (Slowed)" is common, and the account is
    // as often a label or a mix series as the musician — so the title is read
    // with the same parser, and the account name stands in only when the title
    // named nobody.
    final parsed = TitleParser.parse(rawTitle);
    final artist = parsed.artist != 'Unknown artist'
        ? parsed.artist
        : (uploader ?? 'Unknown artist');

    final artwork = json['artwork'] as Map?;
    final permalink = json['permalink'];

    return SourceTrack(
      ref: SourceRef(
        provider: key,
        id: id,
        url: permalink is String ? 'https://audius.co$permalink' : null,
      ),
      title: parsed.title,
      artist: artist,
      featuring: parsed.featuring,
      duration: duration,
      artworkUrl: (artwork?['1000x1000'] ?? artwork?['480x480']) as String?,
      description: json['description'] as String?,
      year: _yearOf(json['release_date'] ?? json['created_at']),
      variant: parsed.variant,
      uploaderName: uploader,
      viewCount: (json['play_count'] as num?)?.toInt(),
    );
  }

  static int? _yearOf(Object? raw) {
    if (raw is! String || raw.length < 4) return null;
    return int.tryParse(raw.substring(0, 4));
  }

  // --------------------------------------------------------- host discovery

  /// Runs a GET against the chosen discovery node, re-choosing one once if it
  /// will not answer.
  ///
  /// A node dropping out is ordinary — they are independently operated and the
  /// directory's list changes through the day — so it is worth exactly one
  /// silent recovery before the failure is reported as the source refusing.
  Future<Map<String, Object?>?> _get(
    String path, [
    Map<String, String> query = const {},
  ]) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      final host = await _requireHost();
      try {
        return await _json.getObject(
          Uri.parse(host).replace(
            path: path,
            queryParameters: {...query, 'app_name': _appName},
          ),
        );
      } on XPlayFailure catch (failure) {
        // A rate limit is the node saying "not now", not "I am gone". Hopping
        // to another node to get around it is exactly the behaviour that earns
        // an address a longer block, so it goes straight up to the queue,
        // which knows how to wait.
        if (failure is RateLimitFailure || attempt > 0) rethrow;
        log.debug(_tag, 'node $host would not answer (${failure.code})');
        _host = null;
      }
    }
    return null;
  }

  /// The discovery node to talk to, choosing one if none has been chosen.
  Future<String> _requireHost() async {
    final held = _host;
    if (held != null) return held;

    final json = await _json.getObject(Uri.parse(_directory));
    final data = json?['data'];
    final hosts = [
      for (final entry in data is List ? data : const <Object?>[])
        if (entry is String && entry.startsWith('https://')) entry,
    ];

    if (hosts.isEmpty) {
      throw SourceFailure.extractorBroken(source: displayName);
    }

    // At random rather than first. The directory answers with the same order
    // for everyone, so taking the head would point every XPlay install on
    // earth at one volunteer's server.
    final chosen = hosts[math.Random().nextInt(hosts.length)];
    log.debug(_tag, 'using discovery node $chosen');
    return _host = chosen;
  }

  @override
  void close() {
    _json.close();
    _ownHttp?.close();
    _ownHttp = null;
  }
}
