import Foundation
import IntakeKit

/// grok's runtime: one `GrokSessionWatcher` per attached conversation, shared by every tab on
/// it — `ClaudeRuntime`'s shape, because grok's state is per-session files, not a per-account
/// server.
@MainActor
final class GrokRuntime: AgentRuntime {
    private struct Source {
        let subscribers: SubscriberList
        let watcher: GrokSessionWatcher?
    }

    private var sources: [UUID: Source] = [:]
    private let clock: WatchClock?
    /// Where a session's text goes for ⌘K, and which project and directory it is filed under:
    /// `ClaudeRuntime`'s three closures, keyed by conversation and re-read on every batch for the
    /// same reasons (the index is wired in late; a tab can move project or into a worktree).
    private let searchIndex: () -> SearchIndex?
    private let projectPath: (UUID) -> String?
    private let workingDirectory: (UUID) -> String?
    /// The processes a conversation's tab owns (its daemon and its shell), whose descendants are
    /// the tab's grok. Keyed by conversation, like the closures above, and re-read on every pass:
    /// `GeminiRuntime`'s `roots`.
    private let roots: (UUID) -> [pid_t]
    private let inspector: ProcessInspecting

    init(clock: WatchClock? = nil,
         searchIndex: @escaping () -> SearchIndex? = { nil },
         projectPath: @escaping (UUID) -> String? = { _ in nil },
         workingDirectory: @escaping (UUID) -> String? = { _ in nil },
         roots: @escaping (UUID) -> [pid_t] = { _ in [] },
         inspector: ProcessInspecting = ProcessTree()) {
        self.roots = roots
        self.inspector = inspector
        self.clock = clock
        self.searchIndex = searchIndex
        self.projectPath = projectPath
        self.workingDirectory = workingDirectory
    }

    func attach(
        _ binding: AgentBinding, for tab: UUID, onEvent: @escaping (AgentEvent) -> Void
    ) -> AttachmentToken {
        let id = binding.conversationID
        let token = AttachmentToken(conversationID: id, tab: tab)
        if let existing = sources[id] {
            existing.subscribers.add(token, onEvent)
            return token
        }
        let subscribers = SubscriberList()
        subscribers.add(token, onEvent)
        let watcher = binding.transcriptURL.map {
            GrokSessionWatcher(transcript: $0, conversationID: id, clock: clock,
                               roots: { [weak self] in self?.roots(id) ?? [] }, inspector: inspector,
                               onEvent: { subscribers.emit($0) },
                               // Passed unconditionally, for `ClaudeRuntime.attach`'s reason: a
                               // session attached before search is wired would otherwise never
                               // become searchable. The cost is nil here — `GrokScan` already
                               // decodes every `updates.jsonl` line for question signals.
                               onMessages: { [weak self] url, messages in
                                   self?.index(messages, from: url, conversationID: id)
                               })
        }
        sources[id] = Source(subscribers: subscribers, watcher: watcher)
        watcher?.start()
        return token
    }

    func detach(_ token: AttachmentToken) {
        guard let source = sources[token.conversationID] else { return }
        source.subscribers.remove(token)
        guard source.subscribers.isEmpty else { return }
        source.watcher?.stop()
        sources[token.conversationID] = nil
    }

    private func index(_ messages: [IndexedMessage], from url: URL, conversationID id: UUID) {
        guard let index = searchIndex(), let path = projectPath(id),
              let workingDirectory = workingDirectory(id)
        else { return }
        let ref = TranscriptRef(
            url: url, projectPath: path, accountHome: AgentID.grok.builtInHome,
            workingDirectory: workingDirectory, conversationID: id.uuidString.lowercased(),
            // nil: a tab is an interactive TUI session, never the headless kind the backfill
            // marks automated.
            agent: .grok, provenance: nil, indexedName: nil, modified: Date()
        )
        // `offset: nil` — see `SearchIndex.ingest`. This watcher starts a pre-existing file at
        // its end, so its position is never the backfill's resume point.
        try? index.ingest(messages, for: ref, offset: nil)
    }

    /// Test seam mirroring `ClaudeRuntime.drainForTesting()`.
    func drainForTesting() {
        for source in sources.values { source.watcher?.drain() }
    }
}

