import Foundation
import Network
import Security
import Darwin

#if os(macOS)

struct MacCastDevice: Identifiable, Hashable {
    let id: String
    let friendlyName: String
    let host: String
    let port: UInt16
}

@MainActor
final class ChromecastController: NSObject, ObservableObject {
    static let isSupportedOnPlatform = true

    @Published var discoveredDevices: [MacCastDevice] = []
    @Published var connectedDeviceName: String?
    @Published var isCasting: Bool = false
    @Published var statusMessage: String?

    private var serviceBrowser: NetServiceBrowser?
    private var resolvingServices: [NetService] = []
    private var connection: NWConnection?
    private var heartbeatTimer: Timer?
    private var receiveBuffer = Data()
    private let tlsQueue = DispatchQueue(label: "com.sportsurge.chromecast.tls")

    private var activeTransportId: String?
    private var activeSessionId: String?
    private var activeMediaSessionId: Int?
    private var pendingStreamToLoad: DetectedStream?
    private var requestIdCounter: Int = 1

    override init() {
        super.init()
        startDiscovery()
    }

    func refreshDiscovery() {
        stopDiscovery()
        discoveredDevices.removeAll()
        startDiscovery()
    }

    private func startDiscovery() {
        let browser = NetServiceBrowser()
        browser.delegate = self
        browser.searchForServices(ofType: "_googlecast._tcp.", inDomain: "local.")
        self.serviceBrowser = browser
    }

    private func stopDiscovery() {
        serviceBrowser?.stop()
        serviceBrowser = nil
        resolvingServices.forEach { $0.stop() }
        resolvingServices.removeAll()
    }

    func connect(to device: MacCastDevice, autoCast stream: DetectedStream? = nil) {
        disconnect()
        pendingStreamToLoad = stream
        statusMessage = "Connecting to \(device.friendlyName) (\(device.host):\(device.port))..."

        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tlsOptions.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(tlsOptions.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_peer_authentication_required(tlsOptions.securityProtocolOptions, false)
        sec_protocol_options_set_verify_block(tlsOptions.securityProtocolOptions, { _, _, completion in
            completion(true)
        }, tlsQueue)

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.connectionTimeout = 8

        let params = NWParameters(tls: tlsOptions, tcp: tcpOptions)
        params.preferNoProxies = true

        guard let nwPort = NWEndpoint.Port(rawValue: device.port) else {
            statusMessage = "Invalid Chromecast port \(device.port)"
            return
        }

        let conn = NWConnection(host: NWEndpoint.Host(device.host), port: nwPort, using: params)
        self.connection = conn

        conn.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch state {
                case .ready:
                    self.connectedDeviceName = device.friendlyName
                    self.statusMessage = "Connected to \(device.friendlyName)"
                    self.sendConnect(destination: "receiver-0")
                    self.sendJSON(
                        ["type": "GET_STATUS", "requestId": self.nextRequestId()],
                        namespace: "urn:x-cast:com.google.cast.receiver",
                        destination: "receiver-0"
                    )
                    self.startHeartbeat()
                    self.receiveLoop()
                    if let streamToCast = self.pendingStreamToLoad {
                        self.cast(stream: streamToCast)
                    }
                case .waiting(let error):
                    self.statusMessage = "Waiting: \(error.localizedDescription)"
                case .failed(let error):
                    self.statusMessage = "Cast connection failed: \(error.localizedDescription)"
                    self.cleanupConnection()
                case .cancelled:
                    self.cleanupConnection()
                default:
                    break
                }
            }
        }

