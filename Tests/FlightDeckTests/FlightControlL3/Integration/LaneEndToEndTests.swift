import FleetKit
import IntakeKit
import XCTest
@testable import FlightDeck

/// Two intakes, two checkouts, one main (`LaneEndToEndRig`). Each test says what a person must find at the
/// end: what is on main, what is in their uncommitted files, which tasks are open, and what the card says.
@MainActor
final class LaneEndToEndTests: XCTestCase {
    private var rig: LaneEndToEndRig!

    override func tearDown() async throws {
        await rig?.remove()
        rig = nil
    }

    private typealias Plan = LaneEndToEndRig.Plan
    private let lines = LaneEndToEndRig.lines

    /// Search works in main on `a1` and more; History starts beside it.
    private func two(search: [(id: String, after: [String])] = [("a1", [])], history: [(id: String, after: [String])] = [("b1", [])],
                     files: [String: String] = [:]) async throws {
        rig = try await .make(Plan(title: "Search", tasks: search), Plan(title: "History", tasks: history), files: files)
        try await rig.release("Search")
        for task in search where task.after.isEmpty { try await rig.agent(on: task.id) }
        XCTAssertNil(try rig.record("Search").laneRef, "the first intake has main")
        try await rig.release("History")
        try await rig.until("History's branch") { rig.swarm.record(project: rig.project, intake: rig.intakes["History"]).map { $0.isLaneMade && $0.hold == nil } ?? false }
        XCTAssertNotNil(try rig.record("History").laneRef)
    }

    /// `file` is on main as `text`, by one merge of History, and no landing of it is open.
    private func untilOnMain(_ file: String, _ text: String, line: UInt = #line) async throws {
        try await rig.until("\(file) on main", line: line, unless: {
            // Each of these waits for somebody, and here there is nobody it may wait for.
            switch try rig.stage("History") {
            case .conflict, .triage: "the Integrator was asked"
            case .halted: "the landing stopped"
            default: nil
            }
        }) { try await rig.onMain(file) == text && rig.stage("History") == nil }
    }

    /// What is true at the end of every landing.
    private func assertMainIsWhatWasTested(_ tested: [String]? = nil, line: UInt = #line) async throws {
        let tested = tested ?? rig.tested
        for merge in try await rig.merges() {
            XCTAssertTrue(tested.contains(merge.commit), "\(merge.subject) was not tested", line: line)
            let tasks = try await rig.git("diff", "--name-only", merge.parents[0], merge.commit, "--", ".beads")
            XCTAssertEqual(tasks, "", "a landing changed the task store", line: line)
        }
        let checkedOut = try await rig.git("symbolic-ref", "--short", "HEAD"), stashes = try await rig.git("stash", "list")
        XCTAssertEqual(checkedOut, "main", line: line)
        XCTAssertEqual(stashes, "", line: line)
    }

    // MARK: Two intakes

