const webview = document.getElementById('webview');
const urlInput = document.getElementById('url-input');
const favbar = document.getElementById('favbar');
const starBtn = document.getElementById('btn-star');
const castBtn = document.getElementById('btn-cast');
const drawer = document.getElementById('cast-drawer');
const streamsList = document.getElementById('streams-list');

webview.setAttribute('preload', `file://${window.sportsurgeAPI.snifferPreloadPath()}`);

let streams = JSON.parse(localStorage.getItem('recent_streams') || '[]');
let bookmarks = JSON.parse(localStorage.getItem('bookmarks') || '[{"title":"Sportsurge","url":"https://v2.sportsurge.net/"}]');
let selectedStream = streams[0] || null;
let latestClearKeys = {};
let currentPopup = null;

function saveStreams() {
  localStorage.setItem('recent_streams', JSON.stringify(streams.slice(0, 25)));
}

function saveBookmarks() {
  localStorage.setItem('bookmarks', JSON.stringify(bookmarks));
}

function loadUrl(raw) {
  let u = (raw || '').trim();
  if (!u) return;
  if (!/^https?:\/\//i.test(u)) {
    u = u.includes('.') && !u.includes(' ') ? `https://${u}` : `https://duckduckgo.com/?q=${encodeURIComponent(u)}`;
  }
  urlInput.value = u;
  webview.loadURL(u);
}

function renderFavorites() {
  favbar.innerHTML = '';
  bookmarks.forEach((b) => {
    const btn = document.createElement('button');
    btn.className = 'fav-pill';
    btn.textContent = `★ ${b.title}`;
    btn.onclick = () => loadUrl(b.url);
    favbar.appendChild(btn);
  });
  const cur = (webview.getURL ? webview.getURL() : urlInput.value).replace(/\/+$/, '').toLowerCase();
  const isSaved = bookmarks.some((b) => b.url.replace(/\/+$/, '').toLowerCase() === cur);
  starBtn.textContent = isSaved ? '★' : '☆';
}

function renderStreams() {
  castBtn.textContent = `Cast (${streams.length})`;
  streamsList.innerHTML = '';
  if (streams.length === 0) {
    streamsList.innerHTML = '<div style="color:#9aa4b2;margin-top:6px;">No streams detected yet.</div>';
    return;
  }
  streams.forEach((s) => {
    const row = document.createElement('div');
    row.className = 'stream-item' + (selectedStream && selectedStream.url === s.url ? ' active' : '');
    const timeStr = new Date(s.detectedAt).toLocaleString();
    row.innerHTML = `
      <div style="min-width:0;flex:1;">
        <div style="font-weight:600;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;">${s.title}</div>
        <div style="color:#9aa4b2;font-size:11px;">${timeStr}</div>
        <div style="color:#7c8596;font-size:11px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;">${s.url}</div>
      </div>
      <button class="danger" style="padding:4px 8px;">✕</button>
    `;
    row.onclick = () => { selectedStream = s; renderStreams(); };
    row.querySelector('button').onclick = (e) => {
      e.stopPropagation();
      streams = streams.filter((x) => x.url !== s.url);
      if (selectedStream && selectedStream.url === s.url) selectedStream = streams[0] || null;
      saveStreams();
      renderStreams();
    };
    streamsList.appendChild(row);
  });
}

document.getElementById('btn-back').onclick = () => webview.canGoBack() && webview.goBack();
document.getElementById('btn-fwd').onclick = () => webview.canGoForward() && webview.goForward();
document.getElementById('btn-reload').onclick = () => webview.reload();
urlInput.addEventListener('keydown', (e) => { if (e.key === 'Enter') loadUrl(urlInput.value); });

starBtn.onclick = () => {
  const cur = webview.getURL();
  const norm = cur.replace(/\/+$/, '').toLowerCase();
  const idx = bookmarks.findIndex((b) => b.url.replace(/\/+$/, '').toLowerCase() === norm);
  if (idx >= 0) bookmarks.splice(idx, 1);
  else bookmarks.push({ title: webview.getTitle() || new URL(cur).hostname, url: cur });
  saveBookmarks();
  renderFavorites();
};

castBtn.onclick = () => {
  drawer.classList.toggle('open');
  if (drawer.classList.contains('open')) {
    scanChromecasts();
    scanDLNA();
  }
};
document.getElementById('btn-close-drawer').onclick = () => drawer.classList.remove('open');

document.getElementById('btn-popout').onclick = async () => {
  const target = (selectedStream && (selectedStream.iframeUrl || selectedStream.pageUrl)) || webview.getURL();
  await window.sportsurgeAPI.openPopout(target, webview.getURL(), webview.getTitle());
};

async function scanChromecasts() {
  const box = document.getElementById('cast-devices');
  box.textContent = 'Scanning...';
  const devices = await window.sportsurgeAPI.discoverChromecasts();
  box.innerHTML = '';
  if (!devices.length) { box.textContent = 'No Chromecast devices found.'; return; }
  devices.forEach((d) => {
    const b = document.createElement('button');
    b.textContent = `Cast to ${d.friendlyName} (${d.host})`;
    b.style.margin = '4px 4px 0 0';
    b.onclick = async () => {
      if (!selectedStream) return;
      try {
        await window.sportsurgeAPI.castChromecast(d, selectedStream.url, selectedStream.title);
      } catch (err) {
        alert('Chromecast error: ' + err.message);
      }
    };
    box.appendChild(b);
  });
}

