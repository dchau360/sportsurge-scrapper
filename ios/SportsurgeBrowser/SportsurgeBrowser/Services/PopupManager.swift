import Foundation
import WebKit

@MainActor
final class PopupManager: ObservableObject {
    @Published var pendingRequest: PopupRequest?
    @Published var domainPolicies: [String: PopupPolicy] = [:]
    @Published var blockedCount: Int = 0
    @Published var contentBlockerEnabled: Bool = true {
        didSet {
            UserDefaults.standard.set(contentBlockerEnabled, forKey: contentBlockerKey)
        }
    }
    @Published private(set) var compiledRuleList: WKContentRuleList?

    private var queue: [PopupRequest] = []
    private var recentDeniedUntil: [String: Date] = [:]
    private var openAllowedHandler: ((PopupRequest) -> Void)?

    private let policiesKey = "SportsurgeBrowser.PopupPolicies"
    private let contentBlockerKey = "SportsurgeBrowser.ContentBlockerEnabled"

    init() {
        loadSavedSettings()
        compileContentRuleList()
    }

    func setAllowHandler(_ handler: @escaping (PopupRequest) -> Void) {
        openAllowedHandler = handler
    }

    func policy(for host: String) -> PopupPolicy {
        let normalized = normalizeHost(host)
        return domainPolicies[normalized] ?? .ask
    }

    func setPolicy(_ policy: PopupPolicy, for host: String) {
        let normalized = normalizeHost(host)
        guard !normalized.isEmpty else { return }
        if policy == .ask {
            domainPolicies.removeValue(forKey: normalized)
        } else {
            domainPolicies[normalized] = policy
        }
        savePolicies()
    }

    func removePolicy(for host: String) {
        domainPolicies.removeValue(forKey: normalizeHost(host))
        savePolicies()
    }

    func clearAllPolicies() {
        domainPolicies.removeAll()
        savePolicies()
    }

    /// Evaluates a popup attempt. Returns `true` if immediately allowed, `false` if blocked or queued for user prompt.
    func handlePopupAttempt(targetURL: URL, sourceHost: String, tabID: UUID) -> Bool {
        let scheme = targetURL.scheme?.lowercased() ?? ""
        if scheme == "about" || scheme == "javascript" || scheme.isEmpty {
            blockedCount += 1
            return false
        }

        let normalizedSource = normalizeHost(sourceHost)
        let targetHost = normalizeHost(targetURL.host ?? "")

        // Check policy on the popup's destination domain (never block the source site itself).
        if !targetHost.isEmpty {
            let targetPolicy = policy(for: targetHost)
            if targetPolicy == .block {
                blockedCount += 1
                return false
            }
            if targetPolicy == .allow {
                return true
            }
            if let cooldownEnd = recentDeniedUntil[targetHost], Date() < cooldownEnd {
                blockedCount += 1
                return false
            }
        }

        // Deduplicate: don't stack repeated prompts for the same popup domain.
        let key = targetHost.isEmpty ? targetURL.absoluteString : targetHost
        if let pending = pendingRequest {
            let pendingKey = normalizeHost(pending.targetURL.host ?? "")
            if pendingKey == key {
                return false
            }
        }
        if queue.contains(where: { normalizeHost($0.targetURL.host ?? "") == key }) || queue.count >= 3 {
            return false
        }

        // Queue an interactive Allow / Deny / Block prompt for the user.
        let request = PopupRequest(targetURL: targetURL, sourceHost: normalizedSource, tabID: tabID)
        if pendingRequest == nil {
            pendingRequest = request
        } else {
            queue.append(request)
        }
        return false
    }

    func resolvePending(action: PopupAction) {
        guard let current = pendingRequest else { return }
        let targetHost = normalizeHost(current.targetURL.host ?? "")

        switch action {
        case .allowOnce:
            openAllowedHandler?(current)
        case .allowAlways:
            if !targetHost.isEmpty {
                setPolicy(.allow, for: targetHost)
            }
            openAllowedHandler?(current)
        case .denyOnce:
            if !targetHost.isEmpty {
                recentDeniedUntil[targetHost] = Date().addingTimeInterval(10)
                queue.removeAll { normalizeHost($0.targetURL.host ?? "") == targetHost }
            }
            blockedCount += 1
        case .blockPopupDomain:
            if !targetHost.isEmpty {
                setPolicy(.block, for: targetHost)
                queue.removeAll { normalizeHost($0.targetURL.host ?? "") == targetHost }
            }
            blockedCount += 1
        }

        if !queue.isEmpty {
            pendingRequest = queue.removeFirst()
        } else {
            pendingRequest = nil
        }
    }

    enum PopupAction {
        case allowOnce
        case allowAlways
        case denyOnce
        case blockPopupDomain
    }

    private func normalizeHost(_ host: String) -> String {
        host.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func loadSavedSettings() {
        var merged: [String: PopupPolicy] = [:]
        if let url = Bundle.main.url(forResource: "default_popup_policies", withExtension: "json"),
           let defaultData = try? Data(contentsOf: url),
           let defaultDecoded = try? JSONDecoder().decode([String: PopupPolicy].self, from: defaultData) {
            merged = defaultDecoded
        }
        if let data = UserDefaults.standard.data(forKey: policiesKey),
           let decoded = try? JSONDecoder().decode([String: PopupPolicy].self, from: data) {
            for (host, policy) in decoded {
                merged[host] = policy
            }
        }
        domainPolicies = merged
        if UserDefaults.standard.object(forKey: contentBlockerKey) != nil {
            contentBlockerEnabled = UserDefaults.standard.bool(forKey: contentBlockerKey)
        }
    }

    private func savePolicies() {
        if let encoded = try? JSONEncoder().encode(domainPolicies) {
            UserDefaults.standard.set(encoded, forKey: policiesKey)
        }
    }

    private func compileContentRuleList() {
        // Blocks common ad/popunder networks matching patterns from Sportsurge scraper
        let rules: [[String: Any]] = [
            [
                "trigger": ["url-filter": ".*(doubleclick\\.net|googlesyndication\\.com|adservice\\.google|popcash|popunder|adexchange|adbid|dobvvamtbskgg|kighxljnaonwr|aclib|gostreameast\\.link|millothetion\\.com).*"],
                "action": ["type": "block"]
            ],
            [
                "trigger": ["url-filter": ".*(ad/visit|visit\\.php|click\\.php|zoneid=|zoneId=|ZONE_ID=|COST_CPC=|CAMPAIGN_ID=).*"],
                "action": ["type": "block"]
            ]
        ]

        guard let data = try? JSONSerialization.data(withJSONObject: rules),
              let jsonString = String(data: data, encoding: .utf8) else { return }

        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "SportsurgeAdBlockRules",
            encodedContentRuleList: jsonString
        ) { [weak self] list, _ in
            Task { @MainActor in
                self?.compiledRuleList = list
            }
        }
    }
}
