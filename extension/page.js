// Runs in the page's own world, at document_start.
//
// ## What this does
//
// It keeps a copy of the audio YouTube's own player downloads, and when asked,
// makes the player download the rest of it quickly.
//
// ## Why it is done this way
//
// Every other route has been closed off. The page carries no stream URLs any
// more: its player is handed a server-driven protocol (SABR) instead, where it
// asks for segments one request at a time. Re-asking YouTube as other clients
// still produces URLs, but from an address YouTube has decided about — a VPN
// exit, most often — every one of them is refused at the first byte. And the
// player's requests cannot be replayed from anywhere else: they are tied to
// the attested browser session that made them.
//
// What is never refused is the player itself, in the browser the user watches
// YouTube in. Whatever it can play, it has to download, and every byte it
// downloads passes through `fetch` in this page. So this file watches those
// responses, picks out the audio, and files each piece at the byte offset its
// header names. The pieces are byte ranges of the original file, so once every
// range is present the result *is* the file — the same bytes a direct download
// would have produced.
//
// Getting every range does not need real-time playback. The player fetches
// ahead of wherever it is positioned, so seeking to the first missing byte
// over and over pulls a three-minute song in well under ten seconds.
//
// Nothing leaves the page from here except `postMessage` replies to the
// extension's content script.

