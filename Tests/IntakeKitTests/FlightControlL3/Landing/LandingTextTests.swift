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
            (.merging, .integrator("Integrator 2"), "Landing wave 2 · waiting until the tab Integrator 2 stops working in the landing folder"),
            (.testing, .stack("web", ["CopperDuck"]), "Landing wave 2 · waiting for CopperDuck to free the stack web"),
            (.waitingForMain, .files([holder]), "Landing waits for CopperDuck to commit Router.swift"),
            (.queued, .retrying("git does not say which branch is main"), "Landing wave 2 · git does not say which branch is main")]
        for (stage, wait, line) in waits { XCTAssertEqual(LandingText.line(run(stage), waiting: wait), line) }
        // What needs the person is said before who else is in the way.
        let asks = run(.waitingForMain) { $0.reason = "README.md is in the way" }
        XCTAssertEqual(LandingText.line(asks, waiting: .files([holder])), "Landing waits for you: README.md is in the way")
    }

    /// Agents that stopped for each other: it says who waits for what, and rings after `long`, as nothing else ends it.
    func testAStandstillSaysWhoWaitsForWhat() {
        let parts = [LandingText.stoppedAgent("CopperDuck", waitsFor: ["Add the page"]),
                     LandingText.stoppedAgent("BlueLake", waitsFor: ["Move the file", "Fix the build"], note: "of Search"),
                     LandingText.stoppedAgent("GreenPond", waitsFor: [])]
        XCTAssertEqual(parts, ["CopperDuck waits for “Add the page”", "BlueLake waits for “Move the file” and “Fix the build”, of Search",
                               "GreenPond has stopped and waits for an answer"])
        XCTAssertEqual(LandingText.line(run(.draining), waiting: .stopped(parts)),
                       "Landing wave 2 · every agent left has stopped, and none can go on: " + parts.joined(separator: "; "))
        XCTAssertEqual(LandingText.line(run(.draining), waiting: .stopped(parts + ["A waits for “x”", "B waits for “y”"])),
                       "Landing wave 2 · every agent left has stopped, and none can go on: " + parts.joined(separator: "; ") + "; and 2 more",
                       "three are named, then how many more")
        XCTAssertEqual(LandingText.standstill(parts), "Landing · every agent left has stopped, and none can go on: " + parts.joined(separator: "; "))
        XCTAssertTrue(LandingWait(.stopped(parts), since: at).hasAlarm)
        XCTAssertFalse(LandingWait(.agents(["A"]), since: at).hasAlarm, "an agent with a task has its lease")
        XCTAssertTrue(LandingWait(.stopped(["a"]), since: at).isSame(as: .stopped(["b"])))
        XCTAssertFalse(LandingWait(.stopped(["a"]), since: at).isSame(as: .agents(["b"])))
        let saved = try? JSONDecoder().decode(LandingWait.self, from: JSONEncoder().encode(LandingWait(.stopped(parts), since: at)))
        XCTAssertEqual(saved?.what, .stopped(parts))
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
                                               (.lastRun, true), (.integrator(""), false), (.stack("", []), true), (.retrying(""), true)]
        for (what, rings) in all { XCTAssertEqual(LandingWait(what, since: at).hasAlarm, rings, "\(what)") }
        XCTAssertTrue(LandingWait(.agents(["A"]), since: at).isSame(as: .agents(["B"])))
        XCTAssertFalse(LandingWait(.retrying("a"), since: at).isSame(as: .retrying("b")))
    }

    func testNoSentenceSaysLane() {
        let texts = LandingStage.allCases.map { LandingText.line(run($0)) } + [LandingText.kept, LandingText.working, LandingText.noBranch, LandingText.openTasks,
            LandingText.allOnMain, LandingText.notSetUp, LandingText.halfway(.init(copies: ["a"], mains: ["b"], edited: ["c"]), branch: "fc/x"), LandingText.uncommitted(["a"]), LandingText.notKnownYet(["a"]), LandingText.gone("fc/x"), LandingText.notThere(["a"], branch: "fc/x"),
            LandingText.invalidSettings("lanes.json is not valid").replacingOccurrences(of: "lanes.json", with: ""), LandingText.askToCommit(branch: "fc/x", files: ["a"]), LandingText.notYours]
        for text in texts { XCTAssertNil(text.range(of: "\\blanes?\\b", options: [.regularExpression, .caseInsensitive]), text) }
    }

    func testEveryPathOfThisMacIsCutFromATask() {
        func cut(_ text: String) -> String { LandingText.withoutPlaces(text, places: ["/Users/x/p/A"], home: "/Users/x") }
        for (text, left) in [
            ("/Users/x/p/A/T.swift:3: no", "T.swift:3: no"), ("in /Users/other/w/T.swift:3", "in T.swift:3"),
            ("TMP=/private/var/folders/zz/T/a.db", "TMP=a.db"), ("error:/private/tmp/a/b.log", "error:b.log"),
            ("clang -I/opt/x/include -c a.c", "clang -Iinclude -c a.c"), ("file:///private/tmp/a/b.html", "b.html"),
            ("PATH=/opt/a/bin:/usr/local/bin", "PATH=bin:bin"), ("<testcase file=\"/Volumes/w/T.swift\">", "<testcase file=\"T.swift\">"),
            ("https://example.com/a/b and src/a/b.swift and a // b and 1/2/3", "https://example.com/a/b and src/a/b.swift and a // b and 1/2/3"),
            ("~/Library/x", "~/Library/x"), ("clang -isystem/opt/x/include a.c", "clang -isysteminclude a.c")] {
            XCTAssertEqual(cut(text), left)
        }
    }

    func testWhatGitLeftIsNobodysToCommit() {
        let head = "git stopped halfway in the main checkout, and nothing lands until these files are there as main has them. "
        XCTAssertEqual(LandingText.halfway(.init(copies: ["b1.swift"]), branch: "fc/x"), head + "Move this one to the Trash, a copy of what is on fc/x: b1.swift")
        let all = LandingText.halfway(.init(copies: ["a", "b"], mains: ["c", "d e"], edited: ["f", "g"]), branch: "fc/x")
        XCTAssertEqual(all, head + "Move these to the Trash, copies of what is on fc/x: a and b. Look at f and g first: they are neither main's nor the branch's, so they can hold somebody's work. "
            + "Put these back as main has them: git restore --source=HEAD --staged --worktree -- c 'd e'")
        XCTAssertNil(all.range(of: "commit", options: .caseInsensitive))
        let many = LandingText.halfway(.init(mains: (1...12).map { "f\($0)" }), branch: "fc/x")
        XCTAssertTrue(many.hasSuffix("Put these back as main has them, then 2 more: git restore --source=HEAD --staged --worktree -- f1 f2 f3 f4 f5 f6 f7 f8 f9 f10"), many)
    }

    /// The command brings back the named file and no other, whatever its name is.
    func testTheCommandNamesOnlyItsFiles() {
        func command(_ file: String) -> String { String(LandingText.halfway(.init(mains: [file]), branch: "fc/x").components(separatedBy: "--worktree -- ")[1]) }
        XCTAssertEqual(command("a/B-1.swift"), "a/B-1.swift")
        XCTAssertEqual(command("it's $HOME"), "'it'\\''s $HOME'")
        XCTAssertEqual(command("a*.txt"), "':(literal)a*.txt'")
        XCTAssertEqual(command("a[1].txt"), "':(literal)a[1].txt'")
        XCTAssertEqual(command(":x"), "':(literal):x'")
        XCTAssertEqual(command("a\nrm"), "':(literal)a?rm'", "one line, and it finds nothing")
    }

    /// A lock that a dead git left makes the command fail. The card names it, and does not offer to remove it.
    func testALeftLockIsNamedBeforeTheCommand() {
        let text = LandingText.halfway(.init(mains: ["a.txt"], lock: "/p/repo/.git/index.lock"), branch: "fc/x")
        XCTAssertTrue(text.contains("git left .git/index.lock behind"), text)
        XCTAssertFalse(text.contains("/p/repo"), text)
        XCTAssertTrue(text.hasSuffix("git restore --source=HEAD --staged --worktree -- a.txt"), text)
    }

    /// A lock and no file: there is nothing to put back, and nothing offered.
    func testALockAloneHasNoFilesAndNoCommand() {
        let text = LandingText.halfway(.init(lock: "/p/repo/.git/index.lock"), branch: "fc/x")
        XCTAssertEqual(text, "git stopped halfway in the main checkout, and nothing lands while it holds the lock. git left .git/index.lock behind, and no git command works in the main checkout until it is removed. Flight Deck does not remove it: when no git runs there, remove it yourself")
    }

    func testGitsOwnWordsAreOnTheCardWhenItCannotLook() {
        XCTAssertEqual(LandingText.halfwayUnread("fatal: f.flt: clean filter 'up' failed"),
                       "git stopped halfway in the main checkout, and it cannot say which files it left, so nothing lands. Git says: fatal: f.flt: clean filter 'up' failed")
    }

    func testAStoppedAgentIsToldWhyMainDidNotComeIn() {
        XCTAssertEqual(LandingText.mainDidNotCome(.changedHere(["a.swift"])),
                       "Flight Deck: main has the code you wait for, and it did not come into your branch: a.swift has changes in your branch's folder that are not committed, and main changed it too. Commit them as soon as they are whole (git commit -m '…' -- <your files>), and main comes in at the next quiet moment.")
        XCTAssertEqual(LandingText.mainDidNotCome(.held(["a.swift", "b.swift"])),
                       "Flight Deck: main has the code you wait for, and it did not come into your branch: another agent has a.swift and b.swift open, and main changed them. Main comes in when that agent is done.")
        // A lock of the agent's own is not "another agent".
        XCTAssertEqual(LandingText.mainDidNotCome(.heldByYou(["a.swift"])),
                       "Flight Deck: main has the code you wait for, and it did not come into your branch: you still hold the lock on a.swift, and main changed it. Main comes in when you no longer hold it.")
        // While the landing waits for the agent, it cannot be the landing that settles it.
        XCTAssertEqual(LandingText.mainDidNotCome(.conflictsHoldingLanding(["a.swift"])),
                       "Flight Deck: main has the code you wait for, and it did not come into your branch: main and your branch changed a.swift in different ways, and the landing of your branch waits for you to end your work. Merge main into your branch yourself, settle those files, commit, and go on.")
        XCTAssertEqual(LandingText.conflictPart(["a.swift", "b.swift"]), "main and the branch changed a.swift and b.swift in different ways")
        XCTAssertEqual(LandingText.needsApproval, "the setup, the test command, the failure pattern or the branch that Landing updates changed and wait for your approval")
        XCTAssertEqual(LandingText.mainDidNotCome(.conflicts(["a.swift"])),
                       "Flight Deck: main has the code you wait for, and it did not come into your branch: main and your branch changed a.swift in different ways. The landing of your branch settles that, so go on with what you can do without it.")
    }

    func testTerminalCodesAreTakenOut() {
        for (text, left) in [("\u{1B}[32mok\u{1B}[0m", "|ok|"), ("a\u{1B}]8;;http://x\u{07}b", "a|b"), ("\u{1B}[1;38;5;9mx\u{1B}[K", "|x|"), ("a\tb\nc", "a\tb\nc"), ("\u{1B}(Bx", "|x")] {
            XCTAssertEqual(LandingText.withoutCodes(text, mark: "|"), left)
        }
    }

    /// Who has the file now need not be who had it for all that time.
    func testTheTimeIsTheLandings() {
        XCTAssertEqual(LandingText.late([.init(agent: "CopperDuck", files: ["S/Router.swift"])]), "it has waited 30 minutes for Router.swift, which CopperDuck has open")
        XCTAssertEqual(LandingText.late([.init(agent: "A", files: ["a"]), .init(agent: "B", files: ["b"])]), "it has waited 30 minutes for a and 1 more file, which A and B have open")
    }

    func testWhyNobodyRepairsMain() {
        XCTAssertEqual(LandingText.redMainUnfiled(["t"], intake: nil, hasNeed: true), "No intake works on main, so nobody repairs it: t.")
        XCTAssertEqual(LandingText.redMainUnfiled(["t"], intake: "Search", hasNeed: true), "The task for it could not be made in Search, so nobody repairs it: t.")
    }
}
