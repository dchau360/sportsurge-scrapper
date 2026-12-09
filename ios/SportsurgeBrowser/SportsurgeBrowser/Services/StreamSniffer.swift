import Foundation
import WebKit

enum StreamSniffer {
    static let messageHandlerName = "streamSniffer"
    static let popupMessageHandlerName = "popupInterceptor"

    /// Injected at documentStart to intercept HLS/DASH stream URLs and JS window.open popups.
    static let userScriptSource = """
    (function() {
        if (window.__sportsurgeInjected) return;
        window.__sportsurgeInjected = true;

        const STREAM_RE = /(\\.m3u8|\\/hls\\/|manifest\\.mpd|\\/chunklist|\\/index\\.m3u|application\\/x-mpegurl)/i;
        const TS_RE = /\\.ts(\\?|$)/i;
        const AD_RE = /(ad\\/visit|visit\\.php|adex|adbid|popunder|popcash|zoneid)/i;

        function findBestIframe() {
            if (window !== window.top) {
                return window.location.href;
            }
            const frames = Array.from(document.querySelectorAll('iframe'));
            for (const f of frames) {
                const s = f.src || '';
                if (s && !s.startsWith('about:') && !AD_RE.test(s)) {
                    return s;
                }
            }
            return '';
        }

        function reportStream(url) {
            if (!url || typeof url !== 'string') return;
            try {
                const abs = new URL(url, window.location.href).href;
                if (STREAM_RE.test(abs) && !TS_RE.test(abs) && !AD_RE.test(abs)) {
                    window.webkit?.messageHandlers?.streamSniffer?.postMessage({
                        url: abs,
                        title: document.title || '',
                        pageURL: window.location.href,
                        iframeURL: findBestIframe(),
                        origin: window.location.origin || ''
                    });
                }
            } catch (e) {}
        }

        function safeAbs(url) {
            try { return new URL(url, window.location.href).href; } catch (e) { return url; }
        }

        function postStream(absUrl) {
            if (!absUrl || TS_RE.test(absUrl) || AD_RE.test(absUrl)) return;
            window.webkit?.messageHandlers?.streamSniffer?.postMessage({
                url: absUrl,
                title: document.title || '',
                pageURL: window.location.href || '',
                iframeURL: findBestIframe(),
                origin: window.location.origin || ''
            });
        }

        // Hook fetch (check both request URL and response content-type / #EXTM3U / <MPD body)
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
                        const abs = finalUrl ? new URL(finalUrl, window.location.href).href : '';
                        if (/mpegurl|dash\\+xml/i.test(ct)) {
                            postStream(abs);
                        } else if (abs && !TS_RE.test(abs) && !AD_RE.test(abs)) {
                            res.clone().text().then(txt => {
                                const head = (txt || '').trimStart().slice(0, 64);
                                if (head.startsWith('#EXTM3U') || head.startsWith('<MPD')) {
                                    postStream(abs);
                                }
                            }).catch(() => {});
                        }
                    } catch (e) {}
                    return res;
                });
            };
        }

        // Hook XMLHttpRequest (text + arraybuffer + content-type)
        const origOpen = XMLHttpRequest.prototype.open;
        XMLHttpRequest.prototype.open = function(method, url) {
            try {
                this.__ssUrl = url;
                reportStream(url);
                this.addEventListener('load', function() {
                    try {
                        const finalUrl = this.responseURL || this.__ssUrl;
                        if (!finalUrl || TS_RE.test(finalUrl) || AD_RE.test(finalUrl)) return;
                        const abs = new URL(finalUrl, window.location.href).href;
                        const ct = (this.getResponseHeader && this.getResponseHeader('content-type')) || '';
                        if (/mpegurl|dash\\+xml/i.test(ct)) {
                            postStream(abs);
                            return;
                        }
                        let head = '';
                        if (this.responseType === '' || this.responseType === 'text') {
                            head = (this.responseText || '').trimStart().slice(0, 64);
                        } else if (this.responseType === 'arraybuffer' && this.response instanceof ArrayBuffer) {
                            const slice = new Uint8Array(this.response.slice(0, 64));
                            head = new TextDecoder().decode(slice).trimStart();
                        }
                        if (head.startsWith('#EXTM3U') || head.startsWith('<MPD')) {
                            postStream(abs);
                        }
                    } catch (e) {}
                });
            } catch (e) {}
            return origOpen.apply(this, arguments);
        };

        // Observe video/source tags + PerformanceResourceTiming entries
        function scanMedia() {
            document.querySelectorAll('video, source').forEach(el => {
                if (el.src) reportStream(el.src);
                if (el.currentSrc) reportStream(el.currentSrc);
            });
            try {
                if (window.performance && typeof performance.getEntriesByType === 'function') {
                    performance.getEntriesByType('resource').forEach(entry => {
                        if (entry && entry.name) reportStream(entry.name);
                    });
                }
            } catch (e) {}
            try {
                const re = /https?:\\/\\/[^\\s"'<>\\\\]+\\.(?:m3u8|mpd)(?:\\?[^\\s"'<>\\\\]*)?/gi;
                Array.from(document.scripts || []).forEach(s => {
                    const txt = s.textContent || '';
                    let m;
                    while ((m = re.exec(txt)) !== null) {
                        reportStream(m[0]);
                    }
                });
            } catch (e) {}
        }

        function enterPiP(video) {
            if (!video) return false;
            try {
                if (typeof video.webkitSetPresentationMode === 'function') {
                    video.webkitSetPresentationMode('picture-in-picture');
                    return true;
                } else if (typeof video.requestPictureInPicture === 'function') {
                    video.requestPictureInPicture().catch(() => {});
                    return true;
                }
            } catch (e) {}
            return false;
        }

        function attachPiPButtons() {
            document.querySelectorAll('video').forEach(v => {
                if (v.__ssPipBtnAttached) return;
                v.__ssPipBtnAttached = true;
                const parent = v.parentElement;
                if (!parent) return;
                if (getComputedStyle(parent).position === 'static') {
                    parent.style.position = 'relative';
                }
                const btn = document.createElement('button');
                btn.textContent = 'PiP';
                btn.type = 'button';
                btn.style.cssText = 'position:absolute;top:10px;right:10px;z-index:2147483647;background:rgba(0,0,0,0.65);color:#fff;border:1px solid rgba(255,255,255,0.35);border-radius:6px;padding:4px 9px;font:600 12px -apple-system,sans-serif;cursor:pointer;backdrop-filter:blur(4px);';
                btn.addEventListener('click', function(ev) {
                    ev.stopPropagation();
                    ev.preventDefault();
                    enterPiP(v);
                }, true);
                parent.appendChild(btn);
            });
        }

        // Catch native <video> playback (even if URL has no .m3u8 extension)
        ['loadedmetadata', 'play'].forEach(evtName => {
            document.addEventListener(evtName, function(e) {
                const v = e && e.target;
                if (v && v.tagName === 'VIDEO') {
                    const src = v.currentSrc || v.src || '';
                    if (src && /^https?:/i.test(src)) {
                        postStream(safeAbs(src));
                    }
                }
            }, true);
        });

        const observer = new MutationObserver(() => { scanMedia(); attachPiPButtons(); });
        if (document.documentElement) {
            observer.observe(document.documentElement, { childList: true, subtree: true, attributes: true, attributeFilter: ['src'] });
        }
        window.addEventListener('DOMContentLoaded', () => { scanMedia(); attachPiPButtons(); });

        // Hook ClearKey EME MediaKeySession.update to capture kid:key hex
        if (window.MediaKeySession && MediaKeySession.prototype && MediaKeySession.prototype.update) {
            const origUpdate = MediaKeySession.prototype.update;
            function b64urlToHex(b64) {
                let s = b64.replace(/-/g, '+').replace(/_/g, '/');
                while (s.length % 4) s += '=';
                const bin = atob(s);
                let hex = '';
                for (let i = 0; i < bin.length; i++) {
                    hex += bin.charCodeAt(i).toString(16).padStart(2, '0');
                }
                return hex;
            }
            MediaKeySession.prototype.update = function(response) {
                try {
                    const bytes = response instanceof ArrayBuffer ? new Uint8Array(response)
                        : (ArrayBuffer.isView(response) ? new Uint8Array(response.buffer, response.byteOffset, response.byteLength) : null);
                    if (bytes) {
                        const text = new TextDecoder().decode(bytes);
                        const json = JSON.parse(text);
                        if (json && Array.isArray(json.keys)) {
                            const pairs = {};
                            for (const entry of json.keys) {
                                if (entry.k && entry.kid) {
                                    pairs[b64urlToHex(entry.kid)] = b64urlToHex(entry.k);
                                }
                            }
                            if (Object.keys(pairs).length > 0) {
                                window.webkit?.messageHandlers?.streamSniffer?.postMessage({
                                    type: 'clearkey',
                                    clearKeys: pairs
                                });
                            }
                        }
                    }
                } catch (e) {}
                return origUpdate.apply(this, arguments);
            };
        }

        // Allow native button to trigger PiP on any playing <video> (including ClearKey iframes)
        window.addEventListener('message', function(ev) {
            if (ev && ev.data === '__sportsurge_pip') {
                attachPiPButtons();
                const vids = Array.from(document.querySelectorAll('video'));
                const playing = vids.find(v => !v.paused && v.readyState > 0) || vids.find(v => v.readyState > 0) || vids[0];
                if (playing) {
                    enterPiP(playing);
                }
                document.querySelectorAll('iframe').forEach(f => {
                    try { f.contentWindow && f.contentWindow.postMessage('__sportsurge_pip', '*'); } catch (e) {}
                });
            }
        });

        // Route window.open through native popup prompt instead of silent bypass
        const origWindowOpen = window.open;
        const dummyWin = {
            closed: false,
            focus: function() {},
            blur: function() {},
            close: function() { this.closed = true; },
            postMessage: function() {},
            document: { open: function() {}, write: function() {}, writeln: function() {}, close: function() {} },
            location: { href: '', assign: function() {}, replace: function() {} }
        };
        window.open = function(url, target, features) {
            try {
                const raw = (url || '').toString().trim();
                if (!raw || raw === 'about:blank' || raw.startsWith('javascript:')) {
                    return dummyWin;
                }
                const abs = new URL(raw, window.location.href).href;
                if (abs.startsWith('about:') || abs.startsWith('javascript:')) {
                    return dummyWin;
                }
                if (window.webkit?.messageHandlers?.popupInterceptor) {
                    window.webkit.messageHandlers.popupInterceptor.postMessage({ url: abs });
                    return dummyWin;
                }
            } catch (e) {}
            return origWindowOpen ? origWindowOpen.apply(this, arguments) : dummyWin;
        };
    })();
    """

    static func isStreamURL(_ url: URL) -> Bool {
        let s = url.absoluteString.lowercased()
        let isStream = s.contains(".m3u8") || s.contains("/hls/") || s.contains("manifest.mpd") || s.contains("/chunklist")
        let isSegment = s.range(of: #"\.ts(\?|$)"#, options: .regularExpression) != nil
        return isStream && !isSegment
    }
}
