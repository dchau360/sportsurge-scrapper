# Sportsurge Browser & Stream Scraper

A multi-platform streaming browser, pop-up blocker, and stream-casting suite built around [Sportsurge](https://v2.sportsurge.net/), supporting **iPhone/iPad**, **macOS**, **Android Mobile & Android TV**, **Windows**, **Linux**, and a **LAN Share Server / Web Player / MCP endpoint**.

---

## Repository Structure

| Path | Platform | Stack |
|------|----------|-------|
| `ios/SportsurgeBrowser/` | iPhone, iPad, macOS | SwiftUI, `WKWebView`, `AVKit`, `GoogleCast` (iOS), `Network.framework` Cast v2 + `ScreenCaptureKit` (macOS) |
| `android/` | Android Mobile & Android TV | Kotlin, `WebView`, Leanback, Media3 `ExoPlayer` (PiP), Google Cast SDK, SSDP/DLNA |
| `desktop/` | Windows & Linux (and macOS) | Electron, pure-Node mDNS/Cast v2 & DLNA, Chromium `<webview>` |
| `share_server.py` | LAN Server / Web Player / MCP | Python, Flask, `ffmpeg` ClearKey HLS decryptor |
| `app.py` / `scraper.py` | Desktop Web Scraper | Python, `camoufox`, Flask |
| `chrome-extension/` | Desktop Chrome (and Edge, Brave) | Manifest V3 extension: the apps' pop-up prompt and default rules |
| `shared/default_popup_policies.json` | All platforms | Bundled default pop-up `Block` / `Allow` domain rules (42 rules) |

---

## Features Across Platforms

- **Interactive Pop-up Blocker (Destination-Domain Based)**
  - Prompts **Allow**, **Allow Always**, **Deny** (10s cooldown), or **Block `<popup-domain>`**—blocking the pop-up's destination domain without blocking the streaming site you're browsing.
  - Drops `about:blank` / `javascript:` pop-up retry loops automatically.
  - Ships with 42 pre-configured rules in `default_popup_policies.json` plus a rule manager UI.
- **Stream & ClearKey Sniffer**
  - Captures `.m3u8` (HLS), `.mpd` (DASH), `<video>` sources, `fetch`/`XHR` (`text` & `arraybuffer`) manifests, `iframe` URLs, `Referer`/`Origin`, cookies, and `org.w3.clearkey` `kid:key` pairs.
  - Keeps **Detected Streams** and **Recently Used Streams** newest-first, deduplicated, with timestamps and one-tap removal.
- **On-Device Playback & Pop-Out**
  - **Picture-in-Picture (PiP)** on iOS, macOS, and Android (`ExoPlayer` / `AVPlayerViewController`).
  - **Floating Pop-Out Mini-Player** on macOS and Desktop Electron (preserves match-page `Referer`/`baseURL` for `ClearKeyEmbed` streams).
- **Casting Support**
  - **AirPlay**: Native `AVPlayer` + `AVRoutePickerView` (iOS & macOS).
  - **Chromecast**: Google Cast SDK (iOS & Android), pure-Swift `Network.framework` Cast v2 TLS client (macOS), pure-Node mDNS + Cast v2 TLS client (Windows & Linux), plus built-in **Cast Window** (`ScreenCaptureKit` + `h264_videotoolbox` via `ffmpeg`) on macOS.
  - **DLNA / UPnP**: SSDP discovery (`239.255.255.250:1900`) + `AVTransport` SOAP playback on all platforms.
  - **Miracast**: Not supported on iOS/macOS (Apple restricts Wi-Fi Direct APIs); use AirPlay, Chromecast, or DLNA instead.
- **Bookmarks & Favorites**
  - Star button in the address bar, horizontal Favorites bar, and full Bookmarks manager (pre-seeded with Sportsurge).

---

## 1. iOS & macOS (`ios/SportsurgeBrowser/`)

**Requirements:** macOS with Xcode (and `xcodegen` if regenerating `SportsurgeBrowser.xcodeproj`).

1. Open [SportsurgeBrowser.xcodeproj](file:///Users/dchau/gr/sportsurge-scrapper/ios/SportsurgeBrowser/SportsurgeBrowser.xcodeproj) in Xcode.
2. Select either scheme:
   - **`SportsurgeBrowser`** — iPhone / iPad (supports AirPlay, Chromecast via `google-cast-ios-sdk`, DLNA, PiP, Share).
   - **`SportsurgeBrowserMac`** — Native macOS app (supports AirPlay, Chromecast Cast v2, DLNA, Floating Pop-Out + Window Cast via `ScreenCaptureKit`, PiP, Share).
3. In **Signing & Capabilities**, select your Apple ID **Team** (and adjust Bundle Identifier if needed), then press **Run (`⌘R`)**.

To regenerate the Xcode project from [project.yml](file:///Users/dchau/gr/sportsurge-scrapper/ios/SportsurgeBrowser/project.yml):
```bash
cd ios/SportsurgeBrowser
xcodegen generate
```

---

## 2. Android Mobile & Android TV (`android/`)

Universal APK supporting both touchscreens and Android TV D-pad navigation (`LEANBACK_LAUNCHER`).

**Build Debug APK:**
```bash
cd android
./gradlew assembleDebug
```
Output APK: `android/app/build/outputs/apk/debug/app-debug.apk`

**Remote-friendly TV cursor (built-in "Mouse Toggle"):** on Android TV the 🖱 button toggles a cursor over the page: the D-pad moves it (it speeds up while held), OK clicks (hold = long-press/drag), and pushing past the top/bottom edge scrolls. Pushing up when the page is already at the top hands focus back to the toolbar. Double-press play/pause also toggles it.

**Phone as a TV mouse:** the iOS and Android phone apps have a touchpad (🖱 / mouse icon) that controls the TV app's system-wide cursor over Wi-Fi (Bonjour `_ssmouse._tcp`, TCP port 47800, PIN pairing on first connect).
On the TV, turn on the **Sportsurge Phone Mouse** accessibility service (hold 🖱 in the TV app for a shortcut), or over ADB:
```bash
adb shell settings put secure enabled_accessibility_services com.sportsurge.browser/com.sportsurge.browser.RemoteMouseService
```
Devices like the Chromecast report no touchscreen, so Android rejects taps from accessibility services. To work around this, the service starts a small touch helper through the TV's own network ADB (port 5555). The first time, the TV asks to **Allow USB debugging**: tick *Always allow*. If you don't allow it, taps and scrolls fall back to accessibility actions.

**Install via ADB (Phone or Android TV):**
```bash
adb install -r android/app/build/outputs/apk/debug/app-debug.apk
```

---

## 3. Windows & Linux Desktop (`desktop/`)

Electron browser app with Chromium `<webview>`, pop-up modal, ClearKey/HLS sniffer, always-on-top Pop-Out window, pure-Node Chromecast & DLNA, and Share to Server.

**Run locally:**
```bash
cd desktop
npm install
npm start
```

**Package installers:**
```bash
cd desktop
npm run build:win    # Windows .exe (NSIS + portable)
npm run build:linux  # Linux AppImage + .deb
npm run build:all    # Both Windows and Linux
```

---

## 4. LAN Share Server, Web Player & MCP (`share_server.py`)

Shares working streams (with `iframe_url`, `Referer`, `Origin`, `User-Agent`, cookies, and `clear_keys`) from any device to any browser, `mpv`, or AI MCP client on your Wi-Fi.

**Start the server:**
```bash
pip3 install flask
python3 share_server.py
```

**Endpoints:**
- **Web Player (`http://<your-mac-ip>:5050/player`)**:
  - **HLS Player (Proxied)** (`/proxy/<stream_id>`): Forwards `Referer`, `Origin`, `User-Agent`, and cookies server-side to bypass browser CORS/header checks.
  - **HLS Decrypted (ClearKey)** (`/clearkey/<stream_id>/index.m3u8`): Uses `ffmpeg` (`-decryption_key` / `-decryption_keys`) to decrypt ClearKey HLS streams on the fly.
  - **Direct HLS** / **Iframe Embed** / **Open Iframe in Tab** / **Prune Dead** / copyable `mpv` command.
- **REST API**: `GET /api/streams`, `POST /api/streams`, `DELETE /api/streams/<id>`, `POST /api/streams/check`
- **MCP Streamable HTTP (`http://<your-mac-ip>:5050/mcp`)**: Exposes `list_streams` and `remove_stream` tools over JSON-RPC 2.0.

---

## 5. Python Camoufox Scraper (`app.py`)

Original stealth-browser scraper for `v2.sportsurge.net` that bypasses Cloudflare via [camoufox](https://github.com/daijro/camoufox), intercepts `.m3u8` URLs, validates links, and automatically forwards working streams to `share_server.py` (`http://127.0.0.1:5050/api/streams`) when running.

```bash
python3 setup.py   # one-time dependency & camoufox setup
./run.sh           # macOS / Linux (or run.bat on Windows)
```
Opens at `http://localhost:5000`.

---

## 6. Chrome Pop-up Guard Extension (`chrome-extension/`)

A Manifest V3 extension that brings the apps' pop-up prompt to desktop Chrome. When a page tries to open a pop-up (`window.open`, a `target=_blank` link, a targeted form, a synthetic click on a hidden link), it asks **Allow** (open this one), **Allow always** (remember Allow for the pop-up's host), **Deny** (block this one, with a 10 s cooldown for that host) or **Block** (remember Block for that host). Remembered hosts open or drop silently. `about:blank` / `javascript:` pop-ups are dropped. It ships the same 42 default rules (`default_popup_policies.json`). Rules are kept in `chrome.storage.sync`, so they survive restarts and follow your Chrome profile. As a backstop, new tabs that bypass the page hook (pop-unders) are closed and prompted for, unless you opened them yourself (Ctrl/Cmd/middle click, or the link's context menu). **It only asks on sites you turn on:** open a site, click the toolbar button and tick **Ask about pop-ups on &lt;site&gt;** (a site also covers its subdomains, and `www.` is dropped). Everywhere else the prompt is off, but the remembered rules still apply: pop-ups to Block hosts are still dropped (and their pop-under tabs closed), and everything else opens normally. The toolbar icon is blue where it asks and grey where only the rules apply. To be asked everywhere instead, switch **Ask about pop-ups on** to **all sites**; the same checkbox then turns the prompt off for individual sites. The toolbar button also lists remembered pop-up rules with remove buttons and lets you add one.

**Install unpacked:**
1. Open `chrome://extensions` and turn on **Developer mode** (top right).
2. Click **Load unpacked** and pick the `chrome-extension/` folder.
3. Pin **Pop-up Guard** from the puzzle-piece menu to reach its rule list.

After editing the files, click the reload icon on the extension's card.

**Try it:** content scripts don't run on `file://` pages (unless you turn on *Allow access to file URLs*), so serve the test page:
```bash
cd chrome-extension
python3 -m http.server 8000
```
Then open `http://localhost:8000/test.html`, turn the extension on for `localhost` from its toolbar button, and reload. It fires an auto pop-up on load and has buttons for `window.open`, a `_blank` link, a detached link, a form, and the default Allow/Block hosts. `tests/e2e.mjs` drives the same page in Chrome for Testing with Puppeteer (see the comment at the top of the file).

---

## Disclaimer

This project is for personal use. Respect the terms of service of any site or stream you access.
