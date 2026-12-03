import Foundation

/// One message a client handed to the Mac, and how far it has got.
public struct PromptOutboxEntry: Identifiable, Equatable, Sendable {
    /// **There is now a fourth state.** "The Mac has it" used to be indistinguishable from
    /// "the agent has it", because the Mac could not report the moment it typed the prompt in
    /// — `ack` meant dispatched, not done. `FleetEvent.promptTyped` now reports exactly that
    /// moment, which is the distinction this comment used to say was impossible. Machine:
    /// `.sending → .accepted` (ack) `→ .delivered` (`promptTyped`) `→` removed (`reconcile`);
    /// `.failed` from `err`/`promptExpired`.
    public enum State: Equatable, Sendable {
        /// Handed to the socket; no answer yet.
        case sending
        /// The Mac acked. It will be typed when the agent's input box is free, which may be
        /// a turn boundary away.
        case accepted
        /// The Mac reported it typed the prompt into the agent.
        case delivered
        /// It will not be typed, and this is why. Copy, not a code.
        case failed(String)
    }

    /// The idempotency token, which is also the identity: minted once per composed message
    /// and the thing `SessionStore.submitPrompt` dedupes on.
    public let id: UUID
    public let text: String
    public var state: State
    /// Whether a `.failed` entry may be sent again. True only for a failure that proves the
    /// Mac never had it to type twice, decided by whoever filed the failure (`fail`). Sending
    /// again reuses `id`, so the Mac's dedupe holds even if that proof was wrong.
    public var canRetry: Bool = false
    /// Who filed a `.failed` entry: the link, or the Mac. Meaningless in every other state.
    /// `LostMessageDetector` reads it, because "the Mac never answered" and "the Mac answered
    /// no" are different bugs and only the second one is the Mac's own account of itself.
    public var failureOrigin: FailureOrigin = .mac

    public enum FailureOrigin: Equatable, Sendable {
        /// The phone sent it over a live link and never got an answer: the ack deadline passed,
        /// or the link died with the frame in flight.
        case transport
        /// The phone never sent it: there was no link to send on (`.disconnected`). The reader is
        /// told "wasn't sent" and can retry, so nothing was lost. Kept apart from `transport` so
        /// `LostMessageDetector` does not report, and the Mac does not open a fix agent for,
        /// every message typed while the phone was offline.
        case offline
        /// The Mac answered `err`, or told the phone it dropped the prompt (`promptExpired`).
        case mac
    }

    public init(id: UUID, text: String, state: State = .sending) {
        self.id = id
        self.text = text
        self.state = state
    }
}

/// The messages a session screen has sent and not yet seen come back.
///
/// **There is no optimistic echo into the timeline, and that is the design rather than a
/// simplification.** The timeline is answered from files on request (spec §6): every item in
/// it is a record the agent has already written. A row the phone drew for a prompt the agent
/// has not taken yet would be a claim the transcript does not support — carrying a
/// `"<offset>#<index>"` id no file produced, inside a `TimelineFeed` whose merge assumes
/// exactly the opposite. So an outbox entry is drawn *beside* the conversation, visibly not
/// part of it, and it disappears at the one moment it becomes true: when the agent's own
/// transcript comes back holding it.
///
/// **`TimelineItem.Kind.prompt` is NOT what this renders as**, and the temptation is worth
/// naming because the spec invites it. That case belongs to §9's prompt *bridging* — a
/// permission request the agent raised and is blocked on, travelling agent → user, which is
/// the opposite direction. Nothing emits it yet; squatting on it here would make it unusable
/// for the thing it was reserved for. A message a person typed is a `.userTurn`, which is
/// what both mappers already emit.
public struct PromptOutbox: Equatable, Sendable {
    public private(set) var entries: [PromptOutboxEntry] = []

    /// The ids of the `.userTurn` items already on screen when each entry was filed.
    ///
    /// This is what makes confirmation honest. Matching on text alone would let somebody
    /// else's older "yes", already sitting in the conversation, retire a "yes" the Mac has
    /// not even read — the send would look confirmed before the frame left the phone.
    private var witnessed: [UUID: Set<String>] = [:]

    public init() {}

    /// Whether anything is still waiting on the Mac. Drives the Send button, so a double tap
    /// cannot become two messages.
    public var isSending: Bool { entries.contains { $0.state == .sending } }

    /// Files a new entry and records what the conversation already held.
    public mutating func add(id: UUID, text: String, alreadyShowing items: [TimelineItem]) {
        witnessed[id] = Set(items.lazy.filter(Self.canConfirm).map(\.id))
        entries.append(PromptOutboxEntry(id: id, text: text))
    }

    /// Files a new entry against the feed on screen, remembering whether that feed had read
    /// any of the transcript yet. See `turnMayBeAbove`.
    ///
    /// **A feed that has read nothing gives the entry no place in the transcript.** The usual
    /// reason is that there is no transcript yet: claude writes the file only when it takes
    /// its first turn, so the first message sent to a new tab is filed against nothing, and
    /// the turn it becomes is one of the file's first lines.
    public mutating func add(id: UUID, text: String, filedOn feed: TimelineFeed, at date: Date = Date()) {
        add(id: id, text: text, alreadyShowing: feed.items)
        filedAt[id] = date
        if !feed.hasLoadedAnything { unplaced.insert(id) }
    }

