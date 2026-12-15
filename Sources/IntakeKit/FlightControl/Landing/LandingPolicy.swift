import Foundation

/// What happened to a landing.
public enum LandingEvent: Equatable, Sendable {
    case laneQuiet(tip: String)
    case turn(main: String)
    case built(String)
    case conflicted([String])
    /// Main already has everything on the branch.
    case nothingToLand
    case resolved(String)
    case tested(GateVerdict)
    case fixAssigned([String])
    case fixesClosed
    case notOurs
    case landed
    case mainMoved(to: String, touchesOurs: Bool)
    /// A file that no agent holds stops the landing. Empty when that is over and only agents are
    /// still in the way, so the run stops asking for you.
    case inTheWay(String)
    case retry
    case failed(String)
}

/// The landing state machine. It decides and does nothing else.
public enum LandingPolicy {
    /// How often main may change the landing's own files before it halts.
    public static let mostAttempts = 3
    /// How many merges in a row may go untested because main moved elsewhere.
    public static let mostRebuilds = 10

    /// The run after `event`. An event that does not fit the stage changes nothing: after an app
    /// restart one can arrive late or twice.
    public static func next(_ run: LandingRun, _ event: LandingEvent, at: Date) -> LandingRun {
        var r = run
        func go(_ stage: LandingStage, reason: String? = nil) {
            r.stage = stage
            r.since = at
            r.reason = reason
        }
        /// For a merge that no test has seen.
        func test(_ merge: String) {
            r.merge = merge
            r.gates = []
            r.rebuilds = 0
            r.conflicts = []
            r.failures = []
            go(.testing)
        }
        /// The lane is about to change, so nothing known about the old merge may carry over. A
        /// `rebuilds` left here would put the lane's new commits on main untested.
        func startOver() {
            r.laneTip = nil
            r.mainTip = nil
            r.merge = nil
            r.gates = []
            r.attempts = 0
            r.rebuilds = 0
            r.conflicts = []
            r.failures = []
            r.fixes = []
            go(.draining)
        }

        switch (run.stage, event) {
        case (.draining, .laneQuiet(let tip)):
            r.laneTip = tip
            go(.queued)

        case (.queued, .turn(let main)):
            r.mainTip = main
            go(.merging)

        case (.merging, .built(let merge)):
            if run.rebuilds > 0 {
                r.merge = merge
                go(.waitingForMain)
            } else {
                test(merge)
            }
        case (.merging, .conflicted(let paths)):
            r.conflicts = paths
            go(.conflict)
        case (.merging, .nothingToLand):
            go(.landed)

        // Tested even in a rebuild: what an agent wrote here, no test has seen.
        case (.conflict, .resolved(let merge)):
            test(merge)

        case (.testing, .tested(.again)):
            go(.retesting)
        case (.retesting, .tested(.testMain)):
            go(.testingMain)
        case (.testing, .tested(.pass)), (.retesting, .tested(.pass)), (.testingMain, .tested(.pass)):
            go(.waitingForMain)
        case (.retesting, .tested(.ours(let failures))), (.testingMain, .tested(.ours(let failures))):
            r.failures = failures
            go(.triage)
        case (.retesting, .tested(.undecided)), (.testingMain, .tested(.undecided)):
            go(.triage)
        case (.retesting, .tested(.mainIsRed(let failures))), (.testingMain, .tested(.mainIsRed(let failures))):
            r.failures = failures
            go(.waitingForMain)

        // With no task to close, `fixing` would never end.
        case (.triage, .fixAssigned(let tasks)) where !tasks.isEmpty:
            r.fixes = tasks
            go(.fixing)
        case (.triage, .notOurs):
            go(.waitingForMain)
        case (.fixing, .fixesClosed):
            startOver()

        case (.waitingForMain, .landed):
            go(.landed)
        case (.waitingForMain, .mainMoved(let main, let touchesOurs)):
            r.mainTip = main
            r.merge = nil
            if touchesOurs {
                r.attempts += 1
                r.rebuilds = 0
                if r.attempts >= mostAttempts {
                    go(.halted, reason: "main changed the same files \(r.attempts) times")
                } else {
                    go(.merging)
                }
            } else {
                // Past the limit the next merge is tested, not halted: no one change of main was
                // in the way, but together they are more than a test should be skipped for.
                r.rebuilds = run.rebuilds < mostRebuilds ? run.rebuilds + 1 : 0
                go(.merging)
            }
        // `since` stays: this repeats every pass, and the 30 minute limit counts from it.
        case (.waitingForMain, .inTheWay(let what)):
            r.reason = what.isEmpty ? nil : what

        case (.halted, .retry):
            startOver()
        case (.halted, .failed), (.landed, .failed):
            return run
        case (_, .failed(let reason)):
            go(.halted, reason: reason)

        default:
            return run
        }
        return r
    }

    /// Whether a lane with commits main lacks should land now: at the end of a wave, and when the
    /// lane can do nothing more. The second covers the last wave, fixes, and tasks outside any wave.
    public static func due(ahead: Bool, closedWaves: Set<Int>, landedWaves: Set<Int>, canWork: Bool) -> Bool {
        ahead && (!closedWaves.isSubset(of: landedWaves) || !canWork)
    }
}
