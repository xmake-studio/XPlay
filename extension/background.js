// Everything slow: fetching the audio and handing it to XPlay.
//
// This runs in the extension's service worker rather than in the page, for two
// reasons. A cross-origin fetch to googlevideo.com is only permitted from here,
// under the host permission in the manifest — from a content script the browser
// applies the page's CORS rules and refuses it. And a transfer started here
// survives the user navigating away, which one started in a content script does
// not: YouTube tears the script down on every navigation.
//
// The bytes are fetched by this browser, with this browser's session. That is
// the entire point of the extension: the app is refused for reasons that have
// nothing to do with the app, and the browser sitting next to it is not.

const CHUNK = 8 * 1024 * 1024;
const DEFAULT_PORT = 47713;

/** Videos being fetched right now, so a second click does nothing. */
const inFlight = new Set();

/// Where a transfer got to when it broke.
///
/// The button has one word of room and a tooltip, and "Failed" on its own sends
/// the user hunting through a service worker console. Every throw below is
/// tagged with the step it happened in, and every step is logged, so the answer
/// to "which part of this is refusing" is on the button itself.
let stage = 'idle';
const at = (name) => {
  stage = name;
  console.info('[XPlay]', name);
};

const stored = () =>
  new Promise((resolve) =>
    chrome.storage.local.get({ port: DEFAULT_PORT, token: '' }, resolve),
  );

const appUrl = (port, path) => `http://127.0.0.1:${port}${path}`;

/// One request to the app, with the pairing token attached.
async function callApp(config, path, { method = 'GET', body, contentType } = {}) {
  const headers = { 'X-XPlay-Token': config.token };
  if (contentType) headers['Content-Type'] = contentType;

  let response;
  try {
    response = await fetch(appUrl(config.port, path), { method, headers, body });
  } catch (error) {
    throw new Error(
      `XPlay is not answering on port ${config.port}. Is the app running?`,
    );
  }

  const text = await response.text();
  let parsed = {};
  try {
    parsed = text ? JSON.parse(text) : {};
  } catch {
    throw new Error('XPlay answered with something unreadable.');
  }
  if (!response.ok) {
    throw new Error(parsed.message || `XPlay refused the request (${response.status}).`);
  }
  return parsed;
}


// ------------------------------------------------------------ what the tab did
//
// The page hooks `fetch` and `XMLHttpRequest`, which catches the player's own
// media requests — unless it makes them from a worker, which the current one
// does, and then the page sees nothing. This does: `webRequest` reports every
// request a tab makes whoever made it, so the URLs the player really used, and
// the proof-of-origin token in them, are visible here even when they are
// invisible in the page.
//
// The token is the reason this matters. googlevideo refuses a media URL without
// one for most clients, it is minted by YouTube's attestation code, and an
// extension cannot run that code. The copy the page obtained for itself is the
// only one there is.

/** Per tab: the proof token seen, and audio URLs by itag. */
const watched = new Map();

const watchFor = (tabId) => {
  let entry = watched.get(tabId);
  if (!entry) {
    entry = { proofToken: null, urls: {}, seen: 0, shapes: new Set() };
    watched.set(tabId, entry);
  }
  return entry;
};

if (chrome.webRequest) {
  chrome.webRequest.onBeforeRequest.addListener(
    (details) => {
      if (details.tabId < 0) return;
      let url;
      try {
        url = new URL(details.url);
      } catch {
        return;
      }
      const entry = watchFor(details.tabId);
      const token = url.searchParams.get('pot');
      if (token) entry.proofToken = token;

      // What the player's own requests look like is the fact that decides what
      // is possible here at all. A GET with a `pot` means the token is
      // obtainable and everything else is detail; a POST with `sabr=1` means
      // the player is not fetching files and no amount of URL juggling will
      // make it do so.
      entry.seen += 1;
      entry.shapes.add(
        [
          details.method,
          url.searchParams.get('sabr') ? 'sabr' : 'plain',
          token ? 'pot' : 'no-pot',
          url.searchParams.get('mime') || 'no-mime',
        ].join('/'),
      );

      const itag = url.searchParams.get('itag');
      const mime = url.searchParams.get('mime') || '';
      if (itag && mime.startsWith('audio')) {
        for (const parameter of ['range', 'rn', 'rbuf', 'ump', 'srfvp']) {
          url.searchParams.delete(parameter);
        }
        entry.urls[itag] = url.toString();
      }
    },
    { urls: ['https://*.googlevideo.com/videoplayback*'] },
  );
}

