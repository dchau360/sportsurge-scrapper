import { getRules, setPolicy, isPaused, setPaused, getPausedSites, normHost } from './rules.js';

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

  const paused = (await getPausedSites()).sort();
  $('pausedSection').hidden = !paused.length;
  const pl = $('paused');
  pl.textContent = '';
  for (const h of paused) {
    pl.appendChild(item(h, null, async () => { await setPaused(h, false); init(); }));
  }
}

async function init() {
  siteHost = await currentSite();
  $('site').textContent = siteHost || 'No web page in this tab';
  $('siteName').textContent = siteHost || 'this site';
  $('pause').disabled = !siteHost;
  $('pauseRow').classList.toggle('disabled', !siteHost);
  $('pause').checked = siteHost ? await isPaused(siteHost) : false;
  render();
}

$('pause').addEventListener('change', async (e) => {
  if (!siteHost) return;
  await setPaused(siteHost, e.target.checked);
  render();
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