async function scanDLNA() {
  const box = document.getElementById('dlna-devices');
  box.textContent = 'Scanning...';
  const devices = await window.sportsurgeAPI.discoverDLNA();
  box.innerHTML = '';
  if (!devices.length) { box.textContent = 'No DLNA devices found.'; return; }
  devices.forEach((d) => {
    const b = document.createElement('button');
    b.textContent = `Cast to ${d.friendlyName}`;
    b.style.margin = '4px 4px 0 0';
    b.onclick = async () => {
      if (!selectedStream) return;
      await window.sportsurgeAPI.castDLNA(d, selectedStream.url, selectedStream.title);
    };
    box.appendChild(b);
  });
}

document.getElementById('btn-scan-cast').onclick = scanChromecasts;
document.getElementById('btn-scan-dlna').onclick = scanDLNA;

document.getElementById('btn-share').onclick = async () => {
  if (!selectedStream) return;
  const server = document.getElementById('share-server').value;
  const status = document.getElementById('share-status');
  status.textContent = 'Sharing...';
  try {
    const res = await window.sportsurgeAPI.shareStream(server, {
      title: selectedStream.title,
      stream_url: selectedStream.url,
      iframe_url: selectedStream.iframeUrl || '',
      page_url: selectedStream.pageUrl || webview.getURL(),
      referer: selectedStream.pageUrl || webview.getURL(),
      origin: selectedStream.origin || '',
      user_agent: navigator.userAgent,
      clear_keys: selectedStream.clearKeys || {}
    });
    status.textContent = res.decrypted_url ? `Shared! Decrypted URL: ${res.decrypted_url}` : 'Shared!';
  } catch (e) {
    status.textContent = 'Share failed: ' + e.message;
  }
};

webview.addEventListener('did-navigate', (e) => { urlInput.value = e.url; renderFavorites(); });
webview.addEventListener('did-navigate-in-page', (e) => { if (e.isMainFrame) { urlInput.value = e.url; renderFavorites(); } });
webview.addEventListener('ipc-message', (event) => {
  if (event.channel === 'clearkeys-detected') {
    Object.assign(latestClearKeys, event.args[0] || {});
  } else if (event.channel === 'stream-detected') {
    const d = event.args[0];
    if (!d || !d.url) return;
    streams = streams.filter((x) => x.url !== d.url);
    const entry = {
      url: d.url,
      title: webview.getTitle() || d.title || 'Stream',
      pageUrl: d.pageURL || webview.getURL(),
      iframeUrl: d.iframeURL || '',
      origin: d.origin || '',
      clearKeys: { ...latestClearKeys },
      detectedAt: Date.now()
    };
    streams.unshift(entry);
    selectedStream = entry;
    saveStreams();
    renderStreams();
  }
});

// Pop-up modal handling
window.sportsurgeAPI.onPopupAttempt((req) => {
  currentPopup = req;
  document.getElementById('popup-source').textContent = `${req.sourceHost} wants to open:`;
  document.getElementById('popup-url').textContent = req.targetUrl;
  document.getElementById('pop-block').textContent = `Block ${req.popupHost || 'Domain'}`;
  document.getElementById('popup-modal').classList.add('open');
});

function closePopupModal(action) {
  if (currentPopup) window.sportsurgeAPI.resolvePopup(currentPopup.id, action);
  currentPopup = null;
  document.getElementById('popup-modal').classList.remove('open');
}

document.getElementById('pop-allow').onclick = () => closePopupModal('allowOnce');
document.getElementById('pop-allow-always').onclick = () => closePopupModal('allowAlways');
document.getElementById('pop-deny').onclick = () => closePopupModal('denyOnce');
document.getElementById('pop-block').onclick = () => closePopupModal('blockDomain');

// Rules modal
async function openRulesModal() {
  const policies = await window.sportsurgeAPI.getPopupPolicies();
  const list = document.getElementById('rules-list');
  list.innerHTML = '';
  Object.keys(policies).sort().forEach((host) => {
    const row = document.createElement('div');
    row.style.cssText = 'display:flex;justify-content:space-between;align-items:center;padding:6px 0;border-bottom:1px solid #262b36;font-size:12px;';
    row.innerHTML = `<span>${host} (<strong>${policies[host]}</strong>)</span><button class="danger" style="padding:3px 8px;">Remove</button>`;
    row.querySelector('button').onclick = async () => {
      await window.sportsurgeAPI.setPopupPolicy(host, 'Ask');
      openRulesModal();
    };
    list.appendChild(row);
  });
  document.getElementById('rules-modal').classList.add('open');
}

document.getElementById('btn-rules').onclick = openRulesModal;
document.getElementById('btn-close-rules').onclick = () => document.getElementById('rules-modal').classList.remove('open');

renderFavorites();
renderStreams();
