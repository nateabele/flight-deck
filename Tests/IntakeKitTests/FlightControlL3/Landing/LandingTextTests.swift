import XCTest
@testable import IntakeKit

final class LandingTextTests: XCTestCase {
    private let at = Date(timeIntervalSince1970: 1_790_000_000)

    private func run(_ stage: LandingStage, waves: Set<Int> = [1, 2], _ change: (inout LandingRun) -> Void = { _ in }) -> LandingRun {
        var run = LandingRun(project: "/Users/x/p/A", intake: UUID(), swarm: UUID(), title: "History", branch: "fc/history-1a2b3c4d",
                             worktree: "/Users/x/p/A.fc/history-1a2b3c4d", waves: waves, stage: stage, since: at, startedAt: at)
        run.conflicts = ["Sources/Router.swift", "b.swift", "c.swift"]
        run.fixes = ["fd-12"]
        change(&run)
        return run
    }

    func testEveryStageHasItsSentence() {
        let lines = LandingStage.allCases.map { LandingText.line(run($0) { if $0.stage == .halted { $0.reason = "main changed the same files 3 times" } }) }
        XCTAssertEqual(lines, [
            "Landing wave 2 · its agents are finishing", "Landing wave 2 · waiting for its turn", "Landing wave 2 · merging with main",
            "Landing wave 2 · the Integrator settles a conflict in Router.swift and 2 more files", "Landing wave 2 · running tests",
            "Landing wave 2 · running the tests again", "Landing wave 2 · testing main without it", "Landing wave 2 · the Integrator reads the failed tests",
            "Landing wave 2 · waiting for fd-12 to be fixed", "Landing wave 2 · updating main", "Wave 2 is on main",
            "Landing stopped: main changed the same files 3 times"])
        XCTAssertEqual(LandingText.line(run(.testing, waves: [])), "Landing · running tests")
    }

    func testEveryWaitHasItsSentence() {
        let holder = LandingWait.Holder(agent: "CopperDuck", files: ["Sources/Router.swift"])
        let waits: [(LandingStage, LandingWait.What, String)] = [
            (.draining, .agents(["CopperDuck", "BlueLake"]), "Landing wave 2 · waiting for CopperDuck and BlueLake to finish"),
            (.draining, .tabs(["A", "B", "C", "D"]), "Landing wave 2 · waiting for A, B and 2 more to finish"),
            (.queued, .turn("Export"), "Landing wave 2 · after Export"),
            (.merging, .folder, "Landing wave 2 · preparing a folder for its tests"),
            (.merging, .lastRun, "Landing wave 2 · an earlier test run is ending"),
            (.testing, .stack("web", ["CopperDuck"]), "Landing wave 2 · waiting for CopperDuck to free the stack web"),
            (.waitingForMain, .files([holder]), "Landing waits for CopperDuck to commit Router.swift"),
            (.queued, .retrying("git does not say which branch is main"), "Landing wave 2 · git does not say which branch is main")]
        for (stage, wait, line) in waits { XCTAssertEqual(LandingText.line(run(stage), waiting: wait), line) }
        // What needs the person is said before who else is in the way.
        let asks = run(.waitingForMain) { $0.reason = "README.md is in the way" }
        XCTAssertEqual(LandingText.line(asks, waiting: .files([holder])), "Landing waits for you: README.md is in the way")
    }

    func testAReasonHoldsNoAbsolutePathAndIsOneLine() {
        let places = ["/Users/x/p/A": "the main checkout", "/Users/x/p/A.fc/_landing": "the landing folder"]
        XCTAssertEqual(LandingText.plain("cannot open /Users/x/p/A/Sources/a.swift\n  in /Users/x/p/A.fc/_landing", places: places),
                       "cannot open Sources/a.swift in the landing folder")
        XCTAssertEqual(LandingText.plain("see '/private/tmp/x/run.log': no"), "see 'run.log': no")
        XCTAssertEqual(LandingText.plain("a/b/c.swift and https://e.com/a/b stay"), "a/b/c.swift and https://e.com/a/b stay")
        XCTAssertEqual(LandingText.plain(String(repeating: "x", count: 900)).count, 300)
    }

    func testGitsFilesAreReadAndItsAdviceIsNot() {
        let words = "error: The following untracked working tree files would be overwritten by merge:\n\tbuild/a b.txt\n\tc.txt\nPlease move or remove them before you merge.\nAborting"
        XCTAssertEqual(LandingText.files(inWords: words), ["build/a b.txt", "c.txt"])
        let text = LandingText.inTheWay(LandingText.files(inWords: words), words: words)
        XCTAssertEqual(text, "build/a b.txt and c.txt are in the way in the main checkout. Commit or move them")
        XCTAssertFalse(LandingText.askToCommit(branch: "fc/x", files: ["a.swift"]).contains("stash"))
    }

    func testATaskHoldsNoPlaceOfThisMac() {
        let tail = LandingText.withoutPlaces("/Users/x/p/A.fc/_landing/T.swift:3: no\ncache in /Users/x/Library/y", places: ["/Users/x/p/A", "/Users/x/p/A.fc/_landing"], home: "/Users/x")
        XCTAssertEqual(tail, "T.swift:3: no\ncache in ~/Library/y")
        let intake = UUID()
        let text = LandingText.failure(reason: "T wants 3", tail: "``` out", intake: intake)
        XCTAssertTrue(text.contains("T wants 3\n\nThe end of the log:\n```\n''' out\n```"), text)
        XCTAssertTrue(text.hasSuffix("flightdeck landing log \(intake.uuidString.lowercased())"))
    }

    /// Only a wait that nothing else watches rings. An agent with a task has its lease for that.
    func testWhichWaitsHaveAnAlarm() {
        let all: [(LandingWait.What, Bool)] = [(.agents([]), false), (.turn(""), false), (.files([]), false), (.tabs([]), true), (.folder, true),
                                               (.lastRun, true), (.stack("", []), true), (.retrying(""), true)]
        for (what, rings) in all { XCTAssertEqual(LandingWait(what, since: at).hasAlarm, rings, "\(what)") }
        XCTAssertTrue(LandingWait(.agents(["A"]), since: at).isSame(as: .agents(["B"])))
        XCTAssertFalse(LandingWait(.retrying("a"), since: at).isSame(as: .retrying("b")))
    }

    func testNoSentenceSaysLane() {
        let texts = LandingStage.allCases.map { LandingText.line(run($0)) } + [LandingText.kept, LandingText.working, LandingText.noBranch, LandingText.openTasks,
            LandingText.allOnMain, LandingText.notSetUp, LandingText.partly(["a"]), LandingText.askToCommit(branch: "fc/x", files: ["a"]), LandingText.notYours]
        for text in texts { XCTAssertNil(text.range(of: "\\blanes?\\b", options: [.regularExpression, .caseInsensitive]), text) }
    }
}
