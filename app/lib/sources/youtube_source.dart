import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:xplay_core/xplay_core.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart' as yt;

import '../core/app_log.dart';
import 'http_json.dart';
import 'proxy_client.dart';
import 'source_models.dart';
import 'title_parser.dart';
import 'track_source.dart';
import 'youtube_hls.dart';
import 'youtube_sabr.dart';
import 'youtube_session.dart';

/// YouTube, via a pure-Dart extractor.
///
/// Chosen over shelling out to yt-dlp because it works identically on Windows
/// and Android with no bundled Python and no external process, and because it
/// reports exact stream sizes — which is what makes the pre-download total on
/// the import screen a real number rather than an estimate.
///
/// Nothing here transcodes. YouTube already serves Opus at roughly 50, 70 and
/// 160 kbps, so XPlay copies the stream it wants straight to disk.
///
/// ## Why the extraction is spelled out rather than left to the library
///
/// The extractor's defaults stopped working, in two separate places, and both
/// failures looked like something they were not:
///
///  * Before resolving anything the library fetches the ordinary watch page.
///    That page now answers a plain HTTP client with a captcha and HTTP 429 —
///    on the first request, from an address that has downloaded nothing. The
///    library reads 429 as rate limiting, which is how a fresh install came to
///    report "YouTube is temporarily limiting requests" before a single byte
///    had been transferred. [_manifest] passes `requireWatchPage: false`, and
///    the InnerTube player endpoint answers happily without it.
///
///  * The player endpoint still hands out stream URLs, but from an address
///    YouTube has decided about, those URLs serve 1,048,576 bytes and answer
///    403 to everything past it. That is a nasty shape of bug: a test that
///    reads a short prefix passes, and every real download of the same video
///    dies a second later. The headset client (`ANDROID_VR`) is the one that
///    answers at all, and it only does so when the player request carries a
///    visitor id — which is why [_visitorId] exists.
///
///  * The version that client claims goes stale, and does not fail as a
///    version problem. A retired build is answered with `LOGIN_REQUIRED` —
///    "sign in to confirm you're not a bot" — for every video, which is
///    exactly what a blocked address looks like. See [_headsetVersion]; it is
///    the first thing to check when everything stops at once.
///
/// ## The budget, and the way around it
///
/// The megabyte above is not a limit on how much one request may ask for, nor
/// is it spent per URL or per visitor id: walking the file in smaller windows,
/// re-resolving a fresh URL for every window, and minting a new identity
/// alongside each one were all measured, and all three stop at the same byte.
/// It is a budget of delivered bytes per video, per address, and nothing a
/// client can do resets it.
///
/// What is not under it is HLS. The same audio, cut into a few dozen segments
/// of a few hundred kilobytes, transfers whole and at full speed from the same
/// refused address — so when the probe at resolve time finds the budget in
/// force, [resolveStreams] returns the playlist renditions instead and
/// [download] reads them a segment at a time. See `youtube_hls.dart`.
///
/// Not every video is offered HLS, and for one that is not there may be no
/// route left at all from a refused address; yt-dlp cannot fetch those from
/// here either. That case ends in [SourceFailure.verificationRequired], which
/// names the address rather than blaming the extractor, because the two want
/// completely different things from the user.
///
/// ## Signing in
///
/// Everything above describes the anonymous path, which is still the default
/// and still the fallback. When the user has supplied a cookies file, requests
/// go out as the `TVHTML5` client carrying that session instead.
///
/// The client swap is not optional: `ANDROID_VR` does not work with logged-in
/// cookies at all — yt-dlp switches to its `tv`/`web` clients for exactly this
/// reason — so sending the session on the headset client would be worse than
/// sending nothing. Search and details always use the session when there is
/// one, because those are plain JSON and cannot fail in an interesting way.
/// [_manifest] tries it *first* and keeps the anonymous headset attempt behind
/// it, because stream URLs are where a client difference actually bites, and a
/// session that turns out not to serve whole files must not cost the user the
/// path that already worked.
/// Something that can search YouTube from the user's own browser: the browser
/// extension, reached over the loopback bridge.
abstract interface class BrowserSearcher {
  /// Whether an extension that can search is connected right now.
  bool get searchAvailable;

  /// The `videoRenderer` objects YouTube's results page holds for [query].
  ///
  /// Throws when the browser does not answer.
  Future<List<Map<String, Object?>>> searchYoutube(String query);
}

class YoutubeSource implements AudioSource, UploadIndex {
  YoutubeSource({
    http.Client? httpClient,
    YoutubeSessionStore? sessions,
    ProxyConfig? proxy,
    SabrSessionStore? sabrSessions,
  })  : _injectedHttp = httpClient,
        _sessions = sessions,
        _proxy = proxy,
        _sabrSessions = sabrSessions;

  /// Playback sessions handed over by a browser, or null on an install that
  /// has never been given one. See [SabrSessionStore]: this is what turns a
  /// refused address back into a working one for every video rather than the
  /// few that offer a playlist.
  final SabrSessionStore? _sabrSessions;

  /// The user's browser, for searches YouTube refuses this app. Set once the
  /// bridge exists, which is built after this.
  BrowserSearcher? browser;

  /// Until when searches go to the browser first. A refusal is about the
  /// address, so the next search would only be refused again, slowly.
  DateTime? _browserFirstUntil;

  static const Duration _browserFirstFor = Duration(minutes: 10);

  static const String _tag = 'youtube';

  /// Where the current session comes from, or null for an install that has
  /// never been given cookies.
  ///
  /// Asked on every request rather than read once, so replacing the cookies
  /// file applies to the next request instead of the next launch.
  final YoutubeSessionStore? _sessions;

  /// The user's signed-in session, or null to stay anonymous.
  YoutubeSession? get _session => _sessions?.session;

  /// Whether requests should carry a session.
  bool get _signedIn => _session != null;

  /// Supplied by a test that wants to see the requests. Never closed here —
  /// whoever passed it in owns it.
  final http.Client? _injectedHttp;

  /// Where YouTube's traffic goes out, or null for the ordinary connection.
  ///
  /// See [ProxyConfig] for why an exit address is the one thing that reopens a
  /// refused network. Applied to *both* clients below rather than only to the
  /// one that reads bytes: a manifest resolved from the blocked address hands
  /// back URLs that are already refusals, so resolving and reading have to
  /// leave from the same place or the detour buys nothing.
  final ProxyConfig? _proxy;

  http.Client? _ownHttp;

  /// Used for the visitor-id lookup and for reading stream bytes. Kept apart
  /// from the extractor's own client because these requests are ours.
  http.Client get _http =>
      _injectedHttp ?? (_ownHttp ??= proxiedClient(_proxy));

  yt.YoutubeExplode? _client;

  http.Client? _extractorHttp;

  yt.YoutubeExplode get _yt => _client ??= yt.YoutubeExplode(
        httpClient: _NoMediaGateClient(
          _extractorHttp = proxiedClient(_proxy),
        ),
      );

  @override
  String get key => 'youtube';

  @override
  String get displayName => 'YouTube';

  /// Searches YouTube.
  ///
  /// Through the InnerTube search endpoint, for the reason the header gives
  /// about the watch page: the extractor's search reads `/results`, which is
  /// the same HTML wall, and it is the single most-used request in the app —
  /// every track imported from Spotify is matched by searching. An overnight
  /// queue measured 706 refusals out of 800 matches there, each one a socket
  /// timeout or a 429 that cost the job up to a minute before the next source
  /// was tried. The player endpoint's sibling answers the same query in under
  /// 300 ms, as JSON rather than a megabyte of HTML.
  ///
  /// The extractor is kept as the fallback: if YouTube reshapes the response
  /// the walk below finds nothing, and one working path is worth the round
  /// trip.
  @override
  Future<List<SourceTrack>> search(String query, {int limit = 20}) async {
    if (query.trim().isEmpty) return const [];
    if (_browserFirstUntil?.isAfter(DateTime.now()) ?? false) {
      final found = await _searchInBrowser(query, limit);
      if (found != null) return found;
    }
    try {
      return await _searchDirectly(query, limit);
    } on XPlayFailure catch (failure) {
      if (failure is CancelledFailure) rethrow;
      final found = await _searchInBrowser(query, limit);
      if (found == null) rethrow;
      log.info(_tag, 'search refused (${failure.code}), the browser answered');
      _browserFirstUntil = DateTime.now().add(_browserFirstFor);
      return found;
    }
  }

  /// [query] asked by the user's browser, or null when it cannot answer.
  Future<List<SourceTrack>?> _searchInBrowser(String query, int limit) async {
    final browser = this.browser;
    if (browser == null || !browser.searchAvailable) return null;
    try {
      return _tracksFrom(await browser.searchYoutube(query), limit);
    } on Object catch (error) {
      log.info(_tag, 'the browser could not search ($error)');
      _browserFirstUntil = null;
      return null;
    }
  }

  Future<List<SourceTrack>> _searchDirectly(String query, int limit) {
    return _guard('search YouTube', () async {
      final found = await _searchTwiceIfNeeded(query, limit);
      if (found.isNotEmpty) return found;

      log.debug(_tag, 'InnerTube search returned nothing, trying /results');
      final results = await _yt.search.search(query);
      return [
        for (final video in results.take(limit)) _toSourceTrack(video),
      ];
    });
  }

  /// The search endpoint, and once more with a fresh visitor id if it refuses.
  ///
  /// The same medicine [_manifest] takes, for the same illness and on the same
  /// evidence: a refusal is a fact about the id, not about the query. It
  /// matters more here than it looks, because a search is not retried anywhere
  /// above this. One refused search is one query's worth of results silently
  /// missing from a list that still looks complete — and the query most likely
  /// to be the one lost is the *first*, which is the only one that carries the
  /// artist's name. That is how "Frothurn - Autumn Feels" came to be searched
  /// for and answered with six uploads of a JVKE song: the specific search was
  /// dropped and the loose fallback was not.
  Future<List<SourceTrack>> _searchTwiceIfNeeded(String query, int limit) async {
    for (var attempt = 0; ; attempt++) {
      try {
        return await _innerTubeSearch(query, limit);
      } catch (error, stackTrace) {
        if (attempt >= 1) Error.throwWithStackTrace(error, stackTrace);
        log.debug(_tag, 'search refused ($error), retrying with a fresh id');
        await _refreshVisitorData();
      }
    }
  }

  static const String _searchEndpoint =
      'https://www.youtube.com/youtubei/v1/search?prettyPrint=false';

  /// `type=video`, the same filter the website sets when you pick "Videos".
  ///
  /// Without it the reply is padded with channels, playlists and shelves, and
  /// a shelf's contents are the wrong thing to match a song against.
  ///
  /// Base64, not percent-encoded base64: this travels in a JSON body, where
  /// nothing decodes `%3D` back into the `=` the blob ends with.
  static const String _videosOnly = 'EgIQAQ==';

  Future<List<SourceTrack>> _innerTubeSearch(String query, int limit) async {
    final identity = await _identity();
    final response = await _http
        .post(
          Uri.parse(_searchEndpoint),
          headers: {
            'Content-Type': 'application/json',
            ...identity.headers,
          },
          body: jsonEncode({
            'context': {'client': identity.client},
            'query': query,
            'params': _videosOnly,
          }),
        )
        .timeout(const Duration(seconds: 20));

    if (response.statusCode == 429) {
      throw const RateLimitFailure(service: 'YouTube');
    }
    if (response.statusCode != 200) {
      throw HttpException(
        'search endpoint answered ${response.statusCode}',
        uri: Uri.parse(_searchEndpoint),
      );
    }

    // Walked rather than indexed. The reply nests its results differently
    // depending on the client, whether a shelf was included and whether the
    // query was corrected, and every one of those layouts has broken a
    // hand-written path at some point. What does not change is the name of the
    // object describing one video, so that is what is looked for.
    final renderers = <Map<String, Object?>>[];
    _walk(jsonDecode(response.body), (node) {
      final renderer = node['videoRenderer'] ?? node['compactVideoRenderer'];
      if (renderer is Map<String, Object?>) renderers.add(renderer);
    });
    return _tracksFrom(renderers, limit);
  }

  List<SourceTrack> _tracksFrom(
    List<Map<String, Object?>> renderers,
    int limit,
  ) {
    final tracks = <SourceTrack>[];
    final seen = <String>{};
    for (final renderer in renderers) {
      final track = _fromSearchRenderer(renderer);
      if (track == null || !seen.add(track.ref.id)) continue;
      tracks.add(track);
      if (tracks.length >= limit) break;
    }
    return tracks;
  }

  /// Visits [node] and everything nested inside it.
  static void _walk(Object? node, void Function(Map<String, Object?>) visit) {
    if (node is Map<String, Object?>) {
      visit(node);
      for (final value in node.values) {
        _walk(value, visit);
      }
    } else if (node is List) {
      for (final value in node) {
        _walk(value, visit);
      }
    }
  }

  SourceTrack? _fromSearchRenderer(Map<String, Object?> renderer) {
    final videoId = renderer['videoId'];
    if (videoId is! String || videoId.length != 11) return null;

    final rawTitle = _text(renderer['title']);
    if (rawTitle.isEmpty) return null;

    final author = _text(renderer['ownerText'] ?? renderer['shortBylineText']);
    final parsed = TitleParser.parse(rawTitle, uploader: author);

    return SourceTrack(
      ref: SourceRef(
        provider: key,
        id: videoId,
        url: 'https://www.youtube.com/watch?v=$videoId',
      ),
      title: parsed.title,
      artist: parsed.artist,
      featuring: parsed.featuring,
      duration: _lengthOf(renderer),
      // `hqdefault`, not `maxresdefault`: a maxres frame does not exist for
      // every upload, and a 404 here is a track that silently has no cover.
      artworkUrl: 'https://i.ytimg.com/vi/$videoId/hqdefault.jpg',
      variant: parsed.variant,
      uploaderName: author.isEmpty ? null : author,
      viewCount: _viewsOf(renderer),
    );
  }

