import XCTest
@testable import IntakeKit

final class LandingPolicyTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_790_000_000)
    private let t1 = Date(timeIntervalSince1970: 1_790_000_060)

    private func run(_ stage: LandingStage, _ change: (inout LandingRun) -> Void = { _ in }) -> LandingRun {
        var r = LandingRun(project: "/p/A", intake: UUID(), swarm: UUID(), title: "History", branch: "fc/history-1a2b3c4d",
                           worktree: "/p/A.fc/history-1a2b3c4d", waves: [2], stage: stage, since: t0, startedAt: t0,
                           laneTip: "lane", source: "lane", mainTip: "main")
        change(&r)
        return r
    }

    private func next(_ run: LandingRun, _ events: LandingEvent...) -> LandingRun {
        events.reduce(run) { LandingPolicy.next($0, $1, at: t1) }
    }

    /// Passed, and waiting for main.
    private func passed(_ change: (inout LandingRun) -> Void = { _ in }) -> LandingRun {
        run(.waitingForMain) { $0.merge = "M"; $0.passed = true; $0.gates = [UUID()]; $0.waitingSince = t0; change(&$0) }
    }

    /// Red because main is red: it may land, and no test of it was ever green.
    private func letThrough() -> LandingRun {
        next(run(.testingMain) { $0.merge = "M"; $0.gates = [UUID(), UUID()] }, .tested(.mainIsRed(["t"]), of: "M"))
    }

    /// One of each event that fits a run with `merge` M0 on main, so a test can try them all.
    private let everyEvent: [LandingEvent] = [
        .laneQuiet(tip: "l2", waves: [3]), .turn(main: "m2"), .built("M1", main: "main"), .conflicted(["a.swift"]),
        .nothingToLand, .resolved("M1"), .tested(.pass, of: "M0"), .tested(.again, of: "M0"), .tested(.testMain, of: "M0"),
        .tested(.ours(["t"]), of: "M0"), .tested(.mainIsRed(["t"]), of: "M0"), .tested(.undecided, of: "M0"),
        .fixAssigned(["A-1"]), .fixesClosed, .notOurs, .landed, .mainMoved(to: "m2", touchesOurs: false),
        .mainMoved(to: "m2", touchesOurs: true), .inTheWay("README.md"), .retry(open: []), .failed("git is gone")
    ]

    // MARK: The way through

    func testAQuietLaneWaitsItsTurn() {
        let r = next(run(.draining), .laneQuiet(tip: "l2", waves: [2, 3]))
        XCTAssertEqual(r.stage, .queued)
        XCTAssertEqual([r.laneTip, r.source], ["l2", "l2"])
        XCTAssertEqual(r.waves, [2, 3], "a wave that closed while the lane drained lands with it")
        XCTAssertEqual(r.wave, 3)
        XCTAssertEqual(r.since, t1)
        XCTAssertEqual(r.startedAt, t0)
    }

    func testItsTurnMergesWithMain() {
        let r = next(run(.queued), .turn(main: "m2"))
        XCTAssertEqual(r.stage, .merging)
        XCTAssertEqual(r.mainTip, "m2")
    }

    func testABuiltMergeIsTested() {
        let r = next(run(.merging), .built("M", main: "main"))
        XCTAssertEqual(r.stage, .testing)
        XCTAssertEqual(r.merge, "M")
    }

    func testAConflictIsResolvedAndThenTested() {
        let stuck = next(run(.merging), .conflicted(["a.swift", "b.swift"]))
        XCTAssertEqual(stuck.stage, .conflict)
        XCTAssertEqual(stuck.conflicts, ["a.swift", "b.swift"])
        let r = next(stuck, .resolved("M"))
        XCTAssertEqual(r.stage, .testing)
        XCTAssertEqual(r.merge, "M")
        XCTAssertEqual(r.conflicts, [])
    }

    func testNothingToLandIsLanded() {
        XCTAssertEqual(next(run(.merging), .nothingToLand).stage, .landed)
    }

    func testEachVerdictLeadsSomewhere() {
        func after(_ stage: LandingStage, _ verdict: GateVerdict) -> LandingRun {
            next(run(stage) { $0.merge = "M" }, .tested(verdict, of: "M"))
        }
        XCTAssertEqual(after(.testing, .pass).stage, .waitingForMain)
        XCTAssertTrue(after(.testing, .pass).passed)
        XCTAssertEqual(after(.testing, .again).stage, .retesting)
        XCTAssertEqual(after(.retesting, .pass).stage, .waitingForMain)
        XCTAssertEqual(after(.retesting, .again).stage, .retesting, "a third run")
        XCTAssertEqual(after(.retesting, .testMain).stage, .testingMain)
        // Main's result is cached, so the second run can settle it with no `testingMain`.
        for stage in [LandingStage.retesting, .testingMain] {
            let ours = after(stage, .ours(["testA"]))
            XCTAssertEqual(ours.stage, .triage)
            XCTAssertEqual(ours.failures, ["testA"])
            XCTAssertEqual(after(stage, .undecided).stage, .triage)
            let red = after(stage, .mainIsRed(["testB"]))
            XCTAssertEqual(red.stage, .waitingForMain)
            XCTAssertEqual(red.failures, ["testB"])
            XCTAssertFalse(red.needsYou)
            XCTAssertFalse(red.passed)
        }
    }

    /// A failure pattern changed while main is being tested can ask for a third run.
    func testAThirdRunAskedForWhileMainIsTested() {
        let r = next(run(.testingMain) { $0.merge = "M" }, .tested(.again, of: "M"))
        XCTAssertEqual(r.stage, .retesting)
        XCTAssertEqual(next(r, .tested(.pass, of: "M")).stage, .waitingForMain)
    }

    func testOneRedRunNeverBlamesTheBranch() {
        for verdict in [GateVerdict.ours(["t"]), .mainIsRed(["t"]), .undecided, .testMain] {
            let r = run(.testing) { $0.merge = "M" }
            XCTAssertEqual(next(r, .tested(verdict, of: "M")), r)
        }
    }

    func testALateResultForAnotherMergeChangesNothing() {
        let testingM2 = next(passed { $0.merge = "M1" }, .mainMoved(to: "m2", touchesOurs: true), .built("M2", main: "m2"))
        XCTAssertEqual(testingM2.stage, .testing)
        XCTAssertEqual(next(testingM2, .tested(.pass, of: "M1")), testingM2)
        XCTAssertEqual(next(testingM2, .tested(.pass, of: "M2")).stage, .waitingForMain)

        let merging = next(passed { $0.merge = "M1" }, .mainMoved(to: "m2", touchesOurs: false))
        XCTAssertEqual(next(merging, .built("M1", main: "main")), merging, "built on the main before")

        let first = next(run(.merging), .conflicted(["a"]), .resolved("R1"), .tested(.pass, of: "R1"))
        let second = next(first, .mainMoved(to: "m2", touchesOurs: true), .conflicted(["b"]))
        XCTAssertEqual(next(second, .resolved("R1")), second, "the answer to the first conflict")
        XCTAssertEqual(next(second, .resolved("R2")).stage, .testing)
    }

    func testAnAssignedFixIsWaitedForAndHoldsNoClaims() {
        let r = next(run(.triage), .fixAssigned(["A-1", "A-2"]))
        XCTAssertEqual(r.stage, .fixing)
        XCTAssertEqual(r.fixes, ["A-1", "A-2"])
        XCTAssertEqual(LandingStage.allCases.filter { !$0.holdsClaims }, [.fixing, .landed, .halted])
    }

    /// With no task to close, `fixing` would never end.
    func testAnEmptyFixIsNoFix() {
        let r = run(.triage)
        XCTAssertEqual(next(r, .fixAssigned([])), r)
    }

    func testClosedFixesStartOver() {
        let r = next(run(.fixing) {
            $0.laneTip = "lane"; $0.mainTip = "main"; $0.merge = "M"; $0.gates = [UUID(), UUID()]
            $0.attempts = 2; $0.rebuilds = 4; $0.conflictCount = 2; $0.passed = true; $0.waitingSince = t0; $0.failures = ["t"]; $0.fixes = ["A-1"]
        }, .fixesClosed)
        XCTAssertEqual(r.stage, .draining)
        XCTAssertEqual([r.attempts, r.rebuilds, r.conflictCount, r.gates.count, r.failures.count, r.fixes.count], [0, 0, 0, 0, 0, 0])
        XCTAssertEqual([r.laneTip, r.source, r.mainTip, r.merge], [nil, nil, nil, nil])
        XCTAssertFalse(r.passed)
        XCTAssertNil(r.waitingSince)
        XCTAssertEqual(r.wave, 2)
        XCTAssertEqual(r.since, t1)
    }

    func testAFailureThatIsNotOursLands() {
        let r = next(run(.triage) { $0.merge = "M" }, .notOurs)
        XCTAssertEqual(r.stage, .waitingForMain)
        XCTAssertEqual(r.merge, "M")
        XCTAssertFalse(r.passed)
    }

    func testLanded() {
        let r = next(run(.waitingForMain) { $0.merge = "M"; $0.reason = "README.md" }, .landed)
        XCTAssertEqual(r.stage, .landed)
        XCTAssertNil(r.reason)
        XCTAssertFalse(r.needsYou)
    }

    // MARK: Main moves

    func testMainMovingElsewhereIsRebuiltAndNotTested() {
        let moved = next(passed { $0.attempts = 1 }, .mainMoved(to: "m2", touchesOurs: false))
        XCTAssertEqual(moved.stage, .merging)
        XCTAssertEqual([moved.rebuilds, moved.attempts], [1, 1])
        XCTAssertEqual(moved.mainTip, "m2")
        XCTAssertNil(moved.merge, "the old merge can no longer land")
        let r = next(moved, .built("M2", main: "m2"))
        XCTAssertEqual(r.stage, .waitingForMain)
        XCTAssertEqual(r.merge, "M2")
        XCTAssertTrue(r.passed)
    }

    func testMainChangingOurFilesIsTestedAgain() {
        let moved = next(passed { $0.rebuilds = 3 }, .mainMoved(to: "m2", touchesOurs: true))
        XCTAssertEqual(moved.stage, .merging)
        XCTAssertEqual([moved.attempts, moved.rebuilds], [1, 0])
        let r = next(moved, .built("M2", main: "m2"))
        XCTAssertEqual(r.stage, .testing)
        XCTAssertFalse(r.passed)
        XCTAssertEqual(r.gates, [], "a run of the old merge must not be judged with the new one's")
    }

    /// Main was red, so the branch was never seen green. The commit that moved main can be the fix
    /// that shows what the branch broke.
    func testARunThatNeverPassedIsTestedWhereverMainMoves() {
        let byAgent = next(run(.triage) { $0.merge = "M" }, .notOurs)
        for waiting in [letThrough(), byAgent] {
            for touches in [false, true] {
                let moved = next(waiting, .mainMoved(to: "m2", touchesOurs: touches))
                XCTAssertEqual([moved.attempts, moved.rebuilds], [1, 0])
                XCTAssertEqual(next(moved, .built("M2", main: "m2")).stage, .testing)
            }
        }
        var r = letThrough()
        for n in 1...2 {
            r = next(r, .mainMoved(to: "m\(n)", touchesOurs: false), .built("M\(n)", main: "m\(n)"), .tested(.again, of: "M\(n)"),
                     .tested(.mainIsRed(["t"]), of: "M\(n)"))
            XCTAssertEqual(r.stage, .waitingForMain)
        }
        r = next(r, .mainMoved(to: "m3", touchesOurs: false))
        XCTAssertEqual(r.stage, .halted)
        XCTAssertEqual(r.reason, "main moved on 3 times after the tests")
    }

    func testTheThirdAttemptHalts() {
        var r = passed()
        for n in 1...2 {
            r = next(r, .mainMoved(to: "m\(n)", touchesOurs: true))
            XCTAssertEqual(r.stage, .merging)
            r = next(r, .built("M\(n)", main: "m\(n)"), .tested(.pass, of: "M\(n)"))
            // A rebuild in between is not a fresh start.
            r = next(r, .mainMoved(to: "n\(n)", touchesOurs: false), .built("N\(n)", main: "n\(n)"))
            XCTAssertEqual(r.stage, .waitingForMain)
        }
        r = next(r, .mainMoved(to: "m3", touchesOurs: true))
        XCTAssertEqual(r.stage, .halted)
        XCTAssertEqual(r.reason, "main changed the same files 3 times")
        XCTAssertTrue(r.needsYou)
        XCTAssertEqual(r.merge, "N2", "what was tested stays readable")
    }

    func testTheEleventhRebuildIsTestedAndCounts() {
        var r = passed()
        for n in 1...10 {
            r = next(r, .mainMoved(to: "m\(n)", touchesOurs: false))
            XCTAssertEqual(r.rebuilds, n)
            r = next(r, .built("M\(n)", main: "m\(n)"))
            XCTAssertEqual(r.stage, .waitingForMain)
        }
        r = next(r, .mainMoved(to: "m11", touchesOurs: false), .built("M11", main: "m11"))
        XCTAssertEqual(r.stage, .testing)
        XCTAssertEqual([r.rebuilds, r.attempts], [0, 1])
    }

    /// What an agent wrote to settle a conflict was never tested, whatever main did before it.
    func testAConflictDuringARebuildIsTested() {
        let r = next(passed(), .mainMoved(to: "m2", touchesOurs: false), .conflicted(["a.swift"]), .resolved("M2"))
        XCTAssertEqual(r.stage, .testing)
        XCTAssertEqual(r.rebuilds, 0)
        XCTAssertFalse(r.passed)
        XCTAssertEqual(r.gates, [])
    }

    /// Otherwise main moving would ask the agent to settle the same conflict again.
    func testAResolvedMergeIsWhatLaterBuildsStartFrom() {
        var r = next(run(.merging), .conflicted(["a"]), .resolved("R"))
        XCTAssertEqual([r.source, r.laneTip], ["R", "lane"])
        r = next(r, .tested(.pass, of: "R"), .mainMoved(to: "m2", touchesOurs: false), .built("M2", main: "m2"))
        XCTAssertEqual(r.source, "R", "a clean build is not a new source")
        r = next(r, .failed("stop"), .retry(open: []), .laneQuiet(tip: "l2", waves: []))
        XCTAssertEqual(r.source, "l2")
    }

    func testTheThirdConflictHalts() {
        var r = run(.merging)
        for n in 1...2 {
            r = next(r, .conflicted(["a"]), .resolved("R\(n)"), .tested(.pass, of: "R\(n)"), .mainMoved(to: "m\(n)", touchesOurs: false))
            XCTAssertEqual(r.stage, .merging)
        }
        r = next(r, .conflicted(["a"]))
        XCTAssertEqual(r.stage, .halted)
        XCTAssertEqual(r.reason, "main and the branch conflicted 3 times")
        XCTAssertEqual(r.conflicts, ["a"])
        XCTAssertEqual(next(r, .retry(open: [])).conflictCount, 0)
    }

    /// `since` starts again at each rebuild, which would put off the 30 minute limit for ever.
    func testUntestedRebuildsKeepTheWaitingClock() {
        let start = passed()
        XCTAssertEqual(next(run(.testing) { $0.merge = "M" }, .tested(.pass, of: "M")).waitingSince, t1)
        let rebuilt = next(start, .mainMoved(to: "m2", touchesOurs: false), .built("M2", main: "m2"))
        XCTAssertEqual([rebuilt.waitingSince, rebuilt.since], [t0, t1])
        let tested = next(start, .mainMoved(to: "m2", touchesOurs: true), .built("M2", main: "m2"))
        XCTAssertNil(tested.waitingSince)
        XCTAssertEqual(next(tested, .tested(.pass, of: "M2")).waitingSince, t1)
    }

    // MARK: Stopping and asking

    func testAFileInTheWayNeedsYouAndKeepsItsClock() {
        let waiting = passed()
        XCTAssertFalse(waiting.needsYou)
        let r = next(waiting, .inTheWay("README.md"))
        XCTAssertEqual(r.stage, .waitingForMain)
        XCTAssertEqual(r.reason, "README.md")
        XCTAssertTrue(r.needsYou)
        XCTAssertEqual(r.since, t0, "a repeat every pass would put off the 30 minute limit for ever")
        XCTAssertFalse(next(r, .mainMoved(to: "m2", touchesOurs: false), .built("M2", main: "m2")).needsYou)
        XCTAssertEqual(next(r, .inTheWay("")), waiting, "only an agent is in the way now")
    }

    func testAFailureHaltsWithItsReason() {
        for stage in LandingStage.allCases where stage != .landed && stage != .halted {
            let r = next(run(stage), .failed("BLOCKED: both sides rename the same field"))
            XCTAssertEqual(r.stage, .halted)
            XCTAssertEqual(r.reason, "BLOCKED: both sides rename the same field")
            XCTAssertTrue(r.needsYou)
        }
    }

    func testARetryStartsOverFromDraining() {
        let r = next(run(.halted) {
            $0.reason = "main changed the same files 3 times"; $0.attempts = 3; $0.rebuilds = 2; $0.merge = "M"
            $0.passed = true; $0.gates = [UUID()]; $0.fixes = ["A-1"]
        }, .retry(open: []))
        XCTAssertEqual(r.stage, .draining)
        XCTAssertNil(r.reason)
        XCTAssertEqual([r.attempts, r.rebuilds, r.gates.count, r.fixes.count], [0, 0, 0, 0])
        // A pass left over would put the lane's new commits on main untested.
        XCTAssertEqual(next(r, .laneQuiet(tip: "l2", waves: []), .turn(main: "m2"), .built("M2", main: "m2")).stage, .testing)
    }

    func testARetryWaitsForTheFixesStillOpen() {
        let halted = next(run(.fixing) { $0.fixes = ["A-1", "A-2"] }, .failed("the branch is gone"))
        let r = next(halted, .retry(open: ["A-2", "B-9"]))
        XCTAssertEqual(r.stage, .fixing)
        XCTAssertEqual(r.fixes, ["A-2"])
        XCTAssertNil(r.reason)
        XCTAssertEqual(next(r, .fixesClosed).stage, .draining)
    }

    /// A fix that was deleted never closes.
    func testFixingCanBeRetried() {
        let fixing = run(.fixing) { $0.fixes = ["A-1", "A-2"]; $0.merge = "M" }
        XCTAssertEqual(next(fixing, .retry(open: [])).stage, .draining)
        XCTAssertNil(next(fixing, .retry(open: [])).merge)
        let one = next(fixing, .retry(open: ["A-1"]))
        XCTAssertEqual(one.stage, .fixing)
        XCTAssertEqual(one.fixes, ["A-1"])
        XCTAssertEqual(one.since, t0)
    }

    func testEveryStageEndsOrAsks() {
        for stage in LandingStage.allCases where stage != .landed {
            let leaves = everyEvent.contains { event in
                if case .failed = event { return false }   // it leaves every stage, so it proves nothing
                return next(run(stage) { $0.merge = "M0" }, event).stage != stage
            }
            XCTAssertTrue(leaves || run(stage).needsYou, "\(stage) has no way out")
            // And every way out can still end on main.
            var seen: Set<LandingStage> = [stage], open = [stage]
            while let from = open.popLast() {
                for event in everyEvent {
                    let to = next(run(from) { $0.merge = "M0" }, event).stage
                    if seen.insert(to).inserted { open.append(to) }
                }
            }
            XCTAssertTrue(seen.contains(.landed), "\(stage) can never land")
        }
    }

    /// After a restart an event can arrive late or twice.
    func testAnEventThatDoesNotFitChangesNothing() {
        // The places in `everyEvent` that fit each stage.
        let fits: [LandingStage: Set<Int>] = [
            .draining: [0, 20], .queued: [1, 20], .merging: [2, 3, 4, 20], .conflict: [5, 20],
            .testing: [6, 7, 20], .retesting: [6, 8, 9, 10, 11, 20], .testingMain: [6, 7, 9, 10, 11, 20],
            .triage: [12, 14, 20], .fixing: [13, 19, 20], .waitingForMain: [15, 16, 17, 18, 20],
            .landed: [], .halted: [19]
        ]
        for stage in LandingStage.allCases {
            let before = run(stage) { $0.merge = "M0"; $0.fixes = ["A-9"] }
            for (i, event) in everyEvent.enumerated() {
                XCTAssertEqual(next(before, event) != before, fits[stage]!.contains(i), "\(stage) on \(event)")
            }
        }
    }

    // MARK: When

    private func due(_ ahead: Bool, _ closed: Set<Int>, _ landed: Set<Int>, _ canWork: Bool, tip: String = "lane",
                     halted: LandingRun? = nil) -> Bool {
        LandingPolicy.due(ahead: ahead, closedWaves: closed, landedWaves: landed, canWork: canWork, tip: tip, halted: halted)
    }

    func testDueAtAWaveEndAndAtTheEnd() {
        XCTAssertTrue(due(true, [1], [], true))
        XCTAssertTrue(due(true, [1, 2], [1], true))
        XCTAssertFalse(due(true, [1], [1], true))
        XCTAssertFalse(due(true, [], [], true))
        XCTAssertFalse(due(false, [1], [], true))
        XCTAssertFalse(due(false, [1], [], false))
        XCTAssertTrue(due(true, [1], [1], false))
        XCTAssertTrue(due(true, [], [], false))
    }

    /// A halted landing lets the lane work on. What it had must not start again at every pass.
    func testAHaltedRunIsNotTriedAgainByItself() {
        let halted = run(.halted) { $0.waves = [2] }
        XCTAssertFalse(due(true, [1, 2], [1], true, halted: halted))
        XCTAssertFalse(due(true, [1, 2], [1], false, halted: halted))
        XCTAssertTrue(due(true, [1, 2, 3], [1], true, halted: halted), "a newly closed wave")
        XCTAssertFalse(due(true, [1, 2], [1], true, tip: "l2", halted: halted), "new commits, and more to come")
        XCTAssertTrue(due(true, [1, 2], [1], false, tip: "l2", halted: halted))
        XCTAssertFalse(due(false, [1, 2, 3], [1], false, tip: "l2", halted: halted))
        let early = run(.halted) { $0.waves = [2]; $0.laneTip = nil }
        XCTAssertFalse(due(true, [1, 2], [1], false, tip: "l2", halted: early), "it halted before it took a tip")
    }

    // MARK: On disk

    func testARunSurvivesARoundTrip() throws {
        let r = run(.fixing) {
            $0.laneTip = "lane"; $0.mainTip = "main"; $0.merge = "M"; $0.gates = [UUID()]; $0.attempts = 1; $0.rebuilds = 2
            $0.conflicts = ["a"]; $0.failures = ["t"]; $0.fixes = ["A-1"]; $0.reason = "why"
            $0.waves = [2, 3]; $0.source = "R"; $0.passed = true; $0.conflictCount = 2; $0.waitingSince = t1
        }
        XCTAssertEqual(try JSONDecoder().decode(LandingRun.self, from: JSONEncoder().encode(r)), r)
    }

    func testARunWithOnlyItsIdentityStillLoads() throws {
        let id = UUID().uuidString
        let json = """
        {"id":"\(id)","project":"/p/A","intake":"\(id)","swarm":"\(id)","branch":"fc/x","worktree":"/w","stage":"triage","since":5}
        """
        let r = try JSONDecoder().decode(LandingRun.self, from: Data(json.utf8))
        XCTAssertEqual(r.stage, .triage)
        XCTAssertEqual(r.title, "fc/x")
        XCTAssertEqual(r.startedAt, r.since)
        XCTAssertEqual([r.attempts, r.rebuilds, r.gates.count], [0, 0, 0])
    }

    private func json(_ stage: String, _ more: String = "") -> String {
        let id = UUID().uuidString
        return """
        {"id":"\(id)","project":"/p/A","intake":"\(id)","swarm":"\(id)","branch":"fc/x","worktree":"/w",\(more)"stage":"\(stage)","since":5}
        """
    }

    func testAStageFromANewerBuildHalts() throws {
        let r = try JSONDecoder().decode(LandingRun.self, from: Data(json("rehearsing", #""reason":"x","merge":"M","#).utf8))
        XCTAssertEqual(r.stage, .halted)
        XCTAssertEqual(r.reason, "saved by a newer Flight Deck")
        XCTAssertEqual(r.merge, "M")
        XCTAssertTrue(r.needsYou)
        XCTAssertEqual(next(r, .retry(open: [])).stage, .draining)
    }

    func testAStageThatLostItsMergeStartsOver() throws {
        let counters = #""attempts":2,"rebuilds":3,"conflictCount":1,"passed":true,"waves":[2],"#
        for stage in ["testing", "retesting", "testingMain", "waitingForMain"] {
            let r = try JSONDecoder().decode(LandingRun.self, from: Data(json(stage, counters).utf8))
            XCTAssertEqual(r.stage, .draining, stage)
            XCTAssertEqual([r.attempts, r.rebuilds, r.conflictCount], [0, 0, 0])
            XCTAssertFalse(r.passed)
            XCTAssertEqual(r.waves, [2])
            let whole = try JSONDecoder().decode(LandingRun.self, from: Data(json(stage, counters + #""merge":"M","#).utf8))
            XCTAssertEqual(whole.stage.rawValue, stage)
            XCTAssertEqual(whole.attempts, 2)
        }
        XCTAssertEqual(try JSONDecoder().decode(LandingRun.self, from: Data(json("merging").utf8)).stage, .merging)
    }

    func testOneBadRunDoesNotLoseTheOthers() throws {
        let file = "[\(json("queued")),{\"id\":7},null,\(json("triage"))]"
        let all = try JSONDecoder().decode(LandingRuns.self, from: Data(file.utf8))
        XCTAssertEqual(all.runs.map(\.stage), [.queued, .triage])
        XCTAssertEqual(all.lost, 2)
        let again = try JSONDecoder().decode(LandingRuns.self, from: JSONEncoder().encode(all))
        XCTAssertEqual(again.runs, all.runs)
        XCTAssertEqual(again.lost, 0)
    }

    // MARK: Anything, in any order

    /// SplitMix64, so that a failure can be repeated from its seed.
    private struct Dice: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func roll(_ n: Int) -> Int { Int.random(in: 0..<n, using: &self) }
    }

    func testNoOrderOfEventsLandsUntestedWorkOrGoesOnForEver() {
        var reached: Set<LandingStage> = [], rebuiltUntested = 0, longest = 0
        for seed in 1...400 {
            var dice = Dice(state: UInt64(seed))
            var r = run(.draining)
            var made = 0
            func fresh(_ kind: String) -> String { made += 1; return "\(kind)\(made)" }
            var merges = ["M0"]
            /// What the test keeps by itself, to check the machine against.
            var green: Set<String> = [], cleared: Set<String> = []
            var rebuiltFrom: String?

            func step(_ event: LandingEvent) {
                let before = r
                r = LandingPolicy.next(before, event, at: t1)
                reached.insert(r.stage)
                if before.stage == .waitingForMain, r.stage == .merging, case .mainMoved(_, let touches) = event {
                    rebuiltFrom = touches ? nil : before.merge.flatMap { green.contains($0) ? $0 : nil }
                } else if r.stage != .merging, before.stage != .merging {
                    rebuiltFrom = nil
                }
                if [.testing, .retesting, .testingMain].contains(before.stage), case .tested(let verdict, let of) = event,
                   of == before.merge {
                    if verdict == .pass { green.insert(of); cleared.insert(of) }
                    if case .mainIsRed = verdict { cleared.insert(of) }
                }
                if before.stage == .triage, event == .notOurs, let merge = before.merge { cleared.insert(merge) }
                if before.stage == .merging, case .built(let merge, _) = event, r.stage == .waitingForMain {
                    XCTAssertNotNil(rebuiltFrom, "seed \(seed): \(merge) skipped its test")
                    green.insert(merge)
                    cleared.insert(merge)
                    rebuiltUntested += 1
                }
                if r.stage == .waitingForMain {
                    XCTAssertTrue(r.merge.map(cleared.contains) ?? false, "seed \(seed): \(r.merge ?? "nil") waits after \(event)")
                }
                if before.stage == .halted, r.stage != .halted {
                    guard case .retry = event else { return XCTFail("seed \(seed): \(event) left halted") }
                }
            }
            func result() -> GateResult {
                dice.roll(4) == 0 ? GateResult(exitCode: 0)
                    : GateResult(exitCode: 1, failures: Set((0..<dice.roll(3)).map { _ in "t\(dice.roll(4))" }), pattern: "p", cut: dice.roll(5) == 0)
            }

            // Anything, most of it for another stage or about another merge.
            for _ in 0..<300 {
                let of = dice.roll(4) == 0 ? merges.randomElement(using: &dice)! : r.merge ?? "M0"
                let main = dice.roll(4) == 0 ? "main" : r.mainTip ?? "main"
                let verdicts: [GateVerdict] = [.pass, .again, .testMain, .ours(["t"]), .mainIsRed(["t"]), .undecided]
                switch dice.roll(16) {
                case 0: step(.laneQuiet(tip: fresh("l"), waves: [dice.roll(5)]))
                case 1: step(.turn(main: fresh("m")))
                case 2, 3: merges.append(fresh("M")); step(.built(merges.last!, main: main))
                case 4: step(.conflicted(["a"]))
                case 5: merges.append(fresh("R")); step(.resolved(dice.roll(4) == 0 ? merges.randomElement(using: &dice)! : merges.last!))
                case 6, 7, 8: step(.tested(verdicts.randomElement(using: &dice)!, of: of))
                case 9: step(.fixAssigned(["A-1"]))
                case 10: step(.fixesClosed)
                case 11: step(.notOurs)
                case 12, 13: step(.mainMoved(to: fresh("m"), touchesOurs: dice.roll(4) == 0))
                case 14: step(.inTheWay("f"))
                default: step(dice.roll(6) == 0 ? .nothingToLand : dice.roll(6) == 0 ? .failed("x") : .retry(open: dice.roll(2) == 0 ? ["A-1"] : []))
                }
            }

            // Then Flight Deck alone, with a main that never rests, until it lands, halts or waits for
            // someone. In every second sequence main never touches our files and never conflicts: an
            // untested rebuild then has only its own limit to stop it.
            let clashes = seed % 2 == 0
            var runs: [GateResult] = [], main: GateResult?, judged: String?
            var steps = 0
            while ![.landed, .halted, .conflict, .triage, .fixing].contains(r.stage), steps < 1_000 {
                steps += 1
                switch r.stage {
                case .draining: step(.laneQuiet(tip: fresh("l"), waves: [1]))
                case .queued: step(.turn(main: fresh("m")))
                case .merging: step(clashes && dice.roll(30) == 0 ? .conflicted(["a"]) : .built(fresh("M"), main: r.mainTip!))
                case .testing, .retesting, .testingMain:
                    if judged != r.merge { judged = r.merge; runs = []; main = nil }
                    if r.stage == .testingMain { main = result() } else { runs.append(result()) }
                    step(.tested(GateJudge.judge(runs: runs, main: main), of: r.merge!))
                default: step(.mainMoved(to: fresh("m"), touchesOurs: clashes && dice.roll(20) == 0))
                }
            }
            XCTAssertLessThan(steps, 1_000, "seed \(seed): still \(r.stage)")
            longest = max(longest, steps)
        }
        // Proof that the dice went everywhere: without it the checks above could pass on nothing.
        XCTAssertEqual(reached, Set(LandingStage.allCases))
        XCTAssertGreaterThan(rebuiltUntested, 100)
        XCTAssertGreaterThan(longest, 30)
    }
}