(() => {
  const CHANNEL = 'xplay';
  if (window.__xplayPage) return;
  window.__xplayPage = true;

  // ---------------------------------------------------------------- decoding

  /** UMP's own variable-length integer: the leading bits of the first byte
   *  say how many bytes follow. Not the protobuf varint. */
  const umpVarint = (bytes, at) => {
    const first = bytes[at];
    if (first < 0x80) return [first, 1];
    if (first < 0xc0) return [(first & 0x3f) + 64 * bytes[at + 1], 2];
    if (first < 0xe0) {
      return [(first & 0x1f) + 32 * (bytes[at + 1] + 256 * bytes[at + 2]), 3];
    }
    if (first < 0xf0) {
      return [
        (first & 0x0f) +
          16 * (bytes[at + 1] + 256 * (bytes[at + 2] + 256 * bytes[at + 3])),
        4,
      ];
    }
    return [
      bytes[at + 1] +
        256 * (bytes[at + 2] + 256 * (bytes[at + 3] + 256 * bytes[at + 4])),
      5,
    ];
  };

  /** The top-level fields of a protobuf message: varints as numbers,
   *  length-delimited fields as byte views. Enough for the few fields read
   *  here; anything else is skipped. */
  const protoFields = (bytes) => {
    const out = {};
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
      if (wire === 0) out[field] = varint();
      else if (wire === 2) {
        const length = varint();
        out[field] = bytes.subarray(i, i + length);
        i += length;
      } else if (wire === 5) i += 4;
      else if (wire === 1) i += 8;
      else break;
    }
    return out;
  };

  const text = (bytes) => (bytes ? new TextDecoder().decode(bytes) : '');

  /** UMP part types read here. */
  const PART = { MEDIA_HEADER: 20, MEDIA: 21, FORMAT_INIT: 42 };

  // Media header fields.
  const MH = { ID: 1, VIDEO: 2, ITAG: 3, START: 6, INIT: 8, SEQUENCE: 9 };
  // Format-initialisation fields.
  const FI = { VIDEO: 1, FORMAT: 2, END_SEGMENT: 4, MIME: 5 };

  /** Itags YouTube uses for audio-only streams. A fallback for when the
   *  format's mime type has not been seen yet. */
  const AUDIO_ITAGS = new Set([
    139, 140, 141, 171, 172, 249, 250, 251, 256, 258, 325, 327, 328, 338, 380,
    599, 600, 773, 774,
  ]);

  // ------------------------------------------------------------------ storage

  /**
   * Audio collected so far, by `videoId:itag`.
   *
   * Each entry files byte runs by their offset in the original file. Video is
   * never kept: it is most of the traffic and none of the point.
   */
  const store = new Map();

  /** Mime types and segment counts seen in format-initialisation parts. */
  const formatInfo = new Map();

  /** How many videos' audio to hold at once. Each is a few megabytes for a
   *  song and can be a hundred for a long mix, so the oldest are dropped. */
  const KEEP_VIDEOS = 4;

  const isAudio = (videoId, itag) => {
    const info = formatInfo.get(`${videoId}:${itag}`);
    if (info && info.mime) return info.mime.startsWith('audio');
    return AUDIO_ITAGS.has(itag);
  };

  const entryFor = (videoId, itag) => {
    const key = `${videoId}:${itag}`;
    let entry = store.get(key);
    if (!entry) {
      entry = { videoId, itag, runs: new Map(), sequences: new Set(), touched: 0 };
      store.set(key, entry);
      const videos = [...new Set([...store.values()].map((e) => e.videoId))];
      if (videos.length > KEEP_VIDEOS) {
        const oldest = videos
          .map((id) => ({
            id,
            at: Math.max(...[...store.values()].filter((e) => e.videoId === id).map((e) => e.touched)),
          }))
          .filter((v) => !working.has(v.id))
          .sort((a, b) => a.at - b.at)[0];
        if (oldest) {
          for (const [k, e] of store) if (e.videoId === oldest.id) store.delete(k);
        }
      }
    }
    entry.touched = Date.now();
    return entry;
  };

  /** Files the audio in one player response. */
  const readResponse = (bytes) => {
    const headers = new Map();
    const cursors = new Map();
    let i = 0;
    while (i < bytes.length) {
      const [type, a] = umpVarint(bytes, i);
      i += a;
      const [length, b] = umpVarint(bytes, i);
      i += b;
      const payload = bytes.subarray(i, i + length);
      i += length;

      if (type === PART.FORMAT_INIT) {
        const f = protoFields(payload);
        const id = f[FI.FORMAT] ? protoFields(f[FI.FORMAT]) : {};
        const videoId = text(f[FI.VIDEO]);
        if (id[1] && videoId) {
          formatInfo.set(`${videoId}:${id[1]}`, {
            mime: text(f[FI.MIME]),
            endSegment: f[FI.END_SEGMENT] || null,
          });
        }
      } else if (type === PART.MEDIA_HEADER) {
        const f = protoFields(payload);
        const header = {
          videoId: text(f[MH.VIDEO]),
          itag: f[MH.ITAG],
          init: f[MH.INIT] === 1,
          sequence: f[MH.SEQUENCE],
        };
        headers.set(f[MH.ID], header);
        cursors.set(f[MH.ID], f[MH.START] || 0);
        if (header.videoId && isAudio(header.videoId, header.itag)) {
          const entry = entryFor(header.videoId, header.itag);
          if (!header.init && header.sequence) entry.sequences.add(header.sequence);
        }
      } else if (type === PART.MEDIA && payload.length > 1) {
        const id = payload[0];
        const header = headers.get(id);
        if (!header || !header.videoId || !isAudio(header.videoId, header.itag)) continue;
        const at = cursors.get(id) || 0;
        // A copy: the view belongs to a response buffer that would otherwise
        // be kept alive whole, video and all.
        const run = payload.slice(1);
        cursors.set(id, at + run.length);
        const entry = entryFor(header.videoId, header.itag);
        const held = entry.runs.get(at);
        if (!held || held.length < run.length) entry.runs.set(at, run);
      }
    }
  };

  /** How many bytes from the start are present with no hole. */
  const contiguous = (entry) => {
    let reach = 0;
    for (const [start, run] of [...entry.runs.entries()].sort((a, b) => a[0] - b[0])) {
      if (start > reach) break;
      reach = Math.max(reach, start + run.length);
    }
    return reach;
  };

  const heldBytes = (entry) => {
    let n = 0;
    for (const run of entry.runs.values()) n += run.length;
    return n;
  };

  // ----------------------------------------------------------------- watching

  const nativeFetch = window.fetch;
  window.fetch = function (input, init) {
    const answer = nativeFetch.apply(this, arguments);
    try {
      const url = typeof input === 'string' ? input : (input && input.url) || '';
      if (url.indexOf('/videoplayback') !== -1) {
        answer
          .then((response) => {
            if (!response.ok) return;
            response
              .clone()
              .arrayBuffer()
              .then((buffer) => {
                try {
                  readResponse(new Uint8Array(buffer));
                } catch (error) {
                  // A response shaped differently from the one this was
                  // written against is not worth breaking playback over.
                }
              })
              .catch(() => {});
          })
          .catch(() => {});
      }
    } catch {
      // Never let the hook break the page it is watching.
    }
    return answer;
  };

  // ------------------------------------------------------------------ the page

  const player = () => document.getElementById('movie_player');
  const video = () => document.querySelector('#movie_player video') || document.querySelector('video');

  const playerResponse = () => {
    const p = player();
    if (p && typeof p.getPlayerResponse === 'function') {
      try {
        const live = p.getPlayerResponse();
        if (live && live.videoDetails) return live;
      } catch {
        // Falls through to the page's first copy.
      }
    }
    return window.ytInitialPlayerResponse || null;
  };

  const currentVideoId = () => {
    const response = playerResponse();
    return (response && response.videoDetails && response.videoDetails.videoId) || null;
  };

  const biggestThumbnail = (details) => {
    const list = (details && details.thumbnail && details.thumbnail.thumbnails) || [];
    if (!list.length) return null;
    return list.reduce((best, one) => (one.width > best.width ? one : best)).url;
  };

  const audioFormats = (response) =>
    [
      ...((response && response.streamingData && response.streamingData.adaptiveFormats) || []),
    ]
      .filter((f) => (f.mimeType || '').startsWith('audio/'))
      .map((f) => ({
        itag: f.itag,
        mimeType: f.mimeType,
        bitrate: f.averageBitrate || f.bitrate || 0,
        contentLength: Number(f.contentLength || 0) || null,
        sampleRate: Number(f.audioSampleRate || 0) || null,
        channels: f.audioChannels || null,
      }));

  /**
   * YouTube's chapter markers for [videoId], from the page's initial data.
   *
   * Only trusted when that data is about the same video: after an in-page
   * navigation it can still describe the previous one.
   */
  const chapterMarkers = (videoId) => {
    const data = window.ytInitialData;
    if (!data) return [];
    const endpoint = ((data.currentVideoEndpoint || {}).watchEndpoint || {}).videoId;
    if (endpoint && endpoint !== videoId) return [];
    const found = [];
    const seen = new Set();
    const walk = (node, depth) => {
      if (!node || typeof node !== 'object' || depth > 40 || seen.has(node)) return;
      seen.add(node);
      if (node.chapterRenderer) {
        const c = node.chapterRenderer;
        const title = (c.title && (c.title.simpleText || (c.title.runs || []).map((r) => r.text).join(''))) || '';
        found.push({ title, startMs: Number(c.timeRangeStartMillis || 0) });
        return;
      }
      for (const value of Array.isArray(node) ? node : Object.values(node)) walk(value, depth + 1);
    };
    try {
      walk(data.playerOverlays || data, 0);
    } catch {
      return [];
    }
    // The same list can appear twice in the page data.
    const unique = new Map(found.map((c) => [c.startMs, c]));
    return [...unique.values()].sort((a, b) => a.startMs - b.startMs);
  };

  /** What the page knows about the video it is showing. */
  const describe = () => {
    const response = playerResponse();
    if (!response || !response.videoDetails) {
      return { ok: false, message: 'This page has no player on it yet.' };
    }
    const details = response.videoDetails;
    const status = (response.playabilityStatus || {}).status;
    if (status && status !== 'OK') {
      return {
        ok: false,
        message: (response.playabilityStatus || {}).reason || 'YouTube will not play this video.',
      };
    }
    const micro = (response.microformat || {}).playerMicroformatRenderer || {};
    const published = micro.publishDate || micro.uploadDate || '';
    const isMusic = location.hostname === 'music.youtube.com';
    return {
      ok: true,
      meta: {
        videoId: details.videoId,
        title: details.title,
        // On YouTube Music the page names the artist outright; on youtube.com
        // the channel is a hint the app weighs against the video title.
        artist: isMusic ? details.author : null,
        channel: details.author,
        durationMs: Number(details.lengthSeconds || 0) * 1000,
        artworkUrl: biggestThumbnail(details),
        year: published ? Number(published.slice(0, 4)) || null : null,
        isLive: Boolean(details.isLive || details.isLiveContent && !Number(details.lengthSeconds)),
        // A mix's track list, which XPlay splits it by.
        description: details.shortDescription || '',
        chapters: chapterMarkers(details.videoId),
      },
    };
  };

  // ---------------------------------------------------------------- harvesting

  /** Videos being harvested right now, which eviction must leave alone. */
  const working = new Set();

  const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

  const adShowing = () => {
    const p = player();
    return Boolean(p && p.classList && p.classList.contains('ad-showing'));
  };

  /** The audio the player has chosen for [videoId]: the itag it has fetched
   *  most of. */
  const chosenEntry = (videoId) => {
    let best = null;
    for (const entry of store.values()) {
      if (entry.videoId !== videoId || !entry.runs.size) continue;
      if (!best || heldBytes(entry) > heldBytes(best)) best = entry;
    }
    return best;
  };

  /** Whether every byte of [entry] is present. */
  const complete = (entry, total) => {
    if (total) return contiguous(entry) >= total;
    const info = formatInfo.get(`${entry.videoId}:${entry.itag}`);
    if (!info || !info.endSegment) return false;
    for (let n = 1; n <= info.endSegment; n++) if (!entry.sequences.has(n)) return false;
    return true;
  };

  const assemble = (entry, total) => {
    const size = total || [...entry.runs.entries()].reduce((m, [s, r]) => Math.max(m, s + r.length), 0);
    const out = new Uint8Array(size);
    for (const [start, run] of entry.runs) {
      if (start >= size) continue;
      out.set(run.length > size - start ? run.subarray(0, size - start) : run, start);
    }
    return out;
  };

  /**
   * Makes the player fetch the whole of [videoId]'s audio and returns it.
   *
   * Leaves the player as it found it: position, pause state, volume and
   * picture quality are put back, so pressing the button while watching costs
   * a moment of seeking and nothing else.
   */
  const harvest = async (videoId, report, quiet) => {
    const p = player();
    const v = video();
    if (!p || typeof p.seekTo !== 'function') throw new Error('This page has no player on it yet.');

    working.add(videoId);
    const before = {
      time: v ? v.currentTime : 0,
      paused: v ? v.paused : true,
      muted: typeof p.isMuted === 'function' ? p.isMuted() : false,
      sameVideo: currentVideoId() === videoId,
    };

    try {
      if (typeof p.mute === 'function') p.mute();
      // Video is most of what the player fetches and none of what is kept;
      // the lowest picture costs the least while the audio is the same.
      try {
        p.setPlaybackQualityRange('tiny', 'tiny');
      } catch {
        // Older players lack it; the harvest is only slower.
      }
      if (!before.sameVideo) {
        p.loadVideoById(videoId);
        for (let i = 0; i < 40 && currentVideoId() !== videoId; i++) await sleep(250);
      }

      const started = Date.now();
      const LIMIT_MS = 20 * 60 * 1000;
      let entry = null;
      let total = null;
      let lastHeld = -1;
      let quietSince = Date.now();
      let nudges = 0;

      while (Date.now() - started < LIMIT_MS) {
        const response = playerResponse();
        if (response && response.videoDetails && response.videoDetails.videoId === videoId) {
          const status = (response.playabilityStatus || {}).status;
          if (status && status !== 'OK') {
            throw new Error((response.playabilityStatus || {}).reason || 'YouTube will not play this video.');
          }
        }

        // Ads come first and are another video; they are waited out, muted.
        if (adShowing()) {
          const skip = document.querySelector('.ytp-skip-ad-button, .ytp-ad-skip-button, .ytp-ad-skip-button-modern');
          if (skip) skip.click();
          report({ phase: 'ad' });
          quietSince = Date.now();
          await sleep(500);
          continue;
        }

        entry = chosenEntry(videoId);
        if (!entry) {
          // Nothing yet: the player has to be asked to start.
          const el = video();
          if (el && el.paused && Date.now() - quietSince > 1500) el.play().catch(() => {});
          if (Date.now() - quietSince > 45000) {
            throw new Error('The player never started fetching this video. Is it playable in this tab?');
          }
          await sleep(300);
          continue;
        }

        if (total === null) {
          const format = audioFormats(playerResponse()).find((f) => f.itag === entry.itag);
          total = (format && format.contentLength) || 0;
        }
        if (complete(entry, total)) break;

        const reach = contiguous(entry);
        const held = heldBytes(entry);
        report({ phase: 'fetching', done: Math.min(reach, total || reach), total: total || 0 });

        if (held !== lastHeld) {
          lastHeld = held;
          quietSince = Date.now();
        }

        // Aim the player at the first missing byte. A segment's place on the
        // timeline is not exactly proportional to its place in the file, so
        // it aims a little early and lets the readahead cover the rest.
        const el = video();
        const duration = (el && el.duration) || Number((playerResponse().videoDetails || {}).lengthSeconds) || 0;
        if (el && duration && total) {
          const target = Math.max(0, Math.min(duration - 1, (reach / total) * duration - 2 - nudges * 4));
          if (target > el.currentTime + 3 || target < el.currentTime - 20) p.seekTo(target, true);
        }

        // No new bytes for a while: playing for a moment is what gets a
        // stalled player asking again, and aiming earlier covers a segment
        // that straddles the guess.
        const quiet = Date.now() - quietSince;
        if (quiet > 4000 && el && el.paused) el.play().catch(() => {});
        if (quiet > 6000 * (nudges + 1)) nudges++;
        if (quiet > 60000) {
          throw new Error(
            'YouTube stopped sending this video after ' +
              Math.round((reach / (total || reach || 1)) * 100) +
              '%. Try again in a moment.',
          );
        }
        await sleep(400);
      }

      if (!entry || !complete(entry, total)) {
        throw new Error('Gave up: this video took too long to fetch.');
      }
      const bytes = assemble(entry, total);
      const format = audioFormats(playerResponse()).find((f) => f.itag === entry.itag) || {};
      return {
        bytes,
        format: {
          itag: entry.itag,
          mimeType: format.mimeType || (formatInfo.get(`${videoId}:${entry.itag}`) || {}).mime || '',
          bitrate: format.bitrate || 0,
          sampleRate: format.sampleRate || null,
          channels: format.channels || null,
        },
        tookMs: Date.now() - started,
      };
    } finally {
      working.delete(videoId);
      try {
        p.setPlaybackQualityRange('auto', 'auto');
      } catch {
        // As above.
      }
      if (quiet) {
        // A tab opened for the queue: nobody is watching it, and it must not
        // start making noise once the work is done.
        try {
          p.pauseVideo();
        } catch {
          // The page may have moved on.
        }
      } else {
        if (before.sameVideo) {
          try {
            p.seekTo(before.time, true);
            if (before.paused) p.pauseVideo();
          } catch {
            // The page may have moved on.
          }
        }
        if (!before.muted && typeof p.unMute === 'function') p.unMute();
      }
    }
  };

  // ------------------------------------------------------------------ talking

  const reply = (id, kind, body, transfer) =>
    window.postMessage({ channel: CHANNEL, from: 'page', id, kind, ...body }, location.origin, transfer || []);

  window.addEventListener('message', (event) => {
    if (event.source !== window) return;
    const data = event.data;
    if (!data || data.channel !== CHANNEL || data.from !== 'content') return;

    if (data.kind === 'describe') {
      let answer;
      try {
        answer = describe();
      } catch (error) {
        answer = { ok: false, message: String((error && error.message) || error) };
      }
      reply(data.id, 'described', { answer });
      return;
    }

    if (data.kind === 'harvest') {
      const videoId = String(data.videoId || currentVideoId() || '');
      harvest(videoId, (progress) => reply(data.id, 'progress', { progress }), Boolean(data.quiet))
        .then((result) => {
          const described = describe();
          reply(
            data.id,
            'harvested',
            {
              ok: true,
              meta: described.ok ? described.meta : { videoId },
              format: result.format,
              tookMs: result.tookMs,
              buffer: result.bytes.buffer,
            },
            [result.bytes.buffer],
          );
        })
        .catch((error) =>
          reply(data.id, 'harvested', { ok: false, message: String((error && error.message) || error) }),
        );
    }
  });
})();
