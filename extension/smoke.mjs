// Checks the extension outside the browser.
//
//   node extension/smoke.mjs
//
// 1. Every script parses, and the worker's top level runs against a stub of
//    the extension API.
// 2. page.js, run against a simulated player, collects a whole file: the
//    player answers seeks with UMP responses carrying audio and video pieces
//    out of order and with overlaps, and what comes back must be the original
//    bytes exactly. This is the logic that matters and the one a typo breaks
//    silently.
//
// It cannot check what YouTube serves; that is what pressing the button is for.

import fs from 'fs';
import path from 'path';
import vm from 'vm';
import { fileURLToPath } from 'url';

const here = path.dirname(fileURLToPath(import.meta.url));
const read = (name) => fs.readFileSync(path.join(here, name), 'utf8');
let failures = 0;
const check = (ok, what) => {
  console.log(`${ok ? 'ok  ' : 'FAIL'} ${what}`);
  if (!ok) failures++;
};

// ---------------------------------------------------------------- 1. parsing

for (const name of ['background.js', 'content.js', 'page.js', 'services.js', 'spotify-page.js', 'options.js']) {
  try {
    new vm.Script(read(name), { filename: name });
    check(true, `${name} parses`);
  } catch (error) {
    check(false, `${name} parses: ${error.message}`);
  }
}
JSON.parse(read('manifest.json'));
check(true, 'manifest.json parses');

const listener = () => ({ addListener() {} });
globalThis.chrome = {
  runtime: { onMessage: listener(), onConnect: listener(), onStartup: listener(), onInstalled: listener(), lastError: null, openOptionsPage() {} },
  action: { onClicked: listener() },
  alarms: { create() {}, onAlarm: listener() },
  storage: { local: { get: (d, done) => done(d), set: (_v, done) => done && done() } },
  tabs: {},
};
vm.runInThisContext(read('background.js'), { filename: 'background.js' });
const fmt = globalThis.__xplay.describeFormat({ mimeType: 'audio/webm; codecs="opus"', bitrate: 135000, itag: 251 });
check(fmt.container === 'webm' && fmt.codec === 'opus' && fmt.bitrateKbps === 135, 'opus in webm is described as such');
const aac = globalThis.__xplay.describeFormat({ mimeType: 'audio/mp4; codecs="mp4a.40.2"', bitrate: 129000 });
check(aac.container === 'm4a' && aac.codec === 'aac', 'aac in mp4 is described as m4a');

const resultsPage = { contents: [{ videoRenderer: { videoId: 'abcdefghijk', title: { runs: [{ text: 'A; B' }] }, lengthText: { simpleText: '2:05' }, thumbnail: {} } }, { adSlotRenderer: {} }] };
const found = globalThis.__xplay.videosInResults(`<script>var ytInitialData = ${JSON.stringify(resultsPage)};</script>`);
check(found.length === 1 && found[0].videoId === 'abcdefghijk' && !found[0].thumbnail, "YouTube's results page is read");
check(globalThis.__xplay.videosInResults('<html>consent</html>') === null, 'a page that is not results is told apart from no results');