chrome.tabs.onRemoved.addListener((tabId) => watched.delete(tabId));

// ------------------------------------------------------ pretending to be a TV
//
// A media URL carries the client it was issued for in its `c=` parameter, and
// googlevideo checks the request's User-Agent against it: a TV client's URL
// fetched by something announcing itself as desktop Chrome is refused with the
// same 403 as a URL with no token at all. `fetch` is not allowed to set a
// User-Agent — it is a forbidden header — so the header is rewritten on the way
// out by a declarative rule instead.
//
// The rules match a marker in the query string rather than the host, so they
// touch only the requests this extension deliberately marks and nothing else
// the browser does. googlevideo ignores query parameters it does not know.

const AGENTS = {
  android:
    'com.google.android.apps.youtube.vr.oculus/1.60.19 (Linux; U; Android 12; GB) gzip',
  tv: 'Mozilla/5.0 (ChromiumStylePlatform) Cobalt/25.master.0-qa (unlike Gecko) v8/8.8.278.8-jit gles Starboard/17',
};

const UA_MARKER = 'xplayua';

async function installAgentRules() {
  if (!chrome.declarativeNetRequest) return;
  const rules = Object.entries(AGENTS).map(([name, value], index) => ({
    id: index + 1,
    priority: 1,
    condition: {
      urlFilter: `${UA_MARKER}=${name}`,
      resourceTypes: ['xmlhttprequest', 'other'],
    },
    action: {
      type: 'modifyHeaders',
      requestHeaders: [{ header: 'user-agent', operation: 'set', value }],
    },
  }));
  try {
    await chrome.declarativeNetRequest.updateSessionRules({
      removeRuleIds: rules.map((rule) => rule.id),
      addRules: rules,
    });
  } catch (error) {
    console.warn('[XPlay] could not install the User-Agent rules', error);
  }
}

installAgentRules();

/// Which User-Agent a URL issued to [client] has to be fetched with.
function agentFor(client) {
  const name = String(client || '');
  if (name.startsWith('ANDROID') || name.startsWith('IOS')) return 'android';
  if (name.startsWith('TVHTML5')) return 'tv';
  return null;
}


// ------------------------------------------------- asking as something else
//
// The clients the page can ask are all browsers, and googlevideo refuses a
// browser client's media URL unless it carries a proof-of-origin token — minted
// by YouTube's attestation code, which an extension may not run. The clients
// that are served without one are not browsers, and they are recognised by
// their User-Agent: a request announcing desktop Chrome while calling itself a
// Quest headset is answered with nothing usable.
//
// A page cannot set a User-Agent and neither can `fetch`. The worker can, by
// marking its own request and letting the declarative rule above rewrite the
// header on the way out — which is why these two live here rather than beside
// the others in page.js.

const NATIVE_CLIENTS = [
  {
    name: 'ANDROID_VR',
    id: 28,
    version: '1.60.19',
    agent: 'android',
    client: {
      clientName: 'ANDROID_VR',
      clientVersion: '1.60.19',
      deviceMake: 'Oculus',
      deviceModel: 'Quest 3',
      osName: 'Android',
      osVersion: '12',
      androidSdkVersion: 32,
    },
  },
  {
    name: 'TVHTML5',
    id: 7,
    version: '7.20250101.10.00',
    agent: 'tv',
    client: { clientName: 'TVHTML5', clientVersion: '7.20250101.10.00' },
  },
];

