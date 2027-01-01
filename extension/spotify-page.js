// Runs inside Spotify's own page, before it loads.
//
// Spotify shows the date a song was added as "3 weeks ago", in the page's
// language. The exact date is in the list the page downloads to draw those
// rows, so this keeps it as it goes past: song id and date, per list, in this
// tab's memory. It sends no requests of its own and reads nothing else.
// services.js asks for a list's dates when its button is pressed.

(() => {
  /**
   * Dates by list, then by song id. A list is a playlist's id, or whatever the
   * request calls itself: Liked Songs has gone by several names.
   */
  const lists = new Map();

  /** Which list a request asks about. */
  const listOf = (body) => {
    const playlist = /spotify:playlist:([A-Za-z0-9]+)/.exec(body);
    if (playlist) return playlist[1];
    const collection = /spotify:[\w:%.-]*collection[\w:%.-]*/.exec(body);
    if (collection) return collection[0];
    return (/"operationName":"([^"]*)"/.exec(body) || [])[1] || 'unnamed';
  };

  const OWN_LIST = /collection|library|liked/i;

  /**
   * The dates for [list], or for Liked Songs. Those are kept under a name this
   * cannot be sure of, so they are the list holding most of the songs [ids] on
   * the page. A playlist has to hold nearly all of them to be taken for it.
   */
  const datesFor = ({ list, ids }) => {
    if (list !== 'liked') return lists.get(list) || new Map();
    const merged = new Map();
    for (const [name, dates] of lists) {
      const covered = ids.filter((id) => dates.has(id)).length;
      if (OWN_LIST.test(name) || covered >= ids.length * 0.9) {
        for (const [id, date] of dates) merged.set(id, date);
      }
    }
    return merged;
  };

  const remember = (list, json) => {
    const dates = lists.get(list) || new Map();
    const walk = (node) => {
      if (!node || typeof node !== 'object') return;
      const date = (node.addedAt && node.addedAt.isoString) || node.addedAt || node.added_at;
      if (typeof date === 'string' && /^\d{4}-\d\d-\d\dT/.test(date)) {
        const song = /spotify:track:([A-Za-z0-9]{22})/.exec(JSON.stringify(node));
        if (song) dates.set(song[1], date);
        return;
      }
      for (const value of Object.values(node)) walk(value);
    };
    walk(json);
    if (dates.size) lists.set(list, dates);
  };

  const original = window.fetch;
  window.fetch = function (input, init) {
    const answer = original.apply(this, arguments);
    try {
      const url = String((input && input.url) || input);
      if (/\/pathfinder\//.test(url)) {
        const asked =
          init && typeof init.body === 'string'
            ? Promise.resolve(init.body)
            : input instanceof Request
              ? input.clone().text()
              : Promise.resolve(decodeURIComponent(url));
        // Copied as it arrives: once the page has read it there is nothing left.
        const copy = answer.then((response) => response.clone());
        Promise.all([asked, copy])
          .then(async ([body, response]) => {
            const list = listOf(body);
            if (response.ok) remember(list, await response.json());
          })
          .catch(() => {});
      }
    } catch {
      // Whatever went wrong here is not the page's problem.
    }
    return answer;
  };

  document.addEventListener('xplay-dates-wanted', (event) => {
    const dates = datesFor(JSON.parse(event.detail));
    document.dispatchEvent(new CustomEvent('xplay-dates', { detail: JSON.stringify([...dates]) }));
  });

  // For tests run outside the browser.
  globalThis.__xplayDates = { lists, remember, listOf, datesFor };
})();