// The streaming services: which pages get a button, and reading Spotify's list.
const servicesWorld = {
  location: { hostname: 'open.spotify.com', pathname: '/' },
  document: { getElementById: () => null, querySelector: () => null, querySelectorAll: () => [] },
  setInterval() {},
  chrome: globalThis.chrome,
};
vm.runInNewContext(read('services.js'), servicesWorld, { filename: 'services.js' });
const { spotify, deezer, yandex, zvuk, readEmbed, clockMs, trackIdIn, shownDates } = servicesWorld.__xplayServices;
const kinds = (service, paths) => paths.map((p) => (service.match(p) || {}).kind || '-').join(' ');
check(kinds(spotify, ['/track/a1', '/intl-ru/album/b2', '/playlist/c3', '/collection/tracks', '/search']) === 'track album playlist liked -', 'Spotify pages are recognised');
check(kinds(deezer, ['/en/track/1', '/album/2', '/ru/playlist/3', '/en/']) === 'track album playlist -', 'Deezer pages are recognised');
check(kinds(yandex, ['/album/1/track/2', '/album/1', '/users/a/playlists/3', '/playlists/ch.4-5', '/chart']) === 'track album playlist playlist -', 'Yandex Music pages are recognised');
check(kinds(zvuk, ['/track/1', '/release/2', '/playlist/3', '/']) === 'track release playlist -', 'Zvuk pages are recognised');
check(trackIdIn('/track/3Tu7uWBecS6GsLsL8UONKn') === '3Tu7uWBecS6GsLsL8UONKn' && trackIdIn('/playlist/a?uid=1&uri=spotify%3Atrack%3A3Tu7uWBecS6GsLsL8UONKn') === '3Tu7uWBecS6GsLsL8UONKn' && trackIdIn('/album/4aawyAB9vmqN3uQ7FjRGTy') === null, 'a track is found in every kind of link');
check(clockMs('3:45') === 225000 && clockMs('1:02:03') === 3723000 && clockMs('') === 0, 'running times are read');
const embed = { props: { pageProps: { state: { data: { entity: { name: 'Mix' } } } } } };
check(readEmbed(`<script id="__NEXT_DATA__" type="application/json">${JSON.stringify(embed)}</script>`).name === 'Mix', "Spotify's embed page is read");

// Spotify's dates: the page's own answers go past, and the button asks for them.
const heard = {};
const songId = '3Tu7uWBecS6GsLsL8UONKn';
const contents = { data: { playlistV2: { content: { items: [{ addedAt: { isoString: '2020-09-26T05:51:36Z' }, itemV2: { data: { uri: `spotify:track:${songId}`, albumOfTrack: { uri: 'spotify:album:4aawyAB9vmqN3uQ7FjRGTy' } } } }] } } } };
const datesWorld = {
  Request: class {},
  CustomEvent: class { constructor(type, { detail }) { Object.assign(this, { type, detail }); } },
  document: {
    addEventListener: (type, listen) => { heard[type] = listen; },
    dispatchEvent: (event) => heard[event.type] && heard[event.type](event),
  },
  fetch: async () => new Response(JSON.stringify(contents)),
};
datesWorld.window = datesWorld;
vm.runInNewContext(read('spotify-page.js'), datesWorld, { filename: 'spotify-page.js' });
const passed = await datesWorld.fetch('https://api-partner.spotify.com/pathfinder/v2/query', { body: '{"variables":{"uri":"spotify:playlist:abc"},"operationName":"fetchPlaylistContents"}' });
check((await passed.json()).data, "Spotify's page still gets its answer");
await new Promise((resolve) => setTimeout(resolve, 20));
let dates = null;
heard['xplay-dates'] = (event) => { dates = JSON.parse(event.detail); };
heard['xplay-dates-wanted']({ detail: JSON.stringify({ list: 'abc', ids: [songId] }) });
check(JSON.stringify(dates) === JSON.stringify([[songId, '2020-09-26T05:51:36Z']]), 'the dates songs were added are kept, per playlist');
const other = '4iV5W9uYEdYUVa79Axb7Rh';
const ask = (ids) => heard['xplay-dates-wanted']({ detail: JSON.stringify({ list: 'liked', ids }) });
ask([songId, other]);
check(dates.length === 0, 'and a playlist that shares a song is not taken for Liked Songs');
for (const body of ['{"variables":{"uri":"spotify:user:me:collection"},"operationName":"fetchPlaylistContents"}', '{"variables":{"offset":0},"operationName":"fetchLibraryTracks"}', '{"variables":{"uri":"spotify:playlist:hidden"},"operationName":"fetchPlaylistContents"}']) {
  datesWorld.__xplayDates.lists.clear();
  await datesWorld.fetch('https://api-partner.spotify.com/pathfinder/v2/query', { body });
  await new Promise((resolve) => setTimeout(resolve, 20));
  ask([songId]);
  check(dates.length === 1, `Liked Songs are dated when asked for as ${JSON.parse(body).variables.uri || 'the library'}`);
}
const today = new Date('2027-01-01T18:00:00Z');
const shownAs = (lang, text) => (shownDates(lang, today)(text) || '').slice(0, 10);
check(shownAs('en', '29 Nov 2026') === '2026-11-29' && shownAs('en', 'Nov 29, 2026') === '2026-11-29' && shownAs('en', '3 days ago') === '2026-12-29', 'the date column is read in English');
check(shownAs('ru', '29 нояб. 2026 г.') === '2026-11-29' && shownAs('ru', '10 часов назад') === '2027-01-01' && shownAs('ru', '2 недели назад') === '2026-12-18', 'and in Russian');
check(shownAs('en', 'Rumours') === '' && shownAs('en', '') === '', 'and nothing else is taken for a date');

