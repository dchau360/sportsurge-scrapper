#!/usr/bin/env python3
"""
Lightweight LAN Stream Share Server + Web Player + MCP endpoint.
Run: python3 share_server.py
Opens at http://0.0.0.0:5050 (accessible from iPhone & other machines on the same Wi-Fi).
"""

import json
import os
import re
import shutil
import socket
import subprocess
import time
import uuid
from datetime import datetime, timezone
from urllib.parse import quote, urljoin, urlparse
import urllib.request
import urllib.error
from flask import Flask, Response, jsonify, render_template_string, request, send_from_directory

app = Flask(__name__)

DATA_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "shared_streams.json")


def load_streams():
    if not os.path.exists(DATA_FILE):
        return []
    try:
        with open(DATA_FILE, "r", encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return []


def save_streams(streams):
    with open(DATA_FILE, "w", encoding="utf-8") as f:
        json.dump(streams, f, indent=2)


def get_lan_ip():
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("8.8.8.8", 80))
        ip = s.getsockname()[0]
        s.close()
        return ip
    except Exception:
        return "127.0.0.1"


# ---------------------------------------------------------------------------
# REST API (used by iPhone app & Web Player)
# ---------------------------------------------------------------------------


@app.route("/api/streams", methods=["GET"])
def api_list_streams():
    return jsonify({"streams": load_streams()})


@app.route("/api/streams", methods=["POST"])
def api_add_stream():
    payload = request.get_json(force=True, silent=True) or {}
    stream_url = (payload.get("stream_url") or "").strip()
    iframe_url = (payload.get("iframe_url") or "").strip()
    if not stream_url and not iframe_url:
        return jsonify({"error": "stream_url or iframe_url is required"}), 400

    entry = {
        "id": payload.get("id") or str(uuid.uuid4()),
        "title": (payload.get("title") or "Shared Stream").strip(),
        "stream_url": stream_url,
        "iframe_url": iframe_url,
        "page_url": (payload.get("page_url") or "").strip(),
        "referer": (payload.get("referer") or "").strip(),
        "origin": (payload.get("origin") or "").strip(),
        "user_agent": (payload.get("user_agent") or "").strip(),
        "cookies": (payload.get("cookies") or "").strip(),
        "clear_keys": payload.get("clear_keys") or {},
        "shared_at": datetime.now(timezone.utc).isoformat(),
    }

    streams = [s for s in load_streams() if s.get("stream_url") != stream_url or not stream_url]
    streams.insert(0, entry)
    save_streams(streams[:50])
    lan_ip = get_lan_ip()
    decrypted_url = f"http://{lan_ip}:5050/clearkey/{entry['id']}/index.m3u8" if entry["clear_keys"] else ""
    return jsonify({"ok": True, "stream": entry, "decrypted_url": decrypted_url}), 201


@app.route("/api/streams/<stream_id>", methods=["DELETE"])
def api_delete_stream(stream_id):
    streams = load_streams()
    filtered = [s for s in streams if s.get("id") != stream_id]
    if len(filtered) == len(streams):
        return jsonify({"error": "not found"}), 404
    save_streams(filtered)
    return jsonify({"ok": True})


@app.route("/api/streams/check", methods=["POST"])
def api_check_streams():
    payload = request.get_json(force=True, silent=True) or {}
    prune = bool(payload.get("prune", True))
    streams = load_streams()
    kept = []
    removed = 0

    for entry in streams:
        url = (entry.get("stream_url") or "").strip()
        if not url:
            kept.append(entry)
            continue
        headers = {}
        if entry.get("referer"):
            headers["Referer"] = entry["referer"]
        if entry.get("origin"):
            headers["Origin"] = entry["origin"]
        if entry.get("user_agent"):
            headers["User-Agent"] = entry["user_agent"]
        if entry.get("cookies"):
            headers["Cookie"] = entry["cookies"]

        alive = False
        try:
            req = urllib.request.Request(url, headers=headers)
            with urllib.request.urlopen(req, timeout=6) as resp:
                chunk = resp.read(512)
                ct = (resp.headers.get("Content-Type") or "").lower()
                alive = resp.getcode() < 400 and (
                    b"#EXTM3U" in chunk or b"#EXT-X-" in chunk or "mpegurl" in ct or "video/" in ct or bool(chunk)
                )
        except Exception:
            alive = False

        if alive or not prune:
            entry["alive"] = alive
            kept.append(entry)
        else:
            removed += 1

    save_streams(kept)
    return jsonify({"ok": True, "kept": len(kept), "removed": removed, "streams": kept})


