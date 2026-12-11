// Pop-up rules, stored in chrome.storage.sync so they follow the user's
// Chrome profile and survive restarts. One key per host keeps each item far
// below sync's per-item quota:
//   "rule:<host>"  -> "Allow" | "Block"   (target host of the pop-up)
//   "pause:<host>" -> true                (site where blocking is paused)
//   "seeded"       -> [hosts]             (defaults already copied in)
// Policy names match PopupManager on Android/iOS/desktop: Ask, Allow, Block.

export const RULE = 'rule:';
export const PAUSE = 'pause:';

export function normHost(h) {
  return String(h || '').toLowerCase().trim();
}

export async function getRules() {
  const all = await chrome.storage.sync.get(null);
  const rules = {};
  for (const [k, v] of Object.entries(all)) {
    if (k.startsWith(RULE) && (v === 'Allow' || v === 'Block')) rules[k.slice(RULE.length)] = v;
  }
  return rules;
}

export async function getPolicy(host) {
  const key = RULE + normHost(host);
  const got = await chrome.storage.sync.get(key);
  return got[key] || 'Ask';
}

export async function setPolicy(host, policy) {
  const h = normHost(host);
  if (!h) return;
  if (policy === 'Allow' || policy === 'Block') {
    await chrome.storage.sync.set({ [RULE + h]: policy });
  } else {
    await chrome.storage.sync.remove(RULE + h);
  }
}

export async function isPaused(host) {
  const h = normHost(host);
  if (!h) return false;
  const got = await chrome.storage.sync.get(PAUSE + h);
  return !!got[PAUSE + h];
}

export async function setPaused(host, paused) {
  const h = normHost(host);
  if (!h) return;
  if (paused) await chrome.storage.sync.set({ [PAUSE + h]: true });
  else await chrome.storage.sync.remove(PAUSE + h);
}

export async function getPausedSites() {
  const all = await chrome.storage.sync.get(null);
  return Object.keys(all).filter((k) => k.startsWith(PAUSE)).map((k) => k.slice(PAUSE.length));
}

// Copies the bundled defaults (the same default_popup_policies.json the
// apps ship) into storage. A default is copied only once, so a rule the user
// removed or changed stays that way, while defaults added in a later version
// still arrive.
export async function seedDefaults() {
  let defaults = {};
  try {
    const res = await fetch(chrome.runtime.getURL('default_popup_policies.json'));
    defaults = await res.json();
  } catch (_) { return; }
  const { seeded = [] } = await chrome.storage.sync.get('seeded');
  const done = new Set(seeded);
  const existing = await chrome.storage.sync.get(null);
  const toSet = {};
  for (const [host, value] of Object.entries(defaults)) {
    const h = normHost(host);
    const p = ['Allow', 'Block'].find((x) => x.toLowerCase() === String(value).toLowerCase());
    if (!h || !p || done.has(h)) continue;
    if (!(RULE + h in existing)) toSet[RULE + h] = p;
    done.add(h);
  }
  toSet.seeded = [...done];
  await chrome.storage.sync.set(toSet);
}
