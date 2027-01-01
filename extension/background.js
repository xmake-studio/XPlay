// The extension's worker: the only part that talks to XPlay.
//
// Four jobs.
//
// Pairing. XPlay listens on loopback and refuses anything without its token.
// The worker asks for the token itself, once: XPlay hands it straight to this
// extension (it knows its id), or asks you in the app first if the extension
// was loaded under another id. Nothing to copy and paste.
//
// Saving. The button collects a video's audio in its tab and streams it here in
// pieces; this hands it to XPlay in one request.
//
// Fetching for the queue. When XPlay cannot download a YouTube video itself —
// a VPN exit YouTube refuses is the usual reason — it lists the video at
// `/jobs`. This opens a background YouTube tab, has it collect the audio the
// same way the button does, and hands the file over. One tab serves the whole
// queue, one video after another, and closes when the queue is empty.

// Searching for the queue. When YouTube refuses XPlay's searches too, they are
// listed at `/searches`. This reads YouTube's results page and hands back the
// videos on it; no tab is opened.

const DEFAULT_PORT = 47713;

// --------------------------------------------------------------------- config

const config = () =>
  new Promise((resolve) =>
    chrome.storage.local.get({ port: DEFAULT_PORT, token: '' }, (saved) =>
      resolve({ port: Number(saved.port) || DEFAULT_PORT, token: saved.token || '' }),
    ),
  );

const remember = (values) => new Promise((resolve) => chrome.storage.local.set(values, resolve));

class AppError extends Error {
  constructor(reason, message, status) {
    super(message);
    this.reason = reason;
    this.status = status;
  }
}

/** One request to XPlay. Throws an [AppError] saying what went wrong. */
async function callApp(path, { method = 'GET', json, body, query, settings } = {}) {
  const { port, token } = settings || (await config());
  const url = new URL(`http://127.0.0.1:${port}${path}`);
  for (const [key, value] of Object.entries(query || {})) {
    if (value !== null && value !== undefined && value !== '') url.searchParams.set(key, String(value));
  }
  const headers = {};
  if (token) headers['X-XPlay-Token'] = token;
  if (json !== undefined) headers['Content-Type'] = 'application/json';
  let response;
  try {
    response = await fetch(url, {
      method,
      headers,
      body: json !== undefined ? JSON.stringify(json) : body,
    });
  } catch {
    throw new AppError(
      'offline',
      `XPlay is not answering on port ${port}. Is it running, with the browser extension switched on in its settings?`,
    );
  }
  const text = await response.text();
  let data = {};
  try {
    data = text ? JSON.parse(text) : {};
  } catch {
    data = { message: text };
  }
  if (response.status === 401) {
    throw new AppError('unpaired', 'Not connected to XPlay yet.', 401);
  }
  if (!response.ok) {
    throw new AppError('failed', data.message || `XPlay answered ${response.status}.`, response.status);
  }
  return data;
}

// -------------------------------------------------------------------- pairing

let pairing = null;

/**
 * Makes sure this extension holds a working token, asking XPlay for one if
 * not. Resolves to the settings to use; throws an [AppError] when XPlay is not
 * running or has not approved the extension yet.
 */
function ensurePaired() {
  if (!pairing) {
    pairing = pair().finally(() => {
      pairing = null;
    });
  }
  return pairing;
}

async function pair() {
  const settings = await config();
  const hello = await callApp('/hello', { settings });
  if (hello.paired) return settings;

  const asked = await callApp('/pair', {
    method: 'POST',
    json: { browser: browserName() },
    settings: { ...settings, token: '' },
  });
  if (asked.token) {
    await remember({ token: asked.token });
    return { ...settings, token: asked.token };
  }
  // XPlay wants the user to approve this extension. Waits a while for that,
  // so the first click on the button can still succeed.
  for (let i = 0; i < 60; i++) {
    await new Promise((resolve) => setTimeout(resolve, 2000));
    const state = await callApp(`/pair/${encodeURIComponent(asked.requestId)}`, {
      settings: { ...settings, token: '' },
    });
    if (state.token) {
      await remember({ token: state.token });
      return { ...settings, token: state.token };
    }
    if (state.denied) throw new AppError('unpaired', 'XPlay refused to connect to this browser.');
  }
  throw new AppError('pending', 'Open XPlay and allow this browser (Settings → Browser extension).');
}

function browserName() {
  const brands = (navigator.userAgentData && navigator.userAgentData.brands) || [];
  const named = brands.map((b) => b.brand).find((b) => !/Not.?A.?Brand|Chromium/i.test(b));
  return named || 'Chromium browser';
}

