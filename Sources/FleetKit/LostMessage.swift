import Foundation

/// What the phone tells the Mac when a message it sent has vanished: the evidence, in one
/// value, so the agent that investigates never has to ask the phone anything.
///
/// **`stage` is a `String`, not `LostMessageStage`.** `FleetCommand` throws on anything it
/// cannot decode and the Mac drops the socket for a `cmd` it cannot parse
/// (`FleetSocketServer.onUndecodable` salvages only a `req`), so a phone newer than the Mac
/// naming a stage this build lacks would cost the Mac its connection to that phone. A string
/// decodes; the Mac logs what it does not recognise.
///
/// **Timestamps are ISO-8601 strings on the wire**, not the `Date` default of seconds since
/// 2001: the Mac pastes this report, pretty-printed, into an agent's prompt, and a person
/// reading `768000000.5` cannot line it up against a log.
public struct LostMessageReport: Codable, Equatable, Sendable {
    /// The `PromptOutboxEntry.id` of the message that was lost. Not the report's own token —
    /// that rides on the command (`FleetCommand.reportLostMessage`), minted per report.
    public var messageToken: UUID
    public var session: UUID
    /// A `LostMessageStage` raw value.
    public var stage: String
    /// Why, in the phone's own words, for a `failed` report or a transport failure.
    public var failureReason: String?
    public var textLength: Int
    /// The first 200 characters of the message, which is enough to find it in a transcript
    /// and little enough not to ship a long paste to a log file.
    public var textPreview: String
    public var sentAt: Date
    public var acceptedAt: Date?
    public var deliveredAt: Date?
    public var failedAt: Date?
    public var detectedAt: Date
    /// The session's `WireSession.activity` and `waitingFor` when the loss was noticed.
    public var activity: String?
    public var waitingFor: String?
    /// The phone's link to the Mac when the loss was noticed, as words (`connected`, `lost`…).
    public var connection: String
    public var appBuild: String

    public init(
        messageToken: UUID, session: UUID, stage: String, failureReason: String?,
        textLength: Int, textPreview: String, sentAt: Date, acceptedAt: Date?,
        deliveredAt: Date?, failedAt: Date?, detectedAt: Date, activity: String?,
        waitingFor: String?, connection: String, appBuild: String
    ) {
        self.messageToken = messageToken
        self.session = session
        self.stage = stage
        self.failureReason = failureReason
        self.textLength = textLength
        self.textPreview = textPreview
        self.sentAt = sentAt
        self.acceptedAt = acceptedAt
        self.deliveredAt = deliveredAt
        self.failedAt = failedAt
        self.detectedAt = detectedAt
        self.activity = activity
        self.waitingFor = waitingFor
        self.connection = connection
        self.appBuild = appBuild
    }

    enum CodingKeys: String, CodingKey {
        case messageToken, session, stage, failureReason, textLength, textPreview
        case sentAt, acceptedAt, deliveredAt, failedAt, detectedAt
        case activity, waitingFor, connection, appBuild
    }

    /// Milliseconds, because that is what a log line carries and the thresholds are seconds.
    private static func formatter() -> ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        let f = Self.formatter()
        try c.encode(messageToken, forKey: .messageToken)
        try c.encode(session, forKey: .session)
        try c.encode(stage, forKey: .stage)
        try c.encodeIfPresent(failureReason, forKey: .failureReason)
        try c.encode(textLength, forKey: .textLength)
        try c.encode(textPreview, forKey: .textPreview)
        try c.encode(f.string(from: sentAt), forKey: .sentAt)
        try c.encodeIfPresent(acceptedAt.map(f.string(from:)), forKey: .acceptedAt)
        try c.encodeIfPresent(deliveredAt.map(f.string(from:)), forKey: .deliveredAt)
        try c.encodeIfPresent(failedAt.map(f.string(from:)), forKey: .failedAt)
        try c.encode(f.string(from: detectedAt), forKey: .detectedAt)
        try c.encodeIfPresent(activity, forKey: .activity)
        try c.encodeIfPresent(waitingFor, forKey: .waitingFor)
        try c.encode(connection, forKey: .connection)
        try c.encode(appBuild, forKey: .appBuild)
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let f = Self.formatter()
        func date(_ key: CodingKeys) throws -> Date {
            let text = try c.decode(String.self, forKey: key)
            guard let date = f.date(from: text) else {
                throw DecodingError.dataCorruptedError(
                    forKey: key, in: c, debugDescription: "not an ISO-8601 timestamp: \(text)")
            }
            return date
        }
        func optionalDate(_ key: CodingKeys) throws -> Date? {
            try c.contains(key) ? date(key) : nil
        }
        messageToken = try c.decode(UUID.self, forKey: .messageToken)
        session = try c.decode(UUID.self, forKey: .session)
        stage = try c.decode(String.self, forKey: .stage)
        failureReason = try c.decodeIfPresent(String.self, forKey: .failureReason)
        textLength = try c.decode(Int.self, forKey: .textLength)
        textPreview = try c.decode(String.self, forKey: .textPreview)
        sentAt = try date(.sentAt)
        acceptedAt = try optionalDate(.acceptedAt)
        deliveredAt = try optionalDate(.deliveredAt)
        failedAt = try optionalDate(.failedAt)
        detectedAt = try date(.detectedAt)
        activity = try c.decodeIfPresent(String.self, forKey: .activity)
        waitingFor = try c.decodeIfPresent(String.self, forKey: .waitingFor)
        connection = try c.decode(String.self, forKey: .connection)
        appBuild = try c.decode(String.self, forKey: .appBuild)
    }
}