async function askNative(client, videoId, config) {
  const url =
    'https://www.youtube.com/youtubei/v1/player?prettyPrint=false' +
    `&${UA_MARKER}=${client.agent}` +
    (config.apiKey ? `&key=${config.apiKey}` : '');

  const response = await fetch(url, {
    method: 'POST',
    // Asked as nobody. These clients are served files because they are treated
    // as anonymous players; a cookie is what makes them start refusing.
    credentials: 'omit',
    headers: {
      'Content-Type': 'application/json',
      'X-YouTube-Client-Name': String(client.id),
      'X-YouTube-Client-Version': client.version,
      ...(config.visitorData ? { 'X-Goog-Visitor-Id': config.visitorData } : {}),
    },
    body: JSON.stringify({
      context: {
        client: {
          ...client.client,
          hl: config.hl || 'en',
          gl: config.gl || 'US',
          visitorData: config.visitorData || undefined,
        },
      },
      videoId,
      contentCheckOk: true,
      racyCheckOk: true,
    }),
  });
  if (!response.ok) throw new Error(`HTTP ${response.status}`);

  const answer = await response.json();
  const streaming = answer.streamingData || {};
  const all = [
    ...(streaming.adaptiveFormats || []),
    ...(streaming.formats || []),
  ];
  const audio = all
    .filter((format) => (format.mimeType || '').startsWith('audio/') && format.url)
    .map((format) => ({
      itag: format.itag,
      mimeType: format.mimeType,
      bitrate: format.averageBitrate || format.bitrate || 0,
      contentLength: Number(format.contentLength || 0) || null,
      sampleRate: Number(format.audioSampleRate || 0) || null,
      channels: format.audioChannels || null,
      url: format.url,
      authed: false,
      client: client.name,
    }));
  if (!audio.length) {
    throw new Error((answer.playabilityStatus || {}).status || 'no URLs');
  }
  return audio;
}

/// Asks every non-browser client, and reports what each of them said.
async function askNatives(videoId, config, notes) {
  const collected = [];
  for (const client of NATIVE_CLIENTS) {
    try {
      const formats = await askNative(client, videoId, config || {});
      collected.push(...formats);
      notes.push(`${client.name}: ${formats.length} URLs`);
    } catch (error) {
      notes.push(`${client.name}: ${String(error.message || error)}`);
    }
  }
  return collected;
}

// ------------------------------------------------------------------- formats

/// Picks the audio stream to fetch.
///
/// Opus first, then anything else. XPlay stores what it is given without
/// re-encoding, and YouTube's Opus at 160 kbps is both the best thing on offer
/// and about half the size of the AAC alternative — so preferring it is not a
/// tie-break, it is the whole quality setting.
///
/// Within a codec the choice is the highest bitrate that does not exceed what
/// the app asked for, or the lowest available when everything exceeds it. That
/// mirrors what the app's own downloader does, so a track fetched this way is
/// the same file the queue would have produced.
function chooseFormat(formats, preferredKbps) {
  const usable = formats.filter((format) => format.url || format.ciphered);
  if (!usable.length) return null;

  const rank = (format) => ((format.mimeType || '').includes('opus') ? 0 : 1);
  const sorted = [...usable].sort(
    (a, b) => rank(a) - rank(b) || b.bitrate - a.bitrate,
  );

  const ceiling = preferredKbps * 1000 * 1.15;
  const family = sorted.filter((format) => rank(format) === rank(sorted[0]));
  const within = family.filter((format) => format.bitrate <= ceiling);
  return within.length ? within[0] : family[family.length - 1];
}

/// Every URL worth trying for [format], best first.
///
/// More than one, because the first choice is not reliably the one that works.
/// A stream's own URL is the obvious candidate, but YouTube increasingly hands
/// the web player streams it will only serve through its segmented player
/// protocol — those answer a plain ranged GET with something that is not a file.
/// The URLs the player itself fetched, which page.js captured, are known to
/// serve real bytes, so they are kept as fallbacks rather than as a last resort
/// for ciphered streams only.
///
/// The itag rides along so the caller can correct the format details when a
/// fallback for a different stream is the one that answers.
function candidateUrls(format, formats, captured) {
  const seen = new Set();
  const list = [];
  const add = (url, itag, authed, client) => {
    if (!url || seen.has(url)) return;
    seen.add(url);
    list.push({ url, itag: String(itag), authed, client });
  };

  // The chosen stream first, then the same stream as any other client offered
  // it, then every other audio stream, then whatever the page's own player
  // fetched. Ordered by how likely each is to be the file wanted, and taken
  // together because which of them googlevideo will actually serve is not
  // knowable until it is asked.
  add(format.url, format.itag, format.authed !== false, format.client);
  for (const other of formats) {
    if (String(other.itag) === String(format.itag)) {
      add(other.url, other.itag, other.authed !== false, other.client);
    }
  }
  for (const other of formats) {
    add(other.url, other.itag, other.authed !== false, other.client);
  }

  // Captured URLs are the player's own, so they belong to the signed-in
  // session and to a browser, whatever the format list said.
  add(captured[String(format.itag)], format.itag, true, 'WEB');
  for (const [itag, url] of Object.entries(captured)) add(url, itag, true, 'WEB');
  return list;
}

