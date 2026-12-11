// Service worker: decides what to do with pop-up attempts reported by the
// content scripts, keeps the queue of prompts waiting for an answer, applies
// the user's choice, and closes new tabs that slipped past the page hook
// (pop-unders opened through a path inject.js could not wrap).
import { getRules, getPolicy, setPolicy, isActiveOn, normHost, seedDefaults } from './rules.js';

const DENY_COOLDOWN_MS = 10_000; // same as the apps' "Deny" cooldown
const MAX_PENDING_PER_TAB = 3;   // same cap as the iOS queue
const USER_OPEN_GRACE_MS = 5_000;

chrome.runtime.onInstalled.addListener(() => { seedDefaults(); });
chrome.runtime.onStartup.addListener(() => { seedDefaults(); });

// ---- session state (survives the worker sleeping, not a browser restart) --
async function session(key, fallback) {
  const got = await chrome.storage.session.get(key);
  return got[key] ?? fallback;
}
async function saveSession(obj) { await chrome.storage.session.set(obj); }

// Session state is read-modify-write, so run the entry points one at a time.
let chain = Promise.resolve();
function serial(fn) {
  const run = chain.then(fn, fn);
  chain = run.catch(() => {});
  return run;
}

function hostOf(url) {
  try { return normHost(new URL(url).hostname); } catch (_) { return ''; }
}
function schemeOf(url) {
  try { return new URL(url).protocol.replace(':', '').toLowerCase(); } catch (_) { return ''; }
}

async function topHostOf(tabId, fallbackUrl) {
  try {
    const tab = await chrome.tabs.get(tabId);
    return hostOf(tab.url || tab.pendingUrl || fallbackUrl || '');
  } catch (_) {
    return hostOf(fallbackUrl || '');
  }
}

// ---- badge: pop-ups blocked on the current page ---------------------------
async function countBlocked(tabId) {
  if (tabId == null || tabId < 0) return;
  const counts = await session('blockedCounts', {});
  counts[tabId] = (counts[tabId] || 0) + 1;
  await saveSession({ blockedCounts: counts });
  chrome.action.setBadgeBackgroundColor({ tabId, color: '#d93025' }).catch(() => {});
  chrome.action.setBadgeText({ tabId, text: String(counts[tabId]) }).catch(() => {});
}

async function resetTab(tabId) {
  const counts = await session('blockedCounts', {});
  if (counts[tabId]) { delete counts[tabId]; await saveSession({ blockedCounts: counts }); }
  chrome.action.setBadgeText({ tabId, text: '' }).catch(() => {});
  const pending = await session('pending', {});
  let changed = false;
  for (const [id, p] of Object.entries(pending)) {
    if (p.tabId === tabId) { delete pending[id]; changed = true; }
  }
  if (changed) await saveSession({ pending });
}

chrome.webNavigation.onCommitted.addListener((d) => {
  if (d.frameId === 0) { serial(() => resetTab(d.tabId)); updateIcon(d.tabId, d.url); }
});

// ---- toolbar icon: grey where prompts are off ------------------------------
const ICON_ON = { 16: 'icons/icon16.png', 32: 'icons/icon32.png', 48: 'icons/icon48.png', 128: 'icons/icon128.png' };
const ICON_OFF = { 16: 'icons/off16.png', 32: 'icons/off32.png', 48: 'icons/off48.png', 128: 'icons/off128.png' };

async function updateIcon(tabId, url) {
  const host = hostOf(url || '');
  const on = host ? await isActiveOn(host) : false;
  chrome.action.setIcon({ tabId, path: on ? ICON_ON : ICON_OFF }).catch(() => {});
  chrome.action.setTitle({ tabId, title: on ? 'Pop-up Guard: asking about pop-ups here' : 'Pop-up Guard: only Block rules apply here' }).catch(() => {});
}

async function updateAllIcons() {
  for (const tab of await chrome.tabs.query({})) updateIcon(tab.id, tab.url || tab.pendingUrl);
}

chrome.storage.onChanged.addListener((changes, area) => {
  if (area !== 'sync') return;
  if (Object.keys(changes).some((k) => k === 'mode' || k.startsWith('site:') || k.startsWith('pause:'))) updateAllIcons();
});
chrome.tabs.onActivated.addListener(({ tabId }) => {
  chrome.tabs.get(tabId).then((t) => updateIcon(t.id, t.url || t.pendingUrl)).catch(() => {});
});
chrome.runtime.onStartup.addListener(updateAllIcons);
chrome.runtime.onInstalled.addListener(updateAllIcons);
chrome.tabs.onRemoved.addListener((tabId) => { serial(() => resetTab(tabId)); });

