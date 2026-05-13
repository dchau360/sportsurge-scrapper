"""
Per-host stream URL extractors.

Each extractor takes an iframe/embed URL and returns the underlying playable
HLS manifest plus the headers required to play it (Referer, User-Agent).

Adding a new host: subclass Extractor, implement `match` + `extract`, register in EXTRACTORS.
"""

import re
from typing import Optional, Dict
import requests


DEFAULT_UA = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
    "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36"
)


class ExtractError(Exception):
    pass


class Extractor:
    name: str = "base"

    def match(self, url: str) -> bool:
        raise NotImplementedError

    def extract(self, url: str) -> Dict[str, str]:
        """Returns {"m3u8": str, "referer": str, "user_agent": str}."""
        raise NotImplementedError


class StreamsCenterExtractor(Extractor):
    """
    streams.center: fetches embed page, extracts `input` blob,
    POSTs to /embed/decrypt.php, gets back m3u8 URL.

    Required to play the returned m3u8: Referer: https://streams.center/
    """

    name = "streams.center"
    # Matches both /embed/hls.php?stream=N and /embed/chN.php
    PATTERN = re.compile(r"streams\.center/embed/(?:hls\.php\?stream=|ch)(\d+)", re.IGNORECASE)

    def match(self, url: str) -> bool:
        return bool(self.PATTERN.search(url))

    def extract(self, url: str) -> Dict[str, str]:
        m = self.PATTERN.search(url)
        if not m:
            raise ExtractError("URL does not match streams.center embed pattern")
        stream_id = m.group(1)
        embed_url = f"https://streams.center/embed/hls.php?stream={stream_id}"

        headers = {
            "User-Agent": DEFAULT_UA,
            "Referer": "https://streams.center/",
        }
        r = requests.get(embed_url, headers=headers, timeout=10)
        if r.status_code >= 400:
            raise ExtractError(f"Embed page returned HTTP {r.status_code}")

        match = re.search(r'input:\s*"([^"]+)"', r.text)
        if not match:
            raise ExtractError("Encrypted input not found in embed page")
        encrypted = match.group(1)

        decrypt_headers = {
            **headers,
            "Content-Type": "application/x-www-form-urlencoded",
            "Referer": embed_url,
        }
        r2 = requests.post(
            "https://streams.center/embed/decrypt.php",
            data={"input": encrypted},
            headers=decrypt_headers,
            timeout=10,
        )
        if r2.status_code >= 400:
            raise ExtractError(f"Decrypt endpoint returned HTTP {r2.status_code}")

        m3u8 = r2.text.strip()
        if not m3u8.startswith("http"):
            raise ExtractError(f"Decrypt returned non-URL response: {m3u8[:100]}")

        return {
            "m3u8": m3u8,
            "referer": "https://streams.center/",
            "user_agent": DEFAULT_UA,
        }


EXTRACTORS = [
    StreamsCenterExtractor(),
]


def decrypt(url: str) -> Optional[Dict[str, str]]:
    """
    Find an extractor for the URL and run it. Returns None if no extractor matches.
    Raises ExtractError if extraction fails.
    """
    for ex in EXTRACTORS:
        if ex.match(url):
            result = ex.extract(url)
            result["extractor"] = ex.name
            return result
    return None