/// The ways one candidate URL is worth asking for, best first.
///
/// A 403 from googlevideo for a URL it has just handed out is nearly always one
/// of two mismatches, and neither is visible in the URL. The first is the
/// session: bytes for a URL obtained anonymously are refused when the request
/// carries cookies, and bytes for a URL obtained as the user are refused when it
/// does not. The second is the proof-of-origin token, which the media servers
/// increasingly insist on and which only the page can mint.
///
/// Both are cheap to try and impossible to predict, so the first slice tries
/// each combination and everything after it uses whichever answered.
function variantsOf(candidate, proofToken) {
  const modes = candidate.authed ? ['include', 'omit'] : ['omit', 'include'];
  const agent = agentFor(candidate.client);

  const shapes = [];
  const shape = (token, marked) => {
    let url;
    try {
      url = new URL(candidate.url);
    } catch {
      return;
    }
    if (token && !url.searchParams.get('pot')) url.searchParams.set('pot', token);
    if (marked) url.searchParams.set(UA_MARKER, agent);
    shapes.push({
      url: url.toString(),
      note: (token ? ', with the page token' : '') + (marked ? `, as ${agent}` : ''),
    });
  };

  // The most likely shape first: the token the page holds, and the User-Agent
  // the URL's own client implies.
  if (agent) shape(proofToken, true);
  shape(proofToken, false);
  if (proofToken) {
    if (agent) shape(null, true);
    shape(null, false);
  }

  const variants = [];
  for (const one of shapes) {
    for (const credentials of modes) {
      variants.push({
        url: one.url,
        credentials,
        label:
          `itag ${candidate.itag} via ${candidate.client || 'page'} (` +
          (credentials === 'include' ? 'signed in' : 'anonymous') +
          one.note +
          ')',
      });
    }
  }
  return variants;
}

/// The file extension the bytes should be stored under.
///
/// XPlay never re-encodes, so this is a statement about what arrived rather
/// than a preference: the container has to match the file or the library
/// records a name nothing can open.
const containerOf = (format) => {
  const mime = format.mimeType || '';
  if (mime.includes('webm')) return 'webm';
  if (mime.includes('mp4')) return 'm4a';
  if (mime.includes('ogg')) return 'ogg';
  if (mime.includes('mpeg')) return 'mp3';
  return 'webm';
};

const codecOf = (format) => {
  const mime = (format.mimeType || '').toLowerCase();
  if (mime.includes('opus')) return 'opus';
  if (mime.includes('mp4a') || mime.includes('aac')) return 'aac';
  if (mime.includes('vorbis')) return 'vorbis';
  if (mime.includes('mpeg')) return 'mp3';
  return 'opus';
};

// ------------------------------------------------------------------ fetching

const withRange = (url, start, end) => {
  const ranged = new URL(url);
  ranged.searchParams.set('range', `${start}-${end}`);
  return ranged.toString();
};

