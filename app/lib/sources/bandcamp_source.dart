import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:xplay_core/xplay_core.dart';

import '../core/app_log.dart';
import 'audio_fetch.dart';
import 'http_json.dart';
import 'source_models.dart';
import 'title_parser.dart';
import 'track_source.dart';

/// Bandcamp: the artist's own upload, and whole albums in one link.
///
/// Worth having for the opposite reason SoundCloud is. SoundCloud is where a
/// song's remixes and edits live; Bandcamp is where the release itself lives,
/// put there by the artist or their label, under the title and the running
/// order they chose. For independent and electronic music, and for a great
/// deal of metal, it is the one place the canonical recording is guaranteed to
/// be, and the place a whole album can be imported from a single link.
///
/// ## Where the audio comes from
///
/// Every track and album page carries its own player data in a `data-tralbum`
/// attribute: the track list, each track's length, and a 128 kbps MP3 stream
/// per track — the same stream the page's play button uses. That MP3 is copied
/// as it is, like everything else XPlay downloads. Its URL carries a token
/// that expires, so it is read from the page when a download starts rather
/// than when the track was imported, and read again if it has lapsed anyway.
///
/// A track the artist has not made streamable has no stream at all. That is
/// reported as no audio, which is what sends the queue to the next source.
///
/// ## Searching
///
/// The site's own search box asks a small JSON endpoint as you type. It is
/// fast, keyless and answers in one request, but it does not report a length,
/// so a Bandcamp candidate is judged on its title and artist alone — which, on
/// the artist's own page, is exactly the evidence that matters.
class BandcampSource implements AudioSource {
  BandcampSource({http.Client? httpClient, JsonHttp? json})
    : _injectedHttp = httpClient,
      _json = json ?? JsonHttp(serviceName: 'Bandcamp', client: httpClient);

  static const String _tag = 'bandcamp';

  final http.Client? _injectedHttp;
  http.Client? _ownHttp;
  final JsonHttp _json;

  http.Client get _http => _injectedHttp ?? (_ownHttp ??= http.Client());

  /// The most releases one discography link imports.
  ///
  /// Every release is a page of its own, so an artist link costs one request
  /// per album before the preview can appear. Sixty covers all but the most
  /// prolific catalogues and keeps the wait to something a person will sit
  /// through; anything past it is one album link away.
  static const int _maxReleases = 60;

  @override
  String get key => 'bandcamp';

  @override
  String get displayName => 'Bandcamp';

  // --------------------------------------------------------------- searching

  @override
  Future<List<SourceTrack>> search(String query, {int limit = 20}) async {
    if (query.trim().isEmpty) return const [];

    final json = await _json.postJson(
      Uri.https(
        'bandcamp.com',
        '/api/bcsearch_public_api/1/autocomplete_elastic',
      ),
      {
        'search_text': query,
        // Tracks only. An album hit is not a song, and a band hit is not
        // anything the matcher can score.
        'search_filter': 't',
        'full_page': false,
        'fan_id': null,
      },
    );

    final results = (json?['auto'] as Map?)?['results'];
    if (results is! List) return const [];

    return [
      for (final entry in results)
        if (entry is Map) ?_fromSearch(entry.cast<String, Object?>()),
    ].take(limit).toList();
  }

  SourceTrack? _fromSearch(Map<String, Object?> json) {
    if (json['type'] != 't') return null;
    final url = json['item_url_path'] as String?;
    final name = (json['name'] as String?)?.trim();
    if (url == null || name == null || name.isEmpty) return null;

    final link = parseLink(url);
    if (link == null || link.kind != BandcampLinkKind.track) return null;

    final band = (json['band_name'] as String?)?.trim();
    final shaped = _shape(name, explicitArtist: null, pageArtist: band);

    return SourceTrack(
      ref: _refFor(link.host, link.path),
      title: shaped.title,
      artist: shaped.artist,
      featuring: shaped.featuring,
      album: json['album_name'] as String?,
      // Not reported by search. Zero is what the matcher reads as "unknown",
      // which is the truth.
      duration: Duration.zero,
      artworkUrl: _largeArtwork(json['img'] as String?),
      variant: shaped.variant,
      uploaderName: band,
    );
  }

