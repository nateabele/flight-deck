import FleetKit
import Foundation
import IntakeKit

/// Tails one session's Claude transcript and reports the newest `customTitle`.
///
/// `claude` creates the transcript slightly after launch, so the watcher polls for the
/// file and only then starts reading. Reads are incremental: only bytes appended since
/// the last read are parsed. A missing file is not an error — it just means `claude`
/// isn't running, and the sidebar name stays a local label.
///
/// **Threading.** The read and the JSON parse are the expensive half and do not touch
/// actor state, so `poll()` runs them off the main actor and hops back only to apply the
/// result. That split matters because transcript lines are large — one assistant record
/// carries entire tool inputs and results — and the parse used to land on the main thread
/// at exactly the moment an agent was streaming output. `drain()` keeps the whole thing
/// synchronous for tests.
///
/// **Scheduling.** This type owns no timer. `SessionStore` drives every watcher from a
/// single `WatchClock`, so N tabs cost one wakeup rather than N — see that type.
@MainActor
final class TranscriptWatcher {
    private let sessionID: UUID
    /// Readable so `SessionStore` can expose which transcript a tab is actually tailing
    /// (`watchedTranscriptURL(of:)`); immutable, so a watcher is replaced rather than
    /// re-pointed when the tab's conversation or transcript directory changes. Those are
    /// the only two things that move a transcript: the project a tab is filed under does
    /// not feed this path at all, and `SessionStore.moveSession` deliberately leaves
    /// watchers alone.
    let url: URL
    private let onTitle: (String) -> Void
    private let onSubagentCount: (Int) -> Void
    private let onAPIError: (SessionAPIError?) -> Void
    /// This tab's login works again after a turn died on it: `/login` finished here, or the
    /// model answered after an `authentication_failed` turn. Fired once per such recovery, and
    /// never from history — an existing transcript is tailed from its end (`TailReader`).
    private let onLoginRestored: () -> Void
    /// Guard blocks and `BLOCKED:` lines in this pass's records (L3-S contested detection).
    private let onSignals: (([AgentOutputSignal]) -> Void)?
    /// Reports conversation text to the search index. A genuine optional, not a defaulted
    /// no-op: `Scan.read` checks `onMessages != nil` and skips
    /// `TranscriptExtractor.messages(inObject:)` entirely when nothing is subscribed, so a
    /// watcher built without it truly does no extra work rather than building an array
    /// nobody reads.
    private let onMessages: (([IndexedMessage]) -> Void)?

    /// Outstanding top-level agents: the tool_use id that started them (an `Agent` launch, or
    /// a `SendMessage` that resumed a stopped one) → the agent id, `nil` until a launch's
    /// result names it.
    ///
    /// Deliberately NOT cleared at a turn boundary any more: a background agent outlives the
    /// turn that launched it, so clearing there hid every one of them. Only ids in here are
    /// ever removed, so a notification for a launch this watcher never saw (it attached
    /// later, or compaction dropped the launch) cannot push the count below what it tracks.
    private var outstandingAgents: [String: String?] = [:]

    /// The error currently reported to the store, so an unchanged value re-emits nothing.
    /// Without this the store would receive an event per poll for a session that has been dead
    /// for an hour — the volume `setUnread`'s early return exists to prevent.
    ///
    /// Double-optional for the same reason `apiErrorOutcome` below is: the outer `nil` means
    /// "nothing has been reported yet", distinct from `.some(nil)` meaning "cleared was
    /// reported". Collapsing those two would make the very first cleared outcome of a
    /// session's life indistinguishable from the untouched start and silently swallow it.
    private var lastAPIError: SessionAPIError??

    /// A turn died on `authentication_failed` and nothing since has shown the login working.
    /// Only a model reply clears it — a user record does not, since typing into a tab whose
    /// login is still dead proves nothing.
    private var awaitingLogin = false

    private var offset: UInt64 = 0
    /// Whether the position to start reading from has been decided yet. See `Scan.read`.
    private var hasChosenStart = false

    /// The clock this watcher is registered with, if any. Nil in tests, which call
    /// `drain()` directly.
    private weak var clock: WatchClock?
    private var isPolling = false