    /// The feed was thrown away and is about to start again from `.latest`: a `reset` page, a
    /// replaced file, or a restored copy too far behind. That is the same jump a first read
    /// makes, so every entry filed against the old feed loses its place.
    public mutating func feedDiscarded() {
        unplaced.formUnion(entries.map(\.id))
    }

    /// Whether a turn that would retire an entry could be in the transcript ABOVE everything
    /// `feed` holds. When it is true, the caller reads older pages until it is false.
    ///
    /// **`reconcile` sees only what the feed holds, and forward reads see only what follows
    /// it.** For an entry filed against a feed that had read the transcript, that is enough:
    /// the turn is appended after the feed's newest record, and each forward read takes up
    /// where the last one stopped. An entry with no place (`add(id:text:filedOn:at:)`,
    /// `feedDiscarded`) is not covered. The feed's next read is a `.latest` page, the
    /// newest 40 records. If the agent wrote more than that after the turn, the turn is above
    /// the page and no read the screen makes ever returns it (the 2026-11-14 report: the first
    /// message to a new tab, the phone suspended until the turn had scrolled a page away, and
    /// an hour later the detector called a message the agent had answered `neverApplied`).
    ///
    /// **It stops at a record older than the send**, because the turn cannot be older than the
    /// message. The record's time is the Mac's clock and the send's is the phone's, so the
    /// comparison allows `clockAllowance` of disagreement. It also stops at the top of the
    /// transcript, at a retired entry, and at an entry that will never be typed (the Mac
    /// refused it, or it never left the phone). A record with no timestamp says nothing, so
    /// the read continues past it; `hasOlder` still ends it.
    public func turnMayBeAbove(_ feed: TimelineFeed) -> Bool {
        guard feed.hasOlder else { return false }
        let waiting = entries.filter { unplaced.contains($0.id) && Self.mayHaveBeenTyped($0) }
        guard !waiting.isEmpty else { return false }
        // Oldest first, so the first stamp found is the oldest the feed holds.
        guard let top = feed.items.lazy.compactMap({ Self.date($0.at) }).first else { return true }
        return waiting.contains { entry in
            guard let filed = filedAt[entry.id] else { return true }
            return top >= filed.addingTimeInterval(-Self.clockAllowance)
        }
    }

    /// How far the Mac's clock and the phone's may disagree before a record stamped before the
    /// send counts as proof that the turn is not above it. Generous on purpose: too small
    /// stops the read short of the turn, which is the false report this exists to prevent,
    /// and too large costs a few extra pages, only for an entry filed with no place.
    public static let clockAllowance: TimeInterval = 5 * 60

    /// When each entry was filed, by this phone's clock. Only `turnMayBeAbove` reads it.
    private var filedAt: [UUID: Date] = [:]

    /// The entries filed with no place in the transcript. See `turnMayBeAbove`.
    private var unplaced: Set<UUID> = []

    /// Not an entry the Mac refused, or one that never left the phone. Every other entry may
    /// have reached the agent, whatever its state says: a send whose answer was lost can still
    /// have been typed, which is why `reconcile` ignores state as well.
    private static func mayHaveBeenTyped(_ entry: PromptOutboxEntry) -> Bool {
        guard case .failed = entry.state else { return true }
        return entry.failureOrigin == .transport
    }

    /// `TimelineItem.at` in both spellings: claude writes fractional seconds and codex does
    /// not, and `ISO8601DateFormatter` rejects the one it is not configured for. The
    /// formatters are only read after they are made, and `ISO8601DateFormatter` is safe to
    /// read from any thread; `nonisolated(unsafe)` states that for Swift 6.
    private static func date(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        return isoFractional.date(from: raw) ?? isoPlain.date(from: raw)
    }

