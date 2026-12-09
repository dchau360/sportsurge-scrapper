import Foundation

@MainActor
final class StreamShareService: ObservableObject {
    @Published var serverURL: String {
        didSet {
            UserDefaults.standard.set(serverURL, forKey: storageKey)
        }
    }
    @Published var autoShareEnabled: Bool {
        didSet {
            UserDefaults.standard.set(autoShareEnabled, forKey: autoShareKey)
        }
    }
    @Published var isSharing: Bool = false
    @Published var statusMessage: String?

    private let storageKey = "SportsurgeBrowser.ShareServerURL"
    private let autoShareKey = "SportsurgeBrowser.AutoShareEnabled"
    private var autoSharedKeys: Set<String> = []

    init() {
        self.serverURL = UserDefaults.standard.string(forKey: storageKey) ?? "http://192.168.1.100:5050"
        self.autoShareEnabled = UserDefaults.standard.bool(forKey: autoShareKey)
    }

    func autoShareIfEnabled(stream: DetectedStream, userAgent: String, cookies: String) async {
        guard autoShareEnabled else { return }
        let hasKeys = (stream.clearKeys?.isEmpty == false)
        let dedupKey = "\(stream.url.absoluteString)|\(hasKeys)"
        guard !autoSharedKeys.contains(dedupKey) else { return }
        autoSharedKeys.insert(dedupKey)
        await share(stream: stream, userAgent: userAgent, cookies: cookies)
    }

    @discardableResult
    func share(stream: DetectedStream, userAgent: String, cookies: String) async -> URL? {
        let base = serverURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let endpoint = URL(string: "\(base)/api/streams") else {
            statusMessage = "Invalid server URL."
            return nil
        }

        isSharing = true
        statusMessage = "Sharing stream..."
        defer { isSharing = false }

        var payload: [String: Any] = [
            "id": stream.id.uuidString,
            "title": stream.pageTitle,
            "stream_url": stream.url.absoluteString,
            "iframe_url": stream.iframeURL ?? "",
            "page_url": stream.pageURL ?? "",
            "referer": stream.referer ?? "",
            "origin": stream.origin ?? "",
            "user_agent": userAgent,
            "cookies": cookies
        ]
        if let clearKeys = stream.clearKeys, !clearKeys.isEmpty {
            payload["clear_keys"] = clearKeys
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 8
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                statusMessage = "Shared! Open \(base)/player on another machine."
                if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let decStr = json["decrypted_url"] as? String, !decStr.isEmpty {
                    return URL(string: decStr)
                }
                return nil
            } else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                statusMessage = "Server returned HTTP \(code)."
                return nil
            }
        } catch {
            statusMessage = "Share failed: \(error.localizedDescription)"
            return nil
        }
    }
}
