import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../core/app_log.dart';
import 'youtube_sabr.dart';

/// Mints the playback sessions the download path needs, using a browser engine
/// the app carries itself.
///
/// ## Why an embedded browser rather than more HTTP
///
/// From an address YouTube has decided about, every plain HTTP route into the
/// media is capped at 1,048,576 bytes per video — measured, and not shifted by
/// smaller ranges, fresh URLs, fresh visitor ids, waiting for it to refill, or
/// by any client the app can impersonate. yt-dlp cannot fetch those videos from
/// here either.
///
/// The one request that is not capped is the one YouTube's own player makes,
/// because its body carries a proof of origin minted by attestation code that
/// only a real browser runs. Feeding that code a proof it did not mint does not
/// work: a token minted out of process was refused, and the player endpoint
/// refuses the app's web-client requests outright no matter what they carry.
///
/// So the app carries a browser engine and lets YouTube attest it. This is the
/// same answer other offline players arrived at for the same reason. Nothing is
/// shown to the user and nothing is downloaded through it: the engine loads one
/// page, plays a few muted seconds so the player mints a session, and hands the
/// session over. Every byte of every track is then fetched by the app itself,
/// through [SabrSession] — a seventy-minute upload in about forty seconds.
///
/// ## What it costs
///
/// One page load and a few seconds of muted playback, once per run. After that
/// each video needs only a player call made from inside the page, which is
/// milliseconds and no playback at all — so a queue of hundreds is served by
/// the single session captured at the start.
class YoutubeAttestation {
  YoutubeAttestation({this.warmUpVideoId = 'jNQXAC9IVRw'});

  /// The video loaded to make the player mint a session.
  ///
  /// Nineteen seconds long and hosted by Google since 2009, so warming up costs
  /// almost nothing and cannot fail because a video went away.
  final String warmUpVideoId;

  static const String _tag = 'youtube';

  HeadlessInAppWebView? _engine;
  Completer<bool>? _ready;

  /// Whether a session has been captured and videos can be asked about.
  bool get isReady => _captured;
  bool _captured = false;

  /// The visitor id the engine's page is using.
  ///
  /// Worth having outside the engine because the proof of origin is bound to
  /// it: a request the app makes for itself is only covered by that proof if it
  /// introduces itself with the same visitor id.
  String? get visitorData => _visitorData;
  String? _visitorData;

  /// Reads the visitor id out of the page.
  Future<String?> readVisitorData() async {
    final controller = _engine?.webViewController;
    if (controller == null) return _visitorData;
    try {
      final raw = await controller.evaluateJavascript(
        source: '(window.ytcfg && window.ytcfg.data_ && '
            'window.ytcfg.data_.VISITOR_DATA) || ""',
      );
      final value = raw is String ? raw : raw?.toString() ?? '';
      if (value.isNotEmpty && value != 'null') return _visitorData = value;
    } on Object catch (error) {
      log.debug(_tag, 'could not read the visitor id: $error');
    }
    return _visitorData;
  }

  /// Brings the engine up and waits for the player to mint a session.
  ///
  /// Safe to call repeatedly: the work happens once and later callers wait on
  /// the same future.
  Future<bool> warmUp({Duration timeout = const Duration(seconds: 90)}) {
    final existing = _ready;
    if (existing != null) return existing.future;

    final ready = Completer<bool>();
    _ready = ready;
    unawaited(_warmUp(ready, timeout));
    return ready.future;
  }

