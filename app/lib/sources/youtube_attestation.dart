import 'dart:async';
import 'dart:collection';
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
///
/// ## Why the silence and the parking are load-bearing
///
/// A hidden page playing YouTube is not hidden if it can be heard, and it was
/// audible in three separate ways, each with its own cause.
///
/// It played the first seconds of every download aloud, because muting was
/// done by a script the warm-up loop injected on its polling interval — the
/// page had already been playing for a second or two by the time the mute
/// arrived. That is fixed by [_silenceScript], which is registered as a
/// document-start user script and so runs before any page script of YouTube's
/// does. It pins mute rather than setting it, because the player restores the
/// volume it remembers as soon as it has an element to restore it onto.
///
/// It took the machine's media keys, because Windows gives them to whichever
/// process holds the system media session and a page playing audible media
/// takes that session. XPlay holds one of its own through `smtc_windows`, so
/// the engine was answering the keys meant for the app's own player.
///
/// And left on a watch page it eventually played something nobody asked for:
/// when the video ends YouTube's autonav moves the page onto a recommendation
/// and plays that, minutes after the download it was opened for finished. The
/// answer to both of those is [_park] — the page is sent to a blank document
/// the moment a capture lands, so between downloads there is no player alive
/// to hold a media session or to advance itself.
class YoutubeAttestation {
  YoutubeAttestation({this.warmUpVideoId = 'jNQXAC9IVRw'});

  /// The video loaded to make the player mint a session.
  ///
  /// Nineteen seconds long and hosted by Google since 2009, so warming up costs
  /// almost nothing and cannot fail because a video went away.
  final String warmUpVideoId;

  static const String _tag = 'youtube';

  HeadlessInAppWebView? _engine;

  /// Held so it can be disposed with the engine: an environment is a browser
  /// process, not a settings object.
  WebViewEnvironment? _environment;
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
  ///
  /// [videoId] is the video to warm up *on*, and passing the one that is
  /// actually wanted is worth a page load. The engine used to warm up on
  /// [warmUpVideoId] and then park, so the first download of a run paid for
  /// two captures: one on a video nobody asked for and one on the video it
  /// wanted. Warming up on the wanted video collapses those into one, and the
  /// page is left on it — [_sessionFor] peeks before it navigates anywhere, and
  /// parks when it is done.
  Future<bool> warmUp({
    Duration timeout = const Duration(seconds: 90),
    String? videoId,
  }) {
    final existing = _ready;
    if (existing != null) return existing.future;

    final ready = Completer<bool>();
    _ready = ready;
    unawaited(_warmUp(ready, timeout, videoId));
    return ready.future;
  }

  /// How long to wait before asking the page again, the first time.
  ///
  /// The interval used to be a flat two seconds, and that number was the
  /// single largest avoidable delay in the whole download path. A capture
  /// normally lands within the first second or so of the page — but nothing
  /// looked for it until two seconds had passed, and the same two seconds were
  /// then paid again per video, serialised across the queue, on top of a
  /// warm-up that paid four of them before the first byte of the first track
  /// moved.
  ///
  /// Polling is nearly free: the peek is one small JavaScript call into a page
  /// that is already loaded. So the wait starts short and grows towards
  /// [_maxPoll], which keeps a page that is genuinely slow from being asked
  /// hundreds of times while a page that is ready is noticed at once.
  static const Duration _firstPoll = Duration(milliseconds: 150);

  /// The longest gap between two polls.
  static const Duration _maxPoll = Duration(milliseconds: 500);

  static Duration _grow(Duration wait) {
    final grown = wait * 1.6;
    return grown > _maxPoll ? _maxPoll : grown;
  }

  /// How often the hook script is pushed into the page again.
  ///
  /// Separate from the poll interval, and deliberately much slower than it.
  /// Re-running the hook is not a read: it nudges a stalled player and seeks
  /// it forward, which is the right thing to do occasionally and the wrong
  /// thing to do three times a second. So the fast loop does the cheap peek
  /// and the hook is re-pushed on its own, slower schedule.
  static const Duration _injectEvery = Duration(seconds: 1);

