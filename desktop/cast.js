const dgram = require('dgram');
const tls = require('tls');

// Pure Node.js mDNS + Cast v2 client (works on Windows, Linux, and macOS)

function encodeVarint(v) {
  const bytes = [];
  let val = v >>> 0;
  while (true) {
    if (val < 0x80) {
      bytes.push(val);
      return Buffer.from(bytes);
    }
    bytes.push((val & 0x7f) | 0x80);
    val >>>= 7;
  }
}

function encodeStringField(fno, str) {
  const b = Buffer.from(str, 'utf8');
  return Buffer.concat([Buffer.from([(fno << 3) | 2]), encodeVarint(b.length), b]);
}

function encodeCastMessage(sourceId, destinationId, namespace, payloadUtf8) {
  return Buffer.concat([
    Buffer.from([0x08, 0x00]), // field 1: protocol_version = 0
    encodeStringField(2, sourceId),
    encodeStringField(3, destinationId),
    encodeStringField(4, namespace),
    Buffer.from([0x28, 0x00]), // field 5: payload_type = 0 (STRING)
    encodeStringField(6, payloadUtf8)
  ]);
}

function decodeCastMessage(buf) {
  let idx = 0;
  let namespace = '';
  let payload = null;
  while (idx < buf.length) {
    const tag = buf[idx++];
    const fno = tag >> 3;
    const wt = tag & 0x07;
    if (wt === 0) {
      while (idx < buf.length && (buf[idx++] & 0x80)) {}
    } else if (wt === 2) {
      let len = 0;
      let shift = 0;
      while (idx < buf.length) {
        const b = buf[idx++];
        len |= (b & 0x7f) << shift;
        if (!(b & 0x80)) break;
        shift += 7;
      }
      const slice = buf.subarray(idx, idx + len);
      idx += len;
      if (fno === 4) namespace = slice.toString('utf8');
      else if (fno === 6) payload = slice.toString('utf8');
    } else {
      break;
    }
  }
  return { namespace, payload };
}

function parseDnsName(buf, offset) {
  const labels = [];
  let jumped = false;
  let origOffset = offset;
  let safety = 0;
  while (offset < buf.length && safety++ < 64) {
    const len = buf[offset];
    if (len === 0) {
      if (!jumped) origOffset = offset + 1;
      break;
    }
    if ((len & 0xc0) === 0xc0) {
      const ptr = ((len & 0x3f) << 8) | buf[offset + 1];
      if (!jumped) origOffset = offset + 2;
      offset = ptr;
      jumped = true;
    } else {
      offset++;
      labels.push(buf.subarray(offset, offset + len).toString('utf8'));
      offset += len;
    }
  }
  return { name: labels.join('.'), nextOffset: origOffset };
}

function discoverChromecasts(timeoutMs = 2500) {
  return new Promise((resolve) => {
    const sock = dgram.createSocket({ type: 'udp4', reuseAddr: true });
    const services = new Map(); // instance -> { host, port, fn }
    const hosts = new Map(); // hostname -> ip

    sock.on('error', () => {
      try { sock.close(); } catch (_) {}
      resolve([]);
    });

    sock.on('message', (msg) => {
      try {
        if (msg.length < 12) return;
        const anCount = msg.readUInt16BE(6);
        const arCount = msg.readUInt16BE(10);
        const total = anCount + msg.readUInt16BE(8) + arCount;
        let offset = 12;
        const qdCount = msg.readUInt16BE(4);
        for (let i = 0; i < qdCount; i++) {
          const parsed = parseDnsName(msg, offset);
          offset = parsed.nextOffset + 4;
        }
        for (let i = 0; i < total && offset < msg.length; i++) {
          const parsed = parseDnsName(msg, offset);
          offset = parsed.nextOffset;
          if (offset + 10 > msg.length) break;
          const rtype = msg.readUInt16BE(offset);
          const rdlen = msg.readUInt16BE(offset + 8);
          offset += 10;
          const rdataStart = offset;
          if (rtype === 1 && rdlen === 4) {
            const ip = `${msg[rdataStart]}.${msg[rdataStart + 1]}.${msg[rdataStart + 2]}.${msg[rdataStart + 3]}`;
            hosts.set(parsed.name.toLowerCase(), ip);
          } else if (rtype === 33 && rdlen >= 6) {
            const port = msg.readUInt16BE(rdataStart + 4);
            const target = parseDnsName(msg, rdataStart + 6).name;
            const cur = services.get(parsed.name) || {};
            cur.host = target.toLowerCase();
            cur.port = port;
            services.set(parsed.name, cur);
          } else if (rtype === 16) {
            let p = rdataStart;
            const end = rdataStart + rdlen;
            const cur = services.get(parsed.name) || {};
            while (p < end) {
              const l = msg[p++];
              const kv = msg.subarray(p, p + l).toString('utf8');
              p += l;
              if (kv.startsWith('fn=')) cur.fn = kv.slice(3);
            }
            services.set(parsed.name, cur);
          }
          offset = rdataStart + rdlen;
        }
      } catch (_) {}
    });

    sock.bind(0, () => {
      // Standard mDNS query for _googlecast._tcp.local PTR
      const q = Buffer.from([
        0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        11, ...Buffer.from('_googlecast'),
        4, ...Buffer.from('_tcp'),
        5, ...Buffer.from('local'),
        0x00, 0x00, 0x0c, 0x00, 0x01
      ]);
      sock.send(q, 5353, '224.0.0.251');
    });

    setTimeout(() => {
      try { sock.close(); } catch (_) {}
      const out = [];
      for (const [instance, info] of services.entries()) {
        if (!instance.includes('_googlecast._tcp')) continue;
        const ip = info.host ? hosts.get(info.host) : null;
        if (ip) {
          out.push({
            id: instance,
            friendlyName: info.fn || instance.split('.')[0],
            host: ip,
            port: info.port || 8009
          });
        }
      }
      resolve(out.sort((a, b) => a.friendlyName.localeCompare(b.friendlyName)));
    }, timeoutMs);
  });
}

