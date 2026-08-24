import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:xplay_core/xplay_core.dart';

import '../core/app_log.dart';
import '../core/ids.dart';
import '../data/repositories/library_repository.dart';
import '../data/settings/settings_controller.dart';
import '../downloads/download_manager.dart';
import '../sources/title_parser.dart';
import '../sources/youtube_sabr.dart';

/// A loopback HTTP endpoint the browser extension hands finished audio to.
///
/// ## Why this exists
///
/// YouTube's refusals are decided about an *address*, not about a request:
/// once a network is on the wrong side of that decision every route into the
/// media closes at once, and no client-side cleverness reopens them — see
/// `sources/proxy_client.dart`, which answers the same problem by moving the
/// address. The one place on the machine that is never on the wrong side of it
/// is the browser the user actually watches YouTube in: signed in, holding a
/// session YouTube itself issued, asking for the same bytes the player is
/// already playing. This lets that browser do the fetching and hand the result
/// over.
///
/// ## Why HTTP on loopback rather than native messaging
///
/// Chrome's native-messaging host has to be registered per browser, per channel
/// and per extension id — in the registry on Windows — and it delivers its
/// payload through the stdio of a process Chrome starts, so the running app
/// would need a second process to relay through anyway. A loopback socket needs
/// no installation step, is the same code on Windows and Android, costs no
/// dependency (`dart:io` has the server), and can serve a phone on the same LAN
/// later. What it costs is a port reachable by anything else on the machine,
/// which is what the token is for.
///
/// ## What guards it
///
/// Three things, none of them sufficient alone. The socket binds to loopback,
/// so nothing off the machine reaches it. Every request but `/hello` must carry
/// the token from settings in `X-XPlay-Token`, which the user pastes into the
/// extension once — and a custom header forces a CORS preflight, so a random
/// web page cannot even send a blind POST. The token is compared in full rather
/// than with an early exit.
///
/// The bridge never fetches anything itself. It accepts bytes and metadata, and
/// writes them through the same [LibraryRepository] and media store a normal
/// download commits through, so a track that arrives this way is
/// indistinguishable from one the queue fetched — right down to the file name
/// and the YouTube ref another device will re-download it from.
class BrowserBridge extends ChangeNotifier {
  BrowserBridge({
    required LibraryRepository library,
    required DownloadManager downloads,
    required SettingsController settings,
    SabrSessionStore? playbackSessions,
  })  : _library = library,
        _downloads = downloads,
        _settings = settings,
        _playbackSessions = playbackSessions;

  final LibraryRepository _library;
  final DownloadManager _downloads;
  final SettingsController _settings;

  /// Where playback sessions handed over by the browser are kept.
  ///
  /// This is the other half of what the extension is for, and the more
  /// valuable half. Fetching one track's bytes through the browser moves one
  /// track; handing over a playback session lets the *app* fetch that video
  /// itself, at full speed and without the megabyte ceiling — see
  /// [SabrSessionStore].
  final SabrSessionStore? _playbackSessions;

  static const String _tag = 'bridge';

  /// Protocol version the extension checks, so a mismatched pair says so
  /// instead of failing halfway through a transfer.
  static const int protocolVersion = 1;

  /// Page origins allowed to talk to the bridge.
  ///
  /// The extension's own service worker is not bound by these — its requests
  /// carry a `chrome-extension://` origin and go out under a host permission —
  /// but anything it does from the page is, and naming the three YouTube hosts
  /// is narrower than answering `*`.
  static const Set<String> allowedOrigins = {
    'https://www.youtube.com',
    'https://music.youtube.com',
    'https://m.youtube.com',
  };

  /// How long an offer waits for its bytes before its partial file is swept.
  ///
  /// Long enough for a slow line to finish a two-hour video, short enough that
  /// an abandoned tab does not leave gigabytes behind.
  static const Duration offerLifetime = Duration(hours: 2);

