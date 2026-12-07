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
    public var nudges: Int = 0
    public var nudged: Bool = false
    public var transcriptAt: Date?
    public init(task: String) { self.task = task }

    // Claims saved before `dialog` existed decode with 0.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        task = try c.decode(String.self, forKey: .task)
        silent = try c.decode(TimeInterval.self, forKey: .silent)
        noOutput = try c.decode(TimeInterval.self, forKey: .noOutput)
        dialog = try c.decodeIfPresent(TimeInterval.self, forKey: .dialog) ?? 0
        gone = try c.decode(TimeInterval.self, forKey: .gone)
        nudges = try c.decode(Int.self, forKey: .nudges)
        nudged = try c.decode(Bool.self, forKey: .nudged)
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
    /// BLOCKED, a need, a hand-off, or an account over its limit.
    public var exempt: Bool
    public var transcriptAt: Date?
    public init(tabExists: Bool, processDead: Bool, working: Bool, atDialog: Bool, exempt: Bool, transcriptAt: Date?) {
        self.tabExists = tabExists; self.processDead = processDead; self.working = working
        self.atDialog = atDialog; self.exempt = exempt; self.transcriptAt = transcriptAt
    }
}

public enum LeaseVerdict: Equatable, Sendable { case live, nudge, stalled(String), reclaim(String) }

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

    public static func step(_ state: inout LeaseState, _ reading: LeaseReading, elapsed: TimeInterval) -> LeaseVerdict {
        let dt = min(max(elapsed, 0), maxStep)

        // Growth: the first dated reading is the baseline and counts; a nil reading never does.
        let grew = reading.transcriptAt != nil && reading.transcriptAt != state.transcriptAt
        if let at = reading.transcriptAt { state.transcriptAt = at }

        // 1. Output resets every clock.
        if grew {
            state.silent = 0; state.noOutput = 0; state.gone = 0; state.dialog = 0; state.nudged = false
        }

        // 2. Exempt.
        if reading.exempt {
            state.silent = 0; state.gone = 0; state.noOutput = 0; state.dialog = 0; state.nudged = false
            return .live
        }

        // 3. Gone: no tab, or a dead process that wrote nothing new.
        if !reading.tabExists || (reading.processDead && !grew) {
            state.noOutput = 0; state.dialog = 0
            state.gone += dt
            let why = reading.tabExists ? "its process ended" : "its tab closed"
            return state.gone >= goneGrace ? .reclaim(why) : .stalled(why)
        }
        state.gone = 0

        // 4. Working: never reclaimed. Only working time counts toward the no-output stall.
        if reading.working {
            state.silent = 0; state.dialog = 0; state.nudged = false
            if !grew { state.noOutput += dt }
            return state.noOutput >= reclaimAfter ? .stalled("no output for 60 minutes, still running") : .live
        }
        state.noOutput = 0

        // 6. At a dialog: never reclaimed, and its time never counts toward the silent ladder.
        if reading.atDialog {
            state.silent = 0; state.nudged = false
            if !grew { state.dialog += dt }
            return state.dialog >= stalledAfter ? .stalled("waiting at a dialog for 30 minutes") : .live
        }
        state.dialog = 0

        // 5. Silent.
        if !grew { state.silent += dt }
        if state.silent == 0 { state.nudged = false }

        // 7. The ladder.
        if state.silent >= reclaimAfter { return .reclaim("silent for 60 minutes") }
        if state.silent >= stalledAfter { return .stalled("silent for 30 minutes") }
        if state.silent >= nudgeAfter, !state.nudged, state.nudges < maxNudges {
            state.nudged = true
            state.nudges += 1
            return .nudge
        }
        return .live
    }
}