/// Fetches the whole stream, a slice at a time, reporting progress.
///
/// Ranges go in the query string rather than in a `Range` header because that
/// is how YouTube's own player asks, and it is the form the media servers
/// answer consistently — a header range is honoured on some hosts and quietly
/// ignored on others, which produces a file that looks complete and is the
/// first megabyte repeated.
async function fetchStream(candidates, expected, proofToken, onProgress) {
  const parts = [];
  let start = 0;
  let total = expected || null;

  // Settled after the first slice comes back as audio. Until then a refusal is
  // a reason to try the next candidate rather than to give up: the streams a
  // page offers and the streams its player actually fetched are different
  // lists, and only the second is known to serve files.
  let chosen = null;
  const problems = [];

  while (true) {
    if (!chosen) {
      const attempt = await firstThatServes(candidates, start, problems, proofToken);
      if (!attempt) {
        // Every URL, in every shape, was refused. The list is long enough to be
        // unreadable in a tooltip, so the message carries the first few and the
        // console carries all of them.
        console.error('[XPlay] every attempt refused:', problems);
        const head = problems.slice(0, 3).join(' ');
        const rest =
          problems.length > 3 ? ` (+${problems.length - 3} more)` : '';
        throw new Error(
          `No stream on this page would serve its bytes. ${head}${rest}`,
        );
      }
      chosen = attempt.candidate;
      if (!total && attempt.total) total = attempt.total;
      parts.push(attempt.buffer);
      start += attempt.buffer.byteLength;
      if (onProgress && total) {
        onProgress(Math.min(99, Math.round((start / total) * 100)));
      }
      if (total && start >= total) break;
      if (!total && attempt.buffer.byteLength < CHUNK) break;
      continue;
    }
    const url = chosen.url;
    const end = total ? Math.min(start + CHUNK, total) - 1 : start + CHUNK - 1;
    let response;
    try {
      response = await fetch(withRange(url, start, end), {
        credentials: chosen.credentials,
      });
    } catch (error) {
      throw new Error(
        `The browser could not reach YouTube's media host (${String(
          error.message || error,
        )}).`,
      );
    }

    if (response.status === 403 || response.status === 401) {
      throw new Error(
        'YouTube stopped serving this link. Reload the page and try again.',
      );
    }
    if (!response.ok && response.status !== 206) {
      throw new Error(`YouTube answered ${response.status} for the audio.`);
    }

    // A stream YouTube has decided to serve only through its own player
    // protocol comes back as something that is not audio at all. Writing those
    // bytes to disk would produce a file nothing can play, so it stops here
    // with something the user can act on.
    const type = response.headers.get('content-type') || '(none)';
    if (!type.startsWith('audio/') && !type.startsWith('video/')) {
      throw new Error(
        `YouTube answered with ${type} rather than audio — that is its own ` +
          'player protocol, not a file. Pressing play once and clicking again ' +
          'usually fixes it.',
      );
    }

    if (!total) {
      const range = response.headers.get('content-range') || '';
      const slash = range.indexOf('/');
      if (slash !== -1) total = Number(range.slice(slash + 1)) || null;
    }

    const buffer = await response.arrayBuffer();
    if (buffer.byteLength === 0) break;
    parts.push(buffer);
    start += buffer.byteLength;

    if (onProgress && total) {
      onProgress(Math.min(99, Math.round((start / total) * 100)));
    }

    if (total && start >= total) break;
    // No total to compare against: a short answer is the end of the stream.
    if (!total && buffer.byteLength < CHUNK) break;
  }

  if (!parts.length) throw new Error('YouTube sent no audio for this video.');
  return { parts, itag: chosen.itag };
}

/// Tries each candidate for one slice and returns the first that serves audio.
///
/// Records why every other one was refused, because "none of them worked" is
/// only actionable when it says what each of them said.
async function firstThatServes(candidates, start, problems, proofToken) {
  for (const candidate of candidates) {
    for (const variant of variantsOf(candidate, proofToken)) {
      const end = start + CHUNK - 1;
      let response;
      try {
        response = await fetch(withRange(variant.url, start, end), {
          credentials: variant.credentials,
        });
      } catch (error) {
        problems.push(`${variant.label}: unreachable.`);
        continue;
      }

      if (!response.ok && response.status !== 206) {
        const detail = await response.text().catch(() => '');
        problems.push(
          `${variant.label}: HTTP ${response.status}` +
            (detail ? ` — ${detail.slice(0, 120).replace(/\s+/g, ' ')}` : '') +
            '.',
        );
        continue;
      }

      const type = response.headers.get('content-type') || '(none)';
      if (!type.startsWith('audio/') && !type.startsWith('video/')) {
        problems.push(`${variant.label}: answered ${type}.`);
        continue;
      }

      const range = response.headers.get('content-range') || '';
      const slash = range.indexOf('/');
      const total = slash === -1 ? null : Number(range.slice(slash + 1)) || null;

      const buffer = await response.arrayBuffer();
      if (buffer.byteLength === 0) {
        problems.push(`${variant.label}: sent nothing.`);
        continue;
      }

      console.info('[XPlay] fetching', variant.label, type);
      return {
        candidate: {
          itag: candidate.itag,
          url: variant.url,
          credentials: variant.credentials,
        },
        buffer,
        total,
      };
    }
  }
  return null;
}