    /// `onSubagentCount` defaults to a no-op so title-only call sites are unaffected.
    /// `onMessages` defaults to nil rather than a no-op closure — see the property above —
    /// so its absence is something `Scan.read` can observe and act on.
    init(
        sessionID: UUID,
        url: URL,
        clock: WatchClock? = nil,
        onTitle: @escaping (String) -> Void,
        onSubagentCount: @escaping (Int) -> Void = { _ in },
        onAPIError: @escaping (SessionAPIError?) -> Void = { _ in },
        onLoginRestored: @escaping () -> Void = {},
        onSignals: (([AgentOutputSignal]) -> Void)? = nil,
        onMessages: (([IndexedMessage]) -> Void)? = nil
    ) {
        self.sessionID = sessionID
        self.url = url
        self.clock = clock
        self.onTitle = onTitle
        self.onSubagentCount = onSubagentCount
        self.onAPIError = onAPIError
        self.onLoginRestored = onLoginRestored
        self.onSignals = onSignals
        self.onMessages = onMessages
    }

    func start() {
        // A file that is not there yet has no history to skip. Decided here and not at the first beat, up to
        // three quarters of a second later: a claude that opens with a prompt has finished its first turn by
        // then when it cannot sign in, and that error was skipped as old.
        if !hasChosenStart, !FileManager.default.fileExists(atPath: url.path) { hasChosenStart = true }
        clock?.add(self) { [weak self] in self?.poll() }
    }

    func stop() {
        clock?.remove(self)
    }

    /// One scheduled pass: reads and parses off the main actor, applies on it.
    ///
    /// Re-entrancy is guarded rather than queued. A pass that outlives its tick means the
    /// file is big enough that the *next* tick has nothing useful to add — it would read
    /// from a stale offset — so dropping it is both cheaper and more correct than letting
    /// two passes interleave over one `offset`.
    private func poll() {
        guard !isPolling else { return }
        // One `stat` on the main actor instead of two tasks and an open off it, for the tick
        // that finds nothing — nearly every tick, for nearly every tab. An empty scan changes
        // nothing in `apply`, so skipping it is exact. See `TailReader.hasNothingNew`.
        if TailReader.hasNothingNew(url: url, offset: offset, hasChosenStart: hasChosenStart) {
            return
        }
        isPolling = true

        let url = self.url
        let sessionID = self.sessionID
        let offset = self.offset
        let hasChosenStart = self.hasChosenStart
        let wantsMessages = onMessages != nil

        Task { [weak self] in
            let scan = await Task.detached(priority: .utility) {
                Scan.read(
                    url: url,
                    offset: offset,
                    hasChosenStart: hasChosenStart,
                    sessionID: sessionID,
                    wantsMessages: wantsMessages
                )
            }.value

            guard let self else { return }
            self.apply(scan)
            self.isPolling = false
        }
    }

    /// Reads everything appended since the last call and reports the last title found.
    /// Synchronous so tests need no expectations.
    func drain() {
        apply(
            Scan.read(
                url: url,
                offset: offset,
                hasChosenStart: hasChosenStart,
                sessionID: sessionID,
                wantsMessages: onMessages != nil
            )
        )
    }

