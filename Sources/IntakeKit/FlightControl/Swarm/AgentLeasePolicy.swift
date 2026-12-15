import Foundation

/// What the lease has counted for one claim. Counted seconds, not dates: app downtime and sleep
/// never count. Persisted with the claim, so a restart keeps the counts.
public struct LeaseState: Codable, Equatable, Sendable {
    public var task: String
    public var silent: TimeInterval = 0
    public var noOutput: TimeInterval = 0
    /// Seconds spent at a dialog; reset by output and by any other state.
    public var dialog: TimeInterval = 0
    public var gone: TimeInterval = 0
    /// Nudges delivered for this claim.
    public var nudges: Int = 0
    /// A nudge was delivered in this silent spell.
    public var nudged: Bool = false
    /// Seconds since that nudge, counted only while the agent could be reached.
    public var sinceNudge: TimeInterval = 0
    /// Seconds its requests have kept failing, automatic retries included.
    public var failing: TimeInterval = 0
    /// Of those, the seconds since an error last stood.
    public var errorFree: TimeInterval = 0
    public var transcriptAt: Date?
    public init(task: String) { self.task = task }

    // Claims saved before a clock existed decode it as 0.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        task = try c.decode(String.self, forKey: .task)
        silent = try c.decode(TimeInterval.self, forKey: .silent)
        noOutput = try c.decode(TimeInterval.self, forKey: .noOutput)
        dialog = try c.decodeIfPresent(TimeInterval.self, forKey: .dialog) ?? 0
        gone = try c.decode(TimeInterval.self, forKey: .gone)
        nudges = try c.decode(Int.self, forKey: .nudges)
        nudged = try c.decode(Bool.self, forKey: .nudged)
        sinceNudge = try c.decodeIfPresent(TimeInterval.self, forKey: .sinceNudge) ?? 0
        failing = try c.decodeIfPresent(TimeInterval.self, forKey: .failing) ?? 0
        errorFree = try c.decodeIfPresent(TimeInterval.self, forKey: .errorFree) ?? 0
        transcriptAt = try c.decodeIfPresent(Date.self, forKey: .transcriptAt)
    }
}

/// One look at an agent's tab, process and transcript.
public struct LeaseReading: Equatable, Sendable {
    public var tabExists: Bool
    public var processDead: Bool
    public var working: Bool
    /// Activity is `.waiting`.
    public var atDialog: Bool
    /// BLOCKED, a need, or a hand-off.
    public var exempt: Bool
    public var transcriptAt: Date?
    /// The agent is known to be idle and a prompt can get to it. False says nothing about the agent.
    public var reachable: Bool
    /// Why it has no usage left, in words for the person reading it; nil while it has some.
    public var limited: String?
    /// Its last request ended in an API error that is not a usage limit.
    public var failing: Bool
    /// Flight Deck reads what the agent writes, so one that says it is blocked is known to be.
    public var readable: Bool
    public init(tabExists: Bool, processDead: Bool, working: Bool, atDialog: Bool, exempt: Bool, transcriptAt: Date?,
                reachable: Bool = true, limited: String? = nil, failing: Bool = false,
                readable: Bool = true) {
        self.tabExists = tabExists; self.processDead = processDead; self.working = working
        self.atDialog = atDialog; self.exempt = exempt; self.transcriptAt = transcriptAt
        self.reachable = reachable; self.limited = limited; self.failing = failing; self.readable = readable
    }

    /// The agent sits idle where a nudge would reach it and make sense.
    public var takesNudge: Bool {
        tabExists && !processDead && !working && !atDialog && !exempt && reachable && limited == nil && !failing
    }
}

public enum LeaseVerdict: Equatable, Sendable {
    case live
    /// A closed tab or an ended process, not yet for long enough to be believed.
    case grace
    /// `alert` is false while the person need not be told.
    case stalled(String, alert: Bool)
    case reclaim(String)
}

/// Decides when a silent or dead agent is nudged, shown Stalled, or has its task returned.
/// Rules run in order and the first match wins; the order is binding, because a wrong
/// answer takes work from a healthy agent.
public enum AgentLeasePolicy {
    public static let nudgeAfter: TimeInterval = 900
    public static let stalledAfter: TimeInterval = 1_800
    public static let reclaimAfter: TimeInterval = 3_600
    public static let goneGrace: TimeInterval = 120
    public static let maxStep: TimeInterval = 60
    public static let maxNudges = 3
    /// What an agent always has to answer a delivered nudge before silence takes its task.
    public static let nudgeToReclaim: TimeInterval = reclaimAfter - nudgeAfter
    public static let failingStalledAfter: TimeInterval = 600
    public static let failingAlertAfter: TimeInterval = 1_800
    /// Without a standing error for this long, its requests work again: idle (longer than the moment
    /// in which a retry starts), or working (longer than an agent retries one request by itself).
    static let recoveredIdle: TimeInterval = 40
    static let recoveredWorking: TimeInterval = 300