  /// A renderer's runtime, from whichever of the three shapes it used.
  static Duration _lengthOf(Map<String, Object?> renderer) {
    final seconds = renderer['lengthSeconds'];
    if (seconds is String) {
      final parsed = int.tryParse(seconds);
      if (parsed != null) return Duration(seconds: parsed);
    }

    // "2:25", or "1:02:25" for anything over an hour. A live stream has no
    // length at all, which is the zero below and is exactly what the matcher
    // wants to see for one.
    final text = _text(renderer['lengthText']);
    final parts = text.split(':').map(int.tryParse).toList();
    if (parts.isEmpty || parts.contains(null)) return Duration.zero;
    var total = 0;
    for (final part in parts) {
      total = total * 60 + part!;
    }
    return Duration(seconds: total);
  }

  /// "1,234,567 views" — and "1.2M views" when the client feels like it, which
  /// is not worth decoding for a field only used to break ties.
  static int? _viewsOf(Map<String, Object?> renderer) {
    final digits = _text(renderer['viewCountText']).replaceAll(RegExp(r'\D'), '');
    return digits.isEmpty ? null : int.tryParse(digits);
  }

  /// Flattens InnerTube's two ways of holding a string.
  static String _text(Object? node) {
    if (node is! Map) return '';
    final simple = node['simpleText'];
    if (simple is String) return simple;
    final runs = node['runs'];
    if (runs is! List) return '';
    return [
      for (final run in runs)
        if (run is Map && run['text'] is String) run['text'] as String,
    ].join();
  }

  /// Metadata for one video.
  ///
  /// Asked of the InnerTube player endpoint rather than of the extractor's
  /// `videos.get`, which has only one path and that path is the watch page —
  /// the wall this file's header describes. [_manifest] has passed
  /// `requireWatchPage: false` for a while, so streams resolved while details
  /// did not, and an import calls details first: the app refused videos at the
  /// metadata step that it was perfectly able to download a moment later, and
  /// reported them as deleted. Same endpoint and same client as the manifest
  /// now, so the two agree about what exists.
  @override
  Future<SourceTrack> details(SourceRef ref) =>
      _guard('read video details', () => _playerDetails(ref.baseId));

