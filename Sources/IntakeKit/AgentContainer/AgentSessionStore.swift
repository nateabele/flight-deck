import Darwin
import Foundation
import os

/// The session store as turns share it (final review W-2). Turns of one agent, account and
/// project share a store and may overlap (a round's parallel seats, a thread turn beside them),
/// so each turn:
/// - is seeded with the one session it resumes (`seed`), plus the files every session shares;
/// - hands back only the files it changed or made (`merge`), compared by content with its seed,
///   each written into the store under the store's lock, the newer write winning. A session the
///   turn did not touch is never written back, so a turn that ends later can't revert it.
/// The store is pruned when Flight Deck starts (`prune`): sessions no intake names that are older
/// than 30 days, then the oldest over a size cap.
extension AgentSessions {
    static let log = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "AgentSessions")

    /// The session a file belongs to, from its path below `root`: claude's `<id>.jsonl`, codex's
    /// `rollout-<time>-<id>.jsonl` (the id a UUID), grok's `<project>/<id>/…`. Nil for a file every
    /// session shares: grok's per-project prompt history, opencode's one database.
    static func session(of relative: String, under root: Root) -> String? {
        let parts = relative.split(separator: "/").map(String.init)
        guard let name = parts.last else { return nil }
        if root.path.hasPrefix(".claude/") { return name.hasSuffix(".jsonl") ? String(name.dropLast(6)) : nil }
        if root.path.hasPrefix(".codex/") {
            let stem = name.hasSuffix(".jsonl") ? name.dropLast(6) : Substring(name)
            return stem.count > 36 ? String(stem.suffix(36)) : nil
        }
        if root.path.hasPrefix(".grok/") { return parts.count >= 3 ? parts[1] : nil }
        // agy: `<conversation id>.db` and its `-wal` and `-shm`.
        if root.path.hasPrefix(".gemini/") { return name.split(separator: ".").first.map(String.init) }
        return nil
    }

    /// One file found under a root: its path from the home, and its size and modification time.
    struct Found {
        var root: Root
        var relative: String
        var path: String { root.path + "/" + relative }
        var size: Int
        var modified: timespec
    }

    /// Every allowed regular file under `roots` in `home`, following no link at any step.
    static func files(_ roots: [Root], in home: URL) -> [Found] {
        var found: [Found] = []
        for root in roots {
            guard let folder = SafeFiles.openFolder(home.path, then: root.path, create: false) else { continue }
            defer { close(folder) }
            walk(folder, prefix: "", depth: root.depth) { relative, info in
                if root.allows((relative as NSString).lastPathComponent) {
                    found.append(Found(root: root, relative: relative, size: Int(info.st_size), modified: info.st_mtimespec))
                }
            }
        }
        return found
    }

    private static func walk(_ folder: Int32, prefix: String, depth: Int, _ visit: (String, stat) -> Void) {
        guard depth > 0 else { return }
        for entry in SafeFiles.entries(folder) where !entry.hasPrefix(".fd-") {
            var info = stat()
            guard fstatat(folder, entry, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            switch info.st_mode & S_IFMT {
            case S_IFDIR where depth > 1:
                let sub = openat(folder, entry, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard sub >= 0 else { continue }
                walk(sub, prefix: prefix + entry + "/", depth: depth - 1, visit)
                close(sub)
            case S_IFREG where Int(info.st_size) <= fileLimit:
                visit(prefix + entry, info)
            default:
                continue
            }
        }
    }

    /// Seeds a turn's home with the files of `session` (nil: a new session, none) and the files
    /// every session shares. Returns the bytes copied.
    @discardableResult
    public static func seed(_ roots: [Root], session: String?, from store: URL, to seed: URL) -> Int {
        guard (try? FileManager.default.createDirectory(at: seed, withIntermediateDirectories: true)) != nil else { return 0 }
        let lock = StoreLock(store, exclusive: false)
        defer { lock?.release() }
        var total = 0
        for file in files(roots, in: store) {
            let owner = Self.session(of: file.relative, under: file.root)
            guard owner == nil || owner == session, total + file.size <= totalLimit else { continue }
            if copy(file.path, from: store, to: seed, modified: nil) { total += file.size }
        }
        return total
    }

    /// Writes into `store` the files of `out` that differ from `seed` or are new, under the
    /// store's lock. A file the store holds with a later modification time than the turn's is
    /// kept: the newer write wins. Each written file keeps the turn's time. Returns the paths
    /// written, relative to the home.
    @discardableResult
    public static func merge(_ roots: [Root], from out: URL, seed: URL, to store: URL) -> [String] {
        let changed = files(roots, in: out).filter { !same($0.path, out, seed) }
        guard !changed.isEmpty, (try? FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)) != nil,
              let lock = StoreLock(store, exclusive: true) else { return [] }
        defer { lock.release() }
        let stored = Dictionary(files(roots, in: store).map { ($0.path, $0.modified) }, uniquingKeysWith: { a, _ in a })
        var merged: [String] = []
        for file in changed {
            if let current = stored[file.path], (current.tv_sec, current.tv_nsec) > (file.modified.tv_sec, file.modified.tv_nsec) {
                log.notice("kept the store's newer copy of a session file: \(file.path, privacy: .public)")
                continue
            }
            if copy(file.path, from: out, to: store, modified: file.modified) { merged.append(file.path) }
        }
        return merged
    }

    /// Copies `path` (relative to both homes) without following a link; sets its time when given.
    private static func copy(_ path: String, from source: URL, to target: URL, modified: timespec?) -> Bool {
        let parent = (path as NSString).deletingLastPathComponent, name = (path as NSString).lastPathComponent
        guard let from = SafeFiles.openFolder(source.path, then: parent, create: false) else { return false }
        defer { close(from) }
        guard let to = SafeFiles.openFolder(target.path, then: parent, create: true) else { return false }
        defer { close(to) }
        guard SafeFiles.copyFile(from, name, to, name) else { return false }
        if let modified {
            var times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)), modified]
            utimensat(to, name, &times, AT_SYMLINK_NOFOLLOW)
        }
        return true
    }

    /// Whether `path` holds the same bytes in both homes (false when either is missing).
    private static func same(_ path: String, _ a: URL, _ b: URL) -> Bool {
        guard let x = contents(path, in: a), let y = contents(path, in: b) else { return false }
        return x == y
    }

    private static func contents(_ path: String, in home: URL) -> Data? {
        let parent = (path as NSString).deletingLastPathComponent, name = (path as NSString).lastPathComponent
        guard let folder = SafeFiles.openFolder(home.path, then: parent, create: false) else { return nil }
        defer { close(folder) }
        let fd = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, Int(info.st_size) <= fileLimit else { return nil }
        return try? handle.readToEnd() ?? Data()
    }

    // MARK: - Pruning

    /// What a prune removed (`<store>/<session>`), and the line it logged.
    public struct Pruned: Sendable, Equatable {
        public var removed: [String] = []
        public var summary = ""
    }

    /// Every store's roots for pruning: claude's every project folder, codex's and grok's
    /// sessions. OpenCode keeps all its sessions in one database, which is never pruned.
    static func pruneRoots(_ agent: AgentID) -> [Root] {
        switch agent {
        case .claude: [Root(path: ".claude/projects", depth: 2) { $0.hasSuffix(".jsonl") }]
        case .codex, .grok: roots(agent, cwd: "/")
        case .opencode, .gemini: []
        }
    }

    /// Prunes every store under `homesRoot`: first each session older than `maxAge` that
    /// `referenced` does not name (skipped, and said so, when `referenced` is nil: the intakes
    /// could not be read); then, while the stores hold more than `cap` bytes, the oldest sessions,
    /// unreferenced before referenced, never one written in the last day. A session's age is its
    /// newest file's. Files every session shares are never pruned. Logs one line of what it did.
    public static func prune(homesRoot: URL, referenced: Set<String>?, now: Date = Date(), maxAge: TimeInterval = 30 * 86_400,
                             cap: Int = 1 << 30) -> Pruned {
        struct Session { var store: URL; var key: String; var id: String; var files: [String]; var bytes: Int; var newest: Double }
        var sessions: [Session] = []
        var total = 0
        let stores = (try? FileManager.default.contentsOfDirectory(atPath: homesRoot.path)) ?? []
        for name in stores.sorted() {
            guard let agent = name.split(separator: "-").first.flatMap({ AgentID(rawValue: String($0)) }) else { continue }
            let store = homesRoot.appendingPathComponent(name, isDirectory: true)
            var grouped: [String: Session] = [:]
            for file in files(pruneRoots(agent), in: store) {
                total += file.size
                guard let id = session(of: file.relative, under: file.root) else { continue }
                let time = Double(file.modified.tv_sec) + Double(file.modified.tv_nsec) / 1e9
                grouped[id, default: Session(store: store, key: name, id: id, files: [], bytes: 0, newest: 0)].files.append(file.path)
                grouped[id]!.bytes += file.size
                grouped[id]!.newest = max(grouped[id]!.newest, time)
            }
            sessions += grouped.values.sorted { $0.id < $1.id }
        }
        var result = Pruned()
        var aged = 0, capped = 0, freed = 0
        func remove(_ session: Session) {
            guard let lock = StoreLock(session.store, exclusive: true) else { return }
            defer { lock.release() }
            for path in session.files { SafeFiles.removeTree(session.store.appendingPathComponent(path)) }
            result.removed.append(session.key + "/" + session.id)
            freed += session.bytes
            total -= session.bytes
            log.info("removed agent session \(session.key, privacy: .public)/\(session.id, privacy: .public)")
        }
        let age = now.timeIntervalSince1970
        var left: [Session] = []
        for session in sessions {
            if let referenced, !referenced.contains(session.id), age - session.newest > maxAge {
                remove(session); aged += 1
            } else {
                left.append(session)
            }
        }
        let order = left.filter { age - $0.newest > 86_400 }
            .sorted { (referenced?.contains($0.id) ?? true ? 1 : 0, $0.newest) < (referenced?.contains($1.id) ?? true ? 1 : 0, $1.newest) }
        for session in order where total > cap {
            remove(session); capped += 1
        }
        let mb = { (bytes: Int) in String(format: "%.1f MB", Double(bytes) / 1_048_576) }
        var lines: [String] = []
        lines.append(result.removed.isEmpty ? "agent session store: removed nothing"
                     : "agent session store: removed \(result.removed.count) session\(result.removed.count == 1 ? "" : "s") (\(mb(freed))): "
                        + "\(aged) unreferenced and older than \(Int(maxAge / 86_400)) days, \(capped) over the \(mb(cap)) cap")
        lines.append("\(sessions.count - result.removed.count) kept, \(mb(total)) in the stores")
        if referenced == nil { lines.append("skipped the age prune: the intakes' sessions could not be read") }
        if total > cap { lines.append("still over the \(mb(cap)) cap: what is left was written in the last day or is shared") }
        result.summary = lines.joined(separator: "; ")
        log.notice("\(result.summary, privacy: .public)")
        return result
    }

    /// Every session id an intake under `intakes` records, any `…sessionID` key in its JSON files
    /// (threads, seats' runs, the tape, visual jobs). Empty when there is no intakes folder; nil
    /// when it exists but can't be read, so nothing is pruned as unreferenced on a guess.
    public static func referencedSessions(intakes: URL) -> Set<String>? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: intakes.path, isDirectory: &isDir) else { return [] }
        guard isDir.boolValue, let walker = FileManager.default.enumerator(at: intakes, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                                                                         options: [], errorHandler: { _, _ in true }),
              FileManager.default.isReadableFile(atPath: intakes.path) else { return nil }
        let pattern = try! NSRegularExpression(pattern: #""[A-Za-z]*[sS]ession(?:ID|Id)"\s*:\s*"([^"\\]+)""#)
        var ids = Set<String>()
        for case let url as URL in walker where ["json", "jsonl"].contains(url.pathExtension) {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), values.isRegularFile == true,
                  (values.fileSize ?? 0) <= fileLimit, let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                if let range = Range(match.range(at: 1), in: text) { ids.insert(String(text[range])) }
            }
        }
        return ids
    }
}

/// `flock` on the store's `.fd-store.lock`, shared to seed and exclusive to write or prune.
struct StoreLock {
    private let fd: Int32

    init?(_ store: URL, exclusive: Bool) {
        if mkdir(store.path, 0o700) != 0, errno != EEXIST { return nil }
        fd = open(store.appendingPathComponent(".fd-store.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        guard flock(fd, exclusive ? LOCK_EX : LOCK_SH) == 0 else { close(fd); return nil }
    }

    func release() { flock(fd, LOCK_UN); close(fd) }
}

extension AgentContainer {
    /// Prunes the session store once (`AgentSessions.prune`), with the sessions named by the
    /// intakes beside it (`<Flight Deck>/intakes`). Run in the background at startup.
    public func pruneSessions(intakes: URL? = nil) {
        let intakes = intakes ?? homesRoot.deletingLastPathComponent().appendingPathComponent("intakes", isDirectory: true)
        _ = AgentSessions.prune(homesRoot: homesRoot, referenced: AgentSessions.referencedSessions(intakes: intakes))
    }
}
