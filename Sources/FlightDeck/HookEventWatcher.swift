import FleetKit
import Foundation

/// Tails the shared hook-event log and reports each session's `ComposerReadiness`.
///
/// **One watcher for the whole app, not one per tab** — the same shape as
/// `SessionStatusWatcher`, and for the same reason: the log is a single shared file, so a
/// per-tab watcher would re-read it N times per tick. Fan-out happens downstream, keyed by
/// the `session_id` in each record.
///
/// `TailTruncationPolicy.resumeAtEnd` is the policy for a shared append-only log: a shrink
/// means the file was rotated by another writer, and restarting from zero would replay
/// every session's history as if it were new.
///
/// **The first look happens eagerly, in `init`, not on the first scheduled `drain()`.**
/// `SessionReaper` tears sessions down by signal escalation (SIGHUP → SIGTERM → SIGKILL),
/// not a graceful exit, so a dead session's last-logged readiness is frequently `.live`,
/// never `.absent`. Session ids are stable across resume — `session_id` is the same
/// conversation UUID Flight Deck passes as `--session-id` next launch — so replaying that
/// stale `.live` would attach it to the *resumed* tab and read as ready while the new
/// process is still booting, suppressing the `.unknown` → legacy-screen-grammar fallback
/// during exactly the window it exists to cover. Deciding "start at EOF" against the log as
/// it exists at construction, rather than whenever the clock happens to schedule the first
/// `drain()`, is what keeps a backlog already on disk from being mistaken for news: a file
/// that does not exist yet at construction has no backlog to skip either way, so this only
/// changes behavior when a stale log is already there.
@MainActor
final class HookEventWatcher {
    private let url: URL
    private weak var clock: WatchClock?
    private let onChange: ([UUID: ComposerReadiness]) -> Void
    private let onDialog: ([DialogAttribution.Change]) -> Void
    private var attribution = DialogAttribution()

    private var offset: UInt64
    private var hasChosenStart: Bool
    private var readiness: [UUID: ComposerReadiness] = [:]

    // MARK: Dialogs across a relaunch
    //
    // **The one thing this watcher does carry across launches is whose dialog is on screen.**
    // Readiness is safe to forget: the next hook event re-derives it, and replaying a dead
    // process's `.live` is the hazard the type doc describes. A dialog is the opposite. Its
    // `PermissionRequest` fires once, at raise, and nothing re-announces it, while a release
    // swap relaunches the app under a claude (and a background subagent's dialog) that keeps
    // running. Starting at EOF with the attribution in memory only left the relaunched app
    // with a tab reading `waiting` / "permission prompt", no `openPromptCall`, and a phone
    // that could neither show nor answer the dialog ("Skills", 2026-11-02).
    //
    // So the attribution is rebuilt at launch from two sources, neither enough alone:
    // `pending-dialogs.json`, written whenever the pending set changes, covers a dialog raised
    // while the app was running, whose lines rotation may since have deleted; and the log's
    // backlog, replayed through the attribution only (never through readiness), covers one
    // raised, or answered, while the app was down. The backlog is replayed after the file,
    // so a later `PostToolUse` clears what the file left pending.
    //
    // A restored dialog is a claim about a running process the app has not yet looked at, and
    // never more: `PromptService` confirms the call is still unresolved in the transcript, and
    // refuses one whose subagent file predates the tab's current claude process.

    /// `.raised` for every dialog restored at launch, delivered by the first `drain()` rather
    /// than from `init`, which runs while `SessionStore` is still wiring this watcher in.
    private var restoredDialogs: [DialogAttribution.Change]
    /// The pending set as last written to `dialogsURL`, so only a change writes.
    private var persistedDialogs: [UUID: [PendingDialog]]
    private let dialogsURL: URL

    /// How much of the backlog a launch replays into the attribution. The log rotates at
    /// `rotationThreshold` (1 MiB) while the app runs, and a pared line is ~200 bytes, so this
    /// is thousands of events: far more than the gap between a dialog and a relaunch. It bounds
    /// a log that grew while no app was compacting it.
    static let dialogReplayLimit: UInt64 = 1 << 20

    // MARK: Compaction
    //
    // **The log is a pipe, not a history, so compacting it needs no fold.** Nothing ever reads
    // a line twice: the first look starts at the end (see the type doc), and every reader of a
    // line — the readiness fold here and `DialogAttribution` — keeps what it derived in memory.
    // So a line this watcher has read is dead weight, and the whole compaction is: once a
    // drain has caught up and the file is past `rotationThreshold`, rename it aside, read
    // whatever a hook appended in the instant before the rename, and delete it. New lines go
    // to a fresh file, which a writer creates on its next append (`HookEventLine.append`
    // opens with `O_CREAT` per line). Before this the file was never touched and reached
    // 3.5 GB; pared lines are ~200 bytes, so 1 MiB is a few thousand events.
    //
    // **A writer holds the file for microseconds** (open, one `write(2)`, close), so the only
    // line rotation can lose is one whose writer opened the old file before the rename and
    // wrote more than a full tick (500 ms) after it.