// --------------------------------------------------------- 2. collecting a file

const VIDEO_ID = 'abcdefghijk';
const AUDIO_ITAG = 251;
const VIDEO_ITAG = 399;
const DURATION = 200;
const file = new Uint8Array(1_234_567).map((_, i) => (i * 7 + (i >> 9)) & 0xff);
const SEGMENT = 50_000;

const varint = (n) => {
  const out = [];
  while (n > 127) {
    out.push((n & 0x7f) | 0x80);
    n = Math.floor(n / 128);
  }
  out.push(n);
  return out;
};
const field = (number, value) =>
  typeof value === 'number'
    ? [...varint(number * 8), ...varint(value)]
    : [...varint(number * 8 + 2), ...varint(value.length), ...value];
const umpInt = (n) => {
  if (n < 128) return [n];
  if (n < 16384) return [0x80 | (n & 0x3f), n >> 6];
  return [0xf0, n & 0xff, (n >> 8) & 0xff, (n >> 16) & 0xff, (n >>> 24) & 0xff];
};
const part = (type, payload) => [...umpInt(type), ...umpInt(payload.length), ...payload];
const ascii = (s) => [...s].map((c) => c.charCodeAt(0));

let headerId = 0;
/** A player response holding [ranges] of the audio and some video noise. */
const response = (ranges) => {
  const bytes = [];
  bytes.push(...part(42, [...field(1, ascii(VIDEO_ID)), ...field(2, field(1, AUDIO_ITAG)), ...field(5, ascii('audio/webm; codecs="opus"'))]));
  for (const [start, end] of ranges) {
    const id = ++headerId % 200;
    bytes.push(...part(20, [...field(1, id), ...field(2, ascii(VIDEO_ID)), ...field(3, AUDIO_ITAG), ...field(6, start)]));
    // Split into two media parts, as the server does.
    const mid = start + Math.floor((end - start) / 2);
    bytes.push(...part(21, [id, ...file.subarray(start, mid)]));
    bytes.push(...part(21, [id, ...file.subarray(mid, end)]));
    bytes.push(...part(22, [id]));
    // Video for the same stretch, which must not end up in the file.
    const vid = ++headerId % 200;
    bytes.push(...part(20, [...field(1, vid), ...field(2, ascii(VIDEO_ID)), ...field(3, VIDEO_ITAG), ...field(6, start)]));
    bytes.push(...part(21, [vid, ...new Uint8Array(1000).fill(0xee)]));
  }
  return new Uint8Array(bytes);
};

