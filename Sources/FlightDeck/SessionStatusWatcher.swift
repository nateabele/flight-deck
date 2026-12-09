import Foundation

/// Polls Claude Code's per-process status registry and reports every live session's
/// status, keyed by the session UUID Flight Deck assigned with `--session-id`.
///
/// One instance per account, and no finer: the registry is a single flat directory *inside a
/// config home*, so a per-session watcher would re-scan the same files N times — but a second
/// login writes its status files into its own `CLAUDE_CONFIG_DIR`, which no other account's
/// watcher will ever look at. An app-wide instance left every tab on a second account with no
/// status at all, silently, since an unwatched registry reads exactly like an idle one.
/// `SessionStore.statusWatchers` owns the per-account map.
///
/// Polling rather than a vnode watch is forced by how `claude` writes the file — a
/// non-atomic in-place `writeFile`, with no create/rename, so a directory watch would
/// never fire on a status change. That same in-place write means a read can land
/// mid-write; see `drain()`.
@MainActor
final class SessionStatusWatcher {
    nonisolated static var defaultRoot: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent(".claude/sessions", isDirectory: true)
    }

    /// `EPERM` means the process exists but belongs to another user — still alive.
    nonisolated static let processIsAlive: (pid_t) -> Bool = { pid in
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    /// When the process now holding `pid` started, in microseconds since the epoch, or nil when
    /// there is none.
    nonisolated static let processStartTime: (pid_t) -> UInt64? = { ProcessTree().startTime(of: $0) }

    private let root: URL
    private let isAlive: (pid_t) -> Bool
    private let startTime: (pid_t) -> UInt64?
    private let onChange: ([pid_t: ClaudeStatusFile.Entry]) -> Void

    /// Last successfully decoded entry per filename. Survives a torn read so a
    /// half-written file does not read as "session gone".
    private var cache: [String: ClaudeStatusFile.Entry] = [:]
    private var mtimes: [String: Date] = [:]
    /// Files whose pid is alive but belongs to a later process than the one that wrote them.
    /// Decided when a file is decoded and kept until it changes or its pid dies, because the
    /// `sysctl` behind `startTime` is too dear to ask per file per tick.
    private var recycled: Set<String> = []

    /// The clock this watcher is registered with, if any. Nil in tests, which call
    /// `drain()` directly.
    private weak var clock: WatchClock?

    init(
        root: URL = SessionStatusWatcher.defaultRoot,
        isAlive: @escaping (pid_t) -> Bool = SessionStatusWatcher.processIsAlive,
        startTime: @escaping (pid_t) -> UInt64? = SessionStatusWatcher.processStartTime,
        clock: WatchClock? = nil,
        onChange: @escaping ([pid_t: ClaudeStatusFile.Entry]) -> Void
    ) {
        self.root = root
        self.isAlive = isAlive
        self.startTime = startTime
        self.clock = clock
        self.onChange = onChange
    }

    /// Registers with the shared clock. This type owns no timer of its own — see
    /// `WatchClock` for why every poll in the app shares one.
    func start() {
        clock?.add(self) { [weak self] in self?.drain() }
    }

    func stop() {
        clock?.remove(self)
    }

    /// Rescans the registry and reports the current map. Synchronous so tests need no
    /// expectations. A missing root is normal (no `claude` has ever run) and reports
    /// an empty map rather than failing.
    func drain() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        var live: [String: ClaudeStatusFile.Entry] = [:]

        for name in names {
            guard let pid = ClaudeStatusFile.pid(fromFileName: name), isAlive(pid) else {
                continue
            }
            let url = root.appendingPathComponent(name)
            // `resourceValues` rather than `attributesOfItem`: the latter builds a
            // dictionary of every attribute the file system can report in order to read
            // one date, and this runs per file per tick for every `claude` on the machine.
            let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate

            // Unchanged since the last look: reuse the decoded entry.
            if let mtime, mtimes[name] == mtime, let cached = cache[name] {
                live[name] = cached
                continue
            }

            if let data = try? Data(contentsOf: url),
               let entry = ClaudeStatusFile.decode(data, expectedPID: pid) {
                cache[name] = entry
                mtimes[name] = mtime
                live[name] = entry
                if wasWrittenByAnEarlierProcess(entry) {
                    recycled.insert(name)
                } else {
                    recycled.remove(name)
                }
            } else if let cached = cache[name] {
                // Torn or momentarily invalid: keep the last good value and re-read
                // next tick. Deliberately does not update `mtimes`.
                live[name] = cached
            }
        }

        // Drop cache for files that vanished, so a closed session stops reporting.
        let present = Set(live.keys)
        cache = cache.filter { present.contains($0.key) }
        mtimes = mtimes.filter { present.contains($0.key) }
        recycled.formIntersection(present)

        // Keyed by pid, not by session: a tab follows its *process*, and two live
        // processes can legitimately hold one conversation once resumes are in play.
        // Collapsing by session id here would hide one of them and would throw away the
        // mapping `ConversationPin` anchors on.
        var byPID: [pid_t: ClaudeStatusFile.Entry] = [:]
        for (name, entry) in live where !recycled.contains(name) { byPID[entry.pid] = entry }
        onChange(byPID)
    }

    /// How far a file's `startedAt` may precede its process's start and still be believed, in
    /// milliseconds: room for a clock stepped back during boot. A genuine file is written after
    /// its process starts (0 to 18 s after, over 130 live sessions), and a recycled one was days
    /// early in every case seen, so nothing real falls near this.
    private static let startTolerance: Double = 60_000

    /// Whether `entry` was left by a process that held its pid before the one that has it now.
    ///
    /// `claude` unlinks its file only on a clean exit, so a crash or a reboot leaves files behind
    /// and macOS hands their pids out again. "The pid is alive" then vouches for a dead session:
    /// it hid a live tab in another account (`SessionStore.applyPendingRegistry`), and it named
    /// the wrong process as a duplicate to kill when the dead session's tab was reopened.
    ///
    /// `startedAt` rather than `procStart`: epoch milliseconds against a formatted string with
    /// no time zone in it. An unknown time on either side believes the file.
    private func wasWrittenByAnEarlierProcess(_ entry: ClaudeStatusFile.Entry) -> Bool {
        guard entry.startedAt > 0, let started = startTime(entry.pid) else { return false }
        return entry.startedAt + Self.startTolerance < Double(started) / 1000
    }
}
