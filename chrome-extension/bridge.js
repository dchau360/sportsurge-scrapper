// Isolated-world content script. Relays between the page-world hook
// (inject.js) and the background service worker, and in the top frame shows
// the Allow / Allow always / Deny / Block prompt as an extension iframe
// inside a closed shadow root, so the page can neither read nor click it.
(() => {
  'use strict';
  const EV_CFG = 'ssb-popup:cfg';
  const EV_REQ = 'ssb-popup:req';
  const EV_CMD = 'ssb-popup:cmd';
  const isTop = window === window.top;

  function toPage(name, obj) {
    window.dispatchEvent(new CustomEvent(name, { detail: JSON.stringify(obj) }));
  }

  function loadConfig() {
    chrome.runtime.sendMessage({ type: 'getConfig' }).then((cfg) => {
      if (cfg) toPage(EV_CFG, cfg);
    }).catch(() => {});
  }
  loadConfig();
  chrome.storage.onChanged.addListener((changes) => {
    if (Object.keys(changes).some((k) => k === "mode" || k.startsWith("rule:") || k.startsWith("pause:") || k.startsWith("site:"))) loadConfig();
  });

  window.addEventListener(EV_REQ, (e) => {
    let req;
    try { req = JSON.parse(e.detail); } catch (_) { return; }
    chrome.runtime.sendMessage(Object.assign({ type: 'popupRequest' }, req)).catch(() => {});
  });

  // ---- prompt UI (top frame only) ----------------------------------------
  let host = null;
  let stack = null;
  const frames = new Map();

  function ensureHost() {
    if (host && host.isConnected) return;
    host = document.createElement('ssb-popup-guard');
    host.setAttribute('style', [
      'all: initial', 'position: fixed', 'top: 12px', 'right: 12px',
      'z-index: 2147483647', 'display: block', 'width: 380px',
      'max-width: calc(100vw - 24px)', 'pointer-events: auto',
    ].map((s) => s + ' !important').join(';'));
    const root = host.attachShadow({ mode: 'closed' });
    stack = document.createElement('div');
    stack.setAttribute('style', 'display:flex;flex-direction:column;gap:8px;');
    root.appendChild(stack);
    (document.documentElement || document).appendChild(host);
  }

  function showPrompt(id) {
    if (frames.has(id)) return;
    const mount = () => {
      ensureHost();
      const f = document.createElement('iframe');
      f.src = chrome.runtime.getURL('prompt.html') + '?id=' + encodeURIComponent(id);
      f.setAttribute('allowtransparency', 'true');
      f.setAttribute('style', 'border:0;width:100%;height:150px;border-radius:12px;' +
        'box-shadow:0 8px 28px rgba(0,0,0,.35);background:transparent;color-scheme:normal;');
      stack.appendChild(f);
      frames.set(id, f);
    };
    if (document.documentElement) mount();
    else document.addEventListener('readystatechange', mount, { once: true });
  }

  function closePrompt(id) {
    const f = frames.get(id);
    if (f) { f.remove(); frames.delete(id); }
    if (host && frames.size === 0) { host.remove(); host = null; }
  }

  chrome.runtime.onMessage.addListener((msg) => {
    if (!msg || typeof msg !== 'object') return;
    if (msg.type === 'resubmit') toPage(EV_CMD, { type: 'resubmit', formId: msg.formId });
    if (!isTop) return;
    if (msg.type === 'showPrompt') showPrompt(msg.id);
    if (msg.type === 'closePrompt') closePrompt(msg.id);
  });

})();
