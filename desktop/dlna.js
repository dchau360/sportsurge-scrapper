const dgram = require('dgram');
const http = require('http');
const { URL } = require('url');

function discoverDLNA(timeoutMs = 2200) {
  return new Promise((resolve) => {
    const sock = dgram.createSocket('udp4');
    const locations = new Map();

    sock.on('error', () => {
      try { sock.close(); } catch (_) {}
      resolve([]);
    });

    sock.on('message', (msg) => {
      const lines = msg.toString('utf8').split('\r\n');
      let loc = null;
      let usn = null;
      for (const line of lines) {
        const idx = line.indexOf(':');
        if (idx <= 0) continue;
        const k = line.slice(0, idx).trim().toUpperCase();
        const v = line.slice(idx + 1).trim();
        if (k === 'LOCATION') loc = v;
        else if (k === 'USN') usn = v;
      }
      if (loc) locations.set(usn || loc, loc);
    });

    sock.bind(0, () => {
      const targets = [
        'urn:schemas-upnp-org:device:MediaRenderer:1',
        'urn:schemas-upnp-org:service:AVTransport:1'
      ];
      for (const st of targets) {
        const payload = Buffer.from(
          `M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: "ssdp:discover"\r\nMX: 2\r\nST: ${st}\r\n\r\n`
        );
        sock.send(payload, 1900, '239.255.255.250');
      }
    });

    setTimeout(async () => {
      try { sock.close(); } catch (_) {}
      const devices = [];
      for (const [usn, loc] of locations.entries()) {
        const dev = await fetchDevice(usn, loc);
        if (dev) devices.push(dev);
      }
      resolve(devices);
    }, timeoutMs);
  });
}

function fetchDevice(usn, location) {
  return new Promise((resolve) => {
    http.get(location, { timeout: 2500 }, (res) => {
      let xml = '';
      res.on('data', (c) => (xml += c));
      res.on('end', () => {
        const nameMatch = xml.match(/<friendlyName>(.*?)<\/friendlyName>/s);
        const svcMatch = xml.match(/<service>.*?AVTransport.*?<\/service>/s);
        if (!svcMatch) return resolve(null);
        const ctrlMatch = svcMatch[0].match(/<controlURL>(.*?)<\/controlURL>/s);
        const typeMatch = svcMatch[0].match(/<serviceType>(.*?)<\/serviceType>/s);
        if (!ctrlMatch || !typeMatch) return resolve(null);
        try {
          const ctrlUrl = new URL(ctrlMatch[1].trim(), location).toString();
          resolve({
            id: usn,
            friendlyName: nameMatch ? nameMatch[1].trim() : new URL(location).host,
            controlUrl: ctrlUrl,
            serviceType: typeMatch[1].trim()
          });
        } catch (_) {
          resolve(null);
        }
      });
    }).on('error', () => resolve(null));
  });
}

function xmlEscape(s) {
  return (s || '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
}

function sendSoap(device, action, body) {
  return new Promise((resolve, reject) => {
    const u = new URL(device.controlUrl);
    const envelope = `<?xml version="1.0" encoding="utf-8"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body><u:${action} xmlns:u="${device.serviceType}">${body}</u:${action}></s:Body></s:Envelope>`;
    const req = http.request({
      hostname: u.hostname,
      port: u.port || 80,
      path: u.pathname + u.search,
      method: 'POST',
      headers: {
        'Content-Type': 'text/xml; charset="utf-8"',
        'SOAPAction': `"${device.serviceType}#${action}"`,
        'Content-Length': Buffer.byteLength(envelope)
      }
    }, (res) => {
      res.resume();
      if (res.statusCode >= 200 && res.statusCode < 300) resolve();
      else reject(new Error(`DLNA HTTP ${res.statusCode}`));
    });
    req.on('error', reject);
    req.write(envelope);
    req.end();
  });
}

async function castToDLNA(device, streamUrl, title) {
  const escUrl = xmlEscape(streamUrl);
  const escTitle = xmlEscape(title);
  const didl = `<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/"><item id="0" parentID="-1" restricted="1"><dc:title>${escTitle}</dc:title><upnp:class>object.item.videoItem</upnp:class><res protocolInfo="http-get:*:application/x-mpegurl:*">${escUrl}</res></item></DIDL-Lite>`;
  await sendSoap(device, 'SetAVTransportURI', `<InstanceID>0</InstanceID><CurrentURI>${escUrl}</CurrentURI><CurrentURIMetaData>${xmlEscape(didl)}</CurrentURIMetaData>`);
  await sendSoap(device, 'Play', '<InstanceID>0</InstanceID><Speed>1</Speed>');
}

module.exports = { discoverDLNA, castToDLNA };
