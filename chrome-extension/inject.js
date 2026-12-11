// Runs in the page's own JavaScript world at document_start, in every frame.
// Wraps the ways a page can open a new window (window.open, target=_blank
// links, targeted forms, synthetic clicks on detached links) and checks the
// target host against the remembered pop-up rules, like PopupManager does in
// the Android, iOS and desktop apps:
//   Allow -> open normally, Block -> drop silently, otherwise -> hand the
//   request to bridge.js, which asks the user.
// Where prompts are turned off for the site, only Block rules apply and every
// other pop-up opens as normal.
// The rules and the "promptsOff" flag arrive from bridge.js (isolated world).
(() => {
  'use strict';
  if (window.__ssbPopupGuard) return;
  Object.defineProperty(window, '__ssbPopupGuard', { value: true });

  const EV_CFG = 'ssb-popup:cfg';   // bridge -> page: rules / promptsOff
  const EV_REQ = 'ssb-popup:req';   // page -> bridge: a pop-up attempt
  const EV_CMD = 'ssb-popup:cmd';   // bridge -> page: resubmit a held form

  // Keep our own references so the page cannot swap them out from under us.
  const origOpen = window.open;
  const origDispatch = EventTarget.prototype.dispatchEvent;
  const origAnchorClick = HTMLAnchorElement.prototype.click;
  const origFormSubmit = HTMLFormElement.prototype.submit;
  const origAddListener = EventTarget.prototype.addEventListener;
  const CustomEv = window.CustomEvent;
  const URLc = window.URL;
  const userActivation = navigator.userActivation;

  let rules = null;       // { host: 'Allow' | 'Block' } once loaded
  let promptsOff = false;
  const heldForms = new Map();
  let formSeq = 0;
  let bypassForm = null;

  origAddListener.call(window, EV_CFG, (e) => {
    try {
      const cfg = JSON.parse(e.detail);
      rules = cfg.rules || {};
      promptsOff = !!cfg.promptsOff;
    } catch (_) {}
  });

  origAddListener.call(window, EV_CMD, (e) => {
    try {
      const cmd = JSON.parse(e.detail);
      if (cmd.type === 'resubmit' && heldForms.has(cmd.formId)) {
        const form = heldForms.get(cmd.formId);
        heldForms.delete(cmd.formId);
        bypassForm = form;
        try { origFormSubmit.call(form); } finally { bypassForm = null; }
      }
    } catch (_) {}
  });

  function resolveUrl(raw) {
    const s = raw == null ? '' : String(raw).trim();
    if (!s) return null;
    try { return new URLc(s, document.baseURI); } catch (_) { return null; }
  }

  function isActive() {
    return !userActivation || userActivation.isActive;
  }

  // 'allow' | 'block' | 'ask'
  function decide(url) {
    if (!url) return promptsOff ? 'allow' : 'block';
    const scheme = url.protocol.replace(':', '').toLowerCase();
    if (scheme === 'about' || scheme === 'javascript' || !scheme) return promptsOff ? 'allow' : 'block';
    if (!rules) return 'ask'; // rules not loaded yet: let the background decide
    const host = url.hostname.toLowerCase();
    const p = host ? rules[host] : undefined;
    if (p === 'Block') return 'block';
    if (p === 'Allow') return 'allow';
    return promptsOff ? 'allow' : 'ask';
  }

  function send(kind, url, extra) {
    const detail = JSON.stringify(Object.assign({
      kind,
      url: url ? url.href : '',
      gesture: isActive(),
    }, extra || {}));
    origDispatch.call(window, new CustomEv(EV_REQ, { detail }));
  }

  // Named targets that point at an existing frame or a special name navigate
  // in place rather than opening a window.
  function opensNewWindow(target) {
    const t = (target || '').trim();
    if (!t) return false;
    const lower = t.toLowerCase();
    if (lower === '_self' || lower === '_parent' || lower === '_top') return false;
    if (lower === '_blank') return true;
    try {
      if (window.name === t) return false;
      for (let w = window; ; w = w.parent) {
        try { if (w.frames[t]) return false; } catch (_) {}
        if (w === w.parent) break;
      }
    } catch (_) {}
    return true;
  }

  function effectiveTarget(el) {
    // getAttribute: a form's .target can be shadowed by an input named "target".
    const own = el.getAttribute('target');
    if (own) return own;
    const base = document.querySelector('base[target]');
    return base ? base.getAttribute('target') : '';
  }

  // ---- window.open -------------------------------------------------------
  function guardedOpen(rawUrl, target, features) {
    if (target != null && String(target) !== '' && !opensNewWindow(String(target))) {
      return origOpen.apply(window, arguments);
    }
    const url = resolveUrl(rawUrl);
    const d = decide(url);
    if (d === 'allow') {
      if (isActive() || promptsOff) return origOpen.apply(window, arguments);
      // No user gesture: Chrome's own blocker would stop it, so let the
      // extension open it instead.
      send('open', url);
      return null;
    }
    if (d === 'block') {
      send('blocked', url);
      return null;
    }
    send('open', url);
    return null;
  }
  try {
    Object.defineProperty(guardedOpen, 'name', { value: 'open' });
    guardedOpen.toString = () => 'function open() { [native code] }';
  } catch (_) {}
  window.open = guardedOpen;

  // ---- link clicks -------------------------------------------------------
  function handleAnchor(a, ev) {
    if (!a || !a.hasAttribute('href')) return true;
    if (a.hasAttribute('download')) return true;
    if (!opensNewWindow(effectiveTarget(a))) return true;
    const url = resolveUrl(a.href);
    const d = decide(url);
    if (d === 'allow') {
      if (isActive() || promptsOff) return true;
      if (ev) ev.preventDefault();
      send('open', url);
      return false;
    }
    if (ev) ev.preventDefault();
    if (d === 'block') { send('blocked', url); return false; }
    send('open', url);
    return false;
  }

  function closestAnchor(node) {
    while (node && node.nodeType !== 1) node = node.parentNode;
    return node && node.closest ? node.closest('a[href], area[href]') : null;
  }

  origAddListener.call(window, 'click', (ev) => {
    if (ev.button !== 0) return;
    const a = closestAnchor(ev.target);
    if (!a) return;
    // Ctrl/Cmd/Shift-click on an ordinary link is the user asking for a new
    // tab: tell the background so its backstop leaves that tab alone.
    if ((ev.ctrlKey || ev.metaKey || ev.shiftKey) && ev.isTrusted) {
      const url = resolveUrl(a.href);
      if (url) send('user-open', url);
      return;
    }
    handleAnchor(a, ev);
  }, true);

  origAddListener.call(window, 'auxclick', (ev) => {
    if (ev.button !== 1 || !ev.isTrusted) return;
    const a = closestAnchor(ev.target);
    const url = a && resolveUrl(a.href);
    if (url) send('user-open', url);
  }, true);

  origAddListener.call(window, 'contextmenu', (ev) => {
    if (!ev.isTrusted) return;
    const a = closestAnchor(ev.target);
    const url = a && resolveUrl(a.href);
    if (url) send('user-open', url);
  }, true);

  // A link that is never attached to the page gets no click event at the
  // window, so wrap .click() and dispatchEvent() for detached links.
  HTMLAnchorElement.prototype.click = function () {
    if (!this.isConnected && !handleAnchor(this, null)) return;
    return origAnchorClick.apply(this, arguments);
  };
  EventTarget.prototype.dispatchEvent = function (ev) {
    if (this instanceof HTMLAnchorElement && !this.isConnected &&
        ev && ev.type === 'click' && !handleAnchor(this, null)) {
      return false;
    }
    return origDispatch.apply(this, arguments);
  };

  // ---- forms -------------------------------------------------------------
  function handleForm(form, submitter, ev) {
    if (form === bypassForm) return true;
    const target = (submitter && submitter.getAttribute('formtarget')) || effectiveTarget(form);
    if (!opensNewWindow(target)) return true;
    const action = (submitter && submitter.getAttribute('formaction')) || form.getAttribute('action') || document.URL;
    const method = ((submitter && submitter.getAttribute('formmethod')) || form.method || 'get').toLowerCase();
    let url = resolveUrl(action);
    if (url && method === 'get') {
      try {
        const fd = new FormData(form, submitter || undefined);
        url.search = new URLSearchParams(fd).toString();
      } catch (_) {}
    }
    const d = decide(url);
    if (d === 'allow' && (isActive() || promptsOff)) return true;
    if (ev) ev.preventDefault();
    if (d === 'block') { send('blocked', url); return false; }
    if (method === 'get') {
      send('open', url);
    } else {
      const formId = ++formSeq;
      heldForms.set(formId, form);
      send('open', url, { formId });
    }
    return false;
  }

  origAddListener.call(window, 'submit', (ev) => {
    const form = ev.target;
    if (form instanceof HTMLFormElement) handleForm(form, ev.submitter, ev);
  }, true);

  HTMLFormElement.prototype.submit = function () {
    if (!handleForm(this, null, null)) return;
    return origFormSubmit.apply(this, arguments);
  };
})();
