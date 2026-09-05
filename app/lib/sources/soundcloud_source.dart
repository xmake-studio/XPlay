import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:xplay_core/xplay_core.dart';

import '../core/app_log.dart';
import 'http_json.dart';
import 'source_models.dart';
import 'title_parser.dart';
import 'track_source.dart';

/// SoundCloud, via the API its own web player uses.
///
/// Here as the fallback for YouTube, which throttles hard: a large import is
/// thousands of searches in an afternoon and Google starts refusing long
/// before the queue is done. SoundCloud is far more tolerant of that pace, and
/// its catalogue covers exactly what YouTube handles worst — remixes, slowed
/// and sped-up edits, phonk, and everything else that lives on one upload
/// rather than on a label's channel.
///
/// Measured against a real imported library, about three quarters of tracks
/// can be fetched here. What cannot is mostly label-distributed releases,
/// which are encrypted and are also the ones YouTube reliably has.
///
/// ## The client id
///
/// The web player authenticates with a public `client_id` baked into its
/// JavaScript. There is no registration to do — SoundCloud closed public API
/// signups years ago — so the id is read out of the player, cached for the
/// session, and looked up again once if a request is refused.
///
/// It is read from the *mobile* site first. That is not an arbitrary
/// preference: `soundcloud.com` is filtered by SNI on some networks — the
/// connection opens and the TLS hello is then dropped — while
/// `m.soundcloud.com` and `api-v2.soundcloud.com` answer normally. The mobile
/// page also states the id outright, so it is one request rather than a page
/// plus a walk through the player's bundles.
///
/// ## Why the audio comes out of a playlist
///
/// SoundCloud has moved streaming to HLS. Tracks still *advertise* a
/// `progressive` transcoding, and asking for it now routinely answers `{}` —
/// which is why this reads the legacy MP3 HLS variant, whose segments are
/// plain MP3 frames and concatenate into an ordinary file. The AAC and
/// `cbc-`/`ctr-encrypted-hls` variants are encrypted and are left alone.
class SoundcloudSource implements TrackSource, UploadIndex {
  SoundcloudSource({http.Client? httpClient, JsonHttp? json})
      : _injectedHttp = httpClient,
        _json = json ?? JsonHttp(serviceName: 'SoundCloud', client: httpClient);

  static const String _tag = 'soundcloud';
  static const String _api = 'api-v2.soundcloud.com';

  /// Below this, an upload is a preview rather than the song.
  ///
  /// Labels routinely put a thirty-second clip on SoundCloud for a track they
  /// sell elsewhere. Those are indistinguishable from the real thing by name,
  /// and a track imported from a Spotify export has no length of its own for
  /// the matcher to check against — so without this a library ends up full of
  /// thirty-second files that look downloaded.
  static const Duration _shortestRealTrack = Duration(seconds: 45);

  final http.Client? _injectedHttp;
  http.Client? _ownHttp;
  final JsonHttp _json;

  http.Client get _http => _injectedHttp ?? (_ownHttp ??= http.Client());

  String? _clientId;

  @override
  String get key => 'soundcloud';

  @override
  String get displayName => 'SoundCloud';

  // --------------------------------------------------------------- searching

  @override
  Future<List<SourceTrack>> search(String query, {int limit = 20}) async {
    if (query.trim().isEmpty) return const [];

    final page = await _get('/search/tracks', {
      'q': query,
      'limit': '$limit',
    });

    final collection = page?['collection'];
    if (collection is! List) return const [];

    return [
      for (final entry in collection)
        if (entry is Map) ?_toSourceTrack(entry.cast<String, Object?>()),
    ];
  }

  @override
  Future<SourceTrack> details(SourceRef ref) async {
    final json = await _get('/tracks/${ref.baseId}');
    final track = json == null ? null : _toSourceTrack(json);
    if (track == null) throw SourceFailure.unavailable(title: ref.id);
    return track;
  }

  // -------------------------------------------------------------- streaming

