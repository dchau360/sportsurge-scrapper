import SwiftUI
import AVKit

#if os(iOS)
struct AirPlayRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = true
        picker.tintColor = .label
        picker.activeTintColor = .systemBlue
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

struct NativePiPVideoPlayer: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.allowsPictureInPicturePlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.entersFullScreenWhenPlaybackBegins = false
        controller.exitsFullScreenWhenPlaybackEnds = true
        return controller
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {
        if uiViewController.player !== player {
            uiViewController.player = player
        }
    }
}
#else
struct AirPlayRoutePicker: NSViewRepresentable {
    func makeNSView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.isRoutePickerButtonBordered = false
        return picker
    }

    func updateNSView(_ nsView: AVRoutePickerView, context: Context) {}
}

struct NativePiPVideoPlayer: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .floating
        view.allowsPictureInPicturePlayback = true
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        if nsView.player !== player {
            nsView.player = player
        }
    }
}
#endif

struct AirPlayPlayerSheet: View {
    let stream: DetectedStream
    @ObservedObject var chromecast: ChromecastController
    @ObservedObject var dlna: DLNAController

    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var showCastPicker = false
    @State private var playerError: String?
    @State private var statusObservation: NSKeyValueObservation?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let playerError {
                    VStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.largeTitle)
                            .foregroundStyle(.orange)
                        Text("Stream failed to play")
                            .font(.headline)
                        Text(playerError)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let player {
                    NativePiPVideoPlayer(player: player)
                        .ignoresSafeArea(edges: [.horizontal, .bottom])
                        .frame(minWidth: 640, minHeight: 380)
                } else {
                    ProgressView("Loading stream...")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle(stream.displayName)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        player?.pause()
                        dismiss()
                    }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        chromecast.refreshDiscovery()
                        dlna.startDiscovery()
                        showCastPicker = true
                    } label: {
                        Label("Cast", systemImage: "tv.and.mediabox")
                    }
                    .accessibilityLabel("Cast to Chromecast or DLNA")

                    AirPlayRoutePicker()
                        .frame(width: 32, height: 32)
                }
            }
            .sheet(isPresented: $showCastPicker) {
                PlayerCastPickerSheet(stream: stream, chromecast: chromecast, dlna: dlna)
            }
            .onAppear {
                #if os(iOS)
                try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
                try? AVAudioSession.sharedInstance().setActive(true)
                #endif

                var headers: [String: String] = [:]
                if let referer = stream.referer, !referer.isEmpty {
                    headers["Referer"] = referer
                }
                if let origin = stream.origin, !origin.isEmpty {
                    headers["Origin"] = origin
                }
                #if os(iOS)
                headers["User-Agent"] = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"
                #else
                headers["User-Agent"] = "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_5) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15"
                #endif

                let asset = AVURLAsset(
                    url: stream.url,
                    options: ["AVURLAssetHTTPHeaderFieldsKey": headers]
                )
                let item = AVPlayerItem(asset: asset)
                statusObservation = item.observe(\.status, options: [.new]) { observedItem, _ in
                    if observedItem.status == .failed {
                        Task { @MainActor in
                            playerError = observedItem.error?.localizedDescription ?? "Unknown playback error (CDN may require proxy or cookies)."
                        }
                    }
                }
                let avPlayer = AVPlayer(playerItem: item)
                avPlayer.allowsExternalPlayback = true
                #if os(iOS)
                avPlayer.usesExternalPlaybackWhileExternalScreenIsActive = true
                #endif
                self.player = avPlayer
                avPlayer.play()
            }
        }
    }
}

private struct PlayerCastPickerSheet: View {
    let stream: DetectedStream
    @ObservedObject var chromecast: ChromecastController
    @ObservedObject var dlna: DLNAController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Chromecast") {
                    if let connected = chromecast.connectedDeviceName {
                        HStack {
                            Text("Connected: \(connected)")
                                .foregroundStyle(.green)
                            Spacer()
                            Button("Disconnect") { chromecast.disconnect() }
                                .font(.caption)
                        }
                        Button {
                            chromecast.cast(stream: stream)
                        } label: {
                            Label("Cast This Stream", systemImage: "play.circle.fill")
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
                        Text("Searching for Chromecast devices...")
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
                                chromecast.connect(to: device, autoCast: stream)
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
                }

                Section("DLNA / UPnP") {
                    if dlna.isSearching {
                        HStack {
                            ProgressView()
                            Text("Scanning for DLNA devices...")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if dlna.devices.isEmpty {
                        Text("No DLNA devices found.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(dlna.devices) { device in
                            Button {
                                dlna.cast(stream: stream, to: device)
                            } label: {
                                HStack {
                                    Label(device.friendlyName, systemImage: "hifispeaker.and.homepod")
                                    Spacer()
                                    Text(dlna.activeDevice?.id == device.id ? "Active" : "Cast")
                                        .font(.caption)
                                        .foregroundStyle(dlna.activeDevice?.id == device.id ? .green : .blue)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Cast Video")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Rescan") {
                        chromecast.refreshDiscovery()
                        dlna.startDiscovery()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 380)
        #endif
    }
}
