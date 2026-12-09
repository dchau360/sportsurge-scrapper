const { contextBridge, ipcRenderer } = require('electron');

contextBridge.exposeInMainWorld('sportsurgeAPI', {
  snifferPreloadPath: () => ipcRenderer.sendSync('get-sniffer-preload-path'),
  getPopupPolicies: () => ipcRenderer.invoke('get-popup-policies'),
  setPopupPolicy: (host, policy) => ipcRenderer.invoke('set-popup-policy', { host, policy }),
  onPopupAttempt: (cb) => ipcRenderer.on('popup-attempt', (_ev, data) => cb(data)),
  resolvePopup: (id, action) => ipcRenderer.send('resolve-popup', { id, action }),
  openPopout: (url, matchUrl, title) => ipcRenderer.invoke('open-popout', { url, matchUrl, title }),
  discoverChromecasts: () => ipcRenderer.invoke('discover-chromecasts'),
  castChromecast: (device, streamUrl, title) => ipcRenderer.invoke('cast-chromecast', { device, streamUrl, title }),
  discoverDLNA: () => ipcRenderer.invoke('discover-dlna'),
  castDLNA: (device, streamUrl, title) => ipcRenderer.invoke('cast-dlna', { device, streamUrl, title }),
  shareStream: (serverUrl, payload) => ipcRenderer.invoke('share-stream', { serverUrl, payload })
});