// ---- opening ---------------------------------------------------------------
async function openFor(req) {
  if (req.formId) {
    // The form opens its own window; keep the backstop from closing it.
    const opens = (await session('userOpens', [])).filter((o) => o.until > Date.now());
    opens.push({ url: req.url, until: Date.now() + USER_OPEN_GRACE_MS });
    await saveSession({ userOpens: opens });
    chrome.tabs.sendMessage(req.tabId, { type: 'resubmit', formId: req.formId },
      { frameId: req.frameId }).catch(() => {});
    return;
  }
  const props = { url: req.url, active: true };
  try {
    const src = await chrome.tabs.get(req.tabId);
    props.openerTabId = src.id;
    props.index = src.index + 1;
    props.windowId = src.windowId;
  } catch (_) {}
  await chrome.tabs.create(props).catch(() => chrome.tabs.create({ url: req.url }));
}

// ---- the decision ----------------------------------------------------------
// Returns nothing; may open, drop, or queue a prompt. Where prompts are off
// for the site, Block rules still apply and everything else opens.
async function handleAttempt(req) {
  const prompting = await isActiveOn(await topHostOf(req.tabId, req.sourceUrl));
  const scheme = schemeOf(req.url);
  if (!scheme || scheme === 'about' || scheme === 'javascript') {
    if (prompting) await countBlocked(req.tabId);
    return;
  }
  const host = hostOf(req.url);
  const policy = host ? await getPolicy(host) : 'Ask';
  if (policy === 'Block') { await countBlocked(req.tabId); return; }
  if (policy === 'Allow' || !prompting) { await openFor(req); return; }
  if (host) {
    const denied = await session('deniedUntil', {});
    if ((denied[host] || 0) > Date.now()) { await countBlocked(req.tabId); return; }
  }

  const pending = await session('pending', {});
  const forTab = Object.values(pending).filter((p) => p.tabId === req.tabId);
  const key = host || req.url;
  if (forTab.some((p) => (p.host || p.url) === key) || forTab.length >= MAX_PENDING_PER_TAB) {
    await countBlocked(req.tabId);
    return;
  }
  const id = crypto.randomUUID();
  pending[id] = {
    id, tabId: req.tabId, frameId: req.frameId, url: req.url, host,
    formId: req.formId || null, sourceHost: hostOf(req.sourceUrl), created: Date.now(),
  };
  await saveSession({ pending });
  chrome.tabs.sendMessage(req.tabId, { type: 'showPrompt', id }, { frameId: 0 }).catch(() => {});
}

async function closePrompts(ids) {
  const pending = await session('pending', {});
  const tabs = new Map();
  for (const id of ids) {
    const p = pending[id];
    if (!p) continue;
    tabs.set(id, p.tabId);
    delete pending[id];
  }
  await saveSession({ pending });
  for (const [id, tabId] of tabs) {
    chrome.tabs.sendMessage(tabId, { type: 'closePrompt', id }, { frameId: 0 }).catch(() => {});
  }
}

async function resolve(id, action) {
  const pending = await session('pending', {});
  const req = pending[id];
  if (!req) return;
  const sameHost = Object.values(pending)
    .filter((p) => p.tabId === req.tabId && req.host && p.host === req.host)
    .map((p) => p.id);
  switch (action) {
    case 'allow':
      await closePrompts([id]);
      await openFor(req);
      break;
    case 'allowAlways':
      if (req.host) await setPolicy(req.host, 'Allow');
      await closePrompts([id]);
      await openFor(req);
      break;
    case 'deny': {
      if (req.host) {
        const denied = await session('deniedUntil', {});
        denied[req.host] = Date.now() + DENY_COOLDOWN_MS;
        await saveSession({ deniedUntil: denied });
      }
      await closePrompts(sameHost.length ? sameHost : [id]);
      await countBlocked(req.tabId);
      break;
    }
    case 'block':
      if (req.host) await setPolicy(req.host, 'Block');
      await closePrompts(sameHost.length ? sameHost : [id]);
      await countBlocked(req.tabId);
      break;
  }
}

