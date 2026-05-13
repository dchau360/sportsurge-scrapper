#!/usr/bin/env python3
"""
Sportsurge web app.
Run: python3 app.py
Opens at http://localhost:5000
"""

import asyncio
import json
import platform
import re
import sys
import threading
import time
from datetime import datetime

# Windows requires ProactorEventLoop for subprocess support
if platform.system() == "Windows":
    asyncio.set_event_loop_policy(asyncio.WindowsProactorEventLoopPolicy())

_CAMOUFOX_OS = {"Darwin": "macos", "Windows": "windows", "Linux": "linux"}.get(platform.system(), "linux")

import requests as req_lib
from flask import Flask, jsonify, render_template_string, Response, request
from camoufox.async_api import AsyncCamoufox
from extractors import decrypt as run_decrypt, ExtractError

app = Flask(__name__)

# ---------------------------------------------------------------------------
# Shared browser state — one camoufox instance reused across requests
# ---------------------------------------------------------------------------

_browser = None
_page = None
_loop = None
_lock = threading.Lock()
_browser_ready = False
_browser_error = None

# Daily cache — {key: (date_str, value)}. Invalidates on new calendar day or manual refresh.
_cache = {}
_cache_lock = threading.Lock()

def _today():
    return datetime.now().strftime("%Y-%m-%d")

def cache_get(key):
    with _cache_lock:
        entry = _cache.get(key)
        if entry and entry[0] == _today():
            return entry[1]
    return None

def cache_set(key, value):
    with _cache_lock:
        _cache[key] = (_today(), value)

def cache_clear(prefix=None):
    with _cache_lock:
        if prefix is None:
            _cache.clear()
        else:
            for k in list(_cache.keys()):
                if k.startswith(prefix):
                    del _cache[k]

BASE_URL = "https://v2.sportsurge.net/"

SKIP_DOMAINS = re.compile(
    r"(sportsurge\.net|cloudflare|cdnjs|cdn-cgi|jquery|bootstrap"
    r"|dobvvamtbskgg|adexchange|kighxljnaonwr|aclib|gostreameast\.link"
    r"|login|register|favicon|style\.css|\.js$)",
    re.IGNORECASE,
)
AD_PATTERNS = re.compile(
    r"(ad/visit|visit\.php|adex|adbid|popunder|popcash|zoneid|zoneId)",
    re.IGNORECASE,
)
STREAM_URL_PATTERNS = re.compile(
    r"(\.m3u8|/hls/|manifest\.mpd|/chunklist|/index\.m3u|application/x-mpegurl)",
    re.IGNORECASE,
)
TS_SEGMENT = re.compile(r"\.ts(\?|$)", re.IGNORECASE)

JUNK_IFRAME = re.compile(
    r"(chatango|twitch\.tv/embed|sso-frame|newsletter|discord|analytics"
    r"|google|facebook|twitter|gravatar|recaptcha|doubleclick)",
    re.IGNORECASE,
)


async def cf_pass(page, timeout=120):
    prompted = False
    for i in range(timeout):
        title = await page.title()
        if title and title not in ("Just a moment...", ""):
            return True
        if i == 3 and not prompted:
            print("\n[ACTION REQUIRED] Click the Cloudflare verification in the camoufox browser window.", flush=True)
            prompted = True
        await asyncio.sleep(1)
    return False


def run_async(coro):
    """Run a coroutine in the background browser event loop."""
    future = asyncio.run_coroutine_threadsafe(coro, _loop)
    return future.result(timeout=120)


async def start_browser():
    global _browser, _page, _browser_ready, _browser_error
    try:
        import tempfile, os
        profile_dir = tempfile.mkdtemp(prefix="camoufox_sportsurge_")
        ctx_mgr = AsyncCamoufox(headless=False, os=_CAMOUFOX_OS, firefox_user_prefs={
            "browser.cache.disk.enable": False,
        })
        _browser = await ctx_mgr.__aenter__()
        _page = await _browser.new_page()
        await _page.goto(BASE_URL, wait_until="domcontentloaded")
        await cf_pass(_page)
        await asyncio.sleep(2)
        _browser_ready = True
        print("[browser] ready", flush=True)
    except Exception as e:
        _browser_error = str(e)
        print(f"[browser] ERROR: {e}", flush=True)


async def ensure_browser():
    if _browser_ready:
        return
    if _browser_error:
        raise RuntimeError(f"Browser failed to start: {_browser_error}")
    # Wait up to 60s for eager startup to finish
    for _ in range(60):
        if _browser_ready:
            return
        if _browser_error:
            raise RuntimeError(f"Browser failed: {_browser_error}")
        await asyncio.sleep(1)
    raise RuntimeError("Browser startup timed out")