function castToChromecast(device, streamUrl, title, contentType = 'application/x-mpegurl') {
  return new Promise((resolve, reject) => {
    const sock = tls.connect({ host: device.host, port: device.port || 8009, rejectUnauthorized: false }, () => {
      let reqId = 1;
      let buf = Buffer.alloc(0);
      let transportId = null;
      let sessionId = null;

      function send(ns, dst, obj) {
        const pb = encodeCastMessage('sender-0', dst, ns, JSON.stringify(obj));
        const hdr = Buffer.alloc(4);
        hdr.writeUInt32BE(pb.length, 0);
        sock.write(Buffer.concat([hdr, pb]));
      }

      send('urn:x-cast:com.google.cast.tp.connection', 'receiver-0', { type: 'CONNECT' });
      send('urn:x-cast:com.google.cast.receiver', 'receiver-0', { type: 'LAUNCH', appId: 'CC1AD845', requestId: reqId++ });

      const timer = setInterval(() => {
        send('urn:x-cast:com.google.cast.tp.heartbeat', 'receiver-0', { type: 'PING' });
      }, 5000);

      sock.on('close', () => clearInterval(timer));
      sock.on('data', (chunk) => {
        buf = Buffer.concat([buf, chunk]);
        while (buf.length >= 4) {
          const len = buf.readUInt32BE(0);
          if (buf.length < 4 + len) break;
          const body = buf.subarray(4, 4 + len);
          buf = buf.subarray(4 + len);
          const { namespace, payload } = decodeCastMessage(body);
          if (!payload) continue;
          let json;
          try { json = JSON.parse(payload); } catch (_) { continue; }
          if (namespace === 'urn:x-cast:com.google.cast.tp.heartbeat' && json.type === 'PING') {
            send(namespace, 'receiver-0', { type: 'PONG' });
          } else if (namespace === 'urn:x-cast:com.google.cast.receiver' && json.type === 'RECEIVER_STATUS') {
            const apps = json.status && json.status.applications;
            const app = apps && apps.find((a) => a.appId === 'CC1AD845');
            if (app && app.transportId && !transportId) {
              transportId = app.transportId;
              sessionId = app.sessionId;
              send('urn:x-cast:com.google.cast.tp.connection', transportId, { type: 'CONNECT' });
              send('urn:x-cast:com.google.cast.media', transportId, {
                type: 'LOAD',
                requestId: reqId++,
                sessionId,
                autoplay: true,
                media: {
                  contentId: streamUrl,
                  streamType: streamUrl.toLowerCase().includes('.m3u8') ? 'LIVE' : 'BUFFERED',
                  contentType,
                  metadata: { metadataType: 0, title: title || 'Sportsurge Stream' }
                }
              });
              resolve({ ok: true, device: device.friendlyName });
            }
          }
        }
      });
    });

    sock.on('error', (err) => reject(err));
  });
}

module.exports = { discoverChromecasts, castToChromecast };
