// The button, and the only part of the extension the user ever sees.
//
// It draws itself next to Like, asks the page (through page.js) what the player
// knows, and hands that to the service worker, which does the fetching and the
// talking to XPlay. Everything slow happens over there on purpose: YouTube is a
// single-page app, and a content script is torn down and rebuilt as the user
// moves between videos, so a transfer driven from here would die the moment
// somebody clicked something else.

(() => {
  const CHANNEL = 'xplay-bridge';
  const BUTTON_ID = 'xplay-save-button';

  let asking = 0;
  const pending = new Map();

  window.addEventListener('message', (event) => {
    if (event.source !== window) return;
    const data = event.data;
    if (!data || data.channel !== CHANNEL || data.direction !== 'answer') return;
    const settle = pending.get(data.id);
    if (!settle) return;
    pending.delete(data.id);
    settle(data.answer);
  });

  /// Asks page.js what the player is holding.
  const askPage = () =>
    new Promise((resolve) => {
      const id = ++asking;
      pending.set(id, resolve);
      window.postMessage(
        { channel: CHANNEL, direction: 'ask', id },
        location.origin,
      );
      // A page that never answers must not leave the button spinning forever.
      setTimeout(() => {
        if (pending.delete(id)) {
          resolve({ ok: false, reason: 'no-answer', message: 'The player did not answer.' });
        }
      }, 4000);
    });

  // ------------------------------------------------- lending the session
  //
  // The worker cannot talk to the page, and the page is the only thing holding
  // a playback session. This relays one request per video the app is waiting
  // on. See the long note in page.js for what a session is and why the app
  // cannot make one itself.

  const sessionPending = new Map();

  window.addEventListener('message', (event) => {
    if (event.source !== window) return;
    const data = event.data;
    if (!data || data.channel !== CHANNEL || data.direction !== 'sessionAnswer') {
      return;
    }
    const settle = sessionPending.get(data.id);
    if (!settle) return;
    sessionPending.delete(data.id);
    settle(data.answer);
  });

  const askPageForSession = (videoId) =>
    new Promise((resolve) => {
      const id = ++asking;
      sessionPending.set(id, resolve);
      window.postMessage(
        { channel: CHANNEL, direction: 'session', id, videoId },
        location.origin,
      );
      setTimeout(() => {
        if (sessionPending.delete(id)) {
          resolve({
            ok: false,
            reason: 'no-answer',
            message: 'The page did not answer in time.',
          });
        }
      }, 8000);
    });

  chrome.runtime.onMessage.addListener((message, _sender, reply) => {
    if (!message || message.type !== 'xplay-session') return undefined;
    askPageForSession(String(message.videoId || '')).then(reply);
    // Keeps the channel open for the asynchronous reply.
    return true;
  });

  // ------------------------------------------------ answering the queue
  //
  // Done from here rather than from the service worker because only a page can
  // produce a session, and because the app answers this page's origin: the
  // bridge allows the YouTube hosts by name, and the token header forces a
  // preflight that a random site could not get past. The worker would have to
  // message a tab to reach the page anyway.
  //
  // The point is that one open YouTube tab drains a queue of any length. The
  // app asks for what it is missing, this hands over a session per video, and
  // the app fetches every file itself at full speed.

  /** How many sessions to hand over in one pass. */
  const PER_PASS = 5;

  /** How often to ask what the app is waiting for. */
  const PASS_INTERVAL_MS = 15000;

  const appConfig = () =>
    new Promise((resolve) =>
      chrome.storage.local.get({ port: 47713, token: '' }, resolve),
    );

  const callApp = async (config, path, options = {}) => {
    const headers = { 'X-XPlay-Token': config.token };
    if (options.body) headers['Content-Type'] = 'application/json';
    const response = await fetch(`http://127.0.0.1:${config.port}${path}`, {
      method: options.body ? 'POST' : 'GET',
      headers,
      body: options.body,
    });
    if (!response.ok) throw new Error(`XPlay answered ${response.status}`);
    const text = await response.text();
    return text ? JSON.parse(text) : {};
  };

  let supplying = false;

  const supplySessions = async () => {
    if (supplying) return;
    supplying = true;
    try {
      const config = await appConfig();
      if (!config.token) return;

      const wanted = await callApp(config, '/wanted');
      const ids = (wanted && wanted.videoIds) || [];
      if (!ids.length) return;

      for (const videoId of ids.slice(0, PER_PASS)) {
        const answer = await askPageForSession(videoId);
        if (!answer || !answer.ok) continue;
        try {
          await callApp(config, '/playback', {
            body: JSON.stringify(answer.session),
          });
        } catch (error) {
          // The app going away mid-pass is ordinary; the next pass retries.
          break;
        }
      }
    } catch {
      // Not reachable, not paired, or nothing wanted. Either way there is
      // nothing to say and the next pass will try again.
    } finally {
      supplying = false;
    }
  };

  // A tab that is torn down by YouTube's own navigation takes its timer with
  // it, and the freshly built one starts another.
  setTimeout(supplySessions, 2000);
  setInterval(supplySessions, PASS_INTERVAL_MS);

  const videoIdOf = () => {
    const url = new URL(location.href);
    return url.searchParams.get('v');
  };

  // ------------------------------------------------------------------ the button

  const ICON =
    '<svg viewBox="0 0 24 24" width="18" height="18" aria-hidden="true">' +
    '<path fill="currentColor" d="M12 3v10.55A4 4 0 1014 17V7h4V3h-6z"/></svg>';

  const makeButton = () => {
    const button = document.createElement('button');
    button.id = BUTTON_ID;
    button.className = 'xplay-save-button';
    button.type = 'button';
    button.innerHTML = `${ICON}<span class="xplay-save-label">Save to XPlay</span>`;
    button.addEventListener('click', () => save(button));
    return button;
  };

  const setState = (button, state, label, title) => {
    if (!button) return;
    button.dataset.state = state;
    button.querySelector('.xplay-save-label').textContent = label;
    button.title = title || '';
    button.disabled = state === 'working';
  };

  /// Where the button goes, most specific host first.
  const HOSTS = [
    // youtube.com watch page: the row holding Like, Share and the rest.
    '#top-level-buttons-computed',
    'ytd-watch-metadata #actions #menu ytd-menu-renderer #top-level-buttons-computed',
    // YouTube Music: the transport bar's right-hand controls.
    'ytmusic-player-bar .middle-controls-buttons',
    'ytmusic-player-bar .right-controls-buttons',
  ];

  const findHost = () => {
    for (const selector of HOSTS) {
      const host = document.querySelector(selector);
      if (host) return host;
    }
    return null;
  };

  const place = () => {
    const videoId = videoIdOf();
    if (!videoId && location.hostname !== 'music.youtube.com') return;
    const host = findHost();
    if (!host) return;

    const existing = document.getElementById(BUTTON_ID);
    // The toolbar often survives a navigation intact, button and all, and a
    // button left saying "In XPlay" from the previous video is worse than no
    // button at all. What decides is which video it was last asked about.
    if (
      existing &&
      existing.parentElement === host &&
      existing.dataset.videoId === String(videoId)
    ) {
      return;
    }
    if (existing) existing.remove();

    const button = makeButton();
    button.dataset.videoId = String(videoId);
    host.appendChild(button);
    refresh(button);
  };

  /// Asks XPlay whether this video is already in the library.
  const refresh = async (button) => {
    const videoId = videoIdOf();
    if (!videoId) {
      setState(button, 'idle', 'Save to XPlay');
      return;
    }
    setState(button, 'idle', 'Save to XPlay');
    const reply = await send({ type: 'xplay.status', videoId });
    if (!reply || !reply.ok) {
      if (reply && reply.reason === 'unpaired') {
        setState(button, 'error', 'Pair XPlay', reply.message);
      }
      return;
    }
    if (reply.downloaded) {
      setState(button, 'done', 'In XPlay', 'Already in your library. Click to fetch it again.');
    } else if (reply.present) {
      setState(button, 'idle', 'Save to XPlay', 'In your library, but with no audio yet.');
    }
  };

  const send = (message) =>
    new Promise((resolve) => {
      try {
        chrome.runtime.sendMessage(message, (reply) => {
          // A reload of the extension leaves the old content script talking to
          // nobody; reading the error is what stops that logging as unhandled.
          void chrome.runtime.lastError;
          resolve(reply);
        });
      } catch {
        resolve(null);
      }
    });

  // --------------------------------------------------------------------- saving

  const save = async (button) => {
    const already = button.dataset.state === 'done';
    setState(button, 'working', 'Reading…');

    const page = await askPage();
    if (!page.ok) {
      setState(button, 'error', 'Cannot read', page.message);
      return;
    }
    if (page.meta.isLive) {
      setState(button, 'error', 'Live', 'A live stream has no finished file to fetch.');
      return;
    }

    setState(button, 'working', 'Starting…');
    const reply = await send({
      type: 'xplay.save',
      meta: page.meta,
      formats: page.formats,
      captured: page.captured,
      // Which client's list this is, and what the others said. Carried so a
      // failure names the thing that refused rather than the symptom.
      formatSource: page.formatSource,
      tried: page.tried,
      proofToken: page.proofToken,
      page: page.config,
      force: already,
    });

    if (!reply) {
      setState(button, 'error', 'No answer', 'The extension did not answer. Reload the page.');
      return;
    }
    if (!reply.ok) {
      console.error('[XPlay]', reply.message);
      setState(button, 'error', 'Failed', reply.message);
    }
  };

  // Progress arrives from the service worker, which is the only thing that
  // knows how far along a transfer is.
  chrome.runtime.onMessage.addListener((message) => {
    if (!message || message.type !== 'xplay.progress') return;
    const button = document.getElementById(BUTTON_ID);
    if (!button || message.videoId !== videoIdOf()) return;

    switch (message.phase) {
      case 'known':
        setState(button, 'done', 'In XPlay', 'Already in your library.');
        break;
      case 'fetching':
        setState(button, 'working', `${message.percent}%`, 'Fetching the audio.');
        break;
      case 'uploading':
        setState(button, 'working', 'Handing over…', 'Sending it to XPlay.');
        break;
      case 'done':
        setState(button, 'done', 'In XPlay', message.message || 'Saved.');
        break;
      case 'failed':
        // Also to the page's console: the tooltip holds the whole sentence but
        // only for as long as the pointer is on the button, and this is the
        // thing worth copying into a bug report.
        console.error('[XPlay]', message.message);
        setState(button, 'error', 'Failed', message.message);
        break;
    }
  });

  // YouTube replaces the page around the button on every navigation, and does
  // it without a page load, so both hooks are needed: the event for the common
  // case and the observer for the times the toolbar is rebuilt on its own.
  window.addEventListener('yt-navigate-finish', () => setTimeout(place, 300));
  window.addEventListener('yt-page-data-updated', () => setTimeout(place, 300));

  // YouTube mutates the document more or less continuously, so the observer
  // does the cheapest possible test and never runs the real work more than
  // twice a second. Without the throttle this is a querySelector storm on a
  // page that is already busy.
  let placing = 0;
  const observer = new MutationObserver(() => {
    if (document.getElementById(BUTTON_ID)) return;
    const now = Date.now();
    if (now - placing < 500) return;
    placing = now;
    place();
  });
  observer.observe(document.documentElement, { childList: true, subtree: true });

  place();
})();