async def _get_categories_and_games():
    await ensure_browser()
    await _page.goto(BASE_URL, wait_until="domcontentloaded")
    await asyncio.sleep(2)

    links = await _page.evaluate("""
        Array.from(document.querySelectorAll('a[href]'))
            .map(a => ({ text: a.innerText.trim(), href: a.href }))
            .filter(a => a.href && a.text.length > 0)
    """)

    categories, games, seen = [], [], set()
    for link in links:
        href, text = link["href"], link["text"]
        if href in seen or not href.startswith(BASE_URL):
            continue
        seen.add(href)
        if "/watch-" in href:
            games.append({"text": text.replace("\n", " | "), "href": href})
        elif "/list6-" in href:
            sport = href.split("/list6-")[-1]
            categories.append({"text": text, "slug": sport, "href": href})

    return categories, games


async def _get_category_games(slug):
    await ensure_browser()
    url = f"{BASE_URL}list6-{slug}"
    await _page.goto(url, wait_until="domcontentloaded")
    await asyncio.sleep(3)

    links = await _page.evaluate("""
        Array.from(document.querySelectorAll('a[href]'))
            .map(a => ({ text: a.innerText.trim(), href: a.href }))
            .filter(a => a.href && a.text.length > 0)
    """)

    games, seen = [], set()
    for link in links:
        href, text = link["href"], link["text"]
        if href in seen or "/watch-" not in href:
            continue
        seen.add(href)
        games.append({"text": text.replace("\n", " | "), "href": href})
    return games


async def _get_stream_sites(game_url):
    await ensure_browser()
    await _page.goto(game_url, wait_until="domcontentloaded", timeout=20000)
    await asyncio.sleep(3)

    html = await _page.content()
    raw_urls = re.findall(r'https?://[^\s"\'<>\)]+', html)
    links, seen = [], set()
    for url in raw_urls:
        url = url.rstrip("&;,")
        if url in seen or SKIP_DOMAINS.search(url) or AD_PATTERNS.search(url):
            continue
        seen.add(url)
        links.append(url)
    return links[:5]


async def _deep_scrape_site(site_url):
    await ensure_browser()
    captured = []

    async def on_request(req):
        if STREAM_URL_PATTERNS.search(req.url) and not TS_SEGMENT.search(req.url):
            captured.append(req.url)

    _page.on("request", on_request)
    result = {"site": site_url, "streams": [], "iframes": [], "videos": []}

    try:
        await _page.goto(site_url, wait_until="domcontentloaded", timeout=20000)
        await asyncio.sleep(6)
    except Exception as e:
        _page.remove_listener("request", on_request)
        result["error"] = str(e)
        return result

    seen_urls = set()
    deduped_streams = []
    for u in captured:
        if u not in seen_urls:
            seen_urls.add(u)
            deduped_streams.append(u)
    result["streams"] = deduped_streams

    try:
        raw_iframes = await _page.evaluate("""
            Array.from(document.querySelectorAll('iframe[src]')).map(f => f.src)
        """)
        result["iframes"] = [
            s for s in (raw_iframes or [])
            if s and not JUNK_IFRAME.search(s) and s not in seen_urls
        ]
        seen_urls.update(result["iframes"])
    except Exception:
        pass

    try:
        raw_videos = await _page.evaluate("""
            Array.from(document.querySelectorAll('video'))
                .map(v => v.src || v.currentSrc).filter(Boolean)
        """)
        result["videos"] = [v for v in (raw_videos or []) if v and v not in seen_urls]
    except Exception:
        pass

    _page.remove_listener("request", on_request)
    return result


# ---------------------------------------------------------------------------
# Background asyncio loop
# ---------------------------------------------------------------------------

def _start_loop():
    global _loop
    _loop = asyncio.new_event_loop()
    asyncio.set_event_loop(_loop)
    _loop.run_forever()


threading.Thread(target=_start_loop, daemon=True).start()
time.sleep(0.3)
# Start browser eagerly — don't wait for first request
asyncio.run_coroutine_threadsafe(start_browser(), _loop)

# ---------------------------------------------------------------------------
# Routes
# ---------------------------------------------------------------------------

@app.route("/api/status")
def api_status():
    return jsonify({
        "ready": _browser_ready,
        "error": _browser_error,
    })


@app.route("/")
def index():
    return render_template_string(HTML)


def _is_force():
    return request.args.get("force") == "1"