    /// Past this size, a caught-up drain rotates the log away.
    let rotationThreshold: UInt64
    /// The file renamed aside, and how far into it this watcher had read. Finished and deleted
    /// on the next drain.
    private var rotated: (url: URL, offset: UInt64)?
    /// The file `offset` is an offset into. A different file at the same path — rotated by
    /// this watcher, or by another instance sharing the directory — is all news, so it is read
    /// from byte 0 rather than treated as a shrink and skipped to its end.
    private var inode: UInt64?

    private var rotatedURL: URL {
        url.deletingLastPathComponent().appendingPathComponent(HookEventLine.fileName + ".rotated")
    }

    private static func fileStat(_ url: URL) -> (inode: UInt64, size: UInt64)? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return (UInt64(info.st_ino), UInt64(info.st_size))
    }

    init(
        directory: URL,
        clock: WatchClock?,
        rotationThreshold: UInt64 = 1 << 20,
        onChange: @escaping ([UUID: ComposerReadiness]) -> Void,
        onDialog: @escaping ([DialogAttribution.Change]) -> Void = { _ in }
    ) {
        let url = directory.appendingPathComponent(HookEventLine.fileName)
        self.url = url
        self.clock = clock
        self.rotationThreshold = rotationThreshold
        self.onChange = onChange
        self.onDialog = onDialog
        // A file left aside by a run that quit mid-rotation is history, which is never read.
        try? FileManager.default.removeItem(
            at: directory.appendingPathComponent(HookEventLine.fileName + ".rotated"))

        // The first look, taken now rather than deferred to the first drain() — see the
        // type doc comment. `hasChosenStart: false` is what makes TailReader treat any
        // backlog already on disk as history and jump straight to its current end; a file
        // that doesn't exist yet returns `hasChosenStart: true` regardless, so later
        // content still arrives from byte 0 once the file is created.
        let firstLook = TailReader.read(
            url: url, offset: 0, hasChosenStart: false, truncation: .resumeAtEnd
        )
        self.offset = firstLook.offset
        self.hasChosenStart = firstLook.hasChosenStart
        self.inode = Self.fileStat(url)?.inode

        let dialogsURL = directory.appendingPathComponent(Self.dialogsFileName)
        self.dialogsURL = dialogsURL
        let saved = Self.loadDialogs(dialogsURL)
        attribution.restore(saved)
        for line in Self.backlog(url, upTo: firstLook.offset, limit: Self.dialogReplayLimit) {
            guard let record = HookEventRecord.decode(line) else { continue }
            _ = attribution.apply(record)
        }
        let restored = attribution.pendingDialogs
        self.restoredDialogs = restored
            .sorted { $0.key.uuidString < $1.key.uuidString }
            .map { .raised($0.key, $0.value) }
        self.persistedDialogs = saved
        persistDialogsIfChanged()
    }

    static let dialogsFileName = "pending-dialogs.json"

    /// Each conversation's queue of raised dialogs, front first (see `DialogAttribution`). A
    /// file from a build that kept one dialog per conversation is read as a queue of one.
    private static func loadDialogs(_ url: URL) -> [UUID: [PendingDialog]] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        let raw: [String: [PendingDialog]]
        if let queues = try? JSONDecoder().decode([String: [PendingDialog]].self, from: data) {
            raw = queues
        } else if let single = try? JSONDecoder().decode([String: PendingDialog].self, from: data) {
            raw = single.mapValues { [$0] }
        } else {
            return [:]
        }
        var dialogs: [UUID: [PendingDialog]] = [:]
        for (key, queue) in raw {
            // The agent id reaches a path in `PromptService`; one that fails validation is
            // dropped here the way `HookEventRecord.decode` drops it from a log line.
            let valid = queue.filter { $0.agentID.map(SubagentID.isValid) ?? true }
            guard let id = UUID(uuidString: key), !valid.isEmpty else { continue }
            dialogs[id] = valid
        }
        return dialogs
    }

    private func persistDialogsIfChanged() {
        let current = attribution.pendingQueues
        guard current != persistedDialogs else { return }
        if current.isEmpty {
            try? FileManager.default.removeItem(at: dialogsURL)
        } else {
            let raw = Dictionary(uniqueKeysWithValues: current.map { ($0.key.uuidString, $0.value) })
            guard let data = try? JSONEncoder().encode(raw),
                  (try? data.write(to: dialogsURL, options: .atomic)) != nil else { return }
        }
        persistedDialogs = current
    }

    /// The complete lines in the last `limit` bytes before `end`. A window that starts
    /// mid-file drops its first, partial line.
    private static func backlog(_ url: URL, upTo end: UInt64, limit: UInt64) -> [String] {
        guard end > 0, let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        let start = end > limit ? end - limit : 0
        guard (try? handle.seek(toOffset: start)) != nil,
              let data = try? handle.read(upToCount: Int(end - start)) else { return [] }
        var lines = String(decoding: data, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        if start > 0, !lines.isEmpty { lines.removeFirst() }
        return lines
    }

    /// Drops a conversation's attributed dialog once `SessionStore` has seen the wait it was
    /// raised for end. The hook log cannot clear one dismissed with Esc (no hook fires), and
    /// without this such an entry would be persisted and restored by every later launch.
    ///
    /// Only the FRONT of the queue: the wait that ended was for the dialog on screen, and any
    /// dialog queued behind it is the next one claude draws. Returns that next dialog.
    @discardableResult
    func forgetDialog(_ sessionID: UUID) -> PendingDialog? {
        let next = attribution.retireFront(sessionID)
        persistDialogsIfChanged()
        return next
    }

    /// Drops one call the Mac has just answered, so the next queued dialog is named at once
    /// rather than after the answered call's tool finishes. Returns the new front.
    @discardableResult
    func resolveDialog(_ sessionID: UUID, callID: String) -> PendingDialog? {
        let next = attribution.resolve(sessionID, callID: callID)
        persistDialogsIfChanged()
        return next
    }

    func start() {
        clock?.add(self) { [weak self] in self?.drain() }
    }

    func stop() {
        clock?.remove(self)
    }

    /// Drops what this watcher remembers about one session, so the next event for it is
    /// reported as news rather than swallowed as unchanged.
    ///
    /// **Without this, the change-only emission in `drain()` below makes a reset one-way, and
    /// the feature switches itself off.** `SessionStore` demotes a tab's readiness when it
    /// loses its status-registry anchor — to `.absent` when a syscall confirms the process it
    /// was following is gone, to `.unknown` otherwise — regardless of what this map last held
    /// for it, `.live` included but not required: a tab whose hook feed never reported
    /// anything, only ever anchored through a registry row, is demoted the same way on that
    /// row's pid dying. Neither agent reliably announces its own death, and the deaths this
    /// demotion exists for are exactly the ones that log no `SessionEnd`, so for a tab this map
    /// DOES hold `.live` for, it is still holding it when the demotion happens. A claude
    /// resumed in that tab reuses the same `session_id` (see the type doc above), so its
    /// `SessionStart` folds to `.live`, compares equal to what is remembered here, and is never
    /// emitted: the store keeps whatever the demotion left it on for the rest of the process's
    /// life — stranded on the legacy screen grammar after a `.unknown`, and refusing every
    /// injection after an `.absent`, which is the worse of the two and the reason this is not
    /// merely a nicety.
    ///
    /// The dedup itself stays — it is what keeps an idle log from re-announcing `.live` into
    /// the store on every tick. Only the store's own demotions punch through it, and they are
    /// the one caller that positively knows this memory is stale.
    func forget(_ sessionID: UUID) {
        readiness.removeValue(forKey: sessionID)
    }

    /// What this watcher currently remembers for a session, or nil if it remembers nothing.
    /// A read, for the suite to assert that a store-side reset and this map cannot disagree.
    func rememberedReadinessForTesting(_ sessionID: UUID) -> ComposerReadiness? {
        readiness[sessionID]
    }

    /// Reads everything appended since the last call. Synchronous, so tests need no
    /// expectations — the seam `TranscriptWatcher.drain()` establishes.
    func drain() {
        var lines: [String] = []

        // The rotated file first: its last lines predate everything in the fresh one.
        if let aside = rotated {
            lines += TailReader.read(
                url: aside.url, offset: aside.offset, hasChosenStart: true, truncation: .resumeAtEnd
            ).lines
            try? FileManager.default.removeItem(at: aside.url)
            rotated = nil
        }

        let current = Self.fileStat(url)
        if hasChosenStart, let known = inode, let current, current.inode != known { offset = 0 }
        let tail = TailReader.read(
            url: url, offset: offset, hasChosenStart: hasChosenStart, truncation: .resumeAtEnd
        )
        offset = tail.offset
        hasChosenStart = tail.hasChosenStart
        if let current { inode = current.inode }
        lines += tail.lines

        // Caught up and past the threshold: set the file aside. Bytes a hook appends between
        // the size check and the rename land past `offset` in the renamed file, which the next
        // drain reads before deleting it.
        if offset >= rotationThreshold, Self.fileStat(url)?.size == offset,
           rename(url.path, rotatedURL.path) == 0 {
            rotated = (rotatedURL, offset)
            offset = 0
            inode = nil
            hasChosenStart = true
        }

        var changes: [UUID: ComposerReadiness] = [:]
        var dialogChanges = restoredDialogs
        restoredDialogs = []
        for line in lines {
            guard let record = HookEventRecord.decode(line) else { continue }
            dialogChanges.append(contentsOf: attribution.apply(record))
            let current = readiness[record.sessionID] ?? .unknown
            let next = ComposerReadiness.applying(record.event, to: current)
            guard next != current else { continue }
            readiness[record.sessionID] = next
            changes[record.sessionID] = next
        }
        // Before the readiness early return: a PermissionRequest never changes readiness.
        if !dialogChanges.isEmpty {
            persistDialogsIfChanged()
            onDialog(dialogChanges)
        }
        guard !changes.isEmpty else { return }
        onChange(changes)
    }
}