  @override
  Future<List<StreamCandidate>> resolveStreams(SourceRef ref) async {
    final json = await _get('/tracks/${ref.baseId}');
    if (json == null) throw SourceFailure.unavailable(title: ref.id);

    final title = json['title'] as String? ?? ref.id;

    // A track can be public and still not streamable: `BLOCK` is a rights
    // holder's takedown, and a snippet is the thirty seconds a subscription
    // would unlock.
    if (json['policy'] == 'BLOCK' || json['snipped'] == true) {
      throw SourceFailure.regionBlocked(title: title);
    }

    final transcodings = (json['media'] as Map?)?['transcodings'];
    if (transcodings is! List || transcodings.isEmpty) {
      throw SourceFailure.noAudioStream(title: title);
    }

    // Signed alongside the client id, and required by the media endpoint.
    final authorization = json['track_authorization'] as String?;
    final durationMs = (json['duration'] as num?)?.toInt() ?? 0;

    final hls = <StreamCandidate>[];
    final progressive = <StreamCandidate>[];

    for (final entry in transcodings) {
      if (entry is! Map) continue;
      final format = entry['format'];
      final protocol = format is Map ? format['protocol'] as String? : null;
      final mime = format is Map ? format['mime_type'] as String? : null;
      final url = entry['url'] as String?;
      final preset = entry['preset'] as String? ?? '';
      if (url == null || protocol == null) continue;

      // `cbc-encrypted-hls` and `ctr-encrypted-hls` are DRM and are left
      // alone. They have to be excluded by protocol rather than by content
      // type, because SoundCloud labels the encrypted adaptive variant
      // `audio/mpegurl` — which contains "mpeg", and so passed for an MP3
      // stream. Those got picked ahead of the real one, resolved to nothing
      // and cost every track a wasted round trip before the fallback found
      // the transcoding that works.
      if (protocol.contains('encrypted')) continue;

      // Of what is left, only MP3: an AAC HLS stream is fragmented MP4, whose
      // segments do not concatenate into anything playable.
      final isMp3 = preset.startsWith('mp3') || mime == 'audio/mpeg';
      if (!isMp3) continue;

      final candidate = StreamCandidate(
        url: _withAuthorization(url, authorization),
        codec: AudioCodec.mp3,
        bitrateKbps: 128,
        // SoundCloud never reports a byte count. Derived from the length, and
        // marked derived, which is what keeps the import estimate honest and
        // what stops the downloader treating a short file as truncated.
        sizeBytes: durationMs <= 0 ? 0 : (durationMs / 1000 * 16000).round(),
        container: 'mp3',
        isSizeExact: false,
        providerTag: protocol,
      );

      if (protocol == 'hls') {
        hls.add(candidate);
      } else if (protocol == 'progressive') {
        progressive.add(candidate);
      }
    }

    // HLS first, deliberately. Both are offered for most tracks and both are
    // the same 128 kbps MP3, so the first one wins the tie — and asking for
    // the progressive transcoding now answers an empty object far more often
    // than it answers a URL.
    final candidates = [...hls, ...progressive];
    if (candidates.isEmpty) {
      throw SourceFailure.noAudioStream(title: title);
    }
    return candidates;
  }

  @override
  Stream<List<int>> download(SourceRef ref, StreamCandidate stream) async* {
    // The transcoding URL is a redirector, not the audio: it answers with a
    // one-off, short-lived link. Resolved at download time rather than when
    // the streams were listed, so a job that waited in the queue does not
    // start with a link that expired while it waited.
    var protocol = stream.providerTag;
    var media = await _mediaUrl(stream.url);

    // `{}` rather than a URL means this particular transcoding is advertised
    // but not served — which SoundCloud does often enough that giving up here
    // would throw away tracks whose other variant works perfectly. The
    // siblings are tried in turn before the track is called undownloadable.
    if (media == null) {
      for (final other in await resolveStreams(ref)) {
        if (other.url == stream.url) continue;
        media = await _mediaUrl(other.url);
        if (media != null) {
          protocol = other.providerTag;
          log.debug(_tag, 'fell back to the ${other.providerTag} transcoding');
          break;
        }
      }
    }

    if (media == null) {
      throw SourceFailure.noAudioStream(title: ref.url ?? ref.id);
    }

    if (protocol == 'hls') {
      yield* _segments(media);
      return;
    }
    yield* _progressive(Uri.parse(media));
  }