# ---------------------------------------------------------------------------
# HLS Proxy (/proxy/<stream_id>) — forwards Referer, Origin, UA, Cookies
# ---------------------------------------------------------------------------


def _rewrite_m3u8(text, base_url, stream_id):
    def proxy_for(raw_uri):
        abs_url = urljoin(base_url, raw_uri.strip())
        return f"/proxy/{quote(stream_id, safe='')}?url={quote(abs_url, safe='')}"

    out_lines = []
    for line in text.splitlines():
        stripped = line.strip()
        if not stripped:
            out_lines.append(line)
            continue
        if stripped.startswith("#"):
            # Rewrite URI="..." in #EXT-X-KEY, #EXT-X-MAP, #EXT-X-MEDIA, etc.
            rewritten = re.sub(
                r'URI="([^"]+)"',
                lambda m: f'URI="{proxy_for(m.group(1))}"',
                line,
            )
            out_lines.append(rewritten)
        else:
            out_lines.append(proxy_for(stripped))
    return "\n".join(out_lines)


@app.route("/proxy/<stream_id>", methods=["GET", "OPTIONS"])
def proxy_stream(stream_id):
    if request.method == "OPTIONS":
        return Response(
            "",
            status=204,
            headers={
                "Access-Control-Allow-Origin": "*",
                "Access-Control-Allow-Methods": "GET, OPTIONS",
                "Access-Control-Allow-Headers": "*",
            },
        )

    entry = next((s for s in load_streams() if s.get("id") == stream_id), None)
    if not entry:
        return jsonify({"error": "stream not found"}), 404

    target_url = (request.args.get("url") or entry.get("stream_url") or "").strip()
    parsed = urlparse(target_url)
    if parsed.scheme not in ("http", "https"):
        return jsonify({"error": "invalid target url"}), 400

    headers = {}
    if entry.get("referer"):
        headers["Referer"] = entry["referer"]
    if entry.get("origin"):
        headers["Origin"] = entry["origin"]
    if entry.get("user_agent"):
        headers["User-Agent"] = entry["user_agent"]
    if entry.get("cookies"):
        headers["Cookie"] = entry["cookies"]
    if request.headers.get("Range"):
        headers["Range"] = request.headers["Range"]

    try:
        req = urllib.request.Request(target_url, headers=headers)
        upstream = urllib.request.urlopen(req, timeout=15)
        status_code = upstream.getcode()
        final_url = upstream.geturl()
        resp_hdrs = upstream.headers
    except urllib.error.HTTPError as e:
        return jsonify({"error": f"upstream HTTP {e.code}"}), e.code
    except Exception as e:
        return jsonify({"error": f"upstream request failed: {e}"}), 502

    content_type = resp_hdrs.get("Content-Type", "application/octet-stream")
    is_m3u8 = (
        ".m3u8" in parsed.path.lower()
        or "mpegurl" in content_type.lower()
        or "m3u" in content_type.lower()
    )

    if is_m3u8 and status_code < 400:
        body_text = upstream.read().decode("utf-8", errors="replace")
        upstream.close()
        rewritten = _rewrite_m3u8(body_text, final_url, stream_id)
        return Response(
            rewritten,
            status=status_code,
            headers={
                "Content-Type": "application/vnd.apple.mpegurl",
                "Access-Control-Allow-Origin": "*",
                "Cache-Control": "no-cache",
            },
        )

    def generate():
        try:
            while True:
                chunk = upstream.read(65536)
                if not chunk:
                    break
                yield chunk
        finally:
            upstream.close()

    resp_headers = {
        "Content-Type": content_type,
        "Access-Control-Allow-Origin": "*",
    }
    if resp_hdrs.get("Content-Length"):
        resp_headers["Content-Length"] = resp_hdrs.get("Content-Length")
    if resp_hdrs.get("Content-Range"):
        resp_headers["Content-Range"] = resp_hdrs.get("Content-Range")

    return Response(
        generate(),
        status=status_code,
        headers=resp_headers,
    )


# ---------------------------------------------------------------------------
# ClearKey Decryption HLS Worker (/clearkey/<stream_id>/index.m3u8)
# ---------------------------------------------------------------------------

_CLEARKEY_PROCS = {}
_CLEARKEY_ROOT = "/tmp/sportsurge_clearkey"


