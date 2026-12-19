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

/// The sidebar's Bookmarks row, above New Session.
struct BookmarksSidebarButton: View {
    @ObservedObject var store: SessionStore
    @ObservedObject var service: BookmarkService
    @State private var isHovered = false

    var body: some View {
        let new = service.rows.count(where: \.isNew)
        Button { NotificationCenter.default.post(name: .flightDeckToggleBookmarks, object: nil) } label: {
            HStack(spacing: 6) {
                Image(systemName: "bookmark")
                Text("Bookmarks")
                if new > 0 {
                    Text("\(new) new").fontWeight(.semibold).foregroundStyle(Color.accentColor)
                }
                Spacer()
                // As New Session shows its own, and for its reason (`newSessionLabel`).
                Text("⇧⌘B").foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(.primary.opacity(store.selectedBookmarkID != nil ? 0.12 : isHovered ? 0.07 : 0),
                        in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityIdentifier("bookmarks")
    }
}

/// What the bookmarks card shows: the rows a query leaves and the one highlighted. Outside the
/// view because the panel's key monitor moves the highlight (`OverlayPanel.startKeyMonitor`).
@MainActor
final class BookmarksListModel: ObservableObject {
    @Published var query = "" { didSet { selected = rows.first?.id } }
    @Published private(set) var selected: UUID?
    let service: BookmarkService

    init(service: BookmarkService) { self.service = service }

    var rows: [WireBookmark] { service.rows.filter { $0.matches(query) } }

    /// Fresh each time: yesterday's query would hide today's report.
    func open() { query = "" }

    func move(by step: Int) {
        let rows = rows
        guard !rows.isEmpty else { return }
        let at = rows.firstIndex { $0.id == selected } ?? (step > 0 ? -1 : rows.count)
        selected = rows[min(max(at + step, 0), rows.count - 1)].id
    }

    /// Removing the highlighted row leaves the highlight where it was, on the row that moved up.
    func perform(_ action: BookmarkAction, on id: UUID) {
        let at = rows.firstIndex { $0.id == id }
        service.perform(action, on: id)
        if action == .remove, selected == id, let at {
            let rows = rows
            selected = rows.isEmpty ? nil : rows[min(at, rows.count - 1)].id
        }
    }
}

/// The bookmarks list, in ⌘K's window and ⌘K's card.
final class BookmarksPanel: OverlayPanel {
    private let model: BookmarksListModel

    init(service: BookmarkService, open: @escaping (UUID) -> Void, openSettings: @escaping () -> Void) {
        model = BookmarksListModel(service: service)
        super.init()
        show(BookmarksCard(model: model, service: service,
                           open: { [weak self] id in self?.dismiss(); open(id) },
                           openSettings: { [weak self] in self?.dismiss(); openSettings() }))
    }

    override func willPresent() { model.open() }
    override func moveSelection(by step: Int) { model.move(by: step) }
}

struct BookmarksCard: View {
    @ObservedObject var model: BookmarksListModel
    @ObservedObject var service: BookmarkService
    let open: (UUID) -> Void
    let openSettings: () -> Void

    var body: some View {
        let rows = model.rows
        VStack(spacing: 0) {
            OverlayField(prompt: "Find a bookmark", query: $model.query, identifier: "bookmarks-find") {
                if let id = model.selected { open(id) }
            }
            Divider()
            if rows.isEmpty {
                Text(service.rows.isEmpty
                     ? "No bookmarks yet. Reports, specs and pages that agents make for you appear here."
                     : "No bookmarks match.")
                    .font(OverlayStyle.titleFont.weight(.regular))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(OverlayStyle.inset)
            } else {
                list(rows)
            }
            Divider()
            footer
        }
        .overlayCard(rows: rows.count)
    }

    private func list(_ rows: [WireBookmark]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(rows) { row in
                        BookmarkListRow(row: row, now: Date(), isSelected: model.selected == row.id,
                                        open: { open(row.id) }, perform: { model.perform($0, on: row.id) })
                            .id(row.id)
                    }
                }
            }
            .frame(height: OverlayStyle.listHeight(rows.count))
            .onChange(of: model.selected) { _, id in
                guard let id else { return }
                withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(id, anchor: .center) }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if let removed = service.justRemoved {
                Text("Removed. The file is untouched.")
                Spacer()
                Button("Undo") { service.perform(.restore, on: removed) }
                    .buttonStyle(.link).accessibilityIdentifier("bookmarks-undo")
            } else {
                Text(service.expiryNote)
                Spacer()
                Button("Bookmark Settings…", action: openSettings).buttonStyle(.link)
            }
        }
        .font(.caption).foregroundStyle(.secondary)
        .padding(.horizontal, OverlayStyle.inset)
        .padding(.vertical, 7)
    }
}

/// One bookmark, drawn as `SearchResultRow` draws a result.
private struct BookmarkListRow: View {
    let row: WireBookmark
    let now: Date
    let isSelected: Bool
    let open: () -> Void
    let perform: (BookmarkAction) -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: BookmarkGlyph.symbol(row.files.first ?? ""))
                .font(.system(size: 12))
                .foregroundStyle(isSelected ? .primary : .tertiary)
                .frame(width: 16)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 7) {
                    Text(row.title).font(OverlayStyle.titleFont).lineLimit(1)
                    // Every title is semibold here, as in ⌘K, so weight cannot say "new".
                    if row.isNew {
                        Circle().fill(Color.accentColor).frame(width: 6, height: 6).accessibilityLabel("New")
                    }
                    if row.isKept {
                        Image(systemName: "pin.fill").font(.system(size: 10)).foregroundStyle(.secondary).accessibilityLabel("Kept")
                    }
                }
                detail.font(OverlayStyle.detailFont).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if isHovered || isSelected {
                HStack(spacing: 12) {
                    Button { perform(row.isKept ? .unkeep : .keep) } label: { Image(systemName: row.isKept ? "pin.slash" : "pin") }
                        .help(row.isKept ? "Stop keeping" : "Keep: never falls off")
                    Button { perform(.remove) } label: { Image(systemName: "xmark") }
                        .help("Remove bookmark (the file stays)")
                }
                .font(.system(size: 12)).foregroundStyle(.secondary)
                .frame(maxHeight: .infinity)
            } else {
                Text(row.producedAt, format: .relative(presentation: .numeric, unitsStyle: .narrow))
                    .font(OverlayStyle.dateFont).foregroundStyle(.tertiary)
                    .padding(.top, 3)
            }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, OverlayStyle.inset)
        .padding(.vertical, 6)
        .frame(height: OverlayStyle.rowHeight, alignment: .top)
        .background(isSelected ? OverlayStyle.selection : isHovered ? Color.primary.opacity(0.06) : .clear)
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
