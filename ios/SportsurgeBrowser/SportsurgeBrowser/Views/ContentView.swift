import SwiftUI

struct ContentView: View {
    @StateObject private var popupManager = PopupManager()
    @StateObject private var streamHistory = StreamHistoryManager()
    @StateObject private var shareService = StreamShareService()
    @StateObject private var bookmarkManager = BookmarkManager()
    @StateObject private var chromecast = ChromecastController()
    @StateObject private var dlna = DLNAController()
    #if os(macOS)
    @StateObject private var windowCast = MacWindowCastService()
    #endif

    @State private var tabs: [BrowserTab] = [BrowserTab(initialURL: "https://v2.sportsurge.net/")]
    @State private var activeTabIndex: Int = 0
    @State private var addressInput: String = "https://v2.sportsurge.net/"
    @FocusState private var isAddressFocused: Bool

    @State private var showCastSheet = false
    @State private var showPopupSettings = false
    @State private var showTabsSheet = false
    @State private var showBookmarksSheet = false
    @State private var showTVMouse = false
    @State private var showSendToTV = false

    private var activeTab: BrowserTab {
        let safeIndex = min(max(0, activeTabIndex), tabs.count - 1)
        return tabs[safeIndex]
    }

    var body: some View {
        VStack(spacing: 0) {
            addressBar
            favoritesBar
            progressBar
            webContentArea
            bottomToolbar
        }
        .onAppear {
            popupManager.setAllowHandler { request in
                openNewTab(url: request.targetURL)
            }
            attachAutoShare(to: activeTab)
            addressInput = activeTab.urlString
        }
        .onChange(of: activeTab.urlString) { _, newValue in
            if !isAddressFocused {
                addressInput = newValue
            }
        }
        .onChange(of: activeTabIndex) { _, _ in
            addressInput = activeTab.urlString
        }
        #if os(iOS)
        .alert(
            "Pop-up Attempt",
            isPresented: Binding(
                get: { popupManager.pendingRequest != nil },
                set: { if !$0 { popupManager.resolvePending(action: .denyOnce) } }
            ),
            presenting: popupManager.pendingRequest
        ) { request in
            let popupHost = request.targetURL.host ?? "Popup Domain"
            Button("Allow") {
                popupManager.resolvePending(action: .allowOnce)
            }
            Button("Allow \(popupHost) Always") {
                popupManager.resolvePending(action: .allowAlways)
            }
            Button("Deny", role: .cancel) {
                popupManager.resolvePending(action: .denyOnce)
            }
            Button("Block \(popupHost)", role: .destructive) {
                popupManager.resolvePending(action: .blockPopupDomain)
            }
        } message: { request in
            Text("\(request.sourceHost) wants to open:\n\(request.targetURL.absoluteString)")
        }
        #else
        .overlay {
            if let request = popupManager.pendingRequest {
                macPopupPromptOverlay(request: request)
            }
        }
        #endif
        .sheet(isPresented: $showCastSheet) {
            #if os(macOS)
            CastSheetView(
                streams: activeTab.detectedStreams,
                streamHistory: streamHistory,
                shareService: shareService,
                chromecast: chromecast,
                dlna: dlna,
                windowCast: windowCast,
                onCollectMetadata: { stream in
                    await activeTab.collectShareMetadata(for: stream)
                },
                onRemoveDetectedStream: { stream in
                    activeTab.removeDetectedStream(stream)
                },
                onTriggerWebPiP: {
                    Task {
                        let liveIframe = await activeTab.findLivePlayerIframeURL()
                        let fallbackStr = activeTab.detectedStreams.first?.iframeURL
                            ?? activeTab.detectedStreams.first?.pageURL
                            ?? activeTab.urlString
                        if let url = liveIframe ?? URL(string: fallbackStr) {
                            FloatingWebPlayerManager.shared.open(
                                iframeOrPageURL: url,
                                matchPageURL: URL(string: activeTab.urlString),
                                title: activeTab.title,
                                popupManager: popupManager,
                                chromecast: chromecast,
                                windowCast: windowCast
                            )
                        }
                    }
                },
                matchPageURL: activeTab.urlString
            )
            #else
            CastSheetView(
                streams: activeTab.detectedStreams,
                streamHistory: streamHistory,
                shareService: shareService,
                chromecast: chromecast,
                dlna: dlna,
                onCollectMetadata: { stream in
                    await activeTab.collectShareMetadata(for: stream)
                },
                onRemoveDetectedStream: { stream in
                    activeTab.removeDetectedStream(stream)
                },
                onTriggerWebPiP: {
                    activeTab.triggerWebVideoPiP()
                },
                matchPageURL: activeTab.urlString
            )
            #endif
        }
        .sheet(isPresented: $showPopupSettings) {
            PopupSettingsView(popupManager: popupManager)
        }
        .sheet(isPresented: $showTabsSheet) {
            tabsSheet
        }
        #if os(iOS)
        .fullScreenCover(isPresented: $showTVMouse) {
            TVMouseView()
        }
        .sheet(isPresented: $showSendToTV) {
            SendToTVView(initialURL: activeTab.urlString)
        }
        #endif
        .sheet(isPresented: $showBookmarksSheet) {
            BookmarksView(bookmarkManager: bookmarkManager) { url in
                activeTab.load(input: url)
            }
        }
    }