    nonisolated(unsafe) private static let isoFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    nonisolated(unsafe) private static let isoPlain: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    /// The Mac acked. A token with no entry is a no-op — an entry can be dismissed while its
    /// answer is in flight.
    public mutating func accept(_ id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].state = .accepted
    }

    /// The Mac reported (via `FleetEvent.promptTyped`) that it typed this prompt into the
    /// agent. Idempotent: a missing or already-removed entry is a no-op — covers replay and
    /// duplicate signals. `reconcile` still retires it once the transcript catches up.
    public mutating func deliver(_ id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].state = .delivered
    }

    /// It will not be typed. The entry STAYS, carrying the reason: an outbox that cleared
    /// itself on failure would be a message that vanished, which is the failure this whole
    /// mechanism exists to prevent.
    public mutating func fail(
        _ id: UUID, _ message: String, canRetry: Bool = false,
        origin: PromptOutboxEntry.FailureOrigin = .mac
    ) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].state = .failed(message)
        entries[index].canRetry = canRetry
        entries[index].failureOrigin = origin
    }

    /// The reader asked to send a retryable failure again: back to `.sending`, same id, same
    /// text, same witness set — what the conversation held when it was first composed is
    /// still what a matching turn must not be confused with. A no-op unless the entry is a
    /// failure marked retryable, so a stale tap cannot resurrect anything else.
    @discardableResult
    public mutating func retry(_ id: UUID) -> PromptOutboxEntry? {
        guard let index = entries.firstIndex(where: { $0.id == id }),
              case .failed = entries[index].state, entries[index].canRetry
        else { return nil }
        entries[index].state = .sending
        entries[index].canRetry = false
        return entries[index]
    }

    /// The reader has read the failure and wants the row gone.
    public mutating func dismiss(_ id: UUID) {
        entries.removeAll { $0.id == id }
        forget(id)
    }

    /// Retires every entry the transcript now holds.
    ///
    /// **Matched on kind, on text (ends trimmed, see `comparable`), AND on not-having-been-there.** Kind, because the agent
    /// quoting a message back is not the message landing. Text, because that is all the two
    /// sides share — the item's id is a byte offset the phone never predicted. And the
    /// witness set, because a conversation that already contains the same words would
    /// otherwise confirm a send the Mac has not read.
    ///
    /// **`state` is deliberately not consulted.** A prompt whose `ack` was lost — the exact
    /// case the screen model's deadline produces — may still have been typed, and when its
    /// turn appears the honest thing is to clear the row rather than leave it accusing the
    /// Mac of something that worked.
    ///
    /// One arriving turn retires at most one entry, in send order. Sending the same word
    /// twice is two messages and two turns are coming; clearing both on the first would erase
    /// a message the Mac has not typed yet.
    ///
    /// A `reset` page reissues every id, so an entry whose witness set no longer describes
    /// anything is retired by the next matching turn rather than stranded — which is why the
    /// test is "not in the recorded set" and not "after the recorded newest".
    public mutating func reconcile(with items: [TimelineItem]) {
        guard !entries.isEmpty else { return }
        var unclaimed = items.filter(Self.canConfirm)
        var retired: Set<UUID> = []
        for entry in entries {
            let seen = witnessed[entry.id] ?? []
            let text = Self.comparable(entry.text)
            let command = Self.commandName(text)
            guard let index = unclaimed.firstIndex(where: { item in
                guard !seen.contains(item.id) else { return false }
                if item.kind == .userTurn { return Self.comparable(item.body.text) == text }
                // The notice reads as the line typed (`/rename Phone`) from a Mac that folds
                // the wrappers, and as the bare name from one that does not: the name alone
                // is what both say.
                return command != nil && Self.commandName(Self.comparable(item.body.text)) == command
            }) else { continue }
            unclaimed.remove(at: index)
            retired.insert(entry.id)
        }
        guard !retired.isEmpty else { return }
        entries.removeAll { retired.contains($0.id) }
        for id in retired { forget(id) }
    }

    /// Drops everything kept beside a finished entry.
    private mutating func forget(_ id: UUID) {
        witnessed.removeValue(forKey: id)
        filedAt.removeValue(forKey: id)
        unplaced.remove(id)
    }

    /// The rows that can retire an entry: a `.userTurn`, or the `<command-name>` notice claude
    /// writes for a slash command.
    ///
    /// **A slash command never becomes a `.userTurn`.** Claude writes `/compact` as a `user`
    /// record of `<command-name>` wrappers, and a plugin's command (`/switch-account`, which
    /// the phone's session sheet types) as a `system` `local_command` record whose
    /// `<command-args>` is empty. Matching turns alone left every command the phone sent
    /// `.delivered` until `LostMessageDetector` reported it `neverApplied`, though it had run.
    private static func canConfirm(_ item: TimelineItem) -> Bool {
        item.kind == .userTurn || (item.kind == .systemNotice && item.body.tool == "command-name")
    }

    /// `/name` when the message is a slash command (`/name` or `/name args`), else `nil`. Only
    /// the name: the transcript does not always carry the arguments.
    private static func commandName(_ text: Substring) -> Substring? {
        guard text.first == "/" else { return nil }
        let name = text.prefix { !$0.isWhitespace }
        return name.count > 1 ? name : nil
    }

    /// The text as both ends agree on it: whitespace at either end dropped. Claude Code trims
    /// what it submits, so a message typed with a trailing space ("…as well. ") comes back in
    /// the transcript without it, and an exact match would leave the entry stranded until
    /// `LostMessageDetector` reported it `neverApplied`. Only the ends: whitespace inside the
    /// message is the reader's and still has to match.
    private static func comparable(_ text: String) -> Substring {
        let isSpace: (Character) -> Bool = { $0.isWhitespace }
        guard let first = text.firstIndex(where: { !isSpace($0) }),
              let last = text.lastIndex(where: { !isSpace($0) })
        else { return "" }
        return text[first...last]
    }
}