@app.route("/api/home")
def api_home():
    if not _is_force():
        cached = cache_get("home")
        if cached:
            return jsonify({**cached, "cached": True})
    with _lock:
        categories, games = run_async(_get_categories_and_games())
    payload = {"categories": categories, "featured_games": games}
    cache_set("home", payload)
    return jsonify({**payload, "cached": False})


@app.route("/api/category/<slug>")
def api_category(slug):
    key = f"category:{slug}"
    if not _is_force():
        cached = cache_get(key)
        if cached:
            return jsonify({**cached, "cached": True})
    with _lock:
        games = run_async(_get_category_games(slug))
    payload = {"games": games}
    cache_set(key, payload)
    return jsonify({**payload, "cached": False})


@app.route("/api/game-streams")
def api_game_streams():
    game_url = request.args.get("url")
    if not game_url:
        return jsonify({"error": "missing url"}), 400
    key = f"game-streams:{game_url}"
    if not _is_force():
        cached = cache_get(key)
        if cached:
            return jsonify({**cached, "cached": True})
    with _lock:
        sites = run_async(_get_stream_sites(game_url))
    payload = {"stream_sites": sites}
    cache_set(key, payload)
    return jsonify({**payload, "cached": False})


@app.route("/api/deep-scrape")
def api_deep_scrape():
    site_url = request.args.get("url")
    if not site_url:
        return jsonify({"error": "missing url"}), 400
    key = f"deep-scrape:{site_url}"
    if not _is_force():
        cached = cache_get(key)
        if cached:
            return jsonify({**cached, "cached": True})
    with _lock:
        result = run_async(_deep_scrape_site(site_url))
    cache_set(key, result)
    result["cached"] = False
    return jsonify(result)


@app.route("/api/cache/clear", methods=["POST"])
def api_cache_clear():
    prefix = request.args.get("prefix")
    cache_clear(prefix)
    return jsonify({"ok": True})


@app.route("/api/decrypt")
def api_decrypt():
    """
    Resolve an embed/iframe URL into a directly-playable HLS URL plus required headers.
    Returns 404 with `supported=false` if no extractor matches the host.
    """
    url = request.args.get("url")
    if not url:
        return jsonify({"error": "missing url"}), 400

    key = f"decrypt:{url}"
    if request.args.get("force") != "1":
        cached = cache_get(key)
        if cached:
            return jsonify({**cached, "cached": True})

    try:
        result = run_decrypt(url)
    except ExtractError as e:
        return jsonify({"error": str(e), "supported": True, "cached": False}), 502

    if result is None:
        return jsonify({"supported": False, "cached": False}), 404

    cache_set(key, result)
    return jsonify({**result, "supported": True, "cached": False})


STREAM_CONTENT_TYPES = re.compile(
    r"(mpegurl|x-mpegurl|mp2t|video/|octet-stream|application/vnd\.apple)",
    re.IGNORECASE,
)

@app.route("/api/test-link")
def api_test_link():
    url = request.args.get("url")
    if not url:
        return jsonify({"ok": False, "reason": "no url"}), 400
    ua = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/120.0 Safari/537.36"
    hdrs = {"User-Agent": ua, "Origin": "https://v2.sportsurge.net",
            "Referer": "https://v2.sportsurge.net/"}
    try:
        r = req_lib.get(url, headers=hdrs, timeout=8, stream=True, allow_redirects=True)
        content = next(r.iter_content(1024), b"")
        ct = r.headers.get("Content-Type", "")
        status = r.status_code

        if status >= 400:
            return jsonify({"ok": False, "status": status, "reason": f"HTTP {status}"})

        # Direct HLS playlist
        if b"#EXTM3U" in content or b"#EXT-X-" in content:
            return jsonify({"ok": True, "status": status, "reason": "valid m3u8"})

        # Video/stream content-type
        if STREAM_CONTENT_TYPES.search(ct):
            return jsonify({"ok": True, "status": status, "reason": f"stream content-type: {ct}"})

        # JSON response (API endpoint that wraps a stream) — not directly playable
        if "json" in ct or (content and content[0:1] == b"{"):
            return jsonify({"ok": False, "status": status, "reason": "API endpoint (JSON), not direct stream"})

        # HTML response = embed/player page, not direct stream
        if b"<html" in content[:200] or "html" in ct:
            return jsonify({"ok": False, "status": status, "reason": "HTML page, not direct stream"})

        return jsonify({"ok": bool(content), "status": status, "reason": ct or "unknown content"})

    except Exception as e:
        return jsonify({"ok": False, "reason": str(e)})


