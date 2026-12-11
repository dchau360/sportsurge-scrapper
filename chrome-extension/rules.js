// Pop-up rules, stored in chrome.storage.sync so they follow the user's
// Chrome profile and survive restarts. One key per host keeps each item far
// below sync's per-item quota:
//   "rule:<host>"  -> "Allow" | "Block"   (target host of the pop-up)
//   "site:<host>"  -> true                (site where the prompt is on)
//   "pause:<host>" -> true                (site where the prompt is off)
//   "mode"         -> "selected" | "all"  (see below)
//   "seeded"       -> [hosts]             (defaults already copied in)
// Policy names match PopupManager on Android/iOS/desktop: Ask, Allow, Block.

export const RULE = 'rule:';
export const PAUSE = 'pause:';
export const SITE = 'site:';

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

// ---- where the prompt is on -----------------------------------------------
// Block rules apply on every site. The Allow / Allow always / Deny / Block
// prompt only appears where it is turned on:
// mode "selected" (default): only on sites the user turned on ("site:<host>").
// mode "all": everywhere except sites where it was turned off ("pause:<host>").
// A stored host also covers its subdomains: "example.com" covers
// "v2.example.com".

export async function getMode() {
  const { mode } = await chrome.storage.sync.get('mode');
  return mode === 'all' ? 'all' : 'selected';
}

export async function setMode(mode) {
  await chrome.storage.sync.set({ mode: mode === 'all' ? 'all' : 'selected' });
}

function hostAndParents(host) {
  const parts = normHost(host).split('.');
  const out = [];
  for (let i = 0; i < parts.length - 1; i++) out.push(parts.slice(i).join('.'));
  if (!out.length && parts[0]) out.push(parts[0]); // e.g. "localhost"
  return out;
}

function listKey(mode) { return mode === 'all' ? PAUSE : SITE; }

async function matchingKeys(host, mode) {
  const prefix = listKey(mode);
  const keys = hostAndParents(host).map((h) => prefix + h);
  if (!keys.length) return [];
  const got = await chrome.storage.sync.get(keys);
  return keys.filter((k) => got[k]);
}

// Does the prompt appear on a page whose top-level host is `host`?
export async function isActiveOn(host) {
  const h = normHost(host);
  if (!h) return false;
  const mode = await getMode();
  const listed = (await matchingKeys(h, mode)).length > 0;
  return mode === 'all' ? !listed : listed;
}

// Turn the prompt on or off for `host` in the current mode.
export async function setActiveOn(host, active) {
  const h = normHost(host);
  if (!h) return;
  const mode = await getMode();
  const wantListed = mode === 'all' ? !active : active;
  if (wantListed) {
    // "www.example.com" is stored as "example.com" so it covers the site's
    // other subdomains too.
    const key = h.startsWith('www.') && h.split('.').length > 2 ? h.slice(4) : h;
    await chrome.storage.sync.set({ [listKey(mode) + key]: true });
  } else {
    // Also drop a parent-domain entry that would keep matching this host.
    const keys = await matchingKeys(h, mode);
    if (keys.length) await chrome.storage.sync.remove(keys);
  }
}

// Hosts on the current mode's list: sites turned on, or sites turned off.
export async function getListedSites(mode) {
  const prefix = listKey(mode || await getMode());
  const all = await chrome.storage.sync.get(null);
  return Object.keys(all).filter((k) => k.startsWith(prefix)).map((k) => k.slice(prefix.length));
}

export async function removeListedSite(host, mode) {
  await chrome.storage.sync.remove(listKey(mode || await getMode()) + normHost(host));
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
