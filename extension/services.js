// The button on Spotify, Deezer, Yandex Music and Zvuk.
//
// These services serve their audio encrypted, so nothing here touches it. The
// button reads which songs a track, album or playlist page holds — names,
// artists, lengths — and sends that list to XPlay, which finds each song on a
// source that does offer it. The same thing pasting a Spotify link does, minus
// the pasting and the developer keys.

(() => {
  const BUTTON_ID = 'xplay-save-button';

  const send = (message) =>
    new Promise((resolve) => {
      try {
        chrome.runtime.sendMessage(message, (answer) => {
          // A reloaded extension leaves this script talking to nobody.
          void chrome.runtime.lastError;
          resolve(answer || { ok: false, message: 'The extension did not answer. Reload the page.' });
        });
      } catch {
        resolve({ ok: false, message: 'The extension was updated. Reload the page.' });
      }
    });

  const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

  // -------------------------------------------------------------------- Spotify

  /** Milliseconds in a running time as shown on a page, `3:45` or `1:02:03`. */
  const clockMs = (text) => {
    const match = /^(?:(\d+):)?(\d{1,2}):(\d{2})$/.exec((text || '').trim());
    return match ? ((Number(match[1] || 0) * 60 + Number(match[2])) * 60 + Number(match[3])) * 1000 : 0;
  };

  /** The JSON Spotify puts in the page it serves for embedding. */
  const readEmbed = (html) => {
    const match = /<script id="__NEXT_DATA__"[^>]*>(.*?)<\/script>/s.exec(html);
    if (!match) return null;
    const state = JSON.parse(match[1]).props?.pageProps?.state;
    return state?.data?.entity || null;
  };

  const splitArtists = (text) => (text || '').split(/,\s+/).map((name) => name.trim()).filter(Boolean);

  const fromEmbed = (entity, kind, id, url) => {
    const image = [...(entity.visualIdentity?.image || [])].sort((a, b) => b.maxWidth - a.maxWidth)[0]?.url;
    const track = (songId, title, artists, durationMs) => ({
      id: songId,
      title,
      artists,
      durationMs,
      album: kind === 'album' ? entity.name : null,
      artworkUrl: kind === 'playlist' ? null : image,
      url: `https://open.spotify.com/track/${songId}`,
    });
    const tracks =
      kind === 'track'
        ? [track(id, entity.name, (entity.artists || []).map((artist) => artist.name), entity.duration)]
        : (entity.trackList || [])
            .filter((entry) => entry.entityType === 'track')
            .map((entry) => track(entry.uri.split(':').pop(), entry.title, splitArtists(entry.subtitle), entry.duration));
    return {
      service: 'spotify',
      url,
      title: entity.name,
      author: kind === 'track' ? null : entity.subtitle,
      artworkUrl: image,
      isCollection: kind !== 'track',
      tracks,
    };
  };

  /** The track id in a Spotify address, whichever of its forms it takes. */
  const trackIdIn = (href) => (/\btrack[/:]([A-Za-z0-9]{22})/.exec(decodeURIComponent(href || '')) || [])[1] || null;

  const linksIn = (element) => [...element.querySelectorAll('a[href]')].map((a) => a.getAttribute('href'));

  /**
   * Where a row stands in its list. Taken from the grid rather than the "#"
   * column, which shows an animation in place of the number for the song that
   * is playing.
   */
  const rowPosition = (row) => Number(row.closest('[aria-rowindex]')?.getAttribute('aria-rowindex')) - 1;

  /** One visible row of Spotify's track list, or null for one without a song. */
  const readRow = (row) => {
    const cells = [...row.querySelectorAll('[role="gridcell"]')];
    const id = linksIn(row).map(trackIdIn).find(Boolean);
    const position = rowPosition(row);
    if (!id || !(position > 0) || cells.length < 2) return null;
    const lines = cells[1].innerText.split('\n').map((line) => line.trim()).filter(Boolean);
    if (!lines.length) return null;
    // From the whole row: the compact view gives artists a column of their own.
    const artists = [...row.querySelectorAll('a[href*="/artist/"]')].map((a) => a.innerText.trim()).filter(Boolean);
    return {
      id,
      position,
      title: lines[0],
      artists: artists.length ? artists : splitArtists(lines.length > 1 ? lines[lines.length - 1] : ''),
      album: row.querySelector('a[href*="/album/"]')?.innerText.trim() || null,
      // The column before the length, when the list has one for dates.
      shown: cells.length >= 5 ? cells[cells.length - 2].innerText.trim() : null,
      durationMs: clockMs((/(?:\d+:)?\d{1,2}:\d{2}(?!.*\d:\d{2})/s.exec(cells[cells.length - 1].innerText) || [])[0]),
      url: `https://open.spotify.com/track/${id}`,
    };
  };

  /**
   * How many rows may stay unread before a list counts as badly read: local
   * files and songs Spotify has removed are rows with nothing to send.
   */
  const allowedGaps = (total) => Math.max(5, Math.ceil(total * 0.03));

  /**
   * Reads the whole list by scrolling through it: only the rows on screen exist
   * in the page. Puts the page back where it was. Returns the songs in order
   * and how many rows held none.
   */
  const scrollList = async (progress) => {
    const grid = document.querySelector('[data-testid="playlist-tracklist"], main [role="grid"][aria-rowcount]');
    if (!grid) throw new Error('The list has not loaded yet. Try again in a moment.');
    let scroller = grid.parentElement;
    while (scroller && !(/auto|scroll/.test(getComputedStyle(scroller).overflowY) && scroller.scrollHeight > scroller.clientHeight + 8)) {
      scroller = scroller.parentElement;
    }
    const rows = new Map();
    // The header row is counted too, and -1 means Spotify does not know yet.
    const total = () => Math.max(Number(grid.getAttribute('aria-rowcount')) - 1 || 0, ...rows.keys(), 0);
    let rowHeight = 56;
    const collect = () => {
      for (const element of grid.querySelectorAll('[data-testid="tracklist-row"]')) {
        rowHeight = element.offsetHeight || rowHeight;
        const row = readRow(element);
        if (row) rows.set(row.position, row);
      }
      progress(rows.size, total());
    };
    collect();
    if (scroller && rows.size < total()) {
      const before = scroller.scrollTop;
      try {
        scroller.scrollTop = 0;
        let lastNew = Date.now();
        while (rows.size < total()) {
          await sleep(120);
          const size = rows.size;
          collect();
          if (rows.size > size) lastNew = Date.now();
          const end = scroller.scrollTop + scroller.clientHeight >= scroller.scrollHeight - 4;
          if (Date.now() - lastNew > (end ? 1500 : 6000)) break;
          if (!end) scroller.scrollTop += Math.round(scroller.clientHeight * 0.6);
        }
        // Then straight to each row that was passed before it was drawn.
        const missing = [];
        for (let position = 1; position <= total(); position++) if (!rows.has(position)) missing.push(position);
        if (missing.length <= allowedGaps(total())) {
          for (const position of missing) {
            const top = grid.getBoundingClientRect().top - scroller.getBoundingClientRect().top + scroller.scrollTop;
            scroller.scrollTop = top + position * rowHeight - scroller.clientHeight / 2;
            for (let i = 0; i < 8 && !rows.has(position); i++) {
              await sleep(120);
              collect();
            }
          }
        }
      } finally {
        scroller.scrollTop = before;
      }
    }
    const unread = total() - rows.size;
    if (unread > allowedGaps(total())) {
      throw new Error(`Read only ${rows.size} of ${total()} songs. Keep this tab in front and try again.`);
    }
    return { unread, tracks: [...rows.values()].sort((a, b) => a.position - b.position) };
  };

  /**
   * Reads the "Date added" column as [lang] writes it: `29 Nov 2026`,
   * `Nov 29, 2026`, `3 days ago`. Gives an ISO date, or null.
   */
  const shownDates = (lang, now) => {
    const plain = (text) => text.toLowerCase().replace(/[\u00a0\u202f]/g, ' ').replace(/[.,]/g, '').trim();
    const ago = new Map();
    const months = [];
    try {
      for (const numeric of ['always', 'auto']) {
        const format = new Intl.RelativeTimeFormat(lang, { numeric });
        for (const [unit, most, ms] of [['second', 59, 1e3], ['minute', 59, 6e4], ['hour', 23, 36e5], ['day', 31, 864e5], ['week', 5, 6048e5]]) {
          for (let n = 1; n <= most; n++) ago.set(plain(format.format(-n, unit)), n * ms);
        }
      }
      for (const month of ['long', 'short']) {
        const format = new Intl.DateTimeFormat(lang, { day: 'numeric', month, year: 'numeric', timeZone: 'UTC' });
        for (let m = 0; m < 12; m++) {
          const part = format.formatToParts(Date.UTC(2020, m, 15)).find((p) => p.type === 'month');
          months.push([plain(part.value), m]);
        }
      }
    } catch {
      return () => null;
    }
    months.sort((a, b) => b[0].length - a[0].length);
    return (text) => {
      if (!text) return null;
      const said = plain(text);
      if (ago.has(said)) return new Date(now.getTime() - ago.get(said)).toISOString();
      const year = (/\b(20\d\d)\b/.exec(said) || [])[1];
      const rest = said.replace(year || '', ' ');
      const day = Number((/\d{1,2}/.exec(rest) || [])[0]);
      const month = months.find(([name]) => rest.includes(name));
      if (!year || !month || !(day >= 1 && day <= 31)) return null;
      return new Date(Date.UTC(Number(year), month[1], day, 12)).toISOString();
    };
  };

  /** When each song was added to [list], by song id, as far as the page has loaded it. */
  const knownDates = (list, ids) => {
    let found = [];
    const take = (event) => {
      found = JSON.parse(event.detail);
    };
    document.addEventListener('xplay-dates', take);
    document.dispatchEvent(new CustomEvent('xplay-dates-wanted', { detail: JSON.stringify({ list, ids }) }));
    document.removeEventListener('xplay-dates', take);
    return new Map(found);
  };

  const withDates = (tracks, list) => {
    const dates = knownDates(list, tracks.map((track) => track.id));
    return tracks.map((track) => (dates.has(track.id) ? { ...track, addedAt: dates.get(track.id) } : track));
  };

  /** [tracks] dated, giving answers still on their way a moment to arrive. */
  const dated = async (tracks, list) => {
    let result = withDates(tracks, list);
    for (let i = 0; i < 10 && result.some((track) => !track.addedAt); i++) {
      await sleep(200);
      result = withDates(tracks, list);
    }
    // What is left goes by the column on the page: right to the day, or to the
    // week for "3 weeks ago".
    const read = shownDates(document.documentElement.lang || 'en', new Date());
    return result.map(({ shown, ...track }) => {
      const addedAt = track.addedAt || read(shown);
      return addedAt ? { ...track, addedAt } : track;
    });
  };

  /** Whether the page shows its list sorted by something, not in its own order. */
  const isSorted = () =>
    [...document.querySelectorAll('[role="columnheader"][aria-sort]')].some((header) => header.getAttribute('aria-sort') !== 'none');

  /** The most songs Spotify's embed page lists. */
  const EMBED_LIMIT = 100;

  const spotify = {
    match(path) {
      if (/^\/(?:intl-[\w-]+\/)?collection\/tracks/.test(path)) return { kind: 'liked' };
      const match = /^\/(?:intl-[\w-]+\/)?(track|album|playlist)\/([A-Za-z0-9]+)/.exec(path);
      return match && { kind: match[1], id: match[2] };
    },
    async read({ kind, id }, progress) {
      if (kind === 'liked') {
        const { tracks, unread } = await scrollList(progress);
        return { service: 'spotify', liked: true, tracks: await dated(tracks, 'liked'), unread };
      }
      const url = `https://open.spotify.com/${kind}/${id}`;
      const response = await fetch(`/embed/${kind}/${id}`, { credentials: 'omit' });
      const entity = response.ok ? readEmbed(await response.text()) : null;
      const list = entity && fromEmbed(entity, kind, id, url);
      if (list && list.tracks.length && (kind !== 'playlist' || list.tracks.length < EMBED_LIMIT)) {
        if (kind !== 'playlist') return list;
        let tracks = withDates(list.tracks, id);
        if (tracks.some((track) => !track.addedAt)) {
          // The embed page has no dates. Scrolling makes the page fetch them;
          // the songs are known either way, so failing here costs only dates.
          const seen = await scrollList(progress).catch(() => ({ tracks: [] }));
          const shown = new Map(seen.tracks.map((track) => [track.id, track.shown]));
          tracks = await dated(list.tracks.map((track) => ({ ...track, shown: shown.get(track.id) })), id);
        }
        return { ...list, tracks };
      }
      if (kind === 'track') throw new Error('Spotify did not say what this track is.');
      // Private, or longer than the embed page goes: read it off the screen.
      const { tracks, unread } = await scrollList(progress);
      return {
        service: 'spotify',
        url,
        title: document.querySelector('[data-testid="entityTitle"]')?.innerText.trim() || document.title.split(' | ')[0],
        author: list ? list.author : null,
        artworkUrl: list ? list.artworkUrl : null,
        isCollection: true,
        sorted: isSorted(),
        tracks: await dated(tracks, id),
        unread,
      };
    },
  };

  // --------------------------------------------------------------------- Deezer

  // XPlay reads Deezer links itself, so the address is all it needs.
  const deezer = {
    match(path) {
      const match = /^\/(?:[a-z]{2}(?:-[a-z]{2})?\/)?(track|album|playlist|artist)\/(\d+)/.exec(path);
      return match && { kind: match[1], id: match[2] };
    },
    read: async ({ kind, id }) => ({ url: `https://www.deezer.com/${kind}/${id}` }),
  };

  // --------------------------------------------------------------- Yandex Music

  const yandexCover = (uri) => (uri ? `https://${uri.replace('%%', '400x400')}` : null);

  const yandexTrack = (track) => ({
    id: String(track.id),
    title: track.title,
    version: track.version || null,
    artists: (track.artists || []).map((artist) => artist.name),
    album: track.albums?.[0]?.title || null,
    durationMs: track.durationMs || 0,
    artworkUrl: yandexCover(track.coverUri || track.albums?.[0]?.coverUri),
    url: `https://music.yandex.ru/track/${track.id}`,
  });

  const yandexGet = async (path) => {
    const answer = await send({ type: 'xplay.yandex', path });
    if (!answer.ok) throw new Error(answer.message);
    return answer.result;
  };

  const yandex = {
    match(path) {
      let match = /^\/(?:album\/\d+\/)?track\/(\d+)/.exec(path);
      if (match) return { kind: 'track', id: match[1] };
      match = /^\/album\/(\d+)/.exec(path);
      if (match) return { kind: 'album', id: match[1] };
      match = /^\/users\/([^/]+)\/playlists\/(\d+)/.exec(path);
      if (match) return { kind: 'playlist', id: `${match[1]}/${match[2]}`, api: `/users/${match[1]}/playlists/${match[2]}` };
      match = /^\/playlists\/([\w.-]+)/.exec(path);
      return match && { kind: 'playlist', id: match[1], api: `/playlist/${match[1]}` };
    },
    async read({ kind, id, api }) {
      const base = { service: 'yandexmusic', url: `https://music.yandex.ru${location.pathname}`, isCollection: kind !== 'track' };
      if (kind === 'track') {
        const [track] = await yandexGet(`/tracks/${id}`);
        return { ...base, title: track?.title, tracks: track ? [yandexTrack(track)] : [] };
      }
      if (kind === 'album') {
        const album = await yandexGet(`/albums/${id}/with-tracks`);
        return {
          ...base,
          title: album.title,
          author: (album.artists || []).map((artist) => artist.name).join(', '),
          artworkUrl: yandexCover(album.coverUri),
          tracks: (album.volumes || []).flat().map(yandexTrack),
        };
      }
      const playlist = await yandexGet(api);
      const entries = playlist.tracks || [];
      // A long playlist lists some songs by id alone.
      const missing = entries.filter((entry) => !entry.track).map((entry) => entry.id);
      const found = new Map();
      for (let at = 0; at < missing.length; at += 100) {
        for (const track of await yandexGet(`/tracks?trackIds=${missing.slice(at, at + 100).join(',')}`)) {
          found.set(String(track.id), track);
        }
      }
      return {
        ...base,
        title: playlist.title,
        author: playlist.owner?.name,
        artworkUrl: yandexCover(playlist.cover?.uri || playlist.ogImage),
        tracks: entries.map((entry) => entry.track || found.get(String(entry.id))).filter(Boolean).map(yandexTrack),
      };
    },
  };

  // ----------------------------------------------------------------------- Zvuk

  const zvukImage = (src) =>
    src ? new URL(src.replace('{size}', '400x400'), 'https://zvuk.com').href : null;

  const zvukTrack = (track) => ({
    id: String(track.id),
    title: track.title,
    artists: track.artist_names || (track.artists || []).map((artist) => artist.title),
    album: track.release_title || track.release?.title || null,
    durationMs: (track.duration || 0) * 1000,
    artworkUrl: zvukImage((track.image || track.release?.image)?.src),
    url: `https://zvuk.com/track/${track.id}`,
  });

  const zvukJson = async (path, options) => {
    const response = await fetch(path, options);
    if (!response.ok) throw new Error(`Zvuk answered ${response.status}. Reload the page and try again.`);
    return response.json();
  };

  const zvuk = {
    match(path) {
      const match = /^\/(track|release|playlist)\/(\d+)/.exec(path);
      return match && { kind: match[1], id: match[2] };
    },
    async read({ kind, id }) {
      const base = { service: 'zvuk', url: `https://zvuk.com/${kind}/${id}`, isCollection: kind !== 'track' };
      if (kind === 'track') {
        const answer = await zvukJson('/api/v1/graphql', {
          method: 'POST',
          headers: { 'content-type': 'application/json' },
          body: JSON.stringify({
            query: 'query T($ids:[ID!]!){getTracks(ids:$ids){id title duration artists{title} release{title image{src}}}}',
            variables: { ids: [id] },
          }),
        });
        const tracks = (answer.data?.getTracks || []).filter(Boolean).map(zvukTrack);
        return { ...base, title: tracks[0]?.title, tracks };
      }
      const { result } = await zvukJson(`/api/tiny/${kind}s?ids=${id}&include=track`);
      const list = result[`${kind}s`]?.[id];
      if (!list) throw new Error('Zvuk did not say what is on this page.');
      return {
        ...base,
        title: list.title,
        author: (list.artist_names || []).join(', ') || null,
        artworkUrl: zvukImage(list.image?.src),
        tracks: (list.track_ids || []).map((track) => result.tracks?.[track]).filter(Boolean).map(zvukTrack),
      };
    },
  };

  // ----------------------------------------------------------------- the button

  const service = {
    'open.spotify.com': spotify,
    'www.deezer.com': deezer,
    'zvuk.com': zvuk,
  }[location.hostname] || yandex;

  const ICON =
    '<svg viewBox="0 0 24 24" width="18" height="18" aria-hidden="true">' +
    '<path fill="currentColor" d="M12 3v10.55A4 4 0 1014 17V7h4V3h-6z"/></svg>';

  const setState = (button, state, label, title) => {
    button.dataset.state = state;
    button.querySelector('.xplay-save-label').textContent = label;
    button.title = title || '';
    button.disabled = state === 'working';
  };

  const LABELS = {
    track: 'Track to XPlay',
    album: 'Album to XPlay',
    release: 'Album to XPlay',
    playlist: 'Playlist to XPlay',
    artist: 'Top tracks to XPlay',
    liked: 'Liked Songs to XPlay',
  };

  /**
   * Reads [target] and hands it to XPlay, telling [show] how it goes: a state,
   * a short label and a longer explanation.
   */
  const deliver = async (target, show) => {
    show('working', 'Reading…');
    try {
      const { unread = 0, ...list } = await service.read(target, (done, total) =>
        show('working', total > 0 ? `Reading ${done} of ${total}…` : `Reading ${done}…`),
      );
      if (list.tracks && !list.tracks.length) throw new Error('No songs were found on this page.');
      show('working', 'Sending…');
      const answer = await send({ type: 'xplay.import', list });
      if (!answer.ok && (answer.reason === 'unpaired' || answer.reason === 'pending')) {
        show('connect', 'Connect XPlay', answer.message);
        return;
      }
      if (!answer.ok) throw new Error(answer.message);
      const undated = (list.tracks || []).filter((track) => !track.addedAt).length;
      const dateless =
        service === spotify && target.kind !== 'track' && target.kind !== 'album' && undated
          ? `No date for ${undated} of ${list.tracks.length} songs: reload the page and send the list again.`
          : '';
      const skipped = unread ? `${unread} row${unread === 1 ? '' : 's'} skipped: a local file or a song Spotify removed.` : '';
      show(
        'done',
        (answer.added ? `${answer.added} added to XPlay` : answer.dated ? 'Updated in XPlay' : 'Already in XPlay') + (unread ? `, ${unread} skipped` : ''),
        [answer.summary, skipped, dateless].filter(Boolean).join('. '),
      );
    } catch (error) {
      console.error('[XPlay]', error);
      const message = String((error && error.message) || error);
      show('error', message.length > 80 ? 'Failed' : message, message);
    }
  };

  const save = (button, target) => {
    if (button.dataset.state === 'connect') {
      send({ type: 'xplay.openOptions' });
      return;
    }
    deliver(target, (state, label, title) => setState(button, state, label, title));
  };

  // --------------------------------------------- one song at a time, on Spotify

  const TRACK_BUTTON = 'xplay-track-button';

  const setTrackState = (button, state, title) => {
    button.dataset.state = state;
    button.title = title;
    button.setAttribute('aria-label', title);
    button.disabled = state === 'working';
  };

  const IDLE_TITLE = 'Save this track to XPlay';

  /** A small button that saves whichever track [findId] finds when pressed. */
  const makeTrackButton = (findId) => {
    const button = document.createElement('button');
    button.className = TRACK_BUTTON;
    button.type = 'button';
    button.innerHTML = ICON;
    setTrackState(button, 'idle', IDLE_TITLE);
    button.addEventListener('click', async (event) => {
      // A click on a row selects it, and a double click plays it.
      event.preventDefault();
      event.stopPropagation();
      if (button.dataset.state === 'connect') {
        send({ type: 'xplay.openOptions' });
        return;
      }
      setTrackState(button, 'working', 'Reading…');
      const id = await findId().catch(() => null);
      if (!id) {
        setTrackState(button, 'error', 'Spotify does not say which track this is. Open its page and save it from there.');
        return;
      }
      button.dataset.track = id;
      await deliver({ kind: 'track', id }, (state, label, title) => {
        // Spotify reuses the element for other songs while this one is sent.
        if (button.dataset.track === id) setTrackState(button, state, title || label);
      });
    });
    button.addEventListener('dblclick', (event) => event.stopPropagation());
    return button;
  };

  /** Puts [button]'s state back once the element it sits in shows another song. */
  const follow = (button, key) => {
    if (button.dataset.key === key) return;
    button.dataset.key = key;
    delete button.dataset.track;
    setTrackState(button, 'idle', IDLE_TITLE);
  };

  /** The id of the song in Spotify's player bar. */
  const playingId = async (widget) => {
    const links = linksIn(widget);
    const direct = links.map(trackIdIn).find(Boolean);
    if (direct) return direct;
    // The title may link to the album instead; the album says which song it is.
    const album = links.map((href) => (/\/album\/([A-Za-z0-9]{22})/.exec(href) || [])[1]).find(Boolean);
    const title = widget.querySelector('[data-testid="context-item-info-title"]')?.innerText.trim();
    if (!album || !title) return null;
    const response = await fetch(`/embed/album/${album}`, { credentials: 'omit' });
    const entity = response.ok ? readEmbed(await response.text()) : null;
    return trackIdIn((entity?.trackList || []).find((entry) => entry.title.trim() === title)?.uri);
  };

  const placeTrackButtons = () => {
    for (const row of document.querySelectorAll('[data-testid="tracklist-row"]')) {
      const id = linksIn(row).map(trackIdIn).find(Boolean);
      let button = row.querySelector(`.${TRACK_BUTTON}`);
      if (!id) {
        if (button) button.remove();
        continue;
      }
      if (!button) {
        const cells = row.querySelectorAll('[role="gridcell"]');
        if (!cells.length) continue;
        button = makeTrackButton(async () => linksIn(row).map(trackIdIn).find(Boolean));
        cells[cells.length - 1].prepend(button);
      }
      follow(button, id);
    }

    const widget = document.querySelector('[data-testid="now-playing-widget"]');
    if (!widget) return;
    let button = widget.querySelector(`.${TRACK_BUTTON}`);
    if (!linksIn(widget).length) {
      if (button) button.remove();
      return;
    }
    if (!button) {
      button = makeTrackButton(() => playingId(widget));
      button.dataset.playing = '';
      widget.append(button);
    }
    follow(button, linksIn(widget).join(' '));
  };

  const place = () => {
    const target = service.match(location.pathname);
    const key = target ? `${target.kind}:${target.id || ''}` : '';
    const existing = document.getElementById(BUTTON_ID);
    if (existing && existing.dataset.target === key) return;
    // A list being read keeps its button until it is done.
    if (existing && existing.dataset.state === 'working') return;
    if (existing) existing.remove();
    if (!target) return;
    const button = document.createElement('button');
    button.id = BUTTON_ID;
    button.className = 'xplay-save-button';
    button.type = 'button';
    button.dataset.floating = '';
    button.dataset.target = key;
    button.innerHTML = `${ICON}<span class="xplay-save-label"></span>`;
    setState(button, 'idle', LABELS[target.kind], 'XPlay finds these songs on open sources and downloads them.');
    button.addEventListener('click', () => save(button, target));
    document.body.appendChild(button);
  };

  // The extension's own window shows what the button says, and can press it.
  chrome.runtime.onMessage.addListener((message, _sender, respond) => {
    if (!message || (message.type !== 'xplay.page' && message.type !== 'xplay.pageSave')) return undefined;
    place();
    const button = document.getElementById(BUTTON_ID);
    if (!button) {
      respond({ ok: false });
      return undefined;
    }
    if (message.type === 'xplay.pageSave' && !button.disabled) button.click();
    const label = button.querySelector('.xplay-save-label').textContent;
    const idle = button.dataset.state === 'idle';
    respond({
      ok: true,
      kind: button.dataset.target.split(':')[0],
      // The heading, since the tab's title is the song that is playing.
      title: (
        document.querySelector('[data-testid="entityTitle"]') ||
        document.querySelector('main h1') ||
        document.querySelector('title')
      )?.textContent.trim().split('\n')[0],
      state: button.dataset.state,
      label: idle ? 'Save to XPlay' : label,
      note: idle ? '' : button.title,
    });
    return undefined;
  });

  // All four change pages without loading one.
  const refresh = () => {
    place();
    if (service === spotify) placeTrackButtons();
  };
  setInterval(refresh, 500);
  refresh();

  // For tests run outside the browser.
  globalThis.__xplayServices = { spotify, deezer, yandex, zvuk, readEmbed, clockMs, trackIdIn, shownDates };
})();
