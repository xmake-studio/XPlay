// Runs in the page's own world, at document_start.
//
// Three jobs, none of which is possible from an ordinary content script.
//
// The first is reading what the player knows. `movie_player.getPlayerResponse()`
// and `ytInitialPlayerResponse` are properties of the page's JavaScript, and a
// content script — which has its own isolated copy of `window` — cannot see
// either. That response carries the video's title, channel, length and, most of
// the time, a directly usable URL for every audio stream YouTube is willing to
// serve this session.
//
// The second is watching what the player asks for. Some videos hand out their
// streams as a `signatureCipher` instead of a URL, which is only readable by
// running the deciphering routine out of YouTube's own player bundle — a moving
// target that breaks every few weeks, and something an extension is not allowed
// to do anyway, because MV3 forbids executing code fetched at runtime. But the
// player itself already resolves them: the moment audio plays, a fully signed
// URL for exactly the stream we want goes past on the network. Hooking `fetch`
// and `XMLHttpRequest` here catches it. That is why a cipher-only video works
// after pressing play, and why the button says so when it needs that.
//
// The third is asking YouTube again. A response with streams but no URLs at all
// means this session was handed server-driven playback, where the player fetches
// segments through a protocol of its own and there is no file to copy — and no
// amount of playing produces one. `askAround` below re-asks the player API as
// the clients that are still handed ordinary URLs, from this page, with this
// user's cookies and address.
//
// The only thing that leaves the page is the single `postMessage` reply below,
// which the content script reads.

