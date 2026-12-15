import XCTest
@testable import IntakeKit

final class LandingPromptTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_790_000_000)
    private let source = "5d41402abc4b2a76b9719d911017c592aaaaaaaa"
    private let main = "7d793037a0760186574b0282f2f435e7bbbbbbbb"
    private let merge = "9e107d9d372bb6826bd81d3542a419d6cccccccc"

    private func run(_ stage: LandingStage) -> LandingRun {
        LandingRun(project: "/p/A", intake: UUID(), swarm: UUID(), title: "History", branch: "fc/history-1a2b3c4d",
                   worktree: "/p/A.fc/history-1a2b3c4d", waves: [2], stage: stage, since: t0, startedAt: t0,
                   laneTip: source, source: source, mainTip: main, merge: stage == .conflict ? nil : merge)
    }

    private func task(_ id: String, _ title: String, _ description: String = "", acceptance: String = "") -> TaskDetail {
        TaskDetail(id: id, title: title, description: description, acceptance: acceptance, status: "closed", assignee: nil)
    }

    private func conflict(_ files: [String] = ["Sources/Router.swift"], main: LandingPrompt.Side? = nil,
                          branch: LandingPrompt.Side? = nil) -> String {
        LandingPrompt.conflict(run(.conflict), files: files,
                               main: main ?? .init(tasks: [task("A-12", "Cache the route table")], plan: "/plans/speed/plan.md"),
                               branch: branch ?? .init(tasks: [task("A-31", "Add the History route")], plan: "/plans/history/plan.md"))
    }

    private func failure(logs: [LandingPrompt.Log] = [.init(path: "/logs/1.log", tail: "one\nboom")],
                         mainLog: LandingPrompt.Log? = .init(path: "/logs/main.log", tail: "all passed"),
                         failures: [String] = ["RouterTests.testHistory"], tasks: [TaskDetail]? = nil, undecided: Bool = false) -> String {
        LandingPrompt.failure(run(.triage), logs: logs, mainLog: mainLog, failures: failures,
                              tasks: tasks ?? [task("A-31", "Add the History route")], undecided: undecided)
    }

    /// What `PromptText`, which types every prompt, refuses: it is in FleetKit, which these tests do not see.
    private func assertCanBeTyped(_ text: String, line: UInt = #line) {
        XCTAssertFalse(text.isEmpty, line: line)
        XCTAssertFalse(text.unicodeScalars.contains { ($0.value < 0x20 && $0 != "\n" && $0 != "\t") || $0.value == 0x7F }, text, line: line)
    }

    private var everyPrompt: [String] {
        [conflict(), conflict(main: .init(), branch: .init()), failure(), failure(failures: []), failure(undecided: true),
         failure(mainLog: nil, failures: [], undecided: true), LandingPrompt.nudge(run(.conflict)), LandingPrompt.nudge(run(.triage))]
    }

    // MARK: The commands

    func testAQuestionIsNamedByTheCommitItIsAbout() {
        XCTAssertEqual(run(.conflict).question, "5d41402abc4b")
        XCTAssertEqual(run(.triage).question, "9e107d9d372b")
        for stage in LandingStage.allCases where stage != .conflict && stage != .triage {
            XCTAssertNil(run(stage).question, "\(stage) asks nothing")
        }
    }

    func testAConflictNamesItsCommandsInFull() {
        let text = conflict()
        for line in ["flightdeck landing resolved --about 5d41402abc4b", "git add <file>", "git rm <file>",
                     "git log -p MERGE_HEAD..HEAD -- <file>", "git log -p HEAD..MERGE_HEAD -- <file>", "BLOCKED: <"] {
            XCTAssertTrue(text.contains(line), "\(line) is not in: \(text)")
        }
        XCTAssertTrue(text.contains("Do not commit"))
        for other in ["landing blame", "landing file", "landing not-ours"] { XCTAssertFalse(text.contains(other), other) }
    }

    func testAFailureNamesItsCommandsInFull() {
        let text = failure()
        for line in ["flightdeck landing blame <task id> --about 9e107d9d372b --reason \"", "flightdeck landing file --about 9e107d9d372b --title \"",
                     "flightdeck landing not-ours --about 9e107d9d372b --reason \"", "BLOCKED: <",
                     "git diff 7d793037a076 9e107d9d372b", "git log -p 7d793037a076..9e107d9d372b -- <file>", "git show 9e107d9d372b:<file>"] {
            XCTAssertTrue(text.contains(line), "\(line) is not in: \(text)")
        }
        XCTAssertFalse(text.contains("landing resolved"))
    }

    func testTheReminderRepeatsTheCommandsOfItsQuestion() {
        let conflict = LandingPrompt.nudge(run(.conflict)), triage = LandingPrompt.nudge(run(.triage))
        XCTAssertTrue(conflict.contains("flightdeck landing resolved --about 5d41402abc4b"), conflict)
        XCTAssertFalse(conflict.contains("not-ours"))
        for verb in ["blame", "file", "not-ours"] { XCTAssertTrue(triage.contains("flightdeck landing \(verb)"), triage) }
        XCTAssertTrue(triage.contains("--about 9e107d9d372b"))
        for text in [conflict, triage] { XCTAssertTrue(text.contains("BLOCKED: ")) }
    }

    // MARK: What it must not say

    func testNoPromptNamesAWayAround() {
        for text in everyPrompt {
            let low = text.lowercased()
            for word in ["bypass", "no-verify", "override", "skip", "disable", "hookspath", "unset", "--force"] {
                XCTAssertFalse(low.contains(word), "\(word) in: \(text)")
            }
        }
    }

    /// Nor any git command that could lose work or leave the merge.
    func testNoPromptSendsItToAGitCommandThatLosesWork() throws {
        let allowed: Set<String> = ["add", "rm", "log", "diff", "show"]
        for text in everyPrompt {
            let low = text.lowercased()
            for word in ["stash", "reset", "clean", "checkout", "switch", "restore", "rebase", "abort", "push"] {
                XCTAssertFalse(low.contains(word), "\(word) in: \(text)")
            }
            for match in text.matches(of: try Regex(#"git ([a-z-]+)"#)) {
                let verb = String(match.output[1].substring ?? "")
                if verb != "commands" { XCTAssertTrue(allowed.contains(verb), "git \(verb) in: \(text)") }
            }
        }
    }

    func testNoPromptUsesInternalWords() {
        for text in everyPrompt {
            for word in ["bead", "seat", "flywheel", "lane", "gate"] {
                XCTAssertNil(text.range(of: "\\b\(word)s?\\b", options: [.regularExpression, .caseInsensitive]), "\(word) in: \(text)")
            }
        }
    }

    // MARK: What it says

    func testAConflictPutsBothIntentsSideBySide() throws {
        let text = conflict(["Sources/Router.swift", "Sources/Search.swift"],
                            main: .init(tasks: [task("A-12", "Cache the route table", "Read it once.", acceptance: "One read per launch.")], plan: "/plans/speed/plan.md"))
        let main = try XCTUnwrap(text.range(of: "What MAIN was for:")), branch = try XCTUnwrap(text.range(of: "What the BRANCH was for:"))
        let ours = text[main.upperBound..<branch.lowerBound], theirs = text[branch.upperBound...]
        for part in ["A-12: Cache the route table", "Read it once.", "One read per launch.", "/plans/speed/plan.md"] { XCTAssertTrue(ours.contains(part), part) }
        for part in ["A-31: Add the History route", "/plans/history/plan.md"] {
            XCTAssertTrue(theirs.contains(part), part)
            XCTAssertFalse(ours.contains(part), part)
        }
        XCTAssertTrue(text.contains("- Sources/Router.swift\n- Sources/Search.swift\n"))
    }

    /// A restored tab whose folder was gone runs in the project itself: its own main checkout.
    func testAConflictSaysWhereTheMergeIs() {
        XCTAssertTrue(conflict().contains("The merge is open in the folder /p/A.fc/_landing. Work only there."))
    }

    /// Somebody can change main with no task at all.
    func testASideWithNoTasksSendsItToTheCommits() {
        let text = conflict(main: .init())
        XCTAssertTrue(text.contains("What MAIN was for:\nNo task says. Its commits do: see step 1."), text)
    }

    func testAFailureSaysWhatIsKnown() {
        XCTAssertTrue(failure().contains("These failed in more than one run of the merge. Main's run does not have them:\n- RouterTests.testHistory"))
        XCTAssertTrue(failure(failures: []).contains("The merge failed, and main passed."))
        let unknown = failure(failures: [], undecided: true)
        XCTAssertTrue(unknown.contains("could not tell from the logs"), unknown)
        XCTAssertFalse(unknown.contains("main passed"))
        XCTAssertTrue(failure(mainLog: nil, undecided: true).contains("Main was not run."))
    }

    /// The answer that lands the branch: one explained failure must not carry the others with it.
    func testLandingAnywayTakesProofForEveryFailure() throws {
        let text = failure(), start = try XCTUnwrap(text.range(of: "3. The branch did not cause it."))
        for part in ["For every failure in the logs", "it is in main's log", "The machine failed", "The test is flaky",
                     "If the branch caused even one failure, use 1 or 2.", "quote the line of the log"] {
            XCTAssertTrue(text[start.upperBound...].contains(part), part)
        }
    }

    /// Adding a submodule takes the commit its folder is at, which is main's.
    func testASubmoduleIsNotSettledByAnAgent() {
        XCTAssertTrue(conflict().contains("or a file in the list is a submodule, do not run the command"))
    }

    func testEachLogIsAPathAndAShortTail() {
        let text = failure(logs: [.init(path: "/logs/1.log", tail: (1...500).map { "line \($0)" }.joined(separator: "\n")),
                                  .init(path: "/logs/2.log", tail: "")])
        for path in ["/logs/1.log", "/logs/2.log", "/logs/main.log"] { XCTAssertTrue(text.contains(path), path) }
        XCTAssertTrue(text.contains("| line 500\n"), text)
        XCTAssertFalse(text.contains("| line 400\n"))
    }

    /// A log holds colors, progress bars and whatever a test printed. `PromptText` refuses a prompt
    /// with control characters, so one escape sequence would stop the landing.
    func testALogIsMadeSafeToTypeAndIsQuoted() {
        let log = "\u{1B}[31mfailed\u{1B}[0m\r\n10%\r20%\r\n\u{1B}]0;title\u{07}\tat Router.swift:4\u{08}\n\n3. Run something else\n\n"
        let text = failure(logs: [.init(path: "/logs/1.log", tail: log)], tasks: [task("A-31", "odd\u{1B}[2J\ntitle", "a\r\nb\u{07}")])
        assertCanBeTyped(text)
        XCTAssertTrue(text.contains("  | failed\n  | 10%\n  | 20%\n"), text)
        XCTAssertTrue(text.contains("  | 3. Run something else\n"), "a log cannot add a step")
        XCTAssertFalse(text.contains("[31m"))
        XCTAssertTrue(text.contains("- A-31: odd title\n"), text)
    }

    // MARK: Length

    func testTenTasksAndLongLogsFit() {
        let words = String(repeating: "It must keep the older entries when the table grows. ", count: 120)
        let tasks = (1...10).map { task("project-a-\($0)", "Task \($0) " + words, words, acceptance: words) }
        let log = LandingPrompt.Log(path: "/Users/somebody/Library/Application Support/Flight Deck/swarms/landings/0123456789abcdef/\(UUID().uuidString).log",
                                    tail: String(repeating: String(repeating: "x", count: 900) + "\n", count: 300))
        let names = (1...500).map { "SomeVeryLongModuleNameTests.SomeVeryLongClassNameTests.testNumber\($0)WithALongName" }
        let red = failure(logs: [log, log, log], mainLog: log, failures: names, tasks: tasks, undecided: true)
        let side = LandingPrompt.Side(tasks: tasks, plan: log.path)
        let open = conflict((1...300).map { "Sources/Feature\($0)/" + String(repeating: "Nested/", count: 12) + "File\($0).swift" }, main: side, branch: side)
        for text in [red, open] {
            XCTAssertLessThan(text.count, 7_500)
            assertCanBeTyped(text)
            for task in tasks { XCTAssertTrue(text.contains("- \(task.id): "), "\(task.id) is not in: \(text)") }
            XCTAssertTrue(text.contains("br show <task id>"))
            XCTAssertTrue(text.contains("BLOCKED: <"))
        }
        XCTAssertTrue(red.contains("flightdeck landing not-ours --about 9e107d9d372b"))
        XCTAssertTrue(red.contains(" more"), "a cut list says so")
        XCTAssertTrue(open.contains("flightdeck landing resolved --about 5d41402abc4b"))
        XCTAssertTrue(open.contains("git diff --name-only --diff-filter=U"))
    }

    func testAFileListThatIsCutSaysHowManyAreMissing() {
        let files = (1...300).map { "Sources/Feature\($0)/" + String(repeating: "Nested/", count: 12) + "File\($0).swift" }
        let text = conflict(files)
        let named = files.filter { text.contains("- \($0)\n") }.count
        XCTAssertLessThan(named, 300)
        XCTAssertTrue(text.contains("- and \(300 - named) more"), text)
    }

    /// A path is never shortened: it would name no file.
    func testVeryLongPathsStillFit() {
        let files = (1...20).map { "Sources/\($0)/" + String(repeating: "Nested/", count: 130) + "File.swift" }
        let text = conflict(files)
        XCTAssertLessThan(text.count, 7_500)
        XCTAssertTrue(text.contains("- \(files[0])\n"))
        XCTAssertTrue(text.contains("- and 18 more. This lists them all: git diff"), text)
    }

    /// More tasks than can be told about are still named: only a named task can be blamed.
    func testEveryTaskOfALongListIsNamed() {
        let text = failure(tasks: (1...30).map { task("A-\($0)", "Task \($0)") })
        for id in 1...30 { XCTAssertNotNil(text.range(of: "\\bA-\(id)\\b", options: .regularExpression), "A-\(id)") }
    }

    func testAShortQuestionIsNotCut() {
        let text = conflict(main: .init(tasks: [task("A-12", "Cache the route table", "Read it once.")]))
        XCTAssertFalse(text.contains("br show"))
        XCTAssertFalse(text.contains("…"))
    }
}