  Future<void> _warmUp(Completer<bool> ready, Duration timeout) async {
    try {
      final engine = HeadlessInAppWebView(
        initialUrlRequest: URLRequest(
          url: WebUri('https://www.youtube.com/watch?v=$warmUpVideoId'),
        ),
        initialSettings: InAppWebViewSettings(
          // The player only mints a session for something it is actually
          // playing, and it will not start without this on a page nobody has
          // clicked.
          mediaPlaybackRequiresUserGesture: false,
          javaScriptEnabled: true,
          // Asking as a desktop browser keeps the response the same shape the
          // capture below was written against.
          userAgent: _userAgent,
          transparentBackground: true,
        ),
        onWebViewCreated: (_) => log.debug(_tag, 'attestation engine created'),
        onConsoleMessage: (_, message) =>
            log.debug(_tag, 'engine console: ${message.message}'),
      );
      _engine = engine;
      await engine.run();

      final controller = engine.webViewController;
      if (controller == null) {
        ready.complete(false);
        return;
      }

      final deadline = DateTime.now().add(timeout);
      // The page is a single-page app that finishes loading well before the
      // player exists, so this waits for the player rather than for the load.
      while (DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(seconds: 2));
        try {
          await controller.evaluateJavascript(source: _hookScript);
          final captured = await controller.evaluateJavascript(
            source: 'window.__xplayCaptured === true',
          );
          if (captured == true || captured == 'true') {
            _captured = true;
            log.info(_tag, 'playback session captured by the built-in engine');
            ready.complete(true);
            return;
          }
        } on Object catch (error) {
          log.debug(_tag, 'warm-up poll failed: $error');
        }
      }

      log.warn(_tag, 'the built-in engine did not produce a session in time');
      ready.complete(false);
    } on Object catch (error, stackTrace) {
      log.error(_tag, 'the built-in engine failed to start', error, stackTrace);
      if (!ready.isCompleted) ready.complete(false);
    }
  }

  /// A playback session for [videoId], or null when one cannot be made.
  ///
  /// ## Why this plays the video rather than just asking about it
  ///
  /// The obvious cheaper thing — ask the player endpoint for the video and use
  /// the `serverAbrStreamingUrl` it returns — does not work, and the reason is
  /// worth writing down because it looks like it should.
  ///
  /// That URL arrives with its `n` parameter scrambled. YouTube's player
  /// unscrambles it with a routine out of its own JavaScript bundle before
  /// using it; fetched as delivered, googlevideo answers 403 and nothing in the
  /// body says why. Unscrambling it here would mean lifting that routine out of
  /// a minified bundle that changes every few weeks.
  ///
  /// The alternative is to let the player do it and take the URL it actually
  /// used, which is what this does. The proof of origin cannot be borrowed for
  /// another client either — paired with an ANDROID_VR URL it is ignored and
  /// the megabyte ceiling stays exactly where it was, which was measured — so
  /// the URL and the proof have to come from the same place: this page, playing
  /// this video.
  ///
  /// It costs a page load and a second or two of muted playback per video. The
  /// transfer that follows runs at full speed and is the app's own work.
  /// Serialises callers, because there is one page and asking it about a
  /// second video navigates away from the first.
  ///
  /// The queue runs several downloads at once by design, so without this the
  /// engine would be steered between videos mid-capture and hand back a
  /// session belonging to whichever navigation happened to win.
  Future<void> _turn = Future<void>.value();

  Future<SabrSession?> sessionFor(String videoId) {
    final mine = _turn.then((_) => _sessionFor(videoId));
    // The chain must not break on a failure, or every later caller inherits it.
    _turn = mine.then((_) {}, onError: (Object _) {});
    return mine;
  }

  Future<SabrSession?> _sessionFor(String videoId) async {
    if (!await warmUp()) return null;
    final controller = _engine?.webViewController;
    if (controller == null) return null;

    try {
      await controller.loadUrl(
        urlRequest: URLRequest(
          url: WebUri('https://www.youtube.com/watch?v=$videoId'),
        ),
      );

      final deadline = DateTime.now().add(const Duration(seconds: 60));
      while (DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(seconds: 2));
        try {
          await controller.evaluateJavascript(source: _hookScript);
          final raw = await controller.evaluateJavascript(
            source: 'window.__xplayPeek(${jsonEncode(videoId)})',
          );
          final answer = _decode(raw);
          if (answer == null || answer['ok'] != true) continue;

          return SabrSession(
            playbackUrl: answer['playbackUrl'] as String,
            ustreamerConfig: base64Decode(answer['ustreamerConfig'] as String),
            streamerContext: base64Decode(answer['streamerContext'] as String),
          );
        } on Object catch (error) {
          log.debug(_tag, 'engine poll for $videoId failed: $error');
        }
      }

      log.debug(_tag, 'the engine produced no session for $videoId in time');
      return null;
    } on Object catch (error) {
      log.debug(_tag, 'asking the engine about $videoId failed: $error');
      return null;
    }
  }

  /// The engine hands results back as a JSON string on some platforms and as a
  /// decoded map on others, so both are accepted.
  static Map<String, Object?>? _decode(Object? raw) {
    if (raw is Map) return raw.cast<String, Object?>();
    if (raw is String && raw.isNotEmpty) {
      try {
        final parsed = jsonDecode(raw);
        if (parsed is Map) return parsed.cast<String, Object?>();
      } on FormatException {
        return null;
      }
    }
    return null;
  }

  Future<void> dispose() async {
    final engine = _engine;
    _engine = null;
    _ready = null;
    _captured = false;
    if (engine != null) await engine.dispose();
  }

  static const String _userAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36';

  /// Installed into the page, repeatedly and harmlessly.
  ///
  /// Written to be run more than once: the warm-up polls until the player has
  /// minted something, and re-running must not stack hooks or lose what has
  /// already been captured.
  ///
  /// The capture itself is one field out of one request. The player sends its
  /// media requests as `Request` objects rather than as a url and an init, so
  /// the body has to be read off a clone — consuming the original would break
  /// the playback that is producing it.
  static const String _hookScript = r'''
(function () {
  if (window.__xplayHooked) {
    // Already installed. Nudge playback along in case the player stalled.
    try {
      var v = document.querySelector('video');
      if (v) {
        v.muted = true;
        if (v.paused) { var p = v.play(); if (p && p.catch) p.catch(function(){}); }
        if (!window.__xplayCaptured && v.currentTime < 1) v.currentTime = 5;
      }
    } catch (e) {}
    return true;
  }
  window.__xplayHooked = true;
  window.__xplayCaptured = false;
  window.__xplayContext = null;

  function toBase64(buffer) {
    var bytes = new Uint8Array(buffer);
    var binary = '';
    var step = 0x8000;
    for (var i = 0; i < bytes.length; i += step) {
      binary += String.fromCharCode.apply(null, bytes.subarray(i, i + step));
    }
    return btoa(binary);
  }

  // Pulls one length-delimited field out of a protobuf message. A full decoder
  // is not wanted: the body carries fields this app does not model and the
  // point is to copy one out untouched.
  function field(bytes, wanted) {
    var i = 0;
    function varint() {
      var shift = 0, value = 0;
      while (i < bytes.length) {
        var b = bytes[i++];
        value += (b & 0x7f) * Math.pow(2, shift);
        if ((b & 0x80) === 0) break;
        shift += 7;
      }
      return value;
    }
    while (i < bytes.length) {
      var key = varint();
      var number = Math.floor(key / 8);
      var wire = key & 7;
      if (wire === 0) { varint(); }
      else if (wire === 2) {
        var length = varint();
        if (i + length > bytes.length) return null;
        if (number === wanted) return bytes.subarray(i, i + length);
        i += length;
      }
      else if (wire === 5) { i += 4; }
      else if (wire === 1) { i += 8; }
      else { return null; }
    }
    return null;
  }

  // Field 19 of a playback request is the streamer context, and field 2 inside
  // it is the proof of origin.
  //
  // The proof is the whole point, and the player's *first* request does not
  // carry one — it is minted a moment later. Taking the first context that
  // comes past therefore yields something that looks right, is about 140 bytes
  // instead of 210, and is refused. So a context only counts once it has a
  // proof in it, and later ones replace earlier ones because a fresher session
  // is worth more.
  function note(buffer, url) {
    try {
      var found = field(new Uint8Array(buffer), 19);
      if (!found || !found.length) return;
      var proof = field(found, 2);
      if (!proof || proof.length < 32) return;
      window.__xplayContext = toBase64(found);
      // The URL matters as much as the proof. The one the player is using has
      // had its `n` parameter unscrambled by the player's own JavaScript; the
      // one the player endpoint hands out has not, and googlevideo answers 403
      // to it. Taking the player's own is what avoids reimplementing that.
      window.__xplayUrl = url;
      window.__xplayCaptured = true;
    } catch (e) {}
  }

  var nativeFetch = window.fetch;
  window.fetch = function (input, init) {
    try {
      var url = typeof input === 'string' ? input : (input && input.url) || '';
      // Every playback request is inspected, not just the first: the first
      // carries no proof of origin, so stopping at it never captures one.
      if (url.indexOf('videoplayback') !== -1) {
        if (typeof Request !== 'undefined' && input instanceof Request &&
            input.method === 'POST') {
          input.clone().arrayBuffer().then(function (buffer) {
            note(buffer, url);
          }).catch(function () {});
        } else if (init && init.body &&
                   (init.body instanceof ArrayBuffer || ArrayBuffer.isView(init.body))) {
          var body = init.body;
          note(body instanceof ArrayBuffer
            ? body
            : body.buffer.slice(body.byteOffset, body.byteOffset + body.byteLength), url);
        }
      }
    } catch (e) {}
    return nativeFetch.apply(this, arguments);
  };

  function config() {
    return (window.ytcfg && window.ytcfg.data_) || {};
  }

  function toStandardBase64(value) {
    var swapped = value.replace(/-/g, '+').replace(/_/g, '/');
    return swapped + '===='.slice(0, (4 - (swapped.length % 4)) % 4);
  }

  // What the page is playing right now.
  function playerResponse() {
    var player = document.getElementById('movie_player');
    if (player && typeof player.getPlayerResponse === 'function') {
      try {
        var live = player.getPlayerResponse();
        if (live && live.videoDetails) return live;
      } catch (e) {}
    }
    return window.ytInitialPlayerResponse || null;
  }

  // Everything the app needs to fetch this video for itself, once the player
  // has actually asked for some of it.
  //
  // All three pieces come from this page playing this video: the URL is the one
  // the player used, so its `n` is unscrambled; the ustreamer config is out of
  // the response the page was built from; the proof of origin was captured off
  // the request. Mixing pieces from different places does not work — a proof
  // paired with another client's URL is ignored, and a URL taken from the
  // player endpoint instead of from the player is refused.
  window.__xplayPeek = function (videoId) {
    if (!window.__xplayContext || !window.__xplayUrl) {
      return JSON.stringify({ ok: false, message: 'nothing captured yet' });
    }

    var response = playerResponse();
    var details = (response || {}).videoDetails;
    if (!details || details.videoId !== videoId) {
      return JSON.stringify({
        ok: false, message: 'the page is not on ' + videoId + ' yet'
      });
    }

    var media = (response.playerConfig || {}).mediaCommonConfig || {};
    var request = media.mediaUstreamerRequestConfig || {};
    var blob = request.videoPlaybackUstreamerConfig;
    if (!blob) {
      return JSON.stringify({
        ok: false, message: 'the page carries no ustreamer config'
      });
    }

    return JSON.stringify({
      ok: true,
      playbackUrl: window.__xplayUrl,
      ustreamerConfig: toStandardBase64(blob),
      streamerContext: window.__xplayContext
    });
  };

  try {
    var video = document.querySelector('video');
    if (video) {
      video.muted = true;
      var playing = video.play();
      if (playing && playing.catch) playing.catch(function () {});
    }
  } catch (e) {}
  return true;
})();
''';
}

/// Whether this platform has a browser engine to attest with.
///
/// Windows and Android carry one. Everywhere else — a unit test host above
/// all — the download path falls back to the plain routes, which is why this
/// is checked before the engine is built rather than after it fails to start.
bool get attestationSupported =>
    defaultTargetPlatform == TargetPlatform.windows ||
    defaultTargetPlatform == TargetPlatform.android;