(() => {
  const CHANNEL = 'xplay-bridge';

  /** Signed media URLs the player has fetched, keyed by itag. */
  const captured = new Map();

  /// The proof-of-origin token this page's player is using.
  ///
  /// Worth keeping even off a request for video, or for the segmented protocol
  /// that carries no itag at all. The token says "a real browser with this
  /// session asked", and googlevideo increasingly refuses a media URL without
  /// one — including URLs it has just handed out. It is minted by YouTube's own
  /// attestation code, which cannot be run from an extension, so the only copy
  /// obtainable here is the one the page already got for itself.
  let proofToken = null;

  const noteUrl = (raw) => {
    if (typeof raw !== 'string' || raw.indexOf('videoplayback') === -1) return;
    let url;
    try {
      url = new URL(raw, location.href);
    } catch {
      return;
    }
    if (!url.hostname.endsWith('.googlevideo.com')) return;

    const token = url.searchParams.get('pot');
    if (token) proofToken = token;

    const mime = url.searchParams.get('mime') || '';
    if (!mime.startsWith('audio')) return;
    const itag = url.searchParams.get('itag');
    if (!itag) return;

    // The player asks for one slice at a time; the range and the counters that
    // go with it are about that slice, not about the stream, and keeping them
    // would pin every later request to the same few seconds of audio.
    for (const parameter of ['range', 'rn', 'rbuf', 'ump', 'srfvp']) {
      url.searchParams.delete(parameter);
    }
    captured.set(itag, url.toString());
  };

  // ------------------------------------------------- the playback session
  //
  // The single most useful thing this file can obtain, and the only one the
  // app cannot obtain for itself.
  //
  // YouTube serves an address it has decided about exactly 1,048,576 bytes of
  // any given video and refuses the rest — per video, per address, and no
  // amount of fresh URLs, smaller ranges or new visitor ids resets it. The one
  // request that is not refused is the one its own player makes: a POST to the
  // playback URL whose body carries a proof of origin minted by attestation
  // code that only a real browser runs.
  //
  // That proof cannot be forged in the app and cannot be moved between
  // sessions, but it *can* be lent. Captured here and handed over the bridge,
  // it lets XPlay fetch the whole file itself, at full speed — a seventy-minute
  // upload came down in thirty-four seconds this way, from the same connection
  // that refuses byte 1,048,577 of it by every other route.
  //
  // Only the streamer context is kept. It is the part that belongs to the
  // browser session rather than to a video, so one capture serves every video
  // the queue asks about until the session ages out.
  let streamerContext = null;

  const bytesToBase64 = (buffer) => {
    const bytes = new Uint8Array(buffer);
    let binary = '';
    const chunk = 0x8000;
    for (let i = 0; i < bytes.length; i += chunk) {
      binary += String.fromCharCode.apply(null, bytes.subarray(i, i + chunk));
    }
    return btoa(binary);
  };

  /// Pulls one length-delimited field out of a protobuf message.
  ///
  /// A full decoder is not needed and would be a liability: the request body
  /// carries fields this extension does not model, and the whole point is to
  /// copy one of them out untouched rather than to understand the rest.
  const protobufField = (bytes, wanted) => {
    let i = 0;
    const varint = () => {
      let shift = 0;
      let value = 0;
      while (i < bytes.length) {
        const b = bytes[i++];
        value += (b & 0x7f) * Math.pow(2, shift);
        if ((b & 0x80) === 0) break;
        shift += 7;
      }
      return value;
    };
    while (i < bytes.length) {
      const key = varint();
      const field = Math.floor(key / 8);
      const wire = key & 7;
      if (wire === 0) {
        varint();
      } else if (wire === 2) {
        const length = varint();
        if (i + length > bytes.length) return null;
        if (field === wanted) return bytes.subarray(i, i + length);
        i += length;
      } else if (wire === 5) {
        i += 4;
      } else if (wire === 1) {
        i += 8;
      } else {
        return null;
      }
    }
    return null;
  };

  /// Field 19 of the playback request is the streamer context.
  const STREAMER_CONTEXT_FIELD = 19;

  const notePlaybackBody = (buffer) => {
    try {
      const found = protobufField(new Uint8Array(buffer), STREAMER_CONTEXT_FIELD);
      if (found && found.length) streamerContext = bytesToBase64(found);
    } catch {
      // A body shaped differently from the one this was written against is
      // not worth breaking playback over.
    }
  };

  const nativeFetch = window.fetch;
  if (typeof nativeFetch === 'function') {
    window.fetch = function (input, init) {
      try {
        const url = typeof input === 'string' ? input : input && input.url;
        noteUrl(url);

        // The player sends its playback requests as a Request object rather
        // than as a url plus an init, so the body is read off the request and
        // has to be cloned — consuming the original would break playback.
        if (
          !streamerContext &&
          url &&
          url.indexOf('videoplayback') !== -1 &&
          typeof Request !== 'undefined' &&
          input instanceof Request &&
          input.method === 'POST'
        ) {
          input.clone().arrayBuffer().then(notePlaybackBody).catch(() => {});
        } else if (
          !streamerContext &&
          url &&
          url.indexOf('videoplayback') !== -1 &&
          init &&
          init.body &&
          (init.body instanceof ArrayBuffer || ArrayBuffer.isView(init.body))
        ) {
          const body = init.body;
          notePlaybackBody(
            body instanceof ArrayBuffer
              ? body
              : body.buffer.slice(body.byteOffset, body.byteOffset + body.byteLength),
          );
        }
      } catch {
        // Never let the hook break the page it is watching.
      }
      return nativeFetch.apply(this, arguments);
    };
  }

  const nativeOpen = XMLHttpRequest.prototype.open;
  XMLHttpRequest.prototype.open = function (method, url) {
    try {
      noteUrl(url);
    } catch {
      // As above.
    }
    return nativeOpen.apply(this, arguments);
  };

  // A different video means the captured URLs belong to something else.
  window.addEventListener('yt-navigate-finish', () => {
    captured.clear();
    proofToken = null;
  });

  const playerResponse = () => {
    const player = document.getElementById('movie_player');
    if (player && typeof player.getPlayerResponse === 'function') {
      try {
        const live = player.getPlayerResponse();
        if (live && live.streamingData) return live;
      } catch {
        // Falls through to the page's initial copy.
      }
    }
    return window.ytInitialPlayerResponse || null;
  };

  const biggestThumbnail = (details) => {
    const list = (details && details.thumbnail && details.thumbnail.thumbnails) || [];
    if (!list.length) return null;
    return list.reduce((best, one) => (one.width > best.width ? one : best)).url;
  };

  const audioFormats = (response) => {
    const streaming = response.streamingData || {};
    const all = [
      ...(streaming.adaptiveFormats || []),
      ...(streaming.formats || []),
    ];
    return all
      .filter((format) => (format.mimeType || '').startsWith('audio/'))
      .map((format) => ({
        itag: format.itag,
        mimeType: format.mimeType,
        bitrate: format.averageBitrate || format.bitrate || 0,
        contentLength: Number(format.contentLength || 0) || null,
        sampleRate: Number(format.audioSampleRate || 0) || null,
        channels: format.audioChannels || null,
        url: format.url || null,
        // True when the URL is locked behind YouTube's signature routine, so
        // only a captured one will do.
        ciphered: !format.url && Boolean(format.signatureCipher || format.cipher),
      }));
  };


  // ------------------------------------------------------- asking again, better
  //
  // The response the page was built with increasingly carries no stream URLs at
  // all: YouTube hands its own web player server-driven playback, where the
  // player asks for segments through a protocol of its own rather than being
  // given a file. Four audio streams, none of them fetchable, is what that looks
  // like from here — and pressing play does not help, because the player never
  // asks for a URL either.
  //
  // What does produce one is asking YouTube's player API again as a client it
  // still serves files to: the embedded players and the TV client are handed
  // ordinary URLs. The request goes out from this page, so it carries the user's
  // cookies, the user's address and the page's own origin — which is the whole
  // reason for doing this in the browser rather than in the app.
  //
  // Several clients are tried because which of them works moves around, and any
  // one of them can be refused for a particular video. The first that answers
  // with a usable URL wins.

  const CLIENTS = [
    {
      name: 'TVHTML5_SIMPLY_EMBEDDED_PLAYER',
      id: 85,
      version: '2.0',
      screen: 'EMBED',
      embed: true,
      // Asked as nobody on purpose. This client is handed files precisely
      // because it is treated as an anonymous player; signing in is what makes
      // it start refusing.
      auth: false,
    },
    // The living-room client, asked as the user. It is not an embedded player
    // and is served files on its own terms, which is a different set of terms
    // from every entry above and below it.
    { name: 'TVHTML5', id: 7, version: '7.20250101.10.00', auth: true },
    { name: 'ANDROID_VR', id: 28, version: '1.65.10', android: true, auth: false },
    {
      name: 'WEB_EMBEDDED_PLAYER',
      id: 56,
      version: '1.20250101.00.00',
      screen: 'EMBED',
      embed: true,
      auth: true,
    },
    { name: 'MWEB', id: 2, version: '2.20250101.00.00', auth: true },
    { name: 'WEB_REMIX', id: 67, version: '1.20250101.01.00', auth: true },
  ];

  const config = () => (window.ytcfg && window.ytcfg.data_) || {};

  const cookie = (name) => {
    const found = document.cookie.match(new RegExp('(^|;\\s*)' + name + '=([^;]*)'));
    return found ? found[2] : null;
  };

  /// The signed-in header YouTube's own JavaScript sends.
  ///
  /// A SHA-1 over the timestamp, the SAPISID cookie and the origin. No secret
  /// beyond the cookie this page already holds, and it is what makes the request
  /// count as this user rather than as nobody — which is what reaches the videos
  /// a sign-in exists for.
  const authorization = async () => {
    const sapisid = cookie('SAPISID') || cookie('__Secure-3PAPISID');
    if (!sapisid) return null;
    const seconds = Math.floor(Date.now() / 1000);
    const digest = await crypto.subtle.digest(
      'SHA-1',
      new TextEncoder().encode(seconds + ' ' + sapisid + ' ' + location.origin),
    );
    const hex = [...new Uint8Array(digest)]
      .map((byte) => byte.toString(16).padStart(2, '0'))
      .join('');
    return 'SAPISIDHASH ' + seconds + '_' + hex;
  };

  const contextFor = (client) => {
    const cfg = config();
    const base = {
      clientName: client.name,
      clientVersion: client.version,
      hl: cfg.HL || 'en',
      gl: cfg.GL || 'US',
      visitorData: cfg.VISITOR_DATA,
    };
    if (client.screen) base.clientScreen = client.screen;
    if (client.android) {
      Object.assign(base, {
        osName: 'Android',
        osVersion: '12',
        androidSdkVersion: 32,
        deviceMake: 'Oculus',
        deviceModel: 'Quest 3',
      });
    }
    const context = { client: base };
    if (client.embed) context.thirdParty = { embedUrl: 'https://www.youtube.com/' };
    return context;
  };

  const askPlayer = async (client, videoId) => {
    const cfg = config();
    const headers = {
      'Content-Type': 'application/json',
      'X-YouTube-Client-Name': String(client.id),
      'X-YouTube-Client-Version': client.version,
    };
    if (cfg.VISITOR_DATA) headers['X-Goog-Visitor-Id'] = cfg.VISITOR_DATA;
    if (client.auth) {
      const header = await authorization();
      if (header) {
        headers.Authorization = header;
        headers['X-Origin'] = location.origin;
      }
    }

    const body = {
      context: contextFor(client),
      videoId,
      contentCheckOk: true,
      racyCheckOk: true,
      playbackContext: {
        contentPlaybackContext: {
          html5Preference: 'HTML5_PREF_WANTS',
          // Without the page's signature timestamp the embedded clients answer
          // with ciphered URLs, which is the problem this exists to avoid.
          signatureTimestamp: Number(cfg.STS) || undefined,
        },
      },
    };

    const key = cfg.INNERTUBE_API_KEY;
    const response = await fetch(
      '/youtubei/v1/player?prettyPrint=false' + (key ? '&key=' + key : ''),
      {
        method: 'POST',
        headers,
        credentials: client.auth ? 'include' : 'omit',
        body: JSON.stringify(body),
      },
    );
    if (!response.ok) throw new Error('HTTP ' + response.status);
    return response.json();
  };

  /// Asks every client and keeps every fetchable URL any of them gives.
  ///
  /// Not "first one that answers": a URL and a URL that serves bytes are
  /// different things. A client will happily hand over a link that googlevideo
  /// then refuses — the session it was issued to, the token it wants, or the
  /// client itself having fallen out of favour since — and stopping at the first
  /// answer means the ones that would have worked are never tried. They cost one
  /// small request each, so all of them are collected and the fetcher works
  /// down the list.
  ///
  /// Keeps a note of what every client said, because "none of them worked" is
  /// only worth reading when it says how each of them failed.
  const askAround = async (videoId) => {
    const tried = [];
    const collected = [];
    for (const client of CLIENTS) {
      try {
        const answer = await askPlayer(client, videoId);
        const usable = audioFormats(answer).filter((format) => format.url);
        if (usable.length) {
          for (const format of usable) {
            collected.push({ ...format, authed: client.auth, client: client.name });
          }
          tried.push(`${client.name}: ${usable.length} URLs`);
        } else {
          const status = (answer.playabilityStatus || {}).status || 'no status';
          tried.push(`${client.name}: ${status}, no URLs`);
        }
      } catch (error) {
        tried.push(`${client.name}: ${String(error.message || error)}`);
      }
    }
    return { formats: collected, client: collected.length ? 'players' : null, tried };
  };

  const describe = async () => {
    const response = playerResponse();
    if (!response || !response.videoDetails) {
      return { ok: false, reason: 'no-player', message: 'This page has no player on it yet.' };
    }

    const details = response.videoDetails;
    const status = (response.playabilityStatus || {}).status;
    if (status && status !== 'OK' && status !== 'LIVE_STREAM_OFFLINE') {
      return {
        ok: false,
        reason: 'unplayable',
        message: (response.playabilityStatus.reason) || 'YouTube will not play this video.',
      };
    }

    const micro = (response.microformat || {}).playerMicroformatRenderer || {};
    const publishDate = micro.publishDate || micro.uploadDate || '';
    const isMusic = location.hostname === 'music.youtube.com';

    // The page's own list first: when it carries URLs, nothing else is needed.
    // The page's own list belongs to the signed-in session it was rendered for.
    let formats = audioFormats(response).map((format) => ({
      ...format,
      authed: true,
      client: 'WEB',
    }));
    let source = 'page';
    let tried = [];
    if (!formats.some((format) => format.url) && details.videoId) {
      const again = await askAround(details.videoId);
      tried = again.tried;
      if (again.formats.length) {
        formats = again.formats;
        source = again.client;
      }
    }

    return {
      ok: true,
      meta: {
        videoId: details.videoId,
        title: details.title,
        // On YouTube Music the page states the artist outright; on
        // youtube.com the channel is a hint the app's title parser weighs
        // against the video title.
        artist: isMusic ? details.author : null,
        channel: details.author,
        album: isMusic ? (micro.ownerChannelName || null) : null,
        durationMs: Number(details.lengthSeconds || 0) * 1000,
        artworkUrl: biggestThumbnail(details),
        year: publishDate ? Number(publishDate.slice(0, 4)) || null : null,
        isLive: Boolean(details.isLive || details.isLiveContent && !details.lengthSeconds),
      },
      formats,
      formatSource: source,
      tried,
      captured: Object.fromEntries(captured),
      proofToken,
      // Everything the worker needs to ask YouTube on its own account. It can
      // set headers this page cannot — a User-Agent above all — but it cannot
      // read the page's configuration, and a player request without the right
      // visitor id is answered for somebody else's session.
      config: {
        visitorData: config().VISITOR_DATA || null,
        apiKey: config().INNERTUBE_API_KEY || null,
        signatureTimestamp: Number(config().STS) || null,
        gl: config().GL || 'US',
        hl: config().HL || 'en',
      },
    };
  };

  /// YouTube writes base64url without padding; the app decodes plain base64.
  const toStandardBase64 = (value) => {
    const swapped = value.replace(/-/g, '+').replace(/_/g, '/');
    return swapped + '='.repeat((4 - (swapped.length % 4)) % 4);
  };

  /// Everything XPlay needs to fetch one video's audio for itself.
  ///
  /// The playback URL and the ustreamer config are minted per video and come
  /// from the web client's player response, which only answers properly from a
  /// page YouTube has attested — asking for it from the app is answered "Video
  /// unavailable" no matter what the app carries. The streamer context is the
  /// session's, captured above. All three are sent together because none of
  /// them works with another session's other two.
  const playbackSessionFor = async (videoId) => {
    if (!streamerContext) {
      return {
        ok: false,
        reason: 'no-context',
        message:
          'This tab has not played anything yet, so there is no playback ' +
          'session to lend. Press play on any video once.',
      };
    }

    const cfg = config();
    const headers = { 'Content-Type': 'application/json' };
    if (cfg.VISITOR_DATA) headers['X-Goog-Visitor-Id'] = cfg.VISITOR_DATA;

    const response = await fetch(
      '/youtubei/v1/player?prettyPrint=false' +
        (cfg.INNERTUBE_API_KEY ? '&key=' + cfg.INNERTUBE_API_KEY : ''),
      {
        method: 'POST',
        headers,
        credentials: 'include',
        body: JSON.stringify({
          context: {
            client: {
              clientName: 'WEB',
              clientVersion: cfg.INNERTUBE_CLIENT_VERSION || '2.20260819.01.00',
              hl: cfg.HL || 'en',
              gl: cfg.GL || 'US',
              visitorData: cfg.VISITOR_DATA,
            },
          },
          videoId,
          contentCheckOk: true,
          racyCheckOk: true,
          playbackContext: {
            contentPlaybackContext: {
              html5Preference: 'HTML5_PREF_WANTS',
              signatureTimestamp: Number(cfg.STS) || undefined,
            },
          },
        }),
      },
    );
    if (!response.ok) throw new Error('player answered HTTP ' + response.status);

    const answer = await response.json();
    const streaming = answer.streamingData || {};
    const playbackUrl = streaming.serverAbrStreamingUrl;
    const ustreamer =
      ((answer.playerConfig || {}).mediaCommonConfig || {})
        .mediaUstreamerRequestConfig || {};
    const blob = ustreamer.videoPlaybackUstreamerConfig;

    if (!playbackUrl || !blob) {
      const status = (answer.playabilityStatus || {}).status || 'no status';
      return {
        ok: false,
        reason: 'no-session',
        message:
          'YouTube did not offer a playback session for ' +
          videoId +
          ' (' +
          status +
          ').',
      };
    }

    return {
      ok: true,
      session: {
        videoId,
        playbackUrl,
        ustreamerConfig: toStandardBase64(blob),
        streamerContext,
      },
    };
  };

  window.addEventListener('message', (event) => {
    if (event.source !== window) return;
    const data = event.data;
    if (!data || data.channel !== CHANNEL || data.direction !== 'session') return;

    playbackSessionFor(String(data.videoId || ''))
      .catch((error) => ({
        ok: false,
        reason: 'failed',
        message: String((error && error.message) || error),
      }))
      .then((answer) =>
        window.postMessage(
          {
            channel: CHANNEL,
            direction: 'sessionAnswer',
            id: data.id,
            answer,
          },
          location.origin,
        ),
      );
  });

  window.addEventListener('message', (event) => {
    if (event.source !== window) return;
    const data = event.data;
    if (!data || data.channel !== CHANNEL || data.direction !== 'ask') return;

    describe()
      .catch((error) => ({
        ok: false,
        reason: 'failed',
        message: String(error.message || error),
      }))
      .then((answer) =>
        window.postMessage(
          { channel: CHANNEL, direction: 'answer', id: data.id, answer },
          location.origin,
        ),
      );
  });
})();
