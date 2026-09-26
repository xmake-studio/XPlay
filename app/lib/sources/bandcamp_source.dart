import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:xplay_core/xplay_core.dart';

import '../core/app_log.dart';
import 'http_json.dart';
import 'source_models.dart';
import 'title_parser.dart';
import 'track_source.dart';

/// Bandcamp, through the search its own site box uses and the data its own
/// player reads.
///
/// The third source with no bot check, and the one that covers what the other
/// two miss: label-released independent music, whole albums, and the long tail
/// of metal, ambient, drone and experimental releases that were never put on a
/// streaming service at all. Nothing here needs a key, an account, a session
/// or a signature.
///
/// Written by hand rather than driven through yt-dlp, which was the first
/// plan. yt-dlp reads Bandcamp links perfectly well and has no Bandcamp
/// *search* extractor at all — `bcsearch` is not a scheme it knows — so going
/// that way would have bought a source the matcher could never ask a question
/// of. The site's own search endpoint answers in one request and costs nothing
/// to speak to, which also means this source works on Android, where yt-dlp
/// cannot run.
///
/// ## What it does not give
///
/// The search result carries no length. Bandcamp only states one on the track
/// page, and fetching a page per hit would turn one search into twenty. So
/// candidates arrive with a duration of zero and are scored on title and
/// artist alone — see [TrackMatcher.scoreCandidate], which treats an unknown
/// length as unknown rather than as agreement. In practice that puts Bandcamp
/// behind the sources that do state a length, which is the right place for a
/// fallback. The real duration is read from the page when the track is
/// actually fetched.
///
/// Streams are 128 kbps MP3: that is what the site's player is given, and
/// anything better is behind a purchase.
class BandcampSource implements TrackSource {
  BandcampSource({http.Client? httpClient})
      : _injectedHttp = httpClient,
        _json = JsonHttp(serviceName: 'Bandcamp', client: httpClient);

  static const String _tag = 'bandcamp';

  /// The endpoint behind the search box on every Bandcamp page.
  static final Uri _search = Uri.https(
    'bandcamp.com',
    '/api/bcsearch_public_api/1/autocomplete_elastic',
  );

  /// What the site's own player is served.
  static const int _bitrateKbps = 128;

  final http.Client? _injectedHttp;
  http.Client? _ownHttp;
  final JsonHttp _json;

  http.Client get _http => _injectedHttp ?? (_ownHttp ??= http.Client());

  @override
  String get key => 'bandcamp';

  @override
  String get displayName => 'Bandcamp';

  // --------------------------------------------------------------- searching

  @override
  Future<List<SourceTrack>> search(String query, {int limit = 20}) async {
    if (query.trim().isEmpty) return const [];

    final json = await _json.postJson(
      _search,
      {
        'search_text': query,
        // Tracks only. Without it the results are a mixture of artists, labels
        // and albums, none of which is something to download.
        'search_filter': 't',
        'full_page': false,
        'fan_id': null,
      },
    );

    final results = (json?['auto'] as Map?)?['results'];
    if (results is! List) return const [];

    return [
      for (final entry in results.take(limit))
        if (entry is Map) ?_fromSearchHit(entry.cast<String, Object?>()),
    ];
  }

  @override
  Future<SourceTrack> details(SourceRef ref) async {
    final page = await _tralbum(ref);
    final track = _fromTralbum(page, ref);
    if (track == null) throw SourceFailure.unavailable(title: ref.id);
    return track;
  }

  // --------------------------------------------------------------- streaming

  @override
  Future<List<StreamCandidate>> resolveStreams(SourceRef ref) async {
    final page = await _tralbum(ref);
    final info = _firstTrack(page);
    final title = (info?['title'] as String?) ?? ref.id;

    final url = _mp3Of(info);
    if (url == null) {
      // The page loaded and the track is on it with no streamable file: an
      // album-only track, or one the artist has withheld until purchase.
      throw SourceFailure.noAudioStream(title: title);
    }

    final duration = _durationOf(info);

    return [
      StreamCandidate(
        url: url,
        codec: AudioCodec.mp3,
        bitrateKbps: _bitrateKbps,
        sizeBytes: duration <= Duration.zero
            ? 0
            : (duration.inMilliseconds / 1000 * _bitrateKbps * 125).round(),
        container: 'mp3',
        // Derived from the bitrate rather than reported, which is what keeps
        // the import estimate honest and stops the downloader reading a file a
        // few percent short as truncated.
        isSizeExact: false,
        providerTag: 'mp3-128',
      ),
    ];
  }

  @override
  Stream<List<int>> download(SourceRef ref, StreamCandidate stream) async* {
    // Re-read from the page rather than trusting the candidate. The file URL
    // carries a timestamp and a token and stops working within hours, so a job
    // that waited in a queue would start with a link that expired while it
    // waited.
    final page = await _tralbum(ref);
    final url = _mp3Of(_firstTrack(page));
    if (url == null) throw SourceFailure.noAudioStream(title: ref.id);

    final request = http.Request('GET', Uri.parse(url))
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

    if (response.statusCode >= 400) {
      await response.stream.drain<void>();
      throw NetworkFailure.server(
        service: displayName,
        statusCode: response.statusCode,
      );
    }

    yield* response.stream;
  }

  // ----------------------------------------------------------------- parsing

