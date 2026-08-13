// Captures your Spotify Liked Songs — in order, with the date each one was
// saved — from the web player, and saves them as a file XPlay can import.
//
// Why this exists: the account-data export lists your liked songs but carries
// no dates at all, and the order it lists them in has no relation to the one
// Spotify shows you. The Web API does have the dates, but it needs a developer
// app and a redirect URI, which is a lot of setup for a list you can already
// see. This reads the list you are already looking at.
//
// How to use it:
//
//   1. Open https://open.spotify.com/collection/tracks and let it load.
//   2. Open DevTools (F12 or Ctrl+Shift+I) and go to the Console tab.
//   3. If the console asks you to, type  allow pasting  and press Enter.
//   4. Paste this whole file, press Enter, and leave the tab alone. It scrolls
//      the list to the bottom, which takes a few seconds per thousand songs.
//   5. It downloads `spotify-liked-songs.json`. In XPlay: Import → Liked
//      Songs → "Load a captured list".
//
// It only reads the page. Nothing is sent anywhere: the file is written by
// your own browser to your own downloads folder.

(async () => {
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

  const firstRow = document.querySelector('[data-testid="tracklist-row"]');
  if (!firstRow) {
    console.error(
      'XPlay: no track rows found. Open your Liked Songs and let the list ' +
        'appear before running this.',
    );
    return;
  }

  // The list is virtualised — only the rows on screen exist in the page — so
  // the only way to see all of them is to scroll past all of them, collecting
  // as we go. Rows are keyed by the number in the "#" column, which is what
  // makes the result exact even though rows come and go while we scroll.
  let scroller = firstRow;
  while (scroller && scroller !== document.body) {
    const style = getComputedStyle(scroller);
    const scrolls = style.overflowY === 'auto' || style.overflowY === 'scroll';
    if (scrolls && scroller.scrollHeight > scroller.clientHeight + 50) break;
    scroller = scroller.parentElement;
  }
  if (!scroller || scroller === document.body) {
    console.error('XPlay: could not find the scrolling list.');
    return;
  }

  // The "Date added" column is written for people, not for programs: recent
  // saves read "3 weeks ago" and older ones "26 Sept 2020", both in whatever
  // language the page is in. This turns the English forms into a real date and
  // gives up honestly on anything else — the file keeps the original text
  // either way, and the *order* never depends on this.
  const MONTHS = {
    jan: 0, feb: 1, mar: 2, apr: 3, may: 4, jun: 5,
    jul: 6, aug: 7, sep: 8, sept: 8, oct: 9, nov: 10, dec: 11,
  };
  const isoDate = (text) => {
    const now = new Date();
    const relative = text.match(
      /^(\d+)\s+(second|minute|hour|day|week|month|year)s?\s+ago$/i,
    );
    if (relative) {
      const n = parseInt(relative[1], 10);
      const ms = {
        second: 1e3, minute: 6e4, hour: 36e5, day: 864e5,
        week: 6048e5, month: 2592e6, year: 31536e6,
      }[relative[2].toLowerCase()];
      return new Date(now.getTime() - n * ms).toISOString();
    }
    // "19 Jul 2020" and "Jul 19, 2020" — the two the player uses.
    const dmy = text.match(/^(\d{1,2})\s+([A-Za-z]+)\.?,?\s+(\d{4})$/);
    const mdy = text.match(/^([A-Za-z]+)\.?\s+(\d{1,2}),?\s+(\d{4})$/);
    const parts = dmy
      ? { d: dmy[1], m: dmy[2], y: dmy[3] }
      : mdy
        ? { d: mdy[2], m: mdy[1], y: mdy[3] }
        : null;
    if (!parts) return null;
    const month = MONTHS[parts.m.toLowerCase().replace('.', '')];
    if (month === undefined) return null;
    return new Date(
      Date.UTC(Number(parts.y), month, Number(parts.d)),
    ).toISOString();
  };

  const rows = new Map();
  const collect = () => {
    for (const row of document.querySelectorAll('[role="row"]')) {
      const cells = [...row.querySelectorAll('[role="gridcell"]')];
      if (cells.length < 5) continue;
      const position = parseInt(cells[0].innerText.trim(), 10);
      if (!Number.isFinite(position)) continue;

      const link = cells[1].querySelector('a[href*="/track/"]');
      const id = ((link?.getAttribute('href') || '').match(
        /track\/([A-Za-z0-9]+)/,
      ) || [])[1];
      if (!id) continue;

      const artists = [...cells[1].querySelectorAll('a[href*="/artist/"]')].map(
        (a) => a.innerText.trim(),
      );
      const lines = cells[1].innerText
        .split('\n')
        .map((s) => s.trim())
        .filter(Boolean);

      rows.set(position, {
        position,
        id,
        // A track Spotify has removed renders with no name and no artist link
        // at all. It is kept anyway: the id still identifies it, and XPlay
        // matches what it already has by id first.
        title: lines[0] || '',
        artists: artists.length ? artists : lines[1] ? [lines[1]] : [],
        album: cells[2].innerText.trim(),
        added: cells[3].innerText.trim(),
        addedAt: isoDate(cells[3].innerText.trim()),
      });
    }
  };

  const started = Date.now();
  let lastSize = -1;
  let idle = 0;
  scroller.scrollTop = 0;
  await sleep(400);

  // Scroll by a little less than a screen at a time so no row is skipped over
  // between two frames, and stop once the bottom stops producing new rows.
  while (idle < 4 && Date.now() - started < 10 * 60 * 1000) {
    collect();
    if (rows.size === lastSize) idle++;
    else idle = 0;
    lastSize = rows.size;

    if (scroller.scrollTop + scroller.clientHeight >= scroller.scrollHeight - 8) {
      await sleep(500);
      collect();
      if (rows.size === lastSize) break;
    }
    scroller.scrollTop += Math.round(scroller.clientHeight * 0.7);
    await sleep(200);
    if (rows.size % 200 < 5) console.log(`XPlay: ${rows.size} songs so far…`);
  }
  collect();

  const ordered = [...rows.values()].sort((a, b) => a.position - b.position);
  const missing = [];
  for (let i = 1; i <= ordered.length; i++) {
    if (!rows.has(i)) missing.push(i);
  }
  if (missing.length) {
    console.warn(
      `XPlay: ${missing.length} row(s) were missed (${missing
        .slice(0, 10)
        .join(', ')}…). Scroll to the top and run this again.`,
    );
  }

  const payload = {
    source: 'spotify-web-player',
    capturedAt: new Date().toISOString(),
    count: ordered.length,
    // Newest first, exactly as the page lists them.
    tracks: ordered,
  };

  const blob = new Blob([JSON.stringify(payload, null, 1)], {
    type: 'application/json',
  });
  const url = URL.createObjectURL(blob);
  const a = document.createElement('a');
  a.href = url;
  a.download = 'spotify-liked-songs.json';
  document.body.appendChild(a);
  a.click();
  a.remove();
  setTimeout(() => URL.revokeObjectURL(url), 10000);

  console.log(
    `XPlay: captured ${ordered.length} liked songs, newest first. ` +
      'Saved as spotify-liked-songs.json — import it from XPlay.',
  );
})();