// ---- messages from content scripts, the prompt and the toolbar popup -------
chrome.runtime.onMessage.addListener((msg, sender, reply) => {
  const tabId = sender.tab ? sender.tab.id : undefined;
  (async () => {
    switch (msg && msg.type) {
      case 'getConfig': {
        const top = sender.tab ? hostOf(sender.tab.url || '') || (sender.frameId === 0 ? hostOf(sender.url) : '') : '';
        return { rules: await getRules(), promptsOff: !(await isActiveOn(top)) };
      }
      case 'popupRequest': return serial(async () => {
        if (tabId == null) return null;
        const base = { tabId, frameId: sender.frameId, url: String(msg.url || ''), sourceUrl: sender.url };
        if (msg.kind === 'user-open') {
          const opens = (await session('userOpens', [])).filter((o) => o.until > Date.now());
          opens.push({ url: base.url, until: Date.now() + USER_OPEN_GRACE_MS });
          await saveSession({ userOpens: opens });
        } else if (msg.kind === 'blocked') {
          await countBlocked(tabId);
        } else if (msg.kind === 'open') {
          await handleAttempt(Object.assign(base, { formId: msg.formId || null }));
        }
        return null;
      });
      case 'getPrompt': {
        // Only the extension's own prompt page may read or answer prompts.
        if (sender.id !== chrome.runtime.id || !String(sender.url).startsWith(chrome.runtime.getURL('prompt.html'))) return null;
        const pending = await session('pending', {});
        return pending[msg.id] || null;
      }
      case 'resolvePrompt': {
        if (sender.id !== chrome.runtime.id || !String(sender.url).startsWith(chrome.runtime.getURL('prompt.html'))) return null;
        await serial(() => resolve(msg.id, msg.action));
        return true;
      }
      default:
        return null;
    }
  })().then(reply, () => reply(null));
  return true;
});

// ---- backstop: new tabs the page hook did not catch ------------------------
// Fires for every new tab or window a page opens. Tabs the extension opens
// itself (chrome.tabs.create) and tabs the user asked for (Ctrl/Cmd/middle
// click, context menu, reported by inject.js) are left alone.
const watchBlank = new Map(); // tabId -> { sourceTabId, sourceFrameId, until }

async function checkNewTab(tabId, url, sourceTabId, sourceFrameId) {
  if (!url || url.startsWith('chrome') || url.startsWith('edge:')) return;
  const scheme = schemeOf(url);
  if (scheme !== 'http' && scheme !== 'https') return;
  const host = hostOf(url);
  const policy = await getPolicy(host);
  if (policy === 'Allow') return;
  // Where prompts are off, only Block rules close tabs.
  if (policy !== 'Block' && !(await isActiveOn(await topHostOf(sourceTabId)))) return;
  // Give the content script's "user opened this" note time to arrive.
  await new Promise((r) => setTimeout(r, 400));
  await serial(async () => {
    const opens = (await session('userOpens', [])).filter((o) => o.until > Date.now());
    if (opens.some((o) => o.url === url || hostOf(o.url) === host)) return;

    await chrome.tabs.remove(tabId).catch(() => {});
    try { await chrome.tabs.update(sourceTabId, { active: true }); } catch (_) {}
    if (policy === 'Block') { await countBlocked(sourceTabId); return; }
    await handleAttempt({ tabId: sourceTabId, frameId: sourceFrameId, url, sourceUrl: '' });
  });
}

chrome.webNavigation.onCreatedNavigationTarget.addListener((d) => {
  if (!d.url || d.url === 'about:blank') {
    // window.open('') then location = ad: judge the first real navigation.
    watchBlank.set(d.tabId, { sourceTabId: d.sourceTabId, sourceFrameId: d.sourceFrameId, until: Date.now() + 5000 });
    return;
  }
  checkNewTab(d.tabId, d.url, d.sourceTabId, d.sourceFrameId);
});

chrome.webNavigation.onBeforeNavigate.addListener((d) => {
  if (d.frameId !== 0) return;
  const w = watchBlank.get(d.tabId);
  if (!w) return;
  watchBlank.delete(d.tabId);
  if (w.until > Date.now()) checkNewTab(d.tabId, d.url, w.sourceTabId, w.sourceFrameId);
});