    /// The spec's "Two intakes run in a scratch repository": main's agents have edits in an old file, in a new
    /// one and in git's index, and find them as they left them.
    func testTwoIntakesRunAndTheSecondLandsOverUncommittedWork() async throws {
        try await two(search: [("a1", []), ("a2", [])], history: [("b1", []), ("b2", ["b1"])], files: ["staged.txt": "old\n"])
        let a1 = try await rig.agent(on: "a1"), a2 = try await rig.agent(on: "a2")
        // No line break at the end, and one of Windows: a file that git wrote again would lose them.
        try await rig.edit(["shared.txt": lines(1...12, [2: "half a thought\r"]), "new.txt": "no end"], as: a1)
        try await rig.edit(["staged.txt": "staged\n"], as: a2)
        try await rig.run("git add staged.txt", as: a2.id, in: a2.checkout)
        try await rig.edit(["staged.txt": "staged, and more\n"], as: a2)
        let files = ["shared.txt", "new.txt", "staged.txt"], before = files.map { rig.bytes($0) }
        let status = try await rig.uncommitted(), index = try await rig.git("diff", "--cached", "--", "staged.txt")
        func assertUntouched(line: UInt = #line) async throws {
            XCTAssertEqual(files.map { rig.bytes($0) }, before, line: line)
            let now = try await rig.uncommitted(), staged = try await rig.git("diff", "--cached", "--", "staged.txt")
            XCTAssertEqual(now, status, line: line)
            XCTAssertEqual(staged, index, line: line)
            XCTAssertEqual([rig.br.status("a1"), rig.br.status("a2")], ["in_progress", "in_progress"], line: line)
            let still = [try await rig.agent(on: "a1"), try await rig.agent(on: "a2")]
            XCTAssertEqual(still, [a1, a2], "the same agents, on the same tasks", line: line)
        }

        let start = try await rig.main(), lane = try rig.lane("History")
        XCTAssertEqual(try rig.card("History").lines, ["On branch \(lane.branch)"])
        try await rig.finish("b1", ["b1.txt": "the first wave\n"])
        // A wave lands before the next one starts, however soon it ends: else it waits for that one's agents.
        try await rig.until("the first wave on main", unless: { rig.br.status("b2") == "open" ? nil : "the next wave began first" }) {
            try await rig.onMain("b1.txt") != nil
        }
        try await untilOnMain("b1.txt", "the first wave\n")
        var merges = try await rig.merges()
        XCTAssertEqual(merges.map(\.subject), ["Merge \(lane.branch): History, wave 1"])
        XCTAssertEqual(merges.first?.parents.first, start)
        XCTAssertEqual(rig.bytes("b1.txt"), Data("the first wave\n".utf8), "and in the person's folder")
        try await assertUntouched()

        // The next wave starts with the first one's merge, in the same folder.
        let next = try await rig.agent(on: "b2")
        XCTAssertEqual(next.checkout, lane.worktree)
        XCTAssertEqual(try rig.card("History").lines, ["On branch \(lane.branch)"])
        let commits = try await rig.git("log", "--format=%H", "--no-merges", start + ".." + lane.branch).split(separator: "\n").map(String.init)
        try await rig.finish("b2", ["b2.txt": "the second wave\n"])
        let last = try await rig.git("rev-parse", lane.branch)
        try await untilOnMain("b2.txt", "the second wave\n")
        merges = try await rig.merges()
        XCTAssertEqual(merges.map(\.subject), ["Merge \(lane.branch): History, wave 2", "Merge \(lane.branch): History, wave 1"])
        XCTAssertEqual(merges.first?.parents.last, last)
        try await assertUntouched()
        XCTAssertEqual(commits.count, 1)
        for commit in commits + [last] {
            let changed = try await rig.git("show", "--format=", "--name-only", commit)
            XCTAssertFalse(changed.contains(".beads"), "a commit of the branch has the task store: \(changed)")
        }

        // Done: nothing is left to look after, and nobody was bothered.
        // The folder goes first, and the branch a moment after it.
        try await rig.until("the end of History") {
            let isOver = try rig.card("History").word == "Completed" && !FileManager.default.fileExists(atPath: lane.worktree)
            guard isOver else { return false }
            return try await rig.git("branch", "--format=%(refname:short)") == "main"
        }
        let branches = try await rig.git("branch", "--format=%(refname:short)")
        XCTAssertEqual(branches, "main")
        XCTAssertEqual(try rig.card("History").lines, [])
        XCTAssertEqual([rig.br.status("b1"), rig.br.status("b2")], ["closed", "closed"])
        XCTAssertEqual(rig.notifier.notes, [])
        XCTAssertEqual(rig.told.map(\.text), [])
        try await assertUntouched()
        try await assertMainIsWhatWasTested()

        // And Search's work commits as if nothing had been.
        try await rig.commit(["shared.txt", "new.txt"], as: a1)
        let mine = try await rig.onMain("new.txt")
        XCTAssertEqual(mine, "no end")
    }

    // MARK: A file in use

    func testALandingInAHeldFileWaitsForTheCommit() async throws {
        try await two()
        let holder = try await rig.agent(on: "a1")
        let theirs = lines(1...12, [2: "by Search"])
        try await rig.edit(["shared.txt": theirs], as: holder)
        let start = try await rig.main()
        try await rig.finish("b1", ["shared.txt": lines(1...12, [11: "by History"])])
        try await rig.until("a landing that waits for main") { try rig.stage("History") == .waitingForMain }

        // Asked once, and main stays as it is for as long as it takes.
        await rig.beats(8 * 60)
        XCTAssertEqual(try rig.card("History").lines.first, "Landing waits for \(holder.name) to commit shared.txt")
        XCTAssertEqual(try rig.card("History").word, "Landing")
        XCTAssertFalse(try rig.card("History").needsYou, "an agent is asked, not the person")
        var main = try await rig.main()
        XCTAssertEqual(main, start)
        XCTAssertEqual(rig.bytes("shared.txt"), Data(theirs.utf8))
        XCTAssertEqual(rig.told.map(\.tab), [holder.id], "once")
        XCTAssertTrue(rig.told.first?.text.contains("- shared.txt") == true, rig.told.first?.text ?? "nothing")
        LockEndToEndRig.waysAround.forEach { XCTAssertFalse(rig.told.first?.text.lowercased().contains($0) == true, $0) }

        try await rig.commit(["shared.txt"], as: holder)
        main = try await rig.main()
        try await untilOnMain("shared.txt", lines(1...12, [2: "by Search", 11: "by History"]))
        let merges = try await rig.merges()
        XCTAssertEqual(merges.count, 1)
        XCTAssertEqual(merges.first?.parents.first, main, "over the commit it waited for")
        XCTAssertEqual(rig.tested.last, merges.first?.commit, "and tested with it")
        let left = try await rig.uncommitted()
        XCTAssertEqual(left, [])
        XCTAssertEqual(rig.bytes("shared.txt"), Data(lines(1...12, [2: "by Search", 11: "by History"]).utf8))
        XCTAssertEqual([rig.br.status("a1"), rig.br.status("b1")], ["in_progress", "closed"])
        XCTAssertEqual(rig.notifier.notes, [])
        try await assertMainIsWhatWasTested()
    }

    // MARK: A conflict

