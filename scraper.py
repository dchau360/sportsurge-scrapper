#!/usr/bin/env python3
"""
Sportsurge streaming link scraper.

Uses camoufox (stealth Firefox) to bypass Cloudflare. For each game:
  1. Scrapes the top 5 stream site URLs from the sportsurge game page
  2. Visits each stream site and captures the actual video stream
     (m3u8 HLS URL, iframe embed src, or video src)

Usage:
    python3 scraper.py                      # scrape all games, print JSON
    python3 scraper.py -o results.json      # save to file
    python3 scraper.py --max-games 5        # limit number of games scraped
    python3 scraper.py --sport baseball     # filter by sport category name
    python3 scraper.py --categories         # list sport categories only
"""

import asyncio
import json
import re
import sys
import argparse
from datetime import datetime

from camoufox.async_api import AsyncCamoufox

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

# Patterns that indicate an actual video stream URL
STREAM_URL_PATTERNS = re.compile(
    r"(\.m3u8|/hls/|/stream/|/live/|/embed/|/player/|/proxy/|\.ts\?|manifest\.mpd)",
    re.IGNORECASE,
)


async def cf_pass(page, timeout=40):
    for _ in range(timeout):
        title = await page.title()
        if title and title not in ("Just a moment...", ""):
            return True
        await asyncio.sleep(1)
    return False


async def get_homepage_data(page):
    await page.goto(BASE_URL, wait_until="domcontentloaded")
    ok = await cf_pass(page)
    if not ok:
        print("[warn] Cloudflare didn't clear on homepage", file=sys.stderr)
    await asyncio.sleep(2)

    all_links = await page.evaluate("""
        Array.from(document.querySelectorAll('a[href]'))
            .map(a => ({ text: a.innerText.trim(), href: a.href }))
            .filter(a => a.href && a.text.length > 0)
    """)

    categories, games, seen = [], [], set()
    for link in all_links:
        href, text = link["href"], link["text"]
        if href in seen or not href.startswith(BASE_URL):
            continue
        seen.add(href)
        if "/watch-" in href:
            games.append(link)
        elif "/list6-" in href:
            categories.append(link)

    return categories, games


async def get_sportsurge_stream_links(page, game_url):
    """Step 1: get top 5 stream site URLs from sportsurge game page."""
    try:
        await page.goto(game_url, wait_until="domcontentloaded", timeout=20000)
        await asyncio.sleep(3)
    except Exception as e:
        print(f"    [err] {e}", file=sys.stderr)
        return []

    html = await page.content()
    raw_urls = re.findall(r'https?://[^\s"\'<>\)]+', html)
    links, seen = [], set()
    for url in raw_urls:
        url = url.rstrip("&;,")
        if url in seen or SKIP_DOMAINS.search(url) or AD_PATTERNS.search(url):
            continue
        seen.add(url)
        links.append(url)
    return links[:5]


async def deep_scrape_stream_site(page, stream_site_url):
    """
    Step 2: visit a stream site and capture the actual video stream URL.
    Strategy (in order):
      a) network intercept — catch any .m3u8 / HLS request
      b) iframe src that looks like a player embed
      c) <video> src / currentSrc
    Returns dict with found stream info, or None.
    """
    captured_streams = []

    async def on_request(req):
        url = req.url
        if STREAM_URL_PATTERNS.search(url):
            captured_streams.append(url)

    page.on("request", on_request)

    result = {"site": stream_site_url, "streams": [], "iframes": [], "videos": []}

    try:
        await page.goto(stream_site_url, wait_until="domcontentloaded", timeout=20000)
        await asyncio.sleep(6)  # let player JS initialise and request stream
    except Exception as e:
        print(f"      [err visiting {stream_site_url}] {e}", file=sys.stderr)
        page.remove_listener("request", on_request)
        return result

    # a) network-captured stream URLs
    result["streams"] = list(dict.fromkeys(captured_streams))  # dedupe, preserve order

    # b) iframe srcs (player embeds)
    try:
        iframes = await page.evaluate("""
            Array.from(document.querySelectorAll('iframe[src]'))
                .map(f => f.src)
                .filter(s => s && !s.includes('twitch.tv/embed') && !s.includes('sso-frame'))
        """)
        result["iframes"] = iframes
    except Exception:
        pass

    # c) video element sources
    try:
        videos = await page.evaluate("""
            Array.from(document.querySelectorAll('video'))
                .map(v => v.src || v.currentSrc)
                .filter(Boolean)
        """)
        result["videos"] = videos
    except Exception:
        pass

    page.remove_listener("request", on_request)
    return result


async def scrape(max_games=None, sport_filter=None, categories_only=False):
    results = {
        "scraped_at": datetime.utcnow().isoformat() + "Z",
        "categories": [],
        "games": [],
    }

    async with AsyncCamoufox(headless=False, os="macos") as browser:
        page = await browser.new_page()
        print("Loading sportsurge (Cloudflare ~10s)...", file=sys.stderr)

        categories, games = await get_homepage_data(page)
        results["categories"] = [c["text"] for c in categories]
        print(f"Categories: {len(categories)} | Games: {len(games)}", file=sys.stderr)

        if categories_only:
            return results

        if sport_filter:
            games = [g for g in games if sport_filter.lower() in g["text"].lower()]
            print(f"Filtered to {len(games)} matching '{sport_filter}'", file=sys.stderr)

        if max_games:
            games = games[:max_games]

        for i, game in enumerate(games, 1):
            title = game["text"].replace("\n", " | ")
            print(f"\n[{i}/{len(games)}] {title[:70]}", file=sys.stderr)

            # Step 1: get top 5 stream site URLs
            stream_sites = await get_sportsurge_stream_links(page, game["href"])
            print(f"  Stream sites found: {len(stream_sites)}", file=sys.stderr)

            # Step 2: visit each stream site, capture actual stream
            deep_results = []
            for j, site_url in enumerate(stream_sites, 1):
                print(f"  [{j}/5] {site_url[:70]}", file=sys.stderr)
                info = await deep_scrape_stream_site(page, site_url)
                total = len(info["streams"]) + len(info["iframes"]) + len(info["videos"])
                print(f"        streams={len(info['streams'])} iframes={len(info['iframes'])} videos={len(info['videos'])}", file=sys.stderr)
                deep_results.append(info)

            results["games"].append({
                "title": title,
                "url": game["href"],
                "stream_sites": deep_results,
            })

    return results


def main():
    parser = argparse.ArgumentParser(description="Sportsurge deep stream scraper")
    parser.add_argument("-o", "--output", default=None, help="Output JSON file")
    parser.add_argument("--max-games", type=int, default=None)
    parser.add_argument("--sport", default=None)
    parser.add_argument("--categories", action="store_true")
    args = parser.parse_args()

    results = asyncio.run(scrape(
        max_games=args.max_games,
        sport_filter=args.sport,
        categories_only=args.categories,
    ))

    output = json.dumps(results, indent=2, ensure_ascii=False)
    if args.output:
        with open(args.output, "w") as f:
            f.write(output)
        print(f"\nSaved to {args.output}", file=sys.stderr)
    else:
        print(output)


if __name__ == "__main__":
    main()