  @override
  Future<SourceTrack> details(SourceRef ref) async {
    final release = await _release(Uri.parse(_urlOf(ref)));
    final track = release?.trackFor(ref) ?? release?.tracks.firstOrNull;
    if (track == null) {
      throw SourceFailure.unavailable(title: ref.url ?? ref.id);
    }
    return track.track;
  }

  // -------------------------------------------------------------- streaming

  @override
  Future<List<StreamCandidate>> resolveStreams(SourceRef ref) async {
    final release = await _release(Uri.parse(_urlOf(ref)));
    if (release == null) {
      throw SourceFailure.unavailable(title: ref.url ?? ref.id);
    }

    final entry = release.trackFor(ref);
    if (entry == null) {
      throw SourceFailure.unavailable(title: ref.url ?? ref.id);
    }

    final stream = entry.streamUrl;
    if (stream == null) {
      // Listed, but not streamable to someone who has not bought it — or not
      // released yet. Either way not from here, and the queue should look
      // elsewhere rather than retry.
      throw SourceFailure.noAudioStream(title: entry.track.title);
    }

    final seconds = entry.track.duration.inSeconds;
    return [
      StreamCandidate(
        url: stream,
        codec: AudioCodec.mp3,
        bitrateKbps: 128,
        // Bandcamp does not say. Derived from the length, and marked derived,
        // so the downloader does not treat a few percent of difference as a
        // truncated file.
        sizeBytes: seconds * 16000,
        container: 'mp3',
        isSizeExact: false,
        providerTag: 'mp3-128',
      ),
    ];
  }

  @override
  Stream<List<int>> download(SourceRef ref, StreamCandidate stream) async* {
    var url = stream.url;
    if (url.isEmpty) url = (await resolveStreams(ref)).first.url;

    Stream<List<int>> body;
    try {
      body = await AudioFetch.open(_http, Uri.parse(url), service: displayName);
    } on NetworkFailure catch (failure) {
      // The token in a stream URL lapses. A job that waited in the queue can
      // start with one that has, and the answer is a fresh page rather than a
      // failed track. Safe to retry: a refusal arrives before any bytes, so
      // there is nothing already handed on to duplicate.
      if (!_isExpiredLink(failure)) rethrow;
      log.debug(_tag, 'stream link lapsed, reading the page again');
      final fresh = await resolveStreams(ref);
      body = await AudioFetch.open(
        _http,
        Uri.parse(fresh.first.url),
        service: displayName,
      );
    }
    yield* body;
  }

  static bool _isExpiredLink(NetworkFailure failure) => const {
    'network.server.403',
    'network.server.404',
    'network.server.410',
  }.contains(failure.code);

  // ------------------------------------------------------------- collections

  @override
  bool handles(String url) => parseLink(url) != null;

  @override
  Future<SourceCollection> collection(String url) async {
    final link = parseLink(url);
    if (link == null) throw ImportFailure.unrecognisedLink(input: url);

    if (link.kind == BandcampLinkKind.artist) return _discography(link, url);

    final release = await _release(Uri.https(link.host, link.path));
    if (release == null || release.tracks.isEmpty) {
      throw NotFoundFailure(
        what: 'that Bandcamp ${link.kind.name}',
        hint:
            'Check the link opens in a browser. A release that is not out '
            'yet has nothing to import.',
      );
    }

    final tracks = [for (final entry in release.tracks) entry.track];
    log.info(_tag, '${release.title}: ${tracks.length} tracks');
    return SourceCollection(
      title: release.title,
      author: release.artist,
      artworkUrl: release.artworkUrl,
      sourceUrl: url,
      tracks: tracks,
      origin: PlaylistOrigin.bandcamp,
    );
  }