/** Runs [work] with paired settings, pairing again once if the token was refused. */
async function withApp(work) {
  let settings = await ensurePaired();
  try {
    return await work(settings);
  } catch (error) {
    if (!(error instanceof AppError) || error.reason !== 'unpaired') throw error;
    await remember({ token: '' });
    settings = await ensurePaired();
    return work(settings);
  }
}

// ------------------------------------------------------------- describing files

/** Container and codec from a mime type like `audio/webm; codecs="opus"`. */
function describeFormat(format) {
  const mime = (format && format.mimeType) || '';
  const container = /mp4/.test(mime) ? 'm4a' : /webm/.test(mime) ? 'webm' : 'webm';
  const codecs = (mime.match(/codecs="([^"]+)"/) || [])[1] || '';
  const codec = /opus/.test(codecs) ? 'opus' : /mp4a/.test(codecs) ? 'aac' : /vorbis/.test(codecs) ? 'vorbis' : container === 'm4a' ? 'aac' : 'opus';
  return {
    container,
    codec,
    bitrateKbps: format && format.bitrate ? Math.round(format.bitrate / 1000) : null,
    sampleRate: (format && format.sampleRate) || null,
    channels: (format && format.channels) || null,
    itag: (format && format.itag) || null,
  };
}

// ------------------------------------------------------------------- uploads

// Pieces of a file arrive from a tab over a port; once the last is in, the
// file goes to XPlay in one request.
chrome.runtime.onConnect.addListener((port) => {
  if (port.name !== 'xplay-upload') return;
  let begin = null;
  const pieces = [];
  let received = 0;
  uploads++;
  port.onDisconnect.addListener(() => {
    uploads--;
  });

  port.onMessage.addListener(async (message) => {
    if (message.kind === 'begin') {
      begin = message;
      return;
    }
    if (message.kind === 'piece') {
      const binary = atob(message.data);
      const bytes = new Uint8Array(binary.length);
      for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
      pieces.push(bytes);
      received += bytes.length;
      return;
    }
    if (message.kind !== 'end' || !begin) return;

    let result;
    try {
      if (received !== begin.size) {
        throw new Error(`Only ${received} of ${begin.size} bytes reached the extension.`);
      }
      const body = new Blob(pieces);
      const query = describeFormat(begin.format);
      const answer = await withApp((settings) =>
        begin.target.type === 'job'
          ? callApp(`/jobs/${encodeURIComponent(begin.target.jobId)}/audio`, {
              method: 'POST',
              body,
              query,
              settings,
            })
          : callApp(`/audio/${encodeURIComponent(begin.target.uploadId)}`, {
              method: 'POST',
              body,
              query,
              settings,
            }),
      );
      result = {
        ok: true,
        message: answer.split
          ? `Split into ${answer.split} tracks in XPlay.`
          : answer.artist && answer.title
            ? `${answer.artist} – ${answer.title} is in XPlay.`
            : 'Saved to XPlay.',
      };
    } catch (error) {
      result = { ok: false, message: String((error && error.message) || error) };
    }
    pieces.length = 0;
    try {
      port.postMessage({ kind: 'result', ...result });
    } catch {
      // The tab went away; the job's own reply path reports it.
    }
  });
});

// ------------------------------------------------------------ the queue's work

let worker = { tabId: null, idleSince: Date.now() };
let draining = false;

/** The title of the video being fetched for XPlay, or null. */
let working = null;

/** How long a tab is kept open with nothing to do. */
const WORKER_IDLE_MS = 60 * 1000;

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

const tabAlive = (tabId) =>
  new Promise((resolve) => {
    if (tabId === null) return resolve(false);
    chrome.tabs.get(tabId, () => resolve(!chrome.runtime.lastError));
  });

const messageTab = (tabId, message) =>
  new Promise((resolve) => {
    chrome.tabs.sendMessage(tabId, message, (answer) => {
      void chrome.runtime.lastError;
      resolve(answer || null);
    });
  });

/** A background YouTube tab ready to take work, opened on [videoId]. */
async function workerTab(videoId) {
  if (await tabAlive(worker.tabId)) {
    const ready = await messageTab(worker.tabId, { type: 'xplay.ping' });
    if (ready) return worker.tabId;
  }
  const tab = await chrome.tabs.create({
    url: `https://www.youtube.com/watch?v=${encodeURIComponent(videoId)}`,
    active: false,
  });
  worker.tabId = tab.id;
  for (let i = 0; i < 60; i++) {
    await sleep(500);
    if (await messageTab(tab.id, { type: 'xplay.ping' })) return tab.id;
  }
  throw new Error('The YouTube tab opened for XPlay never became ready.');
}

