package com.sportsurge.browser

object StreamSniffer {
    const val JS_BRIDGE_NAME = "SportsurgeBridge"

    val injectionScript: String = """
        (function() {
            if (window.__sportsurgeInjected) return;
            window.__sportsurgeInjected = true;

            const STREAM_RE = /(\.m3u8|\/hls\/|manifest\.mpd|\/chunklist|\/index\.m3u|application\/x-mpegurl)/i;
            const TS_RE = /\.ts(\?|$)/i;
            const AD_RE = /(ad\/visit|visit\.php|adex|adbid|popunder|popcash|zoneid)/i;

            function findBestIframe() {
                if (window !== window.top) return window.location.href;
                const frames = Array.from(document.querySelectorAll('iframe'));
                for (const f of frames) {
                    const s = f.src || '';
                    if (s && !s.startsWith('about:') && !AD_RE.test(s)) return s;
                }
                return '';
            }

            function safeAbs(url) {
                try { return new URL(url, window.location.href).href; } catch (e) { return url; }
            }

            function postStream(absUrl) {
                if (!absUrl || TS_RE.test(absUrl) || AD_RE.test(absUrl)) return;
                if (window.SportsurgeBridge && typeof window.SportsurgeBridge.onStreamDetected === 'function') {
                    window.SportsurgeBridge.onStreamDetected(
                        absUrl,
                        document.title || '',
                        window.location.href || '',
                        findBestIframe(),
                        window.location.origin || ''
                    );
                }
            }

            function reportStream(url) {
                if (!url || typeof url !== 'string') return;
                const abs = safeAbs(url);
                if (STREAM_RE.test(abs)) postStream(abs);
            }

            const origFetch = window.fetch;
            if (origFetch) {
                window.fetch = function(input, init) {
                    let reqUrl = '';
                    try {
                        reqUrl = typeof input === 'string' ? input : (input && input.url) || '';
                        reportStream(reqUrl);
                    } catch (e) {}
                    return origFetch.apply(this, arguments).then(res => {
                        try {
                            const ct = (res.headers && res.headers.get('content-type')) || '';
                            const finalUrl = res.url || reqUrl;
                            const abs = finalUrl ? safeAbs(finalUrl) : '';
                            if (/mpegurl|dash\+xml/i.test(ct)) {
                                postStream(abs);
                            } else if (abs && !TS_RE.test(abs) && !AD_RE.test(abs)) {
                                res.clone().text().then(txt => {
                                    const head = (txt || '').trimStart().slice(0, 64);
                                    if (head.startsWith('#EXTM3U') || head.startsWith('<MPD')) postStream(abs);
                                }).catch(() => {});
                            }
                        } catch (e) {}
                        return res;
                    });
                };
            }

            const origOpen = XMLHttpRequest.prototype.open;
            XMLHttpRequest.prototype.open = function(method, url) {
                try {
                    this.__ssUrl = url;
                    reportStream(url);
                    this.addEventListener('load', function() {
                        try {
                            const finalUrl = this.responseURL || this.__ssUrl;
                            if (!finalUrl || TS_RE.test(finalUrl) || AD_RE.test(finalUrl)) return;
                            const abs = safeAbs(finalUrl);
                            const ct = (this.getResponseHeader && this.getResponseHeader('content-type')) || '';
                            if (/mpegurl|dash\+xml/i.test(ct)) { postStream(abs); return; }
                            let head = '';
                            if (this.responseType === '' || this.responseType === 'text') {
                                head = (this.responseText || '').trimStart().slice(0, 64);
                            } else if (this.responseType === 'arraybuffer' && this.response instanceof ArrayBuffer) {
                                head = new TextDecoder().decode(new Uint8Array(this.response.slice(0, 64))).trimStart();
                            }
                            if (head.startsWith('#EXTM3U') || head.startsWith('<MPD')) postStream(abs);
                        } catch (e) {}
                    });
                } catch (e) {}
                return origOpen.apply(this, arguments);
            };

            if (window.MediaKeySession && MediaKeySession.prototype && MediaKeySession.prototype.update) {
                const origUpdate = MediaKeySession.prototype.update;
                function b64urlToHex(b64) {
                    let s = b64.replace(/-/g, '+').replace(/_/g, '/');
                    while (s.length % 4) s += '=';
                    const bin = atob(s);
                    let hex = '';
                    for (let i = 0; i < bin.length; i++) hex += bin.charCodeAt(i).toString(16).padStart(2, '0');
                    return hex;
                }
                MediaKeySession.prototype.update = function(response) {
                    try {
                        const bytes = response instanceof ArrayBuffer ? new Uint8Array(response)
                            : (ArrayBuffer.isView(response) ? new Uint8Array(response.buffer, response.byteOffset, response.byteLength) : null);
                        if (bytes) {
                            const json = JSON.parse(new TextDecoder().decode(bytes));
                            if (json && Array.isArray(json.keys)) {
                                const pairs = {};
                                for (const entry of json.keys) {
                                    if (entry.k && entry.kid) pairs[b64urlToHex(entry.kid)] = b64urlToHex(entry.k);
                                }
                                if (Object.keys(pairs).length > 0 && window.SportsurgeBridge) {
                                    window.SportsurgeBridge.onClearKeys(JSON.stringify(pairs));
                                }
                            }
                        }
                    } catch (e) {}
                    return origUpdate.apply(this, arguments);
                };
            }

            const dummyWin = {
                closed: false,
                focus: function() {}, blur: function() {},
                close: function() { this.closed = true; },
                postMessage: function() {},
                document: { open: function() {}, write: function() {}, writeln: function() {}, close: function() {} },
                location: { href: '', assign: function() {}, replace: function() {} }
            };
            window.open = function(url) {
                try {
                    const raw = (url || '').toString().trim();
                    if (!raw || raw === 'about:blank' || raw.startsWith('javascript:')) return dummyWin;
                    const abs = safeAbs(raw);
                    if (abs.startsWith('about:') || abs.startsWith('javascript:')) return dummyWin;
                    if (window.SportsurgeBridge) {
                        window.SportsurgeBridge.onPopupAttempt(abs);
                        return dummyWin;
                    }
                } catch (e) {}
                return dummyWin;
            };
        })();
    """.trimIndent()
}