    private var platformBackground: Color {
        #if os(iOS)
        Color(.systemBackground)
        #else
        Color(nsColor: .windowBackgroundColor)
        #endif
    }

    private var platformSecondaryBackground: Color {
        #if os(iOS)
        Color(.secondarySystemBackground)
        #else
        Color(nsColor: .controlBackgroundColor)
        #endif
    }

    // MARK: - Subviews

    private var addressBar: some View {
        HStack(spacing: 8) {
            Button {
                activeTab.load(input: "https://v2.sportsurge.net/")
            } label: {
                Image(systemName: "sportscourt.fill")
                    .foregroundStyle(.orange)
            }
            .accessibilityLabel("Sportsurge Home")

            HStack(spacing: 6) {
                Image(systemName: activeTab.urlString.hasPrefix("https://") ? "lock.fill" : "globe")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                TextField("Search or enter URL", text: $addressInput)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    #endif
                    .submitLabel(.go)
                    .focused($isAddressFocused)
                    .onChange(of: isAddressFocused) { _, focused in
                        guard focused else { return }
                        DispatchQueue.main.async {
                            #if os(iOS)
                            UIApplication.shared.sendAction(#selector(UIResponder.selectAll(_:)), to: nil, from: nil, for: nil)
                            #else
                            NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
                            #endif
                        }
                    }
                    .onSubmit {
                        activeTab.load(input: addressInput)
                        isAddressFocused = false
                    }

                if !addressInput.isEmpty && isAddressFocused {
                    Button {
                        addressInput = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(platformSecondaryBackground)
            .clipShape(RoundedRectangle(cornerRadius: 10))

            Button {
                bookmarkManager.toggleBookmark(
                    title: activeTab.title,
                    url: activeTab.urlString,
                    makeFavorite: true
                )
            } label: {
                let saved = bookmarkManager.isBookmarked(url: activeTab.urlString)
                Image(systemName: saved ? "star.fill" : "star")
                    .foregroundStyle(saved ? .yellow : .primary)
            }
            .accessibilityLabel("Bookmark Page")

            Button {
                if activeTab.isLoading {
                    activeTab.stopLoading()
                } else {
                    activeTab.reload()
                }
            } label: {
                Image(systemName: activeTab.isLoading ? "xmark" : "arrow.clockwise")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(platformBackground)
    }

    @ViewBuilder
    private var favoritesBar: some View {
        if !bookmarkManager.favorites.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(bookmarkManager.favorites) { item in
                        Button {
                            activeTab.load(input: item.urlString)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "star.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.yellow)
                                Text(item.title)
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(platformSecondaryBackground)
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
            .background(platformBackground)
        }
    }

    @ViewBuilder
    private var progressBar: some View {
        if activeTab.isLoading {
            ProgressView(value: activeTab.estimatedProgress)
                .progressViewStyle(.linear)
                .tint(.blue)
        } else {
            Divider()
        }
    }

    private var webContentArea: some View {
        ZStack {
            ForEach(Array(tabs.enumerated()), id: \.element.id) { index, tab in
                let isActive = (index == activeTabIndex)
                BrowserWebView(
                    tab: tab,
                    popupManager: popupManager,
                    isActive: isActive,
                    onOpenNewTab: { url in openNewTab(url: url) }
                )
                .zIndex(isActive ? 1 : 0)
                .allowsHitTesting(isActive)
            }
        }
    }

    private var bottomToolbar: some View {
        HStack {
            Button { activeTab.goBack() } label: {
                Image(systemName: "chevron.backward")
            }
            .disabled(!activeTab.canGoBack)

            Spacer()

            Button { activeTab.goForward() } label: {
                Image(systemName: "chevron.forward")
            }
            .disabled(!activeTab.canGoForward)

            Spacer()

            Button {
                showCastSheet = true
            } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "airplayvideo")
                    if !activeTab.detectedStreams.isEmpty {
                        Text("\(activeTab.detectedStreams.count)")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4)
                            .background(Color.green)
                            .clipShape(Capsule())
                            .offset(x: 8, y: -6)
                    }
                }
            }

            Spacer()

            Button {
                showPopupSettings = true
            } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "hand.raised.shield.fill")
                    if popupManager.blockedCount > 0 {
                        Text("\(popupManager.blockedCount)")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4)
                            .background(Color.red)
                            .clipShape(Capsule())
                            .offset(x: 8, y: -6)
                    }
                }
            }

            Spacer()

            Button {
                showBookmarksSheet = true
            } label: {
                Image(systemName: "book")
            }

            Spacer()

            #if os(iOS)
            Button {
                showTVMouse = true
            } label: {
                Image(systemName: "computermouse")
            }

            Spacer()

            Button {
                showSendToTV = true
            } label: {
                Image(systemName: "tv.and.mediabox")
            }
            .accessibilityLabel("Send to TV")

            Spacer()
            #endif

            Button {
                showTabsSheet = true
            } label: {
                Text("\(tabs.count)")
                    .font(.caption.bold())
                    .frame(width: 22, height: 22)
                    .overlay(
                        RoundedRectangle(cornerRadius: 5)
                            .stroke(lineWidth: 1.5)
                    )
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 10)
        .background(platformBackground)
        .overlay(alignment: .top) { Divider() }
    }