@app.route("/api/playlist.m3u")
def api_playlist():
    """
    Generate an M3U playlist from a list of stream URLs + optional game title.

    If a URL is a known embed (e.g. streams.center), it is decrypted server-side
    into a direct m3u8 with `#EXTVLCOPT:http-referrer=` lines so VLC can play it.
    """
    urls = request.args.getlist("url")
    title = request.args.get("title", "Sportsurge Stream")
    if not urls:
        return Response("No URLs provided", status=400)

    lines = ["#EXTM3U"]
    for i, url in enumerate(urls, 1):
        playable = url
        referer = None
        user_agent = None
        try:
            resolved = run_decrypt(url)
            if resolved:
                playable = resolved["m3u8"]
                referer = resolved.get("referer")
                user_agent = resolved.get("user_agent")
        except ExtractError:
            pass

        lines.append(f"#EXTINF:-1,{title} (Stream {i})")
        if referer:
            lines.append(f"#EXTVLCOPT:http-referrer={referer}")
        if user_agent:
            lines.append(f"#EXTVLCOPT:http-user-agent={user_agent}")
        lines.append(playable)

    m3u = "\n".join(lines) + "\n"
    safe_title = re.sub(r'[^\w\s-]', '', title).strip().replace(' ', '_')[:60]
    filename = f"{safe_title}.m3u" if safe_title else "sportsurge.m3u"
    return Response(
        m3u,
        mimetype="audio/x-mpegurl",
        headers={"Content-Disposition": f'attachment; filename="{filename}"'},
    )


# ---------------------------------------------------------------------------
# Frontend HTML
# ---------------------------------------------------------------------------