// A player that, on every seek, fetches the next few segments from there —
// and overlaps the previous request, the way a readahead does.
const messages = [];
const fakeWindow = {
  location: { href: `https://www.youtube.com/watch?v=${VIDEO_ID}`, hostname: 'www.youtube.com', origin: 'https://www.youtube.com' },
  addEventListener(type, fn) {
    if (type === 'message') messages.push(fn);
  },
  postMessage(data, _origin, transfer) {
    for (const fn of messages) fn({ source: fakeWindow, data });
    if (data.from === 'page') outbox.push(data);
  },
  fetch: async () => ({ ok: true, clone: () => ({ arrayBuffer: async () => new ArrayBuffer(0) }) }),
};
const outbox = [];
const video = { currentTime: 0, duration: DURATION, paused: true, play: async () => {} };
const pending = [];
const serveFrom = (seconds) => {
  const startByte = Math.floor((Math.floor((seconds / DURATION) * file.length) - 7000) / SEGMENT) * SEGMENT;
  const ranges = [];
  for (let s = Math.max(0, startByte); s < file.length && ranges.length < 4; s += SEGMENT) {
    ranges.push([s, Math.min(file.length, s + SEGMENT)]);
  }
  // Out of order on purpose.
  ranges.reverse();
  const body = response(ranges);
  pending.push(
    fakeWindow.fetch('https://rr1---sn-x.googlevideo.com/videoplayback?sabr=1', { method: 'POST' }),
  );
  return body;
};
let nextBody = null;
const player = {
  classList: { contains: () => false },
  getPlayerResponse: () => ({
    videoDetails: { videoId: VIDEO_ID, title: 'A song', author: 'Someone - Topic', lengthSeconds: String(DURATION), thumbnail: { thumbnails: [] } },
    playabilityStatus: { status: 'OK' },
    streamingData: {
      adaptiveFormats: [
        { itag: AUDIO_ITAG, mimeType: 'audio/webm; codecs="opus"', bitrate: 140000, contentLength: String(file.length) },
        { itag: VIDEO_ITAG, mimeType: 'video/mp4', bitrate: 900000, contentLength: '99999999' },
      ],
    },
  }),
  seekTo(seconds) {
    video.currentTime = seconds;
    nextBody = serveFrom(seconds);
    fakeWindow.fetch('https://rr1---sn-x.googlevideo.com/videoplayback?sabr=1');
  },
  mute() {},
  unMute() {},
  isMuted: () => false,
  setPlaybackQualityRange() {},
  pauseVideo() {},
  loadVideoById() {},
};
// The network under the hook: hands out whichever body the last seek asked for.
const network = async () => {
  const body = nextBody || response([[0, SEGMENT]]);
  nextBody = null;
  return { ok: true, clone: () => ({ arrayBuffer: async () => body.buffer.slice(body.byteOffset, body.byteOffset + body.byteLength) }) };
};
fakeWindow.fetch = network;
fakeWindow.document = {
  getElementById: (id) => (id === 'movie_player' ? player : null),
  querySelector: (s) => (s.includes('video') ? video : null),
};

const context = vm.createContext({
  window: fakeWindow,
  document: fakeWindow.document,
  location: fakeWindow.location,
  TextDecoder,
  setTimeout,
  clearTimeout,
  Date,
  Math,
  Promise,
  Uint8Array,
  ArrayBuffer,
  Map,
  Set,
  Error,
  Number,
  String,
  Boolean,
  Object,
  console,
});
vm.runInContext(read('page.js'), context, { filename: 'page.js' });
// The hooked fetch is what the player now calls.
const hooked = fakeWindow.fetch;
player.seekTo = (seconds) => {
  video.currentTime = seconds;
  nextBody = serveFrom(seconds);
  hooked('https://rr1---sn-x.googlevideo.com/videoplayback?sabr=1');
};
video.play = async () => {
  video.paused = false;
  player.seekTo(video.currentTime);
};
// The player's first request on its own.
hooked('https://rr1---sn-x.googlevideo.com/videoplayback?sabr=1');

const started = Date.now();
fakeWindow.postMessage({ channel: 'xplay', from: 'content', id: 't1', kind: 'harvest', videoId: VIDEO_ID });
let result = null;
while (Date.now() - started < 60000) {
  result = outbox.find((m) => m.kind === 'harvested');
  if (result) break;
  await new Promise((r) => setTimeout(r, 50));
}
check(Boolean(result && result.ok), `harvest finished${result && !result.ok ? ': ' + result.message : ''}`);
if (result && result.ok) {
  const got = new Uint8Array(result.buffer);
  check(got.length === file.length, `file is the right length (${got.length} of ${file.length})`);
  check(got.every((b, i) => b === file[i]), 'file is byte-for-byte the original');
  check(result.format.itag === AUDIO_ITAG, 'the audio stream was the one kept, not the video');
  check(outbox.some((m) => m.kind === 'progress'), 'progress was reported on the way');
}

console.log(failures ? `\n${failures} check(s) failed` : '\nall checks passed');
process.exit(failures ? 1 : 0);