  /// Every release on an artist's or label's page, as one list.
  Future<SourceCollection> _discography(BandcampLink link, String url) async {
    final page = await AudioFetch.text(
      _http,
      Uri.https(link.host, '/music'),
      service: displayName,
    );
    if (page == null) {
      throw NotFoundFailure(what: 'that Bandcamp page');
    }

    // An artist with one release has no grid: the root sends you straight to
    // it, and what came back is that release's own page.
    final single = _Release.parse(page, host: link.host);
    if (single != null && single.tracks.isNotEmpty) {
      return SourceCollection(
        title: single.title,
        author: single.artist,
        artworkUrl: single.artworkUrl,
        sourceUrl: url,
        tracks: [for (final entry in single.tracks) entry.track],
        origin: PlaylistOrigin.bandcamp,
      );
    }

    final releases = releaseLinksIn(
      page,
      host: link.host,
    ).take(_maxReleases).toList();
    if (releases.isEmpty) {
      throw NotFoundFailure(
        what: 'any releases on that Bandcamp page',
        hint: 'Paste the link to one album instead.',
      );
    }

    final seen = <SourceRef>{};
    final tracks = <SourceTrack>[];
    String? artist;
    String? artwork;

    // One after another rather than all at once: this is a storefront, not
    // an API, and sixty simultaneous page loads from one address is the
    // traffic that gets an address a captcha.
    for (final release in releases) {
      final _Release? parsed;
      try {
        parsed = await _release(release);
      } on RateLimitFailure {
        rethrow;
      } on XPlayFailure catch (failure) {
        log.info(_tag, 'skipped $release (${failure.code})');
        continue;
      }
      if (parsed == null) continue;
      artist ??= parsed.artist;
      artwork ??= parsed.artworkUrl;
      for (final entry in parsed.tracks) {
        if (seen.add(entry.track.ref)) tracks.add(entry.track);
      }
    }

    if (tracks.isEmpty) {
      throw NotFoundFailure(what: 'any playable tracks on that Bandcamp page');
    }

    log.info(
      _tag,
      '${link.host}: ${releases.length} releases, ${tracks.length} tracks',
    );
    return SourceCollection(
      title: artist ?? link.host.split('.').first,
      author: 'Discography',
      artworkUrl: artwork,
      sourceUrl: url,
      tracks: tracks,
      origin: PlaylistOrigin.bandcamp,
    );
  }

  /// Links to releases on a discography page, in the order it lists them.
  ///
  /// Two places, because the page itself lays out only the first screenful:
  /// the rest arrive in a `data-client-items` attribute the page's script
  /// renders on scroll.
  static List<Uri> releaseLinksIn(String page, {required String host}) {
    final unescaped = unescapeHtml(page);
    final found = <String>{};
    final links = <Uri>[];

    void add(String? absoluteHost, String path) {
      final clean = path.split(RegExp('[?#]')).first;
      final uri = Uri.https(absoluteHost ?? host, clean);
      if (found.add(uri.toString())) links.add(uri);
    }

    for (final match in RegExp(
      r'href="(?:https://([a-z0-9-]+\.bandcamp\.com))?(/(?:album|track)/[^"?#]+)',
    ).allMatches(page)) {
      add(match.group(1), match.group(2)!);
    }
    for (final match in RegExp(
      r'"page_url"\s*:\s*"(?:https://([a-z0-9-]+\.bandcamp\.com))?(/(?:album|track)/[^"]+)"',
    ).allMatches(unescaped)) {
      add(match.group(1), match.group(2)!);
    }
    return links;
  }

  // ---------------------------------------------------------------- reading

  Future<_Release?> _release(Uri url) async {
    final page = await AudioFetch.text(_http, url, service: displayName);
    if (page == null) return null;
    final release = _Release.parse(page, host: url.host);
    if (release == null) {
      // The page loaded and the data is not where it has always been. That is
      // the site changing, not the track going away.
      throw SourceFailure.extractorBroken(
        source: displayName,
        cause: 'no player data on $url',
      );
    }
    return release;
  }