def _ensure_clearkey_worker(entry):
    sid = entry["id"]
    out_dir = os.path.join(_CLEARKEY_ROOT, sid)
    m3u8_path = os.path.join(out_dir, "index.m3u8")

    proc = _CLEARKEY_PROCS.get(sid)
    if proc and proc.poll() is None and os.path.exists(m3u8_path):
        return out_dir

    if proc and proc.poll() is None:
        proc.terminate()

    shutil.rmtree(out_dir, ignore_errors=True)
    os.makedirs(out_dir, exist_ok=True)

    ffmpeg_bin = shutil.which("ffmpeg") or "/opt/homebrew/bin/ffmpeg"
    if not os.path.exists(ffmpeg_bin):
        raise RuntimeError("ffmpeg not found")

    clear_keys = entry.get("clear_keys") or {}
    if not clear_keys:
        raise RuntimeError("No ClearKey keys captured for this stream")

    hdr_lines = []
    if entry.get("referer"):
        hdr_lines.append(f"Referer: {entry['referer']}")
    if entry.get("origin"):
        hdr_lines.append(f"Origin: {entry['origin']}")
    if entry.get("user_agent"):
        hdr_lines.append(f"User-Agent: {entry['user_agent']}")
    if entry.get("cookies"):
        hdr_lines.append(f"Cookie: {entry['cookies']}")
    headers_arg = "\r\n".join(hdr_lines) + ("\r\n" if hdr_lines else "")

    cmd = [ffmpeg_bin, "-y", "-loglevel", "warning"]
    if headers_arg:
        cmd += ["-headers", headers_arg]

    if len(clear_keys) == 1:
        only_key = next(iter(clear_keys.values()))
        cmd += ["-decryption_key", only_key]
    else:
        pairs = ",".join(f"{k}={v}" for k, v in clear_keys.items())
        cmd += ["-decryption_keys", pairs]

    cmd += [
        "-i", entry["stream_url"],
        "-c", "copy",
        "-f", "hls",
        "-hls_time", "2",
        "-hls_list_size", "6",
        "-hls_flags", "delete_segments",
        m3u8_path,
    ]

    _CLEARKEY_PROCS[sid] = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    for _ in range(40):
        if os.path.exists(m3u8_path) and os.path.getsize(m3u8_path) > 0:
            return out_dir
        if _CLEARKEY_PROCS[sid].poll() is not None:
            break
        time.sleep(0.25)

    return out_dir


@app.route("/clearkey/<stream_id>/<path:filename>", methods=["GET", "OPTIONS"])
def clearkey_hls(stream_id, filename):
    if request.method == "OPTIONS":
        return Response("", status=204, headers={"Access-Control-Allow-Origin": "*"})

    entry = next((s for s in load_streams() if s.get("id") == stream_id), None)
    if not entry:
        return jsonify({"error": "stream not found"}), 404

    try:
        out_dir = _ensure_clearkey_worker(entry)
    except Exception as e:
        return jsonify({"error": str(e)}), 500

    resp = send_from_directory(out_dir, filename)
    resp.headers["Access-Control-Allow-Origin"] = "*"
    if filename.endswith(".m3u8"):
        resp.headers["Content-Type"] = "application/vnd.apple.mpegurl"
        resp.headers["Cache-Control"] = "no-cache"
    return resp


# ---------------------------------------------------------------------------
# Minimal MCP Streamable HTTP Endpoint (JSON-RPC 2.0)
# ---------------------------------------------------------------------------


