import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:xplay_core/xplay_core.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart' as yt;

import '../core/app_log.dart';
import 'source_models.dart';
import 'title_parser.dart';
import 'track_source.dart';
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
///  * The player endpoint still hands stream URLs to the phone and tablet
///    clients, but those URLs now serve roughly the first megabyte and answer
///    403 to every byte range past it, unless the request carries a
///    proof-of-origin token this app has no way to mint. That is a nasty shape
///    of bug: a test that reads a short prefix passes, and every real download
///    of the same video dies a second later. The headset client
///    (`ANDROID_VR`) is the one whose URLs still serve a whole file, and it
///    only answers at all when the player request carries a visitor id — which
///    is why [_visitorId] exists.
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
class YoutubeSource implements AudioSource {
  YoutubeSource({http.Client? httpClient, YoutubeSessionStore? sessions})
      : _injectedHttp = httpClient,
        _sessions = sessions;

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

  http.Client? _ownHttp;

  /// Used for the visitor-id lookup and for reading stream bytes. Kept apart
  /// from the extractor's own client because these requests are ours.
  http.Client get _http => _injectedHttp ?? (_ownHttp ??= http.Client());

  yt.YoutubeExplode? _client;

  yt.YoutubeExplode get _yt => _client ??= yt.YoutubeExplode();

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
        return [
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
      });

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
  Future<yt.StreamManifest> _manifest(String videoId) async {
    Object? lastError;
    StackTrace? lastStack;

    for (var attempt = 0; attempt < 3; attempt++) {
      // Attempt 0 uses whatever is cached; every attempt after it insists on an
      // id minted after the refusal that sent us here.
      if (attempt > 0) await _refreshVisitorData();

      final clients = <yt.YoutubeApiClient>[
        if (_signedIn) _sessionClient(),
        await _headsetClient(),
        if (attempt > 1) ...[
          yt.YoutubeApiClient.androidSdkless,
          yt.YoutubeApiClient.ios,
          yt.YoutubeApiClient.tv,
        ],
      ];

      try {
        return await _yt.videos.streamsClient.getManifest(
          videoId,
          ytClients: clients,
          requireWatchPage: false,
        );
      } catch (error, stackTrace) {
        lastError = error;
        lastStack = stackTrace;
      }
    }

    Error.throwWithStackTrace(lastError!, lastStack!);
  }

  // ------------------------------------------------------------- api clients

  /// Oculus build string. YouTube matches on it, so it travels with the
  /// player request and is not a decoration.
  static const String _headsetUserAgent =
      'com.google.android.apps.youtube.vr.oculus/1.62.27 '
      '(Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip';

  static const String _playerEndpoint =
      'https://www.youtube.com/youtubei/v1/player?prettyPrint=false';

  /// The `context.client` block identifying us as the headset app.
  ///
  /// Shared by the extractor's client and by [_playerDetails], so metadata and
  /// streams are always asked for as the same client. Asking as two different
  /// clients is how the app ended up able to download a video it claimed did
  /// not exist.
  static Map<String, Object?> _headsetContext(String? visitorId) => {
        'clientName': 'ANDROID_VR',
        'clientVersion': '1.62.27',
        'deviceMake': 'Oculus',
        'deviceModel': 'Quest 3',
        'osName': 'Android',
        'osVersion': '12L',
        'androidSdkVersion': 32,
        'userAgent': _headsetUserAgent,
        'visitorData': ?visitorId,
        'hl': 'en',
        'timeZone': 'UTC',
        'utcOffsetMinutes': 0,
      };

  static Map<String, String> _headsetHeaders(String? visitorId) => {
        'User-Agent': _headsetUserAgent,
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
  Future<yt.YoutubeApiClient> _headsetClient() async {
    final visitorId = await _visitorData();
    return yt.YoutubeApiClient(
      {
        'context': {'client': _headsetContext(visitorId)},
        'contentCheckOk': true,
        'racyCheckOk': true,
      },
      _playerEndpoint,
      headers: _headsetHeaders(visitorId),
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
            headers: const {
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
  static const int _windowBytes = 8 * 1024 * 1024;

  /// How many times a refused window may be answered with a fresh URL.
  static const int _maxUrlRefreshes = 3;

  @override
  Stream<List<int>> download(SourceRef ref, StreamCandidate stream) async* {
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

        // ...and they are also what a capped URL looks like, which no number
        // of fresh URLs fixes. Told apart before spending them: see
        // [_servesOnlyPreface].
        if (response.statusCode == 403 &&
            position == 0 &&
            refreshes == 0 &&
            await _servesOnlyPreface(url)) {
          throw SourceFailure.verificationRequired(
            title: ref.baseId,
            cause: 'the stream URL served only its first '
                '${_prefaceProbeBytes ~/ 1024} KB and refused byte range '
                '$position-$end',
          );
        }

        if (refreshes++ >= _maxUrlRefreshes) {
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
          throw NetworkFailure.timeout(
            what: 'The download',
            cause: 'YouTube stopped sending data at $position of $total bytes',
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
    _ownHttp?.close();
    _ownHttp = null;
    _visitorId = null;
  }
}
