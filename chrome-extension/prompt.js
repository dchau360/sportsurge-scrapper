// The prompt runs as an extension page inside an iframe, so the page that
// opened the pop-up cannot read it or click its buttons. Clicks in the first
// half second are ignored, so a page cannot trick the user into a fast
// click landing on "Allow always".
const id = new URLSearchParams(location.search).get('id');
const buttons = [...document.querySelectorAll('button')];
const shownAt = Date.now();

chrome.runtime.sendMessage({ type: 'getPrompt', id }).then((req) => {
  if (!req) return;
  document.getElementById('host').textContent = req.host || 'a new window';
  document.getElementById('url').textContent = req.url;
  document.getElementById('url').title = req.url;
  if (req.sourceHost) document.getElementById('source').textContent = req.sourceHost;
  if (!req.host) {
    // No host to remember (data:, blob: ...): only one-time choices make sense.
    for (const b of buttons) {
      if (b.dataset.action === 'allowAlways' || b.dataset.action === 'block') b.disabled = true;
    }
  } else {
    document.querySelector('[data-action="block"]').title = 'Always block pop-ups to ' + req.host;
    document.querySelector('[data-action="allowAlways"]').title = 'Always allow pop-ups to ' + req.host;
  }
});

for (const b of buttons) {
  b.addEventListener('click', (e) => {
    if (!e.isTrusted || Date.now() - shownAt < 500) return;
    buttons.forEach((x) => { x.disabled = true; });
    chrome.runtime.sendMessage({ type: 'resolvePrompt', id, action: b.dataset.action });
  });
}
