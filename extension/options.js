// Connecting to XPlay. The token is fetched from the app, not typed in.

const port = document.getElementById('port');
const status = document.getElementById('status');

const show = (message, good) => {
  status.textContent = message;
  status.className = good ? 'good' : 'bad';
};

const connect = () => {
  show('Connecting to XPlay…', true);
  chrome.runtime.sendMessage({ type: 'xplay.connect', port: Number(port.value) || 47713 }, (reply) => {
    void chrome.runtime.lastError;
    if (!reply) {
      show('The extension did not answer. Reload it from chrome://extensions.', false);
      return;
    }
    show(reply.message, reply.ok);
  });
};

chrome.storage.local.get({ port: 47713 }, (saved) => {
  port.value = saved.port;
  connect();
});

document.getElementById('connect').addEventListener('click', connect);