  /// Calls the player endpoint and turns `videoDetails` into a [SourceTrack].
  ///
  /// Retries with a fresh visitor id, for the same reason and on the same
  /// evidence as [_manifest]: a bot check is a fact about the id, not about the
  /// video, and one replacement clears it about half the time.
  ///
  /// The bot check specifically is what earns the extra attempts. Every other
  /// [SourceFailure] here — deleted, private, age gated, blocked in this
  /// country — is the endpoint's considered answer, and asking again with a
  /// different id gets the same answer more slowly.
  Future<SourceTrack> _playerDetails(String videoId) async {
    Object? lastError;
    StackTrace? lastStack;

    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        return await _requestPlayerDetails(videoId);
      } on SourceFailure catch (failure, stackTrace) {
        if (failure.code != 'source.sign_in_required') rethrow;
        lastError = failure;
        lastStack = stackTrace;
        if (attempt < 2) await _refreshVisitorData();
      } catch (error, stackTrace) {
        lastError = error;
        lastStack = stackTrace;
        if (attempt < 2) await _refreshVisitorData();
      }
    }

    Error.throwWithStackTrace(lastError!, lastStack!);
  }

  Future<SourceTrack> _requestPlayerDetails(String videoId) async {
    final identity = await _identity();
    final response = await _http
        .post(
          Uri.parse(_playerEndpoint),
          headers: {
            'Content-Type': 'application/json',
            ...identity.headers,
          },
          body: jsonEncode({
            'context': {'client': identity.client},
            'videoId': videoId,
            'contentCheckOk': true,
            'racyCheckOk': true,
          }),
        )
        .timeout(const Duration(seconds: 20));

    if (response.statusCode != 200) {
      throw HttpException(
        'player endpoint answered ${response.statusCode}',
        uri: Uri.parse(_playerEndpoint),
      );
    }

    final root = jsonDecode(response.body) as Map<String, Object?>;
    final status = root['playabilityStatus'] as Map<String, Object?>?;
    final state = status?['status'] as String?;
    final reason = status?['reason'] as String? ?? '';

    if (state != null && state != 'OK') {
      throw _playabilityFailure(state, reason, videoId);
    }

    final video = root['videoDetails'] as Map<String, Object?>?;
    if (video == null) {
      throw SourceFailure.extractorBroken(source: 'YouTube');
    }
    return _sourceTrackFromPlayer(videoId, video);
  }

  /// Maps a non-OK `playabilityStatus` onto the failure that describes it.
  ///
  /// `LOGIN_REQUIRED` is the important one: it means "sign in to confirm you're
  /// not a bot", not that anything is missing, and it is applied per video, so
  /// one refusal says nothing about the next.
  static XPlayFailure _playabilityFailure(
    String state,
    String reason,
    String videoId,
  ) {
    final lower = reason.toLowerCase();
    if (state == 'LOGIN_REQUIRED') {
      if (lower.contains('bot') || lower.contains('sign in')) {
        return SourceFailure.signInRequired(title: videoId);
      }
      if (lower.contains('age')) {
        return SourceFailure.ageRestricted(title: videoId);
      }
    }
    if (lower.contains('age')) {
      return SourceFailure.ageRestricted(title: videoId);
    }
    if (lower.contains('country') || lower.contains('region')) {
      return SourceFailure.regionBlocked(title: videoId);
    }
    return SourceFailure.unavailable(title: videoId);
  }

  // ------------------------------------------------------------- describing

  /// How many oEmbed lookups are in flight at once.
  ///
  /// oEmbed is a static, unauthenticated endpoint that returns a few hundred
  /// bytes and takes no part in the bot checks the player call is subject to,
  /// so it tolerates far more than the one-request-per-nine-seconds the
  /// download pacer has learned. Six is chosen to keep a whole-library audit
  /// down to about a minute for a thousand tracks while staying obviously
  /// polite; measured on a real library, 120 lookups at eight at a time
  /// completed without a single refusal.
  static const int _describeConcurrency = 6;

  @override
  Future<Map<SourceRef, SourceTrack?>> describeUploads(
    List<SourceRef> refs,
  ) async {
    final answers = <SourceRef, SourceTrack?>{};
    // Plain chunks rather than a worker pool: the batch handed over is already
    // sized by the caller, every lookup costs about the same, and a pool would
    // be machinery for a saving nobody would notice.
    for (var i = 0; i < refs.length; i += _describeConcurrency) {
      final slice = refs.skip(i).take(_describeConcurrency).toList();
      final found = await Future.wait([
        for (final ref in slice) _describeOne(ref),
      ]);
      for (var j = 0; j < slice.length; j++) {
        if (found[j] case final answer?) answers[slice[j]] = answer.track;
      }
    }
    return answers;
  }

  /// One oEmbed lookup, turning every outcome into a value.
  ///
  /// Null means "could not ask" — a timeout, a refusal, an outage. A returned
  /// wrapper holding a null track means YouTube answered and the video is not
  /// there: 404 for a deleted one, 401 for one that has been made private.
  /// Those two are the whole reason the wrapper exists, because the audit says
  /// something quite different about a video that is gone than about a video
  /// it failed to reach.
  Future<_Described?> _describeOne(SourceRef ref) async {
    final watch = 'https://www.youtube.com/watch?v=${ref.baseId}';
    final url = Uri.https('www.youtube.com', '/oembed', {
      'url': watch,
      'format': 'json',
    });

    try {
      final json = await _oembed.getObject(url);
      // 404 arrives here as null: the video has been deleted.
      if (json == null) return const _Described(null);

      final rawTitle = json['title'] as String? ?? '';
      if (rawTitle.isEmpty) return null;
      final author = json['author_name'] as String? ?? '';
      final parsed = TitleParser.parse(rawTitle, uploader: author);

      return _Described(
        SourceTrack(
          ref: SourceRef(provider: key, id: ref.baseId, url: watch),
          title: parsed.title,
          artist: parsed.artist,
          featuring: parsed.featuring,
          // oEmbed does not carry a length. Left at zero rather than guessed,
          // and the audit reads zero as "no opinion" rather than as a
          // disagreement — see `MatchIssue.wrongLength`.
          duration: Duration.zero,
          artworkUrl: json['thumbnail_url'] as String?,
          variant: parsed.variant,
          uploaderName: author.isEmpty ? null : author,
        ),
      );
    } on XPlayFailure catch (failure) {
      // A private video answers 401 rather than 404. It is just as gone as a
      // deleted one as far as re-downloading is concerned.
      if (failure.code == 'network.server.401' ||
          failure.code == 'network.server.403') {
        return const _Described(null);
      }
      log.debug(_tag, 'could not describe ${ref.baseId}: ${failure.code}');
      return null;
    }
  }

  /// Client for the oEmbed endpoint.
  ///
  /// Its own rather than the extractor's, because this is an ordinary public
  /// JSON API and [JsonHttp] is what the app uses for those: it already turns
  /// a 404 into a null and a 429 into a [RateLimitFailure], which is exactly
  /// the vocabulary [describeUploads] answers in.
  JsonHttp get _oembed => _oembedClient ??= JsonHttp(
        serviceName: displayName,
        client: _injectedHttp ?? proxiedClient(_proxy),
      );

  JsonHttp? _oembedClient;

  SourceTrack _sourceTrackFromPlayer(
    String videoId,
    Map<String, Object?> video,
  ) {
    final rawTitle = video['title'] as String? ?? videoId;
    final author = video['author'] as String? ?? '';
    final parsed = TitleParser.parse(rawTitle, uploader: author);
    final seconds = int.tryParse(video['lengthSeconds'] as String? ?? '') ?? 0;

    return SourceTrack(
      ref: SourceRef(
        provider: key,
        id: videoId,
        url: 'https://www.youtube.com/watch?v=$videoId',
      ),
      title: parsed.title,
      artist: parsed.artist,
      featuring: parsed.featuring,
      duration: Duration(seconds: seconds),
      // The player response carries a thumbnail list rather than the
      // extractor's ThumbnailSet; this is the same URL that set would build.
      artworkUrl: 'https://i.ytimg.com/vi/$videoId/maxresdefault.jpg',
      // Chapter splitting lives or dies on this field.
      description: video['shortDescription'] as String?,
      variant: parsed.variant,
      uploaderName: author.isEmpty ? null : author,
      viewCount: int.tryParse(video['viewCount'] as String? ?? ''),
    );
  }

  /// Stream metadata from the last manifest, keyed `videoId:itag`.
  ///
  /// [download] needs the extractor's own `StreamInfo` object, not just a URL,
  /// so it is kept from the resolve step. Bounded so a long import cannot grow
  /// it without limit.
  final Map<String, yt.AudioOnlyStreamInfo> _streamInfoCache = {};

  static const int _streamCacheLimit = 200;

  @override
  Future<List<StreamCandidate>> resolveStreams(SourceRef ref) =>
      _guard('find audio for this video', () async {
        final audio = await _audioStreams(ref);
        final direct = [
          for (final stream in audio)
            StreamCandidate(
              url: stream.url.toString(),
              codec: AudioCodec.fromName(stream.audioCodec),
              // Kilobits, decimal — the unit bitrates are quoted in.
              bitrateKbps: (stream.bitrate.bitsPerSecond / 1000).round(),
              sizeBytes: stream.size.totalBytes,
              container: stream.container.name,
              // YouTube always decodes Opus at 48 kHz.
              sampleRate: 48000,
              // The manifest reports a real content length, so playlist size
              // totals are exact rather than guessed.
              isSizeExact: true,
              providerTag: stream.tag.toString(),
            ),
        ];

        // Answered here rather than when the transfer hits the wall, because
        // the candidate is what decides the file's extension and what the
        // library records as the track's codec and bitrate. Swapping the
        // bytes underneath a chosen candidate would file AAC in a `.webm` and
        // claim it was Opus.
        if (await _underBudget(ref.baseId, direct)) return direct;

        // The playlist first, and ahead of hunting for a progressive format
        // that still works, because it is the only route measured to deliver a
        // whole file every time from an address in this state. The hunt below
        // is a guess by comparison: the budget's exact shape resisted every
        // cheap probe tried against it, so a format that answers one request
        // is not a promise about the next thirty.
        final viaPlaylist = await _hlsCandidates(ref);
        if (viaPlaylist.isNotEmpty) {
          log.info(
            _tag,
            'progressive streams capped; '
            'using ${viaPlaylist.length} HLS audio rendition(s)',
          );
          return viaPlaylist;
        }

        // Only worth hunting when there is nothing better. A build that can
        // mint a playback session reaches the adaptive formats whole however
        // small the budget is, and narrowing here would actively take that
        // away: the hunt keeps the *small* streams, which are the progressive
        // ones, and a session serves none of those. A video whose only kept
        // candidate is itag 139 therefore ends up with no working route at
        // all — capped on the ranged reader, unserved by the session — while
        // the itag 251 that would have arrived whole was dropped during
        // resolve. Two of the four videos this was reported for behaved
        // exactly that way, and the two that worked did so only because the
        // hunt happened to come back empty.
        //
        // The premise has also aged: the hunt keeps anything under [_capBytes]
        // on the grounds that it cannot meet the ceiling, and the ceiling
        // being enforced now cuts a 667 KB stream at 64 KB.
        // A build that can mint reaches the adaptive formats whole and the
        // hunt would take that away — unless this video has already shown
        // that its session is capped too, in which case there is nothing left
        // to protect and a progressive format that still serves is the best
        // thing on offer.
        if (!_sessionCouldServe(ref.baseId)) {
          final servable = await _servableDirect(ref.baseId, direct);
          if (servable.isNotEmpty) {
            log.info(
              _tag,
              'no HLS audio; ${servable.length} progressive format(s) may '
              'still serve whole files',
            );
            return servable;
          }
        }

        // Nothing on offer works. The full list is still the honest answer,
        // and the transfer reports the budget in its own words.
        log.debug(_tag, 'every stream capped and no HLS audio offered');
        return direct;
      });

  // ------------------------------------------------------ the 1 MB ceiling

  /// How much of a video's audio a refused address is allowed.
  ///
  /// One mebibyte, and the shape of the limit is worth being precise about
  /// because three plausible readings of it are all wrong:
  ///
  ///  * It is not a limit on how large a single range may be. Walking the file
  ///    in 512 KB, 128 KB or 64 KB windows stops at exactly the same byte as
  ///    walking it in one — 1,048,576 — just after more requests.
  ///  * It is not spent per URL. Re-resolving a fresh URL for every window,
  ///    which is the obvious workaround, was refused on the second window.
  ///  * It is not spent per identity. Minting a new visitor id alongside every
  ///    fresh URL was refused on the second window too.
  ///
  /// What it actually is: a budget of delivered bytes per video, per address,
  /// which nothing available to a client resets. That is why the answer is a
  /// different protocol rather than a cleverer request.
  static const int _capBytes = 1024 * 1024;

  /// Whether the stream this app would actually take is free of the budget.
  ///
  /// Asked per video rather than once per process, because the budget is
  /// applied per video and genuinely differs between two videos fetched from
  /// the same address in the same second — measured on 2026-08-20, one song
  /// served its whole 3.3 MB while another was cut off at a megabyte. An
  /// answer cached across videos would send half of them down the wrong path.
  ///
  /// The canary is the best Opus stream, not the largest one, and the
  /// difference is the whole trick. Sorting by size puts a multichannel stream
  /// first, and multichannel is exactly what tends to escape the budget:
  /// probing it comes back healthy, the video is declared fine, and the picker
  /// then chooses the Opus stream that is still refused. Asking about the
  /// stream we mean to take is the only question whose answer is worth
  /// anything.
  ///
  /// Costs one request per resolve, and on a healthy connection that request
  /// is cancelled the moment its status arrives.
  Future<bool> _underBudget(String videoId, List<StreamCandidate> direct) async {
    // A transfer of this video was already cut off at the ceiling. That is a
    // measurement and the probe below is a prediction, so it wins outright —
    // including over the shortcut beneath it, which was the other half of the
    // loop: a video whose formats are all small skipped the probe entirely and
    // was declared healthy, and the ceiling being enforced now cuts small
    // streams too.
    if (_capMeasured.contains(videoId)) return false;

    if (direct.isEmpty) return true;

    // Every format is probed, including the ones that end before the ceiling.
    //
    // This used to skip them, on the reasoning that "a stream that ends before
    // the ceiling can never meet it" — and that reasoning has stopped holding.
    // The refusal is not applied only after a megabyte has moved; on a video
    // this address has been decided about it arrives on the first request,
    // whatever its size. Measured on two videos from this queue whose every
    // format was small: 0.83 MB and 0.57 MB in total, both declared healthy
    // here without a single request, both answered 403 before a byte moved.
    //
    // What the shortcut bought was one saved request on a minority of videos.
    // What it cost was routing those videos to the reader that cannot fetch
    // them, and — because nothing had been measured — doing it again on every
    // retry.
    final ranked = [...direct]
      ..sort((a, b) => b.bitrateKbps.compareTo(a.bitrateKbps));
    // Still the best Opus stream where there is one: see above about probing
    // the format the picker will actually take rather than the largest.
    final canary = ranked.firstWhere(
      (c) => c.codec == AudioCodec.opus,
      orElse: () => ranked.first,
    );

    // A probe that could not reach YouTube says nothing about the budget, and
    // guessing "capped" would send a healthy connection down the AAC path for
    // no reason.
    final capped = await _probeOverBudget(canary);
    // Only a definite answer is worth remembering. `null` means the probe
    // could not reach YouTube, and treating that as a measurement is the one
    // mistake this record must not make: it decides whether the browser is
    // skipped, and skipping it on a guess is how a capped video ends up
    // failing at a megabyte instead of downloading.
    if (capped != null) _budgetVerdict[videoId] = !capped;
    if (capped == false) _noteWholeFile(videoId, canary);
    return capped != true;
  }

  // -------------------------------------------- what the probe already knows

  /// What the resolve step measured about a video's ordinary connection.
  ///
  /// `true` — a format was served past the budget, so this address is not
  /// being held to a megabyte on this video. `false` — it was refused, and
  /// only a playback session gets the whole file. Absent — nothing definite
  /// was learned, because the probe could not reach YouTube at all.
  ///
  /// This exists because the answer used to be thrown away the moment it had
  /// chosen a route. [download] then made a playback session for the video
  /// anyway — a browser page load and a capture, per track, serialised behind
  /// every other track's — to fetch bytes the ranged reader was about to fetch
  /// at two to four megabytes a second. On a connection YouTube is not
  /// refusing, that wait *was* the wait before a download visibly started.
  final Map<String, bool> _budgetVerdict = {};

  /// Formats measured to serve past the budget, keyed by video id and holding
  /// provider tags (itags).
  ///
  /// Kept per itag rather than per video because the budget does not fall on
  /// every format evenly — one video served its multichannel formats whole
  /// while refusing Opus past a megabyte — so "this video is fine" is not a
  /// statement a single probe is entitled to make about a format it did not
  /// ask about.
  final Map<String, Set<String>> _wholeFile = {};

  void _noteWholeFile(String videoId, StreamCandidate candidate) {
    final tag = candidate.providerTag;
    if (tag == null) return;
    // One request answering is not a promise about the next thirty, and for a
    // video a transfer was already cut off on it is a promise this class has
    // watched break. Guarded here rather than at each caller so no route can
    // quietly re-open the one that is known not to work.
    if (_capMeasured.contains(videoId)) return;
    if (_wholeFile.length > _streamCacheLimit) {
      _wholeFile.clear();
      _budgetVerdict.clear();
    }
    (_wholeFile[videoId] ??= <String>{}).add(tag);
  }

  /// Whether [stream] will hand over its whole file over the ordinary
  /// connection — asking YouTube directly when the resolve step happened not
  /// to ask about this particular format.
  ///
  /// The resolve probe asks about one format: the best Opus stream, which is
  /// what the picker takes at the default quality. It is not what the picker
  /// takes at every quality — Balanced prefers the AAC stream and Best
  /// available the highest bitrate on offer — and a format nobody measured is
  /// not a format anybody may skip the browser for.
  ///
  /// So it is measured, here, for the price of one request that is cancelled
  /// as soon as its status line arrives. That is worth doing precisely because
  /// of what it is being weighed against: the alternative is a browser page
  /// load and a capture, taking seconds rather than milliseconds, and taking
  /// them one track at a time because there is one page.
  ///
  /// Only ever asked of a video the probe already found healthy. A video it
  /// found capped, or could not reach, goes straight to the session as before:
  /// asking again would spend a round trip to be told what is already known.
  Future<bool> _servesWholeFile(String videoId, StreamCandidate stream) async {
    final tag = stream.providerTag;
    if (tag == null) return false;
    // Stated here as well as enforced in [_noteWholeFile], because this is the
    // answer that decides whether the playback session is asked for at all,
    // and it should not depend on a clearing having happened somewhere else.
    if (_capMeasured.contains(videoId)) return false;
    if (_wholeFile[videoId]?.contains(tag) ?? false) return true;
    if (_budgetVerdict[videoId] != true) return false;

    if (await _probeOverBudget(stream) == false) {
      _noteWholeFile(videoId, stream);
      return true;
    }
    return false;
  }

  /// Unlearns what was measured about [videoId], after the transfer disagreed.
  ///
  /// The probe is a good predictor and not a promise, and the cost of it being
  /// wrong should be one attempt rather than every attempt: without this, a
  /// retry would consult the same stale measurement, skip the session again
  /// and stop at the same megabyte.
  void _forgetWholeFile(String videoId) {
    _wholeFile.remove(videoId);
    _budgetVerdict[videoId] = false;
  }

  /// Videos a real transfer was cut off on, as opposed to probed.
  ///
  /// [_underBudget] re-probes on every resolve, deliberately — the budget is
  /// applied per video and YouTube changes its mind — and that is why
  /// [_forgetWholeFile] on its own was not enough to break the loop: the next
  /// resolve simply overwrote the verdict with a fresh probe, and the probe
  /// says "healthy" for exactly the videos this set exists for. A request that
  /// overruns the ceiling on a spent budget is refused before a byte moves and
  /// the probe sees it; one made while the budget still has room is answered
  /// 206 and truncated during delivery, which the probe never looks at because
  /// it reads the status line and cancels.
  ///
  /// So a transfer that was actually cut off outranks any probe. It is not a
  /// prediction about the budget, it is the budget having been hit.
  final Set<String> _capMeasured = <String>{};

  void _noteCapMeasured(String videoId) {
    if (_capMeasured.length > _streamCacheLimit) _capMeasured.clear();
    _capMeasured.add(videoId);
    _forgetWholeFile(videoId);
    log.info(
      _tag,
      '$videoId was cut off at the budget; '
      'the direct route is out for this video',
    );
  }

  /// How far past the ceiling a stall still reads as the budget.
  ///
  /// The budget is not enforced to the byte: the stops measured across one
  /// session ran to about 1.08× of [_capBytes], and a window is a megabyte
  /// wide so one that begins just under the ceiling can carry the position
  /// past it. Half again is comfortably clear of that and still far short of
  /// where a genuine mid-file stall would land.
  static const int _capStallCeiling = _capBytes + _capBytes ~/ 2;

  /// The budget having caught the playback session too, and the routing that
  /// has to follow from it.
  ///
  /// This is the case the download path had no answer for. The session exists
  /// because the ranged reader is held to a megabyte; when the session is held
  /// to the same megabyte there is nothing left in that direction, and the
  /// walk used to say so as a plain timeout — which records nothing, changes
  /// nothing, and sends the retry back down the identical route. Measured over
  /// one session: 188 stops, fourteen videos, every one of them stopping on
  /// the same byte it stopped on the attempt before, for forty minutes.
  ///
  /// So two things are written down before the failure is raised. The video is
  /// marked as measured, which is what makes the next [resolveStreams] offer
  /// HLS instead of the adaptive formats; and the session is dropped, because
  /// one that has been refused this way is refused for good and a fresh
  /// capture is the only thing that could differ.
  ///
  /// Retryable on purpose, and this is the whole point of the change. The
  /// track goes straight back into the queue, and the attempt that follows is
  /// a *different* attempt rather than the same one repeated — which is the
  /// distinction the old timeout could not make.
  /// Videos whose playback session was held to the budget as well.
  ///
  /// Separate from [_capMeasured], which is about the *direct* route, because
  /// the two decide different things and a video can be in one and not the
  /// other. This one decides whether asking the browser is worth a page load:
  /// once the answer is no, it stays no for the life of the process, and the
  /// download falls through to the playlist route or to the honest refusal.
  final Set<String> _sessionCapped = <String>{};

  /// Whether a playback session is still a route worth planning around for
  /// [videoId] — this build can make one, and this video has not already had
  /// one refused.
  bool _sessionCouldServe(String videoId) =>
      (_sabrSessions?.canMint ?? false) && !_sessionCapped.contains(videoId);

  /// Whether the session route has been ruled out for [videoId], for a test.
  @visibleForTesting
  bool sessionCapped(String videoId) => _sessionCapped.contains(videoId);

  XPlayFailure _sabrBudgetStop(
    SourceRef ref,
    int itag, {
    required int served,
    required int total,
    required String why,
  }) {
    if (_sessionCapped.length > _streamCacheLimit) _sessionCapped.clear();
    _sessionCapped.add(ref.baseId);
    _noteCapMeasured(ref.baseId);
    _sabrSessions?.forget(ref.baseId);
    log.info(
      _tag,
      'the playback session for ${ref.baseId} is capped as well '
      '($served of $total bytes, itag $itag): $why',
    );
    return NetworkFailure.timeout(
      what: 'The download',
      cause: 'the playback session delivered $served bytes of $total and '
          'stopped — $why. Retrying on the playlist route instead',
    );
  }

  /// Which route [download] would take for [stream], for a test.
  ///
  /// True means the ranged reader and no browser at all. Visible for testing
  /// because the alternative is a headless browser engine, which no unit test
  /// can start — and this decision is the difference between a download that
  /// starts now and one that starts in several seconds' time.
  @visibleForTesting
  Future<bool> servesWholeFile(String videoId, StreamCandidate stream) =>
      _servesWholeFile(videoId, stream);

  /// Records the verdict [resolveStreams] would have recorded, for a test.
  ///
  /// [healthy] true is "a format of this video was served past the budget",
  /// false is "it was refused". Leaving it unset entirely is the third state,
  /// and the states are not interchangeable: see [_budgetVerdict].
  @visibleForTesting
  void noteBudgetVerdict(String videoId, {required bool healthy}) =>
      _budgetVerdict[videoId] = healthy;

  /// Records what a transfer being cut off at the ceiling records, for a test.
  ///
  /// The real caller is the ranged reader, several hundred lines and a live
  /// socket away, and what it does to the routing afterwards is the part worth
  /// pinning down.
  @visibleForTesting
  void noteCapMeasured(String videoId) => _noteCapMeasured(videoId);

  /// The resolve step's budget decision, for a test.
  ///
  /// Reached in the app through [resolveStreams], behind a whole InnerTube
  /// manifest. This is the decision itself: true keeps the direct candidates,
  /// false is what sends the resolver to HLS and the download to a playback
  /// session.
  @visibleForTesting
  Future<bool> underBudget(String videoId, List<StreamCandidate> direct) =>
      _underBudget(videoId, direct);

  /// The progressive formats that might still serve a whole file.
  ///
  /// A last resort, reached only when the video offers no playlist audio. The
  /// budget does not fall on every format evenly — on one video the Opus and
  /// stereo AAC streams were all refused past a megabyte while the
  /// multichannel ones were not — so there is sometimes a format left that
  /// works, and returning the whole refused list instead would guarantee
  /// failure.
  ///
  /// "Might" is doing real work in that sentence. The probe below asks each
  /// format one question, and a format that answers it is not thereby promised
  /// to survive thirty more requests; the budget's exact shape defeated every
  /// cheap probe tried against it. This narrows the field rather than settling
  /// it, which is why it sits behind the playlist path rather than in front.
  Future<List<StreamCandidate>> _servableDirect(
    String videoId,
    List<StreamCandidate> direct,
  ) async {
    final servable = <StreamCandidate>[
      // Anything under the ceiling is fine by definition and costs no probe.
      ...direct.where((c) => c.sizeBytes <= _capBytes),
    ];
    final large = direct.where((c) => c.sizeBytes > _capBytes).toList()
      ..sort((a, b) => b.bitrateKbps.compareTo(a.bitrateKbps));

    for (final candidate in large) {
      if (await _probeOverBudget(candidate) == false) {
        _noteWholeFile(videoId, candidate);
        servable.add(candidate);
      }
    }
    return servable;
  }

  /// How much a probe asks for: a quarter megabyte more than the budget.
  ///
  /// The size is the entire point. A request that fits inside the budget is
  /// answered normally whether or not a budget exists, so it cannot tell the
  /// two apart; one that overruns it is refused outright, before a byte moves.
  static const int _probeBytes = _capBytes + 256 * 1024;

  /// Whether [candidate] is under the budget, by asking for more than the
  /// budget allows and reading only the answer.
  ///
  /// Two more obvious probes were tried first and both lie:
  ///
  ///  * A small read from just past the ceiling comes back 206 on a fresh URL
  ///    even for a capped video, because almost none of the budget is spent
  ///    yet. It reports every capped video as healthy.
  ///  * A small read of the file's *tail* comes back 403 for every format of
  ///    some videos, including the formats that then download in full. It
  ///    reports every format as capped and throws away the working ones.
  ///
  /// Asking for more than the budget allows is the only probe that matched
  /// what the transfer goes on to do, on every video tried: on one, it refused
  /// itags 139, 140, 249 and 251 and allowed 256, 258, 328 and 380 — which is
  /// exactly the split the full downloads showed.
  ///
  /// The response body is never read. The status is decided by the request, so
  /// cancelling as soon as it arrives leaves a healthy stream costing a socket
  /// and whatever was already in flight rather than the megabyte and a quarter
  /// that was asked for.
  ///
  /// Returns null for any other answer: a timeout, a dropped socket or a 5xx
  /// is a fact about the network, not about the budget.
  Future<bool?> _probeOverBudget(StreamCandidate candidate) async {
    final end = math.min(_probeBytes, candidate.sizeBytes) - 1;
    try {
      final request = http.Request('GET', Uri.parse(candidate.url))
        ..headers['Range'] = 'bytes=0-$end'
        ..headers['User-Agent'] = _headsetUserAgent;
      final response =
          await _http.send(request).timeout(const Duration(seconds: 20));
      // Cancelled rather than drained: see above.
      await response.stream.listen(null).cancel();
      if (response.statusCode == 206 || response.statusCode == 200) return false;
      if (response.statusCode == 403) return true;
      return null;
    } on Object catch (error) {
      log.debug(_tag, 'budget probe failed: $error');
      return null;
    }
  }

  // ------------------------------------------------------------------- HLS

  /// Marks a candidate as one of the playlist renditions.
  ///
  /// [download] has only the candidate to go on, and the two paths read their
  /// URLs in completely different ways — one is a byte range against a media
  /// file, the other a playlist of several dozen segments. The prefix is what
  /// tells them apart.
  static const String _hlsTagPrefix = 'hls:';

  /// The playlist renditions for [ref], for a test that wants this path
  /// specifically rather than whichever one the probe chooses today.
  ///
  /// Which route [resolveStreams] takes depends on a budget YouTube applies
  /// per video and changes its mind about, so a test that simply resolves and
  /// hopes to exercise the playlist path is a test that passes or fails on the
  /// weather.
  @visibleForTesting
  Future<List<StreamCandidate>> playlistCandidates(SourceRef ref) =>
      _guard('find audio for this video', () => _hlsCandidates(ref));

  /// The audio-only renditions for [ref], as downloadable candidates.
  ///
  /// Empty when this video offers no HLS audio, which is the answer for a few
  /// uploads and always the answer for a live stream.
  Future<List<StreamCandidate>> _hlsCandidates(SourceRef ref) async {
    final master = await _hlsMaster(ref.baseId);
    if (master == null) return const [];

    final renditions = parseAudioRenditions(master);
    final out = <StreamCandidate>[];
    for (final rendition in renditions) {
      final bytes = rendition.sizeBytes;
      final kbps = rendition.bitrateKbps;
      // Without a declared length the download screen would be guessing, and
      // the transfer would have nothing to verify itself against.
      if (bytes == null || kbps == null) continue;
      out.add(
        StreamCandidate(
          url: rendition.playlistUrl,
          // Both renditions YouTube offers here are AAC: itag 233 is HE-AAC
          // around 48 kbps, itag 234 is AAC-LC around 128.
          codec: AudioCodec.aac,
          bitrateKbps: kbps,
          sizeBytes: bytes,
          // Segments are a raw ADTS elementary stream once their ID3 tags come
          // off, so the concatenation really is a `.aac` file.
          container: 'aac',
          // Measured off the frame headers YouTube writes: AAC-LC at 44.1 kHz,
          // stereo, rather than the 48 kHz its Opus is always at.
          sampleRate: 44100,
          // The playlist URL carries the exact audio length in its `sgoap`
          // segment, and stripping the ID3 tags lands on it precisely.
          isSizeExact: true,
          providerTag: '$_hlsTagPrefix${rendition.itag}',
        ),
      );
    }
    return out;
  }

  /// The HLS master playlist for [videoId], or null if none is offered.
  ///
  /// Asked of the phone client specifically. The headset client this file
  /// otherwise prefers does not return `hlsManifestUrl` at all, and the TV
  /// client is refused outright on a network in this state — the phone client
  /// is the one that still hands over a playlist, and it does so even while
  /// the progressive URLs in the same response are capped.
  Future<String?> _hlsMaster(String videoId) async {
    final response = await _http
        .post(
          Uri.parse(_playerEndpoint),
          headers: const {
            'Content-Type': 'application/json',
            'User-Agent': _phoneUserAgent,
          },
          body: jsonEncode({
            'context': {'client': _phoneContext},
            'videoId': videoId,
            'contentCheckOk': true,
            'racyCheckOk': true,
          }),
        )
        .timeout(const Duration(seconds: 20));

    if (response.statusCode != 200) {
      log.debug(_tag, 'phone client answered ${response.statusCode} for HLS');
      return null;
    }

    final root = jsonDecode(response.body) as Map<String, Object?>;
    final streaming = root['streamingData'] as Map<String, Object?>?;
    final url = streaming?['hlsManifestUrl'] as String?;
    if (url == null) return null;

    final master = await _http
        .get(Uri.parse(url), headers: const {'User-Agent': _phoneUserAgent})
        .timeout(const Duration(seconds: 20));
    if (master.statusCode != 200) {
      log.debug(_tag, 'master playlist answered ${master.statusCode}');
      return null;
    }
    return master.body;
  }

  /// The iPhone YouTube app, which is what the playlist path asks as.
  static const String _phoneUserAgent =
      'com.google.ios.youtube/20.11.6 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)';

  static const Map<String, Object?> _phoneContext = {
    'clientName': 'IOS',
    'clientVersion': '20.11.6',
    'deviceMake': 'Apple',
    'deviceModel': 'iPhone16,2',
    'osName': 'iPhone',
    'osVersion': '18.3.2.22D82',
    'hl': 'en',
    'timeZone': 'UTC',
    'utcOffsetMinutes': 0,
  };

  Future<List<yt.AudioOnlyStreamInfo>> _audioStreams(SourceRef ref) async {
    // baseId, not id: a chapter's id carries a `#start` suffix that only
    // XPlay understands.
    final manifest = await _manifest(ref.baseId);
    final audio = manifest.audioOnly;

    if (audio.isEmpty) {
      throw SourceFailure.noAudioStream(title: ref.baseId);
    }

    if (_streamInfoCache.length > _streamCacheLimit) _streamInfoCache.clear();
    for (final stream in audio) {
      _streamInfoCache['${ref.baseId}:${stream.tag}'] = stream;
    }
    return audio;
  }

  /// Resolves the stream manifest for [videoId].
  ///
  /// The headset client is asked on its own first, because it is the only one
  /// whose URLs serve a whole file and because keeping it alone means the
  /// manifest cannot end up holding another client's crippled URL for a tag
  /// the headset client also offered.
  ///
  /// A refusal is usually a burnt visitor id, so the later attempts mint fresh
  /// ones before widening the net: the phone and tablet clients still cover
  /// short videos, and between them they reach a few uploads the headset
  /// client will not play.
  ///
  /// Three attempts rather than two, and the middle one is deliberately the
  /// same request again with nothing changed but the id. That is not
  /// superstition — it is what the failure actually responds to. A visitor id
  /// that has collected "sign in to confirm you're not a bot" answered 0 of 5
  /// player calls, while ids minted seconds later from the same address
  /// answered 3 of 5. One fresh id is therefore a coin flip and two are most of
  /// the way to certain, at 300 ms each. The wider client list stays last,
  /// because those clients' URLs serve about a megabyte before returning 403
  /// and are a worse outcome than a retry.
  ///
  /// ## Why the clients are asked one at a time
  ///
  /// `getManifest` takes a list and does not stop at the first client that
  /// answers: it asks *every* one of them and merges the results. The list
  /// here is a ladder of fallbacks rather than a set to be pooled, so handing
  /// it over whole meant the ordinary, working case paid for the fallbacks
  /// too — two player calls and two `HEAD` requests where one of each was
  /// enough, before a single byte of audio had been asked for.
  ///
  /// Nothing is lost by stopping early. The headset client is the one whose
  /// URLs serve a whole file, the second pin is the same client with a
  /// different version string, and duplicate itags were being discarded by the
  /// merge anyway — so what the extra calls contributed to a successful
  /// resolve was, precisely, latency.
  ///
  /// ## Why a refused manifest is still returned
  ///
  /// The extractor used to decide, on our behalf, whether a manifest was worth
  /// having: it sent a `HEAD` to the first stream in it — a *video* stream —
  /// and threw on 403, retrying five times per client before moving on. That
  /// was harmless while a refused address still got its first megabyte, and
  /// it became the whole bug once YouTube started refusing every stream URL
  /// from byte zero (measured 2026-12-18: every format of every client, 403 on
  /// `bytes=0-65535`, and no HLS offered by the phone client either). Every
  /// resolve then failed after about a hundred seconds of retries, reported
  /// as "sign in to confirm you're not a bot" because that is what the last
  /// rung of the ladder — the TV client — happened to say.
  ///
  /// It also meant the playback-session route in [download], which is the
  /// only one that reaches the media from such an address, was never reached:
  /// it needs nothing from the manifest but the itags and their sizes, and it
  /// never got them.
  ///
  /// So the extractor's check is switched off (see [_NoMediaGateClient]) and
  /// made here instead, against the audio stream this app actually takes. A
  /// client whose URLs answer wins outright, as before. One whose URLs are
  /// refused is kept and the ladder carries on; if nothing better turns up,
  /// the refused manifest is returned and [resolveStreams] routes around the
  /// refusal exactly as it already does for the one-megabyte budget. Minting
  /// fresh visitor ids is skipped for that case: a refused *URL* is a verdict
  /// on the address, not on the id, and the player call already succeeded.
  Future<yt.StreamManifest> _manifest(String videoId) async {
    Object? lastError;
    StackTrace? lastStack;
    yt.StreamManifest? refused;

    for (var attempt = 0; attempt < 3; attempt++) {
      // Attempt 0 uses whatever is cached; every attempt after it insists on an
      // id minted after the refusal that sent us here.
      if (attempt > 0) await _refreshVisitorData();

      final clients = <yt.YoutubeApiClient>[
        if (_signedIn) _sessionClient(),
        await _headsetClient(),
        // The second pin, for the week the first one is retired. See
        // [_headsetFallbackVersion]: a stale version is refused as a bot
        // check, so without this the whole feature waits on a code change.
        await _headsetClient(version: _headsetFallbackVersion),
        if (attempt > 1) ...[
          yt.YoutubeApiClient.androidSdkless,
          yt.YoutubeApiClient.ios,
          yt.YoutubeApiClient.tv,
        ],
      ];

      for (final client in clients) {
        final yt.StreamManifest manifest;
        try {
          manifest = await _yt.videos.streamsClient.getManifest(
            videoId,
            ytClients: [client],
            requireWatchPage: false,
          );
        } catch (error, stackTrace) {
          log.debug(
            _tag,
            'player call for $videoId as ${_clientName(client)} '
            'failed: $error',
          );
          lastError = error;
          lastStack = stackTrace;
          continue;
        }

        if (!await _mediaRefused(manifest)) return manifest;
        log.debug(
          _tag,
          'stream URLs for $videoId from ${_clientName(client)} are refused',
        );
        refused ??= manifest;
      }

      // The player answered and the media did not: a fresh visitor id does
      // not change that, and two more rounds would only cost time.
      if (refused != null) break;
    }

    if (refused != null) {
      log.info(
        _tag,
        'every stream URL for $videoId is refused from this address; '
        'keeping the manifest for the playback-session route',
      );
      return refused;
    }

    Error.throwWithStackTrace(lastError!, lastStack!);
  }

  static String _clientName(yt.YoutubeApiClient client) {
    final context = client.payload['context'] as Map?;
    final info = context?['client'] as Map?;
    return '${info?['clientName']} ${info?['clientVersion']}';
  }

  /// Whether YouTube refuses the stream this app would take from [manifest].
  ///
  /// The check the extractor used to make for us — see [_manifest] — but
  /// asked of the best audio stream rather than of whatever happened to be
  /// listed first, which is a video stream XPlay never downloads. Only a 403
  /// counts: anything else, a timeout included, is a fact about the network
  /// and is left for the transfer to discover.
  Future<bool> _mediaRefused(yt.StreamManifest manifest) async {
    final audio = manifest.audioOnly.toList();
    if (audio.isEmpty) return false;
    audio.sort((a, b) => b.bitrate.compareTo(a.bitrate));
    final best = audio.firstWhere(
      (s) => s.audioCodec.toLowerCase().contains('opus'),
      orElse: () => audio.first,
    );
    try {
      final response = await _http
          .head(best.url, headers: {'User-Agent': _headsetUserAgent})
          .timeout(const Duration(seconds: 15));
      return response.statusCode == 403;
    } on Object catch (error) {
      log.debug(_tag, 'stream check failed: $error');
      return false;
    }
  }

  // ------------------------------------------------------------- api clients

  /// The Oculus app version the headset client claims to be.
  ///
  /// Pinned, and it goes stale — which is worth knowing because of how the
  /// staleness presents. YouTube retires a client version rather than
  /// deprecating it, and a retired one is not refused politely: the player
  /// endpoint answers `LOGIN_REQUIRED` with "sign in to confirm you're not a
  /// bot", for every video, from an address that has downloaded nothing. That
  /// is indistinguishable from a blocked network, and it sends whoever is
  /// looking into it straight past the one line that actually needs changing.
  ///
  /// Measured on 2026-08-20, from one address within the same minute:
  /// 1.62.27 and 1.63.29 were refused for every video tried, while 1.65.10 and
  /// 1.68.32 answered with a full stream list for the same videos. Nothing
  /// about the request differed but this string.
  ///
  /// So: if resolving starts failing everywhere at once while search and the
  /// website still work, check this before anything else. Bumping it is the
  /// usual fix, and [_headsetFallbackVersion] exists so that one stale pin
  /// costs a retry rather than the feature.
  static const String _headsetVersion = '1.65.10';

  /// A second version to try when [_headsetVersion] is refused.
  ///
  /// Two pins that were minted months apart are unlikely to be retired in the
  /// same week, so this turns "downloads stopped overnight" into "downloads
  /// are one round trip slower until someone updates the constant".
  static const String _headsetFallbackVersion = '1.68.32';

  /// Oculus build string. YouTube matches on it, so it travels with the
  /// player request and is not a decoration. Built from the version above so
  /// the two cannot drift apart — a header advertising one build while the
  /// context claims another is its own kind of refusal.
  static String _headsetUserAgentFor(String version) =>
      'com.google.android.apps.youtube.vr.oculus/$version '
      '(Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip';

  static final String _headsetUserAgent =
      _headsetUserAgentFor(_headsetVersion);

  static const String _playerEndpoint =
      'https://www.youtube.com/youtubei/v1/player?prettyPrint=false';

  /// The `context.client` block identifying us as the headset app.
  ///
  /// Shared by the extractor's client and by [_playerDetails], so metadata and
  /// streams are always asked for as the same client. Asking as two different
  /// clients is how the app ended up able to download a video it claimed did
  /// not exist.
  static Map<String, Object?> _headsetContext(
    String? visitorId, {
    String version = _headsetVersion,
  }) =>
      {
        'clientName': 'ANDROID_VR',
        'clientVersion': version,
        'deviceMake': 'Oculus',
        'deviceModel': 'Quest 3',
        'osName': 'Android',
        'osVersion': '12L',
        'androidSdkVersion': 32,
        'userAgent': _headsetUserAgentFor(version),
        'visitorData': ?visitorId,
        'hl': 'en',
        'timeZone': 'UTC',
        'utcOffsetMinutes': 0,
      };

  static Map<String, String> _headsetHeaders(
    String? visitorId, {
    String version = _headsetVersion,
  }) =>
      {
        'User-Agent': _headsetUserAgentFor(version),
        'X-Goog-Visitor-Id': ?visitorId,
      };

  /// The `context.client` block and headers this install may use right now.
  ///
  /// One place decides anonymous-or-signed-in, so a request cannot end up
  /// describing itself as one client while authenticating as another — which
  /// is not a hypothetical, it is the exact mistake `ANDROID_VR` plus cookies
  /// would be.
  Future<({Map<String, Object?> client, Map<String, String> headers})>
      _identity() async {
    final session = _session;
    if (session != null) {
      // No visitor id: that is how an anonymous caller is recognised across
      // requests, and a signed-in one is recognised by the session instead.
      return (client: _tvContext, headers: session.headers());
    }

    final visitorId = await _visitorData();
    return (
      client: _headsetContext(visitorId),
      headers: _headsetHeaders(visitorId),
    );
  }

  /// The TV client's `context.client`, borrowed from the extractor.
  ///
  /// Read off the library's own constant rather than copied out: YouTube
  /// retires client versions, and a literal here would be a second place to
  /// remember to update — which is a bug that shows up months later as
  /// "downloads stopped working" and nowhere near this file.
  static final Map<String, Object?> _tvContext =
      ((yt.YoutubeApiClient.tv.payload['context'] as Map)['client'] as Map)
          .cast<String, Object?>();

  /// The TV client, carrying the user's session.
  ///
  /// Built per call because the session's authorisation header is a hash over
  /// the current second and is refused once it ages out.
  yt.YoutubeApiClient _sessionClient() => yt.YoutubeApiClient(
        yt.YoutubeApiClient.tv.payload,
        yt.YoutubeApiClient.tv.apiUrl,
        headers: {
          ...yt.YoutubeApiClient.tv.headers,
          ...?_session?.headers(),
        },
      );

  /// Proves the configured session actually works, for the settings screen.
  ///
  /// Deliberately without the anonymous fallback [_manifest] has. That
  /// fallback is right in normal use and useless in a test: a broken session
  /// would quietly succeed on the headset client and the user would be told
  /// their cookies were fine. This asks as the signed-in client and reports
  /// whatever comes back.
  ///
  /// [videoId] is a video Google has hosted since 2009 and is not going to
  /// delete, so a failure here is about the session rather than the video.
  Future<void> verifySession({String videoId = 'jNQXAC9IVRw'}) async {
    if (_session == null) throw SourceFailure.noSession();
    await _guard('check this YouTube session', () async {
      final response = await _http
          .post(
            Uri.parse(_playerEndpoint),
            headers: {
              'Content-Type': 'application/json',
              ...?_session?.headers(),
            },
            body: jsonEncode({
              'context': {'client': _tvContext},
              'videoId': videoId,
              'contentCheckOk': true,
              'racyCheckOk': true,
            }),
          )
          .timeout(const Duration(seconds: 20));

      if (response.statusCode != 200) {
        throw HttpException(
          'player endpoint answered ${response.statusCode}',
          uri: Uri.parse(_playerEndpoint),
        );
      }

      final root = jsonDecode(response.body) as Map<String, Object?>;
      final status = root['playabilityStatus'] as Map<String, Object?>?;
      final state = status?['status'] as String?;
      if (state != null && state != 'OK') {
        throw _playabilityFailure(
          state,
          status?['reason'] as String? ?? '',
          videoId,
        );
      }
      if (root['videoDetails'] == null) {
        throw SourceFailure.extractorBroken(source: 'YouTube');
      }
    });
  }

  /// The InnerTube client whose stream URLs still serve whole files.
  Future<yt.YoutubeApiClient> _headsetClient({
    String version = _headsetVersion,
  }) async {
    final visitorId = await _visitorData();
    return yt.YoutubeApiClient(
      {
        'context': {'client': _headsetContext(visitorId, version: version)},
        'contentCheckOk': true,
        'racyCheckOk': true,
      },
      _playerEndpoint,
      headers: _headsetHeaders(visitorId, version: version),
    );
  }

  /// An anonymous session id, as YouTube's own service worker collects one.
  ///
  /// Without it the headset client answers `LOGIN_REQUIRED` — "sign in to
  /// confirm you're not a bot" — and no streams come back at all. Cached for
  /// the life of the process and dropped whenever a resolve fails, so a
  /// rejected id costs one extra round trip rather than every later download.
  String? _visitorId;
  Future<String?>? _visitorIdInFlight;

  /// When the lookup last failed outright.
  ///
  /// It normally answers in a tenth of a second, but when the network is
  /// having a bad minute it does not answer at all. Without this, every one of
  /// thirty chapter jobs sits out the timeout separately to learn the same
  /// thing, and an import that would have taken seconds takes several minutes.
  DateTime? _visitorFailedAt;

  static const Duration _visitorRetryAfter = Duration(seconds: 60);

  Future<String?> _visitorData() {
    final cached = _visitorId;
    if (cached != null) return Future.value(cached);

    final failedAt = _visitorFailedAt;
    if (failedAt != null &&
        DateTime.now().difference(failedAt) < _visitorRetryAfter) {
      return Future<String?>.value();
    }

    // Thirty chapter jobs resolving at once must mint one id between them.
    return _visitorIdInFlight ??= _fetchVisitorData()
        .whenComplete(() => _visitorIdInFlight = null);
  }

  /// Throws away the current visitor id and mints one to replace it.
  ///
  /// The response to a refusal, rather than something done on a timer: an id
  /// that is working is worth keeping, and the whole queue sharing one is fine
  /// — six concurrent transfers on a single id ran sixteen tracks without a
  /// refusal. It is only once an id has been told to sign in that it is worth
  /// nothing, and at that point it is worth nothing to every job holding it.
  ///
  /// Reuses the in-flight fetch when there is one, so six workers that all hit
  /// the same burnt id replace it once between them instead of six times. That
  /// matters more than it looks: six separate mints would be six ids where one
  /// is wanted, and hammering `sw.js_data` is its own signal.
  Future<String?> _refreshVisitorData() {
    final inFlight = _visitorIdInFlight;
    // Someone else noticed first and is already replacing it. Their answer is
    // by definition newer than the id this call wanted rid of.
    if (inFlight != null) return inFlight;

    _visitorId = null;
    // A refusal is not the network failing, so a recent lookup failure must not
    // suppress the one thing that fixes it.
    _visitorFailedAt = null;
    return _visitorIdInFlight ??= _fetchVisitorData()
        .whenComplete(() => _visitorIdInFlight = null);
  }

  Future<String?> _fetchVisitorData() async {
    try {
      final response = await _http
          .get(
            Uri.parse('https://www.youtube.com/sw.js_data'),
            headers: {
              'User-Agent': _headsetUserAgent,
              'Content-Type': 'application/json',
            },
          )
          .timeout(const Duration(seconds: 8));

      if (response.statusCode != 200) {
        _visitorFailedAt = DateTime.now();
        return null;
      }

      // The response is JSON behind an anti-hijacking prefix.
      var body = response.body;
      if (body.startsWith(")]}'")) body = body.substring(4);

      // An unlabelled nest of arrays, indexed exactly as youtube.com's own
      // service worker indexes it. A shape change shows up as a cast error
      // here, which the catch below turns into "carry on without one".
      final root = jsonDecode(body) as List<Object?>;
      final entry = (((root[0] as List<Object?>)[2] as List<Object?>)[0]
          as List<Object?>)[0] as List<Object?>;
      _visitorFailedAt = null;
      return _visitorId = entry[13] as String;
    } on Object catch (error) {
      _visitorFailedAt = DateTime.now();
      // Not fatal on its own: resolving still works for short videos, and the
      // failure that follows says something more useful than this would.
      log.debug(_tag, 'visitor id lookup failed: $error');
      return null;
    }
  }

  // --------------------------------------------------------------- transfer

  /// How much of a file one request may ask for.
  ///
  /// YouTube stops answering somewhere above ten megabytes — a larger window
  /// does not error, it simply never completes — so the transfer is a walk of
  /// windows rather than one long read. Eight leaves room under the ceiling
  /// while still costing only nine round trips for an hour of Opus.
  ///
  /// Ranging is also, incidentally, the thing that makes the transfer fast. A
  /// plain range-less GET of the same stream is served at about twice playback
  /// rate — 3.27 MB took 106 seconds — while the identical file walked in
  /// windows arrives at 2 to 4 MB/s. The windows are not a workaround for the
  /// ten-megabyte ceiling so much as the only full-speed way to read a stream.
  ///
  /// ## Do not fetch these windows in parallel
  ///
  /// It is the obvious next optimisation and it is a trap. Eight ranges opened
  /// at once against one stream URL do finish about twice as fast — and they
  /// burn the visitor id doing it, every single time it was tried. The transfer
  /// itself completes; it is the *next* resolve that comes back "sign in to
  /// confirm you're not a bot", so the cost lands on a different track and
  /// looks like an unrelated bug. Sequential windows never once produced it,
  /// and a sequential walk already saturates a normal connection.
  ///
  /// Concurrency belongs one level up, across tracks, where the queue already
  /// puts it: six tracks at once, each walking its own file in order, moved
  /// 62 MB in 14 seconds without a single refusal.
  /// ## Why it came down from eight megabytes
  ///
  /// Eight was chosen against a ten-megabyte ceiling that is no longer the
  /// binding one. Some streams now refuse an oversized range outright, before
  /// a byte moves, and refuse it at byte zero: measured on 2026-08-20, one
  /// format answered a 1 MB range with 206 and the identical request at 2 MB
  /// and 4 MB with 403. An eight-megabyte first window therefore turned a
  /// stream that would have transferred into one that failed immediately, and
  /// failed in the shape that reads as "this address is blocked".
  ///
  /// A megabyte is also what YouTube's own player asks for, costs nine round
  /// trips on a ten-minute Opus file rather than two, and is nowhere near the
  /// bottleneck: the playlist path moves a megabyte a second in segments of
  /// about a tenth that size.
  static const int _windowBytes = 1024 * 1024;

  /// How many times a refused window may be answered with a fresh URL.
  static const int _maxUrlRefreshes = 3;

  @override
  Stream<List<int>> download(SourceRef ref, StreamCandidate stream) async* {
    // A playlist rendition is read as segments rather than as byte ranges;
    // see [_hlsTagPrefix].
    if (stream.providerTag?.startsWith(_hlsTagPrefix) ?? false) {
      yield* _readPlaylist(ref, stream);
      return;
    }

    // A browser-supplied session is what reaches the media when the ordinary
    // connection is being held to a megabyte. It delivers the identical itag —
    // same codec, same container, same byte count — so nothing the library
    // records about the track changes; the only difference is that it is not
    // stopped at a megabyte.
    //
    // It is not the route when the ordinary connection is serving the whole
    // file, which is what [_servesWholeFile] settles. Both routes end in the
    // same bytes at comparable speed, and only one of them costs a browser
    // page load and a muted capture first — seconds, per track, taken one at
    // a time because there is a single page. It used to be taken whether or
    // not it was needed, and on a connection YouTube is not refusing that wait
    // *was* the wait before a download appeared to start.
    //
    // The session is also not the only route in the other direction. It comes
    // from the web player, which negotiates the adaptive formats; a video that
    // offers only a progressive one has nothing there to fetch. Those are also
    // the videos small enough for the ranged reader to finish, which is why
    // the fallback below is a working route rather than a second way to fail:
    // `resolve` only keeps a progressive candidate once it has measured that
    // the whole file still transfers.
    final itag = int.tryParse(stream.providerTag ?? '');
    if (itag != null) {
      // ...and it is not the route for a video whose session was itself held
      // to the megabyte. Minting a replacement costs a page load and a muted
      // capture and arrives with the same proof of origin the last one was
      // refused for, so the only thing a second attempt reliably produces is a
      // second identical stop. See [_sessionCapped].
      final sessions = _sessionCapped.contains(ref.baseId) ? null : _sabrSessions;
      final wholeFileDirect = await _servesWholeFile(ref.baseId, stream);
      final playback =
          wholeFileDirect ? null : await sessions?.obtain(ref.baseId);

      // A build that can mint but did not, this time. The engine is starting
      // cold, or the page did not settle inside the poll. What matters is that
      // the ranged reader below is not a substitute: `resolve` stopped pruning
      // to the streams it still serves precisely because a session was
      // available, so the candidate in hand is an adaptive one the budget will
      // cut off. Spending the attempt on it turns a slow start into a
      // permanent "verification required" on a video that downloads perfectly
      // a few seconds later. Reported as a timeout instead, which the queue
      // retries — by which time the engine is warm.
      //
      // Not when the direct route was measured whole, which is the one case
      // where no session was ever asked for and the reader below is exactly
      // the right thing to use.
      if (!wholeFileDirect &&
          playback == null &&
          (sessions?.canMint ?? false)) {
        throw NetworkFailure.timeout(
          what: 'The browser session',
          cause: 'no playback session for ${ref.baseId} yet; '
              'the engine was still starting',
        );
      }

      if (playback != null) {
        // Read with `await for` rather than `yield*`. The two look
        // interchangeable and are not: `yield*` hands an error from the inner
        // stream straight to whoever is listening, without passing it through
        // the try below, so the fallback never runs and the caller sees a
        // private sentinel instead of a download.
        var served = true;
        var emitted = 0;
        try {
          await for (final chunk in _readSabr(ref, stream, playback, itag)) {
            emitted += chunk.length;
            yield chunk;
          }
        } on _SabrFormatNotServed {
          // Thrown while reading the opening answer, before any chunk, so the
          // ranged reader below can start from nothing. Re-raised if that ever
          // stops being true rather than silently restarting a part-read file.
          if (emitted > 0) rethrow;
          served = false;
          log.debug(
            _tag,
            'the session for ${ref.baseId} does not serve itag $itag; '
            'reading it directly instead',
          );
        }
        if (served) return;
      }
    }

    final info = await _guard(
      'prepare this download',
      () async {
        final key = '${ref.baseId}:${stream.providerTag}';
        final cached = _streamInfoCache[key];
        if (cached != null) return cached;

        // The manifest was resolved a while ago and has aged out, or this is a
        // fresh process. Re-resolve and match by itag.
        final streams = await _audioStreams(ref);
        final match = _streamInfoCache[key] ??
            streams.firstWhere(
              (candidate) => candidate.tag.toString() == stream.providerTag,
              orElse: () => streams.first,
            );
        return match;
      },
    );

    yield* _read(ref, info);
  }

  /// Reads [info] in ranged windows, refreshing the URL when one is refused.
  ///
  /// The extractor has a reader of its own, and it is not used, for one
  /// reason: when a window comes back 4xx it recovers by asking for a fresh
  /// manifest through its own defaults — which means the watch page, which
  /// means the captcha. A transfer that hits a single expired URL would
  /// therefore die reporting a rate limit that was never real. Refreshing is
  /// this class's job because only this class knows how to ask.
  Stream<List<int>> _read(SourceRef ref, yt.AudioOnlyStreamInfo info) async* {
    final total = info.size.totalBytes;
    var url = info.url;
    var position = 0;
    var refreshes = 0;
    var emptyWindows = 0;

    while (position < total) {
      final end = math.min(position + _windowBytes, total) - 1;

      final http.StreamedResponse response;
      try {
        final request = http.Request('GET', url)
          ..headers['Range'] = 'bytes=$position-$end'
          ..headers['User-Agent'] = _headsetUserAgent;
        response = await _http
            .send(request)
            .timeout(const Duration(seconds: 60));
      } on TimeoutException catch (error, stackTrace) {
        throw NetworkFailure.timeout(
          what: 'YouTube',
          cause: error,
          stackTrace: stackTrace,
        );
      } on SocketException catch (error, stackTrace) {
        throw NetworkFailure.offline(cause: error, stackTrace: stackTrace);
      }

      // 403 and 410 are what an expired or revoked URL looks like; the fix for
      // both is a new one.
      if (response.statusCode == 403 || response.statusCode == 410) {
        await response.stream.drain<void>();

        // ...and they are also what the budget looks like, which no number of
        // fresh URLs fixes. Told apart before spending them: see
        // [_servesOnlyPreface].
        if (response.statusCode == 403 &&
            position == 0 &&
            refreshes == 0 &&
            await _servesOnlyPreface(url)) {
          // Whatever the resolve step measured about this video, the transfer
          // has just disagreed with it. See [_forgetWholeFile]: the retry must
          // be allowed to reach for a playback session.
          _forgetWholeFile(ref.baseId);
          throw SourceFailure.verificationRequired(
            title: ref.baseId,
            cause: 'the stream URL served only its first '
                '${_prefaceProbeBytes ~/ 1024} KB and refused byte range '
                '$position-$end',
          );
        }

        if (refreshes++ >= _maxUrlRefreshes) {
          // Stopping at the budget is not the extractor being broken, and
          // saying so sends the user to look for an app update that will not
          // help. A transfer that got exactly this far and no further is the
          // address being asked to prove itself — the same refusal the probe
          // at resolve time looks for, arriving later because this video had
          // no playlist to fall back to.
          if (position <= _capBytes) {
            _forgetWholeFile(ref.baseId);
            throw SourceFailure.verificationRequired(
              title: ref.baseId,
              cause: 'YouTube served $position bytes of $total and then '
                  'refused byte range $position-$end, across $refreshes fresh '
                  'URLs',
            );
          }
          throw SourceFailure.extractorBroken(
            source: 'YouTube',
            cause: 'refused byte range $position-$end after '
                '$refreshes fresh URLs (HTTP ${response.statusCode})',
          );
        }
        log.debug(_tag, 'window refused at $position, re-resolving');
        url = await _freshUrl(ref, info.tag);
        continue;
      }

      if (response.statusCode == 429) {
        await response.stream.drain<void>();
        throw const RateLimitFailure(service: 'YouTube');
      }

      if (response.statusCode >= 400) {
        await response.stream.drain<void>();
        throw NetworkFailure.server(
          service: 'YouTube',
          statusCode: response.statusCode,
        );
      }

      // 200 rather than 206 means the range was ignored and the body starts
      // at byte zero. Appending that to what is already written would leave a
      // file that is the right length nowhere and plays as noise partway
      // through, so the overlap is dropped as it arrives.
      var skip = response.statusCode == 200 ? position : 0;
      if (skip > 0) {
        log.debug(_tag, 'range ignored at $position, skipping the overlap');
      }

      final windowStart = position;
      await for (final chunk in response.stream) {
        if (skip > 0) {
          if (skip >= chunk.length) {
            skip -= chunk.length;
            continue;
          }
          final kept = chunk.sublist(skip);
          skip = 0;
          position += kept.length;
          yield kept;
          continue;
        }
        position += chunk.length;
        yield chunk;
      }

      // A window that ends early is a dropped connection, and the next pass
      // simply resumes from wherever it stopped. One that moves the position
      // nowhere would loop forever, so it is counted.
      if (position == windowStart) {
        if (++emptyWindows > _maxUrlRefreshes) {
          // The budget, arriving as silence rather than as a refusal.
          //
          // [_probeOverBudget] is built on the premise that a request
          // overrunning the ceiling "is refused outright, before a byte
          // moves", and that is one of two shapes it takes. The other is this
          // one: the range is answered 206, roughly a megabyte is delivered,
          // and the connection then stops — after which every fresh URL
          // returns an empty window, because the budget is spent per video and
          // a new URL does not refill it.
          //
          // Told apart from an ordinary stall by where it happened. A dropped
          // connection can stop anywhere; this stops within reach of the
          // ceiling, every time. Measured across 48 of these in one session,
          // the stop positions ran from 885,886 to 1,132,540 bytes against a
          // ceiling of 1,048,576 — a spread of about ±15%, so the band below
          // is generous rather than tight.
          if (position < total && position <= _capStallCeiling) {
            // What the 403 paths above already do, and the reason this branch
            // exists: without it the transfer reports a plain timeout, the
            // measurement saying this video serves whole files is left
            // standing, and the retry re-resolves, consults it, skips the
            // playback session and stops at the same megabyte. Three attempts,
            // three megabytes, one row marked failed with a message about
            // responding too slowly.
            _noteCapMeasured(ref.baseId);
            throw NetworkFailure.timeout(
              what: 'The download',
              cause: 'YouTube delivered $position bytes of $total and then '
                  'stopped; the per-video budget, arriving as a truncated '
                  'response rather than a 403',
            );
          }
          throw NetworkFailure.timeout(
            what: 'The download',
            cause: 'YouTube stopped sending data at $position of $total bytes '
                '(ranged reader)',
          );
        }
        url = await _freshUrl(ref, info.tag);
      } else {
        emptyWindows = 0;
      }
    }
  }

  /// How much of the file the cap probe asks for.
  ///
  /// Small on purpose. The question is only whether the URL serves its opening
  /// bytes, and the answer is the same at 64 KB as at a megabyte — while a
  /// megabyte is a megabyte spent on every track of a failing queue.
  static const int _prefaceProbeBytes = 64 * 1024;

  /// Whether [url] serves its opening bytes but refused the window just asked
  /// for — the signature of a stream URL that is capped rather than expired.
  ///
  /// The two arrive as the same HTTP 403 and want opposite responses. An
  /// expired URL is fixed by a fresh one and is worth three tries. A capped
  /// one is what YouTube hands out when it has decided this address has not
  /// proved itself: it serves roughly the first megabyte and refuses every
  /// byte past it, a fresh URL is capped identically, and a range-less GET is
  /// refused outright. Three re-resolves against that is three round trips to
  /// learn nothing, per track, across the whole queue — and it ends in
  /// "XPlay could not read data from YouTube", which points the user at an app
  /// update that will not help.
  ///
  /// A refused probe means the URL is simply dead, which is the ordinary case
  /// and is left to the refresh path.
  @visibleForTesting
  Future<bool> servesOnlyPreface(Uri url) => _servesOnlyPreface(url);

  Future<bool> _servesOnlyPreface(Uri url) async {
    try {
      final request = http.Request('GET', url)
        ..headers['Range'] = 'bytes=0-${_prefaceProbeBytes - 1}'
        ..headers['User-Agent'] = _headsetUserAgent;
      final response =
          await _http.send(request).timeout(const Duration(seconds: 20));
      await response.stream.drain<void>();
      return response.statusCode == 206;
    } on Object catch (error) {
      log.debug(_tag, 'cap probe failed: $error');
      return false;
    }
  }

  /// Resolves a new URL for one itag of one video.
  Future<Uri> _freshUrl(SourceRef ref, int tag) => _guard(
        'refresh this download link',
        () async {
          final streams = await _audioStreams(ref);
          final match = streams.firstWhere(
            (candidate) => candidate.tag == tag,
            orElse: () => streams.first,
          );
          return match.url;
        },
      );

  // --------------------------------------------------- reading through SABR

  /// How many answers a transfer may take before giving up.
  ///
  /// One answer carries a few hundred kilobytes, so how many a transfer needs
  /// is a property of the file rather than a number that suits every file. A
  /// flat six hundred covered a seventy-minute upload three times over and
  /// still stopped a four-hour one at 194 of its 257 MB, reporting a timeout
  /// for a walk that was working perfectly and merely unfinished.
  ///
  /// Budgeted per byte instead: one answer per 128 KB is roughly two and a
  /// half times the observed rate, and the fixed two hundred on top absorb the
  /// repeats a stalled walk costs. A session that genuinely stops sending is
  /// caught by [_maxSabrStalls] long before this, which is what keeps a
  /// generous ceiling from turning into a long hang.
  static int _sabrRequestBudget(int totalBytes) =>
      200 + (totalBytes / (128 * 1024)).ceil();

  /// How many answers in a row may add nothing before the walk is abandoned.
  static const int _maxSabrStalls = 8;

  /// Reads [stream] through the playback session, whole.
  ///
  /// The walk is driven by the timeline the segments carry rather than by
  /// scaling bytes against the runtime. That distinction is the difference
  /// between this working and stopping at nine percent: audio is not a
  /// constant number of bytes per second, so a byte-derived estimate drifts
  /// until every answer arrives ending exactly where the last one did.
  Stream<List<int>> _readSabr(
    SourceRef ref,
    StreamCandidate stream,
    SabrSession session,
    int itag,
  ) async* {
    final total = stream.sizeBytes;
    final assembler = SabrAssembler();

    // State the server hands out and expects back on every later request —
    // see [UmpPart.sabrContextUpdate]. Sending the captured context unchanged
    // was served a few segments and then nothing.
    final contexts = <int, Uint8List>{};
    // The pause the server last asked for, honoured before the next request.
    var backoffMs = 0;

    Future<SabrResponse> ask(SabrFormat format, int atMs) async {
      if (backoffMs > 0) {
        await Future<void>.delayed(
          Duration(milliseconds: math.min(backoffMs, 15000)),
        );
        backoffMs = 0;
      }
      final response = await _http
          .post(
            Uri.parse(session.playbackUrl),
            headers: const {'Content-Type': 'application/x-protobuf'},
            body: buildSabrRequest(
              session: session,
              format: format,
              atMs: atMs,
              contexts: contexts,
            ),
          )
          .timeout(const Duration(seconds: 60));
      final answer = readSabrResponse(response.bodyBytes, itag: itag);
      contexts.addAll(answer.contextUpdates);
      backoffMs = answer.backoffMs ?? 0;
      if (answer.chunks.isEmpty) {
        log.debug(
          _tag,
          'session answer for ${ref.baseId} at ${atMs}ms held no media: '
          'parts ${answer.partTypes}'
          '${answer.backoffMs == null ? '' : ', back off ${answer.backoffMs}ms'}'
          '${answer.reload ? ', reload asked' : ''}',
        );
      }
      return answer;
    }

    // The opening answer names the format properly and carries the
    // initialisation segment. That segment is sent once per session, so
    // dropping this answer and asking again yields every byte except the
    // first, which reassembles into nothing at all.
    final opening = await _guard(
      'start this download',
      () => ask(SabrFormat(itag: itag, lastModified: 0), 0),
    );

    final format = opening.format;

    // Told to fetch a new player response: this capture will not be served,
    // here or on a retry. Dropped so the retry captures afresh, and reported
    // as something the queue retries — falling through to the ranged reader
    // instead would end in the direct route's refusal, which is permanent and
    // says nothing about this.
    if (format == null && opening.reload) {
      _sabrSessions?.forget(ref.baseId);
      throw NetworkFailure.timeout(
        what: 'The browser session',
        cause: 'YouTube asked for a fresh session for ${ref.baseId}',
      );
    }

    // Nothing at all came back for this itag, and the server did not say why.
    // That is not a refusal: it is a session that plays a different set of
    // formats than the one being asked for. The web player negotiates the
    // adaptive streams — 251 and 140 — so a video whose only candidate is a
    // progressive format has nothing here to fetch, and no amount of re-minting
    // changes that. The session stays; the caller reads the stream the ordinary
    // way instead, which is the route that works for exactly these videos.
    if (format == null && opening.error == null) {
      throw const _SabrFormatNotServed();
    }

    if (format == null || opening.error != null) {
      _sabrSessions?.forget(ref.baseId);
      throw SourceFailure.verificationRequired(
        title: ref.baseId,
        cause: 'the browser session for this video is no longer accepted'
            '${opening.error == null ? '' : ' (${opening.error})'}',
      );
    }

    final durationMs = opening.durationMs ?? 0;
    var segmentMs = opening.segmentMs ?? 16000;
    var servedUntilMs = opening.servedUntilMs ?? 0;

    for (final chunk in opening.chunks) {
      for (final ready in assembler.add(chunk)) {
        yield ready;
      }
    }

    var requests = 0;
    var stalls = 0;

    // The opening answer is allowed to say attestation is still catching up;
    // it says so on a healthy session too. What is not allowed is for the walk
    // to end while it is still saying it — see [_sabrBudgetStop].
    var protection = opening.protection;

    final budget = _sabrRequestBudget(total);
    while (assembler.contiguous < total && requests < budget) {
      final seek = stalls == 0
          ? servedUntilMs
          : sabrSeekFor(
              have: assembler.contiguous,
              totalBytes: total,
              durationMs: durationMs,
              segmentMs: segmentMs,
              attempt: stalls,
            );

      final answer = await _guard('read this download', () => ask(format, seek));
      requests++;
      if (answer.segmentMs != null) segmentMs = answer.segmentMs!;
      if (answer.servedUntilMs != null &&
          answer.servedUntilMs! > servedUntilMs) {
        servedUntilMs = answer.servedUntilMs!;
      }
      protection = answer.protection ?? protection;

      // The server saying outright that this request's proof of origin is not
      // good enough. Nothing about asking again changes it — not a fresh seek,
      // not a fresh URL — so the eight stalls that used to follow are eight
      // round trips spent confirming what has just been stated.
      if (protection == SabrProtection.required) {
        throw _sabrBudgetStop(
          ref,
          itag,
          served: assembler.contiguous,
          total: total,
          why: 'the session was told its proof of origin is not accepted '
              '(stream protection: attestation required)',
        );
      }

      final before = assembler.contiguous;
      for (final chunk in answer.chunks) {
        for (final ready in assembler.add(chunk)) {
          yield ready;
        }
      }

      if (assembler.contiguous == before) {
        if (++stalls > _maxSabrStalls) {
          // A walk that stops within reach of the ceiling is the per-video
          // budget, not a stall, whatever the protection part did or did not
          // say — measured across a session of 188 of these, every one of
          // which stopped between 885,886 and 1,132,540 bytes and none of
          // which carried an error.
          //
          // Bounded below as well as above. The measured stops all sat within
          // ±15% of the ceiling, so a walk that gives up at two hundred
          // kilobytes is a stall like any other and must not cost the video
          // its session — half the budget is comfortably under everything
          // observed and comfortably over a short stall.
          if (assembler.contiguous >= _capBytes ~/ 2 &&
              assembler.contiguous <= _capStallCeiling) {
            throw _sabrBudgetStop(
              ref,
              itag,
              served: assembler.contiguous,
              total: total,
              why: 'the answers stopped carrying media within reach of the '
                  'per-video budget',
            );
          }

          // Named for the route it came from. This message and the ranged
          // reader's were byte-identical, and the two mean opposite things —
          // one is the playback session failing, the other is the direct
          // budget the session exists to get around — so a log full of them
          // could not say which half of the download path was broken.
          throw NetworkFailure.timeout(
            what: 'The download',
            cause: 'YouTube stopped sending data at ${assembler.contiguous} '
                'of $total bytes (playback session, itag $itag)',
          );
        }
      } else {
        stalls = 0;
      }
    }

    if (assembler.contiguous < total) {
      throw NetworkFailure.timeout(
        what: 'The download',
        cause: 'gave up after $requests requests with '
            '${assembler.contiguous} of $total bytes',
      );
    }
  }

  // ----------------------------------------------------- reading a playlist

  /// Reads an HLS audio rendition: fetch the media playlist, then walk its
  /// segments in order, stripping each one's ID3 tag as it goes.
  ///
  /// No byte ranges anywhere. A segment is a few hundred kilobytes and is
  /// fetched whole, which is the entire reason this path works from an address
  /// the ranged one is refused from — see `youtube_hls.dart`.
  ///
  /// Sequential, for the reason [_windowBytes] gives at length about the other
  /// path: parallel requests against one video's media have repeatedly cost
  /// the visitor id, and a sequential walk of segments already ran at better
  /// than a megabyte a second.
  Stream<List<int>> _readPlaylist(SourceRef ref, StreamCandidate stream) async* {
    final segments = await _guard(
      'read this audio playlist',
      () async {
        var playlist = await _fetchPlaylist(stream.url);
        // Playlist URLs expire. When this one has, the whole master is worth
        // re-resolving: the segment URLs inside it have expired with it, so
        // retrying the same playlist would only fail again more slowly.
        playlist ??= await _refreshedPlaylist(ref, stream);
        if (playlist == null) {
          throw SourceFailure.extractorBroken(
            source: 'YouTube',
            cause: 'the audio playlist for ${ref.baseId} could not be read',
          );
        }
        final found = parseSegments(playlist);
        if (found.isEmpty) {
          throw SourceFailure.noAudioStream(title: ref.baseId);
        }
        return found;
      },
    );

    var checkedShape = false;

    for (var index = 0; index < segments.length; index++) {
      final bytes = await _guard(
        'read this audio playlist',
        () => _fetchSegment(segments[index], index, segments.length),
      );

      final audio = stripId3(bytes);
      if (audio.isEmpty) continue;

      // Checked once, on the first segment that carries anything. The
      // concatenate-and-done approach is only correct because these segments
      // are a raw AAC elementary stream; if YouTube ever serves a transport
      // stream here instead, appending it to a `.aac` would produce a file
      // that looks downloaded and plays as noise. Better to say so.
      if (!checkedShape) {
        checkedShape = true;
        if (!looksLikeAdts(audio)) {
          throw SourceFailure.extractorBroken(
            source: 'YouTube',
            cause: looksLikeTransportStream(audio)
                ? 'the audio playlist served MPEG-TS segments, which this '
                    'build cannot turn into a file without demuxing them'
                : 'the audio playlist served segments that are not ADTS AAC',
          );
        }
      }

      yield audio;
    }
  }

  /// Fetches a media playlist, or null when it has expired.
  Future<String?> _fetchPlaylist(String url) async {
    try {
      final response = await _http
          .get(Uri.parse(url), headers: const {'User-Agent': _phoneUserAgent})
          .timeout(const Duration(seconds: 20));
      if (response.statusCode == 200) return response.body;
      log.debug(_tag, 'media playlist answered ${response.statusCode}');
      return null;
    } on Object catch (error) {
      log.debug(_tag, 'media playlist fetch failed: $error');
      return null;
    }
  }

  /// Resolves the master again and returns the playlist for the same itag.
  Future<String?> _refreshedPlaylist(
    SourceRef ref,
    StreamCandidate stream,
  ) async {
    final itag = stream.providerTag?.substring(_hlsTagPrefix.length);
    final master = await _hlsMaster(ref.baseId);
    if (master == null) return null;

    final renditions = parseAudioRenditions(master);
    if (renditions.isEmpty) return null;
    final match = renditions.firstWhere(
      (rendition) => rendition.itag == itag,
      orElse: () => renditions.first,
    );
    return _fetchPlaylist(match.playlistUrl);
  }

  /// One segment, with a couple of retries.
  ///
  /// Retried rather than failed on, because a download here is several dozen
  /// requests rather than a handful, and one dropped socket two thirds of the
  /// way through a song should not cost the whole transfer.
  Future<Uint8List> _fetchSegment(String url, int index, int total) async {
    Object? lastError;
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        final response = await _http
            .get(Uri.parse(url), headers: const {'User-Agent': _phoneUserAgent})
            .timeout(const Duration(seconds: 45));
        if (response.statusCode == 200 || response.statusCode == 206) {
          return response.bodyBytes;
        }
        if (response.statusCode == 429) {
          throw const RateLimitFailure(service: 'YouTube');
        }
        lastError = HttpException(
          'segment ${index + 1} of $total answered ${response.statusCode}',
          uri: Uri.parse(url),
        );
      } on RateLimitFailure {
        rethrow;
      } on Object catch (error) {
        lastError = error;
      }
    }
    throw NetworkFailure.timeout(
      what: 'The download',
      cause: lastError ?? 'segment ${index + 1} of $total could not be read',
    );
  }

  // -------------------------------------------------------------- playlists

  @override
  bool handles(String url) => _playlistId(url) != null || _videoId(url) != null;

  @override
  Future<SourceCollection> collection(String url) {
    final playlistId = _playlistId(url);
    if (playlistId == null) {
      throw ImportFailure.unrecognisedLink(input: url);
    }

    return _guard('read this YouTube playlist', () async {
      // The browse endpoint first, for the reason the header gives about
      // search: the extractor's playlist reader walks the ordinary web pages,
      // and those are the wall. It does not fail loudly when it hits it — it
      // yields no videos — and an empty list is indistinguishable from a
      // playlist that really is private, which is how every public playlist
      // came to be reported as "That YouTube playlist is private."
      final viaApi = await _innerTubePlaylist(playlistId, url);
      if (viaApi != null) {
        log.info(_tag,
            'playlist "${viaApi.title}": ${viaApi.tracks.length} videos');
        return viaApi;
      }

      log.debug(_tag, 'browse returned nothing, trying the extractor');
      final playlist = await _yt.playlists.get(playlistId);
      final tracks = <SourceTrack>[];
      await for (final video in _yt.playlists.getVideos(playlistId)) {
        tracks.add(_toSourceTrack(video));
      }

      if (tracks.isEmpty) {
        throw ImportFailure.privatePlaylist(service: 'YouTube');
      }

      log.info(_tag, 'playlist "${playlist.title}": ${tracks.length} videos');

      return SourceCollection(
        title: playlist.title,
        author: playlist.author,
        description: playlist.description,
        sourceUrl: url,
        tracks: tracks,
        origin: PlaylistOrigin.youtube,
      );
    });
  }

  static const String _browseEndpoint =
      'https://www.youtube.com/youtubei/v1/browse?prettyPrint=false';

  /// How many pages of a playlist to read.
  ///
  /// The headset client answers twenty videos a page, so this is a
  /// twenty-thousand-track ceiling — high enough that no real playlist reaches
  /// it, and low enough that a malformed continuation cannot spin forever.
  ///
  /// Worth stating because the first value chosen here was a hundred, on the
  /// assumption of hundred-video pages, and it quietly truncated every large
  /// playlist at exactly two thousand tracks.
  static const int _maxPlaylistPages = 1000;

  /// Reads a playlist through the browse endpoint, or null if it says nothing.
  ///
  /// Null rather than an exception on an empty answer: the caller still has the
  /// extractor to try, and a playlist that is genuinely private should be
  /// reported by whichever path last looked at it rather than by this one
  /// guessing.
  Future<SourceCollection?> _innerTubePlaylist(
    String playlistId,
    String url,
  ) async {
    final tracks = <SourceTrack>[];
    final seen = <String>{};
    String? title;
    String? author;
    String? continuation;

    for (var page = 0; page < _maxPlaylistPages; page++) {
      final identity = await _identity();
      final response = await _http
          .post(
            Uri.parse(_browseEndpoint),
            headers: {
              'Content-Type': 'application/json',
              ...identity.headers,
            },
            body: jsonEncode({
              'context': {'client': identity.client},
              // The first page is asked for by id; every page after it is asked
              // for by the token the last one ended with.
              if (continuation == null) 'browseId': 'VL$playlistId',
              'continuation': ?continuation,
            }),
          )
          .timeout(const Duration(seconds: 20));

      if (response.statusCode == 429) {
        throw const RateLimitFailure(service: 'YouTube');
      }
      if (response.statusCode != 200) {
        throw HttpException(
          'browse endpoint answered ${response.statusCode}',
          uri: Uri.parse(_browseEndpoint),
        );
      }

      final root = jsonDecode(response.body);
      title ??= _playlistTitle(root);

      final before = tracks.length;
      String? nextToken;
      _walk(root, (node) {
        final renderer = node['playlistVideoRenderer'];
        if (renderer is Map<String, Object?>) {
          final track = _fromPlaylistRenderer(renderer);
          if (track != null && seen.add(track.ref.id)) {
            tracks.add(track);
            author ??= track.uploaderName;
          }
        }

        // Two shapes, because the clients disagree: the phone and web clients
        // use `continuationCommand`, the headset client the older
        // `nextContinuationData`. Whichever turns up is the same token.
        final command = node['continuationCommand'];
        if (command is Map && command['token'] is String) {
          nextToken ??= command['token'] as String;
        }
        final legacy = node['nextContinuationData'];
        if (legacy is Map && legacy['continuation'] is String) {
          nextToken ??= legacy['continuation'] as String;
        }
      });

      // A page that added nothing has either run out or is repeating itself;
      // either way, following it again cannot help.
      if (tracks.length == before) break;
      if (nextToken == null) break;
      continuation = nextToken;
    }

    if (tracks.isEmpty) return null;

    return SourceCollection(
      title: title ?? 'YouTube playlist',
      author: author,
      sourceUrl: url,
      tracks: tracks,
      origin: PlaylistOrigin.youtube,
    );
  }

  /// The playlist's name, out of whichever header the client sent.
  static String? _playlistTitle(Object? root) {
    String? found;
    _walk(root, (node) {
      if (found != null) return;
      final header = node['playlistHeaderRenderer'] ?? node['playlistMetadataRenderer'];
      if (header is Map<String, Object?>) {
        final text = _text(header['title']);
        if (text.isNotEmpty) found = text;
      }
    });
    return found;
  }

  SourceTrack? _fromPlaylistRenderer(Map<String, Object?> renderer) {
    final videoId = renderer['videoId'];
    if (videoId is! String || videoId.length != 11) return null;

    final rawTitle = _text(renderer['title']);
    if (rawTitle.isEmpty) return null;

    final author = _text(renderer['shortBylineText']);
    final parsed = TitleParser.parse(rawTitle, uploader: author);

    return SourceTrack(
      ref: SourceRef(
        provider: key,
        id: videoId,
        url: 'https://www.youtube.com/watch?v=$videoId',
      ),
      title: parsed.title,
      artist: parsed.artist,
      featuring: parsed.featuring,
      duration: _lengthOf(renderer),
      artworkUrl: 'https://i.ytimg.com/vi/$videoId/hqdefault.jpg',
      variant: parsed.variant,
      uploaderName: author.isEmpty ? null : author,
    );
  }

  // ------------------------------------------------------------- conversion

  SourceTrack _toSourceTrack(yt.Video video) {
    final parsed = TitleParser.parse(video.title, uploader: video.author);
    return SourceTrack(
      ref: SourceRef(
        provider: key,
        id: video.id.value,
        url: 'https://www.youtube.com/watch?v=${video.id.value}',
      ),
      title: parsed.title,
      artist: parsed.artist,
      featuring: parsed.featuring,
      duration: video.duration ?? Duration.zero,
      artworkUrl: video.thumbnails.highResUrl,
      description: video.description,
      year: video.uploadDate?.year,
      variant: parsed.variant,
      uploaderName: video.author,
      viewCount: video.engagement.viewCount,
    );
  }

  // ------------------------------------------------------------- url parsing

  /// Extracts a playlist id from any of YouTube's URL shapes.
  static String? _playlistId(String url) {
    final match = RegExp(r'[?&]list=([A-Za-z0-9_-]+)').firstMatch(url);
    if (match != null) return match.group(1);
    // A bare id pasted on its own.
    if (RegExp(r'^(PL|UU|LL|OL|RD|FL)[A-Za-z0-9_-]{10,}$').hasMatch(url.trim())) {
      return url.trim();
    }
    return null;
  }

  /// Extracts a video id from watch, youtu.be, shorts and embed URLs.
  static String? videoIdOf(String url) => _videoId(url);

  static String? _videoId(String url) {
    final trimmed = url.trim();
    for (final pattern in [
      RegExp(r'[?&]v=([A-Za-z0-9_-]{11})'),
      RegExp(r'youtu\.be/([A-Za-z0-9_-]{11})'),
      RegExp(r'/shorts/([A-Za-z0-9_-]{11})'),
      RegExp(r'/embed/([A-Za-z0-9_-]{11})'),
      RegExp(r'/live/([A-Za-z0-9_-]{11})'),
    ]) {
      final match = pattern.firstMatch(trimmed);
      if (match != null) return match.group(1);
    }
    if (RegExp(r'^[A-Za-z0-9_-]{11}$').hasMatch(trimmed)) return trimmed;
    return null;
  }

  // ------------------------------------------------------- error translation

  /// Runs [body], converting extractor and network errors into failures that
  /// say something useful.
  Future<T> _guard<T>(String what, Future<T> Function() body) async {
    try {
      return await body();
    } on XPlayFailure {
      rethrow;
    } on yt.VideoRequiresPurchaseException catch (error) {
      throw SourceFailure.unavailable(title: _titleOf(error));
    } on yt.VideoUnavailableException catch (error) {
      throw SourceFailure.unavailable(title: _titleOf(error));
    } on yt.VideoUnplayableException catch (error) {
      // Covers bot checks, age gates and regional blocks; the message is the
      // only way to tell them apart.
      final message = error.toString().toLowerCase();
      if (message.contains('age')) {
        throw SourceFailure.ageRestricted(title: _titleOf(error));
      }
      if (message.contains('country') || message.contains('region')) {
        throw SourceFailure.regionBlocked(title: _titleOf(error));
      }
      // "Sign in to confirm you're not a bot" arrives here for a video that is
      // public and downloadable; calling that one "deleted or made private"
      // sends the user looking for a replacement that is not needed.
      if (message.contains('not a bot') ||
          message.contains('sign in') ||
          message.contains('login_required')) {
        throw SourceFailure.signInRequired(title: _titleOf(error));
      }
      throw SourceFailure.unavailable(title: _titleOf(error));
    } on yt.RequestLimitExceededException catch (error, stackTrace) {
      throw RateLimitFailure(
        service: 'YouTube',
        cause: error,
        stackTrace: stackTrace,
      );
    } on yt.TransientFailureException catch (error, stackTrace) {
      throw NetworkFailure.timeout(
        what: 'YouTube',
        cause: error,
        stackTrace: stackTrace,
      );
    } on yt.YoutubeExplodeException catch (error, stackTrace) {
      // Anything else from the extractor means YouTube changed something.
      log.error(_tag, 'extractor failed while trying to $what', error,
          stackTrace);
      throw SourceFailure.extractorBroken(
        source: 'YouTube',
        cause: error,
        stackTrace: stackTrace,
      );
    } on http.ClientException catch (error, stackTrace) {
      // Google answers a client it has decided is a bot with a redirect to its
      // abuse-exemption page, which redirects again, and the HTTP client gives
      // up with "Redirect limit exceeded". Nothing here is broken — the same
      // search works again minutes later — but reported as an unexpected error
      // it reads as an XPlay bug, and an unexpected failure is not retried, so
      // the job died on the spot instead of backing off.
      if (_looksRateLimited(error.message)) {
        throw RateLimitFailure(
          service: 'YouTube',
          cause: error,
          stackTrace: stackTrace,
        );
      }
      throw NetworkFailure.timeout(
        what: 'YouTube',
        cause: error,
        stackTrace: stackTrace,
      );
    } on SocketException catch (error, stackTrace) {
      throw NetworkFailure.offline(cause: error, stackTrace: stackTrace);
    } on HttpException catch (error, stackTrace) {
      throw NetworkFailure.timeout(
        what: 'YouTube',
        cause: error,
        stackTrace: stackTrace,
      );
    } catch (error, stackTrace) {
      throw UnexpectedFailure(
        context: what,
        cause: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// Whether an HTTP client error is Google's bot check rather than a fault.
  ///
  /// Visible for testing: the shapes below are the ones observed in the wild,
  /// and the mapping is worth pinning down without a live request.
  @visibleForTesting
  static bool looksRateLimited(String message) => _looksRateLimited(message);

  static bool _looksRateLimited(String message) {
    final lower = message.toLowerCase();
    return lower.contains('redirect limit exceeded') ||
        lower.contains('google_abuse') ||
        lower.contains('/sorry/') ||
        lower.contains('too many requests');
  }

  /// Digs the video id out of an extractor exception, for the message shown to
  /// the user.
  ///
  /// The id is quoted in the message — `Video 'abc12345678' is unavailable` —
  /// and that is what this looks for. An unanchored `[A-Za-z0-9_-]{11}` does
  /// not work: the first eleven-character run in that string is
  /// `VideoUnavai`, the head of the class name the exception prints before its
  /// message, so every one of these errors reached the user as
  /// `"VideoUnavai" is no longer available`. Requiring the quotes anchors the
  /// match to the one place the id actually appears.
  @visibleForTesting
  static String titleOf(Object error) => _titleOf(error);

  static String _titleOf(Object error) {
    final text = error.toString();
    final quoted = RegExp(r"'([A-Za-z0-9_-]{11})'").firstMatch(text);
    if (quoted != null) return quoted.group(1)!;
    // Falls back to a standalone eleven-character run, but only one bounded by
    // non-identifier characters, so a class name cannot supply it.
    final bare = RegExp(r'(?<![A-Za-z0-9_-])([A-Za-z0-9_-]{11})(?![A-Za-z0-9_-])')
        .firstMatch(text);
    return bare?.group(1) ?? 'this video';
  }

  @override
  void close() {
    _client?.close();
    _client = null;
    _extractorHttp?.close();
    _extractorHttp = null;
    // Only when it owns its socket. A test that injected a client owns that
    // client, and closing it here would take the fake down mid-suite.
    if (_injectedHttp == null) _oembedClient?.close();
    _oembedClient = null;
    _ownHttp?.close();
    _ownHttp = null;
    _visitorId = null;
    _wholeFile.clear();
    _budgetVerdict.clear();
    _capMeasured.clear();
    _sessionCapped.clear();
  }
}

/// One answer from [YoutubeSource.describeUploads], including the useful
/// answer "nothing".
///
/// A wrapper rather than a bare nullable, so that "YouTube says this video is
/// gone" survives being carried alongside "YouTube could not be reached" —
/// two outcomes that both look like null and mean opposite things.
class _Described {
  const _Described(this.track);

  final SourceTrack? track;
}

/// Raised when a browser-minted session answers without the format that was
/// asked for, and without saying why.
///
/// Not a [SourceFailure]: nothing has gone wrong and nothing needs reporting to
/// the user. It means only that this session plays other formats than this
/// stream, which [YoutubeSource.download] answers by reading the stream the
/// ordinary way. Thrown before the first byte is yielded, so falling back is
/// safe — no caller has seen anything yet.
class _SabrFormatNotServed implements Exception {
  const _SabrFormatNotServed();
}

/// The extractor's HTTP client, minus its veto over stream URLs.
///
/// `getManifest` sends a `HEAD` to the first stream of every answer and throws
/// the whole manifest away on 403 — after retrying it five times. From an
/// address YouTube refuses media to, that turned every resolve into a hundred
/// seconds of retries ending in someone else's error, and kept the one route
/// that still works from ever seeing an itag. See [YoutubeSource._manifest],
/// which makes the same check itself against the stream it will actually use.
///
/// Only `HEAD` to the media hosts is answered locally. The library also uses
/// `HEAD` to learn the length of a format the player response did not size;
/// such a format now comes back without one and is dropped, which for audio
/// does not arise — every adaptive audio format carries `contentLength`.
class _NoMediaGateClient extends yt.YoutubeHttpClient {
  _NoMediaGateClient(super.httpClient);

  @override
  Future<http.Response> head(Uri url, {Map<String, String>? headers}) {
    if (url.host.endsWith('.googlevideo.com')) {
      return Future.value(
        http.Response('', 200, request: http.Request('HEAD', url)),
      );
    }
    return super.head(url, headers: headers);
  }
}