        conn.start(queue: .main)
    }

    func disconnect() {
        if let transport = activeTransportId {
            sendJSON(["type": "CLOSE"], namespace: "urn:x-cast:com.google.cast.tp.connection", destination: transport)
        }
        sendJSON(["type": "CLOSE"], namespace: "urn:x-cast:com.google.cast.tp.connection", destination: "receiver-0")
        connection?.cancel()
        cleanupConnection()
    }

    func cast(stream: DetectedStream) {
        guard connection != nil else {
            statusMessage = "Connect to a Chromecast device first."
            return
        }

        pendingStreamToLoad = stream
        if let transport = activeTransportId, let session = activeSessionId {
            sendLoad(stream: stream, transportId: transport, sessionId: session)
        } else {
            statusMessage = "Launching media receiver on \(connectedDeviceName ?? "Chromecast")..."
            let reqId = nextRequestId()
            sendJSON(
                ["type": "LAUNCH", "appId": "CC1AD845", "requestId": reqId],
                namespace: "urn:x-cast:com.google.cast.receiver",
                destination: "receiver-0"
            )
        }
    }

    func play() {
        sendMediaCommand("PLAY")
    }

    func pause() {
        sendMediaCommand("PAUSE")
    }

    func stop() {
        sendMediaCommand("STOP")
        isCasting = false
    }

    // MARK: - Cast v2 Messaging

    private func sendMediaCommand(_ type: String) {
        guard let transport = activeTransportId, let mediaId = activeMediaSessionId else { return }
        let reqId = nextRequestId()
        sendJSON(
            ["type": type, "mediaSessionId": mediaId, "requestId": reqId],
            namespace: "urn:x-cast:com.google.cast.media",
            destination: transport
        )
    }

    private func sendLoad(stream: DetectedStream, transportId: String, sessionId: String) {
        let reqId = nextRequestId()
        let isLive = stream.url.absoluteString.lowercased().contains(".m3u8")
        let payload: [String: Any] = [
            "type": "LOAD",
            "requestId": reqId,
            "sessionId": sessionId,
            "autoplay": true,
            "media": [
                "contentId": stream.url.absoluteString,
                "streamType": isLive ? "LIVE" : "BUFFERED",
                "contentType": stream.contentType,
                "metadata": [
                    "metadataType": 0,
                    "title": stream.displayName
                ]
            ]
        ]
        sendJSON(payload, namespace: "urn:x-cast:com.google.cast.media", destination: transportId)
        isCasting = true
        statusMessage = "Casting to \(connectedDeviceName ?? "Chromecast")"
    }

    private func sendConnect(destination: String) {
        sendJSON(
            ["type": "CONNECT"],
            namespace: "urn:x-cast:com.google.cast.tp.connection",
            destination: destination
        )
    }

    private func startHeartbeat() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.sendJSON(["type": "PING"], namespace: "urn:x-cast:com.google.cast.tp.heartbeat", destination: "receiver-0")
            }
        }
    }

    private func cleanupConnection() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        connection = nil
        connectedDeviceName = nil
        activeTransportId = nil
        activeSessionId = nil
        activeMediaSessionId = nil
        pendingStreamToLoad = nil
        isCasting = false
        receiveBuffer.removeAll()
    }

    private func nextRequestId() -> Int {
        requestIdCounter += 1
        return requestIdCounter
    }

    private func sendJSON(_ dict: [String: Any], namespace: String, destination: String) {
        guard let conn = connection,
              let jsonData = try? JSONSerialization.data(withJSONObject: dict),
              let jsonStr = String(data: jsonData, encoding: .utf8) else { return }

        let protobuf = Self.encodeCastMessage(
            sourceId: "sender-0",
            destinationId: destination,
            namespace: namespace,
            payloadUTF8: jsonStr
        )

        var length = UInt32(protobuf.count).bigEndian
        var frame = Data(bytes: &length, count: 4)
        frame.append(protobuf)

        conn.send(content: frame, completion: .contentProcessed { _ in })
    }

    private func receiveLoop() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let data, !data.isEmpty {
                    self.receiveBuffer.append(data)
                    self.processReceiveBuffer()
                }
                if !isComplete && error == nil && self.connection != nil {
                    self.receiveLoop()
                }
            }
        }
    }

    private func processReceiveBuffer() {
        while receiveBuffer.count >= 4 {
            let lengthData = receiveBuffer.prefix(4)
            let msgLen = Int(lengthData.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian })
            guard msgLen > 0 && msgLen < 1_048_576 else {
                receiveBuffer.removeAll()
                return
            }
            guard receiveBuffer.count >= 4 + msgLen else { return }

            let payload = receiveBuffer.subdata(in: 4..<(4 + msgLen))
            receiveBuffer.removeSubrange(0..<(4 + msgLen))

            if let decoded = Self.decodeCastMessage(payload) {
                handleIncomingMessage(namespace: decoded.namespace, payloadUTF8: decoded.payloadUTF8)
            }
        }
    }

    private func handleIncomingMessage(namespace: String, payloadUTF8: String?) {
        guard let payloadUTF8,
              let data = payloadUTF8.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else { return }

        if namespace == "urn:x-cast:com.google.cast.tp.heartbeat" && type == "PING" {
            sendJSON(["type": "PONG"], namespace: namespace, destination: "receiver-0")
            return
        }

        if namespace == "urn:x-cast:com.google.cast.receiver" && type == "RECEIVER_STATUS" {
            if let status = json["status"] as? [String: Any],
               let apps = status["applications"] as? [[String: Any]],
               let app = apps.first(where: { ($0["appId"] as? String) == "CC1AD845" }),
               let transportId = app["transportId"] as? String,
               let sessionId = app["sessionId"] as? String {
                let isNewTransport = activeTransportId != transportId
                activeTransportId = transportId
                activeSessionId = sessionId
                if isNewTransport {
                    sendConnect(destination: transportId)
                }
                if let stream = pendingStreamToLoad {
                    pendingStreamToLoad = nil
                    sendLoad(stream: stream, transportId: transportId, sessionId: sessionId)
                }
            }
            return
        }

        if namespace == "urn:x-cast:com.google.cast.media" && type == "MEDIA_STATUS" {
            if let statuses = json["status"] as? [[String: Any]],
               let first = statuses.first,
               let mediaSessionId = first["mediaSessionId"] as? Int {
                activeMediaSessionId = mediaSessionId
            }
            return
        }

        if type == "LOAD_FAILED" {
            statusMessage = "Chromecast failed to load stream."
            isCasting = false
        }
    }

    // MARK: - Minimal CastMessage Protobuf Encoder/Decoder

    private static func encodeCastMessage(
        sourceId: String,
        destinationId: String,
        namespace: String,
        payloadUTF8: String
    ) -> Data {
        var out = Data()
        appendVarintField(1, value: 0, to: &out)
        appendStringField(2, value: sourceId, to: &out)
        appendStringField(3, value: destinationId, to: &out)
        appendStringField(4, value: namespace, to: &out)
        appendVarintField(5, value: 0, to: &out)
        appendStringField(6, value: payloadUTF8, to: &out)
        return out
    }

    private static func appendVarintField(_ fieldNumber: UInt8, value: UInt64, to data: inout Data) {
        data.append((fieldNumber << 3) | 0)
        appendVarint(value, to: &data)
    }

    private static func appendStringField(_ fieldNumber: UInt8, value: String, to data: inout Data) {
        guard let bytes = value.data(using: .utf8) else { return }
        data.append((fieldNumber << 3) | 2)
        appendVarint(UInt64(bytes.count), to: &data)
        data.append(bytes)
    }

    private static func appendVarint(_ value: UInt64, to data: inout Data) {
        var v = value
        while true {
            if v < 0x80 {
                data.append(UInt8(v))
                return
            }
            data.append(UInt8((v & 0x7F) | 0x80))
            v >>= 7
        }
    }

    private static func decodeCastMessage(_ data: Data) -> (namespace: String, payloadUTF8: String?)? {
        var index = 0
        var namespace = ""
        var payloadUTF8: String?

        while index < data.count {
            let tag = data[index]
            index += 1
            let fieldNumber = tag >> 3
            let wireType = tag & 0x07

            if wireType == 0 {
                _ = readVarint(data, index: &index)
            } else if wireType == 2 {
                let len = Int(readVarint(data, index: &index))
                guard len >= 0, index + len <= data.count else { break }
                let slice = data.subdata(in: index..<(index + len))
                index += len
                if fieldNumber == 4 {
                    namespace = String(data: slice, encoding: .utf8) ?? ""
                } else if fieldNumber == 6 {
                    payloadUTF8 = String(data: slice, encoding: .utf8)
                }
            } else {
                break
            }
        }
        return (namespace, payloadUTF8)
    }

    private static func readVarint(_ data: Data, index: inout Int) -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while index < data.count {
            let byte = data[index]
            index += 1
            result |= UInt64(byte & 0x7F) << shift
            if (byte & 0x80) == 0 { break }
            shift += 7
        }
        return result
    }
}

