import Foundation

enum PopupPolicy: String, Codable, CaseIterable, Identifiable {
    case ask = "Ask"
    case allow = "Allow"
    case block = "Block"

    var id: String { rawValue }
}

struct PopupRequest: Identifiable, Equatable {
    let id = UUID()
    let targetURL: URL
    let sourceHost: String
    let tabID: UUID
    let timestamp = Date()

    static func == (lhs: PopupRequest, rhs: PopupRequest) -> Bool {
        lhs.id == rhs.id
    }
}

struct DetectedStream: Identifiable, Hashable, Codable {
    var id = UUID()
    let url: URL
    let pageTitle: String
    let sourceHost: String
    var iframeURL: String? = nil
    var pageURL: String? = nil
    var referer: String? = nil
    var origin: String? = nil
    var clearKeys: [String: String]? = nil
    var detectedAt = Date()

    var displayName: String {
        let trimmed = pageTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty && trimmed != "New Tab" {
            return trimmed
        }
        let last = url.lastPathComponent
        if !last.isEmpty && last != "/" {
            return last
        }
        return url.host ?? url.absoluteString
    }

    var contentType: String {
        let lower = url.absoluteString.lowercased()
        if lower.contains(".mpd") {
            return "application/dash+xml"
        }
        if lower.contains(".mp4") {
            return "video/mp4"
        }
        return "application/x-mpegurl"
    }
}
