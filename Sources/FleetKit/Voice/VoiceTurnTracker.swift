import Foundation

/// Which sessions are in a spoken "voice turn": the span that begins when a spoken prompt is
/// typed (or a spoken allow/answer is acked) and ends when the tab goes idle or a non-voice
/// prompt is typed. The phone tracks this itself and the Mac does not echo it (spec §6.2), so
/// this is a plain value the phone's model owns. It holds no clock: every time is an argument.
public struct VoiceTurnTracker: Sendable {
    /// A spoken prompt that waited longer than this before the Mac typed it is not a voice
    /// turn (spec §5.2 / §6.2): by then the maintainer has likely left voice mode.
    public static let typedWindow: TimeInterval = 60

    private var sentPrompts: [UUID: (session: UUID, at: Date)] = [:]
    private var turns: Set<UUID> = []

    public init() {}

    /// Sessions currently in a voice turn.
    public var active: Set<UUID> { turns }

    /// Sent prompts not yet typed or pruned. Exposed so a test can see the pruning.
    var pendingCount: Int { sentPrompts.count }

    /// A spoken prompt left the phone. It is *not* a turn yet: an ack means only "queued".
    public mutating func sent(token: UUID, session: UUID, at: Date) {
        prune(now: at)
        sentPrompts[token] = (session, at)
    }

    /// An entry older than the window can no longer begin a turn, so it is only garbage.
    private mutating func prune(now: Date) {
        sentPrompts = sentPrompts.filter { now.timeIntervalSince($0.value.at) <= Self.typedWindow }
    }

    /// `FleetEvent.promptTyped` for `token`. Begins the turn when the prompt waited at most 60 s
    /// since `sent`; returns the session, or nil for an unknown token or a late one. The token
    /// is consumed either way, so a replayed event cannot begin a turn twice.
    @discardableResult
    public mutating func typed(token: UUID, at: Date) -> UUID? {
        let entry = sentPrompts.removeValue(forKey: token)
        prune(now: at)
        guard let entry, at.timeIntervalSince(entry.at) <= Self.typedWindow else { return nil }
        turns.insert(entry.session)
        return entry.session
    }

    /// A spoken allow or answer was acked. There is no clock here: the Mac drives it at once.
    public mutating func answered(session: UUID) { turns.insert(session) }

    /// A prompt that was not spoken was typed into the tab; the turn is no longer a voice one.
    public mutating func nonVoicePromptTyped(session: UUID) { turns.remove(session) }

    /// The tab went idle. Ends the turn; true when it was a voice turn, so the caller speaks
    /// the reply.
    @discardableResult
    public mutating func sessionWentIdle(_ session: UUID) -> Bool {
        turns.remove(session) != nil
    }
}