/** Works through everything XPlay's queue wants from the browser. */
async function drain() {
  if (draining) return;
  draining = true;
  try {
    for (;;) {
      let jobs;
      try {
        jobs = (await withApp((settings) => callApp('/jobs', { settings }))).jobs || [];
      } catch {
        return;
      }
      if (!jobs.length) {
        if (worker.tabId !== null && Date.now() - worker.idleSince > WORKER_IDLE_MS) {
          const tabId = worker.tabId;
          worker.tabId = null;
          chrome.tabs.remove(tabId, () => void chrome.runtime.lastError);
        }
        // Stays awake for a short while: a queue being worked through tends
        // to produce its next job within seconds.
        if (Date.now() - worker.idleSince > 25 * 1000) return;
        await sleep(3000);
        continue;
      }

      const job = jobs[0];
      working = job.title || job.videoId;
      let outcome;
      try {
        await callApp(`/jobs/${encodeURIComponent(job.id)}/progress`, {
          method: 'POST',
          json: { done: 0, total: 0 },
        });
        const tabId = await workerTab(job.videoId);
        outcome = await messageTab(tabId, { type: 'xplay.fetchJob', jobId: job.id, videoId: job.videoId });
        if (!outcome) outcome = { ok: false, message: 'The YouTube tab closed before it finished.' };
      } catch (error) {
        outcome = { ok: false, message: String((error && error.message) || error) };
      }
      if (!outcome.ok) {
        try {
          await callApp(`/jobs/${encodeURIComponent(job.id)}/failed`, {
            method: 'POST',
            json: { message: outcome.message },
          });
        } catch {
          // XPlay went away; it times the job out on its own.
        }
      }
      working = null;
      worker.idleSince = Date.now();
    }
  } finally {
    working = null;
    draining = false;
  }
}

// ---------------------------------------------------------------- searching

