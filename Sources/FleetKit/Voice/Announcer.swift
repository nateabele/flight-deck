import Foundation

public enum Earcon: Sendable { case needsYou, failed, done, listenStart, listenEnd }

/// One thing the phone says unprompted (spec §4.2).
public enum Announcement: Equatable, Sendable {
    /// Tier 1, coalesced, in arrival order.
    case needsYou([UUID])
    /// Tier 2. `label` is `SessionAPIError.label`; `VoiceLines.stopped` shortens it.
    case stopped(UUID, label: String)
    /// Tier 3. The phone fetches the reply text itself.
    case voiceReply(UUID)
    /// Tier 4, coalesced.
    case finished([UUID])

    public var tier: Int {
        switch self {
        case .needsYou: 1
        case .stopped: 2
        case .voiceReply: 3
        case .finished: 4
        }
    }

    /// The tone that precedes the line. A voice reply has none: it is the answer to what the
    /// maintainer just said, not an interruption.
    public var earcon: Earcon? {
        switch self {
        case .needsYou: .needsYou
        case .stopped: .failed
        case .voiceReply: nil
        case .finished: .done
        }
    }
}

/// Decides which session state changes the phone speaks (spec §4.2). Pure and clockless: every
/// method takes `now`.
///
/// **Two-step delivery.** Tier 2 and 3 are returned from `ingest` at once. Tier 1 and 4 are
/// held for a 2 s window opened by the first event, so a burst reads "Three sessions
/// finished." instead of three lines; the caller calls `flush` on a timer to release them.
///
/// **Silence is the default.** Only the transitions below speak; progress, subagent counts,
/// unread marks and background work change a `WireSession` without matching any rule. A
/// session in `next` but not in `previous` is a new baseline (it may have been there all
/// along, only the snapshot is new) and a removed one is gone; neither speaks. A session with
/// no agent (`activity == nil`) never speaks.
///
/// **Flood cap.** Every emitted announcement, of any tier, counts in a rolling 60 s window.
/// Only a tier-4 batch that would be the seventh is dropped (and counted, per session, for the
/// status query's "and four more finished"). Tiers 1-3 are never dropped, but they do count,
/// so a run of errors can still crowd out "finished" lines.
public struct Announcer: Sendable {
    public static let coalesceWindow: TimeInterval = 2
    public static let floodWindow: TimeInterval = 60
    public static let floodLimit = 6

    private let announceFinished: Bool
    private var needsYouBatch: [UUID] = []
    private var needsYouSince: Date?
    private var finishedBatch: [UUID] = []
    private var finishedSince: Date?
    /// When each announcement was emitted, all tiers.
    private var emitted: [Date] = []

    /// Sessions whose "finished" line the flood cap swallowed, until `takeDropped()`.
    public private(set) var droppedFinishedCount = 0

    public init(announceFinished: Bool = true) {
        self.announceFinished = announceFinished
    }

    /// Reads one snapshot transition. A nil `previous` is a baseline (first snapshot, or the
    /// first after a reconnect): nothing that happened while we were not looking is spoken.
    public mutating func ingest(previous: [WireSession]?, next: [WireSession],
                                voiceTurns: Set<UUID>, now: Date) -> [Announcement] {
        guard let previous else { return [] }
        let before = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        var immediate: [Announcement] = []

        for session in next {
            // Withdraw a queued line the session has moved past inside its 2 s window: a prompt
            // answered within a second must not still be announced as "needs you". A changed
            // dialog is withdrawn too; if the new one is announceable it re-queues just below.
            if let old = before[session.id],
               session.activity != "waiting" || session.answerless || old.openPromptCall != session.openPromptCall {
                withdrawNeedsYou(session.id)
            }
            if session.activity == "busy" { withdrawFinished(session.id) }

            guard session.activity != nil, let old = before[session.id] else { continue }

            if session.activity == "waiting", !session.answerless, Self.isNewPrompt(old: old, new: session) {
                if !needsYouBatch.contains(session.id) { needsYouBatch.append(session.id) }
                if needsYouSince == nil { needsYouSince = now }
            }

            // A turn that died on an API error also goes busy -> idle. Tier 2 already says so;
            // "finished" (or reading a reply that is not there) would contradict it.
            let failed = old.apiError == nil && session.apiError != nil
            if failed, let error = session.apiError {
                immediate.append(.stopped(session.id, label: error.label))
            }

            if !failed, old.activity == "busy", session.activity == "idle" {
                if voiceTurns.contains(session.id) {
                    immediate.append(.voiceReply(session.id))
                } else if announceFinished {
                    if !finishedBatch.contains(session.id) { finishedBatch.append(session.id) }
                    if finishedSince == nil { finishedSince = now }
                }
            }
        }

        for _ in immediate { record(now) }
        return immediate
    }

    /// Releases the tier 1 and 4 batches whose window has elapsed.
    public mutating func flush(now: Date) -> [Announcement] {
        var out: [Announcement] = []
        if let since = needsYouSince, now.timeIntervalSince(since) >= Self.coalesceWindow {
            out.append(.needsYou(needsYouBatch))
            record(now)
            needsYouBatch = []
            needsYouSince = nil
        }
        if let since = finishedSince, now.timeIntervalSince(since) >= Self.coalesceWindow {
            if recentCount(now) >= Self.floodLimit {
                droppedFinishedCount += finishedBatch.count
            } else {
                out.append(.finished(finishedBatch))
                record(now)
            }
            finishedBatch = []
            finishedSince = nil
        }
        return out
    }

    private mutating func withdrawNeedsYou(_ id: UUID) {
        needsYouBatch.removeAll { $0 == id }
        if needsYouBatch.isEmpty { needsYouSince = nil }
    }

    private mutating func withdrawFinished(_ id: UUID) {
        finishedBatch.removeAll { $0 == id }
        if finishedBatch.isEmpty { finishedSince = nil }
    }

    public mutating func takeDropped() -> Int {
        defer { droppedFinishedCount = 0 }
        return droppedFinishedCount
    }

    // MARK: Private

    /// Waiting started, or the session is still waiting but on a different dialog (the Mac
    /// answered `prompt_changed`; spec §4.7). A prompt going away (`.noPrompt`) is not new.
    private static func isNewPrompt(old: WireSession, new: WireSession) -> Bool {
        let wasWaiting = old.activity == "waiting" && !old.answerless
        if !wasWaiting { return true }
        guard case .call = new.openPromptCall else { return false }
        return old.openPromptCall != new.openPromptCall
    }

    private mutating func record(_ now: Date) {
        emitted.removeAll { now.timeIntervalSince($0) >= Self.floodWindow }
        emitted.append(now)
    }

    private func recentCount(_ now: Date) -> Int {
        emitted.filter { now.timeIntervalSince($0) < Self.floodWindow }.count
    }
}
