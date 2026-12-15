import XCTest
@testable import IntakeKit

final class LandingPolicyTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_790_000_000)
    private let t1 = Date(timeIntervalSince1970: 1_790_000_060)

    private func run(_ stage: LandingStage, _ change: (inout LandingRun) -> Void = { _ in }) -> LandingRun {
        var r = LandingRun(project: "/p/A", intake: UUID(), swarm: UUID(), title: "History", branch: "fc/history-1a2b3c4d",
                           worktree: "/p/A.fc/history-1a2b3c4d", wave: 2, stage: stage, since: t0, startedAt: t0)
        change(&r)
        return r
    }

    private func next(_ run: LandingRun, _ events: LandingEvent...) -> LandingRun {
        events.reduce(run) { LandingPolicy.next($0, $1, at: t1) }
    }

    /// One of each event, so a test can try them all in a stage.
    private let everyEvent: [LandingEvent] = [
        .laneQuiet(tip: "lane"), .turn(main: "main"), .built("M"), .conflicted(["a.swift"]), .nothingToLand, .resolved("M"),
        .tested(.pass), .tested(.again), .tested(.testMain), .tested(.ours(["t"])), .tested(.mainIsRed(["t"])), .tested(.undecided),
        .fixAssigned(["A-1"]), .fixesClosed, .notOurs, .landed, .mainMoved(to: "m2", touchesOurs: false),
        .mainMoved(to: "m2", touchesOurs: true), .inTheWay("README.md"), .retry, .failed("git is gone")
    ]

    // MARK: The way through

    func testAQuietLaneWaitsItsTurn() {
        let r = next(run(.draining), .laneQuiet(tip: "lane"))
        XCTAssertEqual(r.stage, .queued)
        XCTAssertEqual(r.laneTip, "lane")
        XCTAssertEqual(r.since, t1)
        XCTAssertEqual(r.startedAt, t0)
    }

    func testItsTurnMergesWithMain() {
        let r = next(run(.queued), .turn(main: "main"))
        XCTAssertEqual(r.stage, .merging)
        XCTAssertEqual(r.mainTip, "main")
    }

    func testABuiltMergeIsTested() {
        let r = next(run(.merging), .built("M"))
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
        XCTAssertEqual(next(run(.testing), .tested(.pass)).stage, .waitingForMain)
        XCTAssertEqual(next(run(.testing), .tested(.again)).stage, .retesting)
        XCTAssertEqual(next(run(.retesting), .tested(.pass)).stage, .waitingForMain)
        XCTAssertEqual(next(run(.retesting), .tested(.testMain)).stage, .testingMain)
        // Main's result is cached, so the second run can settle it with no `testingMain`.
        for stage in [LandingStage.retesting, .testingMain] {
            let ours = next(run(stage), .tested(.ours(["testA"])))
            XCTAssertEqual(ours.stage, .triage)
            XCTAssertEqual(ours.failures, ["testA"])
            XCTAssertEqual(next(run(stage), .tested(.undecided)).stage, .triage)
            let red = next(run(stage), .tested(.mainIsRed(["testB"])))
            XCTAssertEqual(red.stage, .waitingForMain)
            XCTAssertEqual(red.failures, ["testB"])
            XCTAssertFalse(red.needsYou)
        }
    }

    /// A changed failure pattern can turn two red runs into a pass while main is being tested.
    func testAPassWhileMainIsTestedIsNotLost() {
        XCTAssertEqual(next(run(.testingMain), .tested(.pass)).stage, .waitingForMain)
    }

    func testOneRedRunNeverBlamesTheBranch() {
        for verdict in [GateVerdict.ours(["t"]), .mainIsRed(["t"]), .undecided, .testMain] {
            let r = run(.testing)
            XCTAssertEqual(next(r, .tested(verdict)), r)
        }
    }

    func testAnAssignedFixIsWaitedForAndHoldsNoClaims() {
        let r = next(run(.triage), .fixAssigned(["A-1", "A-2"]))
        XCTAssertEqual(r.stage, .fixing)
        XCTAssertEqual(r.fixes, ["A-1", "A-2"])
        XCTAssertEqual(LandingStage.allCases.filter { !$0.holdsClaims }, [.fixing, .landed])
    }

    /// With no task to close, `fixing` would never end.
    func testAnEmptyFixIsNoFix() {
        let r = run(.triage)
        XCTAssertEqual(next(r, .fixAssigned([])), r)
    }

    func testClosedFixesStartOver() {
        let r = next(run(.fixing) {
            $0.laneTip = "lane"; $0.mainTip = "main"; $0.merge = "M"; $0.gates = [UUID(), UUID()]
            $0.attempts = 2; $0.rebuilds = 4; $0.failures = ["t"]; $0.fixes = ["A-1"]
        }, .fixesClosed)
        XCTAssertEqual(r.stage, .draining)
        XCTAssertEqual([r.attempts, r.rebuilds, r.gates.count, r.failures.count, r.fixes.count], [0, 0, 0, 0, 0])
        XCTAssertEqual([r.laneTip, r.mainTip, r.merge], [nil, nil, nil])
        XCTAssertEqual(r.wave, 2)
    }

    func testAFailureThatIsNotOursLands() {
        XCTAssertEqual(next(run(.triage) { $0.merge = "M" }, .notOurs).stage, .waitingForMain)
        XCTAssertEqual(next(run(.triage) { $0.merge = "M" }, .notOurs).merge, "M")
    }

    func testLanded() {
        let r = next(run(.waitingForMain) { $0.merge = "M"; $0.reason = "README.md" }, .landed)
        XCTAssertEqual(r.stage, .landed)
        XCTAssertNil(r.reason)
        XCTAssertFalse(r.needsYou)
    }

    // MARK: Main moves

    func testMainMovingElsewhereIsRebuiltAndNotTested() {
        let gate = UUID()
        let moved = next(run(.waitingForMain) { $0.mainTip = "main"; $0.merge = "M"; $0.gates = [gate]; $0.attempts = 1 },
                         .mainMoved(to: "m2", touchesOurs: false))
        XCTAssertEqual(moved.stage, .merging)
        XCTAssertEqual([moved.rebuilds, moved.attempts], [1, 1])
        XCTAssertEqual(moved.mainTip, "m2")
        XCTAssertNil(moved.merge, "the old merge can no longer land")
        let r = next(moved, .built("M2"))
        XCTAssertEqual(r.stage, .waitingForMain)
        XCTAssertEqual(r.merge, "M2")
    }

    func testMainChangingOurFilesIsTestedAgain() {
        let moved = next(run(.waitingForMain) { $0.merge = "M"; $0.gates = [UUID()]; $0.rebuilds = 3 },
                         .mainMoved(to: "m2", touchesOurs: true))
        XCTAssertEqual(moved.stage, .merging)
        XCTAssertEqual([moved.attempts, moved.rebuilds], [1, 0])
        let r = next(moved, .built("M2"))
        XCTAssertEqual(r.stage, .testing)
        XCTAssertEqual(r.gates, [], "a run of the old merge must not be judged with the new one's")
    }

    func testTheThirdAttemptHalts() {
        var r = run(.waitingForMain) { $0.merge = "M" }
        for attempt in 1...2 {
            r = next(r, .mainMoved(to: "m\(attempt)", touchesOurs: true))
            XCTAssertEqual(r.stage, .merging)
            r = next(r, .built("M\(attempt)"), .tested(.pass))
            // A rebuild in between is not a fresh start.
            r = next(r, .mainMoved(to: "n\(attempt)", touchesOurs: false), .built("N\(attempt)"))
            XCTAssertEqual(r.stage, .waitingForMain)
        }
        r = next(r, .mainMoved(to: "m3", touchesOurs: true))
        XCTAssertEqual(r.stage, .halted)
        XCTAssertEqual(r.reason, "main changed the same files 3 times")
        XCTAssertTrue(r.needsYou)
    }

    func testTheEleventhRebuildIsTested() {
        var r = run(.waitingForMain) { $0.merge = "M" }
        for n in 1...10 {
            r = next(r, .mainMoved(to: "m\(n)", touchesOurs: false))
            XCTAssertEqual(r.rebuilds, n)
            r = next(r, .built("M\(n)"))
            XCTAssertEqual(r.stage, .waitingForMain)
        }
        r = next(r, .mainMoved(to: "m11", touchesOurs: false), .built("M11"))
        XCTAssertEqual(r.stage, .testing)
        XCTAssertEqual([r.rebuilds, r.attempts], [0, 0])
    }

    /// What an agent wrote to settle a conflict was never tested, whatever main did before it.
    func testAConflictDuringARebuildIsTested() {
        let r = next(run(.waitingForMain) { $0.merge = "M"; $0.gates = [UUID()] },
                     .mainMoved(to: "m2", touchesOurs: false), .conflicted(["a.swift"]), .resolved("M2"))
        XCTAssertEqual(r.stage, .testing)
        XCTAssertEqual(r.rebuilds, 0)
        XCTAssertEqual(r.gates, [])
    }

    // MARK: Stopping and asking

    func testAFileInTheWayNeedsYouAndKeepsItsClock() {
        let waiting = run(.waitingForMain) { $0.merge = "M" }
        XCTAssertFalse(waiting.needsYou)
        let r = next(waiting, .inTheWay("README.md"))
        XCTAssertEqual(r.stage, .waitingForMain)
        XCTAssertEqual(r.reason, "README.md")
        XCTAssertTrue(r.needsYou)
        XCTAssertEqual(r.since, t0, "a repeat every pass would put off the 30 minute limit for ever")
        XCTAssertFalse(next(r, .mainMoved(to: "m2", touchesOurs: false), .built("M2")).needsYou)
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
            $0.reason = "main changed the same files 3 times"; $0.attempts = 3; $0.rebuilds = 2; $0.merge = "M"; $0.gates = [UUID()]
        }, .retry)
        XCTAssertEqual(r.stage, .draining)
        XCTAssertNil(r.reason)
        XCTAssertEqual([r.attempts, r.rebuilds, r.gates.count], [0, 0, 0])
        // Left over rebuilds would put the lane's new commits on main untested.
        XCTAssertEqual(next(r, .laneQuiet(tip: "l2"), .turn(main: "m2"), .built("M2")).stage, .testing)
    }

    func testEveryStageEndsOrAsks() {
        for stage in LandingStage.allCases where stage != .landed {
            let leaves = everyEvent.contains { event in
                if case .failed = event { return false }   // it leaves every stage, so it proves nothing
                return next(run(stage), event).stage != stage
            }
            XCTAssertTrue(leaves || run(stage).needsYou, "\(stage) has no way out")
            // And every way out can still end on main.
            var seen: Set<LandingStage> = [stage], open = [stage]
            while let from = open.popLast() {
                for event in everyEvent {
                    let to = next(run(from), event).stage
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
            .testing: [6, 7, 20], .retesting: [6, 8, 9, 10, 11, 20], .testingMain: [6, 9, 10, 11, 20],
            .triage: [12, 14, 20], .fixing: [13, 20], .waitingForMain: [15, 16, 17, 18, 20],
            .landed: [], .halted: [19]
        ]
        for stage in LandingStage.allCases {
            let before = run(stage) { $0.merge = "M0"; $0.rebuilds = 1; $0.fixes = ["A-9"] }
            for (i, event) in everyEvent.enumerated() {
                XCTAssertEqual(next(before, event) != before, fits[stage]!.contains(i), "\(stage) on \(event)")
            }
        }
    }

    // MARK: When

    func testDueAtAWaveEndAndAtTheEnd() {
        func due(_ ahead: Bool, _ closed: Set<Int>, _ landed: Set<Int>, _ canWork: Bool) -> Bool {
            LandingPolicy.due(ahead: ahead, closedWaves: closed, landedWaves: landed, canWork: canWork)
        }
        XCTAssertTrue(due(true, [1], [], true))
        XCTAssertTrue(due(true, [1, 2], [1], true))
        XCTAssertFalse(due(true, [1], [1], true))
        XCTAssertFalse(due(true, [], [], true))
        XCTAssertFalse(due(false, [1], [], true))
        XCTAssertFalse(due(false, [1], [], false))
        XCTAssertTrue(due(true, [1], [1], false))
        XCTAssertTrue(due(true, [], [], false))
    }

    // MARK: On disk

    func testARunSurvivesARoundTrip() throws {
        let r = run(.fixing) {
            $0.laneTip = "lane"; $0.mainTip = "main"; $0.merge = "M"; $0.gates = [UUID()]; $0.attempts = 1; $0.rebuilds = 2
            $0.conflicts = ["a"]; $0.failures = ["t"]; $0.fixes = ["A-1"]; $0.reason = "why"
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
}