    /// Folds a scan's events into the watcher's state and fires the callbacks.
    /// Everything here is cheap and main-actor-bound; the expensive half is `Scan.read`.
    private func apply(_ scan: Scan) {
        hasChosenStart = scan.hasChosenStart
        offset = scan.offset

        var lastTitle: String?
        var countChanged = false
        // Three-valued on purpose: `nil` means no event in this scan touched it, `.some(nil)`
        // means cleared, `.some(error)` means raised. A plain optional cannot tell the first
        // two apart.
        var apiErrorOutcome: SessionAPIError??
        var loginRestored = false

        for event in scan.events {
            switch event {
            case .title(let title):
                lastTitle = title
            case .agentStarted(let id):
                if outstandingAgents.updateValue(nil, forKey: id) == nil { countChanged = true }
            case .agentLaunched(let id, let agentID):
                if outstandingAgents[id] != nil { outstandingAgents[id] = agentID }
            case .agentResumed(let id, let agentID):
                // Keyed by the `SendMessage` call, which is the tool-use id the agent's next
                // notification carries. A still-held agent is not a second one.
                if !outstandingAgents.values.contains(agentID) {
                    outstandingAgents[id] = agentID
                    countChanged = true
                }
            case .agentFinished(let id):
                if outstandingAgents.removeValue(forKey: id) != nil { countChanged = true }
            case .taskNotified(let toolUseID, let taskID):
                let before = outstandingAgents.count
                if let toolUseID { outstandingAgents.removeValue(forKey: toolUseID) }
                if let taskID { outstandingAgents = outstandingAgents.filter { $0.value != taskID } }
                if outstandingAgents.count != before { countChanged = true }
            case .apiError(let error):
                apiErrorOutcome = .some(error)
                // A failure later in the same pass outranks a recovery earlier in it.
                if error.isLoginExpired { awaitingLogin = true; loginRestored = false }
            case .progressed:
                apiErrorOutcome = .some(nil)
            case .replied:
                apiErrorOutcome = .some(nil)
                if awaitingLogin { loginRestored = true; awaitingLogin = false }
            case .signedIn:
                loginRestored = true
                awaitingLogin = false
            }
        }

        if let lastTitle { onTitle(lastTitle) }
        if countChanged { onSubagentCount(outstandingAgents.count) }
        if let outcome = apiErrorOutcome, apiErrorOutcome != lastAPIError {
            lastAPIError = apiErrorOutcome
            onAPIError(outcome)
        }
        // After `onAPIError`, so the store has already cleared this tab's own error and does
        // not count it among the tabs to resume.
        if loginRestored { onLoginRestored() }
        if !scan.signals.isEmpty { onSignals?(scan.signals) }
        if !scan.messages.isEmpty { onMessages?(scan.messages) }
    }
}

/// The result of one look at a transcript: how far reading got, and what it found.
///
/// Deliberately pure and `Sendable` — no actor state, no callbacks — so the read and the
/// JSON parse can run off the main actor and only the fold back into watcher state has to
/// return to it.
struct Scan: Sendable {
    var offset: UInt64
    var hasChosenStart: Bool
    var events: [ClaudeSession.TranscriptEvent] = []
    var signals: [AgentOutputSignal] = []
    /// Conversation text found in this pass, for the search index.
    ///
    /// Collected here rather than in a second reader because this pass has already paid for
    /// the two expensive parts — the file read and the JSON parse — and transcript lines are
    /// large enough (a single assistant record carries whole tool inputs and results) that
    /// doing either of them twice would be the most expensive thing in the app.
    var messages: [IndexedMessage] = []

    /// Reads and parses everything appended after `offset`.
    ///
    /// Returns the caller's own position unchanged when there is nothing to do (no new
    /// bytes, no complete line), which makes "no change" a cheap no-op rather than a
    /// special case at the call site.
    ///
    /// `wantsMessages` gates `TranscriptExtractor.messages(inObject:)`, not just whether
    /// `messages` ends up read: without the gate a watcher with no `onMessages` subscriber
    /// would still pay for extraction on every line, for nothing. Each line is JSON-decoded
    /// exactly once regardless — `ClaudeSession.events(inObject:)` and
    /// `TranscriptExtractor.messages(inObject:)` both take the same already-parsed object,
    /// rather than each re-parsing the line themselves.
    static func read(
        url: URL,
        offset: UInt64,
        hasChosenStart: Bool,
        sessionID: UUID,
        wantsMessages: Bool
    ) -> Scan {
        let tail = TailReader.read(url: url, offset: offset, hasChosenStart: hasChosenStart)
        var result = Scan(offset: tail.offset, hasChosenStart: tail.hasChosenStart)
        // `tail.lineOffsets` is `TailReader`'s own accounting of where each line starts, in
        // lockstep with `tail.lines` — not reconstructed here by summing line lengths, which
        // would silently drift the moment a blank line in the tailed range is consumed but
        // (like `tail.lines`) never appears in either array.
        for (line, lineOffset) in zip(tail.lines, tail.lineOffsets) {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }

            result.events += ClaudeSession.events(inObject: obj, sessionID: sessionID)
            result.signals += AgentOutputScan.signals(line: line, record: obj)
            if wantsMessages {
                result.messages += TranscriptExtractor.messages(
                    inObject: obj, conversationID: sessionID.uuidString.lowercased(),
                    offset: Int(lineOffset)
                )
            }
        }
        return result
    }
}