  /// Streams a whole-file transcoding.
  ///
  /// Not collected the way a segment is: this is the entire track in one
  /// response, and the only recovery available is the queue's own retry.
  Stream<List<int>> _progressive(Uri url) async* {
    final request = http.Request('GET', url)
      ..headers['User-Agent'] = JsonHttp.userAgent;

    final http.StreamedResponse response;
    try {
      response = await _http.send(request).timeout(const Duration(seconds: 30));
    } on TimeoutException catch (error, stackTrace) {
      throw NetworkFailure.timeout(
        what: 'SoundCloud',
        cause: error,
        stackTrace: stackTrace,
      );
    } on SocketException catch (error, stackTrace) {
      throw NetworkFailure.offline(cause: error, stackTrace: stackTrace);
    }

    if (response.statusCode == 429) {
      await response.stream.drain<void>();
      throw const RateLimitFailure(service: 'SoundCloud');
    }
    if (response.statusCode >= 400) {
      await response.stream.drain<void>();
      throw NetworkFailure.server(
        service: 'SoundCloud',
        statusCode: response.statusCode,
      );
    }

    // A timeout on `send` covers the handshake and the headers, and nothing
    // after them: a CDN that accepts the request and then stops sending would
    // hold a download slot open for as long as the app runs. This bounds the
    // gap between chunks, which is the thing that actually goes wrong.
    yield* response.stream.timeout(
      const Duration(seconds: 20),
      onTimeout: (sink) => sink.addError(
        NetworkFailure.timeout(what: 'the SoundCloud transfer'),
      ),
    );
  }

  /// How many segments are fetched at once.
  ///
  /// A segment is about ten seconds of audio — a hundred and sixty kilobytes —
  /// and a track is twenty to sixty of them. Fetched one after another, the
  /// transfer is almost entirely round-trip latency: measured against the CDN,
  /// twenty-six segments took two seconds in sequence and seven hundred
  /// milliseconds six at a time. Six is where the gain flattens out, and it is
  /// small enough that three concurrent downloads do not look like a scrape.
  static const int _segmentWindow = 6;

  /// How many segment requests this source may have open at once, over every
  /// download it is serving.
  ///
  /// The window above is per track, and nothing used to bound the product. With
  /// three transfers running that is eighteen simultaneous connections to
  /// `sndcdn.com`, plus whatever the cover-art fetches were doing to the same
  /// hosts — and past a point the connections simply stop being established.
  /// A real overnight run shows what that looks like from inside: segment after
  /// segment timing out at fifteen seconds, cover fetches failing with the
  /// Windows semaphore timeout, and finally DNS itself failing for
  /// `api-v2.soundcloud.com`. Fetched one track at a time, from the same
  /// machine and the same address, none of it happened at all.
  ///
  /// So the window stays — it is what makes one transfer quick — and the total
  /// is capped here instead. Six connections is what a single track already
  /// used, and it was never the number that caused trouble.
  static const int _maxOpenSegments = 6;

  /// Permits for [_maxOpenSegments]. Shared across every download this source
  /// is serving, which is the whole point of it.
  final _ConnectionGate _gate = _ConnectionGate(_maxOpenSegments);

  /// How many times one segment may be asked for again.
  ///
  /// The number that matters most in this file. The CDN intermittently accepts
  /// a request and then never answers it — rare per segment, but a forty
  /// segment track rolls that dice forty times, and the transfer used to throw
  /// away every byte it had and start the whole track over. That single
  /// behaviour was 744 of the 760 errors in an overnight run. Retried here, a
  /// stall costs one segment's worth of time instead of the track.
  static const int _segmentAttempts = 4;

