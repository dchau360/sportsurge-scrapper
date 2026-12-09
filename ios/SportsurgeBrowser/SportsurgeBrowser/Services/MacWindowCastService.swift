import Foundation
#if os(macOS)
import ScreenCaptureKit
import CoreMedia
import CoreVideo
import Network
import AppKit
import Darwin

@MainActor
final class MacWindowCastService: NSObject, ObservableObject {
    @Published var isStreaming: Bool = false
    @Published var statusMessage: String?
    @Published var streamURL: URL?

    private var scStream: SCStream?
    private var ffmpegProc: Process?
    private var stdinPipe: Pipe?
    private nonisolated(unsafe) var rawStdinHandle: FileHandle?
    private var httpListener: NWListener?
    private let captureQueue = DispatchQueue(label: "com.sportsurge.wincast.capture")
    private let outDir = URL(fileURLWithPath: "/tmp/sportsurge_wincast", isDirectory: true)
    private let port: UInt16 = 5055

    private var captureWidth: Int = 1280
    private var captureHeight: Int = 720

    func startWindowCast(preferredWindowNumber: Int? = nil, onReady: @escaping (DetectedStream) -> Void) {
        stopWindowCast()
        statusMessage = "Starting window capture..."

        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                let bundleID = Bundle.main.bundleIdentifier ?? ""
                let myWindows = content.windows.filter {
                    $0.owningApplication?.bundleIdentifier == bundleID && $0.frame.width >= 300 && $0.frame.height >= 200
                }
                // Prefer explicit windowNumber, then floating pop-out player, then main browser window
                let matchedByNumber = preferredWindowNumber.flatMap { num in
                    myWindows.first(where: { Int($0.windowID) == num })
                }
                guard let targetWindow = matchedByNumber ?? myWindows.first(where: { $0.windowLayer > 0 }) ?? myWindows.first else {
                    self.statusMessage = "No app window found to capture."
                    return
                }

                let w = max(640, (Int(targetWindow.frame.width) / 2) * 2)
                let h = max(360, (Int(targetWindow.frame.height) / 2) * 2)
                self.captureWidth = w
                self.captureHeight = h

                try? FileManager.default.removeItem(at: outDir)
                try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

                guard startHTTPServer() else {
                    self.statusMessage = "Failed to start local HLS server on port \(port)."
                    return
                }

                guard startFFmpeg(width: w, height: h) else {
                    self.statusMessage = "ffmpeg not found at /opt/homebrew/bin/ffmpeg."
                    stopWindowCast()
                    return
                }

                let filter = SCContentFilter(desktopIndependentWindow: targetWindow)
                let config = SCStreamConfiguration()
                config.width = w
                config.height = h
                config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
                config.pixelFormat = kCVPixelFormatType_32BGRA
                config.showsCursor = false

                let stream = SCStream(filter: filter, configuration: config, delegate: self)
                try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
                try await stream.startCapture()

                self.scStream = stream
                self.isStreaming = true
                self.statusMessage = "Encoding window... waiting for HLS playlist"

                let m3u8Path = outDir.appendingPathComponent("index.m3u8")
                for _ in 0..<40 {
                    if FileManager.default.fileExists(atPath: m3u8Path.path) {
                        break
                    }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }

                if let ip = Self.localIPv4Address(),
                   let url = URL(string: "http://\(ip):\(port)/index.m3u8") {
                    self.streamURL = url
                    self.statusMessage = "Window Cast live at \(url.absoluteString)"
                    let castStream = DetectedStream(
                        url: url,
                        pageTitle: "Sportsurge Window Cast",
                        sourceHost: ip
                    )
                    onReady(castStream)
                } else {
                    self.statusMessage = "Could not determine local Wi-Fi IP."
                }
            } catch {
                self.statusMessage = "Capture failed: \(error.localizedDescription)"
                stopWindowCast()
            }
        }
    }

    func stopWindowCast() {
        Task {
            try? await scStream?.stopCapture()
        }
        scStream = nil
        rawStdinHandle = nil
        try? stdinPipe?.fileHandleForWriting.close()
        stdinPipe = nil
        if let proc = ffmpegProc, proc.isRunning {
            proc.terminate()
        }
        ffmpegProc = nil
        httpListener?.cancel()
        httpListener = nil
        isStreaming = false
        streamURL = nil
    }

    private func startFFmpeg(width: Int, height: Int) -> Bool {
        let candidates = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
        guard let ffmpegPath = candidates.first(where: { FileManager.default.fileExists(atPath: $0) }) else {
            return false
        }

        let pipe = Pipe()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffmpegPath)
        proc.arguments = [
            "-y", "-loglevel", "warning",
            "-f", "rawvideo",
            "-pix_fmt", "bgra",
            "-s", "\(width)x\(height)",
            "-r", "30",
            "-i", "pipe:0",
            "-c:v", "h264_videotoolbox",
            "-b:v", "4500k",
            "-pix_fmt", "yuv420p",
            "-g", "60",
            "-f", "hls",
            "-hls_time", "1",
            "-hls_list_size", "5",
            "-hls_flags", "delete_segments",
            outDir.appendingPathComponent("index.m3u8").path
        ]
        proc.standardInput = pipe
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
            self.stdinPipe = pipe
            self.rawStdinHandle = pipe.fileHandleForWriting
            self.ffmpegProc = proc
            return true
        } catch {
            return false
        }
    }

    // MARK: - Lightweight HTTP Server for HLS Segments

    private func startHTTPServer() -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: port),
              let listener = try? NWListener(using: .tcp, on: nwPort) else {
            return false
        }
        listener.newConnectionHandler = { [weak self] conn in
            self?.handleHTTPConnection(conn)
        }
        listener.start(queue: .global(qos: .userInitiated))
        self.httpListener = listener
        return true
    }

    nonisolated private func handleHTTPConnection(_ conn: NWConnection) {
        conn.start(queue: .global(qos: .userInitiated))
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            guard let self, let data, let req = String(data: data, encoding: .utf8) else {
                conn.cancel()
                return
            }
            let firstLine = req.components(separatedBy: "\r\n").first ?? ""
            let parts = firstLine.split(separator: " ")
            let rawPath = parts.count >= 2 ? String(parts[1]) : "/index.m3u8"
            let cleanName = (rawPath.split(separator: "?").first.map(String.init) ?? "/index.m3u8")
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let fileName = cleanName.isEmpty ? "index.m3u8" : URL(fileURLWithPath: cleanName).lastPathComponent
            let fileURL = self.outDir.appendingPathComponent(fileName)

            if let body = try? Data(contentsOf: fileURL) {
                let ct = fileName.hasSuffix(".m3u8") ? "application/vnd.apple.mpegurl" : "video/mp2t"
                let hdr = "HTTP/1.1 200 OK\r\nContent-Type: \(ct)\r\nContent-Length: \(body.count)\r\nAccess-Control-Allow-Origin: *\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n"
                var resp = Data(hdr.utf8)
                resp.append(body)
                conn.send(content: resp, completion: .contentProcessed { _ in conn.cancel() })
            } else {
                let hdr = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                conn.send(content: Data(hdr.utf8), completion: .contentProcessed { _ in conn.cancel() })
            }
        }
    }

    private static func localIPv4Address() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        for ptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
            let flags = Int32(ptr.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let addr = ptr.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: ptr.pointee.ifa_name)
            if name == "en0" || name == "en1" {
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST)
                return String(cString: hostname)
            }
        }
        return nil
    }
}

extension MacWindowCastService: SCStreamDelegate, SCStreamOutput {
    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let handle = rawStdinHandle else { return }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let expectedRow = width * 4

        var frameData = Data(capacity: expectedRow * height)
        if bytesPerRow == expectedRow {
            frameData.append(base.assumingMemoryBound(to: UInt8.self), count: expectedRow * height)
        } else {
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            for y in 0..<height {
                frameData.append(ptr.advanced(by: y * bytesPerRow), count: expectedRow)
            }
        }

        try? handle.write(contentsOf: frameData)
    }
}

#endif