/// How far a message got before it stopped. The raw values are what `LostMessageReport.stage`
/// carries.
public enum LostMessageStage: String, Sendable, CaseIterable {
    /// Never acked: still `.sending` after the allowance, or the link died with the frame in
    /// flight. A send refused for want of a link (`.offline`) never left and is not reported.
    case noAck
    /// Acked but never typed into the agent (no `promptTyped`).
    case neverDelivered
    /// Typed into the agent, but the transcript never showed the turn.
    case neverApplied
    /// The Mac itself said it would not type it (`err`, `promptExpired`).
    case failed
}

/// Decides, from an outbox and the clock, which messages have been lost. Pure: it reads no
/// socket and no session, so every threshold is testable by moving the clock.
///
/// **It watches the outbox rather than being told about transitions**, because the outbox
/// stamps no transition (it keeps only when each entry was filed, privately, for
/// `PromptOutbox.turnMayBeAbove`) and the phone mutates it from a dozen places. Whoever owns the outbox
/// calls `observe` after every change and on a timer; the detector stamps each transition at
/// the first observation that sees it, which is at most one call late. A caller that observed
/// only on a timer would report a transition's time as the tick's, not the event's.
///
/// **Each stage fires once per entry**, remembered by token, so a timer that ticks every few
/// seconds cannot turn one lost message into a flood. A retried send (`.failed → .sending`)
/// restarts its transition clocks but keeps what it has already reported.
///
/// **A gap in the observations is a phone that was asleep**, not a Mac that was late. iOS
/// suspends the app soon after the reader locks it, so nothing ticks and nothing fetches, and
/// the first tick after waking sees every clock long expired. Those clocks restart at the wake
/// (`Thresholds.asleepAfter`). Without this, a message the agent took seconds after it was
/// typed was reported `neverApplied` 17 minutes later, on the first tick after waking.
public struct LostMessageDetector: Sendable {
    public struct Thresholds: Equatable, Sendable {
        /// `.sending` this long with no ack.
        public var noAck: TimeInterval = 30
        /// Accepted, and the session continuously non-busy this long. The Mac legitimately
        /// holds a prompt until the agent's input box is free, so busy time proves nothing.
        public var idleBeforeNeverDelivered: TimeInterval = 60
        /// Accepted this long in any state: a turn that long is not what the Mac is waiting for.
        public var neverDeliveredCeiling: TimeInterval = 15 * 60
        /// Delivered, and the session continuously idle this long, and `reconcile` still has
        /// not retired it. Only idle: a prompt typed into a busy agent is queued by Claude
        /// Code and reaches the transcript only when the running tool call returns, which can
        /// be many minutes; one typed under a permission prompt waits for the answer.
        public var neverApplied: TimeInterval = 90
        /// Delivered this long in any state. Longer than the accepted ceiling, because what
        /// the queued prompt waits on is a single tool call, and a Bash call alone may run
        /// ten minutes.
        public var neverAppliedCeiling: TimeInterval = 30 * 60
        /// A gap this long between two observations means the phone was asleep: iOS suspended
        /// the app, so it could neither tick nor fetch. Six of `SessionTimelineModel`'s 5 s
        /// ticks, so a slow main thread is never mistaken for one.
        public var asleepAfter: TimeInterval = 30

