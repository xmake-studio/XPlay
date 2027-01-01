// The window under the toolbar icon: whether XPlay is there, and the page being
// looked at with the same save its own button does.

const $ = (id) => document.getElementById(id);

const DEFAULT_PORT = 47713;

const ask = (message) =>
  new Promise((resolve) => {
    chrome.runtime.sendMessage(message, (answer) => {
      void chrome.runtime.lastError;
      resolve(answer || { ok: false, message: 'The extension did not answer. Close this and open it again.' });
    });
  });

const askTab = (tabId, message) =>
  new Promise((resolve) => {
    chrome.tabs.sendMessage(tabId, message, (answer) => {
      void chrome.runtime.lastError;
      resolve(answer || null);
    });
  });

const activeTab = async () => (await chrome.tabs.query({ active: true, currentWindow: true }))[0];

const KINDS = {
  video: 'YouTube video',
  track: 'Track',
  album: 'Album',
  release: 'Album',
  playlist: 'Playlist',
  artist: 'Artist',
  liked: 'Liked Songs',
};

let tabId = null;
let connected = false;
let watching = 0;

const show = (section) => {
  for (const id of ['problem', 'page', 'nothing']) $(id).hidden = id !== section;
};

const setStatus = (state, text) => {
  $('status').dataset.state = state;
  $('status-text').textContent = text;
  $('status-text').title = text;
};

/** Draws what the page's own button says. */
const drawPage = (page) => {
  $('page-kind').textContent = KINDS[page.kind] || '';
  $('page-title').textContent = page.title || '';
  const button = $('save');
  button.dataset.state = page.state;
  button.textContent = page.label;
  button.disabled = page.state === 'working';
  const note = $('page-note');
  note.dataset.state = page.state;
  note.textContent = page.note && page.note !== page.label ? page.note : '';
};

const readPage = async () => {
  const page = tabId === null ? null : await askTab(tabId, { type: 'xplay.page' });
  if (!connected) return;
  if (!page || !page.ok) {
    show('nothing');
    return;
  }
  show('page');
  drawPage(page);
};

/** Follows a save for as long as this window is open. It goes on without it. */
const watch = () => {
  clearInterval(watching);
  watching = setInterval(readPage, 500);
};

const showWork = (reply) => {
  $('work').textContent = reply.working ? `Fetching “${reply.working}” for XPlay` : '';
  $('work').title = reply.working ? 'A background YouTube tab is open for this and closes by itself.' : '';
};

const connect = async () => {
  setStatus('busy', 'Connecting…');
  // Anything longer is XPlay asking whether to let this browser in.
  const asking = setTimeout(() => setStatus('busy', 'Allow this browser in XPlay'), 3000);
  const reply = await ask({ type: 'xplay.connect', port: Number($('port').value) || DEFAULT_PORT });
  clearTimeout(asking);
  connected = reply.ok;
  if (!reply.ok) {
    setStatus('bad', reply.reason === 'offline' ? 'XPlay is not running' : 'Not connected');
    $('problem-text').textContent =
      reply.reason === 'offline' ? 'Start XPlay on this computer, then try again.' : reply.message;
    show('problem');
    return;
  }
  setStatus('good', `Connected to ${reply.device || 'XPlay'}`);
  showWork(reply);
  await readPage();
  watch();
};

$('save').addEventListener('click', async () => {
  $('save').disabled = true;
  await askTab(tabId, { type: 'xplay.pageSave' });
  await readPage();
});

$('retry').addEventListener('click', connect);

$('settings').addEventListener('click', () => {
  const open = $('advanced').hidden;
  $('advanced').hidden = !open;
  $('settings').setAttribute('aria-expanded', String(open));
  if (open) $('port').focus();
});

$('apply').addEventListener('click', connect);
$('port').addEventListener('keydown', (event) => {
  if (event.key === 'Enter') connect();
});

for (const link of document.querySelectorAll('#sites a')) {
  link.addEventListener('click', (event) => {
    event.preventDefault();
    chrome.tabs.create({ url: link.href });
    window.close();
  });
}

(async () => {
  $('version').textContent = `v${chrome.runtime.getManifest().version}`;
  const saved = await chrome.storage.local.get({ port: DEFAULT_PORT });
  $('port').value = saved.port;
  tabId = (await activeTab())?.id ?? null;
  await connect();
})();