/** The videos in a YouTube results page, or null if it is not one. */
function videosInResults(html) {
  const start = html.search(/ytInitialData["'\]]*\s*=\s*\{/);
  if (start < 0) return null;
  const from = html.indexOf('{', start);
  const end = html.indexOf(';</script>', from);
  if (end < 0) return null;
  const videos = [];
  const walk = (node) => {
    if (!node || typeof node !== 'object') return;
    const video = node.videoRenderer;
    if (video && video.videoId) {
      const { videoId, title, ownerText, shortBylineText, lengthText, viewCountText } = video;
      videos.push({ videoId, title, ownerText, shortBylineText, lengthText, viewCountText });
    }
    for (const value of Object.values(node)) walk(value);
  };
  try {
    walk(JSON.parse(html.slice(from, end)));
  } catch {
    return null;
  }
  return videos;
}

async function searchYoutube(query) {
  const url = new URL('https://www.youtube.com/results');
  url.searchParams.set('search_query', query);
  url.searchParams.set('sp', 'EgIQAQ=='); // videos only
  let problem = 'YouTube did not show any results.';
  // Without the account first, which keeps the search out of its history.
  for (const credentials of ['omit', 'include']) {
    const response = await fetch(url, { credentials, signal: AbortSignal.timeout(15000) }).catch(() => null);
    if (!response || !response.ok) {
      problem = response ? `YouTube answered the search with ${response.status}.` : 'YouTube could not be reached.';
      continue;
    }
    const videos = videosInResults(await response.text());
    if (videos) return videos;
  }
  throw new Error(problem);
}

let searching = false;

/** Answers XPlay's searches. Apart from [drain], so a download does not hold them up. */
async function drainSearches() {
  if (searching) return;
  searching = true;
  let lastAt = Date.now();
  try {
    while (draining || Date.now() - lastAt < 25 * 1000) {
      let searches;
      try {
        searches = (await withApp((settings) => callApp('/searches', { settings }))).searches || [];
      } catch {
        return; // not running, or older than this
      }
      for (const { id, query } of searches) {
        let json;
        try {
          json = { videos: await searchYoutube(query) };
        } catch (error) {
          json = { message: String((error && error.message) || error) };
        }
        await callApp(`/searches/${encodeURIComponent(id)}`, { method: 'POST', json }).catch(() => {});
        lastAt = Date.now();
      }
      if (!searches.length) await sleep(1500);
    }
  } finally {
    searching = false;
  }
}

function lookForWork() {
  drain();
  drainSearches();
}

// The worker sleeps when idle; the alarm wakes it to look for work, and a
// tab or the options page asking for anything wakes it too.
chrome.alarms.create('xplay-jobs', { periodInMinutes: 0.5 });
chrome.alarms.onAlarm.addListener((alarm) => {
  if (alarm.name !== 'xplay-jobs') return;
  lookForWork();
  pickUpNewFiles();
});
chrome.runtime.onStartup.addListener(() => lookForWork());
chrome.runtime.onInstalled.addListener(() => lookForWork());

// ------------------------------------------------------------- tab requests

chrome.runtime.onMessage.addListener((message, _sender, respond) => {
  if (!message || typeof message.type !== 'string') return undefined;

  const answer = (work) => {
    work()
      .then(respond)
      .catch((error) =>
        respond({
          ok: false,
          reason: error instanceof AppError ? error.reason : 'failed',
          message: String((error && error.message) || error),
        }),
      );
    return true;
  };

  switch (message.type) {
    case 'xplay.status':
      lookForWork();
      return answer(async () => {
        const state = await withApp((settings) =>
          callApp('/library', { query: { videoId: message.videoId }, settings }),
        );
        return { ok: true, ...state };
      });

    case 'xplay.offer':
      return answer(async () => {
        const offer = await withApp((settings) =>
          callApp('/offer', { method: 'POST', json: { ...message.meta, force: Boolean(message.force) }, settings }),
        );
        return { ok: true, ...offer };
      });

    case 'xplay.cancelOffer':
      return answer(async () => {
        await withApp((settings) =>
          callApp(`/cancel/${encodeURIComponent(message.uploadId)}`, { method: 'POST', settings }),
        );
        return { ok: true };
      });

    case 'xplay.import':
      return answer(async () => {
        const result = await withApp((settings) =>
          callApp('/import', { method: 'POST', json: message.list, settings }),
        );
        return { ok: true, ...result };
      });

    case 'xplay.yandex':
      // Yandex Music's catalogue answers the extension but not its own page,
      // which has no permission to call it across origins.
      return answer(async () => {
        if (!/^\/(albums|users|playlist|tracks)[/?]/.test(message.path)) throw new Error('Not a catalogue address.');
        const response = await fetch(`https://api.music.yandex.net${message.path}`, { credentials: 'omit' });
        if (response.status === 404) return { ok: false, message: 'Yandex Music shows this to you only. Make the playlist public and try again.' };
        if (!response.ok) throw new Error(`Yandex Music answered ${response.status}.`);
        return { ok: true, result: (await response.json()).result };
      });

    case 'xplay.jobProgress':
      return answer(async () => {
        await callApp(`/jobs/${encodeURIComponent(message.jobId)}/progress`, {
          method: 'POST',
          json: { done: message.done, total: message.total },
        });
        return { ok: true };
      });

    case 'xplay.tabReady':
      lookForWork();
      return undefined;

    case 'xplay.connect':
      return answer(async () => {
        if (message.port) await remember({ port: Number(message.port) || DEFAULT_PORT });
        const settings = await ensurePaired();
        const hello = await callApp('/hello', { settings });
        lookForWork();
        return {
          ok: true,
          device: hello.device || null,
          working,
        };
      });

    case 'xplay.openOptions':
      // Needs a focused window and Chrome 127; the page in Chrome's own list of
      // extensions is the same one.
      Promise.resolve()
        .then(() => chrome.action.openPopup())
        .catch(() => chrome.runtime.openOptionsPage());
      return undefined;
  }
  return undefined;
});

// ------------------------------------------------------------------ updating

let uploads = 0;

/**
 * Restarts the extension once its files have been replaced by a newer copy,
 * which XPlay does when it updates. Chrome goes on running the old one until
 * then. Waits for a moment when nothing is being fetched, searched or handed
 * over; the alarm asks again.
 */
async function pickUpNewFiles() {
  try {
    const response = await fetch(chrome.runtime.getURL('manifest.json'), { cache: 'no-store' });
    const { version } = await response.json();
    const busy = working !== null || uploads > 0;
    if (version && version !== chrome.runtime.getManifest().version && !busy) chrome.runtime.reload();
  } catch {
    // Being replaced right now. Next time.
  }
}

// For tests run outside the browser.
globalThis.__xplay = { describeFormat, AppError, videosInResults, searchYoutube };