        public init() {}
    }

    /// What the caller knows about the session and the link at this instant.
    public struct Context: Equatable, Sendable {
        public var session: UUID
        /// `WireSession.activity`; `nil` for a tab with no agent registered.
        public var activity: String?
        public var waitingFor: String?
        public var connection: String
        /// When the current connection came up, or `nil` while there is none. The Mac cannot
        /// send `promptTyped` to a phone that is offline, and the activity it last pushed is
        /// stale, so nothing is accused of being late for time spent disconnected: the
        /// delivery and application clocks start no earlier than this.
        public var connectedSince: Date?
        public var appBuild: String
        /// The session is still in the fleet. `activity == nil` cannot say this: it also means
        /// a tab with no agent registered, whose transcript the phone can still read. A closed
        /// session's cannot be read at all (`unknown_session`), so nothing will ever retire a
        /// typed message's row; see `stage(of:)`.
        public var sessionOpen: Bool

        public init(
            session: UUID, activity: String?, waitingFor: String?, connection: String,
            connectedSince: Date?, appBuild: String, sessionOpen: Bool = true
        ) {
            self.session = session
            self.activity = activity
            self.waitingFor = waitingFor
            self.connection = connection
            self.connectedSince = connectedSince
            self.appBuild = appBuild
            self.sessionOpen = sessionOpen
        }
    }

    private struct Track {
        var sentAt: Date
        var acceptedAt: Date?
        var deliveredAt: Date?
        var failedAt: Date?
        /// Since when the session has been idle or waiting, continuously, while accepted.
        var quietSince: Date?
        /// Since when the session has been idle, continuously, while delivered.
        var idleSince: Date?
        var reported: Set<LostMessageStage> = []
    }

    public var thresholds: Thresholds
    private let clock: @Sendable () -> Date
    private var tracks: [UUID: Track] = [:]
    /// When the last observation ran, and when the phone last woke from a gap longer than
    /// `asleepAfter`. Every clock below starts no earlier than `awakeSince`, for the reason
    /// `connectedSince` gives: the phone could not hear `promptTyped` or fetch the transcript
    /// while iOS had it suspended. And `connectedSince` is not enough by itself, because a
    /// socket that died during the suspension still reads as connected on the first tick
    /// after waking.
    private var lastObservation: Date?
    private var awakeSince: Date?

    public init(thresholds: Thresholds = Thresholds(), clock: @escaping @Sendable () -> Date = { Date() }) {
        self.thresholds = thresholds
        self.clock = clock
    }

    /// Looks at the outbox now and returns the reports that have just become due.
    public mutating func observe(_ entries: [PromptOutboxEntry], context: Context) -> [LostMessageReport] {
        let now = clock()
        var due: [LostMessageReport] = []
        let woke = lastObservation.map { now.timeIntervalSince($0) >= thresholds.asleepAfter } ?? false
        if woke { awakeSince = now }
        lastObservation = now
        // An entry the outbox no longer holds is finished, one way or another.
        tracks = tracks.filter { id, _ in entries.contains { $0.id == id } }

        for entry in entries {
            var track = tracks[entry.id] ?? Track(sentAt: now)
            switch entry.state {
            case .sending:
                // Back to sending after an ack or a failure is a retry: the clocks start over.
                if track.acceptedAt != nil || track.failedAt != nil {
                    track = Track(sentAt: now, reported: track.reported)
                }
            case .accepted:
                track.acceptedAt = track.acceptedAt ?? now
            case .delivered:
                track.acceptedAt = track.acceptedAt ?? now
                track.deliveredAt = track.deliveredAt ?? now
            case .failed:
                track.failedAt = track.failedAt ?? now
            }

            // Idle seen before a suspension says nothing about the time asleep.
            if woke { track.quietSince = nil; track.idleSince = nil }
            let quiet = ["idle", "waiting"].contains(context.activity ?? "")
            let live = context.connectedSince != nil
            if case .accepted = entry.state, quiet, live {
                track.quietSince = track.quietSince ?? now
            } else {
                track.quietSince = nil
            }
            if case .delivered = entry.state, context.activity == "idle", live {
                track.idleSince = track.idleSince ?? now
            } else {
                track.idleSince = nil
            }

            if let stage = stage(of: entry, track, context, now), !track.reported.contains(stage) {
                track.reported.insert(stage)
                due.append(report(entry, track, stage, context, now))
            }
            tracks[entry.id] = track
        }
        return due
    }