  /// How long one segment may take before it is assumed lost.
  ///
  /// A healthy segment arrives in well under a second, so this is not a
  /// patience setting: it is how long a stall is allowed to hold up the
  /// transfer before the retry above replaces it.
  static const Duration _segmentTimeout = Duration(seconds: 15);

  /// Streams an HLS playlist's segments, in order, as one file.
  ///
  /// The segments of the legacy MP3 variant are raw MP3 frames, so laying them
  /// end to end produces an ordinary playable file with no remuxing.
  ///
  /// Fetched a window at a time but emitted strictly in order: MP3 frames
  /// concatenate only in the order the playlist lists them, so the window is
  /// about overlapping the waiting, not about the writing.
  Stream<List<int>> _segments(String playlistUrl) async* {
    final playlist = await _text(Uri.parse(playlistUrl));
    if (playlist == null) {
      throw NetworkFailure.timeout(what: 'the SoundCloud playlist');
    }

    final segments = [
      for (final raw in playlist.split('\n'))
        if (raw.trim().isNotEmpty && !raw.startsWith('#')) raw.trim(),
    ];
    if (segments.isEmpty) {
      throw SourceFailure.extractorBroken(
        source: 'SoundCloud',
        cause: 'the playlist listed no segments',
      );
    }

    // A playlist still being written out covers only part of its track and
    // says so by leaving off the end marker. Saving that gives a file that is
    // silently short — the worst outcome available — so it is refused and the
    // track is left for another source.
    if (!playlist.contains('#EXT-X-ENDLIST')) {
      throw SourceFailure.extractorBroken(
        source: 'SoundCloud',
        cause: 'the playlist is incomplete (${segments.length} segments, '
            'no end marker)',
      );
    }

    // Started together, awaited in order. A `Future.wait` would do the same
    // but would also lose which segment failed, and that is the one thing
    // worth reporting when a track cannot be fetched.
    //
    // The window rolls rather than refilling in batches. Fetching six, waiting
    // for all six and only then asking for the next six means every batch is
    // as slow as its slowest member and the connections sit idle while the
    // tail arrives — on a forty-segment track that is six separate stalls, and
    // one of them is the first, which is the wait the user actually watches.
    // Replacing each request as its bytes are handed on keeps the same six
    // connections busy from the first segment to the last, and asks for
    // exactly the same segments in exactly the same order.
    final inFlight = Queue<Future<List<int>>>();
    var next = 0;

    void fill() {
      while (inFlight.length < _segmentWindow && next < segments.length) {
        inFlight.add(_segment(Uri.parse(segments[next++])));
      }
    }

    fill();
    while (inFlight.isNotEmpty) {
      final head = inFlight.removeFirst();
      // Refilled before the head is awaited, not after: the point of the
      // window is that the next request is already travelling while this one
      // is being waited for.
      fill();
      try {
        yield await head;
      } on Object {
        // The rest of the window is already in flight and nobody is going to
        // read it. Left alone it completes into an unhandled error.
        for (final pending in inFlight) {
          unawaited(pending.catchError((Object _) => const <int>[]));
        }
        rethrow;
      }
    }
  }

  /// One segment, retried through the stalls the CDN hands out.
  ///
  /// The permit is taken before the timer starts, deliberately. Timing a
  /// segment from the moment it was *queued* would count the wait for a
  /// connection against the fifteen seconds meant for the transfer, and would
  /// report a perfectly healthy CDN as a stalled one under load.
  Future<List<int>> _segment(Uri url) async {
    XPlayFailure? last;

    for (var attempt = 1; attempt <= _segmentAttempts; attempt++) {
      try {
        return await _gate.run(() => _bytesOf(url).timeout(_segmentTimeout));
      } on TimeoutException {
        last = NetworkFailure.timeout(
          what: 'a SoundCloud segment',
          cause: 'no answer within ${_segmentTimeout.inSeconds}s '
              '(attempt $attempt)',
        );
      } on RateLimitFailure {
        // Being refused is not a stall, and asking again immediately is how a
        // short refusal becomes a long one.
        rethrow;
      } on XPlayFailure catch (failure) {
        if (!failure.isRetryable) rethrow;
        last = failure;
      }

      if (attempt < _segmentAttempts) {
        log.debug(_tag, 'segment stalled, retrying (attempt $attempt)');
        await Future<void>.delayed(Duration(milliseconds: 300 * attempt));
      }
    }

    throw last ?? NetworkFailure.timeout(what: 'a SoundCloud segment');
  }

