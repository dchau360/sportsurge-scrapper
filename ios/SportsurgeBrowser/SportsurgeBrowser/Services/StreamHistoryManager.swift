import Foundation

@MainActor
final class StreamHistoryManager: ObservableObject {
    @Published var recentStreams: [DetectedStream] = []

    private let storageKey = "SportsurgeBrowser.RecentStreams"
    private let maxRecent = 25

    init() {
        load()
    }

    func recordUsed(_ stream: DetectedStream) {
        recentStreams.removeAll { $0.url == stream.url }
        var updated = stream
        updated.detectedAt = Date()
        recentStreams.insert(updated, at: 0)
        if recentStreams.count > maxRecent {
            recentStreams = Array(recentStreams.prefix(maxRecent))
        }
        save()
    }

    func remove(_ stream: DetectedStream) {
        recentStreams.removeAll { $0.id == stream.id || $0.url == stream.url }
        save()
    }

    func remove(at offsets: IndexSet) {
        recentStreams.remove(atOffsets: offsets)
        save()
    }

    func clearAll() {
        recentStreams.removeAll()
        save()
    }

    private func load() {
        if let data = UserDefaults.standard.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([DetectedStream].self, from: data) {
            var seen = Set<URL>()
            let sorted = decoded.sorted { $0.detectedAt > $1.detectedAt }
            recentStreams = sorted.filter { seen.insert($0.url).inserted }
        }
    }

    private func save() {
        if let encoded = try? JSONEncoder().encode(recentStreams) {
            UserDefaults.standard.set(encoded, forKey: storageKey)
        }
    }
}
