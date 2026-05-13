# Sportsurge Scraper

A web app that scrapes live sports streaming links from [Sportsurge](https://v2.sportsurge.net/), tests them for availability, and exports working streams to VLC or clipboard.

## Features

- Browse all sport categories (NFL, MLB, NBA, NHL, MMA, etc.)
- Auto-scrapes top 5 stream sites per game
- Network-intercepts actual `.m3u8` / HLS stream URLs
- Real-time link validation (green/red status dot per link)
- Copy all working links to clipboard (grouped by site)
- Export VLC playlist (`.m3u`) of all found streams
- Bypasses Cloudflare via [camoufox](https://github.com/daijro/camoufox) stealth browser

## Requirements

- Python 3.8+
- macOS, Linux, or Windows

## Setup

```bash
# Clone
git clone https://github.com/dchau360/sportsurge-scrapper.git
cd sportsurge-scrapper

# Install dependencies + download camoufox browser (~300 MB, one-time)
python setup.py
```

## Usage

**macOS / Linux**
```bash
./run.sh
```

**Windows**
```
run.bat
```

Or directly:
```bash
python app.py
```

Opens at `http://localhost:5000`.

> **Note:** Camoufox will open a visible browser window to bypass Cloudflare. If you see a verification checkbox, click it. This only happens on first launch.

## Workflow

1. Select a sport from the left sidebar
2. Click a game — app auto-scrapes first 5 stream sites
3. Wait for status dots to resolve (green = working, red = dead)
4. **Copy All Working Links** — copies streams to clipboard grouped by site
5. **Export VLC Playlist** — downloads `.m3u` with all found stream URLs

## Playing Streams

> **VLC cannot play the exported `.m3u` playlist or most `.m3u8` HLS links directly.** Use one of the options below instead.

| Player | Platform | How |
|--------|----------|-----|
| **IINA** ⭐ | macOS | Drag-drop `.m3u8` URL into window, or `File > Open URL` |
| **mpv** ⭐ | macOS/Linux/Windows | `mpv https://stream.m3u8` in terminal |
| **hls.js demo** | Browser (any) | Paste URL at [hlsjs.video-dev.org/demo](https://hlsjs.video-dev.org/demo) — no install |
| **Infuse** | iOS | `Add Source` → paste URL |
| **VLC** | All | `Media > Open Network Stream` (`Ctrl+N`) → paste `.m3u8` URL directly — **not** the exported file |

## Stack

- [camoufox](https://github.com/daijro/camoufox) — stealth Firefox for Cloudflare bypass
- [Flask](https://flask.palletsprojects.com/) — local web server
- `requests` — link validation

## Disclaimer

This tool scrapes publicly accessible pages for personal use. Respect the terms of service of any streaming site you access.