  static SourceRef _refFor(String host, String path) => SourceRef(
    provider: 'bandcamp',
    id: '$host$path',
    url: 'https://$host$path',
  );

  static String _urlOf(SourceRef ref) => ref.url ?? 'https://${ref.baseId}';

  /// The same cover at a size worth keeping. Search hands out a thumbnail.
  static String? _largeArtwork(String? url) =>
      url?.replaceFirst(RegExp(r'_\d+\.(jpg|png)$'), '_10.jpg');

  /// Recognises a Bandcamp link and says what it points at.
  ///
  /// Only `*.bandcamp.com`: artists on a custom domain are Bandcamp pages too,
  /// but nothing about the address says so, and fetching every pasted URL to
  /// find out is not a price worth paying for the few of them.
  static BandcampLink? parseLink(String input) {
    var text = input.trim();
    if (!text.contains('bandcamp.com')) return null;
    if (!text.startsWith('http')) text = 'https://$text';
    final uri = Uri.tryParse(text);
    if (uri == null) return null;

    final host = uri.host.toLowerCase();
    if (!host.endsWith('.bandcamp.com')) return null;
    // The site's own pages, not an artist's.
    if (const {
      'www.bandcamp.com',
      'daily.bandcamp.com',
      'f4.bcbits.com',
    }.contains(host)) {
      return null;
    }

    final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    if (segments.length >= 2 &&
        (segments[0] == 'track' || segments[0] == 'album')) {
      return BandcampLink(
        host: host,
        path: '/${segments[0]}/${segments[1]}',
        kind: segments[0] == 'track'
            ? BandcampLinkKind.track
            : BandcampLinkKind.album,
      );
    }
    if (segments.isEmpty ||
        (segments.length == 1 &&
            const {'music', 'releases'}.contains(segments[0]))) {
      return BandcampLink(host: host, path: '/', kind: BandcampLinkKind.artist);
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

enum BandcampLinkKind { track, album, artist }

/// What a pasted Bandcamp address points at.
class BandcampLink {
  const BandcampLink({
    required this.host,
    required this.path,
    required this.kind,
  });

  final String host;
  final String path;
  final BandcampLinkKind kind;
}

/// One release page, read.
class _Release {
  const _Release({
    required this.title,
    required this.tracks,
    this.artist,
    this.artworkUrl,
  });

  final String title;
  final String? artist;
  final String? artworkUrl;
  final List<_Entry> tracks;

  _Entry? trackFor(SourceRef ref) {
    for (final entry in tracks) {
      if (entry.track.ref.baseId == ref.baseId) return entry;
    }
    // A single-track page lists exactly the track it is, whatever its link
    // says — a track whose address changed is still the only one there.
    return tracks.length == 1 ? tracks.single : null;
  }

  static _Release? parse(String page, {required String host}) {
    final raw = RegExp(r'data-tralbum="([^"]*)"').firstMatch(page)?.group(1);
    if (raw == null) return null;

    final Object? decoded;
    try {
      decoded = jsonDecode(unescapeHtml(raw));
    } on FormatException {
      return null;
    }
    if (decoded is! Map) return null;
    final tralbum = decoded.cast<String, Object?>();

    final current = (tralbum['current'] as Map?)?.cast<String, Object?>();
    final isAlbum = tralbum['item_type'] == 'album';
    final pageArtist = (tralbum['artist'] as String?)?.trim();
    final releaseTitle = (current?['title'] as String?)?.trim() ?? 'Bandcamp';

    // A track page does not name its album in the player data. The structured
    // data every page carries for search engines does.
    final album = isAlbum ? releaseTitle : _albumFromStructuredData(page);

    final artId = tralbum['art_id'];
    final artwork = artId is num
        ? 'https://f4.bcbits.com/img/a${artId.toInt()}_10.jpg'
        : null;
    final year = _yearIn(
      current?['release_date'] as String? ??
          tralbum['album_release_date'] as String?,
    );

    // The link the page was served under, for a track that does not carry one
    // of its own — which on a track page is the only track there is.
    final pageUrl = tralbum['url'] as String?;
    final pagePath = pageUrl == null ? null : Uri.tryParse(pageUrl)?.path;

    final entries = <_Entry>[];
    final info = tralbum['trackinfo'];
    if (info is List) {
      for (final item in info) {
        if (item is! Map) continue;
        final json = item.cast<String, Object?>();
        final title = (json['title'] as String?)?.trim();
        if (title == null || title.isEmpty) continue;

        final path =
            json['title_link'] as String? ?? (isAlbum ? null : pagePath);
        if (path == null) continue;

        final shaped = _shape(
          title,
          explicitArtist: (json['artist'] as String?)?.trim(),
          pageArtist: pageArtist,
        );
        final file = json['file'];
        final stream = file is Map ? file['mp3-128'] as String? : null;

        entries.add(
          _Entry(
            track: SourceTrack(
              ref: BandcampSource._refFor(host, path),
              title: shaped.title,
              artist: shaped.artist,
              featuring: shaped.featuring,
              album: album,
              duration: Duration(
                milliseconds: (((json['duration'] as num?) ?? 0) * 1000)
                    .round(),
              ),
              artworkUrl: artwork,
              year: year,
              variant: shaped.variant,
              uploaderName: pageArtist,
            ),
            streamUrl: stream,
          ),
        );
      }
    }

    return _Release(
      title: releaseTitle,
      artist: pageArtist,
      artworkUrl: artwork,
      tracks: entries,
    );
  }

  static String? _albumFromStructuredData(String page) {
    for (final match in RegExp(
      r'<script type="application/ld\+json"[^>]*>([\s\S]*?)</script>',
    ).allMatches(page)) {
      try {
        final json = jsonDecode(match.group(1)!);
        if (json is! Map) continue;
        final album = json['inAlbum'];
        if (album is Map && album['name'] is String) {
          return (album['name']! as String).trim();
        }
      } on FormatException {
        continue;
      }
    }
    return null;
  }

  static int? _yearIn(String? text) {
    if (text == null) return null;
    final match = RegExp(r'\b(19|20)\d{2}\b').firstMatch(text);
    return match == null ? null : int.parse(match.group(0)!);
  }
}

/// A track on a page, and the stream the page offers for it, if any.
class _Entry {
  const _Entry({required this.track, this.streamUrl});

  final SourceTrack track;
  final String? streamUrl;
}

/// Title, artist, featured names and variant for one Bandcamp track.
///
/// The page's artist is the authority: it is the account that uploaded the
/// music, which on Bandcamp is the musician or their label. The title is left
/// as the artist wrote it — "Intro - Reprise" is a song name, not an artist
/// and a title — with one exception: a various-artists compilation, whose
/// tracks are routinely listed as "Artist - Song" under the label's name.
({String title, String artist, List<String> featuring, TrackVariant variant})
_shape(
  String rawTitle, {
  required String? explicitArtist,
  required String? pageArtist,
}) {
  final fallback = explicitArtist ?? pageArtist ?? 'Unknown artist';
  // Parsed with no uploader to fall back on, so an artist in the answer can
  // only have come out of the title itself.
  final parsed = TitleParser.parse(rawTitle);
  final split = parsed.artist != 'Unknown artist';

  if (split && explicitArtist == null && _isVarious(pageArtist)) {
    return (
      title: parsed.title,
      artist: parsed.artist,
      featuring: parsed.featuring,
      variant: parsed.variant,
    );
  }
  return (
    title: split ? rawTitle : parsed.title,
    artist: fallback,
    featuring: split ? const [] : parsed.featuring,
    variant: parsed.variant,
  );
}

bool _isVarious(String? artist) {
  if (artist == null) return true;
  final lower = artist.toLowerCase().trim();
  return lower.isEmpty ||
      lower.startsWith('various') ||
      const {'va', 'v/a', 'v.a.', 'v.a'}.contains(lower);
}
