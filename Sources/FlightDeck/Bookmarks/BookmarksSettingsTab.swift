import SwiftUI

/// Settings → Bookmarks: what gets bookmarked, and for how long.
struct BookmarksSettingsTab: View {
    @ObservedObject var preferences: PreferencesStore
    @ObservedObject var sessions: SessionStore
    /// Two weeks of handed-over files, read once per visit; nil while reading.
    @State private var finds: [BookmarkFind]?

    private static let choices: [Int?] = [3, 7, 14, 30, 90, nil]

    var body: some View {
        Form {
            Section {
                patterns("Bookmark files like", \.include, id: "bookmarks-include")
                patterns("Never bookmark", \.exclude, id: "bookmarks-exclude")
            } footer: {
                Text("One pattern per line, or between commas. A pattern with a slash matches the whole path, so ~/Projects/site/** covers one project. Plans written in plan mode are never bookmarked.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Toggle(isOn: binding(\.onlyRepliesToMe)) {
                    Text("Only documents handed to me")
                    Text("Skips files an agent names only when it answers another agent.")
                }
                Picker("Fall off after", selection: binding(\.expiryDays)) {
                    ForEach(choices, id: \.self) { Text($0.map { "\($0) days unopened" } ?? "Never").tag($0) }
                }
            } footer: {
                Text("Opening a document on the Mac or the phone starts the count again. Bookmarks you keep never fall off.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                if let count {
                    Label { Text("**\(count) documents** from the last 14 days match.") } icon: { Image(systemName: "bookmark") }
                } else {
                    HStack { ProgressView().controlSize(.small); Text("Checking the last 14 days…").foregroundStyle(.secondary) }
                }
                if preferences.bookmarks != BookmarkPreferences() {
                    Button("Restore Defaults") { preferences.updateBookmarks { $0 = BookmarkPreferences() } }
                }
            }
        }
        .formStyle(.grouped)
        .task { finds = await sessions.bookmarks?.recentFinds(preferences.bookmarks) ?? [] }
        .onChange(of: preferences.bookmarks) { sessions.bookmarks?.refresh() }
    }

    /// A value set elsewhere (by hand, or an older build's list) still shows as itself.
    private var choices: [Int?] {
        Self.choices.contains(preferences.bookmarks.expiryDays) ? Self.choices : [preferences.bookmarks.expiryDays] + Self.choices
    }

    private var count: Int? {
        guard let finds else { return nil }
        let settings = preferences.bookmarks, rules = BookmarkRules(settings)
        let paths = Set(finds.filter { rules.accepts($0, onlyRepliesToMe: settings.onlyRepliesToMe) }.map(\.path))
        return Set(paths.map { BookmarkIdentity(path: $0).key }).count
    }

    private func patterns(_ title: String, _ field: WritableKeyPath<BookmarkPreferences, String>, id: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
            TextEditor(text: binding(field))
                .font(.callout.monospaced())
                .autocorrectionDisabled()
                .frame(height: 64)
                .accessibilityIdentifier(id)
        }
    }

    private func binding<Value>(_ field: WritableKeyPath<BookmarkPreferences, Value>) -> Binding<Value> {
        Binding(get: { preferences.bookmarks[keyPath: field] },
                set: { value in preferences.updateBookmarks { $0[keyPath: field] = value } })
    }
}