@app.route("/mcp", methods=["POST"])
def mcp_endpoint():
    req = request.get_json(force=True, silent=True) or {}
    rpc_id = req.get("id")
    method = req.get("method", "")
    params = req.get("params") or {}

    if method == "initialize":
        result = {
            "protocolVersion": "2024-11-05",
            "capabilities": {"tools": {}},
            "serverInfo": {"name": "sportsurge-stream-share", "version": "1.0.0"},
        }
        return jsonify({"jsonrpc": "2.0", "id": rpc_id, "result": result})

    if method == "notifications/initialized":
        return ("", 204)

    if method == "tools/list":
        tools = [
            {
                "name": "list_streams",
                "description": "List all shared working stream links with their iframe URLs, headers, and cookies.",
                "inputSchema": {"type": "object", "properties": {}},
            },
            {
                "name": "remove_stream",
                "description": "Remove a bad or dead shared stream by its id.",
                "inputSchema": {
                    "type": "object",
                    "properties": {"id": {"type": "string"}},
                    "required": ["id"],
                },
            },
        ]
        return jsonify({"jsonrpc": "2.0", "id": rpc_id, "result": {"tools": tools}})

    if method == "tools/call":
        name = params.get("name")
        args = params.get("arguments") or {}
        if name == "list_streams":
            streams = load_streams()
            return jsonify({
                "jsonrpc": "2.0",
                "id": rpc_id,
                "result": {"content": [{"type": "text", "text": json.dumps(streams, indent=2)}]},
            })
        if name == "remove_stream":
            sid = args.get("id", "")
            streams = [s for s in load_streams() if s.get("id") != sid]
            save_streams(streams)
            return jsonify({
                "jsonrpc": "2.0",
                "id": rpc_id,
                "result": {"content": [{"type": "text", "text": f"Removed {sid}"}]},
            })
        return jsonify({"jsonrpc": "2.0", "id": rpc_id, "error": {"code": -32601, "message": "Unknown tool"}})

    return jsonify({"jsonrpc": "2.0", "id": rpc_id, "error": {"code": -32601, "message": f"Unsupported method: {method}"}})


# ---------------------------------------------------------------------------
# Web Player (/ and /player)
# ---------------------------------------------------------------------------