/// Tails one grok session's `events.jsonl` and `updates.jsonl`, and watches its
/// `summary.json`, folding them into `AgentEvent`s. See `GrokStatusFold` for why these files
/// and not a hook.
///
/// Threading and scheduling mirror `CodexRolloutWatcher`: the reads run off the main actor on
/// the shared `WatchClock`, and only the fold hops back.
@MainActor
final class GrokSessionWatcher {
    private var directory: URL
    private let sessionsRoot: URL
    private let conversationID: UUID
    private let onEvent: (AgentEvent) -> Void
    /// The prompts and replies this pass read, with the file they came from (the directory can
    /// move from the computed guess to where grok really wrote it; see `GrokScan.read`).
    private let onMessages: (URL, [IndexedMessage]) -> Void
    private weak var clock: WatchClock?

    private var events = TailCursor()
    private var updates = TailCursor()
    private var summaryStamp: Date?
    private var registryStamp: Date?
    private var children: [String: GrokScan.Child] = [:]
    private var finishedChildren: Set<String> = []
    /// Whether grok's process registry last listed this session. nil until first read.
    private var registered: Bool?
    private var fold = GrokStatusFold()
    private var reported: SessionActivity?
    private var reportedSubagents: Int?
    private var announcedLive = false
    private var lastManualTitle: String?
    private var isPolling = false
    /// The pid grok's registry last listed this session under: the tab's process when no tree
    /// walk can name it (a tab restored with no live surface, a test).
    private var pid: pid_t?
    private var successor: UUID?
    /// This tab's processes' registry rows, as the registry last read them.
    private var ownedRows: [GrokSessionFiles.RegistryEntry] = []
    private let roots: () -> [pid_t]
    private let inspector: ProcessInspecting

    init(transcript: URL, conversationID: UUID, clock: WatchClock? = nil,
         roots: @escaping () -> [pid_t] = { [] }, inspector: ProcessInspecting = ProcessTree(),
         onEvent: @escaping (AgentEvent) -> Void,
         onMessages: @escaping (URL, [IndexedMessage]) -> Void = { _, _ in }) {
        self.onMessages = onMessages
        self.roots = roots
        self.inspector = inspector
        directory = transcript.deletingLastPathComponent()
        sessionsRoot = GrokSessionFiles.sessionsRoot(ofTranscript: transcript)
        self.conversationID = conversationID
        self.clock = clock
        self.onEvent = onEvent
    }

    func start() { clock?.add(self) { [weak self] in self?.poll() } }
    func stop() { clock?.remove(self) }

    private func poll() {
        guard !isPolling else { return }
        isPolling = true
        let input = scanInput()
        Task { [weak self] in
            let scan = await Task.detached(priority: .utility) { GrokScan.read(input) }.value
            guard let self else { return }
            self.apply(scan)
            self.isPolling = false
        }
    }

    /// Synchronous pass, so tests need no clock.
    func drain() { apply(GrokScan.read(scanInput())) }

    private func scanInput() -> GrokScan.Input {
        GrokScan.Input(directory: directory, sessionsRoot: sessionsRoot, conversationID: conversationID,
                       events: events, updates: updates, summaryStamp: summaryStamp,
                       registryStamp: registryStamp, children: children,
                       finishedChildren: finishedChildren, roots: roots(), inspector: inspector, pid: pid,
                       ownedRows: ownedRows)
    }

