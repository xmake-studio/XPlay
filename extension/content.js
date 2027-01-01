// The button, and the relay between the page and the extension's worker.
//
// page.js lives in the page's own world, where it can watch the player; the
// worker lives in the extension, where it can talk to XPlay. This sits between
// them: it asks the page to collect a video's audio, and streams the result to
// the worker in pieces the extension's messaging can carry.

(() => {
  const CHANNEL = 'xplay';
  const BUTTON_ID = 'xplay-save-button';

  // ------------------------------------------------------- talking to the page

  let nextId = 0;
  const waiting = new Map();

  window.addEventListener('message', (event) => {
    if (event.source !== window) return;
    const data = event.data;
    if (!data || data.channel !== CHANNEL || data.from !== 'page') return;
    const handler = waiting.get(data.id);
    if (handler) handler(data);
  });

  const askPage = (kind, body, onEvent, timeoutMs) =>
    new Promise((resolve) => {
      const id = `c${++nextId}`;
      const finish = (value) => {
        waiting.delete(id);
        clearTimeout(timer);
        resolve(value);
      };
      const timer = setTimeout(
        () => finish({ ok: false, message: 'The page did not answer.' }),
        timeoutMs,
      );
      waiting.set(id, (data) => {
        if (data.kind === 'progress') {
          if (onEvent) onEvent(data.progress);
          return;
        }
        finish(data);
      });
      window.postMessage({ channel: CHANNEL, from: 'content', id, kind, ...body }, location.origin);
    });

  const describe = async () => {
    const data = await askPage('describe', {}, null, 4000);
    return data.answer || data;
  };

  const harvest = (videoId, onProgress, quiet) =>
    askPage('harvest', { videoId, quiet: Boolean(quiet) }, onProgress, 25 * 60 * 1000);

  // ----------------------------------------------------- talking to the worker

  const send = (message) =>
    new Promise((resolve) => {
      try {
        chrome.runtime.sendMessage(message, (answer) => {
          // A reloaded extension leaves this script talking to nobody.
          void chrome.runtime.lastError;
          resolve(answer || null);
        });
      } catch {
        resolve(null);
      }
    });

  /** Bytes as base64, which is what extension messaging can carry. */
  const toBase64 = (bytes) =>
    new Promise((resolve, reject) => {
      const reader = new FileReader();
      reader.onload = () => resolve(String(reader.result).slice(String(reader.result).indexOf(',') + 1));
      reader.onerror = () => reject(reader.error);
      reader.readAsDataURL(new Blob([bytes]));
    });

  const PIECE = 4 * 1024 * 1024;

  /** Streams a finished file to the worker, which hands it to XPlay. */
  const upload = (target, bytes, format, meta) =>
    new Promise((resolve) => {
      const port = chrome.runtime.connect({ name: 'xplay-upload' });
      let settled = false;
      const done = (value) => {
        if (settled) return;
        settled = true;
        try {
          port.disconnect();
        } catch {
          // Already gone.
        }
        resolve(value);
      };
      port.onMessage.addListener((message) => {
        if (message && message.kind === 'result') done(message);
      });
      port.onDisconnect.addListener(() =>
        done({ ok: false, message: 'The extension stopped while handing the audio over.' }),
      );
      (async () => {
        port.postMessage({ kind: 'begin', target, format, meta, size: bytes.length });
        for (let at = 0; at < bytes.length; at += PIECE) {
          port.postMessage({ kind: 'piece', data: await toBase64(bytes.subarray(at, at + PIECE)) });
        }
        port.postMessage({ kind: 'end' });
      })().catch((error) => done({ ok: false, message: String(error) }));
    });

  // --------------------------------------------- work the worker hands this tab

  // The worker opens a YouTube tab of its own to fetch what XPlay's queue is
  // missing, and drives it from here.
  chrome.runtime.onMessage.addListener((message, _sender, respond) => {
    if (!message) return undefined;
    if (message.type === 'xplay.ping') {
      respond({ ok: true, videoId: new URL(location.href).searchParams.get('v') });
      return undefined;
    }
    if (message.type === 'xplay.page' || message.type === 'xplay.pageSave') {
      respond(pageFor(message.type === 'xplay.pageSave'));
      return undefined;
    }
    if (message.type !== 'xplay.fetchJob') return undefined;

    (async () => {
      let lastReport = 0;
      const result = await harvest(message.videoId, (progress) => {
        const now = Date.now();
        // Ads count too: XPlay gives up on a tab that goes quiet, and an ad
        // break is not quiet, only slow.
        if (now - lastReport < 1000) return;
        lastReport = now;
        send({ type: 'xplay.jobProgress', jobId: message.jobId, done: progress.done || 0, total: progress.total || 0 });
      }, true);
      if (!result.ok) return { ok: false, message: result.message };
      return upload(
        { type: 'job', jobId: message.jobId },
        new Uint8Array(result.buffer),
        result.format,
        result.meta,
      );
    })()
      .catch((error) => ({ ok: false, message: String((error && error.message) || error) }))
      .then(respond);
    return true;
  });

  // ---------------------------------------------------------------- the button

  const videoIdOf = () => new URL(location.href).searchParams.get('v');

  const ICON =
    '<svg viewBox="0 0 24 24" width="18" height="18" aria-hidden="true">' +
    '<path fill="currentColor" d="M12 3v10.55A4 4 0 1014 17V7h4V3h-6z"/></svg>';

  const setState = (button, state, label, title) => {
    if (!button) return;
    button.dataset.state = state;
    button.querySelector('.xplay-save-label').textContent = label;
    button.title = title || '';
    button.disabled = state === 'working';
  };

  const makeButton = () => {
    const button = document.createElement('button');
    button.id = BUTTON_ID;
    button.className = 'xplay-save-button';
    button.type = 'button';
    button.innerHTML = `${ICON}<span class="xplay-save-label">Save to XPlay</span>`;
    button.addEventListener('click', () => save(button));
    return button;
  };

  /**
   * What the extension's own window shows about this video: whatever the button
   * says. Presses it first if [press].
   */
  const pageFor = (press) => {
    const videoId = videoIdOf();
    if (!videoId) return { ok: false };
    place();
    const button = document.getElementById(BUTTON_ID);
    if (!button) return { ok: false };
    if (press && !button.disabled) button.click();
    return {
      ok: true,
      kind: 'video',
      title: document.title.replace(/^\(\d+\)\s*/, '').replace(/ - YouTube( Music)?$/, ''),
      state: button.dataset.state,
      label: button.querySelector('.xplay-save-label').textContent,
      note: button.title,
    };
  };

  /** Where the button goes, most specific first. */
  const HOSTS = [
    'ytd-watch-metadata #top-level-buttons-computed',
    '#top-level-buttons-computed',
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
    // The toolbar often survives a navigation, button and all; a button still
    // saying "In XPlay" about the previous video is worse than none.
    if (existing && existing.parentElement === host && existing.dataset.videoId === String(videoId)) {
      return;
    }
    if (existing) existing.remove();
    const button = makeButton();
    button.dataset.videoId = String(videoId);
    host.appendChild(button);
    refresh(button);
  };

  /** Asks XPlay whether this video is already in the library. */
  const refresh = async (button) => {
    setState(button, 'idle', 'Save to XPlay');
    const videoId = videoIdOf();
    if (!videoId) return;
    const answer = await send({ type: 'xplay.status', videoId });
    if (!answer) return;
    if (!answer.ok) {
      if (answer.reason === 'unpaired' || answer.reason === 'pending') {
        setState(button, 'error', 'Connect XPlay', answer.message);
      } else if (answer.reason === 'offline') {
        button.title = answer.message;
      }
      return;
    }
    if (answer.downloaded) {
      setState(button, 'done', 'In XPlay', 'Already in your library. Click to fetch it again.');
    }
  };

  const save = async (button) => {
    const again = button.dataset.state === 'done';
    if (button.dataset.state === 'error' && button.querySelector('.xplay-save-label').textContent === 'Connect XPlay') {
      send({ type: 'xplay.openOptions' });
      return;
    }
    setState(button, 'working', 'Reading…');

    const page = await describe();
    if (!page.ok) {
      setState(button, 'error', 'Cannot save', page.message);
      return;
    }
    if (page.meta.isLive) {
      setState(button, 'error', 'Live', 'A live stream has no finished file to save.');
      return;
    }

    const offer = await send({ type: 'xplay.offer', meta: page.meta, force: again });
    if (!offer || !offer.ok) {
      setState(button, 'error', 'Failed', (offer && offer.message) || 'The extension did not answer. Reload the page.');
      return;
    }
    if (!offer.needsAudio) {
      setState(
        button,
        'done',
        'In XPlay',
        offer.split ? `Split into ${offer.split} tracks in XPlay.` : 'Already in your library.',
      );
      return;
    }

    setState(button, 'working', 'Fetching…', 'Collecting the audio from the player.');
    const result = await harvest(page.meta.videoId, (progress) => {
      if (progress.phase === 'ad') setState(button, 'working', 'After the ad…');
      else if (progress.total) {
        setState(button, 'working', `${Math.floor((progress.done / progress.total) * 100)}%`);
      }
    });
    if (!result.ok) {
      console.error('[XPlay]', result.message);
      setState(button, 'error', 'Failed', result.message);
      send({ type: 'xplay.cancelOffer', uploadId: offer.uploadId });
      return;
    }

    setState(button, 'working', 'Handing over…');
    const handed = await upload(
      { type: 'offer', uploadId: offer.uploadId },
      new Uint8Array(result.buffer),
      result.format,
      result.meta,
    );
    if (handed.ok) {
      setState(button, 'done', 'In XPlay', handed.message || 'Saved.');
    } else {
      console.error('[XPlay]', handed.message);
      setState(button, 'error', 'Failed', handed.message);
    }
  };

  // YouTube replaces the page around the button without a page load, so both
  // the navigation event and an observer are needed.
  window.addEventListener('yt-navigate-finish', () => setTimeout(place, 300));
  window.addEventListener('yt-page-data-updated', () => setTimeout(place, 300));

  let placing = 0;
  new MutationObserver(() => {
    const existing = document.getElementById(BUTTON_ID);
    if (existing && existing.dataset.videoId === String(videoIdOf())) return;
    const now = Date.now();
    if (now - placing < 500) return;
    placing = now;
    place();
  }).observe(document.documentElement, { childList: true, subtree: true });

  place();
  // Lets the worker know a tab it opened is ready for work.
  send({ type: 'xplay.tabReady', videoId: videoIdOf() });
})();
