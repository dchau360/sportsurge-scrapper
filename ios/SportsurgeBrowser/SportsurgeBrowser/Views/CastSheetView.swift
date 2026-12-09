import SwiftUI
#if os(iOS)
import GoogleCast
#endif

struct CastSheetView: View {
    let streams: [DetectedStream]
    @ObservedObject var streamHistory: StreamHistoryManager
    @ObservedObject var shareService: StreamShareService
    @ObservedObject var chromecast: ChromecastController
    @ObservedObject var dlna: DLNAController
    #if os(macOS)
    @ObservedObject var windowCast: MacWindowCastService
    #endif
    var onCollectMetadata: (DetectedStream) async -> (userAgent: String, cookies: String)
    var onRemoveDetectedStream: (DetectedStream) -> Void
    var onTriggerWebPiP: () -> Void
    var matchPageURL: String = ""

    @Environment(\.dismiss) private var dismiss
    @State private var selectedStream: DetectedStream?
    @State private var manualURLString: String = ""
    @State private var airPlayStream: DetectedStream?

    private var activeStream: DetectedStream? {
        if let selectedStream { return selectedStream }
        return streams.first ?? streamHistory.recentStreams.first
    }

    var body: some View {
        NavigationStack {
            List {
                playOnDeviceSection
                streamSelectionSection
                recentStreamsSection
                shareToMachineSection
                airPlaySection
                chromecastSection
                dlnaSection
                miracastInfoSection
            }
            .navigationTitle("Cast Stream")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                if selectedStream == nil {
                    selectedStream = streams.first ?? streamHistory.recentStreams.first
                }
                dlna.startDiscovery()
                chromecast.refreshDiscovery()
            }
        }
        #if os(iOS)
        .fullScreenCover(item: $airPlayStream) { stream in
            AirPlayPlayerSheet(stream: stream, chromecast: chromecast, dlna: dlna)
        }
        #else
        .sheet(item: $airPlayStream) { stream in
            AirPlayPlayerSheet(stream: stream, chromecast: chromecast, dlna: dlna)
        }
        .frame(minWidth: 520, minHeight: 540)
        #endif
    }

    @ViewBuilder
    private var streamSelectionSection: some View {
        Section("Detected Streams (\(streams.count))") {
            if streams.isEmpty {
                Text("No .m3u8 / HLS streams detected on this page yet. Start playing the video on the page or paste a stream URL below.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(streams) { stream in
                    streamRow(stream, onDelete: {
                        onRemoveDetectedStream(stream)
                        if selectedStream?.id == stream.id {
                            selectedStream = nil
                        }
                    })
                }
                .onDelete { offsets in
                    for index in offsets {
                        let stream = streams[index]
                        onRemoveDetectedStream(stream)
                        if selectedStream?.id == stream.id {
                            selectedStream = nil
                        }
                    }
                }
            }

            HStack {
                TextField("Paste .m3u8 or .mp4 URL", text: $manualURLString)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    #endif
                Button("Use") {
                    if let url = URL(string: manualURLString.trimmingCharacters(in: .whitespacesAndNewlines)),
                       url.scheme != nil {
                        let custom = DetectedStream(url: url, pageTitle: "Custom Stream", sourceHost: url.host ?? "")
                        selectedStream = custom
                        streamHistory.recordUsed(custom)
                        manualURLString = ""
                    }
                }
                .disabled(manualURLString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    @ViewBuilder
    private var recentStreamsSection: some View {
        if !streamHistory.recentStreams.isEmpty {
            Section {
                ForEach(streamHistory.recentStreams) { stream in
                    streamRow(stream, onDelete: {
                        streamHistory.remove(stream)
                        if selectedStream?.id == stream.id {
                            selectedStream = nil
                        }
                    })
                }
                .onDelete { offsets in
                    streamHistory.remove(at: offsets)
                }
            } header: {
                HStack {
                    Text("Recently Used Streams")
                    Spacer()
                    Button("Clear", role: .destructive) {
                        streamHistory.clearAll()
                    }
                    .font(.caption)
                }
            }
        }
    }

    private func streamRow(_ stream: DetectedStream, onDelete: @escaping () -> Void) -> some View {
        HStack {
            Button {
                selectedStream = stream
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(stream.displayName)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                            Spacer()
                            Text(stream.detectedAt.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Text(stream.url.absoluteString)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    if activeStream?.url == stream.url {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.blue)
                    }
                }
            }
            .foregroundStyle(.primary)

            Button(role: .destructive) {
                onDelete()
            } label: {
                Image(systemName: "trash")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            .buttonStyle(.borderless)
            .padding(.leading, 6)
        }
    }

    private var playOnDeviceSection: some View {
        Section("Play on This Device") {
            Button {
                #if os(iOS)
                dismiss()
                #endif
                onTriggerWebPiP()
            } label: {
                Label("Pop Out Webpage Video (PiP / ClearKey)", systemImage: "rectangle.inset.filled.and.person.filled")
            }

            Button {
                if let stream = activeStream {
                    streamHistory.recordUsed(stream)
                    airPlayStream = stream
                }
            } label: {
                Label("Play Stream URL (Supports PiP)", systemImage: "pip.enter")
            }
            .disabled(activeStream == nil)

            Text("Use 'Pop Out Webpage Video' for ClearKey/DRM sites like StreamEast, or 'Play Stream URL' for direct HLS streams.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private var shareToMachineSection: some View {
        Section("Share to Another Machine (Player / MCP)") {
            TextField("http://192.168.x.x:5050", text: $shareService.serverURL)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                #endif

            Toggle("Auto-Share Detected Streams", isOn: $shareService.autoShareEnabled)

            Button {
                guard let stream = activeStream else { return }
                streamHistory.recordUsed(stream)
                Task {
                    let meta = await onCollectMetadata(stream)
                    await shareService.share(stream: stream, userAgent: meta.userAgent, cookies: meta.cookies)
                }
            } label: {
                HStack {
                    Label("Share Stream, Iframe & Keys", systemImage: "square.and.arrow.up")
                    if shareService.isSharing {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .disabled(activeStream == nil || shareService.isSharing)

            if let status = shareService.statusMessage {
                Text(status)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var airPlaySection: some View {
        Section("AirPlay") {
            HStack {
                Label("AirPlay Route", systemImage: "airplayvideo")
                Spacer()
                AirPlayRoutePicker()
                    .frame(width: 32, height: 32)
            }
            Button {
                if let stream = activeStream {
                    streamHistory.recordUsed(stream)
                    airPlayStream = stream
                }
            } label: {
                Label("Open in AirPlay Player", systemImage: "play.tv")
            }
            .disabled(activeStream == nil)
        }
    }

    private var chromecastSection: some View {
        Section {
            #if os(iOS)
            HStack {
                Label("Google Cast Picker", systemImage: "tv")
                Spacer()
                CastButtonRepresentable()
                    .frame(width: 32, height: 32)
            }
            #endif

            if let connected = chromecast.connectedDeviceName {
                HStack {
                    Text("Connected: \(connected)")
                        .font(.subheadline)
                        .foregroundStyle(.green)
                    Spacer()
                    Button("Disconnect") {
                        chromecast.disconnect()
                    }
                    .font(.caption)
                }

                if let stream = activeStream {
                    Button {
                        streamHistory.recordUsed(stream)
                        chromecast.cast(stream: stream)
                    } label: {
                        Label("Cast Selected Stream", systemImage: "play.circle.fill")
                    }
                }

                if chromecast.isCasting {
                    HStack(spacing: 16) {
                        Button("Play") { chromecast.play() }
                        Button("Pause") { chromecast.pause() }
                        Button("Stop", role: .destructive) { chromecast.stop() }
                    }
                    .buttonStyle(.bordered)
                }
            } else if chromecast.discoveredDevices.isEmpty {
                Text("Searching for Chromecast devices on Wi-Fi...")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                #if os(iOS)
                ForEach(chromecast.discoveredDevices, id: \.deviceID) { device in
                    Button {
                        chromecast.connect(to: device)
                    } label: {
                        Label(device.friendlyName ?? "Chromecast", systemImage: "tv.and.mediabox")
                    }
                }
                #else
                ForEach(chromecast.discoveredDevices) { device in
                    Button {
                        if let stream = activeStream {
                            streamHistory.recordUsed(stream)
                        }
                        chromecast.connect(to: device, autoCast: activeStream)
                    } label: {
                        HStack {
                            Label(device.friendlyName, systemImage: "tv.and.mediabox")
                            Spacer()
                            Text(device.host)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                #endif
            }

            if let status = chromecast.statusMessage {
                Text(status)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if let stream = activeStream, let keys = stream.clearKeys, !keys.isEmpty {
                Button {
                    Task {
                        let meta = await onCollectMetadata(stream)
                        if let decURL = await shareService.share(stream: stream, userAgent: meta.userAgent, cookies: meta.cookies) {
                            let decryptedStream = DetectedStream(
                                url: decURL,
                                pageTitle: stream.pageTitle,
                                sourceHost: stream.sourceHost
                            )
                            #if os(macOS)
                            if chromecast.connectedDeviceName != nil {
                                chromecast.cast(stream: decryptedStream)
                            } else if let first = chromecast.discoveredDevices.first {
                                chromecast.connect(to: first, autoCast: decryptedStream)
                            }
                            #else
                            chromecast.cast(stream: decryptedStream)
                            #endif
                        }
                    }
                } label: {
                    Label("Decrypt ClearKey & Cast (via Server)", systemImage: "key.fill")
                }
            }

            #if os(macOS)
            let isClearKey = (activeStream?.url.absoluteString.lowercased().contains("wvpr") == true)
                || (activeStream?.iframeURL?.lowercased().contains("clearkey") == true)
            if isClearKey && (activeStream?.clearKeys?.isEmpty ?? true) {
                Text("ClearKey/DRM detected: use Built-in Window Cast below or Open in Chrome.")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }

            if windowCast.isStreaming {
                Button(role: .destructive) {
                    windowCast.stopWindowCast()
                    chromecast.stop()
                } label: {
                    Label("Stop Built-in Window Cast", systemImage: "stop.circle.fill")
                }
            } else {
                Button {
                    windowCast.startWindowCast { castStream in
                        if chromecast.connectedDeviceName != nil {
                            chromecast.cast(stream: castStream)
                        } else if let first = chromecast.discoveredDevices.first {
                            chromecast.connect(to: first, autoCast: castStream)
                        }
                    }
                } label: {
                    Label("Cast App Window to Chromecast (Built-in)", systemImage: "macwindow.on.rectangle")
                }
                .disabled(chromecast.discoveredDevices.isEmpty && chromecast.connectedDeviceName == nil)
            }

            if let winStatus = windowCast.statusMessage {
                Text(winStatus)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Button {
                let target = !matchPageURL.isEmpty ? matchPageURL : (activeStream?.pageURL ?? "")
                if let url = URL(string: target) {
                    let chromeURL = URL(fileURLWithPath: "/Applications/Google Chrome.app")
                    NSWorkspace.shared.open([url], withApplicationAt: chromeURL, configuration: NSWorkspace.OpenConfiguration())
                }
            } label: {
                Label("Open Match Page in Chrome (Cast Tab)", systemImage: "globe")
            }
            .disabled(matchPageURL.isEmpty && (activeStream?.pageURL ?? "").isEmpty)
            #endif
        } header: {
            HStack {
                Text("Chromecast")
                Spacer()
                Button("Rescan") { chromecast.refreshDiscovery() }
                    .font(.caption)
            }
        }
    }

    private var dlnaSection: some View {
        Section {
            if dlna.isSearching {
                HStack {
                    ProgressView()
                    Text("Scanning for DLNA renderers...")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } else if dlna.devices.isEmpty {
                Text("No DLNA / UPnP devices found.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(dlna.devices) { device in
                    Button {
                        if let stream = activeStream {
                            streamHistory.recordUsed(stream)
                            dlna.cast(stream: stream, to: device)
                        }
                    } label: {
                        HStack {
                            Label(device.friendlyName, systemImage: "hifispeaker.and.homepod")
                            Spacer()
                            if dlna.activeDevice?.id == device.id {
                                Text("Active")
                                    .font(.caption)
                                    .foregroundStyle(.green)
                            } else {
                                Text("Cast")
                                    .font(.caption)
                                    .foregroundStyle(.blue)
                            }
                        }
                    }
                    .disabled(activeStream == nil)
                }
            }

            if dlna.activeDevice != nil {
                HStack(spacing: 16) {
                    Button("Pause") { dlna.pause() }
                    Button("Stop", role: .destructive) { dlna.stop() }
                }
                .buttonStyle(.bordered)
            }

            if let status = dlna.statusMessage {
                Text(status)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        } header: {
            HStack {
                Text("DLNA / UPnP")
                Spacer()
                Button("Rescan") { dlna.startDiscovery() }
                    .font(.caption)
            }
        }
    }

    private var miracastInfoSection: some View {
        Section("Miracast") {
            Label {
                Text("Miracast (Wi-Fi Direct) is not supported by Apple iOS and cannot be used by third-party iPhone apps. Use AirPlay, Chromecast, or DLNA above instead (many Miracast TVs also support DLNA or AirPlay 2).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } icon: {
                Image(systemName: "info.circle")
                    .foregroundStyle(.orange)
            }
        }
    }
}
