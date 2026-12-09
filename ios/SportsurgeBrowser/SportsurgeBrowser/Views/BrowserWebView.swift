import SwiftUI
import WebKit

#if os(iOS)
typealias PlatformViewRepresentable = UIViewRepresentable
#else
typealias PlatformViewRepresentable = NSViewRepresentable
#endif

struct BrowserWebView: PlatformViewRepresentable {
    @ObservedObject var tab: BrowserTab
    @ObservedObject var popupManager: PopupManager
    var isActive: Bool = true
    var onOpenNewTab: (URL) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(tab: tab, popupManager: popupManager, onOpenNewTab: onOpenNewTab)
    }

    private func buildWebView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        #if os(iOS)
        config.allowsInlineMediaPlayback = true
        config.allowsAirPlayForMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = true
        #else
        let pipSel = Selector(("_setAllowsPictureInPictureMediaPlayback:"))
        if config.preferences.responds(to: pipSel) {
            config.preferences.perform(pipSel, with: true)
        }
        #endif
        config.mediaTypesRequiringUserActionForPlayback = []
        config.preferences.javaScriptCanOpenWindowsAutomatically = true

        let ucc = config.userContentController
        let script = WKUserScript(
            source: StreamSniffer.userScriptSource,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        ucc.addUserScript(script)
        ucc.add(context.coordinator, name: StreamSniffer.messageHandlerName)
        ucc.add(context.coordinator, name: StreamSniffer.popupMessageHandlerName)

        if popupManager.contentBlockerEnabled, let ruleList = popupManager.compiledRuleList {
            ucc.add(ruleList)
        }

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.uiDelegate = context.coordinator
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        #if os(iOS)
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"
        #else
        webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_5) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15"
        #endif

        tab.webView = webView
        context.coordinator.observe(webView: webView)

        if let url = URL(string: tab.urlString) {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    private func syncContentBlocker(on webView: WKWebView) {
        let ucc = webView.configuration.userContentController
        if popupManager.contentBlockerEnabled, let ruleList = popupManager.compiledRuleList {
            ucc.add(ruleList)
        } else {
            ucc.removeAllContentRuleLists()
        }
    }

    #if os(iOS)
    func makeUIView(context: Context) -> WKWebView {
        let wv = buildWebView(context: context)
        wv.isHidden = !isActive
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        uiView.isHidden = !isActive
        syncContentBlocker(on: uiView)
    }
    #else
    func makeNSView(context: Context) -> WKWebView {
        let wv = buildWebView(context: context)
        wv.isHidden = !isActive
        return wv
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {
        nsView.isHidden = !isActive
        syncContentBlocker(on: nsView)
    }
    #endif

    final class Coordinator: NSObject, WKUIDelegate, WKNavigationDelegate, WKScriptMessageHandler {
        private let tab: BrowserTab
        private let popupManager: PopupManager
        private let onOpenNewTab: (URL) -> Void
        private var observations: [NSKeyValueObservation] = []

        init(tab: BrowserTab, popupManager: PopupManager, onOpenNewTab: @escaping (URL) -> Void) {
            self.tab = tab
            self.popupManager = popupManager
            self.onOpenNewTab = onOpenNewTab
        }

        func observe(webView: WKWebView) {
            observations = [
                webView.observe(\.estimatedProgress, options: .new) { [weak self] wv, _ in
                    Task { @MainActor in self?.tab.estimatedProgress = wv.estimatedProgress }
                },
                webView.observe(\.isLoading, options: .new) { [weak self] wv, _ in
                    Task { @MainActor in self?.tab.isLoading = wv.isLoading }
                },
                webView.observe(\.canGoBack, options: .new) { [weak self] wv, _ in
                    Task { @MainActor in self?.tab.canGoBack = wv.canGoBack }
                },
                webView.observe(\.canGoForward, options: .new) { [weak self] wv, _ in
                    Task { @MainActor in self?.tab.canGoForward = wv.canGoForward }
                },
                webView.observe(\.title, options: .new) { [weak self] wv, _ in
                    Task { @MainActor in
                        if let t = wv.title, !t.isEmpty { self?.tab.title = t }
                    }
                },
                webView.observe(\.url, options: .new) { [weak self] wv, _ in
                    Task { @MainActor in
                        if let u = wv.url?.absoluteString, self?.tab.urlString != u {
                            self?.tab.urlString = u
                            self?.tab.detectedStreams.removeAll()
                        }
                    }
                }
            ]
        }

        // MARK: - WKUIDelegate (Pop-up Interception: target="_blank" / window.open)

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            guard let targetURL = navigationAction.request.url else { return nil }
            let sourceHost = webView.url?.host ?? targetURL.host ?? "unknown"

            Task { @MainActor in
                let allowedImmediately = popupManager.handlePopupAttempt(
                    targetURL: targetURL,
                    sourceHost: sourceHost,
                    tabID: tab.id
                )
                if allowedImmediately {
                    onOpenNewTab(targetURL)
                }
            }
            // Return nil so WKWebView never opens an unapproved popup window directly;
            // if the user taps Allow, onOpenNewTab opens it cleanly.
            return nil
        }

        // MARK: - WKNavigationDelegate

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            if let url = navigationAction.request.url {
                if StreamSniffer.isStreamURL(url) {
                    Task { @MainActor in
                        tab.addDetectedStream(url: url, title: webView.title)
                    }
                }

                // Cancel known ad/click-redirect URLs immediately
                let absLower = url.absoluteString.lowercased()
                let isAdRedirect = absLower.contains("click.php")
                    || absLower.contains("visit.php")
                    || absLower.contains("ad/visit")
                    || absLower.contains("zone_id=")
                    || absLower.contains("zoneid=")
                    || absLower.contains("cost_cpc=")
                    || absLower.contains("campaign_id=")
                if isAdRedirect {
                    Task { @MainActor in popupManager.blockedCount += 1 }
                    decisionHandler(.cancel)
                    return
                }

                // If a link/redirect tries to navigate to a domain explicitly blocked by user
                if navigationAction.navigationType == .linkActivated || navigationAction.navigationType == .other,
                   let host = url.host,
                   popupManager.policy(for: host) == .block,
                   host != webView.url?.host {
                    Task { @MainActor in popupManager.blockedCount += 1 }
                    decisionHandler(.cancel)
                    return
                }

                // Intercept unexpected cross-domain JS redirects on the main frame (prevents ad hijacks to white pages)
                if navigationAction.targetFrame?.isMainFrame == true,
                   navigationAction.navigationType == .other,
                   let currentHost = webView.url?.host,
                   let targetHost = url.host,
                   !currentHost.isEmpty,
                   targetHost != currentHost,
                   !targetHost.contains("cloudflare") {
                    Task { @MainActor in
                        let allowed = popupManager.handlePopupAttempt(
                            targetURL: url,
                            sourceHost: currentHost,
                            tabID: tab.id
                        )
                        if allowed {
                            onOpenNewTab(url)
                        }
                    }
                    decisionHandler(.cancel)
                    return
                }
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            let nsErr = error as NSError
            if nsErr.code == NSURLErrorCancelled { return }
            let html = """
            <html><body style="font-family:-apple-system,sans-serif;background:#111;color:#eee;padding:32px;">
            <h3>Page failed to load</h3>
            <p style="color:#aaa;">\(error.localizedDescription) (Code \(nsErr.code))</p>
            </body></html>
            """
            webView.loadHTMLString(html, baseURL: nil)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            let nsErr = error as NSError
            if nsErr.code == NSURLErrorCancelled { return }
            let html = """
            <html><body style="font-family:-apple-system,sans-serif;background:#111;color:#eee;padding:32px;">
            <h3>Navigation error</h3>
            <p style="color:#aaa;">\(error.localizedDescription) (Code \(nsErr.code))</p>
            </body></html>
            """
            webView.loadHTMLString(html, baseURL: nil)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            webView.reload()
        }

        // MARK: - WKScriptMessageHandler

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any] else { return }

            if message.name == StreamSniffer.streamSnifferNameOrDefault {
                if (body["type"] as? String) == "clearkey",
                   let keys = body["clearKeys"] as? [String: String] {
                    Task { @MainActor in
                        tab.updateClearKeys(keys)
                    }
                    return
                }
                guard let urlStr = body["url"] as? String,
                      let url = URL(string: urlStr) else { return }
                let title = body["title"] as? String
                let pageURL = body["pageURL"] as? String
                let iframeURL = body["iframeURL"] as? String
                let origin = body["origin"] as? String
                Task { @MainActor in
                    tab.addDetectedStream(
                        url: url,
                        title: title,
                        pageURL: pageURL,
                        iframeURL: iframeURL,
                        origin: origin
                    )
                }
            } else if message.name == StreamSniffer.popupMessageHandlerName {
                guard let urlStr = body["url"] as? String,
                      let url = URL(string: urlStr) else { return }
                let sourceHost = tab.webView?.url?.host ?? url.host ?? "unknown"
                Task { @MainActor in
                    let allowedImmediately = popupManager.handlePopupAttempt(
                        targetURL: url,
                        sourceHost: sourceHost,
                        tabID: tab.id
                    )
                    if allowedImmediately {
                        onOpenNewTab(url)
                    }
                }
            }
        }
    }
}

private extension StreamSniffer {
    static var streamSnifferNameOrDefault: String { messageHandlerName }
}