  /// Reads one URL's body whole, mapping the failures the queue knows about.
  ///
  /// Collected rather than streamed on purpose: a segment is small, the caller
  /// needs it in one piece to keep the ordering, and having a single future
  /// per segment is what makes both the timeout above and the retry possible.
  Future<List<int>> _bytesOf(Uri url) async {
    final request = http.Request('GET', url)
      ..headers['User-Agent'] = JsonHttp.userAgent;

    final http.StreamedResponse response;
    try {
      response = await _http.send(request);
    } on TimeoutException catch (error, stackTrace) {
      throw NetworkFailure.timeout(
        what: 'SoundCloud',
        cause: error,
        stackTrace: stackTrace,
      );
    } on SocketException catch (error, stackTrace) {
      throw NetworkFailure.offline(cause: error, stackTrace: stackTrace);
    } on http.ClientException catch (error, stackTrace) {
      throw NetworkFailure.timeout(
        what: 'SoundCloud',
        cause: error,
        stackTrace: stackTrace,
      );
    }

    if (response.statusCode == 429) {
      await response.stream.drain<void>();
      throw const RateLimitFailure(service: 'SoundCloud');
    }
    if (response.statusCode >= 400) {
      await response.stream.drain<void>();
      throw NetworkFailure.server(
        service: 'SoundCloud',
        statusCode: response.statusCode,
      );
    }

    try {
      return await response.stream.toBytes();
    } on Object catch (error, stackTrace) {
      throw NetworkFailure.timeout(
        what: 'the SoundCloud transfer',
        cause: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// Turns a transcoding URL into the link that serves the audio.
  ///
  /// Null when the service answers `{}`, which is how it declines a
  /// transcoding it lists but will not serve — a normal outcome, not a fault.
  Future<String?> _mediaUrl(String transcodingUrl) async {
    final clientId = await _requireClientId();
    final parsed = Uri.parse(transcodingUrl);
    final json = await _json.getObject(
      parsed.replace(
        queryParameters: {...parsed.queryParameters, 'client_id': clientId},
      ),
    );
    return json?['url'] as String?;
  }

  static String _withAuthorization(String url, String? authorization) {
    if (authorization == null || authorization.isEmpty) return url;
    final parsed = Uri.parse(url);
    return parsed.replace(
      queryParameters: {
        ...parsed.queryParameters,
        'track_authorization': authorization,
      },
    ).toString();
  }

  // ------------------------------------------------------------- describing

  /// How many ids go into one `/tracks` call.
  ///
  /// The endpoint's own documented ceiling. Two hundred and thirty tracks —
  /// the SoundCloud half of one real library — is five requests at this size
  /// instead of two hundred and thirty, which is the difference between an
  /// audit that is worth offering and one that is not.
  static const int _describeBatch = 50;

  @override
  Future<Map<SourceRef, SourceTrack?>> describeUploads(
    List<SourceRef> refs,
  ) async {
    final answers = <SourceRef, SourceTrack?>{};

    for (var i = 0; i < refs.length; i += _describeBatch) {
      final slice = refs.skip(i).take(_describeBatch).toList();
      final List<Object?> found;
      try {
        found = await _getList('/tracks', {
          'ids': slice.map((ref) => ref.baseId).join(','),
        });
      } on XPlayFailure catch (failure) {
        // The whole batch went unasked. Left out of the map rather than
        // recorded as absent uploads: fifty tracks are not all deleted at
        // once, and saying so would be fifty wrong verdicts from one timeout.
        log.info(_tag, 'could not describe a batch (${failure.code})');
        continue;
      }

      // What came back, by id. SoundCloud answers with the tracks it knows
      // about and simply omits the rest, in an order it does not promise, so
      // the ids have to be read out of the payload rather than zipped against
      // the request.
      final byId = <String, SourceTrack>{};
      for (final entry in found) {
        if (entry is! Map) continue;
        final track = _toSourceTrack(entry.cast<String, Object?>(), keepShort: true);
        if (track != null) byId[track.ref.baseId] = track;
      }

      // An id the batch did not answer for has been deleted or made private.
      // That is a real finding, and it is safe to draw here precisely because
      // the request itself succeeded.
      for (final ref in slice) {
        answers[ref] = byId[ref.baseId];
      }
    }

    return answers;
  }

  // ------------------------------------------------------------------ parsing

  /// [keepShort] switches off the preview filter.
  ///
  /// Searching must not offer a thirty-second clip as a song, which is what
  /// the filter is for. Describing an upload the library *already downloaded*
  /// is the opposite job: if a preview did get in — from an import made before
  /// that rule existed — then dropping it here would leave the audit unable to
  /// say what the file is, which is the one thing it was asked.
  SourceTrack? _toSourceTrack(
    Map<String, Object?> json, {
    bool keepShort = false,
  }) {
    final id = (json['id'] as num?)?.toInt();
    final rawTitle = (json['title'] as String?)?.trim();
    if (id == null || rawTitle == null || rawTitle.isEmpty) return null;

    final duration = Duration(
      milliseconds: (json['duration'] as num?)?.toInt() ?? 0,
    );
    if (!keepShort && duration < _shortestRealTrack) return null;

    final uploader = (json['user'] as Map?)?['username'] as String?;

    // SoundCloud titles carry the artist far more often than YouTube's do —
    // "Artist - Song (Slowed)" is the house style — and the uploader is a
    // reposting account as often as it is the musician. Parsed with the same
    // reader used for video titles, and the uploader stands in only when the
    // title had no artist in it.
    final parsed = TitleParser.parse(rawTitle);
    final published = (json['publisher_metadata'] as Map?)?['artist'] as String?;
    final artist = parsed.artist != 'Unknown artist'
        ? parsed.artist
        : (published ?? uploader ?? 'Unknown artist');

    return SourceTrack(
      ref: SourceRef(
        provider: key,
        id: '$id',
        url: json['permalink_url'] as String?,
      ),
      title: parsed.title,
      artist: artist,
      featuring: parsed.featuring,
      duration: duration,
      // `t500x500` is the same image at a usable size; the default is 100px.
      artworkUrl: (json['artwork_url'] as String?)
          ?.replaceFirst('-large.', '-t500x500.'),
      description: json['description'] as String?,
      year: _yearOf(json['display_date'] ?? json['created_at']),
      variant: parsed.variant,
      uploaderName: uploader,
      viewCount: (json['playback_count'] as num?)?.toInt(),
    );
  }

  static int? _yearOf(Object? raw) {
    if (raw is! String || raw.length < 4) return null;
    return int.tryParse(raw.substring(0, 4));
  }

  // --------------------------------------------------------------- client id

  /// Runs a GET against the v2 API, refreshing the client id once if it is
  /// rejected.
  Future<Map<String, Object?>?> _get(
    String path, [
    Map<String, String> query = const {},
  ]) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      final clientId = await _requireClientId();
      try {
        return await _json.getObject(
          Uri.https(_api, path, {...query, 'client_id': clientId}),
        );
      } on XPlayFailure catch (failure) {
        // 401 means the id we found has been rotated out. One fresh look, then
        // the failure stands.
        final rejected = failure.code == 'network.server.401' ||
            failure.code == 'network.server.403';
        if (!rejected || attempt == 1) rethrow;
        log.info(_tag, 'client id rejected, looking up a fresh one');
        _clientId = null;
      }
    }
    return null;
  }

  /// The same, for an endpoint that answers with an array rather than an
  /// object. `/tracks?ids=` is the only one the app asks.
  Future<List<Object?>> _getList(
    String path, [
    Map<String, String> query = const {},
  ]) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      final clientId = await _requireClientId();
      try {
        return await _json.getArray(
          Uri.https(_api, path, {...query, 'client_id': clientId}),
        );
      } on XPlayFailure catch (failure) {
        final rejected = failure.code == 'network.server.401' ||
            failure.code == 'network.server.403';
        if (!rejected || attempt == 1) rethrow;
        log.info(_tag, 'client id rejected, looking up a fresh one');
        _clientId = null;
      }
    }
    return const [];
  }

  Future<String> _requireClientId() async {
    final cached = _clientId;
    if (cached != null) return cached;
    final found = await _discoverClientId();
    if (found == null) {
      throw SourceFailure.extractorBroken(
        source: 'SoundCloud',
        cause: 'no client id could be read from the web player',
      );
    }
    _clientId = found;
    log.info(_tag, 'client id acquired');
    return found;
  }

  /// Finds the public client id, mobile site first.
  Future<String?> _discoverClientId() async =>
      await _clientIdFromMobileSite() ?? await _clientIdFromPlayerBundles();

  /// The mobile site states it outright, in one request.
  Future<String?> _clientIdFromMobileSite() async {
    final page = await _text(Uri.https('m.soundcloud.com', '/'));
    if (page == null) return null;
    final match =
        RegExp(r'clientId"\s*:\s*"([A-Za-z0-9]{32})"').firstMatch(page);
    return match?.group(1);
  }

  /// The desktop player keeps it in one of its JavaScript bundles.
  ///
  /// Second choice because it is two requests at best and because the host it
  /// lives on is the one that gets filtered.
  Future<String?> _clientIdFromPlayerBundles() async {
    final page = await _text(Uri.https('soundcloud.com', '/'));
    if (page == null) return null;

    final scripts = RegExp(r'src="(https://a-v2\.sndcdn\.com/assets/[^"]+\.js)"')
        .allMatches(page)
        .map((match) => match.group(1)!)
        .toList();

    // The id lives in one of the last bundles, so they are tried from the end.
    for (final url in scripts.reversed) {
      final script = await _text(Uri.parse(url));
      if (script == null) continue;
      final match =
          RegExp(r'client_id\s*[:=]\s*"([A-Za-z0-9]{32})"').firstMatch(script);
      if (match != null) return match.group(1);
    }
    return null;
  }

  Future<String?> _text(Uri url) async {
    try {
      final response = await _http.get(
        url,
        headers: const {'User-Agent': JsonHttp.userAgent},
      ).timeout(const Duration(seconds: 20));
      if (response.statusCode != 200) return null;
      return utf8.decode(response.bodyBytes, allowMalformed: true);
    } on Object catch (error) {
      log.debug(_tag, 'could not read $url: $error');
      return null;
    }
  }

  @override
  void close() {
    _json.close();
    _ownHttp?.close();
    _ownHttp = null;
  }
}

/// Lets at most [limit] operations run at once, queueing the rest.
///
/// A counting semaphore, and no more than that: waiters are released in the
/// order they arrived, and a permit is always given back, including when the
/// operation throws. See [SoundcloudSource._maxOpenSegments] for what it is
/// bounding and why.
class _ConnectionGate {
  _ConnectionGate(this.limit);

  final int limit;

  int _open = 0;
  final Queue<Completer<void>> _waiting = Queue<Completer<void>>();

  Future<T> run<T>(Future<T> Function() operation) async {
    if (_open >= limit) {
      final turn = Completer<void>();
      _waiting.add(turn);
      await turn.future;
    }
    _open++;
    try {
      return await operation();
    } finally {
      _open--;
      if (_waiting.isNotEmpty) _waiting.removeFirst().complete();
    }
  }
}
