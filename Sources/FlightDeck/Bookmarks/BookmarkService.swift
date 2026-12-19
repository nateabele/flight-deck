import AppKit
import FleetKit
import Foundation
import OSLog

/// Keeps the list of documents agents made for the person.
///
/// **It reads replies, not the disk.** A file pattern alone is mostly agents' working files: over
/// 14 days of real transcripts it matched 333 files where agents had handed over 81. So a file is
/// bookmarked when a closing reply names it and it matches the patterns. The replies come from the
/// search index, which every agent's transcripts already reach, so no agent needs its own hook.
@MainActor
final class BookmarkService: ObservableObject {
    @Published private(set) var rows: [WireBookmark] = []
    /// What was removed a moment ago, while the list offers Undo.
    @Published private(set) var justRemoved: UUID?

    private let file: URL
    private let vault: BookmarkVault
    private let preferences: () -> BookmarkPreferences
    private let sessionTitle: (_ conversationID: String) -> String?
    private let publish: ([WireBookmark]) -> Void
    private let now: () -> Date
    private var state: BookmarkFile
    /// What `.remove` took out this run, for `.restore`. Their copies stay until the next launch.
    private var undo: [UUID: Bookmark] = [:]
    private var savedCopies: Set<UUID> = []

    private weak var index: SQLiteSearchIndex?
    private var scanning = false
    private var scanAgain = false
    private var scheduled: Task<Void, Never>?
    private var sweeper: Task<Void, Never>?
    private static let logger = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "bookmarks")

    /// How far back the first scan, and Settings' count, look.
    static let history: TimeInterval = 14 * 86_400

    init(directory: URL, preferences: @escaping () -> BookmarkPreferences,
         sessionTitle: @escaping (String) -> String? = { _ in nil },
         publish: @escaping ([WireBookmark]) -> Void = { _ in }, now: @escaping () -> Date = Date.init) {
        file = directory.appendingPathComponent("bookmarks.json")
        vault = BookmarkVault(root: directory.appendingPathComponent("Bookmarks", isDirectory: true))
        self.preferences = preferences
        self.sessionTitle = sessionTitle
        self.publish = publish
        self.now = now
        state = Self.load(file)
        vault.prune(keeping: Set(state.bookmarks.map(\.id)))
        refresh()
    }

    private static func load(_ file: URL) -> BookmarkFile {
        guard let data = try? Data(contentsOf: file) else { return BookmarkFile() }
        do { return try JSONDecoder().decode(BookmarkFile.self, from: data) } catch {
            // Set aside, never overwritten: the next save would otherwise erase what is kept.
            logger.error("bookmarks.json unreadable, moved aside: \(error, privacy: .public)")
            try? FileManager.default.moveItem(at: file, to: file.appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970))"))
            return BookmarkFile()
        }
    }

    // MARK: Finding

    func start(index: SQLiteSearchIndex) {
        self.index = index
        index.onReplies = { [weak self] in Task { @MainActor in self?.schedule(after: 1.5) } }
        schedule(after: 5)
        sweeper = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3_600))
                self?.sweep()
            }
        }
    }

    /// One scan per burst of replies, not one per reply.
    private func schedule(after seconds: Double) {
        guard scheduled == nil else { return }
        scheduled = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            self?.scheduled = nil
            await self?.scan()
        }
    }

    private func scan() async {
        guard let index else { return }
        guard !scanning else { scanAgain = true; return }
        scanning = true
        let isFirst = state.cursor == 0 && state.bookmarks.isEmpty
        let cursor = state.cursor, date = now(), rules = BookmarkRules(preferences())
        let result = await Task.detached(priority: .utility) { () -> BookmarkScanner.Result? in
            // A rebuilt index numbers its rows afresh, so a cursor past its end means start over.
            guard let last = try? index.lastRow(),
                  let replies = try? index.replies(after: cursor > last ? 0 : cursor, since: date.addingTimeInterval(-Self.history)) else { return nil }
            var result = BookmarkScanner.scan(replies, cursor: cursor > last ? 0 : cursor, extensions: rules.extensions, now: date)
            if !result.isPending { result.cursor = max(result.cursor, last) }
            return result
        }.value
        scanning = false
        if let result {
            await absorb(result.finds, rules: rules, isFirst: isFirst)
            if state.cursor != result.cursor { state.cursor = result.cursor; save() }
            if result.isPending { schedule(after: BookmarkScanner.settle) }
        }
        if scanAgain { scanAgain = false; schedule(after: 1.5) }
    }

    /// Adds what `finds` names. `isFirst`: a first scan reads two weeks of history, and only its
    /// last day is news.
    func absorb(_ finds: [BookmarkFind], rules: BookmarkRules, isFirst: Bool = false) async {
        let preferences = preferences(), date = now()
        let accepted = finds.filter { rules.accepts($0, onlyRepliesToMe: preferences.onlyRepliesToMe) }.sorted { $0.at < $1.at }
        guard !accepted.isEmpty else { return }
        let described = await Task.detached(priority: .utility) {
            accepted.map { ($0, BookmarkIdentity(path: $0.path), BookmarkTitle.of($0.path)) }
        }.value
        var changed = Set<UUID>()
        for (find, identity, title) in described {
            var entry = Bookmark.File(path: find.path, mainPath: identity.mainPath, announced: find.modified)
            let isNews = !isFirst || date.timeIntervalSince(find.at) < 86_400
            if let at = state.bookmarks.firstIndex(where: { $0.key == identity.key }) {
                let old = state.bookmarks[at]
                let known = old.files.first { $0.path == find.path }
                // Named again but not changed: nothing was produced.
                if let announced = known?.announced, find.modified <= announced { continue }
                entry.copied = known?.copied
                guard find.at >= old.producedAt else { continue }
                state.bookmarks[at].files.removeAll { $0.mainPath == entry.mainPath }
                state.bookmarks[at].files.append(entry)
                state.bookmarks[at].files.sort { Self.rank($0.path) < Self.rank($1.path) }
                if state.bookmarks[at].files.first?.path == find.path { state.bookmarks[at].title = title }
                // The same reply naming a second format is one production, not two.
                if find.at > old.producedAt, isNews { state.bookmarks[at].isNew = true }
                state.bookmarks[at].producedAt = find.at
                state.bookmarks[at].conversationID = find.conversationID
                state.bookmarks[at].projectPath = find.projectPath
                state.bookmarks[at].sessionTitle = sessionTitle(find.conversationID) ?? old.sessionTitle
                changed.insert(old.id)
            } else {
                if let removed = state.removed[identity.key], find.modified <= removed { continue }
                state.removed[identity.key] = nil
                let bookmark = Bookmark(
                    id: UUID(), key: identity.key, title: title, files: [entry], projectPath: find.projectPath,
                    conversationID: find.conversationID, sessionTitle: sessionTitle(find.conversationID) ?? "",
                    producedAt: find.at, openedAt: nil,
                    isNew: isNews, isKept: false)
                state.bookmarks.append(bookmark)
                changed.insert(bookmark.id)
            }
        }
        guard !changed.isEmpty else { return }
        await keepCopies(of: changed)
        dropExpired()
        save()
        refresh()
    }

    /// Bookmarks `request.path` because somebody asked (`flightdeck bookmark add`), so no pattern is
    /// consulted and an earlier removal does not count. nil when there is no such file. A file that is
    /// already on the list changes nothing.
    func add(_ request: WireBookmarkRequest, from source: BookmarkSource?, projects: [String]) async -> WireBookmarked? {
        let path = request.path
        let described = await Task.detached(priority: .userInitiated) { () -> (BookmarkIdentity, String, Date)? in
            guard BookmarkPaths.isFile(path), let modified = BookmarkScanner.modificationDate(path) else { return nil }
            return (BookmarkIdentity(path: path), BookmarkTitle.of(path), modified)
        }.value
        guard let (identity, ownTitle, modified) = described else { return nil }
        let title = request.title.flatMap(BookmarkTitle.tidy)
        // `announced`, so a later reply that names the unchanged file is not news.
        let entry = Bookmark.File(path: path, mainPath: identity.mainPath, announced: modified)
        let id: UUID
        if let at = state.bookmarks.firstIndex(where: { $0.key == identity.key }) {
            id = state.bookmarks[at].id
            if state.bookmarks[at].files.contains(where: { $0.path == path || $0.mainPath == identity.mainPath }) {
                return row(id).map { WireBookmarked(bookmark: $0, added: false) }
            }
            // The same report in its other format.
            state.bookmarks[at].files.append(entry)
            state.bookmarks[at].files.sort { Self.rank($0.path) < Self.rank($1.path) }
            if let title { state.bookmarks[at].title = title }
            if request.keep { state.bookmarks[at].isKept = true }
        } else {
            id = UUID()
            state.removed[identity.key] = nil
            state.bookmarks.append(Bookmark(
                id: id, key: identity.key, title: title ?? ownTitle, files: [entry],
                projectPath: identity.project(among: projects), // Lowercase, as the search index keys conversations: in the other case a closed one
                // is not found, and would reopen with the wrong agent and folder.
                conversationID: source?.conversationID.lowercased() ?? "",
                sessionTitle: source?.title ?? "", producedAt: now(), openedAt: nil, isNew: true, isKept: request.keep))
        }
        await keepCopies(of: [id])
        save()
        refresh()
        return row(id).map { WireBookmarked(bookmark: $0, added: true) }
    }

    private func row(_ id: UUID) -> WireBookmark? { rows.first { $0.id == id } }

    /// What opens first: the page made to be looked at, then the text.
    private static func rank(_ path: String) -> Int {
        ["html", "htm", "pdf"].contains((path as NSString).pathExtension.lowercased()) ? 0 : 1
    }

    private func keepCopies(of ids: Set<UUID>) async {
        let vault = vault
        let wanted = state.bookmarks.filter { ids.contains($0.id) }
        let copied = await Task.detached(priority: .utility) { () -> [(UUID, String, Date)] in
            wanted.flatMap { bookmark in
                bookmark.files.compactMap { file in
                    guard let source = [file.path, file.mainPath].first(where: BookmarkPaths.isFile),
                          let modified = BookmarkScanner.modificationDate(source), modified != file.copied else { return nil }
                    do { try vault.save(source, as: bookmark.id) } catch {
                        Self.logger.error("copy failed: \(error, privacy: .public)")
                        return nil
                    }
                    return (bookmark.id, file.path, modified)
                }
            }
        }.value
        for (id, path, modified) in copied {
            guard let at = state.bookmarks.firstIndex(where: { $0.id == id }),
                  let f = state.bookmarks[at].files.firstIndex(where: { $0.path == path }) else { continue }
            state.bookmarks[at].files[f].copied = modified
        }
    }

    // MARK: The list

    func perform(_ action: BookmarkAction, on id: UUID) {
        if action == .restore {
            guard let bookmark = undo.removeValue(forKey: id) else { return }
            justRemoved = nil
            state.removed[bookmark.key] = nil
            state.bookmarks.removeAll { $0.key == bookmark.key }
            state.bookmarks.append(bookmark)
        } else {
            guard let at = state.bookmarks.firstIndex(where: { $0.id == id }) else { return }
            switch action {
            case .opened:
                state.bookmarks[at].isNew = false
                state.bookmarks[at].openedAt = now()
            case .keep: state.bookmarks[at].isKept = true
            case .unkeep:
                state.bookmarks[at].isKept = false
                // Counts from now: un-keeping an old one must not delete it on the spot.
                state.bookmarks[at].openedAt = now()
            case .remove:
                let bookmark = state.bookmarks.remove(at: at)
                state.removed[bookmark.key] = now()
                undo[id] = bookmark
                offerUndo(id)
            case .restore: break
            }
        }
        save()
        refresh()
    }

    private func offerUndo(_ id: UUID) {
        justRemoved = id
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            if self?.justRemoved == id { self?.justRemoved = nil }
        }
    }

    /// Ages the list and refreshes the copies of files edited since.
    func sweep() {
        Task {
            await keepCopies(of: Set(state.bookmarks.map(\.id)))
            dropExpired()
            save()
            refresh()
        }
    }

    private func dropExpired() {
        let days = preferences().expiryDays, date = now()
        for bookmark in state.bookmarks where (bookmark.expires(after: days) ?? .distantFuture) <= date {
            state.removed[bookmark.key] = date
            state.bookmarks.removeAll { $0.id == bookmark.id }
        }
        state.removed = state.removed.filter { date.timeIntervalSince($0.value) < 180 * 86_400 }
        vault.prune(keeping: Set(state.bookmarks.map(\.id)).union(undo.keys))
    }

    func refresh() {
        let days = preferences().expiryDays
        savedCopies = Set(state.bookmarks.filter { b in !b.files.contains { Self.original($0) != nil } }.map(\.id))
        let next = state.bookmarks.sorted { $0.producedAt > $1.producedAt }.map { b in
            WireBookmark(
                id: b.id, title: b.title, files: b.files.map(\.path),
                projectName: (b.projectPath as NSString).lastPathComponent, projectPath: b.projectPath,
                sessionTitle: sessionTitle(b.conversationID) ?? b.sessionTitle, conversationID: b.conversationID,
                producedAt: b.producedAt, isNew: b.isNew, isKept: b.isKept,
                expiresAt: b.expires(after: days), isSavedCopy: savedCopies.contains(b.id))
        }
        guard next != rows else { return }
        rows = next
        publish(next)
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(state).write(to: file, options: .atomic)
        } catch { Self.logger.error("bookmarks.json not saved: \(error, privacy: .public)") }
    }

    /// The list's one-line rule, as Settings has it now.
    var expiryNote: String {
        preferences().expiryDays.map { "Unopened for \($0) days falls off" } ?? "Bookmarks never fall off"
    }

    // MARK: Reading

    struct Location: Equatable {
        let url: URL
        let isSavedCopy: Bool
        /// What an HTML page may load files from.
        let scope: URL
    }

    /// Where `name` (one of the bookmark's files; nil for the first) can be read now: where it was
    /// written, where a merge put it, or the kept copy.
    func location(of id: UUID, file name: String? = nil) -> Location? {
        guard let bookmark = state.bookmarks.first(where: { $0.id == id }) ?? undo[id],
              let file = name.flatMap({ n in bookmark.files.first { $0.path == n } }) ?? bookmark.files.first else { return nil }
        if let path = Self.original(file) {
            let url = URL(fileURLWithPath: path)
            let scope = BookmarkIdentity(path: path).checkout.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? url.deletingLastPathComponent()
            return Location(url: url, isSavedCopy: false, scope: scope)
        }
        let copy = vault.copy(of: file.path, in: id)
        return BookmarkPaths.isFile(copy.path) ? Location(url: copy, isSavedCopy: true, scope: vault.folder(id)) : nil
    }

    private static func original(_ file: Bookmark.File) -> String? {
        [file.path, file.mainPath].first(where: BookmarkPaths.isFile)
    }

    /// A phone's read. `path` nil or one of the bookmark's own files is the document; anything
    /// else is a file it links, read against its folder exactly as `file.read` would.
    func read(_ id: UUID, path: String?, offset: Int64, limit: Int, maxPixel: Int?) async -> Result<WireFileChunk, TimelineErrorCode> {
        guard let bookmark = state.bookmarks.first(where: { $0.id == id }) ?? undo[id] else { return .failure("unknown_bookmark") }
        guard let location = location(of: id, file: path) else { return .failure("not_found") }
        let isOwn = path == nil || bookmark.files.contains { $0.path == path }
        let folder = location.url.deletingLastPathComponent().path
        return await Task.detached(priority: .userInitiated) {
            guard let url = isOwn ? location.url : FileReadService.resolve(path ?? "", bases: [folder]) else { return .failure("not_found") }
            if let maxPixel { return FileReadService.image(at: url, maxPixel: maxPixel) }
            return FileReadService.bytes(at: url, offset: offset, limit: limit)
        }.value
    }

    // MARK: Settings

    /// Every document named in a closing reply in the last two weeks, for Settings to try patterns
    /// against. Slow (it reads transcripts), so the pane takes it once and filters it as you type.
    func recentFinds(_ preferences: BookmarkPreferences) async -> [BookmarkFind] {
        guard let index else { return [] }
        let date = now(), extensions = BookmarkRules(preferences).extensions
        return await Task.detached(priority: .userInitiated) {
            let replies = (try? index.replies(after: 0, since: date.addingTimeInterval(-Self.history))) ?? []
            return BookmarkScanner.scan(replies, cursor: 0, extensions: extensions, now: date).finds
        }.value
    }
}

/// The person's own default browser, by name and for opening: never a browser named in code.
@MainActor
enum DefaultBrowser {
    static var application: URL? { URL(string: "https://example.com").flatMap { NSWorkspace.shared.urlForApplication(toOpen: $0) } }

    /// What opens `file` outside Flight Deck: the default browser for a page (the default app for
    /// `.html` is often an editor), the file's own default app for anything else.
    static func opener(for file: URL) -> URL? {
        ["html", "htm"].contains(file.pathExtension.lowercased()) ? application : NSWorkspace.shared.urlForApplication(toOpen: file)
    }

    static func name(of application: URL) -> String {
        let name = FileManager.default.displayName(atPath: application.path)
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }

    static func open(_ file: URL) {
        guard let application = opener(for: file) else { NSWorkspace.shared.activateFileViewerSelecting([file]); return }
        NSWorkspace.shared.open([file], withApplicationAt: application, configuration: NSWorkspace.OpenConfiguration())
    }
}
