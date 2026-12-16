import Foundation

/// What happened to a landing. A result names what it answers: the merge it is about, or the
/// `source` and the main commit that were to be merged. One that answers something else, such as a
/// build from before a Retry, changes nothing.
public enum LandingEvent: Equatable, Sendable {
    /// `waves`: every closed wave that has not landed.
    case laneQuiet(tip: String, waves: Set<Int>)
    case turn(main: String)
    case built(String, from: String, main: String)
    case conflicted([String], from: String, main: String)
    /// Main already has everything in `from`.
    case nothingToLand(from: String, main: String)
    case resolved(String, from: String, main: String)
    case tested(GateVerdict, of: String)
    /// Its tests say nothing any more: the project has another test command now.
    case retest(of: String)
    case fixAssigned([String], of: String)
    case fixesClosed
    case notOurs(of: String)
    case landed(String)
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
    /// How many rounds of fixes a landing gets before another red test halts it.
    public static let mostFixRounds = 5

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

        /// The branch failed its tests, by what the logs say or for an agent to find out.
        func red(_ failures: [String]) {
            r.failures = failures
            if run.fixRounds < mostFixRounds {
                go(.triage)
            } else {
                go(.halted, reason: "the branch still fails its tests after \(run.fixRounds) fixes")
            }
        }

        switch event {
        case .built(_, let source, let main), .conflicted(_, let source, let main), .nothingToLand(let source, let main),
             .resolved(_, let source, let main):
            if source != run.source || main != run.mainTip { return run }
        case .tested(_, let merge), .retest(let merge), .fixAssigned(_, let merge), .notOurs(let merge), .landed(let merge):
            if merge != run.merge { return run }
        default:
            break
        }
        switch (run.stage, event) {
        case (.draining, .laneQuiet(let tip, let waves)):
            r.laneTip = tip
            r.source = tip
            r.waves = waves
            go(.queued)

        case (.queued, .turn(let main)):
            r.mainTip = main
            go(.merging)

        case (.merging, .built(let merge, _, _)):
            if run.passed {
                r.merge = merge
                go(.waitingForMain)
            } else {
                test(merge)
            }
        case (.merging, .conflicted(let paths, _, _)):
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

        // Tested even in a rebuild: what an agent wrote here, no test has seen.
        case (.conflict, .resolved(let merge, _, _)):
            r.source = merge
            test(merge)

        case (.testing, .retest(let merge)), (.retesting, .retest(let merge)), (.testingMain, .retest(let merge)), (.waitingForMain, .retest(let merge)):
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
            red(failures)
        case (.retesting, .tested(.undecided, _)), (.testingMain, .tested(.undecided, _)):
            red([])
        case (.retesting, .tested(.mainIsRed(let failures), _)), (.testingMain, .tested(.mainIsRed(let failures), _)):
            r.failures = failures
            go(.waitingForMain)

        // With no task to close, `fixing` would never end.
        case (.triage, .fixAssigned(let tasks, _)) where !tasks.isEmpty:
            r.fixes = tasks
            r.fixRounds += 1
            go(.fixing)
        case (.triage, .notOurs):
            go(.waitingForMain)
        case (.fixing, .fixesClosed):
            startOver()
        // Even with fixes open: a person asked for it, and one that was deleted never closes.
        case (.fixing, .retry):
            startOver()
            r.fixRounds = 0

        case (.waitingForMain, .landed):
            go(.landed)
        case (.waitingForMain, .mainMoved(let main, let touchesOurs)) where main != run.mainTip:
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
            r.fixRounds = 0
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
