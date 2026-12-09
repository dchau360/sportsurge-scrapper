import Foundation
import SwiftUI

#if os(iOS)
import GoogleCast

@MainActor
final class ChromecastController: NSObject, ObservableObject {
    static let isSupportedOnPlatform = true
    @Published var discoveredDevices: [GCKDevice] = []
    @Published var connectedDeviceName: String?
    @Published var isCasting: Bool = false
    @Published var statusMessage: String?

    private var discoveryManager: GCKDiscoveryManager {
        GCKCastContext.sharedInstance().discoveryManager
    }

    private var sessionManager: GCKSessionManager {
        GCKCastContext.sharedInstance().sessionManager
    }

    override init() {
        super.init()
        let criteria = GCKDiscoveryCriteria(applicationID: kGCKDefaultMediaReceiverApplicationID)
        let options = GCKCastOptions(discoveryCriteria: criteria)
        options.physicalVolumeButtonsWillControlDeviceVolume = true
        GCKCastContext.setSharedInstanceWith(options)

        discoveryManager.add(self)
        sessionManager.add(self)
        discoveryManager.startDiscovery()
    }

    func refreshDiscovery() {
        discoveryManager.stopDiscovery()
        discoveryManager.startDiscovery()
        syncDevices()
    }

    func connect(to device: GCKDevice) {
        sessionManager.startSession(with: device)
    }

    func disconnect() {
        sessionManager.endSessionAndStopCasting(true)
    }

    func cast(stream: DetectedStream) {
        guard let session = sessionManager.currentCastSession,
              let remoteMediaClient = session.remoteMediaClient else {
            statusMessage = "Connect to a Chromecast device first."
            return
        }

        let metadata = GCKMediaMetadata(metadataType: .generic)
        metadata.setString(stream.pageTitle, forKey: kGCKMetadataKeyTitle)
        metadata.setString(stream.sourceHost, forKey: kGCKMetadataKeySubtitle)

        let builder = GCKMediaInformationBuilder(contentURL: stream.url)
        builder.streamType = stream.url.absoluteString.lowercased().contains(".m3u8") ? .live : .buffered
        builder.contentType = stream.contentType
        builder.metadata = metadata

        let mediaInfo = builder.build()
        let loadOptions = GCKMediaLoadOptions()
        loadOptions.autoplay = true

        remoteMediaClient.loadMedia(mediaInfo, with: loadOptions)
        isCasting = true
        statusMessage = "Casting to \(connectedDeviceName ?? "Chromecast")"
    }

    func pause() {
        sessionManager.currentCastSession?.remoteMediaClient?.pause()
    }

    func play() {
        sessionManager.currentCastSession?.remoteMediaClient?.play()
    }

    func stop() {
        sessionManager.currentCastSession?.remoteMediaClient?.stop()
        isCasting = false
    }

    private func syncDevices() {
        var list: [GCKDevice] = []
        for i in 0..<discoveryManager.deviceCount {
            list.append(discoveryManager.device(at: i))
        }
        discoveredDevices = list
    }
}

extension ChromecastController: GCKDiscoveryManagerListener {
    nonisolated func didUpdateDeviceList() {
        Task { @MainActor in self.syncDevices() }
    }
}

extension ChromecastController: GCKSessionManagerListener {
    nonisolated func sessionManager(_ sessionManager: GCKSessionManager, didStart session: GCKCastSession) {
        Task { @MainActor in
            self.connectedDeviceName = session.device.friendlyName
            self.statusMessage = "Connected to \(session.device.friendlyName ?? "Chromecast")"
        }
    }

    nonisolated func sessionManager(_ sessionManager: GCKSessionManager, didEnd session: GCKCastSession, withError error: Error?) {
        Task { @MainActor in
            self.connectedDeviceName = nil
            self.isCasting = false
            self.statusMessage = error?.localizedDescription
        }
    }
}

struct CastButtonRepresentable: UIViewRepresentable {
    func makeUIView(context: Context) -> GCKUICastButton {
        let button = GCKUICastButton(frame: CGRect(x: 0, y: 0, width: 24, height: 24))
        button.tintColor = .label
        return button
    }

    func updateUIView(_ uiView: GCKUICastButton, context: Context) {}
}

#endif
