import SwiftUI

struct BookmarksView: View {
    @ObservedObject var bookmarkManager: BookmarkManager
    var onSelectURL: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var newTitle = ""
    @State private var newURL = ""
    @State private var newIsFavorite = true

    var body: some View {
        NavigationStack {
            List {
                Section("Add Bookmark") {
                    TextField("Title (optional)", text: $newTitle)
                    TextField("https://example.com", text: $newURL)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                    Toggle("Add to Favorites Bar", isOn: $newIsFavorite)
                    Button {
                        bookmarkManager.addBookmark(title: newTitle, url: newURL, isFavorite: newIsFavorite)
                        newTitle = ""
                        newURL = ""
                    } label: {
                        Label("Save Bookmark", systemImage: "plus.circle.fill")
                    }
                    .disabled(newURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if !bookmarkManager.favorites.isEmpty {
                    Section("Favorites") {
                        ForEach(bookmarkManager.favorites) { item in
                            bookmarkRow(item)
                        }
                    }
                }

                Section("All Bookmarks (\(bookmarkManager.items.count))") {
                    if bookmarkManager.items.isEmpty {
                        Text("No bookmarks yet. Tap the star in the address bar to save any site.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(bookmarkManager.items) { item in
                            bookmarkRow(item)
                        }
                        .onDelete { offsets in
                            bookmarkManager.remove(at: offsets)
                        }
                    }
                }
            }
            .navigationTitle("Bookmarks & Favorites")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 460)
        #endif
    }

    private func bookmarkRow(_ item: BookmarkItem) -> some View {
        HStack {
            Button {
                onSelectURL(item.urlString)
                dismiss()
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    Text(item.urlString)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .foregroundStyle(.primary)

            Spacer()

            Button {
                bookmarkManager.toggleFavorite(item)
            } label: {
                Image(systemName: item.isFavorite ? "star.fill" : "star")
                    .foregroundStyle(item.isFavorite ? .yellow : .secondary)
            }
            .buttonStyle(.borderless)

            Button(role: .destructive) {
                bookmarkManager.remove(item)
            } label: {
                Image(systemName: "trash")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            .buttonStyle(.borderless)
            .padding(.leading, 6)
        }
    }
}