    public static func step(_ state: inout LeaseState, _ reading: LeaseReading, elapsed: TimeInterval) -> LeaseVerdict {
        let dt = min(max(elapsed, 0), maxStep)

        // Growth: the first dated reading is the baseline and counts; a nil reading never does.
        let grew = reading.transcriptAt != nil && reading.transcriptAt != state.transcriptAt
        if let at = reading.transcriptAt { state.transcriptAt = at }

        // 1. Output resets every clock but the failing one, which a retry's own writing must not end.
        if grew { resetClocks(&state) }
        let failing = countFailing(&state, reading, dt)

        // 2. Exempt.
        if reading.exempt {
            resetClocks(&state)
            state.failing = 0; state.errorFree = 0
            return .live
        }

        // 3. Gone: no tab, or a dead process that wrote nothing new. Whatever its account says.
        if !reading.tabExists || (reading.processDead && !grew) {
            state.noOutput = 0; state.dialog = 0
            state.gone += dt
            let why = reading.tabExists ? "its process ended" : "its tab closed"
            return state.gone >= goneGrace ? .reclaim(why) : .grace
        }
        state.gone = 0

        // 4. At a dialog: never reclaimed, and its time never counts toward the silent ladder. Ahead of
        // everything below, because only the person can end it.
        if reading.atDialog {
            state.silent = 0; state.noOutput = 0; state.nudged = false; state.sinceNudge = 0
            if !grew { state.dialog += dt }
            return state.dialog >= stalledAfter ? .stalled("waiting at a dialog for 30 minutes", alert: true) : .live
        }
        state.dialog = 0

        // 5. Out of usage or failing: never reclaimed for silence. An agent at work on an account near
        // its limit is still at work.
        if let limited = reading.limited {
            resetClocks(&state)
            return reading.working ? .live : .stalled(limited, alert: false)
        }
        if failing {
            resetClocks(&state)
            guard state.failing >= failingStalledAfter else { return .live }
            return .stalled("its requests keep failing", alert: state.failing >= failingAlertAfter)
        }

        // 6. Working: never reclaimed. Only working time counts toward the no-output stall.
        if reading.working {
            state.silent = 0; state.nudged = false; state.sinceNudge = 0
            if !grew { state.noOutput += dt }
            return state.noOutput >= reclaimAfter ? .stalled("no output for 60 minutes, still running", alert: true) : .live
        }
        state.noOutput = 0

        // 7. Silent.
        if !grew { state.silent += dt }
        if state.silent == 0 { state.nudged = false; state.sinceNudge = 0 }
        if state.nudged, reading.reachable { state.sinceNudge += dt }

        // 8. The ladder. Silence alone takes nothing: the agent must have had a nudge of this spell
        // for `nudgeToReclaim`, or have used up its nudges before it. And one whose words cannot be read
        // may have said that it is blocked.
        let warned = state.nudged ? state.sinceNudge >= nudgeToReclaim : state.nudges >= maxNudges
        if state.silent >= reclaimAfter, reading.reachable, reading.readable, warned { return .reclaim("silent for 60 minutes") }
        if state.silent >= stalledAfter { return .stalled("silent for 30 minutes", alert: true) }
        return .live
    }

    private static func resetClocks(_ state: inout LeaseState) {
        state.silent = 0; state.noOutput = 0; state.gone = 0; state.dialog = 0
        state.nudged = false; state.sinceNudge = 0
    }

    /// Counts the failing spell; true while in one. A spell starts when the agent stops on an error,
    /// and lasts through the retries until its requests are seen to work.
    private static func countFailing(_ state: inout LeaseState, _ reading: LeaseReading, _ dt: TimeInterval) -> Bool {
        if reading.failing, !reading.working {
            state.failing += dt
            state.errorFree = 0
            return true
        }
        guard state.failing > 0 else { return false }
        state.failing += dt
        state.errorFree += dt
        guard state.errorFree >= (reading.working ? recoveredWorking : recoveredIdle) else { return true }
        state.failing = 0
        state.errorFree = 0
        return false
    }

    /// Whether to nudge the agent now. Nothing is counted until `nudgeDelivered`.
    public static func nudgeDue(_ state: LeaseState, _ reading: LeaseReading) -> Bool {
        reading.takesNudge && state.silent >= nudgeAfter && !state.nudged && state.nudges < maxNudges
    }

    /// The agent got the nudge. One counted late, after the silence it was for, is still one of the
    /// claim's nudges, but is no warning in the next silence.
    public static func nudgeDelivered(_ state: inout LeaseState) {
        state.nudges += 1
        guard state.silent >= nudgeAfter else { return }
        state.nudged = true
        state.sinceNudge = 0
    }
}