    private func apply(_ scan: GrokScan) {
        directory = scan.directory
        events = scan.events
        updates = scan.updates
        summaryStamp = scan.summaryStamp
        registryStamp = scan.registryStamp
        children = scan.children
        finishedChildren = scan.finishedChildren
        pid = scan.pid
        ownedRows = scan.ownedRows

        // grok's process registry (`active_sessions.json`) lists a session from launch to exit
        // (probed, SIGHUP included), so it is the liveness signal for a session that has not
        // written a turn yet — a fresh `grok -s` writes NO events line until its first prompt
        // (verified live), and a tab with no status is one the phone will not type into.
        if let listed = scan.registered, listed != registered {
            let wasListed = registered == true
            registered = listed
            if listed, !announcedLive {
                announcedLive = true
                onEvent(.lifecycle(.live))
            } else if !listed, wasListed {
                // The TUI exited and the tab is back at its shell: nothing to type into.
                announcedLive = false
                // The store drops the status of a tab whose grok is gone; forgetting what was
                // reported is what lets a relaunch in the same tab report idle again.
                reported = nil
                onEvent(.lifecycle(.absent))
            }
        }
        // Any line at all is grok up and writing: the analogue of codex's first rollout line
        // (`CodexRolloutWatcher.apply`), and the same gate — a file that predates the watcher
        // is read from its end, so a restored session stays `.unknown` until grok writes.
        //
        // **Not after the registry has dropped it.** grok writes its last lines as it quits, in the
        // same poll that sees it leave the registry; reading those as "up and writing" brought a
        // quit tab straight back to idle (measured live, 2026-11-04). A relaunch re-registers.
        let exited = registered == false
        if scan.sawLines && !announcedLive && !exited {
            announcedLive = true
            onEvent(.lifecycle(.live))
        }
        for step in scan.steps {
            var discrete: [AgentEvent] = []
            switch step {
            case .event(let type, let outcome): discrete = fold.apply(eventType: type, outcome: outcome)
            case .question(let signal): fold.apply(signal)
            case .signals(let signals): discrete = [.outputSignals(signals)]
            case .childPermissions(let count): fold.apply(childPermissions: count)
            }
            // `waiting` is held back until the whole pass is folded. An auto-allowed tool writes
            // its `permission_requested` / `permission_resolved` pair in the same millisecond, so
            // a pass reads both and a per-line report would announce a card that was never up:
            // the phone would notify, and `send --wait` (which ends on `waiting`) would return
            // mid-turn. A real card is still unresolved when the pass ends, and is reported then.
            if fold.activity != .waiting, !exited { report() }
            discrete.forEach(onEvent)
        }
        if (announcedLive || !scan.steps.isEmpty) && !exited { report() }
        reportSubagentCount(scan.children.count)
        if !scan.messages.isEmpty {
            onMessages(scan.directory.appendingPathComponent(GrokSessionFiles.transcriptName), scan.messages)
        }
        if let summary = scan.summary, summary.isManual, summary.title != lastManualTitle {
            lastManualTitle = summary.title
            onEvent(.title(summary.title))
        }
        // Last: the store answers by detaching this watcher. See `GrokSessionFiles.successor`.
        if let moved = scan.successor, moved != successor {
            successor = moved
            onEvent(.rebound(AgentBinding(conversationID: moved, transcriptURL: transcript(of: moved))))
        }
    }

    /// Where the session grok moved to keeps its files: beside this one's, unless it is already
    /// on disk elsewhere.
    private func transcript(of id: UUID) -> URL {
        let directory = GrokSessionFiles.existingSessionDirectory(root: sessionsRoot, conversationID: id)
            ?? self.directory.deletingLastPathComponent()
                .appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
        return directory.appendingPathComponent(GrokSessionFiles.transcriptName)
    }

    /// The running subagents (`scan.children` holds only those), on change only. Their permission
    /// cards are `GrokSubagents`' business; this is the count the sidebar and the phone show.
    private func reportSubagentCount(_ count: Int) {
        guard count != (reportedSubagents ?? 0) else { return }
        reportedSubagents = count
        onEvent(.subagentCount(count))
    }

    /// Activity is reported on change only, idle included: the first line after attach
    /// settles a status for a tab that had none.
    private func report() {
        let now = fold.activity
        guard now != reported else { return }
        reported = now
        onEvent(.activity(now))
    }
}

/// Where one tailed file has been read to. `TailReader`'s two fields, as a value.
struct TailCursor: Sendable, Equatable {
    var offset: UInt64 = 0
    var hasChosenStart = false
}

