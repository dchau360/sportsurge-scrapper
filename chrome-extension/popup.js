import { getRules, setPolicy, getMode, setMode, isActiveOn, setActiveOn, getListedSites, removeListedSite, normHost } from './rules.js';

const $ = (id) => document.getElementById(id);
let siteHost = '';

async function currentSite() {
  const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  try {
    const u = new URL(tab.url);
    if (u.protocol === 'http:' || u.protocol === 'https:') return normHost(u.hostname);
  } catch (_) {}
  return '';
}

function item(host, badge, onRemove) {
  const li = document.createElement('li');
  const h = document.createElement('span');
  h.className = 'host';
  h.textContent = host;
  h.title = host;
  li.appendChild(h);
  if (badge) {
    const b = document.createElement('span');
    b.className = 'policy ' + badge;
    b.textContent = badge;
    li.appendChild(b);
  }
  const x = document.createElement('button');
  x.textContent = '✕';
  x.title = 'Remove';
  x.addEventListener('click', onRemove);
  li.appendChild(x);
  return li;
}

async function render() {
  const rules = await getRules();
  const filter = $('filter').value.trim().toLowerCase();
  const hosts = Object.keys(rules).sort();
  $('count').textContent = hosts.length;
  const ul = $('rules');
  ul.textContent = '';
  const shown = hosts.filter((h) => !filter || h.includes(filter));
  for (const h of shown) {
    ul.appendChild(item(h, rules[h], async () => { await setPolicy(h, 'Ask'); render(); }));
  }
  if (!shown.length) {
    const li = document.createElement('li');
    li.className = 'empty';
    li.textContent = hosts.length ? 'No rules match.' : 'No remembered rules.';
    ul.appendChild(li);
  }

  const mode = await getMode();
  const sites = (await getListedSites(mode)).sort();
  $('sitesTitle').textContent = mode === 'all' ? 'Sites where it does not ask' : 'Sites where it asks';
  const sl = $('sites');
  sl.textContent = '';
  for (const h of sites) {
    sl.appendChild(item(h, null, async () => { await removeListedSite(h, mode); init(); }));
  }
  if (!sites.length) {
    const li = document.createElement('li');
    li.className = 'empty';
    li.textContent = mode === 'all' ? 'None.' : 'None yet: open a site and tick the box above.';
    sl.appendChild(li);
  }
}

async function init() {
  siteHost = await currentSite();
  const mode = await getMode();
  const active = siteHost ? await isActiveOn(siteHost) : false;
  $('mode').value = mode;
  $('site').textContent = siteHost || 'No web page in this tab';
  $('status').textContent = siteHost ? (active ? 'Asking about pop-ups here' : 'Not asking here: only Block rules apply') : '';
  $('status').className = 'status ' + (active ? 'on' : 'off');
  $('siteLabel').textContent = siteHost
    ? 'Ask about pop-ups on ' + siteHost
    : 'Ask about pop-ups on this site';
  $('siteActive').disabled = !siteHost;
  $('siteRow').classList.toggle('disabled', !siteHost);
  $('siteActive').checked = active;
  render();
}

$('siteActive').addEventListener('change', async (e) => {
  if (!siteHost) return;
  await setActiveOn(siteHost, e.target.checked);
  init();
});

$('mode').addEventListener('change', async (e) => {
  await setMode(e.target.value);
  init();
});

$('filter').addEventListener('input', render);

$('addForm').addEventListener('submit', async (e) => {
  e.preventDefault();
  let host = $('addHost').value.trim();
  try { if (host.includes('/')) host = new URL(host.includes('://') ? host : 'https://' + host).hostname; } catch (_) {}
  host = normHost(host);
  if (!host) return;
  await setPolicy(host, $('addPolicy').value);
  $('addHost').value = '';
  render();
});

init();
