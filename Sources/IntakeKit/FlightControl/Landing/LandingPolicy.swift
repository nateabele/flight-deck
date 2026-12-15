import Foundation

/// What happened to a landing. A result names the merge it is about, so that a late one cannot
/// count for another merge.
public enum LandingEvent: Equatable, Sendable {
    /// `waves`: every closed wave that has not landed.
    case laneQuiet(tip: String, waves: Set<Int>)
    case turn(main: String)
    /// The merge of the run's `source` with `main`.
    case built(String, main: String)
    case conflicted([String])
    /// Main already has everything on the branch.
    case nothingToLand
    case resolved(String)
    case tested(GateVerdict, of: String)
    case fixAssigned([String])
    case fixesClosed
    case notOurs
    case landed
    case mainMoved(to: String, touchesOurs: Bool)
    /// A file that no agent holds stops the landing. Empty when that is over and only agents are
    /// still in the way, so the run stops asking for you.
    case inTheWay(String)
    /// `open`: which of the run's `fixes` are not closed yet.
    case retry(open: [String])
    case failed(String)
}

/// The landing state machine. It decides and does nothing else.
public enum LandingPolicy {
    /// How often main may move in a way that costs another test before the landing halts.
    public static let mostAttempts = 3
    /// How many merges in a row may go untested because main moved elsewhere.
    public static let mostRebuilds = 10
    /// How often one landing may conflict before it halts.
    public static let mostConflicts = 3

    /// The run after `event`. An event that does not fit the stage changes nothing: after an app
    /// restart one can arrive late or twice.
    public static func next(_ run: LandingRun, _ event: LandingEvent, at: Date) -> LandingRun {
        var r = run
        func go(_ stage: LandingStage, reason: String? = nil) {
            r.stage = stage
            r.since = at
            r.reason = reason
            if stage == .waitingForMain {
                r.waitingSince = r.waitingSince ?? at
            } else if stage != .merging || !r.passed {
                r.waitingSince = nil
            }
        }
        /// For a merge that no test has seen.
        func test(_ merge: String) {
            r.merge = merge
            r.passed = false
            r.gates = []
            r.rebuilds = 0
            r.conflicts = []
            r.failures = []
            go(.testing)
        }
        func startOver() {
            r.startOver()
            r.since = at
        }

        if case .tested(_, let merge) = event, merge != run.merge { return run }
        switch (run.stage, event) {
        case (.draining, .laneQuiet(let tip, let waves)):
            r.laneTip = tip
            r.source = tip
            r.waves = waves
            go(.queued)

        case (.queued, .turn(let main)):
            r.mainTip = main
            go(.merging)

        case (.merging, .built(let merge, let main)) where main == run.mainTip:
            if run.passed {
                r.merge = merge
                go(.waitingForMain)
            } else {
                test(merge)
            }
        case (.merging, .conflicted(let paths)):
            r.conflicts = paths
            r.conflictCount += 1
            r.passed = false
            if r.conflictCount < mostConflicts {
                go(.conflict)
            } else {
                go(.halted, reason: "main and the branch conflicted \(r.conflictCount) times")
            }
        case (.merging, .nothingToLand):
            go(.landed)

        // Tested even in a rebuild: what an agent wrote here, no test has seen. The run's own `source`
        // is the answer to an earlier conflict, come late.
        case (.conflict, .resolved(let merge)) where merge != run.source:
            r.source = merge
            test(merge)

        // `again` in `retesting` is a third run and changes nothing here. In `testingMain` it comes
        // when the failure pattern was changed meanwhile.
        case (.testing, .tested(.again, _)), (.testingMain, .tested(.again, _)):
            go(.retesting)
        case (.retesting, .tested(.testMain, _)):
            go(.testingMain)
        case (.testing, .tested(.pass, _)), (.retesting, .tested(.pass, _)), (.testingMain, .tested(.pass, _)):
            r.passed = true
            go(.waitingForMain)
        case (.retesting, .tested(.ours(let failures), _)), (.testingMain, .tested(.ours(let failures), _)):
            r.failures = failures
            go(.triage)
        case (.retesting, .tested(.undecided, _)), (.testingMain, .tested(.undecided, _)):
            go(.triage)
        case (.retesting, .tested(.mainIsRed(let failures), _)), (.testingMain, .tested(.mainIsRed(let failures), _)):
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
        // The way out when a fix will never close, such as a deleted task.
        case (.fixing, .retry(let open)):
            r.fixes = run.fixes.filter(open.contains)
            if r.fixes.isEmpty { startOver() }

        case (.waitingForMain, .landed):
            go(.landed)
        case (.waitingForMain, .mainMoved(let main, let touchesOurs)):
            if run.passed, !touchesOurs, run.rebuilds < mostRebuilds {
                r.rebuilds += 1
            } else {
                // Past `mostRebuilds` this counts as well: a main that never rests would otherwise
                // keep the landing going for ever.
                r.attempts += 1
                if r.attempts >= mostAttempts {
                    go(.halted, reason: touchesOurs ? "main changed the same files \(r.attempts) times"
                                                    : "main moved on \(r.attempts) times after the tests")
                    return r
                }
                r.rebuilds = 0
                r.passed = false
            }
            r.mainTip = main
            r.merge = nil
            go(.merging)
        case (.waitingForMain, .inTheWay(let what)):
            r.reason = what.isEmpty ? nil : what

        case (.halted, .retry(let open)):
            let fixes = run.fixes.filter(open.contains)
            if fixes.isEmpty {
                startOver()
            } else {
                r.fixes = fixes
                go(.fixing)
            }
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
    ///
    /// `halted` is the lane's halted run, if it has one. What that run had is not tried again by
    /// itself: only a wave that closed since starts a new landing, or commits it did not have. A
    /// person's Retry is the `retry` event and does not ask here.
    public static func due(ahead: Bool, closedWaves: Set<Int>, landedWaves: Set<Int>, canWork: Bool,
                           tip: String, halted: LandingRun?) -> Bool {
        guard ahead else { return false }
        if !closedWaves.subtracting(landedWaves).isSubset(of: halted?.waves ?? []) { return true }
        guard !canWork else { return false }
        guard let halted else { return true }
        // It halted before it took a tip, so nothing can be called new. Starting anyway would halt
        // and start again at every pass.
        guard let had = halted.laneTip else { return false }
        return tip != had
    }
}
