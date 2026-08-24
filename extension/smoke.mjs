// Loads the service worker outside Chrome and checks its wiring.
//
// It exists because a missing name in a service worker is invisible until the
// moment it runs: `node --check` is happy with a call to a function that was
// never defined, Chrome only complains when the button is pressed, and the
// error arrives as "Failed" halfway through a save. One of those shipped —
// `containerOf` was deleted by an edit to the block above it — and this is what
// would have caught it.
//
// It does not touch the network and cannot check what googlevideo will serve.
// What it proves is that the module loads, every function the save path calls
// exists, and the stream choice and attempt matrix are the ones intended.
//
//   node extension/smoke.mjs

import fs from 'fs';
import path from 'path';
import { fileURLToPath } from 'url';

const here = path.dirname(fileURLToPath(import.meta.url));

// Enough of the extension API to let the worker's top level run.
globalThis.chrome = {
  runtime: { onMessage: { addListener() {} }, openOptionsPage() {}, lastError: null },
  action: { onClicked: { addListener() {} } },
  storage: { local: { get: (defaults, done) => done(defaults) } },
  tabs: { sendMessage() {}, onRemoved: { addListener() {} } },
  webRequest: { onBeforeRequest: { addListener() {} } },
  declarativeNetRequest: { updateSessionRules: async () => {} },
};

const source = fs.readFileSync(path.join(here, 'background.js'), 'utf8');

const wanted = [
  'chooseFormat',
  'candidateUrls',
  'variantsOf',
  'agentFor',
  'containerOf',
  'codecOf',
  'withRange',
  'fetchStream',
  'firstThatServes',
  'save',
  'status',
  'test',
  'callApp',
  'installAgentRules',
  'watchFor',
  'askNative',
  'askNatives',
];

const worker = await import(
  'data:text/javascript,' +
    encodeURIComponent(`${source}\nexport {${wanted.join(',')}};`)
);

const failures = [];
const check = (what, condition) => {
  if (!condition) failures.push(what);
};

for (const name of wanted) {
  check(`${name} is defined`, typeof worker[name] === 'function');
}

const formats = [
  {
    itag: 251,
    mimeType: 'audio/webm; codecs="opus"',
    bitrate: 141000,
    url: 'https://r1.googlevideo.com/videoplayback?itag=251&c=TVHTML5',
    authed: false,
    client: 'TVHTML5',
  },
  {
    itag: 140,
    mimeType: 'audio/mp4; codecs="mp4a.40.2"',
    bitrate: 129000,
    url: 'https://r1.googlevideo.com/videoplayback?itag=140&c=WEB',
    authed: true,
    client: 'WEB',
  },
  {
    itag: 251,
    mimeType: 'audio/webm; codecs="opus"',
    bitrate: 141000,
    url: 'https://r2.googlevideo.com/videoplayback?itag=251&c=ANDROID_VR',
    authed: false,
    client: 'ANDROID_VR',
  },
];

// Opus wins over AAC even when AAC is nearer the asked-for bitrate.
const chosen = worker.chooseFormat(formats, 160);
check('picks the Opus stream', chosen.itag === 251);
check('names the container', worker.containerOf(chosen) === 'webm');
check('names the codec', worker.codecOf(chosen) === 'opus');

// Every URL on offer is a candidate, the chosen stream's first.
const candidates = worker.candidateUrls(chosen, formats, {
  251: 'https://r3.googlevideo.com/videoplayback?itag=251&pot=seen',
});
check('keeps every distinct URL', candidates.length === 4);
check('starts with the chosen one', candidates[0].url.includes('c=TVHTML5'));
check(
  'remembers which client each came from',
  candidates.some((one) => one.client === 'ANDROID_VR'),
);

// The attempt matrix: token, User-Agent and session, best guess first.
const variants = worker.variantsOf(candidates[0], 'TOKEN');
check('tries eight shapes', variants.length === 8);
check(
  'leads with the token and the matching agent',
  variants[0].url.includes('pot=TOKEN') && variants[0].url.includes('xplayua=tv'),
);
check(
  'ends with the bare URL',
  !variants[7].url.includes('pot=') && !variants[7].url.includes('xplayua='),
);
check(
  'a browser client is never given an agent to fake',
  worker
    .variantsOf({ url: 'https://x/videoplayback?c=WEB', itag: '140', client: 'WEB' }, null)
    .every((one) => !one.url.includes('xplayua=')),
);

// Ranges go in the query, which is how the player asks.
check(
  'asks for a range in the query string',
  worker.withRange('https://x/videoplayback?itag=251', 0, 99).endsWith('range=0-99'),
);

if (failures.length) {
  console.error('FAILED:');
  for (const failure of failures) console.error(`  - ${failure}`);
  process.exit(1);
}
console.log(`ok — ${wanted.length} names, ${candidates.length} candidates, ${variants.length} attempts`);