    private func stage(
        of entry: PromptOutboxEntry, _ track: Track, _ context: Context, _ now: Date
    ) -> LostMessageStage? {
        let live = context.connectedSince
        let awake = awakeSince ?? .distantPast
        switch entry.state {
        case .sending:
            let since = max(track.sentAt, awake)
            return now.timeIntervalSince(since) >= thresholds.noAck ? .noAck : nil
        case .failed:
            switch entry.failureOrigin {
            // "No answer came" is not "the Mac does not have it". The link can die with the
            // frame written, and the Mac types it anyway and replays `promptTyped` on the
            // next link, which turns this entry `.delivered`. So it gets an unanswered send's
            // allowance, counted on a live link only: with no link that word cannot arrive.
            case .transport:
                guard let live else { return nil }
                let since = max(track.sentAt, live, awake)
                return now.timeIntervalSince(since) >= thresholds.noAck ? .noAck : nil
            case .mac: return .failed
            // Never sent, and the reader was told so: not a lost message.
            case .offline: return nil
            }
        case .accepted:
            guard let live else { return nil }
            if let quiet = track.quietSince,
               now.timeIntervalSince(quiet) >= thresholds.idleBeforeNeverDelivered {
                return .neverDelivered
            }
            let since = max(track.acceptedAt ?? now, live, awake)
            return now.timeIntervalSince(since) >= thresholds.neverDeliveredCeiling ? .neverDelivered : nil
        case .delivered:
            // Typed, and then the session closed: no transcript is left to show the turn, so
            // nothing can retire the row and every clock below would run out on a message the
            // Mac did type (the 2026-11-13 report: "…and then close this session"). `.accepted`
            // keeps its clocks on purpose, because closing a tab drops its queue untyped.
            guard context.sessionOpen, let live else { return nil }
            if let idle = track.idleSince, now.timeIntervalSince(idle) >= thresholds.neverApplied {
                return .neverApplied
            }
            let since = max(track.deliveredAt ?? now, live, awake)
            return now.timeIntervalSince(since) >= thresholds.neverAppliedCeiling ? .neverApplied : nil
        }
    }

    private func report(
        _ entry: PromptOutboxEntry, _ track: Track, _ stage: LostMessageStage,
        _ context: Context, _ now: Date
    ) -> LostMessageReport {
        var reason: String?
        if case .failed(let message) = entry.state { reason = message }
        return LostMessageReport(
            messageToken: entry.id, session: context.session, stage: stage.rawValue,
            failureReason: reason, textLength: entry.text.count,
            textPreview: String(entry.text.prefix(200)),
            sentAt: track.sentAt, acceptedAt: track.acceptedAt, deliveredAt: track.deliveredAt,
            failedAt: track.failedAt, detectedAt: now, activity: context.activity,
            waitingFor: context.waitingFor, connection: context.connection,
            appBuild: context.appBuild
        )
    }
}

/// The reports the phone has noticed and the Mac has not yet acked.
///
/// A report is worth keeping across a dropped link — the usual reason a message got lost is
/// that the link was bad — so each is minted a token once, at `enqueue`, and resent under that
/// same token until acked: the Mac dedupes on it, so a retry after a lost ack is free.
///
/// Capped, oldest dropped first: a phone that cannot reach its Mac for a day must not grow
/// this without bound, and the newest losses are the ones still worth investigating.
public struct LostMessageQueue: Equatable, Sendable {
    public struct Item: Equatable, Sendable {
        public let token: UUID
        public let report: LostMessageReport
    }

    public static let capacity = 50

    public private(set) var unsent: [Item] = []

    public init() {}

    @discardableResult
    public mutating func enqueue(_ report: LostMessageReport) -> UUID {
        let token = UUID()
        unsent.append(Item(token: token, report: report))
        if unsent.count > Self.capacity { unsent.removeFirst(unsent.count - Self.capacity) }
        return token
    }

    /// The Mac acked it. An unknown token is a no-op: a late ack for an item already dropped.
    public mutating func acknowledge(_ token: UUID) {
        unsent.removeAll { $0.token == token }
    }
}
