import FleetKit
import SwiftUI

extension Notification.Name {
    static let flightDeckToggleBookmarks = Notification.Name("flightDeckToggleBookmarks")
    static let flightDeckShowBookmarks = Notification.Name("flightDeckShowBookmarks")
}

/// View ▸ Bookmarks, ⇧⌘B. Constant, like every other `Commands` here (`FlightDeckCommands`).
struct BookmarkCommands: Commands {
    var body: some Commands {
        CommandGroup(after: .sidebar) {
            Button("Bookmarks") { NotificationCenter.default.post(name: .flightDeckToggleBookmarks, object: nil) }
                .keyboardShortcut("b", modifiers: [.command, .shift])
        }
    }
}

/// The sidebar's Bookmarks row, above New Session, and the list it opens.
struct BookmarksSidebarButton: View {
    @ObservedObject var store: SessionStore
    @ObservedObject var service: BookmarkService
    @State private var isOpen = false
    @State private var isHovered = false

    var body: some View {
        let new = service.rows.count(where: \.isNew)
        Button { isOpen.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: "bookmark")
                Text("Bookmarks")
                Spacer()
                if new > 0 {
                    Text("\(new) new").fontWeight(.semibold).foregroundStyle(Color.accentColor)
                } else {
                    Text("⇧⌘B").foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(.primary.opacity(isOpen || store.selectedBookmarkID != nil ? 0.12 : isHovered ? 0.07 : 0),
                        in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityIdentifier("bookmarks")
        .popover(isPresented: $isOpen, arrowEdge: .top) {
            BookmarksList(service: service, open: { id in
                isOpen = false
                store.showBookmark(id)
            }, openSettings: {
                isOpen = false
                PreferencesOpener.open(store.preferences, tab: .bookmarks)
            })
        }
        .onReceive(NotificationCenter.default.publisher(for: .flightDeckToggleBookmarks)) { _ in isOpen.toggle() }
        .onReceive(NotificationCenter.default.publisher(for: .flightDeckShowBookmarks)) { _ in isOpen = true }
    }
}

struct BookmarksList: View {
    @ObservedObject var service: BookmarkService
    let open: (UUID) -> Void
    var openSettings: () -> Void = {}
    @State private var query = ""
    @State private var selected: UUID?
    @FocusState private var isFinding: Bool

    var body: some View {
        let now = Date()
        let shown = service.rows.filter { $0.matches(query) }
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Find a bookmark", text: $query)
                    .textFieldStyle(.plain)
                    .focused($isFinding)
                    .onSubmit { if let id = selected ?? shown.first?.id { open(id) } }
                    .onKeyPress(.downArrow) { move(1, in: shown); return .handled }
                    .onKeyPress(.upArrow) { move(-1, in: shown); return .handled }
                    .accessibilityIdentifier("bookmarks-find")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            Divider()
            if shown.isEmpty {
                Text(service.rows.isEmpty
                     ? "No bookmarks yet. Reports, specs and pages that agents make for you appear here."
                     : "No bookmarks match.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(BookmarkAge.grouped(shown, now: now), id: \.age) { group in
                                Text(group.age.rawValue)
                                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                    .padding(.horizontal, 8).padding(.top, 10).padding(.bottom, 3)
                                ForEach(group.rows) { row in
                                    BookmarkListRow(row: row, now: now, isSelected: selected == row.id,
                                                    open: { open(row.id) }, perform: { service.perform($0, on: row.id) })
                                        .id(row.id)
                                }
                            }
                        }
                        .padding(.horizontal, 6)
                        .padding(.bottom, 6)
                    }
                    .onChange(of: selected) { _, id in if let id { proxy.scrollTo(id) } }
                }
                .frame(maxHeight: 480)
                .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            footer.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 14).padding(.vertical, 8)
        }
        .frame(width: 440)
        .onAppear { isFinding = true }
        .onChange(of: query) { selected = nil }
    }

    @ViewBuilder private var footer: some View {
        HStack {
            if let removed = service.justRemoved {
                Text("Removed. The file is untouched.")
                Spacer()
                Button("Undo") { service.perform(.restore, on: removed) }
                    .buttonStyle(.link).accessibilityIdentifier("bookmarks-undo")
            } else {
                Text(service.expiryNote)
                Spacer()
                Button("Bookmark Settings…", action: openSettings)
                .buttonStyle(.link)
            }
        }
    }

    private func move(_ step: Int, in rows: [WireBookmark]) {
        guard !rows.isEmpty else { return }
        let at = rows.firstIndex { $0.id == selected }
        selected = rows[min(max((at ?? (step > 0 ? -1 : rows.count)) + step, 0), rows.count - 1)].id
    }
}

private struct BookmarkListRow: View {
    let row: WireBookmark
    let now: Date
    let isSelected: Bool
    let open: () -> Void
    let perform: (BookmarkAction) -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: BookmarkGlyph.symbol(row.files.first ?? ""))
                .font(.title3).foregroundStyle(.secondary).frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.title).fontWeight(row.isNew ? .semibold : .regular).lineLimit(1)
                detail.font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if isHovered || isSelected {
                Button { perform(row.isKept ? .unkeep : .keep) } label: { Image(systemName: row.isKept ? "pin.fill" : "pin") }
                    .help(row.isKept ? "Stop keeping" : "Keep: never falls off")
                    .foregroundStyle(row.isKept ? Color.accentColor : .secondary)
                Button { perform(.remove) } label: { Image(systemName: "xmark") }
                    .help("Remove bookmark (the file stays)").foregroundStyle(.secondary)
            } else {
                if row.isKept { Image(systemName: "pin.fill").font(.caption2).foregroundStyle(Color.accentColor) }
                Text(BookmarkAge.stamp(row.producedAt, now: now)).font(.caption).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(.primary.opacity(isHovered || isSelected ? 0.1 : 0), in: RoundedRectangle(cornerRadius: 7))
        .contentShape(Rectangle())
        .onTapGesture(perform: open)
        .onHover { isHovered = $0 }
        .contextMenu {
            Button("Open", action: open)
            Button(row.isKept ? "Stop Keeping" : "Keep") { perform(row.isKept ? .unkeep : .keep) }
            Button("Remove Bookmark") { perform(.remove) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, open)
        .accessibilityAction(named: row.isKept ? "Stop keeping" : "Keep") { perform(row.isKept ? .unkeep : .keep) }
        .accessibilityAction(named: "Remove bookmark") { perform(.remove) }
    }

    private var detail: Text {
        let parts = [row.isSavedCopy ? "Saved copy" : nil, row.projectName, row.sessionTitle.isEmpty ? nil : row.sessionTitle]
        let line = Text(parts.compactMap { $0 }.joined(separator: " · "))
        guard let days = row.daysLeft(now: now) else { return line }
        let left = days <= 1 ? "Falls off today" : "Falls off in \(days) days"
        return Text(left).foregroundStyle(.orange) + Text(" · ") + line
    }
}

enum BookmarkGlyph {
    static func symbol(_ path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "html", "htm": "doc.richtext"
        case "md", "mdx", "markdown", "txt", "rtf": "doc.text"
        case "png", "jpg", "jpeg", "svg": "photo"
        case "csv", "tsv", "xls", "xlsx", "numbers": "tablecells"
        case "ppt", "pptx", "key": "rectangle.on.rectangle"
        default: "doc"
        }
    }
}