  /// Refused above this, so a bug on the other side cannot fill the disk.
  static const int maxUploadBytes = 3 * 1024 * 1024 * 1024;

  HttpServer? _server;
  final Map<String, _Offer> _offers = {};

  /// Counts tracks that arrived through the browser.
  ///
  /// Watched by the library views for the same reason
  /// [DownloadManager.completions] is: this writes a finished file straight
  /// into the database from below the widget layer, where nothing above would
  /// otherwise notice.
  int get arrivals => _arrivals;
  int _arrivals = 0;

  /// The last thing that happened, for the settings screen to show.
  String? get lastEvent => _lastEvent;
  String? _lastEvent;

  bool get isRunning => _server != null;

  int? get port => _server?.port;

  /// How many uploads have been offered and not yet filled.
  int get pendingOffers => _offers.length;

  /// Starts, restarts or stops the server to match current settings.
  ///
  /// Safe to call on every settings change: it does nothing when the wanted
  /// state is the one it is already in, so a save that touched an unrelated
  /// setting cannot drop a transfer in flight.
  Future<void> sync() async {
    if (!_settings.value.browserBridgeEnabled) {
      await stop();
      return;
    }
    if (_server != null && _server!.port == _settings.value.browserBridgePort) {
      return;
    }
    await stop();
    await start();
  }