// --------------------------------------------------------------------- saving

function report(tabId, message) {
  if (tabId == null) return;
  chrome.tabs.sendMessage(tabId, message, () => void chrome.runtime.lastError);
}

async function save(
  { meta, formats, captured, formatSource, tried, proofToken, page, force },
  tabId,
) {
  const config = await stored();
  if (!config.token) {
    return {
      ok: false,
      reason: 'unpaired',
      message:
        'This extension has no token yet. Open its options and paste the one ' +
        'from XPlay -> Settings -> Browser extension.',
    };
  }
  if (inFlight.has(meta.videoId)) {
    return { ok: true, alreadyRunning: true };
  }
  inFlight.add(meta.videoId);

  try {
    // Whatever the page saw, plus whatever the tab was seen doing from a worker
    // the page cannot hook.
    const seen = tabId == null ? null : watched.get(tabId);
    const allCaptured = { ...(seen ? seen.urls : {}), ...(captured || {}) };
    const token = proofToken || (seen ? seen.proofToken : null);
    console.info(
      '[XPlay] clients:',
      (tried || []).join(' | ') || 'not asked',
      '| proof token:',
      token ? 'yes' : 'none',
      '| captured URLs:',
      Object.keys(allCaptured).join(',') || 'none',
    );

    at('greeting the app');
    const hello = await callApp(config, '/hello');
    if (!hello.paired) {
      throw new Error('XPlay does not recognise this token. Copy it again.');
    }

    at('choosing a stream');

    // The worker's own clients are asked whenever nothing the page could reach
    // came back with a URL that is worth anything without a token — which, on a
    // page served the segmented protocol, is every time.
    const notes = [...(tried || [])];
    let all = formats || [];
    if (!all.some((format) => format.url && agentFor(format.client))) {
      all = [...all, ...(await askNatives(meta.videoId, page, notes))];
    }

    // Written into the failures below rather than only logged. Chrome's
    // extension page shows a card of *errors*, which is where anybody debugging
    // this actually looks, and an `info` line explaining the error is invisible
    // there — so the explanation travels with the error instead.
    const withUrls = all.filter((one) => one.url);
    const sample = withUrls[0];
    let parameters = 'none';
    if (sample) {
      try {
        parameters = [...new URL(sample.url).searchParams.keys()].join(',');
      } catch {
        parameters = 'unparseable';
      }
    }
    const player = seen
      ? `Player made ${seen.seen} media request(s): ${[...seen.shapes].join(' ')}.`
      : 'Saw no media request from the player.';

    const diagnosis =
      `${player} ` +
      `Clients: ${notes.join('; ') || 'not asked'}. ` +
      `Streams: ${
        all
          .map((one) => `${one.itag}/${one.client}${one.url ? '' : '(no url)'}`)
          .join(' ') || 'none'
      }. ` +
      `URL parameters: ${parameters}.`;
    console.info('[XPlay]', diagnosis);

    const preferredKbps = hello.preferredKbps || 160;
    const chosen = chooseFormat(all, preferredKbps);
    if (!chosen) {
      throw new Error(
        (all.length === 0
          ? 'The player handed over no stream list at all.'
          : `YouTube gave this session ${all.length} audio streams and a URL ` +
            'for none of them — it is serving the page through its own player ' +
            'protocol.') + ` ${diagnosis}`,
      );
    }
    console.info('[XPlay] chose itag', chosen.itag, chosen.mimeType, chosen.bitrate);

    const candidates = candidateUrls(chosen, all, allCaptured);
    if (!candidates.length) {
      throw new Error(
        'This video hands out its audio in a locked form and the player has ' +
          'not resolved it yet. Press play for a second, then click again.',
      );
    }

    let format = chosen;
    at('offering it to XPlay');
    const offer = await callApp(config, '/offer', {
      method: 'POST',
      contentType: 'application/json',
      body: JSON.stringify({
        ...meta,
        force: Boolean(force),
        container: containerOf(format),
        codec: codecOf(format),
        bitrateKbps: Math.round((format.bitrate || 0) / 1000) || null,
        sampleRate: format.sampleRate,
        channels: format.channels,
        sizeBytes: format.contentLength,
      }),
    });

    if (!offer.needsAudio) {
      report(tabId, { type: 'xplay.progress', videoId: meta.videoId, phase: 'known' });
      return { ok: true, alreadyInLibrary: true };
    }

    report(tabId, {
      type: 'xplay.progress',
      videoId: meta.videoId,
      phase: 'fetching',
      percent: 0,
    });

    at('fetching the audio from YouTube');
    let fetched;
    try {
      fetched = await fetchStream(
        candidates,
        format.contentLength,
        token,
        (percent) =>
          report(tabId, {
            type: 'xplay.progress',
            videoId: meta.videoId,
            phase: 'fetching',
            percent,
          }),
      );
    } catch (error) {
      // The app is holding a reservation and a place to write; tell it to let
      // go rather than leaving a partial file behind for its sweep to find.
      await callApp(config, `/cancel/${offer.uploadId}`, { method: 'POST' }).catch(
        () => {},
      );
      throw new Error(`${String(error.message || error)} — ${diagnosis}`);
    }

    // Whichever stream answered is the one on disk, and it need not be the one
    // the offer described. Correcting the details here is what stops the
    // library recording a bitrate and a container the file does not have.
    const served = all.find((one) => String(one.itag) === fetched.itag);
    if (served) format = served;

    report(tabId, {
      type: 'xplay.progress',
      videoId: meta.videoId,
      phase: 'uploading',
    });

    at('handing the bytes to XPlay');
    const corrections = new URLSearchParams({
      container: containerOf(format),
      codec: codecOf(format),
      bitrateKbps: String(Math.round((format.bitrate || 0) / 1000) || ''),
      sampleRate: String(format.sampleRate || ''),
      channels: String(format.channels || ''),
    });

    const committed = await callApp(config, `/audio/${offer.uploadId}?${corrections}`, {
      method: 'POST',
      contentType: `audio/${containerOf(format)}`,
      body: new Blob(fetched.parts),
    });

    report(tabId, {
      type: 'xplay.progress',
      videoId: meta.videoId,
      phase: 'done',
      message: `${committed.artist} — ${committed.title} is in XPlay.`,
    });
    return { ok: true, trackId: committed.trackId };
  } catch (error) {
    const message = `${String(error.message || error)} (while ${stage})`;
    console.error('[XPlay] failed while', stage, error);
    report(tabId, {
      type: 'xplay.progress',
      videoId: meta.videoId,
      phase: 'failed',
      message,
    });
    return { ok: false, message };
  } finally {
    inFlight.delete(meta.videoId);
  }
}

