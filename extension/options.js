// The two settings the extension has, and a way to prove they are right.

const port = document.getElementById('port');
const token = document.getElementById('token');
const status = document.getElementById('status');

const show = (message, good) => {
  status.textContent = message;
  status.className = good ? 'good' : 'bad';
};

const current = () => ({
  port: Number(port.value) || 47713,
  token: token.value.trim(),
});

chrome.storage.local.get({ port: 47713, token: '' }, (saved) => {
  port.value = saved.port;
  token.value = saved.token;
});

document.getElementById('save').addEventListener('click', () => {
  const config = current();
  if (!config.token) {
    show('Paste the token from XPlay first.', false);
    return;
  }
  chrome.storage.local.set(config, () => show('Saved.', true));
});

// Deliberately tests what is typed rather than what is stored, so a wrong
// number can be corrected before it is kept.
document.getElementById('test').addEventListener('click', () => {
  show('Asking XPlay…', true);
  chrome.runtime.sendMessage(
    { type: 'xplay.test', config: current() },
    (reply) => {
      void chrome.runtime.lastError;
      if (!reply) {
        show('The extension did not answer. Reload it from chrome://extensions.', false);
        return;
      }
      show(reply.message, reply.ok);
    },
  );
});