HTML = """<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>Sportsurge</title>
<style>
  * { box-sizing: border-box; margin: 0; padding: 0; }
  body { font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', sans-serif;
         background: #111; color: #eee; display: flex; height: 100vh; overflow: hidden; }

  /* Sidebar */
  #sidebar { width: 200px; min-width: 200px; background: #1a1a1a; border-right: 1px solid #2a2a2a;
             overflow-y: auto; display: flex; flex-direction: column; }
  #sidebar h2 { padding: 18px 14px 10px; font-size: 11px; text-transform: uppercase;
                letter-spacing: 1px; color: #666; }
  #sidebar .cat { padding: 10px 14px; cursor: pointer; font-size: 13px; color: #bbb;
                  border-left: 3px solid transparent; transition: all 0.15s; }
  #sidebar .cat:hover { background: #222; color: #fff; }
  #sidebar .cat.active { background: #222; color: #e84040; border-left-color: #e84040; }

  /* Main */
  #main { flex: 1; display: flex; flex-direction: column; overflow: hidden; }

  /* Header */
  #header { padding: 14px 20px; background: #1a1a1a; border-bottom: 1px solid #2a2a2a;
            display: flex; align-items: center; gap: 12px; }
  #header h1 { font-size: 18px; color: #e84040; }
  #breadcrumb { font-size: 12px; color: #555; flex: 1; }
  #refresh-btn { background: #222; color: #bbb; border: 1px solid #333; border-radius: 5px;
                 padding: 6px 12px; font-size: 12px; cursor: pointer; transition: all 0.15s; }
  #refresh-btn:hover { background: #2a2a2a; color: #fff; border-color: #e84040; }
  #refresh-btn:disabled { opacity: 0.5; cursor: default; }
  #refresh-btn.spinning span { display: inline-block; animation: spin 0.8s linear infinite; }

  /* Games panel */
  #games-panel { flex: 1; overflow-y: auto; padding: 16px; }
  .game-card { background: #1a1a1a; border: 1px solid #2a2a2a; border-radius: 8px;
               padding: 14px 16px; margin-bottom: 10px; cursor: pointer; transition: all 0.15s; }
  .game-card:hover { background: #222; border-color: #e84040; }
  .game-card.active { border-color: #e84040; background: #1f1010; }
  .game-title { font-size: 14px; font-weight: 600; color: #fff; margin-bottom: 4px; }
  .game-meta { font-size: 11px; color: #666; }

  /* Streams panel */
  #streams-panel { width: 380px; min-width: 380px; background: #1a1a1a;
                   border-left: 1px solid #2a2a2a; overflow-y: auto; padding: 16px;
                   display: none; flex-direction: column; gap: 12px; }
  #streams-panel.visible { display: flex; }
  #streams-panel h3 { font-size: 12px; text-transform: uppercase; letter-spacing: 1px; color: #666; }

  .site-card { background: #111; border: 1px solid #2a2a2a; border-radius: 6px; overflow: hidden; }
  .site-header { padding: 10px 12px; display: flex; align-items: center; justify-content: space-between;
                 cursor: pointer; }
  .site-name { font-size: 12px; color: #bbb; word-break: break-all; }
  .site-btn { background: #e84040; color: #fff; border: none; border-radius: 4px;
              padding: 4px 10px; font-size: 11px; cursor: pointer; white-space: nowrap; }
  .site-btn:hover { background: #c03030; }
  .site-btn:disabled { background: #444; cursor: default; }
  .site-streams { padding: 8px 12px 10px; border-top: 1px solid #2a2a2a; display: none; }
  .site-streams.open { display: block; }
  .stream-item { font-size: 11px; color: #4af; margin-bottom: 4px; word-break: break-all;
                 padding: 4px 6px; background: #1a1a2a; border-radius: 3px; }
  .stream-item a { color: inherit; text-decoration: none; }
  .stream-item a:hover { text-decoration: underline; }
  .stream-label { color: #888; font-size: 10px; margin-bottom: 2px; }
  .no-streams { color: #555; font-size: 11px; font-style: italic; }
  .stream-row { display: flex; align-items: center; gap: 6px; margin-bottom: 4px; }
  .stream-status { flex-shrink: 0; width: 8px; height: 8px; border-radius: 50%; background: #444; }
  .stream-status.ok { background: #4f4; }
  .stream-status.fail { background: #f44; }
  .stream-status.checking { background: #fa0; animation: pulse 1s infinite; }
  @keyframes pulse { 0%,100%{opacity:1} 50%{opacity:.4} }
  .stream-row.dead { opacity: 0.25; }
  .stream-row.dead:hover { opacity: 0.7; }

  /* Export */
  #export-bar { padding: 10px 0 4px; border-top: 1px solid #2a2a2a; margin-top: 8px;
                display: none; flex-direction: column; gap: 6px; }
  #export-bar.visible { display: flex; }
  #export-btn, #copy-btn { width: 100%; border: none; border-radius: 5px;
                padding: 8px; font-size: 12px; cursor: pointer; }
  #export-btn { background: #1a3a1a; color: #4f4; border: 1px solid #2a6a2a; }
  #export-btn:hover { background: #224; }
  #copy-btn { background: #1a2a3a; color: #4af; border: 1px solid #2a4a6a; }
  #copy-btn:hover { background: #122; }
  #copy-btn.copied { background: #223322; color: #4f4; }

  /* Loading */
  .spinner { display: inline-block; width: 14px; height: 14px; border: 2px solid #333;
             border-top-color: #e84040; border-radius: 50%; animation: spin 0.7s linear infinite; }
  @keyframes spin { to { transform: rotate(360deg); } }
  .loading-msg { color: #666; font-size: 12px; padding: 20px; text-align: center; }
</style>
</head>
<body>

<div id="sidebar">
  <h2>Sports</h2>
  <div id="cat-list"><div class="loading-msg"><span class="spinner"></span></div></div>
</div>

<div id="main">
  <div id="header">
    <h1>Sportsurge</h1>
    <span id="breadcrumb">Loading...</span>
    <button id="refresh-btn" onclick="refresh()" title="Refresh current view"><span>↻</span> Refresh</button>
  </div>
  <div id="games-panel">
    <div class="loading-msg"><span class="spinner"></span> Connecting to Sportsurge...</div>
  </div>
</div>

<div id="streams-panel">
  <h3 id="streams-title">Stream Links</h3>
  <div id="streams-list"></div>
  <div id="export-bar">
    <button id="export-btn" onclick="exportPlaylist()" title="Note: VLC often cannot play HLS streams. Use IINA, mpv, or paste URLs into VLC via Media > Open Network Stream instead.">⬇ Export .m3u (VLC may not play HLS)</button>
    <button id="copy-btn" onclick="copyAllLinks()">⧉ Copy All Working Links</button>
  </div>
</div>

<script>
let currentCategory = null;
let currentCategoryEl = null;
let currentGame = null;
let featuredGamesCache = [];
let forceRefresh = false;  // set true during manual refresh to bypass server cache
let collectedStreams = [];
let workingStreams = [];
let streamGroups = [];       // [{site, urls}] for copy formatting
let linkStatus = {};         // {url: true|false|null} — null = not tested yet

async function fetchJSON(url) {
  if (forceRefresh) {
    url += (url.includes('?') ? '&' : '?') + 'force=1';
  }
  const r = await fetch(url);
  return r.json();
}

async function waitForBrowser() {
  document.getElementById('games-panel').innerHTML = `
    <div style="max-width:520px;margin:30px auto;">
      <div style="background:#1a1a1a;border:1px solid #2a2a2a;border-radius:10px;padding:24px;">
        <div style="display:flex;align-items:center;gap:10px;margin-bottom:16px;">
          <span class="spinner"></span>
          <span style="font-size:15px;font-weight:600;color:#fff;">Starting browser...</span>
        </div>
        <div style="background:#2a1a00;border:2px solid #f90;border-radius:8px;padding:16px;margin-bottom:16px;">
          <div style="font-size:18px;font-weight:700;color:#f90;margin-bottom:8px;">⚠ Action Required</div>
          <div style="font-size:13px;color:#ffd080;line-height:1.6;">
            A <strong>camoufox browser window</strong> will open. If Cloudflare shows a security check, you must click the checkbox to continue.
          </div>
        </div>
        <div style="background:#111;border:1px solid #333;border-radius:8px;padding:14px;font-size:12px;color:#aaa;">
          <div style="margin-bottom:10px;color:#888;font-size:11px;text-transform:uppercase;letter-spacing:1px;">What to look for:</div>
          <div style="background:#1e1e2e;border:1px solid #3a3a5a;border-radius:6px;padding:12px;font-family:monospace;font-size:12px;color:#ccc;line-height:1.8;">
            <div style="color:#888;">┌─────────────────────────────────┐</div>
            <div style="color:#ccc;">│  🔒 <span style="color:#fff;font-weight:600;">Verify you are human</span>         │</div>
            <div style="color:#ccc;">│                                 │</div>
            <div style="color:#ccc;">│  <span style="display:inline-block;width:14px;height:14px;border:2px solid #4af;border-radius:3px;vertical-align:middle;margin-right:6px;background:#0a1a3a;"></span> I am not a robot           │</div>
            <div style="color:#ccc;">│                                 │</div>
            <div style="color:#888;">│  Cloudflare                     │</div>
            <div style="color:#888;">└─────────────────────────────────┘</div>
          </div>
          <div style="margin-top:10px;color:#f90;">👆 Click that checkbox in the camoufox window when it appears.</div>
        </div>
        <div style="margin-top:14px;font-size:11px;color:#555;text-align:center;">This only happens once per session.</div>
      </div>
    </div>
  `;
  while (true) {
    const s = await fetchJSON('/api/status');
    if (s.error) {
      document.getElementById('games-panel').innerHTML =
        `<div class="loading-msg" style="color:#f44">Browser error: ${s.error}</div>`;
      return false;
    }
    if (s.ready) return true;
    await new Promise(r => setTimeout(r, 1500));
  }
}

async function loadHome() {
  const ready = await waitForBrowser();
  if (!ready) return;
  const data = await fetchJSON('/api/home');
  featuredGamesCache = data.featured_games || [];
  renderCategories(data.categories, data.featured_games);
}

async function refresh() {
  const btn = document.getElementById('refresh-btn');
  if (btn.disabled) return;
  btn.disabled = true;
  btn.classList.add('spinning');
  forceRefresh = true;
  try {
    if (currentGame) {
      const card = document.querySelector('.game-card.active');
      await selectGame(currentGame, card || document.createElement('div'));
    } else if (currentCategory && currentCategoryEl) {
      await selectCategory({ slug: currentCategory, text: currentCategoryEl.textContent }, currentCategoryEl);
    } else {
      const gamesPanel = document.getElementById('games-panel');
      gamesPanel.innerHTML = '<div class="loading-msg"><span class="spinner"></span> Refreshing...</div>';
      const data = await fetchJSON('/api/home');
      featuredGamesCache = data.featured_games || [];
      renderGames(featuredGamesCache);
    }
  } finally {
    forceRefresh = false;
    btn.disabled = false;
    btn.classList.remove('spinning');
  }
}

function renderCategories(cats, featuredGames) {
  const list = document.getElementById('cat-list');
  list.innerHTML = '';

  // "All" / featured
  const all = document.createElement('div');
  all.className = 'cat active';
  all.textContent = 'Featured';
  all.onclick = () => {
    document.querySelectorAll('.cat').forEach(c => c.classList.remove('active'));
    all.classList.add('active');
    currentCategory = null;
    currentCategoryEl = null;
    currentGame = null;
    hideStreams();
    document.getElementById('breadcrumb').textContent = 'Featured Games';
    renderGames(featuredGamesCache);
  };
  list.appendChild(all);

  cats.forEach(cat => {
    const el = document.createElement('div');
    el.className = 'cat';
    el.textContent = cat.text;
    el.dataset.slug = cat.slug;
    el.onclick = () => selectCategory(cat, el);
    list.appendChild(el);
  });

  document.getElementById('breadcrumb').textContent = 'Featured Games';
  renderGames(featuredGames);
}

async function selectCategory(cat, el) {
  document.querySelectorAll('.cat').forEach(c => c.classList.remove('active'));
  el.classList.add('active');
  currentCategory = cat.slug;
  currentCategoryEl = el;
  currentGame = null;
  document.getElementById('breadcrumb').textContent = cat.text;

  const gamesPanel = document.getElementById('games-panel');
  gamesPanel.innerHTML = '<div class="loading-msg"><span class="spinner"></span> Loading games...</div>';
  hideStreams();

  const data = await fetchJSON('/api/category/' + cat.slug);
  renderGames(data.games);
}

function renderGames(games) {
  const panel = document.getElementById('games-panel');
  if (!games.length) {
    panel.innerHTML = '<div class="loading-msg">No games found.</div>';
    return;
  }
  panel.innerHTML = '';
  games.forEach(g => {
    const parts = g.text.split(' | ');
    const title = parts[0] || g.text;
    const meta = parts.slice(1).join(' · ');

    const card = document.createElement('div');
    card.className = 'game-card';
    card.innerHTML = `<div class="game-title">${title}</div><div class="game-meta">${meta}</div>`;
    card.onclick = () => selectGame(g, card);
    panel.appendChild(card);
  });
}

async function selectGame(game, card) {
  document.querySelectorAll('.game-card').forEach(c => c.classList.remove('active'));
  card.classList.add('active');
  currentGame = game;

  collectedStreams = [];
  workingStreams = [];
  streamGroups = [];
  linkStatus = {};
  document.getElementById('export-bar').classList.remove('visible');
  showStreams();
  document.getElementById('streams-title').textContent = 'Stream Sites';
  document.getElementById('streams-list').innerHTML =
    '<div class="loading-msg"><span class="spinner"></span> Fetching stream sites...</div>';

  const data = await fetchJSON('/api/game-streams?url=' + encodeURIComponent(game.href));
  const sites = data.stream_sites || [];

  if (!sites.length) {
    document.getElementById('streams-list').innerHTML = '<div class="no-streams">No stream sites found.</div>';
    return;
  }

  // Render all site cards first
  renderStreamSites(sites);

  // Then auto-scrape each one sequentially
  for (let i = 0; i < sites.length; i++) {
    const btn = document.getElementById('scrape-btn-' + i);
    if (btn) await deepScrape(i, sites[i], btn);
  }
}

function renderStreamSites(sites) {
  const list = document.getElementById('streams-list');
  list.innerHTML = '';
  sites.forEach((url, i) => {
    const card = document.createElement('div');
    card.className = 'site-card';
    const hostname = (() => { try { return new URL(url).hostname; } catch { return url; } })();
    card.innerHTML = `
      <div class="site-header">
        <span class="site-name">${hostname}</span>
        <button class="site-btn" id="scrape-btn-${i}" onclick="deepScrape(${i}, '${url.replace(/'/g,"\\'")}', this)">
          <span class="spinner"></span>
        </button>
      </div>
      <div class="site-streams" id="site-streams-${i}"></div>
    `;
    list.appendChild(card);
  });
}

async function deepScrape(idx, url, btn) {
  btn.disabled = true;
  btn.innerHTML = '<span class="spinner"></span>';

  const streamsDiv = document.getElementById('site-streams-' + idx);
  streamsDiv.classList.add('open');
  streamsDiv.innerHTML = '<div class="loading-msg">Visiting site...</div>';

  const data = await fetchJSON('/api/deep-scrape?url=' + encodeURIComponent(url));

  const seenUrls = new Set(collectedStreams);
  const all = [];
  for (const u of (data.streams || [])) {
    if (!seenUrls.has(u)) { seenUrls.add(u); all.push({ label: 'HLS/m3u8', url: u }); }
  }
  for (const u of (data.iframes || [])) {
    if (!seenUrls.has(u)) { seenUrls.add(u); all.push({ label: 'Embed iframe', url: u }); }
  }
  for (const u of (data.videos  || [])) {
    if (!seenUrls.has(u)) { seenUrls.add(u); all.push({ label: 'Video src', url: u }); }
  }

  if (all.length) {
    const streams = all.filter(s => s.label !== 'Embed iframe');
    const embeds  = all.filter(s => s.label === 'Embed iframe');

    streamsDiv.innerHTML = [
      ...streams.map((s, i) => `
        <div class="stream-label">${s.label}</div>
        <div class="stream-row">
          <span class="stream-status checking" id="status-${idx}-${i}" title="Checking..."></span>
          <div class="stream-item" style="margin:0;flex:1"><a href="${s.url}" target="_blank">${s.url}</a></div>
        </div>
      `),
      ...embeds.map(s => `
        <div class="stream-label">Player page</div>
        <div class="stream-row">
          <span class="stream-status" style="background:#888" title="Embed page — open to watch"></span>
          <div class="stream-item" style="margin:0;flex:1"><a href="${s.url}" target="_blank">${s.url}</a></div>
        </div>
      `)
    ].join('');

    btn.textContent = `${all.length} found`;
    btn.style.background = '#2a7a2a';
    // mark embed iframes as non-playable so they're excluded from export/copy
    embeds.forEach(s => { linkStatus[s.url] = false; });
    const newUrls = all.map(s => s.url).filter(u => !collectedStreams.includes(u));
    newUrls.forEach(u => collectedStreams.push(u));
    const hostname = (() => { try { return new URL(url).hostname; } catch { return url; } })();
    if (newUrls.length) streamGroups.push({ site: hostname, urls: newUrls });
    document.getElementById('export-bar').classList.add('visible');
    streams.forEach((s, i) => testLink(s.url, `status-${idx}-${i}`));
  } else {
    streamsDiv.innerHTML = '<div class="no-streams">None (login required or not live)</div>';
    btn.textContent = '—';
    btn.style.background = '#333';
  }
}

async function testLink(url, dotId) {
  const dot = document.getElementById(dotId);
  if (!dot) return;
  try {
    const data = await fetchJSON('/api/test-link?url=' + encodeURIComponent(url));
    dot.classList.remove('checking');
    dot.classList.add(data.ok ? 'ok' : 'fail');
    dot.title = data.ok ? `OK (${data.status}): ${data.reason||''}` : `Dead: ${data.reason || data.status}`;
    const row = dot.closest('.stream-row');
    if (row && !data.ok) row.classList.add('dead');
    linkStatus[url] = data.ok;
    if (data.ok && !workingStreams.includes(url)) workingStreams.push(url);
  } catch {
    dot.classList.remove('checking');
    dot.classList.add('fail');
    dot.title = 'Request error';
    const row = dot.closest('.stream-row');
    if (row) row.classList.add('dead');
    linkStatus[url] = false;
  }
}

function copyAllLinks() {
  const gameTitle = currentGame ? currentGame.text.split(' | ')[0] : 'Sportsurge';
  let text = gameTitle + '\\n' + '-'.repeat(gameTitle.length);
  let hasContent = false;

  for (const group of streamGroups) {
    // exclude only URLs confirmed dead (linkStatus === false); include working + untested
    const urls = group.urls.filter(u => linkStatus[u] !== false);
    if (!urls.length) continue;
    text += '\\n\\n\\n' + group.site + '\\n' + urls.join('\\n\\n');
    hasContent = true;
  }
  if (!hasContent) return;
  navigator.clipboard.writeText(text).then(() => {
    const btn = document.getElementById('copy-btn');
    btn.textContent = '✓ Copied!';
    btn.classList.add('copied');
    setTimeout(() => {
      btn.textContent = '⧉ Copy All Working Links';
      btn.classList.remove('copied');
    }, 2000);
  });
}

function exportPlaylist() {
  const urls = collectedStreams;
  if (!urls.length) return;
  const gameTitle = currentGame ? currentGame.text.split(' | ')[0] : 'Sportsurge';
  const params = urls.map(u => 'url=' + encodeURIComponent(u)).join('&');
  const titleParam = '&title=' + encodeURIComponent(gameTitle);
  window.location.href = '/api/playlist.m3u?' + params + titleParam;
}

function showStreams() {
  document.getElementById('streams-panel').classList.add('visible');
}
function hideStreams() {
  document.getElementById('streams-panel').classList.remove('visible');
  document.getElementById('streams-list').innerHTML = '';
}

loadHome();
</script>
</body>
</html>
"""

if __name__ == "__main__":
    import webbrowser
    def _open_browser():
        try:
            webbrowser.open("http://localhost:5000")
        except Exception:
            pass
    threading.Timer(1.5, _open_browser).start()
    app.run(host="0.0.0.0", port=5000, threaded=True, debug=False)