PLAYER_HTML = """<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>Shared Streams Player</title>
  <script src="https://cdn.jsdelivr.net/npm/hls.js@latest"></script>
  <style>
    body { font-family: -apple-system, BlinkMacSystemFont, sans-serif; background: #0f1115; color: #e6e8ec; margin: 0; padding: 20px; }
    h1 { margin: 0 0 8px; font-size: 22px; }
    .sub { color: #9aa4b2; font-size: 13px; margin-bottom: 18px; }
    .layout { display: grid; grid-template-columns: 340px 1fr; gap: 18px; }
    @media (max-width: 900px) { .layout { grid-template-columns: 1fr; } }
    .list { display: flex; flex-direction: column; gap: 10px; }
    .card { background: #181b22; border: 1px solid #262b36; border-radius: 10px; padding: 12px; cursor: pointer; }
    .card.active { border-color: #3b82f6; }
    .card-title { font-weight: 600; font-size: 14px; margin-bottom: 4px; }
    .card-url { font-size: 12px; color: #9aa4b2; word-break: break-all; }
    .card-actions { display: flex; gap: 8px; margin-top: 8px; }
    button { background: #262b36; color: #e6e8ec; border: 0; border-radius: 6px; padding: 6px 10px; font-size: 12px; cursor: pointer; }
    button.primary { background: #2563eb; }
    button.danger { background: #991b1b; }
    .stage { background: #181b22; border: 1px solid #262b36; border-radius: 10px; padding: 16px; }
    video, iframe { width: 100%; height: 480px; background: #000; border: 0; border-radius: 8px; }
    pre { background: #0b0d11; padding: 10px; border-radius: 8px; overflow-x: auto; font-size: 12px; color: #cbd5e1; }
    .tabs { display: flex; gap: 8px; margin-bottom: 10px; }
  </style>
</head>
<body>
  <h1>Shared Working Streams</h1>
  <div class="sub">Share from iPhone &rarr; open on any machine at <code>http://{{ lan_ip }}:5050/player</code> &bull; MCP endpoint: <code>/mcp</code></div>
  <div class="layout">
    <div>
      <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:10px;gap:6px;">
        <strong>Streams (<span id="count">0</span>)</strong>
        <div style="display:flex;gap:6px;">
          <button onclick="pruneDead()">Prune Dead</button>
          <button onclick="loadStreams()">Refresh</button>
        </div>
      </div>
      <div id="list" class="list"></div>
    </div>
    <div class="stage">
      <div class="tabs">
        <button class="primary" onclick="setMode('proxy')">HLS Player (Proxied)</button>
        <button onclick="setMode('clearkey')">HLS Decrypted (ClearKey)</button>
        <button onclick="setMode('hls')">Direct HLS</button>
        <button onclick="setMode('iframe')">Iframe Embed</button>
        <button id="open-iframe-btn" onclick="openIframeTab()" style="display:none;">Open Iframe in Tab</button>
      </div>
      <div id="player-container">
        <p style="color:#9aa4b2;">Select a shared stream on the left.</p>
      </div>
      <div id="meta"></div>
    </div>
  </div>

<script>
let streams = [];
let active = null;
let mode = 'hls';
let hls = null;

async function loadStreams() {
  const res = await fetch('/api/streams');
  const data = await res.json();
  streams = data.streams || [];
  document.getElementById('count').textContent = streams.length;
  renderList();
  if (!active && streams.length > 0) selectStream(streams[0]);
}

function renderList() {
  const el = document.getElementById('list');
  el.innerHTML = '';
  streams.forEach(s => {
    const div = document.createElement('div');
    div.className = 'card' + (active && active.id === s.id ? ' active' : '');
    div.onclick = () => selectStream(s);
    div.innerHTML = `
      <div class="card-title">${escapeHtml(s.title || 'Shared Stream')}</div>
      <div class="card-url">${escapeHtml(s.stream_url || s.iframe_url)}</div>
      <div class="card-actions">
        <button class="danger" onclick="event.stopPropagation(); removeStream('${s.id}')">Remove</button>
      </div>
    `;
    el.appendChild(div);
  });
}

async function removeStream(id) {
  await fetch('/api/streams/' + encodeURIComponent(id), { method: 'DELETE' });
  if (active && active.id === id) active = null;
  await loadStreams();
}

async function pruneDead() {
  await fetch('/api/streams/check', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ prune: true })
  });
  active = null;
  await loadStreams();
}

function setMode(m) {
  mode = m;
  if (active) renderStage();
}

function openIframeTab() {
  if (active && active.iframe_url) {
    window.open(active.iframe_url, '_blank', 'noopener');
  }
}

function selectStream(s) {
  active = s;
  const hasClearKey = s.clear_keys && Object.keys(s.clear_keys).length > 0;
  mode = hasClearKey ? 'clearkey' : (s.stream_url ? 'proxy' : 'iframe');
  document.getElementById('open-iframe-btn').style.display = s.iframe_url ? 'inline-block' : 'none';
  renderList();
  renderStage();
}

function renderStage() {
  const container = document.getElementById('player-container');
  const meta = document.getElementById('meta');
  if (hls) { hls.destroy(); hls = null; }

  if (mode === 'iframe' && active.iframe_url) {
    container.innerHTML = `<iframe src="${escapeHtml(active.iframe_url)}" allowfullscreen allow="autoplay; encrypted-media"></iframe>`;
  } else if (active.stream_url) {
    let src = active.stream_url;
    if (mode === 'clearkey') src = `/clearkey/${encodeURIComponent(active.id)}/index.m3u8`;
    else if (mode === 'proxy') src = `/proxy/${encodeURIComponent(active.id)}`;
    container.innerHTML = `<video id="vid" controls autoplay playsinline></video>`;
    const video = document.getElementById('vid');
    if (Hls.isSupported()) {
      hls = new Hls();
      hls.loadSource(src);
      hls.attachMedia(video);
    } else {
      video.src = src;
    }
  } else {
    container.innerHTML = `<p style="color:#9aa4b2;">No direct stream or iframe URL available.</p>`;
  }

  const mpvParts = ['mpv'];
  if (active.referer) mpvParts.push(`--referrer="${active.referer}"`);
  if (active.user_agent) mpvParts.push(`--user-agent="${active.user_agent}"`);
  if (active.stream_url) mpvParts.push(`"${active.stream_url}"`);

  meta.innerHTML = `
    <h3>Connection Keys / Headers</h3>
    <pre>${escapeHtml(JSON.stringify({
      stream_url: active.stream_url,
      iframe_url: active.iframe_url,
      page_url: active.page_url,
      referer: active.referer,
      origin: active.origin,
      user_agent: active.user_agent,
      cookies: active.cookies
    }, null, 2))}</pre>
    ${active.stream_url ? `<strong>mpv command:</strong><pre>${escapeHtml(mpvParts.join(' '))}</pre>` : ''}
  `;
}

function escapeHtml(s) {
  return (s || '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
}

loadStreams();
</script>
</body>
</html>
"""


@app.route("/")
@app.route("/player")
def player_page():
    return render_template_string(PLAYER_HTML, lan_ip=get_lan_ip())


if __name__ == "__main__":
    ip = get_lan_ip()
    print(f"Stream Share Server running:")
    print(f"  Player UI : http://{ip}:5050/player")
    print(f"  REST API  : http://{ip}:5050/api/streams")
    print(f"  MCP HTTP  : http://{ip}:5050/mcp")
    app.run(host="0.0.0.0", port=5050, debug=False)