    private var tabsSheet: some View {
        NavigationStack {
            List {
                ForEach(Array(tabs.enumerated()), id: \.element.id) { index, tab in
                    Button {
                        activeTabIndex = index
                        showTabsSheet = false
                    } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(tab.title)
                                    .font(.headline)
                                    .lineLimit(1)
                                Text(tab.urlString)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if index == activeTabIndex {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(.blue)
                            }
                        }
                    }
                    .foregroundStyle(.primary)
                }
                .onDelete { offsets in
                    tabs.remove(atOffsets: offsets)
                    if tabs.isEmpty {
                        tabs.append(BrowserTab())
                    }
                    activeTabIndex = min(activeTabIndex, tabs.count - 1)
                }
            }
            .navigationTitle("Tabs (\(tabs.count))")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { showTabsSheet = false }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        openNewTab(url: URL(string: "https://v2.sportsurge.net/")!)
                        showTabsSheet = false
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 360)
        #endif
    }

    private func macPopupPromptOverlay(request: PopupRequest) -> some View {
        let popupHost = request.targetURL.host ?? "Popup Domain"
        return ZStack {
            Color.black.opacity(0.45)
                .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Image(systemName: "hand.raised.shield.fill")
                        .foregroundStyle(.orange)
                    Text("Pop-up Attempt")
                        .font(.headline)
                }

                Text("\(request.sourceHost) wants to open:")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                Text(request.targetURL.absoluteString)
                    .font(.caption.monospaced())
                    .lineLimit(3)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(platformSecondaryBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 6))

                HStack(spacing: 10) {
                    Button("Allow") {
                        popupManager.resolvePending(action: .allowOnce)
                    }
                    .buttonStyle(.borderedProminent)

                    Button("Allow Always") {
                        popupManager.resolvePending(action: .allowAlways)
                    }
                    .buttonStyle(.bordered)

                    Button("Deny") {
                        popupManager.resolvePending(action: .denyOnce)
                    }
                    .buttonStyle(.bordered)

                    Spacer()

                    Button("Block \(popupHost)", role: .destructive) {
                        popupManager.resolvePending(action: .blockPopupDomain)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                }
            }
            .padding(20)
            .frame(maxWidth: 520)
            .background(platformBackground)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .shadow(radius: 20)
            .padding()
        }
    }

    private func openNewTab(url: URL) {
        let newTab = BrowserTab(initialURL: url.absoluteString)
        attachAutoShare(to: newTab)
        tabs.append(newTab)
        activeTabIndex = tabs.count - 1
    }

    private func attachAutoShare(to tab: BrowserTab) {
        tab.onStreamDetected = { stream in
            streamHistory.recordUsed(stream)
            Task {
                let meta = await tab.collectShareMetadata(for: stream)
                await shareService.autoShareIfEnabled(
                    stream: stream,
                    userAgent: meta.userAgent,
                    cookies: meta.cookies
                )
            }
        }
    }
}
