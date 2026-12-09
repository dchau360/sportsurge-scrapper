import Foundation
import WebKit

#if os(macOS)
import AppKit
import SwiftUI

@MainActor
final class FloatingWebPlayerManager {
    static let shared = FloatingWebPlayerManager()
    private var window: NSWindow?

    func open(
        iframeOrPageURL: URL,
        matchPageURL: URL?,
        title: String,
        popupManager: PopupManager,
        chromecast: ChromecastController,
        windowCast: MacWindowCastService
    ) {
        window?.close()

        let config = WKWebViewConfiguration()
        config.mediaTypesRequiringUserActionForPlayback = []
        let pipSel = Selector(("_setAllowsPictureInPictureMediaPlayback:"))
        if config.preferences.responds(to: pipSel) {
            config.preferences.perform(pipSel, with: true)
        }
        if popupManager.contentBlockerEnabled, let ruleList = popupManager.compiledRuleList {
            config.userContentController.add(ruleList)
        }
        let script = WKUserScript(
            source: StreamSniffer.userScriptSource,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        config.userContentController.addUserScript(script)

        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 520, height: 300), configuration: config)
        webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_5) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15"

        if let matchPageURL, iframeOrPageURL != matchPageURL {
            let escaped = iframeOrPageURL.absoluteString
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "\"", with: "&quot;")
            let html = """
            <!doctype html>
            <html>
            <body style="margin:0;padding:0;background:#000;overflow:hidden;">
              <iframe src="\(escaped)" style="border:0;width:100vw;height:100vh;" allowfullscreen allow="autoplay; encrypted-media"></iframe>
            </body>
            </html>
            """
            webView.loadHTMLString(html, baseURL: matchPageURL)
        } else {
            var req = URLRequest(url: iframeOrPageURL)
            if let matchPageURL {
                req.setValue(matchPageURL.absoluteString, forHTTPHeaderField: "Referer")
            }
            webView.load(req)
        }

        let win = NSWindow(
            contentRect: NSRect(x: 80, y: 80, width: 560, height: 348),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = title.isEmpty ? "Pop-out Player" : title
        win.level = .floating
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        win.isReleasedWhenClosed = false

        let rootView = FloatingPlayerContainerView(
            webView: webView,
            windowNumber: win.windowNumber,
            chromecast: chromecast,
            windowCast: windowCast
        )
        win.contentView = NSHostingView(rootView: rootView)
        win.makeKeyAndOrderFront(nil)
        self.window = win
    }
}

private struct FloatingPlayerContainerView: View {
    let webView: WKWebView
    let windowNumber: Int
    @ObservedObject var chromecast: ChromecastController
    @ObservedObject var windowCast: MacWindowCastService

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if windowCast.isStreaming {
                    Button(role: .destructive) {
                        windowCast.stopWindowCast()
                        chromecast.stop()
                    } label: {
                        Label("Stop Cast", systemImage: "stop.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.small)
                } else {
                    Menu {
                        if chromecast.discoveredDevices.isEmpty {
                            Text("Searching for Chromecasts...")
                        } else {
                            ForEach(chromecast.discoveredDevices) { device in
                                Button("Cast Window to \(device.friendlyName)") {
                                    windowCast.startWindowCast(preferredWindowNumber: windowNumber) { castStream in
                                        chromecast.connect(to: device, autoCast: castStream)
                                    }
                                }
                            }
                        }
                        Divider()
                        Button("Rescan Chromecasts") {
                            chromecast.refreshDiscovery()
                        }
                    } label: {
                        Label("Cast Window", systemImage: "tv.and.mediabox")
                    }
                    .controlSize(.small)
                }

                if let status = windowCast.statusMessage ?? chromecast.statusMessage {
                    Text(status)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            WebViewHost(webView: webView)
        }
    }
}

private struct WebViewHost: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
#endif