// MARK: - NetServiceBrowserDelegate & NetServiceDelegate

extension ChromecastController: NetServiceBrowserDelegate, NetServiceDelegate {
    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            service.delegate = self
            self.resolvingServices.append(service)
            service.resolve(withTimeout: 4.0)
        }
    }

    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        let txtDict = sender.txtRecordData().map { NetService.dictionary(fromTXTRecord: $0) } ?? [:]
        let friendlyName = txtDict["fn"].flatMap { String(data: $0, encoding: .utf8) } ?? sender.name
        let devId = txtDict["id"].flatMap { String(data: $0, encoding: .utf8) } ?? sender.name
        let port = UInt16(sender.port > 0 ? sender.port : 8009)
        let ipv4Host = Self.extractIPv4(from: sender.addresses)

        Task { @MainActor [weak self] in
            guard let self, let host = ipv4Host else { return }
            let device = MacCastDevice(id: devId, friendlyName: friendlyName, host: host, port: port)
            if let idx = self.discoveredDevices.firstIndex(where: { $0.id == device.id }) {
                self.discoveredDevices[idx] = device
            } else {
                self.discoveredDevices.append(device)
                self.discoveredDevices.sort { $0.friendlyName < $1.friendlyName }
            }
        }
    }

    nonisolated private static func extractIPv4(from addresses: [Data]?) -> String? {
        guard let addresses else { return nil }
        for addrData in addresses {
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let family = addrData.withUnsafeBytes { ptr -> sa_family_t in
                ptr.load(as: sockaddr.self).sa_family
            }
            if family == sa_family_t(AF_INET) {
                let res = addrData.withUnsafeBytes { ptr -> Int32 in
                    let sa = ptr.baseAddress!.assumingMemoryBound(to: sockaddr.self)
                    return getnameinfo(sa, socklen_t(addrData.count), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST)
                }
                if res == 0 {
                    return String(cString: hostname)
                }
            }
        }
        return nil
    }
}

#endif