    func testAConflictIsResolvedByTheIntegratorAndLands() async throws {
        try await two(search: [("a1", []), ("a2", [])])
        try await rig.agent(on: "b1")
        try await rig.finish("a1", ["shared.txt": lines(1...12, [6: "by Search"])])
        let start = try await rig.main()
        try await rig.finish("b1", ["shared.txt": lines(1...12, [6: "by History"])])
        let question = try await rig.question()
        let line = try rig.card("History").lines.first ?? "no line"
        XCTAssertTrue(line.contains("the Integrator settles a conflict in shared.txt"), line)
        // Whose work it is, from the tasks that were closed with it.
        for task in ["a1: Task a1 of Search", "b1: Task b1 of History"] { XCTAssertTrue(question.text.contains(task), question.text) }
        let before = try await rig.main()
        XCTAssertEqual(before, start)

        let both = lines(1...12, [6: "by Search and by History"])
        let answers = LaneEndToEndRig.answers(in: question.text)
        XCTAssertEqual(answers.count, 1)
        // As the question says: it looks, writes, adds, sees that nothing is left, and answers.
        let said = try await rig.run("""
            test "$(git diff --name-only --diff-filter=U)" = shared.txt
            git diff MERGE_HEAD...HEAD -- 'shared.txt' | /usr/bin/grep -q '^+by Search'
            git diff HEAD...MERGE_HEAD -- 'shared.txt' | /usr/bin/grep -q '^+by History'
            /bin/cat >shared.txt <<'END'
            \(both.dropLast())
            END
            git add -- 'shared.txt'
            test -z "$(git diff --name-only --diff-filter=U)"
            \(answers.first ?? "false")
            """, as: question.tab, in: rig.landing)
        XCTAssertTrue(said.stdout.contains("The merge is done"), said.stdout)

        try await untilOnMain("shared.txt", both)
        XCTAssertEqual(rig.bytes("shared.txt"), Data(both.utf8))
        let merges = try await rig.merges(), left = try await rig.uncommitted()
        XCTAssertEqual(merges.map(\.subject), ["Merge \(try rig.lane("History").branch): History, wave 1"])
        XCTAssertEqual(merges.first?.parents.first, start)
        XCTAssertEqual(left, [])
        XCTAssertEqual(["a1", "a2", "b1"].map { rig.br.status($0) }, ["closed", "in_progress", "closed"])
        XCTAssertEqual(rig.notifier.notes, [])
        try await assertMainIsWhatWasTested()
    }

    // MARK: Failed tests

