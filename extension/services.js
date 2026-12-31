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

  /** One visible row of Spotify's track list. */
  const readRow = (row) => {
    const cells = [...row.querySelectorAll('[role="gridcell"]')];
    const id = (row.querySelector('a[href*="/track/"]')?.getAttribute('href').match(/track\/([A-Za-z0-9]+)/) || [])[1];
    const position = parseInt(cells[0]?.innerText, 10);
    if (!id || !Number.isFinite(position) || cells.length < 3) return null;
    const lines = cells[1].innerText.split('\n').map((line) => line.trim()).filter(Boolean);
    const artists = [...cells[1].querySelectorAll('a[href*="/artist/"]')].map((a) => a.innerText.trim());
    return {
      id,
      position,
      title: lines[0] || '',
      artists: artists.length ? artists : splitArtists(lines[lines.length - 1]),
      album: cells[2].querySelector('a[href*="/album/"]')?.innerText.trim() || null,
      durationMs: clockMs(cells[cells.length - 1].innerText),
      url: `https://open.spotify.com/track/${id}`,
    };
  };

  /**
   * Reads the whole list by scrolling through it: only the rows on screen exist
   * in the page. Puts the page back where it was.
   */
  const scrollList = async (progress) => {
    const grid = document.querySelector('[data-testid="playlist-tracklist"], main [role="grid"][aria-rowcount]');
    if (!grid) throw new Error('The list has not loaded yet. Try again in a moment.');
    let scroller = grid.parentElement;
    while (scroller && !(/auto|scroll/.test(getComputedStyle(scroller).overflowY) && scroller.scrollHeight > scroller.clientHeight + 8)) {
      scroller = scroller.parentElement;
    }
    // The header row is counted too. -1 means Spotify does not know yet.
    const total = Number(grid.getAttribute('aria-rowcount')) - 1;
    const rows = new Map();
    const collect = () => {
      for (const element of grid.querySelectorAll('[data-testid="tracklist-row"]')) {
        const row = readRow(element);
        if (row) rows.set(row.position, row);
      }
      progress(rows.size, total);
    };
    collect();
    if (scroller) {
      const before = scroller.scrollTop;
      scroller.scrollTop = 0;
      let lastNew = Date.now();
      let size = 0;
      while (Date.now() - lastNew < 6000 && !(total > 0 && rows.size >= total)) {
        await sleep(120);
        collect();
        if (rows.size > size) lastNew = Date.now();
        size = rows.size;
        const end = scroller.scrollTop + scroller.clientHeight >= scroller.scrollHeight - 4;
        const last = Math.max(0, ...rows.keys());
        // A gap means a screenful was passed before it was drawn.
        if (end && rows.size < last) scroller.scrollTop = 0;
        else if (!end) scroller.scrollTop += Math.round(scroller.clientHeight * 0.6);
      }
      scroller.scrollTop = before;
    }
    if (total > 0 && rows.size < total) {
      throw new Error(`Read only ${rows.size} of ${total} songs. Keep this tab in front and try again.`);
    }
    return [...rows.values()].sort((a, b) => a.position - b.position);
  };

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
        return { service: 'spotify', liked: true, tracks: await scrollList(progress) };
      }
      const url = `https://open.spotify.com/${kind}/${id}`;
      const response = await fetch(`/embed/${kind}/${id}`, { credentials: 'omit' });
      const entity = response.ok ? readEmbed(await response.text()) : null;
      const list = entity && fromEmbed(entity, kind, id, url);
      if (list && list.tracks.length && (kind === 'track' || list.tracks.length < EMBED_LIMIT)) return list;
      if (kind === 'track') throw new Error('Spotify did not say what this track is.');
      // Private, or longer than the embed page goes: read it off the screen.
      const tracks = await scrollList(progress);
      return {
        service: 'spotify',
        url,
        title: document.querySelector('[data-testid="entityTitle"]')?.innerText.trim() || document.title.split(' | ')[0],
        author: list ? list.author : null,
        artworkUrl: list ? list.artworkUrl : null,
        isCollection: true,
        tracks,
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

  const save = async (button, target) => {
    if (button.dataset.state === 'connect') {
      send({ type: 'xplay.openOptions' });
      return;
    }
    setState(button, 'working', 'Reading…');
    try {
      const list = await service.read(target, (done, total) =>
        setState(button, 'working', total > 0 ? `Reading ${done} of ${total}…` : `Reading ${done}…`),
      );
      if (list.tracks && !list.tracks.length) throw new Error('No songs were found on this page.');
      setState(button, 'working', 'Sending…');
      const answer = await send({ type: 'xplay.import', list });
      if (!answer.ok && (answer.reason === 'unpaired' || answer.reason === 'pending')) {
        setState(button, 'connect', 'Connect XPlay', answer.message);
        return;
      }
      if (!answer.ok) throw new Error(answer.message);
      setState(button, 'done', answer.added ? `${answer.added} added to XPlay` : 'Already in XPlay', answer.summary);
    } catch (error) {
      console.error('[XPlay]', error);
      const message = String((error && error.message) || error);
      setState(button, 'error', message.length > 80 ? 'Failed' : message, message);
    }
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

  // All four change pages without loading one.
  setInterval(place, 700);
  place();

  // For tests run outside the browser.
  globalThis.__xplayServices = { spotify, deezer, yandex, zvuk, readEmbed, clockMs };
})();