  /// Binds the socket and begins answering.
  ///
  /// Never throws. A port already taken by something else is a reason to log
  /// and leave the bridge off, not a reason to fail the launch of a music
  /// player; [lastEvent] is what tells the user on the settings screen that it
  /// did not come up.
  Future<void> start() async {
    if (_server != null) return;
    final wanted = _settings.value.browserBridgePort;
    try {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, wanted);
      _server = server;
      server.listen(
        (request) => unawaited(_handle(request)),
        onError: (Object error) => log.warn(_tag, 'connection failed', error),
      );
      log.info(_tag, 'listening on 127.0.0.1:${server.port}');
      _note('Listening on 127.0.0.1:${server.port}.');
    } on SocketException catch (error) {
      log.warn(_tag, 'could not bind port $wanted', error);
      _note('Port $wanted is in use by something else. Pick another one.');
    }
  }

  Future<void> stop() async {
    final server = _server;
    _server = null;
    if (server == null) return;
    await server.close(force: true);
    log.info(_tag, 'stopped');
  }

  /// Drops every reservation and the partial file behind it.
  Future<void> clearOffers() async {
    final pending = _offers.values.toList();
    _offers.clear();
    for (final offer in pending) {
      await _discard(offer);
    }
  }

  @override
  void dispose() {
    unawaited(stop());
    super.dispose();
  }

  // --------------------------------------------------------------- routing

  Future<void> _handle(HttpRequest request) async {
    _cors(request);

    try {
      if (request.method == 'OPTIONS') {
        request.response.statusCode = HttpStatus.noContent;
        await request.response.close();
        return;
      }

      final path = request.uri.path;

      // Answered before the token check, so an extension that has never been
      // paired can still find the app and say which app it found.
      if (path == '/hello') {
        await _hello(request);
        return;
      }

      if (!_authorised(request)) {
        await _json(request, HttpStatus.unauthorized, {
          'error': 'unauthorized',
          'message': 'Wrong or missing token. Copy it again from '
              'XPlay -> Settings -> Browser extension.',
        });
        return;
      }

      _sweepExpired();

      if (request.method == 'GET' && path == '/library') {
        await _libraryState(request);
      } else if (request.method == 'GET' && path == '/wanted') {
        await _wanted(request);
      } else if (request.method == 'POST' && path == '/playback') {
        await _playback(request);
      } else if (request.method == 'POST' && path == '/offer') {
        await _offer(request);
      } else if (request.method == 'POST' && path.startsWith('/audio/')) {
        await _audio(request, path.substring('/audio/'.length));
      } else if (request.method == 'POST' && path.startsWith('/cancel/')) {
        await _cancel(request, path.substring('/cancel/'.length));
      } else {
        await _json(request, HttpStatus.notFound, {
          'error': 'no-such-endpoint',
          'message': 'XPlay does not answer ${request.method} $path.',
        });
      }
    } catch (error, stackTrace) {
      log.error(_tag, 'request failed', error, stackTrace);
      _note('A request from the browser failed: $error');
      try {
        await _json(request, HttpStatus.internalServerError, {
          'error': 'failed',
          'message': error is XPlayFailure ? error.message : '$error',
        });
      } catch (_) {
        // The socket is already gone; there is nobody left to tell.
      }
    }
  }

  void _cors(HttpRequest request) {
    final origin = request.headers.value('origin');
    if (origin != null &&
        (allowedOrigins.contains(origin) ||
            origin.startsWith('chrome-extension://') ||
            origin.startsWith('moz-extension://'))) {
      request.response.headers
        ..set('Access-Control-Allow-Origin', origin)
        ..set('Vary', 'Origin');
    }
    request.response.headers
      ..set('Access-Control-Allow-Methods', 'GET, POST, OPTIONS')
      ..set('Access-Control-Allow-Headers', 'content-type, x-xplay-token')
      ..set('Access-Control-Max-Age', '86400')
      // Nothing here is worth a browser or a proxy keeping a copy of.
      ..set('Cache-Control', 'no-store');
  }

  /// Whether [request] carries the pairing token.
  ///
  /// The comparison walks the whole string rather than stopping at the first
  /// difference. The timing of a loopback reply is a poor oracle either way,
  /// but a token check that leaks its progress is not worth writing twice.
  bool _authorised(HttpRequest request) {
    final expected = _settings.value.browserBridgeToken ?? '';
    if (expected.isEmpty) return false;
    final given = request.headers.value('x-xplay-token') ?? '';
    if (given.length != expected.length) return false;
    var difference = 0;
    for (var i = 0; i < expected.length; i++) {
      difference |= given.codeUnitAt(i) ^ expected.codeUnitAt(i);
    }
    return difference == 0;
  }

  // ------------------------------------------------------------- endpoints

  Future<void> _hello(HttpRequest request) => _json(request, HttpStatus.ok, {
        'app': 'xplay',
        'protocol': protocolVersion,
        'device': _settings.value.deviceName,
        'paired': _authorised(request),
        // Sent here rather than only with an offer, because the extension has
        // to choose which stream to fetch *before* it has anything to offer,
        // and a choice made against the wrong preference means the file is
        // already the wrong one by the time the app sees it.
        'quality': _settings.value.downloadQuality.id,
        'preferredKbps': _settings.value.downloadQuality.nominalKbps,
      });

  /// Whether a video is already in the library, so the button can say so.
  Future<void> _libraryState(HttpRequest request) async {
    final videoId = request.uri.queryParameters['videoId'] ?? '';
    if (videoId.isEmpty) {
      await _json(request, HttpStatus.badRequest, {
        'error': 'no-video-id',
        'message': 'Ask about a video by its id.',
      });
      return;
    }
    final track = _library.trackBySource(_refFor(videoId));
    await _json(request, HttpStatus.ok, {
      'present': track != null,
      'downloaded': track?.isDownloaded ?? false,
      'trackId': track?.id,
      'title': track?.title,
      'artist': track?.artist,
    });
  }

  /// The videos the app would like a playback session for.
  ///
  /// The queue does not ask the browser for anything directly; it simply asks
  /// its own store, and the misses collect here. The extension reads this list
  /// while a YouTube tab is open and answers with [_playback], which is what
  /// lets a queue of hundreds of tracks be served by one tab left open.
  Future<void> _wanted(HttpRequest request) async {
    final store = _playbackSessions;
    await _json(request, HttpStatus.ok, {
      'videoIds': store?.wanted ?? const <String>[],
      'held': store?.count ?? 0,
    });
  }

  /// Takes a playback session for one video.
  ///
  /// The three pieces travel together because they only work together: the
  /// playback URL and the ustreamer config are minted per video, the proof of
  /// origin belongs to the browser session, and pairing one video's URL with
  /// another session's proof is refused.
  Future<void> _playback(HttpRequest request) async {
    final store = _playbackSessions;
    if (store == null) {
      await _json(request, HttpStatus.serviceUnavailable, {
        'error': 'no-store',
        'message': 'This build cannot use playback sessions.',
      });
      return;
    }

    final body = await _readJson(request);
    final videoId = (body['videoId'] as String? ?? '').trim();
    final url = (body['playbackUrl'] as String? ?? '').trim();
    final config = (body['ustreamerConfig'] as String? ?? '').trim();
    final context = (body['streamerContext'] as String? ?? '').trim();

    if (videoId.isEmpty || url.isEmpty || config.isEmpty || context.isEmpty) {
      await _json(request, HttpStatus.badRequest, {
        'error': 'incomplete-session',
        'message': 'A playback session needs a video id, a playback URL, a '
            'ustreamer config and a streamer context.',
      });
      return;
    }

    final Uint8List configBytes;
    final Uint8List contextBytes;
    try {
      configBytes = base64Decode(config);
      contextBytes = base64Decode(context);
    } on FormatException {
      await _json(request, HttpStatus.badRequest, {
        'error': 'not-base64',
        'message': 'The config and context must be base64.',
      });
      return;
    }

    store.put(
      videoId,
      SabrSession(
        playbackUrl: url,
        ustreamerConfig: configBytes,
        streamerContext: contextBytes,
      ),
    );
    _note('The browser handed over a playback session for $videoId.');
    notifyListeners();
    await _json(request, HttpStatus.ok, {'stored': true, 'held': store.count});
  }

  /// Reserves a slot for a video and says whether its bytes are wanted.
  ///
  /// Deliberately does not create the library row. An offer that is never
  /// filled would leave a track with no file behind it, and the download queue
  /// would then pick that up and try to fetch it over exactly the connection
  /// this whole path exists to avoid.
  Future<void> _offer(HttpRequest request) async {
    final body = await _readJson(request);
    final videoId = (body['videoId'] as String? ?? '').trim();
    if (videoId.isEmpty) {
      await _json(request, HttpStatus.badRequest, {
        'error': 'no-video-id',
        'message': 'The extension sent no video id.',
      });
      return;
    }

    final force = body['force'] == true;
    final existing = _match(videoId, body);
    if (existing != null && existing.isDownloaded && !force) {
      await _json(request, HttpStatus.ok, {
        'needsAudio': false,
        'trackId': existing.id,
        'title': existing.title,
        'artist': existing.artist,
      });
      return;
    }

    final offer = _Offer(
      id: Ids.token(12),
      videoId: videoId,
      meta: body,
      trackId: existing?.id,
      openedAt: DateTime.now(),
    );
    _offers[offer.id] = offer;

    await _json(request, HttpStatus.ok, {
      'needsAudio': true,
      'uploadId': offer.id,
      'trackId': existing?.id,
      'replacing': existing?.isDownloaded ?? false,
      'quality': _settings.value.downloadQuality.id,
      'preferredKbps': _settings.value.downloadQuality.nominalKbps,
    });
  }

  /// Takes the bytes and commits them as a track.
  ///
  /// The body is streamed to the same kind of `.part` file a download writes,
  /// and moved into place only once the socket has closed cleanly — so a
  /// transfer cut off halfway can never be mistaken for a playable file, which
  /// is the same guarantee `commitPartial` gives the queue.
  Future<void> _audio(HttpRequest request, String uploadId) async {
    final offer = _offers.remove(uploadId);
    if (offer == null) {
      await _json(request, HttpStatus.notFound, {
        'error': 'unknown-upload',
        'message': 'That upload was never offered, or it expired. '
            'Press the button again.',
      });
      return;
    }

    // The offer described the stream the extension *meant* to fetch. If YouTube
    // would only serve a different one, the extension says so here rather than
    // letting the library record a container and a bitrate the file on disk
    // does not have.
    offer.meta.addAll(_correctionsIn(request.uri));

    if (request.contentLength > maxUploadBytes) {
      await _json(request, HttpStatus.badRequest, {
        'error': 'too-large',
        'message': 'That is larger than XPlay will accept in one piece.',
      });
      return;
    }

    final partialPath = _library.storage.partialPathFor('bridge-${offer.id}');
    offer.partialPath = partialPath;
    final file = File(partialPath);
    await file.parent.create(recursive: true);
    final sink = file.openWrite();

    var written = 0;
    try {
      await for (final chunk in request) {
        written += chunk.length;
        if (written > maxUploadBytes) {
          throw StorageFailure.io(operation: 'accept a browser upload');
        }
        sink.add(chunk);
      }
      await sink.flush();
    } finally {
      await sink.close();
    }

    if (written == 0) {
      await _discard(offer);
      await _json(request, HttpStatus.badRequest, {
        'error': 'empty',
        'message': 'The browser sent no audio.',
      });
      return;
    }

    final track = await _commit(offer, partialPath, written);
    _arrivals++;
    _note('${track.artist} - ${track.title} arrived from the browser.');
    notifyListeners();

    await _json(request, HttpStatus.ok, {
      'trackId': track.id,
      'title': track.title,
      'artist': track.artist,
      'sizeBytes': written,
    });
  }

  /// Stream details the upload corrects, if it names any.
  ///
  /// Only the fields that describe the bytes: nothing here can rename a track
  /// or point it at another video halfway through a transfer.
  static Map<String, Object?> _correctionsIn(Uri uri) {
    final corrections = <String, Object?>{};
    for (final key in ['container', 'codec']) {
      final value = uri.queryParameters[key];
      if (value != null && value.isNotEmpty) corrections[key] = value;
    }
    for (final key in ['bitrateKbps', 'sampleRate', 'channels']) {
      final value = int.tryParse(uri.queryParameters[key] ?? '');
      if (value != null && value > 0) corrections[key] = value;
    }
    return corrections;
  }

  Future<void> _cancel(HttpRequest request, String uploadId) async {
    final offer = _offers.remove(uploadId);
    if (offer != null) await _discard(offer);
    await _json(request, HttpStatus.ok, {'cancelled': offer != null});
  }

  // ---------------------------------------------------------------- commit

  /// Writes the arrived file into the library, reusing a row when there is one.
  Future<Track> _commit(_Offer offer, String partialPath, int sizeBytes) async {
    final meta = offer.meta;
    final ref = _refFor(offer.videoId);
    final duration = _durationFrom(meta);
    final names = _namesFrom(meta);

    var track = offer.trackId == null
        ? _match(offer.videoId, meta)
        : _library.track(offer.trackId!) ?? _match(offer.videoId, meta);

    // Decided before the row is re-read below, and applied after it, so that
    // re-reading cannot quietly hand the track back its old source.
    var wantedSource = track?.source;
    if (track == null) {
      track = _library.create(
        title: names.title,
        artist: names.artist,
        additionalArtists: names.featuring,
        album: meta['album'] as String?,
        duration: duration,
        source: ref,
        artworkUrl: meta['artworkUrl'] as String?,
        year: (meta['year'] as num?)?.toInt(),
        variant: names.variant,
      );
    } else {
      // A row that arrived by another route — a Spotify export, a sync pull,
      // the track list of a compilation — is the row this audio belongs to,
      // and the video is now somewhere it can be fetched from again. Claiming
      // the ref is what makes that true for the *next* device: without it the
      // other client re-runs the search this transfer just settled.
      _library.claimSource(track.id, ref);
      // A row still waiting for a source now has one, and it is this video.
      // Rows that already name a source keep it: the user chose it, or an
      // earlier download settled it, and this is another way to reach the same
      // song rather than a reason to overrule that.
      if (wantedSource == null || wantedSource.needsMatching) {
        wantedSource = ref;
      }
      // The player may be holding this very file open, if the user is
      // replacing a bad copy with a good one.
      await _downloads.onAudioReplacing?.call(track.id);
    }

    final container = (meta['container'] as String? ?? 'webm').toLowerCase();
    final relativePath =
        _library.storage.audioPathFor(track, _extensionFor(container));
    await _library.storage.commitPartial(partialPath, relativePath);

    // Anything the row gained while the bytes were in flight — a cover from an
    // enrichment lookup, a rename — stays. Same reason the queue re-reads
    // before it commits.
    track = _library.track(track.id) ?? track;

    final seconds = duration.inMilliseconds / 1000;
    final measured =
        seconds > 0 ? (sizeBytes * 8 / seconds / 1000).round() : 0;
    final bitrate = (meta['bitrateKbps'] as num?)?.round() ?? measured;

    final stored = track.copyWith(
      source: wantedSource ?? ref,
      // A row that arrived with no length — a Spotify export entry, a name off
      // a track list — takes the video's.
      duration: track.duration <= Duration.zero ? duration : track.duration,
      audio: LocalAudio(
        relativePath: relativePath,
        codec: AudioCodec.fromName(meta['codec'] as String? ?? container),
        bitrateKbps: bitrate,
        sizeBytes: sizeBytes,
        quality: _qualityFor(bitrate),
        sampleRate: (meta['sampleRate'] as num?)?.toInt() ?? 48000,
        channels: (meta['channels'] as num?)?.toInt() ?? 2,
        downloadedAt: DateTime.now().toUtc(),
      ),
    );
    _library.save(stored);

    // The queue may be holding a job for this track that is failing for the
    // very reason the browser was asked instead. It has its answer now.
    for (final job in _downloads.allJobs) {
      if (job.trackId == stored.id) _downloads.remove(job.id);
    }

    _downloads.onAudioReplaced?.call(stored.id);
    log.info(_tag, 'stored ${stored.artist} - ${stored.title} from the browser');

    // After the file is in place: cover art and lyrics come from catalogues
    // that have nothing to do with YouTube, so they are reachable even when the
    // connection that forced this path is not.
    unawaited(_downloads.enrich(stored));
    return stored;
  }

  /// The library row this video belongs to, if there already is one.
  ///
  /// By ref first, then by name — the same order an import uses, and for the
  /// same reason: a track that came from a Spotify export has no YouTube ref to
  /// match on and would be duplicated the moment its audio arrived.
  Track? _match(String videoId, Map<String, Object?> meta) {
    final byRef = _library.trackBySource(_refFor(videoId));
    if (byRef != null) return byRef;

    final names = _namesFrom(meta);
    if (names.title.isEmpty) return null;
    return _library.trackByName(
      title: names.title,
      artist: names.artist,
      variant: names.variant,
    );
  }

  static SourceRef _refFor(String videoId) => SourceRef(
        provider: 'youtube',
        id: videoId,
        url: 'https://www.youtube.com/watch?v=$videoId',
      );

  /// Names as the library should record them.
  ///
  /// The extension sends what the page knows: on `music.youtube.com` that is a
  /// clean artist and title, on `www.youtube.com` it is a video title and a
  /// channel name. [TitleParser] is the same thing a YouTube import runs, given
  /// the same two strings — so a song added by either route is filed under the
  /// same name, and every rule about "- Topic" channels, `feat.` fragments and
  /// "(Official Video)" noise is obeyed here without being written twice.
  ///
  /// An artist the extension states outright wins over the parsed one. That is
  /// the YouTube Music case, where the page names the artist itself and there
  /// is nothing left to infer.
  static _Names _namesFrom(Map<String, Object?> meta) {
    final rawTitle = (meta['title'] as String? ?? '').trim();
    final rawArtist = (meta['artist'] as String? ?? '').trim();
    final channel = (meta['channel'] as String? ?? '').trim();

    final parsed = TitleParser.parse(
      rawTitle.isEmpty ? 'Unknown title' : rawTitle,
      uploader: channel.isEmpty ? null : channel,
    );

    return _Names(
      title: parsed.title,
      artist: rawArtist.isEmpty ? parsed.artist : rawArtist,
      featuring: parsed.featuring,
      variant: parsed.variant,
    );
  }

  static Duration _durationFrom(Map<String, Object?> meta) {
    final ms = (meta['durationMs'] as num?)?.round() ?? 0;
    return ms > 0 ? Duration(milliseconds: ms) : Duration.zero;
  }

  /// Which quality tier a file of this bitrate represents.
  ///
  /// Recorded from the file rather than copied from the setting: the browser
  /// hands over whichever stream YouTube gave *it*, which need not be the tier
  /// the queue would have chosen, and a row claiming a quality its file does
  /// not have is how "download again at higher quality" silently does nothing.
  static AudioQuality _qualityFor(int kbps) {
    if (kbps >= 200) return AudioQuality.best;
    if (kbps >= 128) return AudioQuality.high;
    if (kbps >= 72) return AudioQuality.balanced;
    return AudioQuality.compact;
  }

  static String _extensionFor(String container) {
    if (container.contains('webm')) return 'webm';
    if (container.contains('mp4') || container.contains('m4a')) return 'm4a';
    if (container.contains('ogg') || container.contains('opus')) return 'opus';
    if (container.contains('mpeg') || container.contains('mp3')) return 'mp3';
    return 'webm';
  }

  // ------------------------------------------------------------- machinery

  void _sweepExpired() {
    final cutoff = DateTime.now().subtract(offerLifetime);
    final stale = [
      for (final offer in _offers.values)
        if (offer.openedAt.isBefore(cutoff)) offer,
    ];
    for (final offer in stale) {
      _offers.remove(offer.id);
      unawaited(_discard(offer));
    }
  }

  Future<void> _discard(_Offer offer) async {
    final path = offer.partialPath;
    if (path == null) return;
    try {
      final file = File(path);
      if (file.existsSync()) await file.delete();
    } on FileSystemException catch (error) {
      log.warn(_tag, 'could not remove ${p.basename(path)}', error);
    }
  }

  void _note(String message) {
    _lastEvent = message;
    notifyListeners();
  }

  Future<Map<String, Object?>> _readJson(HttpRequest request) async {
    final text = await utf8.decoder.bind(request).join();
    if (text.trim().isEmpty) return {};
    final decoded = jsonDecode(text);
    if (decoded is! Map<String, Object?>) {
      throw const ValidationFailure(
        field: 'The request',
        problem: 'is not a JSON object',
      );
    }
    return decoded;
  }

  Future<void> _json(
    HttpRequest request,
    int status,
    Map<String, Object?> body,
  ) async {
    final response = request.response
      ..statusCode = status
      ..headers.contentType = ContentType.json;
    response.write(jsonEncode(body));
    await response.close();
  }
}

/// A video the extension has announced and is about to send bytes for.
class _Offer {
  _Offer({
    required this.id,
    required this.videoId,
    required this.meta,
    required this.openedAt,
    this.trackId,
  });

  final String id;
  final String videoId;
  final Map<String, Object?> meta;
  final DateTime openedAt;

  /// The library row this will attach to, if one was found at offer time.
  final String? trackId;

  String? partialPath;
}

class _Names {
  const _Names({
    required this.title,
    required this.artist,
    required this.featuring,
    required this.variant,
  });

  final String title;
  final String artist;
  final List<String> featuring;
  final TrackVariant variant;
}