/// One look at a grok session's files. Pure and `Sendable`, for `CodexScan`'s reason.
struct GrokScan: Sendable {
    struct Input: Sendable {
        let directory: URL
        let sessionsRoot: URL
        let conversationID: UUID
        let events: TailCursor
        let updates: TailCursor
        let summaryStamp: Date?
        var registryStamp: Date? = nil
        var children: [String: Child] = [:]
        var finishedChildren: Set<String> = []
        /// The tab's process roots and the pid the registry last listed this session under: the
        /// processes whose registry rows are this tab's own.
        var roots: [pid_t] = []
        var inspector: ProcessInspecting = ProcessTree()
        var pid: pid_t? = nil
        /// The owned rows the previous read found, for a poll whose registry did not change.
        var ownedRows: [GrokSessionFiles.RegistryEntry] = []
    }

    /// One running subagent, as the last poll left it. Its `events.jsonl` is re-read only when
    /// its modification date moves.
    struct Child: Sendable, Equatable {
        var directory: URL?
        var stamp: Date?
        var holdsPermission = false
    }

    /// One state-bearing line, in file order within each file — events first, then updates.
    /// The two files are written by one process within milliseconds of each other; nothing
    /// here depends on their relative order beyond one poll.
    enum Step: Sendable, Equatable {
        case event(type: String, outcome: String?)
        case question(GrokStatusFold.QuestionSignal)
        case signals([AgentOutputSignal])
        /// How many running subagents hold a permission card (`GrokSubagents`). Emitted on every
        /// poll of a session that has a `subagents/` directory, last, so it reflects this poll.
        case childPermissions(Int)
    }

    var directory: URL
    var events: TailCursor
    var updates: TailCursor
    var summaryStamp: Date?
    var summary: GrokSessionFiles.Summary?
    var registryStamp: Date?
    /// Whether `active_sessions.json` lists this session; nil when the file did not change.
    var registered: Bool?
    var pid: pid_t?
    /// The session this tab's grok moved to, when the registry or the session files say it has.
    var successor: UUID?
    var ownedRows: [GrokSessionFiles.RegistryEntry] = []
    var children: [String: Child] = [:]
    var finishedChildren: Set<String> = []
    var steps: [Step] = []
    var sawLines = false
    /// `updates.jsonl`'s new prompts and replies, by `GrokSearchCorpus`'s rule — so a live row is
    /// the row the backfill would write for the same line.
    var messages: [IndexedMessage] = []