  SourceTrack? _fromSearchHit(Map<String, Object?> json) {
    final id = json['id'];
    final rawTitle = (json['name'] as String?)?.trim();
    final url = json['item_url_path'] as String?;
    if (id == null || rawTitle == null || rawTitle.isEmpty || url == null) {
      return null;
    }

    // The band name is stated separately and is the artist far more reliably
    // than anything in the title. The title is still parsed rather than taken
    // as written, because Bandcamp titles carry the artist as often as not —
    // "Lowercase Noises and Blurstem - Ochre" against a band field saying
    // "Lowercase Noises and Blurstem" — and using both would put the name in
    // twice and give the matcher a title no catalogue agrees with.
    final band = (json['band_name'] as String?)?.trim();
    final parsed = TitleParser.parse(rawTitle);

    return SourceTrack(
      ref: SourceRef(provider: key, id: '$id', url: url),
      title: parsed.title,
      artist: band == null || band.isEmpty ? parsed.artist : band,
      featuring: parsed.featuring,
      // Stated nowhere in a search result. See the class comment.
      duration: Duration.zero,
      album: json['album_name'] as String?,
      artworkUrl: json['img'] as String?,
      variant: parsed.variant,
      uploaderName: band,
    );
  }

  SourceTrack? _fromTralbum(Map<String, Object?> page, SourceRef ref) {
    final info = _firstTrack(page);
    final rawTitle = (info?['title'] as String?)?.trim();
    if (info == null || rawTitle == null || rawTitle.isEmpty) return null;

    final artist = (page['artist'] as String?)?.trim();
    final parsed = TitleParser.parse(rawTitle);
    final duration = _durationOf(info);

    return SourceTrack(
      ref: ref,
      // Parsed, for the same reason as in [_fromSearchHit].
      title: parsed.title,
      artist: artist == null || artist.isEmpty ? parsed.artist : artist,
      featuring: parsed.featuring,
      duration: duration,
      album: (page['current'] as Map?)?['title'] as String?,
      variant: parsed.variant,
      uploaderName: artist,
    );
  }

  static Map<String, Object?>? _firstTrack(Map<String, Object?> page) {
    final tracks = page['trackinfo'];
    if (tracks is! List || tracks.isEmpty) return null;
    final first = tracks.first;
    return first is Map ? first.cast<String, Object?>() : null;
  }

  static String? _mp3Of(Map<String, Object?>? info) {
    final files = info?['file'];
    if (files is! Map) return null;
    final url = files['mp3-128'];
    return url is String && url.isNotEmpty ? url : null;
  }

  /// Bandcamp reports seconds as a decimal, so this rounds rather than casts.
  static Duration _durationOf(Map<String, Object?>? info) {
    final seconds = (info?['duration'] as num?)?.toDouble() ?? 0;
    if (seconds <= 0) return Duration.zero;
    return Duration(milliseconds: (seconds * 1000).round());
  }

  /// Reads a track page and pulls the player's own description of it out.
  ///
  /// Bandcamp has no read API. What it does have is a `data-tralbum` attribute
  /// on the page body holding exactly the JSON its player runs on — titles,
  /// lengths, the artist, and the stream URL — so this reads that rather than
  /// scraping markup. It is HTML-escaped attribute text, hence the unescape.
  Future<Map<String, Object?>> _tralbum(SourceRef ref) async {
    final url = ref.url;
    if (url == null || url.isEmpty) {
      // A row written before URLs were recorded. There is no way back from a
      // bare numeric id — Bandcamp's ids are not addressable on their own.
      throw SourceFailure.unavailable(title: ref.id);
    }

    final http.Response response;
    try {
      response = await _http
          .get(
            Uri.parse(url),
            headers: {'User-Agent': JsonHttp.userAgent},
          )
          .timeout(const Duration(seconds: 20));
    } on TimeoutException catch (error, stackTrace) {
      throw NetworkFailure.timeout(
        what: displayName,
        cause: error,
        stackTrace: stackTrace,
      );
    } on SocketException catch (error, stackTrace) {
      throw NetworkFailure.offline(cause: error, stackTrace: stackTrace);
    }

    if (response.statusCode == 404 || response.statusCode == 410) {
      throw SourceFailure.unavailable(title: ref.id);
    }
    if (response.statusCode >= 400) {
      throw NetworkFailure.server(
        service: displayName,
        statusCode: response.statusCode,
      );
    }

    final match = _tralbumAttribute.firstMatch(utf8.decode(response.bodyBytes));
    if (match == null) {
      log.debug(_tag, 'no player data on $url');
      throw SourceFailure.extractorBroken(source: displayName);
    }

    try {
      final decoded = jsonDecode(_unescape(match.group(1)!));
      if (decoded is! Map) throw const FormatException('not an object');
      return decoded.cast<String, Object?>();
    } on FormatException catch (error, stackTrace) {
      throw SourceFailure.extractorBroken(
        source: displayName,
        cause: error,
        stackTrace: stackTrace,
      );
    }
  }

  static final RegExp _tralbumAttribute = RegExp('data-tralbum="([^"]*)"');

  /// Undoes the five entity escapes an HTML attribute can contain.
  ///
  /// Deliberately not a general HTML unescaper: the attribute is written by
  /// Bandcamp's own serialiser, which emits exactly these, and pulling in a
  /// parser to handle entities that cannot appear would be a dependency for
  /// nothing. `&amp;` is undone last, or `&amp;quot;` would turn into a quote
  /// and break the JSON around it.
  static String _unescape(String value) => value
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&amp;', '&');

  @override
  void close() {
    _json.close();
    _ownHttp?.close();
    _ownHttp = null;
  }
}