    func testARedGateReopensTheRightTask() async throws {
        try await two(history: [("b1", []), ("b2", [])])
        let first = try await rig.agent(on: "b1"), second = try await rig.agent(on: "b2")
        XCTAssertEqual(first.checkout, second.checkout, "one folder for the agents of one intake")
        let start = try await rig.main()
        try await rig.finish("b1", ["b1.txt": "good\n"])
        try await rig.finish("b2", ["b2.txt": "broken\n"])
        let question = try await rig.question()
        XCTAssertTrue(question.text.contains("  | b2.txt"), "the failure, by its name: \(question.text)")
        XCTAssertEqual(try rig.card("History").lines.first?.hasPrefix("Landing wave 1 · the Integrator reads the failed tests"), true)

        // It reads the whole log, from the path it was given, and blames the task whose change it was.
        let log = try XCTUnwrap(question.text.components(separatedBy: "\n").first { $0.hasPrefix("  | /") && $0.hasSuffix("/log") }).dropFirst(4)
        let blame = try XCTUnwrap(LaneEndToEndRig.answers(in: question.text).first { $0.contains("landing blame") })
            .replacingOccurrences(of: "<task id>", with: "b2").replacingOccurrences(of: "<what fails, where and why>", with: "b2.txt says broken, in \(rig.landing)/b2.txt")
        let said = try await rig.run("/usr/bin/grep -q '^failed: b2.txt$' '\(log.replacingOccurrences(of: "'", with: "'\\''"))'\n" + blame, as: question.tab, in: rig.landing)
        XCTAssertTrue(said.stdout.contains("b2 went back to an agent"), said.stdout)
        await rig.settle()
        let main = try await rig.main()
        XCTAssertEqual(main, start, "nothing of it is on main")
        XCTAssertEqual(rig.br.status("b1"), "closed", "only the task that did it")
        XCTAssertNotEqual(rig.br.status("b2"), "closed")
        XCTAssertEqual(rig.br.status("a1"), "in_progress")
        let comments = rig.br.comments.filter { $0.text.contains("the tests of the merge failed") }
        XCTAssertEqual(comments.map(\.task), ["b2"])
        let text = try XCTUnwrap(comments.first?.text)
        for part in ["b2.txt says broken", "failed: b2.txt", "ok: b1.txt"] { XCTAssertTrue(text.contains(part), text) }
        XCTAssertNil(text.range(of: #"(^|\s)/(Users|private|var|tmp)/"#, options: .regularExpression), "a place of this Mac: \(text)")

        try await rig.finish("b2", ["b2.txt": "mended\n"])
        try await untilOnMain("b2.txt", "mended\n")
        let good = try await rig.onMain("b1.txt"), merges = try await rig.merges()
        XCTAssertEqual(good, "good\n")
        XCTAssertEqual(merges.count, 1)
        XCTAssertEqual([rig.br.status("b1"), rig.br.status("b2")], ["closed", "closed"])
        XCTAssertEqual(rig.notifier.notes, [])
        try await assertMainIsWhatWasTested()
    }

    func testMainAlreadyRedBlamesNoLane() async throws {
        try await two(files: ["old.txt": "broken\n"])
        let start = try await rig.main(), agent = try await rig.agent(on: "a1")
        try await rig.finish("b1", ["b1.txt": "good\n"])
        try await untilOnMain("b1.txt", "good\n")
        let merges = try await rig.merges()
        XCTAssertEqual(merges.count, 1)
        XCTAssertEqual(rig.tested, [merges[0].commit, merges[0].commit, start], "twice with the branch, then main alone")
        XCTAssertEqual(rig.br.status("b1"), "closed")
        XCTAssertEqual(rig.br.comments.map(\.task), [], "no task of the branch hears of it")
        XCTAssertFalse(rig.store.repos.flatMap(\.sessions).contains { SessionStore.isInLandingFolder($0) }, "nothing to ask the Integrator")

        // One task, and Search has it: that intake works on main.
        try await rig.until("a task for main") { rig.br.tasks.count == 3 }
        let filed = try XCTUnwrap(rig.br.tasks.first { !["a1", "b1"].contains($0) })
        XCTAssertEqual(rig.br.title(filed), "Main fails its own tests")
        XCTAssertTrue(rig.br.description(filed)?.contains("- old.txt") == true, rig.br.description(filed) ?? "")
        XCTAssertEqual(IntakeStamp.parse(rig.br.reference(filed))?.intake, rig.intakes["Search"])
        try await rig.close("a1", as: agent)
        let repairs = try await rig.agent(on: filed)
        XCTAssertEqual(SwarmService.key(repairs.checkout), rig.key, "on main")
        XCTAssertEqual(rig.notifier.notes, [])
        XCTAssertFalse(try rig.card("History").needsYou)
        try await assertMainIsWhatWasTested()
    }

    // MARK: Code that has not arrived

    func testALaneTaskWaitsForMainsCode() async throws {
        try await two(search: [("a1", []), ("a2", [])], history: [("b1", []), ("b3", []), ("b2", ["a1"])])
        let busy = try await rig.agent(on: "b1"), lane = try rig.lane("History")
        // Uncommitted in a file that main is about to change, so main cannot come into the branch yet.
        let half = lines(1...12, [11: "by History"])
        try await rig.edit(["shared.txt": half], as: busy)
        let other = try await rig.finish("b3", ["b3.txt": "good\n"])
        XCTAssertEqual(try rig.environment(of: other.id)["BEADS_DB"].map(SwarmService.key), SwarmService.key(rig.project + "/.beads/beads.db"), "the one task store")
        try await rig.finish("a1", ["shared.txt": lines(1...12, [2: "by Search"]), "a1.txt": "what b2 builds on\n"])
        let needed = try await rig.main()
        func ready() -> Bool { rig.br.answer("br", ["ready", "--json"]).stdout.contains("\"b2\"") }
        XCTAssertTrue(ready(), "br calls it ready at once")

        await rig.beats(120)
        XCTAssertEqual(rig.br.status("b2"), "open", "and nobody takes it")
        XCTAssertEqual(rig.store.swarmReconciler.why(task: "b2", project: rig.project), .waitingForCode(id: "a1", title: "Task a1 of Search"))
        XCTAssertEqual(rig.bytes("shared.txt", in: lane.worktree), Data(half.utf8), "the agent's half-done file")
        XCTAssertNil(rig.bytes("a1.txt", in: lane.worktree))

        try await rig.commit(["shared.txt"], as: busy)
        rig.app.show(busy.id, .busy)
        let claimed = try await rig.agent(on: "b2")
        XCTAssertEqual(claimed.checkout, lane.worktree)
        XCTAssertEqual(rig.bytes("a1.txt", in: lane.worktree), Data("what b2 builds on\n".utf8))
        XCTAssertEqual(rig.bytes("shared.txt", in: lane.worktree), Data(lines(1...12, [2: "by Search", 11: "by History"]).utf8))
        let base = try await rig.git("merge-base", needed, "HEAD", in: lane.worktree)
        XCTAssertEqual(base, needed, "a1's commit is in the branch")
        let main = try await rig.main(), tasks = try await rig.git("diff", "--name-only", needed, "HEAD", "--", ".beads", in: lane.worktree)
        XCTAssertEqual(main, needed, "and nothing of the branch is on main")
        XCTAssertEqual(tasks, "")
        XCTAssertEqual(rig.notifier.notes, [])
    }

    // MARK: The app goes away

    func testTheAppRestartsDuringTheTests() async throws {
        try await two()
        let agent = try await rig.agent(on: "a1")
        try await rig.edit(["shared.txt": lines(1...12, [2: "half"])], as: agent)
        let start = try await rig.main()
        rig.hold()
        try await rig.finish("b1", ["b1.txt": "good\n"])
        try await rig.until("tests under way") { rig.tested.count == 1 }
        await rig.settle()

        await rig.quit()
        try await rig.launch()
        await rig.beats(120)
        XCTAssertEqual(rig.tested.count, 1, "the same test goes on, and no second one")
        let line = try rig.card("History").lines.first ?? "no line"
        XCTAssertTrue(line.hasPrefix("Landing wave 1 · running tests"), line)
        let during = try await rig.main()
        XCTAssertEqual(during, start)

        rig.release()
        try await untilOnMain("b1.txt", "good\n")
        await rig.beats(120)
        let merges = try await rig.merges()
        XCTAssertEqual(merges.count, 1, "one landing")
        XCTAssertEqual(rig.tested, [merges[0].commit], "and one test")
        XCTAssertEqual(rig.bytes("shared.txt"), Data(lines(1...12, [2: "half"]).utf8))
        let still = try await rig.agent(on: "a1")
        XCTAssertEqual(still, agent)
        XCTAssertEqual(rig.br.status("b1"), "closed")
        XCTAssertEqual(rig.notifier.notes, [])
        try await assertMainIsWhatWasTested()
    }

    // MARK: What a person does meanwhile

    /// A pull brings another test command while the old one runs. The old one's result no longer counts, and
    /// the new one does not run before the person has approved it.
    func testNothingLandsUntilChangedCommandsAreApproved() async throws {
        try await two()
        let start = try await rig.main()
        rig.hold()
        try await rig.finish("b1", ["b1.txt": "good\n"])
        try await rig.until("tests under way") { rig.tested.count == 1 }

        let other = rig.box.root.path + "/other.sh"
        try Data("git rev-parse HEAD >>'\(rig.box.root.path)/ran-other'\nsh ./test.sh\n".utf8).write(to: URL(fileURLWithPath: other))
        var settings = rig.settings
        settings.gate = "sh '\(other)'"
        try rig.setup.save(settings)
        rig.release()
        try await rig.until("a landing that stopped", unless: { try await rig.onMain("b1.txt") == nil ? nil : "it landed with commands that nobody approved" }) {
            try rig.stage("History") == .halted
        }
        await rig.beats(120)
        XCTAssertEqual(try rig.card("History").lines.first, "Landing stopped: the setup, the test command, the failure pattern or the branch that Landing updates changed and wait for your approval")
        XCTAssertTrue(try rig.card("History").needsYou)
        XCTAssertEqual(rig.notifier.notes.map(\.title), ["A landing stopped"], "\(rig.notifier.notes.map(\.body))")
        XCTAssertEqual(rig.noted("ran-other"), [], "what nobody approved has not run")
        let during = try await rig.main(), file = try await rig.onMain("b1.txt")
        XCTAssertEqual(during, start)
        XCTAssertNil(file)

        rig.setup.approve(settings.commandDigest)
        try await rig.until("the landing goes on") { try rig.stage("History") != .halted }
        try await untilOnMain("b1.txt", "good\n")
        let merges = try await rig.merges()
        XCTAssertEqual(merges.count, 1)
        XCTAssertEqual(rig.noted("ran-other"), [merges[0].commit], "the approved command, on what landed")
        XCTAssertEqual(rig.br.status("b1"), "closed")
        XCTAssertFalse(try rig.card("History").needsYou)
        let left = try await rig.uncommitted()
        XCTAssertEqual(left, [" M .flightdeck/lanes.json"], "the person's own change stays theirs")
        try await assertMainIsWhatWasTested(rig.noted("ran-other"))
    }

    func testAnIntakeArchivedWhileItsBranchLandsIsOnMainAndGone() async throws {
        try await two()
        let lane = try rig.lane("History")
        rig.hold()
        try await rig.finish("b1", ["b1.txt": "good\n"])
        try await rig.until("tests under way") { rig.tested.count == 1 }
        XCTAssertTrue(rig.store.intakeService.archive(try XCTUnwrap(rig.intakes["History"]), inProject: rig.project))
        await rig.beats(60)
        rig.release()
        try await untilOnMain("b1.txt", "good\n")
        try await rig.until("the branch is cleared away") { !FileManager.default.fileExists(atPath: lane.worktree) }
        let merges = try await rig.merges(), branches = try await rig.git("branch", "--format=%(refname:short)")
        XCTAssertEqual(merges.map(\.subject), ["Merge \(lane.branch): History, wave 1"])
        XCTAssertEqual(branches, "main")
        XCTAssertEqual([rig.br.status("a1"), rig.br.status("b1")], ["in_progress", "closed"])
        XCTAssertEqual(rig.notifier.notes, [])
        try await assertMainIsWhatWasTested()
    }

    /// Nobody can mend a task of an archived intake, so its failed landing waits for the person, who restores
    /// it and presses Retry.
    func testAnArchivedIntakesFailedLandingWaitsUntilItIsRestored() async throws {
        try await two()
        let start = try await rig.main(), intake = try XCTUnwrap(rig.intakes["History"])
        rig.hold()
        try await rig.finish("b1", ["b1.txt": "broken\n"])
        try await rig.until("tests under way") { rig.tested.count == 1 }
        XCTAssertTrue(rig.store.intakeService.archive(intake, inProject: rig.project))
        rig.release()
        let question = try await rig.question()
        let blame = try XCTUnwrap(LaneEndToEndRig.answers(in: question.text).first { $0.contains("landing blame") }).replacingOccurrences(of: "<task id>", with: "b1")
        // Archiving changes nothing for a swarm that runs: it would take b1 again and fix it, and the landing would wait for
        // that (right), so nobody is "unable" to mend it while the swarm runs. The person stops the swarm of the archived
        // intake in the same breath as the blame; no beat goes by in between, so no agent has taken b1 first.
        let swarmID = try rig.record("History").id
        try await rig.run(blame, as: question.tab, in: rig.landing)
        XCTAssertTrue(rig.swarm.stop(swarm: swarmID))
        let why = "Landing stopped: History is archived, so nobody can fix b1. Restore it, then retry"
        try await rig.until("the landing stops") { try rig.landings.view(rig.record("History").id)?.line == why }
        await rig.beats(120)
        XCTAssertEqual(rig.landings.view(try rig.record("History").id)?.line, why)
        XCTAssertEqual(rig.notifier.notes.map(\.title), ["A landing stopped"], "and the person hears it once")
        let during = try await rig.main()
        XCTAssertEqual(during, start)

        rig.store.intakeService.unarchive(intake)
        let retry = try await rig.box.flightdeck(["landing", "retry", intake.uuidString], cwd: rig.git.repo,
                                                 environment: rig.git.env.merging(["FLIGHT_DECK_CONTROL_SOCKET": rig.box.socket, "FLIGHT_DECK_STATE_DIR": rig.box.root.path]) { $1 })
        XCTAssertEqual(retry.status, 0, retry.stderr + retry.stdout)
        try await rig.finish("b1", ["b1.txt": "mended\n"])
        try await untilOnMain("b1.txt", "mended\n")
        let merges = try await rig.merges()
        XCTAssertEqual(merges.count, 1)
        XCTAssertEqual(rig.br.status("b1"), "closed")
        XCTAssertFalse(try rig.card("History").needsYou)
        try await assertMainIsWhatWasTested()
    }

    // MARK: A git that is killed

    /// What the card tells a person to do, as commands: the part of each sentence after its last colon, when that
    /// is a git command.
    private func commands(in card: String) -> [String] {
        card.components(separatedBy: ". ").compactMap { part in
            part.range(of: ": git restore ", options: .backwards).map { String(part[part.index(after: $0.lowerBound)...]).trimmingCharacters(in: .whitespaces) }
        }
    }

    /// The files that the card tells a person to move to the Trash, whole: "a and b" and "a, b and c".
    private func trashed(in card: String) -> [String] {
        card.components(separatedBy: ". ").filter { $0.hasPrefix("Move ") }.flatMap { part -> [String] in
            let names = part.components(separatedBy: ": ").last ?? ""
            return names.components(separatedBy: ", then ")[0].replacingOccurrences(of: " and ", with: ", ").components(separatedBy: ", ")
        }
    }

    /// Git is killed while it brings the landing into main's checkout, with the files of three kinds of
    /// ending: one written, one removed, one never reached. An agent of main stages all of it and its commit is
    /// refused. The person does what the card says, the landing goes on and lands, and no commit of main's
    /// agents has a file of the branch.
    func testALandingWhoseGitWasKilledIsFinishedAndNoAgentCommitsItsFiles() async throws {
        try await two(history: [("b1", [])], files: [".gitattributes": "slow.txt filter=slow\n", "slow.txt": "main's\n", "a.txt": "main's\n"])
        let root = rig.box.root.path, script = root + "/slow.sh"
        // Blocks in the main checkout only, while `block` exists, and says which git it is waiting for.
        try Data("""
            if [ "$(basename "$(pwd -P)")" = '\(URL(fileURLWithPath: rig.project).lastPathComponent)' ] && [ -e '\(root)/block' ]; then
                p=$PPID
                for _ in 1 2 3 4 5 6; do
                    case "$(ps -o command= -p "$p")" in *"merge --ff-only"*) echo "$p" >'\(root)/git-pid'; break;; esac
                    p=$(ps -o ppid= -p "$p" | tr -d ' ')
                done
                : >'\(root)/blocked'
                while [ -e '\(root)/block' ]; do sleep 0.05; done
            fi
            cat
            """.utf8).write(to: URL(fileURLWithPath: script))
        try await rig.git("config", "filter.slow.smudge", "sh '\(script)'")
        try await rig.git("config", "filter.slow.clean", "cat")
        let agent = try await rig.agent(on: "a1"), start = try await rig.main()
        _ = try await rig.agent(on: "b1")
        try Data().write(to: URL(fileURLWithPath: root + "/block"))
        try await rig.finish("b1", ["a.txt": "the branch's\n", "b1.swift": "the branch's\n", "slow.txt": "the branch's\n"])

        // Beats without waiting for the app: its git is blocked, and a wait would be for that.
        var end = Date() + 420
        while !FileManager.default.fileExists(atPath: root + "/blocked"), Date() < end {
            rig.clock.advance(5)
            rig.app.fire()
            try await Task.sleep(for: .milliseconds(80))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: root + "/blocked"), "git never began to bring the landing into main's folder. \(rig.situation)")
        let pid = try XCTUnwrap(rig.git.text(URL(fileURLWithPath: root + "/git-pid")).flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }, "which git")
        XCTAssertNotNil(rig.bytes("b1.swift"), "precondition: git wrote a new file")
        XCTAssertNil(rig.bytes("slow.txt"), "precondition: git removes a file before it writes the new one")
        kill(pid, SIGKILL)
        try FileManager.default.removeItem(atPath: root + "/block")
        end = Date() + 20
        while OrphanedGit.isIn(rig.project), Date() < end { try await Task.sleep(for: .milliseconds(20)) }
        let main = try await rig.main()
        XCTAssertEqual(main, start, "main did not move")

        // The card names what git left, and nothing lands.
        func stopped() throws -> String? { try rig.card("History").lines.first { $0.contains("git stopped halfway") } }
        try await rig.until("the card names what git left", unless: { try await rig.merges().isEmpty ? nil : "it landed over the half of it" }) { try stopped() != nil }
        let first = try XCTUnwrap(try stopped())
        XCTAssertTrue(try rig.card("History").needsYou, first)
        XCTAssertTrue(first.contains("b1.swift"), first)

        // The killed git left its lock, which the card names first. Nothing runs there now, so the person removes it.
        XCTAssertTrue(first.contains(".git/index.lock"), first)
        try FileManager.default.removeItem(atPath: rig.project + "/.git/index.lock")

        // 1. The agent of main stages everything, and its commit is refused.
        let refused = try await rig.box.run("/bin/sh", ["-c", "git add -A && git commit -qm 'all of it'"], cwd: URL(fileURLWithPath: rig.project), environment: rig.environment(of: agent.id))
        XCTAssertNotEqual(refused.status, 0, "a commit that takes the files of a landing that stopped halfway")
        XCTAssertTrue((refused.stdout + refused.stderr).contains("stopped halfway"), refused.stdout + refused.stderr)
        var head = try await rig.main()
        XCTAssertEqual(head, start)

        // 2. The person does what the card says, until it says nothing.
        let trash = URL(fileURLWithPath: root + "/trashed", isDirectory: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        for _ in 0..<6 {
            await rig.beats(20)
            guard let card = try stopped() else { break }
            // The card names the lock that the killed git left, and no git runs there now.
            if card.contains(".git/index.lock") { try? FileManager.default.removeItem(atPath: rig.project + "/.git/index.lock") }
            for name in trashed(in: card) { try FileManager.default.moveItem(atPath: rig.project + "/" + name, toPath: trash.path + "/" + name) }
            for command in commands(in: card) {
                let run = try await rig.box.run("/bin/sh", ["-c", command], cwd: URL(fileURLWithPath: rig.project), environment: rig.git.env)
                XCTAssertEqual(run.status, 0, "\(command): \(run.stderr)")
            }
        }
        XCTAssertNil(try stopped(), "the card still says git stopped halfway")

        // 3. The agent commits its own file, and it alone.
        try await rig.edit(["mine.txt": "mine\n"], as: agent)
        try await rig.commit(["mine.txt"], as: agent)
        let own = try await rig.main(), changed = try await rig.git("show", "--format=", "--name-only", own)
        // The hook adds the task store to every commit, as it does for each agent.
        XCTAssertEqual(changed.split(separator: "\n").filter { !$0.hasPrefix(".beads/") }, ["mine.txt"], "no file of the branch")

        // 4. The landing goes on, over that commit, and lands.
        try await untilOnMain("b1.swift", "the branch's\n")
        head = try await rig.main()
        let merges = try await rig.merges(), others = try await rig.git("log", "--first-parent", "--no-merges", "--format=%H", start + "..main")
        XCTAssertEqual(merges.count, 1)
        XCTAssertEqual(merges.first?.parents.first, own, "over the agent's commit")
        XCTAssertEqual(others, own, "no other commit on main")
        let slow = try await rig.onMain("slow.txt"), a = try await rig.onMain("a.txt"), left = try await rig.uncommitted()
        XCTAssertEqual([slow, a], ["the branch's\n", "the branch's\n"])
        XCTAssertEqual(left, [])
        XCTAssertEqual(rig.bytes("slow.txt"), Data("the branch's\n".utf8))
        XCTAssertEqual(rig.bytes("b1.swift"), Data("the branch's\n".utf8))
        XCTAssertEqual([rig.br.status("a1"), rig.br.status("b1")], ["in_progress", "closed"])
        // The agent's file is none of the branch's, so the merge is built again over it without a second test run:
        // it is the tested merge's branch side, on the agent's commit.
        let tested = try XCTUnwrap(rig.tested.first), theBranch = try await rig.git("rev-parse", tested + "^2")
        XCTAssertEqual(merges.first?.parents.last, theBranch, "what was tested of the branch is what landed")
        try await assertMainIsWhatWasTested(rig.tested + [merges[0].commit])
    }

    // MARK: What it costs

    /// The plan's limits for a project of 50 tasks and three branches with nothing to land: 16 ms of the main
    /// thread a pass, and 12 git processes a minute. Asked for with `FD_LANE_COST=1`: it takes minutes.
    func testWhatThreeBranchesWithNothingToLandCost() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FD_LANE_COST"] == "1", "set FD_LANE_COST=1 to measure")
        func chain(_ name: String, _ count: Int) -> [(id: String, after: [String])] { (1...count).map { ("\(name)\($0)", $0 == 1 ? [] : ["\(name)\($0 - 1)"]) } }
        let branches = ["History", "Export", "Import"]
        rig = try await .make(Plan(title: "Search", tasks: chain("a", 14)), Plan(title: "History", tasks: chain("h", 12)),
                              Plan(title: "Export", tasks: chain("e", 12)), Plan(title: "Import", tasks: chain("i", 12)))
        try await rig.release("Search")
        try await rig.agent(on: "a1")
        for title in branches { try await rig.release(title) }
        // As in the middle of a day: each has landed a wave, and works on the next.
        for name in ["h", "e", "i"] {
            try await rig.finish("\(name)1", ["\(name)1.txt": "good\n"])
            try await rig.until("\(name)1 on main") { try await rig.onMain("\(name)1.txt") != nil }
        }
        for task in ["a1", "h2", "e2", "i2"] { try await rig.agent(on: task) }
        XCTAssertEqual(rig.br.tasks.count, 50)
        XCTAssertEqual(rig.swarm.allRecords.filter(\.keepsLane).count, 3)
        // One agent has stopped to wait for other work: a landing pass asks br about it, and the waker does too.
        let waiter = try await rig.agent(on: "e2")
        rig.app.swarm.recordSignals([.waiting("WAITING: for the code of a1")], session: waiter.id)
        rig.app.show(waiter.id, .idle)
        await rig.beats(120)
        for title in branches { XCTAssertNil(try rig.stage(title), "precondition: nothing to land") }
        XCTAssertTrue(rig.app.swarm.isStopped(waiter.id), "precondition: one agent has stopped")

        func cpu() -> Double {
            var time = timespec()
            clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
            return Double(time.tv_sec) * 1_000 + Double(time.tv_nsec) / 1e6
        }
        func said(_ spent: [Double]) -> String {
            let sorted = spent.sorted()
            func at(_ part: Double) -> String { String(format: "%.2f", sorted[min(sorted.count - 1, Int(Double(sorted.count) * part))]) }
            return "p50 \(at(0.5)), p95 \(at(0.95)), highest \(at(1)) ms over \(sorted.count)"
        }
        var load = [0.0, 0, 0]
        getloadavg(&load, 3)
        let reconciler = rig.store.swarmReconciler
        var passes: [Double] = [], others: [Double] = [], beats: [Double] = []
        // No time goes by, or the app's own timer would start its other passes in between.
        for _ in 0..<200 {
            var before = cpu()
            await rig.landings.pass()
            passes.append(cpu() - before)
            before = cpu()
            await reconciler.pass()
            others.append(cpu() - before)
            await rig.settle()
        }
        for _ in 0..<150 {
            let before = cpu()
            await rig.beat(21)
            beats.append(cpu() - before)
        }

        // Every git that anything here starts, by who asked for what.
        let log = rig.box.root.appendingPathComponent("gits")
        try rig.git.script(rig.box.root.appendingPathComponent("bin/git"), "#!/bin/sh\nprintf '%s\\n' \"$*\" >>'\(log.path)'\nexec /usr/bin/git \"$@\"\n")
        let minutes = 5, brBefore = rig.brRuns.count
        // As the app's clock beats with nobody looking at it.
        for _ in 0..<(minutes * 30) { await rig.beat(2) }
        let gits = rig.noted("gits"), kinds = Dictionary(grouping: gits) { $0.split(separator: " ").filter { $0.allSatisfy { $0.isLetter || $0 == "-" } }.prefix(3).joined(separator: " ") }
        let after = load
        getloadavg(&load, 3)
        print("LANE COST load \(after.map { Int($0) }) to \(load.map { Int($0) }), \(ProcessInfo.processInfo.activeProcessorCount) cores")
        print("LANE COST landing pass, main thread: \(said(passes))")
        print("LANE COST reconciler pass, main thread: \(said(others))")
        print("LANE COST whole beat (reconciler, swarms, locks, landings), main thread: \(said(beats))")
        let brs = Array(rig.brRuns.dropFirst(brBefore)), brKinds = Dictionary(grouping: brs) { $0.prefix(2).joined(separator: " ") }
        print("LANE COST br processes a minute: \(Double(brs.count) / Double(minutes))")
        for (kind, all) in brKinds.sorted(by: { $0.value.count > $1.value.count }) { print("LANE COST   \(Double(all.count) / Double(minutes)) a minute: br \(kind)") }
        print("LANE COST git processes a minute: \(Double(gits.count) / Double(minutes))")
        for (kind, all) in kinds.sorted(by: { $0.value.count > $1.value.count }) { print("LANE COST   \(Double(all.count) / Double(minutes)) a minute: git \(kind)") }
        XCTAssertLessThanOrEqual(passes.sorted()[Int(Double(passes.count) * 0.95)], 16)
        XCTAssertLessThanOrEqual(Double(gits.count) / Double(minutes), 12)
    }
}