    /// When grok last wrote session `id`'s event or update log, or nil when it has none. Looked
    /// for beside the tab's own session first, as `GrokSessionWatcher.transcript(of:)` does.
    static func lastWrite(of id: String, in siblings: URL, root: URL) -> Date? {
        func stamp(_ directory: URL) -> Date? {
            [GrokSessionFiles.eventsName, GrokSessionFiles.transcriptName].compactMap {
                (try? directory.appendingPathComponent($0).resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate
            }.max()
        }
        if let here = stamp(siblings.appendingPathComponent(id, isDirectory: true)) { return here }
        guard let uuid = UUID(uuidString: id),
              let found = GrokSessionFiles.existingSessionDirectory(root: root, conversationID: uuid)
        else { return nil }
        return stamp(found)
    }

    static func read(_ input: Input) -> GrokScan {
        var directory = input.directory
        let eventsURL = { directory.appendingPathComponent(GrokSessionFiles.eventsName) }
        // The computed directory is a guess made before grok ran (see `GrokSessionFiles`).
        // Until anything has been read, a session found elsewhere under `sessions/` wins.
        if !input.events.hasChosenStart || input.events.offset == 0,
           !FileManager.default.fileExists(atPath: eventsURL().path),
           let found = GrokSessionFiles.existingSessionDirectory(
               root: input.sessionsRoot, conversationID: input.conversationID) {
            directory = found
        }

        var scan = GrokScan(directory: directory, events: input.events, updates: input.updates,
                            summaryStamp: input.summaryStamp, registryStamp: input.registryStamp)
        scan.pid = input.pid
        scan.finishedChildren = input.finishedChildren
        scan.ownedRows = input.ownedRows

        let registry = GrokSessionFiles.registryURL(sessionsRoot: input.sessionsRoot)
        let registryStamp = (try? registry.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate
        if registryStamp != input.registryStamp {
            scan.registryStamp = registryStamp
            let data = (try? Data(contentsOf: registry)) ?? Data("[]".utf8)
            scan.registered = GrokSessionFiles.isRegistered(input.conversationID, registryData: data)
            let entries = GrokSessionFiles.registryEntries(fromData: data)
            let id = input.conversationID.uuidString.lowercased()
            scan.pid = entries.first { $0.sessionID == id }?.pid ?? input.pid
            var owned = Set(input.roots.filter { $0 > 0 }.flatMap { [$0] + input.inspector.descendants(of: $0).map(\.pid) })
            if let pid = scan.pid { owned.insert(pid) }
            scan.ownedRows = entries.filter { owned.contains($0.pid) }
        }
        // Every poll while the process holds more than one session, not only when the registry
        // moves: a `/resume` back to a listed session moves nothing there. See `successor`.
        if scan.registryStamp != input.registryStamp || scan.ownedRows.count > 1 {
            let siblings = directory.deletingLastPathComponent()
            scan.successor = GrokSessionFiles.successor(
                of: input.conversationID, among: scan.ownedRows, ownedPIDs: Set(scan.ownedRows.map(\.pid)),
                lastWrite: { id in Self.lastWrite(of: id, in: siblings, root: input.sessionsRoot) })
        }

        let eventTail = TailReader.read(url: eventsURL(), offset: input.events.offset,
                                        hasChosenStart: input.events.hasChosenStart)
        scan.events = TailCursor(offset: eventTail.offset, hasChosenStart: eventTail.hasChosenStart)
        for line in eventTail.lines {
            guard let record = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let type = record["type"] as? String else { continue }
            scan.steps.append(.event(type: type, outcome: record["outcome"] as? String))
        }

        let updateTail = TailReader.read(url: directory.appendingPathComponent(GrokSessionFiles.transcriptName),
                                         offset: input.updates.offset, hasChosenStart: input.updates.hasChosenStart)
        scan.updates = TailCursor(offset: updateTail.offset, hasChosenStart: updateTail.hasChosenStart)
        let corpus = GrokSearchCorpus()
        let name = input.conversationID.uuidString.lowercased()
        for (line, offset) in zip(updateTail.lines, updateTail.lineOffsets) {
            scan.messages += corpus.indexedMessages(inLine: line, conversationID: name, at: Int(offset))
        }
        for line in updateTail.lines {
            guard let record = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            else { continue }
            if let signal = GrokStatusFold.questionSignal(inUpdateRecord: record) {
                scan.steps.append(.question(signal))
            }
            let signals = AgentOutputScan.signals(line: line, record: record)
            if !signals.isEmpty { scan.steps.append(.signals(signals)) }
        }
        scan.sawLines = !eventTail.lines.isEmpty || !updateTail.lines.isEmpty

        // Subagents' cards, which only their own files mark (see `GrokSubagents`). One directory
        // listing per poll, and only for a session that has ever spawned one.
        let subagents = directory.appendingPathComponent(GrokSubagents.directoryName, isDirectory: true)
        if FileManager.default.fileExists(atPath: subagents.path) {
            let listing = GrokSubagents.children(ofSessionDirectory: directory, skipping: input.finishedChildren)
            scan.finishedChildren.formUnion(listing.finished)
            for id in listing.running {
                var child = input.children[id] ?? Child()
                if child.directory == nil {
                    child.directory = GrokSubagents.childDirectory(id, sessionsRoot: input.sessionsRoot)
                }
                if let dir = child.directory {
                    let events = dir.appendingPathComponent(GrokSessionFiles.eventsName)
                    let stamp = (try? events.resourceValues(forKeys: [.contentModificationDateKey]))?
                        .contentModificationDate
                    if stamp != child.stamp {
                        child.stamp = stamp
                        child.holdsPermission = (try? Data(contentsOf: events))
                            .map(GrokSubagents.holdsPermission(eventsData:)) ?? false
                    }
                }
                scan.children[id] = child
            }
            scan.steps.append(.childPermissions(scan.children.values.filter(\.holdsPermission).count))
        }

        let summaryURL = directory.appendingPathComponent(GrokSessionFiles.summaryName)
        let stamp = (try? summaryURL.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate
        if let stamp, stamp != input.summaryStamp {
            scan.summaryStamp = stamp
            scan.summary = (try? Data(contentsOf: summaryURL)).flatMap(GrokSessionFiles.summary(fromData:))
        }
        return scan
    }
}
