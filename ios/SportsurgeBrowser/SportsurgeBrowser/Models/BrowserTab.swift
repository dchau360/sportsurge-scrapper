import Foundation
import WebKit

@MainActor
final class BrowserTab: ObservableObject, Identifiable {
    let id = UUID()
    @Published var urlString: String
    @Published var title: String = "New Tab"
    @Published var isLoading: Bool = false
    @Published var estimatedProgress: Double = 0
    @Published var canGoBack: Bool = false
    @Published var canGoForward: Bool = false
    @Published var detectedStreams: [DetectedStream] = []

    var onStreamDetected: ((DetectedStream) -> Void)?
    weak var webView: WKWebView?
    private var latestClearKeys: [String: String] = [:]

    init(initialURL: String = "https://v2.sportsurge.net/") {
        self.urlString = initialURL
    }

    func load(input: String) {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let targetURL: URL?
        if let direct = URL(string: trimmed), direct.scheme != nil {
            targetURL = direct
        } else if trimmed.contains(".") && !trimmed.contains(" ") {
            targetURL = URL(string: "https://\(trimmed)")
        } else {
            let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? trimmed
            targetURL = URL(string: "https://duckduckgo.com/?q=\(encoded)")
        }

        if let url = targetURL {
            urlString = url.absoluteString
            webView?.load(URLRequest(url: url))
        }
    }

    func goBack() { webView?.goBack() }
    func goForward() { webView?.goForward() }
    func reload() { webView?.reload() }
    func stopLoading() { webView?.stopLoading() }

    func triggerWebVideoPiP() {
        webView?.evaluateJavaScript("window.postMessage('__sportsurge_pip', '*');", completionHandler: nil)
    }

    func findLivePlayerIframeURL() async -> URL? {
        guard let webView else { return nil }
        let js = """
        (function() {
            const frames = Array.from(document.querySelectorAll('iframe'))
                .filter(f => f.src && /^https?:/i.test(f.src))
                .map(f => {
                    const r = f.getBoundingClientRect();
                    return { src: f.src, area: Math.max(0, r.width) * Math.max(0, r.height) };
                })
                .sort((a, b) => b.area - a.area);
            return frames.length > 0 ? frames[0].src : '';
        })()
        """
        if let src = try? await webView.evaluateJavaScript(js) as? String,
           !src.isEmpty,
           let url = URL(string: src) {
            return url
        }
        return nil
    }

    func addDetectedStream(
        url: URL,
        title: String?,
        pageURL: String? = nil,
        iframeURL: String? = nil,
        origin: String? = nil
    ) {
        let host = webView?.url?.host ?? ""
        let mainTitle = self.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let jsTitle = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let initialTitle = (!mainTitle.isEmpty && mainTitle != "New Tab")
            ? mainTitle
            : (!jsTitle.isEmpty ? jsTitle : (host.isEmpty ? "Stream" : host))
        let resolvedPageURL = (pageURL?.isEmpty == false ? pageURL : webView?.url?.absoluteString)
        let resolvedOrigin = (origin?.isEmpty == false ? origin : (webView?.url.flatMap { u in
            guard let scheme = u.scheme, let h = u.host else { return nil }
            return "\(scheme)://\(h)"
        }))
        let stream = DetectedStream(
            url: url,
            pageTitle: initialTitle,
            sourceHost: host,
            iframeURL: iframeURL?.isEmpty == false ? iframeURL : nil,
            pageURL: resolvedPageURL,
            referer: resolvedPageURL,
            origin: resolvedOrigin,
            clearKeys: latestClearKeys.isEmpty ? nil : latestClearKeys
        )
        if !detectedStreams.contains(where: { $0.url == url }) {
            detectedStreams.insert(stream, at: 0)
            Task { @MainActor [weak self] in
                guard let self else { return }
                let bestTitle = await self.resolveBestPageTitle(fallback: initialTitle)
                if let idx = self.detectedStreams.firstIndex(where: { $0.url == url }) {
                    let existing = self.detectedStreams[idx]
                    let updated = DetectedStream(
                        id: existing.id,
                        url: existing.url,
                        pageTitle: bestTitle,
                        sourceHost: existing.sourceHost,
                        iframeURL: existing.iframeURL,
                        pageURL: existing.pageURL,
                        referer: existing.referer,
                        origin: existing.origin,
                        clearKeys: existing.clearKeys ?? (self.latestClearKeys.isEmpty ? nil : self.latestClearKeys),
                        detectedAt: existing.detectedAt
                    )
                    self.detectedStreams[idx] = updated
                    self.onStreamDetected?(updated)
                } else {
                    self.onStreamDetected?(stream)
                }
            }
        }
    }

    func updateClearKeys(_ keys: [String: String]) {
        guard !keys.isEmpty else { return }
        for (k, v) in keys {
            latestClearKeys[k] = v
        }
        for idx in detectedStreams.indices {
            var updated = detectedStreams[idx]
            var merged = updated.clearKeys ?? [:]
            for (k, v) in keys { merged[k] = v }
            updated.clearKeys = merged
            detectedStreams[idx] = updated
            onStreamDetected?(updated)
        }
    }

    private func resolveBestPageTitle(fallback: String) async -> String {
        guard let webView else { return fallback }
        let js = """
        (function() {
            const dt = (document.title || '').trim();
            const og = (document.querySelector('meta[property="og:title"]')?.content || '').trim();
            const headings = Array.from(document.querySelectorAll('h1, h2, .match-title, .game-title, .event-title'))
                .map(el => (el.innerText || '').trim())
                .filter(t => t.length >= 4 && t.length <= 140);
            const vsHeading = headings.find(t => /\\bvs\\.?\\b/i.test(t));
            if (vsHeading) return vsHeading;
            if (/\\bvs\\.?\\b/i.test(dt)) return dt;
            if (/\\bvs\\.?\\b/i.test(og)) return og;
            if (dt && dt !== 'New Tab') return dt;
            if (headings.length > 0) return headings[0];
            if (og) return og;
            return '';
        })()
        """
        if let result = try? await webView.evaluateJavaScript(js) as? String {
            let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return fallback
    }

    func collectShareMetadata(for stream: DetectedStream) async -> (userAgent: String, cookies: String) {
        let ua = webView?.customUserAgent ?? ""
        guard let cookieStore = webView?.configuration.websiteDataStore.httpCookieStore else {
            return (ua, "")
        }
        let allCookies = await cookieStore.allCookies()
        let hosts = [stream.url.host, stream.sourceHost, URL(string: stream.iframeURL ?? "")?.host]
            .compactMap { $0?.lowercased() }
        let matching = allCookies.filter { cookie in
            let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            return hosts.contains { $0 == domain || $0.hasSuffix("." + domain) }
        }
        let cookieHeader = matching.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
        return (ua, cookieHeader)
    }

    func removeDetectedStream(_ stream: DetectedStream) {
        detectedStreams.removeAll { $0.id == stream.id || $0.url == stream.url }
    }
}