async function status(videoId) {
  const config = await stored();
  if (!config.token) {
    return { ok: false, reason: 'unpaired', message: 'Paste XPlay\'s token into the options first.' };
  }
  try {
    const reply = await callApp(
      config,
      `/library?videoId=${encodeURIComponent(videoId)}`,
    );
    return { ok: true, ...reply };
  } catch (error) {
    return { ok: false, reason: 'unreachable', message: String(error.message || error) };
  }
}

/// Checks a port and token without changing anything, for the options page.
async function test(config) {
  try {
    const reply = await callApp(config, '/hello');
    if (!reply.paired) {
      return { ok: false, message: `Found ${reply.device || 'XPlay'}, but it does not accept this token.` };
    }
    return { ok: true, message: `Paired with ${reply.device || 'XPlay'}.` };
  } catch (error) {
    return { ok: false, message: String(error.message || error) };
  }
}

chrome.runtime.onMessage.addListener((message, sender, respond) => {
  if (!message || typeof message.type !== 'string') return false;
  const tabId = sender.tab ? sender.tab.id : null;

  switch (message.type) {
    case 'xplay.save':
      save(message, tabId).then(respond);
      return true;
    case 'xplay.status':
      status(message.videoId).then(respond);
      return true;
    case 'xplay.test':
      test(message.config).then(respond);
      return true;
    default:
      return false;
  }
});

chrome.action.onClicked.addListener(() => chrome.runtime.openOptionsPage());
