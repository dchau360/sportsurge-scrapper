const { app, BrowserWindow, ipcMain, session } = require('electron');
const fs = require('fs');
const path = require('path');
const http = require('http');
const https = require('https');
const { URL } = require('url');
const { discoverChromecasts, castToChromecast } = require('./cast');
const { discoverDLNA, castToDLNA } = require('./dlna');

let mainWindow = null;
let popoutWindow = null;
const pendingPopups = new Map();
let popupPolicies = {};
const deniedUntil = new Map();

function userPoliciesPath() {
  return path.join(app.getPath('userData'), 'popup_policies.json');
}

function loadPolicies() {
  try {
    const defPath = path.join(__dirname, 'default_popup_policies.json');
    if (fs.existsSync(defPath)) {
      popupPolicies = JSON.parse(fs.readFileSync(defPath, 'utf8'));
    }
  } catch (_) {}
  try {
    const up = userPoliciesPath();
    if (fs.existsSync(up)) {
      Object.assign(popupPolicies, JSON.parse(fs.readFileSync(up, 'utf8')));
    }
  } catch (_) {}
}

function savePolicies() {
  try {
    fs.writeFileSync(userPoliciesPath(), JSON.stringify(popupPolicies, null, 2));
  } catch (_) {}
}

function createWindow() {
  mainWindow = new BrowserWindow({
    width: 1280,
    height: 820,
    backgroundColor: '#111318',
    webPreferences: {
      preload: path.join(__dirname, 'preload.js'),
      contextIsolation: true,
      nodeIntegration: false,
      webviewTag: true
    }
  });
  mainWindow.loadFile(path.join(__dirname, 'renderer', 'index.html'));
}

app.whenReady().then(() => {
  loadPolicies();
  createWindow();

  app.on('web-contents-created', (_event, contents) => {
    if (contents.getType() === 'webview') {
      contents.setWindowOpenHandler(({ url }) => {
        let parsed;
        try { parsed = new URL(url); } catch (_) { return { action: 'deny' }; }
        if (parsed.protocol === 'about:' || parsed.protocol === 'javascript:') {
          return { action: 'deny' };
        }
        const host = (parsed.hostname || '').toLowerCase();
        const policy = popupPolicies[host] || 'Ask';
        if (policy === 'Block') return { action: 'deny' };
        if (policy === 'Allow') return { action: 'allow' };
        const until = deniedUntil.get(host) || 0;
        if (Date.now() < until) return { action: 'deny' };

        const id = `${Date.now()}-${Math.random()}`;
        const sourceUrl = contents.getURL();
        let sourceHost = sourceUrl;
        try { sourceHost = new URL(sourceUrl).hostname; } catch (_) {}
        pendingPopups.set(id, { targetUrl: url, host, contents });
        mainWindow?.webContents.send('popup-attempt', { id, targetUrl: url, popupHost: host, sourceHost });
        return { action: 'deny' };
      });
    }
  });
});

app.on('window-all-closed', () => {
  if (process.platform !== 'darwin') app.quit();
});

ipcMain.on('get-sniffer-preload-path', (event) => {
  event.returnValue = path.join(__dirname, 'sniffer_preload.js');
});

ipcMain.handle('get-popup-policies', () => popupPolicies);

ipcMain.handle('set-popup-policy', (_ev, { host, policy }) => {
  const norm = (host || '').toLowerCase().trim();
  if (!norm) return popupPolicies;
  if (policy === 'Ask') delete popupPolicies[norm];
  else popupPolicies[norm] = policy;
  savePolicies();
  return popupPolicies;
});

ipcMain.on('resolve-popup', (_ev, { id, action }) => {
  const req = pendingPopups.get(id);
  pendingPopups.delete(id);
  if (!req) return;
  if (action === 'allowOnce') {
    req.contents.loadURL(req.targetUrl);
  } else if (action === 'allowAlways') {
    if (req.host) { popupPolicies[req.host] = 'Allow'; savePolicies(); }
    req.contents.loadURL(req.targetUrl);
  } else if (action === 'denyOnce') {
    if (req.host) deniedUntil.set(req.host, Date.now() + 10000);
  } else if (action === 'blockDomain') {
    if (req.host) { popupPolicies[req.host] = 'Block'; savePolicies(); }
  }
});

ipcMain.handle('open-popout', (_ev, { url, matchUrl, title }) => {
  if (popoutWindow && !popoutWindow.isDestroyed()) popoutWindow.close();
  popoutWindow = new BrowserWindow({
    width: 640,
    height: 380,
    alwaysOnTop: true,
    title: title || 'Pop-out Player',
    backgroundColor: '#000000',
    webPreferences: {
      contextIsolation: true,
      nodeIntegration: false
    }
  });
  if (matchUrl && url !== matchUrl) {
    popoutWindow.loadURL(url, { httpReferrer: matchUrl });
  } else {
    popoutWindow.loadURL(url);
  }
  return { ok: true };
});

ipcMain.handle('discover-chromecasts', () => discoverChromecasts());
ipcMain.handle('cast-chromecast', (_ev, { device, streamUrl, title }) => castToChromecast(device, streamUrl, title));
ipcMain.handle('discover-dlna', () => discoverDLNA());
ipcMain.handle('cast-dlna', (_ev, { device, streamUrl, title }) => castToDLNA(device, streamUrl, title));

ipcMain.handle('share-stream', async (_ev, { serverUrl, payload }) => {
  const cookies = await session.defaultSession.cookies.get({ url: payload.page_url || payload.stream_url });
  payload.cookies = cookies.map((c) => `${c.name}=${c.value}`).join('; ');
  const base = serverUrl.trim().replace(/\/+$/, '');
  const u = new URL(`${base}/api/streams`);
  const mod = u.protocol === 'https:' ? https : http;
  const body = JSON.stringify(payload);
  return new Promise((resolve, reject) => {
    const req = mod.request({
      hostname: u.hostname,
      port: u.port || (u.protocol === 'https:' ? 443 : 80),
      path: u.pathname,
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'Content-Length': Buffer.byteLength(body) }
    }, (res) => {
      let data = '';
      res.on('data', (c) => (data += c));
      res.on('end', () => {
        try { resolve(JSON.parse(data)); } catch (_) { resolve({ ok: res.statusCode < 300 }); }
      });
    });
    req.on('error', reject);
    req.write(body);
    req.end();
  });
});
