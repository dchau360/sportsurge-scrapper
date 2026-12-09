import Foundation

struct BookmarkItem: Identifiable, Codable, Hashable {
    var id = UUID()
    var title: String
    var urlString: String
    var isFavorite: Bool
    var createdAt = Date()
}

@MainActor
final class BookmarkManager: ObservableObject {
    @Published var items: [BookmarkItem] = []

    private let storageKey = "SportsurgeBrowser.Bookmarks"

    var favorites: [BookmarkItem] {
        items.filter(\.isFavorite)
    }

    init() {
        load()
        if items.isEmpty {
            items = [
                BookmarkItem(
                    title: "Sportsurge",
                    urlString: "https://v2.sportsurge.net/",
                    isFavorite: true
                )
            ]
            save()
        }
    }

    func isBookmarked(url: String) -> Bool {
        let norm = normalize(url)
        return items.contains { normalize($0.urlString) == norm }
    }

    func toggleBookmark(title: String, url: String, makeFavorite: Bool = false) {
        let norm = normalize(url)
        if let idx = items.firstIndex(where: { normalize($0.urlString) == norm }) {
            items.remove(at: idx)
        } else {
            let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let display = (cleanTitle.isEmpty || cleanTitle == "New Tab")
                ? (URL(string: url)?.host ?? url)
                : cleanTitle
            items.append(BookmarkItem(title: display, urlString: url, isFavorite: makeFavorite))
        }
        save()
    }

    func addBookmark(title: String, url: String, isFavorite: Bool) {
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else { return }
        let finalURL = trimmedURL.contains("://") ? trimmedURL : "https://\(trimmedURL)"
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let display = cleanTitle.isEmpty ? (URL(string: finalURL)?.host ?? finalURL) : cleanTitle

        let norm = normalize(finalURL)
        if let idx = items.firstIndex(where: { normalize($0.urlString) == norm }) {
            items[idx].title = display
            items[idx].isFavorite = isFavorite
        } else {
            items.append(BookmarkItem(title: display, urlString: finalURL, isFavorite: isFavorite))
        }
        save()
    }

    func toggleFavorite(_ item: BookmarkItem) {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[idx].isFavorite.toggle()
        save()
    }

    func remove(_ item: BookmarkItem) {
        items.removeAll { $0.id == item.id }
        save()
    }

    func remove(at offsets: IndexSet) {
        items.remove(atOffsets: offsets)
        save()
    }

    private func normalize(_ url: String) -> String {
        url.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .lowercased()
    }

    private func load() {
        if let data = UserDefaults.standard.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([BookmarkItem].self, from: data) {
            items = decoded
        }
    }

    private func save() {
        if let encoded = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(encoded, forKey: storageKey)
        }
    }
}
