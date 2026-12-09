import Foundation
import Darwin

struct DLNADevice: Identifiable, Hashable {
    let id: String // USN
    let friendlyName: String
    let locationURL: URL
    let controlURL: URL
    let serviceType: String
}

@MainActor
final class DLNAController: ObservableObject {
    @Published var devices: [DLNADevice] = []
    @Published var isSearching: Bool = false
    @Published var activeDevice: DLNADevice?
    @Published var statusMessage: String?

    private var searchTask: Task<Void, Never>?

    func startDiscovery() {
        searchTask?.cancel()
        isSearching = true
        statusMessage = "Scanning local network for DLNA renderers..."

        searchTask = Task {
            let locations = await performSSDPSearch()
            var found: [DLNADevice] = []
            for (usn, location) in locations {
                if Task.isCancelled { break }
                if let device = await fetchDeviceDescription(usn: usn, location: location) {
                    if !found.contains(where: { $0.id == device.id }) {
                        found.append(device)
                    }
                }
            }
            self.devices = found
            self.isSearching = false
            self.statusMessage = found.isEmpty ? "No DLNA renderers found." : "Found \(found.count) DLNA device(s)."
        }
    }

    func cast(stream: DetectedStream, to device: DLNADevice) {
        activeDevice = device
        statusMessage = "Sending stream to \(device.friendlyName)..."

        Task {
            do {
                try await sendSetAVTransportURI(device: device, stream: stream)
                try await sendPlay(device: device)
                self.statusMessage = "Playing on \(device.friendlyName)"
            } catch {
                self.statusMessage = "DLNA error: \(error.localizedDescription)"
            }
        }
    }

    func pause() {
        guard let device = activeDevice else { return }
        Task {
            try? await sendSimpleAction(device: device, action: "Pause", body: "<InstanceID>0</InstanceID>")
        }
    }

    func stop() {
        guard let device = activeDevice else { return }
        Task {
            try? await sendSimpleAction(device: device, action: "Stop", body: "<InstanceID>0</InstanceID>")
        }
    }

    // MARK: - SSDP Multicast (UDP 239.255.255.250:1900)

    private func performSSDPSearch() async -> [(String, URL)] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var results: [String: URL] = [:]

                let sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
                guard sock >= 0 else {
                    continuation.resume(returning: [])
                    return
                }
                defer { close(sock) }

                var reuse: Int32 = 1
                setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

                var tv = timeval(tv_sec: 2, tv_usec: 0)
                setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

                var destAddr = sockaddr_in()
                destAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                destAddr.sin_family = sa_family_t(AF_INET)
                destAddr.sin_port = in_port_t(1900).bigEndian
                inet_pton(AF_INET, "239.255.255.250", &destAddr.sin_addr)

                let targets = [
                    "urn:schemas-upnp-org:device:MediaRenderer:1",
                    "urn:schemas-upnp-org:service:AVTransport:1"
                ]

                for st in targets {
                    let payload = "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\nST: \(st)\r\n\r\n"
                    payload.withCString { ptr in
                        withUnsafePointer(to: &destAddr) { addrPtr in
                            addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                                _ = sendto(sock, ptr, strlen(ptr), 0, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                            }
                        }
                    }
                }

                var buffer = [CChar](repeating: 0, count: 4096)
                let deadline = Date().addingTimeInterval(2.5)
                while Date() < deadline {
                    let bytesRead = recv(sock, &buffer, buffer.count - 1, 0)
                    if bytesRead <= 0 { break }
                    buffer[bytesRead] = 0
                    let response = String(cString: buffer)
                    if let (usn, location) = Self.parseSSDPResponse(response) {
                        results[usn] = location
                    }
                }

                continuation.resume(returning: Array(results))
            }
        }
    }

    nonisolated private static func parseSSDPResponse(_ raw: String) -> (String, URL)? {
        var location: URL?
        var usn: String?
        for line in raw.components(separatedBy: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces).uppercased()
            let val = parts[1].trimmingCharacters(in: .whitespaces)
            if key == "LOCATION" {
                location = URL(string: val)
            } else if key == "USN" {
                usn = val
            }
        }
        guard let loc = location else { return nil }
        return (usn ?? loc.absoluteString, loc)
    }

    // MARK: - UPnP Device Description & SOAP Control

    private func fetchDeviceDescription(usn: String, location: URL) async -> DLNADevice? {
        guard let (data, _) = try? await URLSession.shared.data(from: location),
              let xml = String(data: data, encoding: .utf8) else {
            return nil
        }

        let friendlyName = extractXMLTag("friendlyName", from: xml) ?? location.host ?? "DLNA Device"
        guard let avTransportBlock = extractServiceBlock(serviceType: "AVTransport", from: xml),
              let controlPath = extractXMLTag("controlURL", from: avTransportBlock),
              let serviceType = extractXMLTag("serviceType", from: avTransportBlock) else {
            return nil
        }

        guard let controlURL = URL(string: controlPath, relativeTo: location)?.absoluteURL else {
            return nil
        }

        return DLNADevice(
            id: usn,
            friendlyName: friendlyName,
            locationURL: location,
            controlURL: controlURL,
            serviceType: serviceType
        )
    }

    private func sendSetAVTransportURI(device: DLNADevice, stream: DetectedStream) async throws {
        let escapedURL = xmlEscape(stream.url.absoluteString)
        let escapedTitle = xmlEscape(stream.pageTitle)
        let didl = """
        <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">
          <item id="0" parentID="-1" restricted="1">
            <dc:title>\(escapedTitle)</dc:title>
            <upnp:class>object.item.videoItem</upnp:class>
            <res protocolInfo="http-get:*:\(stream.contentType):*">\(escapedURL)</res>
          </item>
        </DIDL-Lite>
        """
        let body = """
        <InstanceID>0</InstanceID>
        <CurrentURI>\(escapedURL)</CurrentURI>
        <CurrentURIMetaData>\(xmlEscape(didl))</CurrentURIMetaData>
        """
        try await sendSimpleAction(device: device, action: "SetAVTransportURI", body: body)
    }

    private func sendPlay(device: DLNADevice) async throws {
        let body = "<InstanceID>0</InstanceID><Speed>1</Speed>"
        try await sendSimpleAction(device: device, action: "Play", body: body)
    }

    private func sendSimpleAction(device: DLNADevice, action: String, body: String) async throws {
        let soapEnvelope = """
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
          <s:Body>
            <u:\(action) xmlns:u="\(device.serviceType)">
              \(body)
            </u:\(action)>
          </s:Body>
        </s:Envelope>
        """

        var request = URLRequest(url: device.controlURL)
        request.httpMethod = "POST"
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"\(device.serviceType)#\(action)\"", forHTTPHeaderField: "SOAPAction")
        request.httpBody = soapEnvelope.data(using: .utf8)

        let (_, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw NSError(domain: "DLNA", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"])
        }
    }

    private func extractXMLTag(_ tag: String, from xml: String) -> String? {
        let pattern = "<\(tag)>(.*?)</\(tag)>"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]),
              let match = regex.firstMatch(in: xml, range: NSRange(xml.startIndex..., in: xml)),
              let range = Range(match.range(at: 1), in: xml) else {
            return nil
        }
        return String(xml[range]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func extractServiceBlock(serviceType: String, from xml: String) -> String? {
        let pattern = "<service>.*?\(serviceType).*?</service>"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]),
              let match = regex.firstMatch(in: xml, range: NSRange(xml.startIndex..., in: xml)),
              let range = Range(match.range, in: xml) else {
            return nil
        }
        return String(xml[range])
    }

    private func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