  Future<void> _warmUp(
    Completer<bool> ready,
    Duration timeout,
    String? videoId,
  ) async {
    try {
      final engine = HeadlessInAppWebView(
        webViewEnvironment: _environment = await _mutedEnvironment(),
        // Brought up on a blank document rather than straight onto the video.
        // The silencing script has to be in place before YouTube's own scripts
        // run or the opening seconds are audible, and registering a user
        // script is a round trip of its own — starting blank makes that
        // ordering something this code decides rather than something two round
        // trips race over.
        initialUrlRequest: URLRequest(url: WebUri(_idlePage)),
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
        // Both of these have to be in place before YouTube has run a line, and
        // for the same reason: the things they are there for happen in the
        // first second or two of the page. The player is audible before a
        // mute injected on a polling interval arrives, and it makes the one
        // request the capture needs before a hook injected on that interval
        // exists to see it.
        initialUserScripts: UnmodifiableListView<UserScript>([
          UserScript(
            source: _silenceScript,
            injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
          ),
          UserScript(
            source: _hookScript,
            injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
          ),
        ]),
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

      // On the video that is actually wanted whenever there is one, so the
      // first download of a run pays for one capture rather than two.
      final warmOn = videoId ?? warmUpVideoId;
      await _freshVisitor();
      await controller.loadUrl(
        urlRequest: URLRequest(
          url: WebUri('https://www.youtube.com/watch?v=$warmOn'),
        ),
      );

      // The page is a single-page app that finishes loading well before the
      // player exists, so this waits for the player rather than for the load.
      final captured = await _pollUntil(
        controller,
        timeout,
        () async {
          final answer = await controller.evaluateJavascript(
            source: 'window.__xplayCaptured === true ? "yes" : '
                '(window.__xplayRefused ? "refused" : "")',
          );
          if (answer == 'yes') return true;
          // Refused before any media request: see [_processAttempts]. Giving
          // up now lets the caller try a fresh process instead of waiting
          // out the whole timeout on a page that has already been answered.
          if (answer == 'refused') return false;
          return null;
        },
      );

      if (captured ?? false) {
        _captured = true;
        log.info(_tag, 'playback session captured by the built-in engine');
        // Read while the page is still a YouTube document. Parking takes
        // the answer away with it, and the id is wanted long afterwards.
        await readVisitorData();
        // Left on the video when one was asked for: [_sessionFor] is about to
        // peek at this very page, and parking would throw away the capture it
        // is waiting for and make it load the same URL again.
        if (videoId == null) await _park();
        ready.complete(true);
        return;
      }

      log.warn(_tag, 'the built-in engine did not produce a session in time');
      await _park();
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

  /// A proof of origin this size or larger is the attested one.
  ///
  /// The page's opening playback request carries a placeholder of about ten
  /// bytes, minted before the attestation call has returned; the real one is
  /// well over a hundred. Thirty-two is comfortably between the two and is the
  /// bar this class used to apply — reinstated as a *preference* rather than
  /// as the gate it was, because a gate is what stopped this working when the
  /// shapes moved. See `note` in the hook script.
  static const int _strongProofBytes = 32;

  /// How long to keep asking after a weak capture has already landed.
  ///
  /// Paid only when the page has given a placeholder and nothing better yet,
  /// and settled by measurement rather than by taste. At four seconds — the
  /// first guess — eleven captures over one queue split six weak to five
  /// strong, and every one of the weak ones settled between 4.3 and 4.9
  /// seconds after the player's first console line: the grace was expiring
  /// while the attestation call was still in flight, not after it had failed.
  ///
  /// Twelve is chosen against what the wait is being weighed against. A weak
  /// proof is not a slower download, it is a download that stops just short of
  /// a megabyte and is then retried — so the alternative to waiting twelve
  /// seconds is spending a minute or more discovering that it was not worth
  /// skipping. A page that does produce an attested token returns the moment
  /// it arrives and pays none of this.
  static const Duration _strongProofGrace = Duration(seconds: 12);

  /// Why the page's own player was refused, when it was; reset per attempt.
  String? _pageRefused;

  /// How many fresh browser processes one video may be given.
  ///
  /// Measured through a VPN exit on 2026-12-18, fourteen page loads: the first
  /// load in a newly started browser process played every time, and almost
  /// every later load in the same process was refused outright — its player
  /// call answered "Video unavailable", so no media request was ever made and
  /// the capture waited out its full minute for nothing. Cookies and the user
  /// agent made no difference; a new process did.
  static const int _processAttempts = 3;

  Future<SabrSession?> _sessionFor(String videoId) async {
    for (var attempt = 0; attempt < _processAttempts; attempt++) {
      _pageRefused = null;
      final session = await _sessionOnce(videoId);
      if (session != null) return session;

      // Nothing to gain from a fresh process when the engine cannot start at
      // all, and the warm-up has already said so in the log.
      if (_engine == null) return null;

      log.info(
        _tag,
        'the engine page produced no session for $videoId'
        '${_pageRefused == null ? '' : ' (its player was refused: $_pageRefused)'}'
        '; starting a fresh browser process',
      );
      await dispose();
    }
    return null;
  }

  Future<SabrSession?> _sessionOnce(String videoId) async {
    // Warmed up on this video when the engine is starting cold, so the first
    // download of a run is not charged for a capture of something else first.
    if (!await warmUp(videoId: videoId)) return null;
    final controller = _engine?.webViewController;
    if (controller == null) return null;

    // The best capture seen during this call, and when the first one landed.
    // Held out here rather than inside the poll because the poll runs twice —
    // once before navigating and once after — and a strong proof captured by
    // the warm-up must not be thrown away by the second one starting over.
    _Capture? best;
    DateTime? firstSeen;

    /// Takes [capture] if it beats what is held, and says whether to stop.
    ///
    /// Stops on a proof that is strong enough to be the attested one, and
    /// otherwise once the grace period has run out — at which point whatever
    /// was captured is used, which is exactly what this class did
    /// unconditionally before.
    bool settle(_Capture? capture) {
      if (capture == null) return false;
      if (best == null || capture.proofBytes > best!.proofBytes) {
        best = capture;
      }
      firstSeen ??= DateTime.now();
      if (best!.proofBytes >= _strongProofBytes) return true;
      return DateTime.now().difference(firstSeen!) >= _strongProofGrace;
    }

    try {
      // The warm-up may have been done on this very video and left the page
      // sitting on it. Asking before navigating costs one JavaScript call and
      // saves a whole page load and capture when it answers.
      if (settle(await _peek(controller, videoId))) {
        return _accept(videoId, best!);
      }

      // Only when nothing at all has been captured. A weak capture in hand is
      // this page already playing this video, and reloading it would throw
      // away the URL that goes with the proof and start the wait again.
      if (best == null) {
        await _freshVisitor();
        await controller.loadUrl(
          urlRequest: URLRequest(
            url: WebUri('https://www.youtube.com/watch?v=$videoId'),
          ),
        );
      }

      await _pollUntil<Object>(
        controller,
        const Duration(seconds: 60),
        () async {
          if (settle(await _peek(controller, videoId))) return true;
          // The page's player was told the video will not play. No media
          // request is coming, so there is nothing to wait for — unless a
          // capture already landed before the refusal, which is still usable.
          return best == null && _pageRefused != null ? false : null;
        },
      );
      if (best != null) return _accept(videoId, best!);

      log.debug(_tag, 'the engine produced no session for $videoId in time');
      return null;
    } on Object catch (error) {
      log.debug(_tag, 'asking the engine about $videoId failed: $error');
      return null;
    } finally {
      // However it went, the page does not stay on a video. Everything the
      // download needs has been copied out by now and is fetched by the app
      // itself; what a watch page left open goes on to do — hold the media
      // keys, then autonav onto a recommendation and play it — is nobody's
      // idea of a download finishing.
      await _park();
    }
  }

  /// Logs what was settled on and hands back the session itself.
  ///
  /// Worth a line each time, because a session built on a placeholder proof
  /// downloads about a megabyte and then stops, and that is the one failure in
  /// this app whose cause is invisible from the symptom.
  SabrSession _accept(String videoId, _Capture capture) {
    if (capture.proofBytes >= _strongProofBytes) {
      log.debug(
        _tag,
        'session for $videoId carries a ${capture.proofBytes}-byte proof',
      );
    } else {
      log.warn(
        _tag,
        'session for $videoId carries only a ${capture.proofBytes}-byte proof '
        'of origin; the page never produced an attested one, so this download '
        'may stop at the per-video budget',
      );
    }
    return capture.session;
  }

  /// Asks the page for [videoId]'s session, or null when it has none yet.
  Future<_Capture?> _peek(
    InAppWebViewController controller,
    String videoId,
  ) async {
    try {
      final raw = await controller.evaluateJavascript(
        source: 'window.__xplayPeek && window.__xplayPeek('
            '${jsonEncode(videoId)})',
      );
      final answer = _decode(raw);
      final refused = answer?['refused'];
      if (refused is String && refused.isNotEmpty) _pageRefused = refused;
      if (answer == null || answer['ok'] != true) return null;

      return _Capture(
        session: SabrSession(
          playbackUrl: answer['playbackUrl'] as String,
          ustreamerConfig: base64Decode(answer['ustreamerConfig'] as String),
          streamerContext: base64Decode(answer['streamerContext'] as String),
        ),
        proofBytes: (answer['proofBytes'] as num?)?.toInt() ?? 0,
      );
    } on Object catch (error) {
      log.debug(_tag, 'engine peek for $videoId failed: $error');
      return null;
    }
  }

  /// Asks [check] repeatedly until it answers or [timeout] runs out.
  ///
  /// Two schedules run here, and keeping them apart is the point. [check] is a
  /// read and runs on the fast one, so a page that is ready is noticed within
  /// a fraction of a second. The hook script is a *write* — it seeks a stalled
  /// player forward — and runs on the slow one, because doing that several
  /// times a second would disturb the very playback the capture depends on.
  Future<T?> _pollUntil<T extends Object>(
    InAppWebViewController controller,
    Duration timeout,
    Future<T?> Function() check,
  ) async {
    final deadline = DateTime.now().add(timeout);
    var wait = _firstPoll;
    // Seeded to now rather than left null, so the first *injection* is a
    // second away while the first *read* is a hundred and fifty milliseconds
    // away. The hook is already in the page as a document-start user script;
    // pushing it again before the player exists would only seek an element
    // that is not there yet.
    var lastInject = DateTime.now();

    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(wait);
      wait = _grow(wait);

      final now = DateTime.now();
      if (now.difference(lastInject) >= _injectEvery) {
        lastInject = now;
        try {
          await controller.evaluateJavascript(source: _hookScript);
        } on Object catch (error) {
          log.debug(_tag, 'engine hook injection failed: $error');
        }
      }

      try {
        final answer = await check();
        if (answer != null) return answer;
      } on Object catch (error) {
        log.debug(_tag, 'engine poll failed: $error');
      }
    }
    return null;
  }

  /// A browser environment whose audio output is switched off in the engine
  /// itself, below anything a page can reach.
  ///
  /// [_silenceScript] mutes every media element and holds them muted, and that
  /// is worth keeping — but it is a page-level answer to a page-level problem,
  /// and it can be got around. A muted element's audio is still audible if the
  /// player routes it through an `AudioContext`, because the element's mute no
  /// longer governs the sound once it is in a Web Audio graph. And a document
  /// the script somehow does not land on is not covered at all.
  ///
  /// `--mute-audio` is Chromium's own switch and applies to the whole browser
  /// process, so no script, graph or timing gap gets under it. It silences
  /// output only — the media still loads, decodes and plays, which is what the
  /// session depends on.
  ///
  /// Windows only: this is a WebView2 environment option, and the app builds no
  /// other webview, so nothing else in the process inherits it. Android has no
  /// equivalent here and keeps the page-level answer, which is why the Web
  /// Audio route is closed there too.
  static Future<WebViewEnvironment?> _mutedEnvironment() async {
    if (defaultTargetPlatform != TargetPlatform.windows) return null;
    try {
      return await WebViewEnvironment.create(
        settings: WebViewEnvironmentSettings(
          additionalBrowserArguments: '--mute-audio',
        ),
      );
    } on Object catch (error) {
      // Worth carrying on without: the page-level mute still covers the
      // ordinary case, and no session at all is the worse outcome.
      log.warn(_tag, 'could not mute the engine at the browser level: $error');
      return null;
    }
  }

  /// Forgets every cookie the engine holds, so the next page load is a new
  /// anonymous visitor.
  ///
  /// ## Why every capture starts from nothing
  ///
  /// Measured through a VPN exit on 2026-12-18: a visitor id that has played
  /// one video from that address is refused for the next — the page's own
  /// player call answers "Video unavailable" and no media request is ever
  /// made. A new visitor plays; the one after it, on the same cookie, does
  /// not. The engine's profile is persistent, so without this a refused
  /// visitor was carried into every later capture and across restarts, and
  /// the route stopped working entirely after its first download.
  ///
  /// Nothing is lost: the engine is never signed in, and everything a capture
  /// needs is minted by the page it is about to load.
  Future<void> _freshVisitor() async {
    try {
      final environment = _environment;
      final jar = environment == null
          ? CookieManager.instance()
          : CookieManager.instance(webViewEnvironment: environment);
      await jar.deleteAllCookies();
    } on Object catch (error) {
      log.debug(_tag, 'could not clear the engine cookies: $error');
    }
  }

  /// Sends the page to a blank document.
  ///
  /// This is where the engine sits whenever it is not mid-capture, which is
  /// nearly all of the time: one page load and a couple of seconds per video,
  /// against a queue that can run for an hour.
  Future<void> _park() async {
    final controller = _engine?.webViewController;
    if (controller == null) return;
    try {
      await controller.loadUrl(
        urlRequest: URLRequest(url: WebUri(_idlePage)),
      );
    } on Object catch (error) {
      log.debug(_tag, 'could not park the engine: $error');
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
    final environment = _environment;
    _engine = null;
    _environment = null;
    _ready = null;
    _captured = false;
    if (engine != null) await engine.dispose();
    // After the engine, which is running inside it — and tolerated when it
    // will not go: disposing the engine takes the environment's channel with
    // it on Windows, so this arrives to find nothing listening and throws
    // MissingPluginException. The environment is a browser process and worth
    // asking to release, but not at the cost of failing a shutdown that has
    // otherwise finished.
    try {
      if (environment != null) await environment.dispose();
    } on Object catch (error) {
      log.debug(_tag, 'the engine environment did not need releasing: $error');
    }
  }

  static const String _userAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36';

  /// Where the engine sits when it is not capturing anything.
  static const String _idlePage = 'about:blank';

  /// Runs before any script of the page's own, on every document the engine
  /// loads, and makes the page incapable of being heard.
  ///
  /// The capture hook below also mutes, but it cannot be what does this: it is
  /// injected by a loop that polls every two seconds, so by the time it lands
  /// the player has been playing out loud for a second or more — which is
  /// exactly what a download sounded like. This is registered as a
  /// document-start user script instead, so it is in place before YouTube has
  /// run a line.
  static const String _silenceScript = r'''
(function () {
  if (window.__xplaySilenced) return true;
  window.__xplaySilenced = true;

  var media = window.HTMLMediaElement && HTMLMediaElement.prototype;
  if (!media) return true;

  var mutedProperty = Object.getOwnPropertyDescriptor(media, 'muted');
  var volumeProperty = Object.getOwnPropertyDescriptor(media, 'volume');
  if (!mutedProperty || !mutedProperty.set) return true;

  function silence(element) {
    try {
      mutedProperty.set.call(element, true);
      if (volumeProperty && volumeProperty.set) {
        volumeProperty.set.call(element, 0);
      }
    } catch (e) {}
  }

  // Pinned rather than set once. The player writes the volume and mute state
  // it remembers onto the element as soon as it has one, so a value written
  // here beforehand is written over a moment later. Reads answer what was
  // asked for, so nothing sits in a loop trying to make it stick.
  //
  // Muted is also what the session depends on: an unmuted page nobody has
  // clicked is not allowed to autoplay at all, and a player that never starts
  // never mints anything.
  Object.defineProperty(media, 'muted', {
    configurable: true,
    enumerable: mutedProperty.enumerable,
    get: function () { return true; },
    set: function () { silence(this); }
  });
  if (volumeProperty && volumeProperty.set) {
    Object.defineProperty(media, 'volume', {
      configurable: true,
      enumerable: volumeProperty.enumerable,
      get: function () { return 0; },
      set: function () { silence(this); }
    });
  }

  // Nothing starts before it is silent. play() covers what the player starts
  // itself; createElement covers an element that starts from an autoplay
  // attribute and so never goes through play() at all.
  var play = media.play;
  media.play = function () {
    silence(this);
    return play.apply(this, arguments);
  };

  var createElement = Document.prototype.createElement;
  Document.prototype.createElement = function () {
    var element = createElement.apply(this, arguments);
    try {
      if (element instanceof HTMLMediaElement) silence(element);
    } catch (e) {}
    return element;
  };

  document.addEventListener('play', function (event) {
    silence(event.target);
  }, true);
  // Setting a value it already holds fires nothing, so this cannot feed
  // itself.
  document.addEventListener('volumechange', function (event) {
    silence(event.target);
  }, true);

  // Web Audio is the way around a muted element, and the likeliest explanation
  // for a fraction of a second still being audible: once the player routes an
  // element through an AudioContext, the element's own mute no longer governs
  // the sound. So nothing is allowed to reach the speakers — a connection to a
  // context's destination is dropped and the graph left to end nowhere, which
  // the player neither notices nor needs.
  try {
    var connect = AudioNode.prototype.connect;
    AudioNode.prototype.connect = function (target) {
      try {
        if (target && this.context && target === this.context.destination) {
          return target;
        }
      } catch (e) {}
      return connect.apply(this, arguments);
    };
  } catch (e) {}

  // The media keys belong to the app. Windows gives them to whichever process
  // holds the system media session, and a page playing audible media takes
  // that session for itself — which is how a hidden engine ended up answering
  // the keys meant for XPlay's own player. Silence above is most of the
  // answer, because a muted element is not offered the session; this refuses
  // the metadata that would claim it anyway.
  try {
    var session = navigator.mediaSession;
    if (session) {
      session.setActionHandler = function () {};
      Object.defineProperty(session, 'metadata', {
        configurable: true,
        get: function () { return null; },
        set: function () {}
      });
      Object.defineProperty(session, 'playbackState', {
        configurable: true,
        get: function () { return 'none'; },
        set: function () {}
      });
    }
  } catch (e) {}

  // Nothing follows the video that was asked for: at the end it goes back to
  // its own start rather than on to whatever YouTube would play next. Parking
  // the page is the real answer to autonav — this covers the seconds before a
  // capture lands, when the page is still on a video that can reach its end,
  // and rewinding rather than pausing keeps the player making the requests the
  // capture is sitting there waiting for.
  document.addEventListener('ended', function (event) {
    try {
      var element = event.target;
      if (!(element instanceof HTMLMediaElement)) return;
      element.currentTime = 0;
      var resumed = element.play();
      if (resumed && resumed.catch) resumed.catch(function () {});
    } catch (e) {}
  }, true);

  return true;
})();
''';

  /// Installed into the page, repeatedly and harmlessly.
  ///
  /// Registered as a document-start user script *and* re-run by the polling
  /// loop, which is two jobs. The first is the one that matters and it is not
  /// optional: the player makes exactly one request the capture can use, and
  /// it makes it within the first second or two of the page. Injected only by
  /// the loop — every two seconds, first pass at two — this hook replaced
  /// `window.fetch` long after that request had already gone, and then watched
  /// a further ninety seconds of range GETs that carry no body to read. It
  /// captured nothing, on every run, and the whole download path quietly fell
  /// back to the routes the engine exists to get around.
  ///
  /// The second job is the poll itself: re-running nudges a player that has
  /// stalled, and on a platform whose document-start injection lands late it
  /// is the fallback that still installs the hook. So it is written to be run
  /// more than once — re-running must not stack hooks or lose what has already
  /// been captured.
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
  window.__xplayProofBytes = 0;
  window.__xplayServedUrl = null;
  window.__xplayServedContext = null;
  window.__xplayServedProofBytes = 0;
  window.__xplayServedConfig = null;
  window.__xplayRefused = null;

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
  // ## Why the best one is kept rather than the first
  //
  // A page emits more than one of these and they are not equivalent. The
  // opening request carries a placeholder — ten bytes, minted before the
  // attestation call has finished — and the requests after it carry the real
  // thing, which is an order of magnitude longer. Both satisfy "field 2 is
  // present", which is all this used to test, so whichever arrived first won;
  // and the first to arrive is always the placeholder.
  //
  // A session built on the placeholder is not refused. That is what made this
  // hard to see: it is *served*, at full speed, for about a megabyte, and then
  // the answers quietly stop carrying media. Which is the same ceiling the
  // whole playback-session route exists to get around, reached by a different
  // road — and it is why a log full of "stopped sending data at 947186 bytes"
  // pointed at the transfer rather than at this function.
  //
  // So nothing is rejected here — a page that only ever produces ten bytes
  // still yields a session, exactly as before — but a longer proof always
  // displaces a shorter one, and the length is published so the Dart side can
  // afford to wait a moment for it. See `_strongProofBytes`.
  function note(buffer, url) {
    try {
      var found = field(new Uint8Array(buffer), 19);
      if (!found || !found.length) return;
      var proof = field(found, 2);
      if (!proof) return;
      if (window.__xplayCaptured && proof.length <= window.__xplayProofBytes) {
        return;
      }
      window.__xplayContext = toBase64(found);
      window.__xplayProofBytes = proof.length;
      // The URL matters as much as the proof. The one the player is using has
      // had its `n` parameter unscrambled by the player's own JavaScript; the
      // one the player endpoint hands out has not, and googlevideo answers 403
      // to it. Taking the player's own is what avoids reimplementing that.
      //
      // Taken from the same request as the proof, always. The two travel
      // together — a proof paired with another request's URL is ignored — so
      // this assignment belongs inside the same guard as the one above rather
      // than after it.
      window.__xplayUrl = url;
      window.__xplayCaptured = true;
    } catch (e) {}
  }

  // Whether a UMP response body carries any media (part 21).
  function servedMedia(bytes) {
    var p = 0;
    function read() {
      var f = bytes[p];
      var size = f < 128 ? 1 : f < 192 ? 2 : f < 224 ? 3 : f < 240 ? 4 : 5;
      p++;
      if (size === 1) return f;
      if (size === 2) { var a = (f & 0x3f) | (bytes[p] << 6); p += 1; return a; }
      if (size === 3) { var b = (f & 0x1f) | (bytes[p] << 5) | (bytes[p + 1] << 13); p += 2; return b; }
      if (size === 4) { var c = (f & 0x0f) | (bytes[p] << 4) | (bytes[p + 1] << 12) | (bytes[p + 2] << 20); p += 3; return c; }
      var d = bytes[p] + bytes[p + 1] * 256 + bytes[p + 2] * 65536 + bytes[p + 3] * 16777216;
      p += 4;
      return d;
    }
    while (p < bytes.length) {
      var type = read();
      var length = read();
      if (type === 21 && length > 0) return true;
      p += length;
    }
    return false;
  }

  // The request whose answer actually carried media, kept as a pair with the
  // streamer context it was sent with.
  //
  // ## Why the proof alone is not enough to pick the URL
  //
  // The player's first media request goes to the primary host named in the
  // player response, and from some networks that host no longer serves: it
  // answers with a back-off and no media at all (measured 2026-12-18 through
  // a VPN exit — "back off 8.8 s", nothing else). The player then repeats the
  // request against a fallback host, which serves normally. A capture keyed
  // on proof strength alone kept whichever URL happened to carry the longest
  // proof, which was often the dead primary — and replayed from the app that
  // URL answers "no media", then "reload the player response", for every
  // request. The same body replayed against the host that served it is
  // answered in full. So the session is taken from a request that was seen
  // to work.
  function noteServed(buffer, url) {
    try {
      var found = field(new Uint8Array(buffer), 19);
      if (!found || !found.length) return;
      var proof = field(found, 2);
      var bytes = proof ? proof.length : 0;
      if (window.__xplayServedUrl && bytes < window.__xplayServedProofBytes) {
        return;
      }
      // The ustreamer config travels with the pair as well. The page's player
      // response can be replaced mid-playback — the player reloads it when
      // a host tells it to — and a config out of the new response sent with
      // a context minted against the old one is answered
      // `sabr.malformed_config`.
      var config = field(new Uint8Array(buffer), 5);
      window.__xplayServedConfig = config && config.length
        ? toBase64(config) : null;
      window.__xplayServedContext = toBase64(found);
      window.__xplayServedProofBytes = bytes;
      window.__xplayServedUrl = url;
    } catch (e) {}
  }

  var nativeFetch = window.fetch;
  window.fetch = function (input, init) {
    var body = null;
    var url = '';
    try {
      url = typeof input === 'string' ? input : (input && input.url) || '';
      // Every playback request is inspected, not just the first: the first
      // carries no proof of origin, so stopping at it never captures one.
      if (url.indexOf('videoplayback') !== -1) {
        if (typeof Request !== 'undefined' && input instanceof Request &&
            input.method === 'POST') {
          body = input.clone().arrayBuffer();
        } else if (init && init.body &&
                   (init.body instanceof ArrayBuffer || ArrayBuffer.isView(init.body))) {
          var raw = init.body;
          body = Promise.resolve(raw instanceof ArrayBuffer
            ? raw.slice(0)
            : raw.buffer.slice(raw.byteOffset, raw.byteOffset + raw.byteLength));
        }
        if (body) {
          body.then(function (buffer) { note(buffer, url); })
            .catch(function () {});
        }
      }
    } catch (e) {}
    var answer = nativeFetch.apply(this, arguments);
    // A player response the page fetched for itself that says the video will
    // not play here. Seen through a VPN on every page load after the first in
    // a browser process: the page's own player is refused ("Video
    // unavailable") and will never make a media request, so waiting for one
    // only costs the full timeout. Published so the Dart side can give up on
    // this process at once and start a fresh one, which plays.
    if (/\/youtubei\/v1\/player(\?|$)/.test(url)) {
      try {
        answer.then(function (response) {
          return response.clone().json().then(function (json) {
            var status = (json && json.playabilityStatus) || {};
            // Only the statuses that mean "not here": the page fetches
            // other things through this endpoint whose status field holds
            // something else entirely.
            if (['UNPLAYABLE', 'ERROR', 'LOGIN_REQUIRED']
                .indexOf(status.status) !== -1) {
              window.__xplayRefused = status.status + ': ' + (status.reason || '');
            }
          });
        }).catch(function () {});
      } catch (e) {}
    }
    if (body) {
      try {
        answer.then(function (response) {
          if (!response.ok) return;
          return Promise.all([response.clone().arrayBuffer(), body])
            .then(function (pair) {
              if (servedMedia(new Uint8Array(pair[0]))) noteServed(pair[1], url);
            });
        }).catch(function () {});
      } catch (e) {}
    }
    return answer;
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
    if (!window.__xplayServedContext || !window.__xplayServedUrl) {
      return JSON.stringify({
        ok: false,
        refused: window.__xplayRefused || null,
        message: window.__xplayContext
          ? 'no request has been served media yet'
          : 'nothing captured yet'
      });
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
    if (!blob && !window.__xplayServedConfig) {
      return JSON.stringify({
        ok: false, message: 'the page carries no ustreamer config'
      });
    }

    return JSON.stringify({
      ok: true,
      playbackUrl: window.__xplayServedUrl,
      ustreamerConfig: window.__xplayServedConfig || toStandardBase64(blob),
      streamerContext: window.__xplayServedContext,
      proofBytes: window.__xplayServedProofBytes || 0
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

/// One capture off the page, with how strong its proof of origin is.
///
/// The size travels with the session because it is the only thing that
/// distinguishes a session that will deliver a whole file from one that will
/// deliver a megabyte, and nothing downstream can work it out for itself: both
/// are accepted, both are served, and only the second one stops.
class _Capture {
  const _Capture({required this.session, required this.proofBytes});

  final SabrSession session;
  final int proofBytes;
}

/// Whether this platform has a browser engine to attest with.
///
/// Windows and Android carry one. Everywhere else — a unit test host above
/// all — the download path falls back to the plain routes, which is why this
/// is checked before the engine is built rather than after it fails to start.
bool get attestationSupported =>
    defaultTargetPlatform == TargetPlatform.windows ||
    defaultTargetPlatform == TargetPlatform.android;
