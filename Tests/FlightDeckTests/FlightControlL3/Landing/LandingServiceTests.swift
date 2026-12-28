import FleetKit
import IntakeKit
import XCTest
@testable import FlightDeck

/// A lane's finished waves reach main. Three things must never happen: main gets a commit that was not tested
/// as the rules say, somebody's uncommitted work is lost, or a landing stops and nothing says so.
@MainActor
final class LandingServiceTests: XCTestCase {
    private typealias Op = WireLandingRequest.Op
    private var r: LandingServiceRig!

    override func setUp() async throws {
        r = try LandingServiceRig()
        try await r.start()
    }
    override func tearDown() async throws { await r.remove() }

    /// What a red test prints for each name.
    private func red(_ names: String...) -> String { names.map { "echo 'failed: \($0)'" }.joined(separator: "; ") + "; exit 1" }
    /// Red only where the lane's file is.
    private func redOnTheBranch(_ file: String = "b1.swift") -> String { "if [ -e \(file) ]; then \(red("testB")); fi" }

    private func landed(_ intake: ReleasedIntakeRef, _ file: String, line: UInt = #line) async throws {
        try await r.passes(until: "\(file) is on main", line: line) { try r.read(file) != nil && r.view(intake) == nil }
    }

    // MARK: The way through

    func testAWaveLandsOnMainAndTheLaneGoesOn() async throws {
        let (_, b) = try await r.two()
        try await r.finish("b1", in: b)
        try await landed(b, "b1.swift")
        let merge = try await r.tip(), merges = try await r.merges()
        XCTAssertEqual(merges, 1)
        XCTAssertEqual(r.ran, [merge], "main has what was tested")
        let message = try await r.lane.git("log", "-1", "--format=%s", in: r.project)
        let swarm = try r.lane.swarm(b)
        XCTAssertEqual(message, "Merge \(swarm.laneRef!.branch): History, wave 1")
        let tip = try await r.lane.git("rev-parse", "HEAD", in: swarm.checkout)
        XCTAssertEqual(tip, merge, "main is back in the lane")
        XCTAssertNil(swarm.hold)
        await r.pass()
        XCTAssertTrue(r.lane.claimed.contains("b2"))
        XCTAssertEqual(r.alerts.count, 0)
        XCTAssertEqual(r.locks.holds(project: r.project), [])
    }

    func testTheLaneFinishesRunningTasksFirst() async throws {
        let (_, b) = try await r.two(b: ["b1"], waves: [1: ["b1"]])
        r.lane.open("b3"); r.lane.open("b4")
        r.lane.intakes[1].idMap["n-b3"] = "b3"
        await r.pass()
        XCTAssertTrue(r.lane.claimed.contains("b3"))
        try await r.finish("b1", in: b)
        await r.pass()
        XCTAssertEqual(try r.stage(b), "draining")
        let agent = try XCTUnwrap(try r.lane.swarm(b).agents.first { $0.task == "b3" }).agentName
        XCTAssertEqual(try r.line(b), "Landing wave 1 · waiting for \(agent) to finish")
        XCTAssertEqual(try r.lane.swarm(b).hold?.reason, "landing wave 1")
        XCTAssertEqual(r.ran, [])
        try await r.finish("b3", in: b)
        try await landed(b, "b3.swift")
        XCTAssertNotNil(r.read("b1.swift"))
    }

    func testTheLastWaveLandsBeforeTheSwarmFinishes() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        let checkout = try r.lane.swarm(b).checkout
        try r.gate("while [ ! -e '\(r.root)/go' ]; do sleep 0.05; done")
        try await r.finish("b1", in: b)
        try await r.passes(until: "the tests run") { try r.stage(b) == "testing" && !r.ran.isEmpty }
        XCTAssertEqual(try r.line(b), "Landing wave 1 · running tests")
        for _ in 0..<3 { await r.pass(); await r.lane.tick() }
        XCTAssertNotEqual(try r.lane.swarm(b).state, .stopped)
        XCTAssertTrue(r.lane.exists(checkout))
        try r.write("", to: "go", in: r.root)
        try await landed(b, "b1.swift")
        for _ in 0..<3 { await r.pass(); await r.lane.tick() }
        XCTAssertEqual(try r.lane.swarm(b).stopCause, .finished)
        XCTAssertFalse(r.lane.exists(checkout))
        await r.pass()
        XCTAssertTrue(r.integrator.retired.contains(SwarmService.key(r.project)))
    }

    // MARK: Files in the way

    /// A task of the next wave is ready the moment the last one closes.
    func testTheNextWaveWaitsForTheLanding() async throws {
        let (_, b) = try await r.two()
        await r.pass()
        try r.gate("while [ ! -e '\(r.root)/go' ]; do sleep 0.05; done")
        try await r.finish("b1", in: b)
        XCTAssertEqual(try r.lane.swarm(b).hold?.reason, "landing wave 1", "held before any pass")
        XCTAssertFalse(r.lane.claimed.contains("b2"))
        try r.write("", to: "go", in: r.root)
        try await landed(b, "b1.swift")
        XCTAssertTrue(r.lane.claimed.contains("b2"))
    }

    func testALandingWaitsForAnAgentInItsFiles() async throws {
        let (a, b) = try await r.two()
        let agent = try await r.edit("first.swift", by: a)
        try await r.finish("b1", in: b, file: "first", text: "from the branch")
        try await r.passes(until: "it waits for main") { try r.stage(b) == "waitingForMain" }
        await r.pass()
        let name = try XCTUnwrap(try r.lane.swarm(a).agent(agent)).agentName
        XCTAssertEqual(try r.line(b), "Landing waits for \(name) to commit first.swift")
        XCTAssertEqual(try r.view(b)?.needsYou, false)
        XCTAssertEqual(r.messages.count, 0)
        let held = await r.locks.handle(WireLockRequest(op: "edit", paths: [r.project + "/first.swift"]), caller: .session(agent))
        XCTAssertEqual(held.status, "ok", "the holder may finish")
        await r.pass(after: 300)
        await r.pass()
        XCTAssertEqual(r.messages.map(\.session), [agent])
        XCTAssertEqual(r.messages.first?.text.contains("- first.swift"), true)
        XCTAssertEqual(r.read("first.swift"), "edited by an agent")
        try await r.lane.git("commit", "-q", "-am", "a1", in: r.project)
        // Main changed the same file, so the Integrator has to settle it.
        try await r.passes(until: "the conflict") { try r.stage(b) == "conflict" }
        XCTAssertEqual(r.ran.count, 1)
    }

    /// Its commit is in our files, so the merge with it is another one and is tested again.
    func testItLandsAfterTheAgentsCommitWithBothChanges() async throws {
        let (a, b) = try await r.two(b: ["b1"])
        let lines = (1...30).map { "line \($0)" }.joined(separator: "\n") + "\n"
        try await commitOnMain("shared.swift", lines)
        try await r.lane.git("merge", "-q", "main", in: try r.lane.swarm(b).checkout)
        _ = try await r.edit("shared.swift", by: a)
        let theirs = lines.replacingOccurrences(of: "line 30\n", with: "the agent's\n")
        try r.write(theirs, to: "shared.swift")
        try await r.finish("b1", in: b, file: "shared", text: lines.replacingOccurrences(of: "line 1\n", with: "the branch's\n"))
        try await r.passes(until: "it waits for main") { try r.stage(b) == "waitingForMain" }
        await r.pass()
        XCTAssertEqual(r.read("shared.swift"), theirs)
        try await r.lane.git("commit", "-q", "-am", "a1", in: r.project)
        for _ in 0..<3 { r.lane.rig.now += 121; await r.locks.sweep() }
        let both = theirs.replacingOccurrences(of: "line 1\n", with: "the branch's\n")
        try await r.passes(until: "it lands") { r.read("shared.swift") == both }
        let tip = try await r.tip()
        XCTAssertEqual(r.ran.count, 2)
        XCTAssertEqual(r.ran.last, tip)
    }

    /// Git can stop in the middle of writing main's files. Nothing tells them from an agent's then.
    func testAPartOfALandingInMainIsToldToThePerson() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        try r.write("from the branch", to: "first.swift", in: try r.lane.swarm(b).checkout)
        let stuck = r.project + "/first.swift"
        XCTAssertEqual(chflags(stuck, UInt32(UF_IMMUTABLE)), 0)
        defer { chflags(stuck, 0) }
        try await r.finish("b1", in: b)
        try await r.passes(until: "it stops") { try r.stage(b) == "halted" }
        let line = try XCTUnwrap(try r.line(b))
        XCTAssertTrue(line.hasPrefix("Landing stopped: git stopped halfway in the main checkout, "), line)
        XCTAssertTrue(line.contains("b1.swift"), line)
        XCTAssertEqual(r.alerts.count, 1)
        XCTAssertEqual(r.messages.count, 0, "no agent is asked to commit it")
        let merges = try await r.merges()
        XCTAssertEqual(merges, 0)
    }

    func testItLandsOnceTheAgentHasPutTheFileBack() async throws {
        let (a, b) = try await r.two()
        _ = try await r.edit("first.swift", by: a)
        try await r.finish("b1", in: b, file: "first", text: "from the branch")
        try await r.passes(until: "it waits for main") { try r.stage(b) == "waitingForMain" }
        await r.pass()
        XCTAssertEqual(r.read("first.swift"), "edited by an agent")
        try await r.lane.git("checkout", "--", "first.swift", in: r.project)
        for _ in 0..<3 { r.lane.rig.now += 121; await r.locks.sweep() }
        try await r.passes(until: "it lands") { r.read("first.swift") == "from the branch" }
        XCTAssertEqual(r.ran.count, 1)
    }

    func testAnAgentThatTakesHalfAnHourIsToldToThePerson() async throws {
        let (a, b) = try await r.two()
        _ = try await r.edit("first.swift", by: a)
        try await r.finish("b1", in: b, file: "first", text: "from the branch")
        try await r.passes(until: "it waits for main") { try r.stage(b) == "waitingForMain" }
        XCTAssertEqual(r.locks.holds(project: r.project)?.count, 1)
        await r.pass(after: 1_801)
        XCTAssertEqual(try r.view(b)?.needsYou, true)
        XCTAssertEqual(r.alerts.count, 1)
        XCTAssertEqual(r.locks.holds(project: r.project), [], "new edits go on")
        XCTAssertNil(try r.lane.swarm(b).hold, "and so does the lane")
        await r.pass()
        XCTAssertEqual(r.alerts.count, 1)
        XCTAssertEqual(r.read("first.swift"), "edited by an agent")
    }

    func testAFileNoAgentHoldsAsksTheUserAtOnce() async throws {
        let (_, b) = try await r.two()
        try r.write("mine", to: "b1.swift")
        try await r.finish("b1", in: b)
        try await r.passes(until: "it asks") { try r.view(b)?.needsYou == true }
        XCTAssertEqual(try r.line(b), "Landing waits for you: b1.swift has changes in the main checkout that no agent holds. Commit them or move them away")
        XCTAssertEqual(r.alerts.map(\.title), ["A landing waits for you"])
        XCTAssertEqual(r.messages.count, 0)
        XCTAssertEqual(r.read("b1.swift"), "mine")
        let retry = await r.request(Op.retry, b)
        XCTAssertEqual(retry.status, "refused")
        XCTAssertTrue(retry.text?.contains("b1.swift") == true)
        try FileManager.default.removeItem(atPath: r.project + "/b1.swift")
        try await landed(b, "b1.swift")
        XCTAssertEqual(r.read("b1.swift"), "b1")
    }

    func testUncommittedWorkElsewhereStays() async throws {
        let (a, b) = try await r.two()
        _ = try await r.edit("first.swift", by: a)
        try r.write("new", to: "untracked.swift")
        try await r.finish("b1", in: b)
        try await landed(b, "b1.swift")
        XCTAssertEqual(r.read("first.swift"), "edited by an agent")
        XCTAssertEqual(r.read("untracked.swift"), "new")
    }

    func testTheWrongBranchWaitsForThePerson() async throws {
        let (_, b) = try await r.two()
        try await r.lane.git("checkout", "-q", "-b", "feature", in: r.project)
        try await r.finish("b1", in: b)
        try await r.passes(until: "it asks") { try r.view(b)?.needsYou == true }
        XCTAssertEqual(try r.line(b), "Landing waits for you: the main checkout is on feature, not on main")
        try await r.lane.git("checkout", "-q", "main", in: r.project)
        try await landed(b, "b1.swift")
    }

    // MARK: Restarts

    /// Each stage that lasts, and then a new app over what is on disk.
    func testARestartAtEveryStageEndsWithOneLanding() async throws {
        let (_, b) = try await r.two()
        // The n-th test waits for the file go<n>.
        let turn = "n=$(wc -l < '\(r.root)/ran' | tr -d ' '); while [ ! -e '\(r.root)/go'$n ]; do sleep 0.05; done; "
        try r.gate(turn + redOnTheBranch())
        func restart(_ stage: String, line: UInt = #line) async throws {
            XCTAssertEqual(try r.stage(b), stage, line: line)
            r.relaunch()
            XCTAssertNil(try r.view(b), "nothing is read before the first pass", line: line)
            await r.pass()
            XCTAssertEqual(try r.stage(b), stage, line: line)
        }
        func testing(_ stage: String, _ n: Int) async throws {
            try await r.passes(until: "test \(n)") { try r.stage(b) == stage && r.ran.count == n }
            try await restart(stage)
            XCTAssertEqual(r.ran.count, n, "it waits for the same test")
            try r.write("", to: "go\(n)", in: r.root)
        }
        try await r.finish("b1", in: b)
        try await testing("testing", 1)
        try await testing("retesting", 2)
        try await testing("testingMain", 3)
        try await r.passes(until: "triage") { try r.stage(b) == "triage" }
        let asked = r.integrator.asked.count
        try await restart("triage")
        XCTAssertEqual(r.integrator.asked.count, asked + 1, "the question is put again; LandingAgent knows that it is open")
        let about = try XCTUnwrap(r.integrator.asked.last?.run.question)
        let reply = await r.request(Op.blame, tasks: ["b1"], text: "b1.swift", about: about, as: .session(r.integrator.tab))
        XCTAssertEqual(reply.status, "ok", reply.text ?? "")
        try await restart("fixing")
        // The fix, and a file of the person in the way at the next stage.
        try r.gate("exit 0")
        try r.write("mine", to: "fixed.swift")
        try await r.finish("b1", in: b, file: "fixed")
        try await r.passes(until: "it waits for main") { try r.stage(b) == "waitingForMain" }
        try await restart("waitingForMain")
        XCTAssertEqual(r.read("fixed.swift"), "mine")
        try FileManager.default.removeItem(atPath: r.project + "/fixed.swift")
        try await landed(b, "fixed.swift")
        r.relaunch()
        await r.pass(); await r.pass()
        let merges = try await r.merges()
        XCTAssertEqual(merges, 1)
        XCTAssertNil(try r.view(b))
        XCTAssertEqual(r.locks.holds(project: r.project), [])
    }

    /// The stages that pass in a moment, as a crash in them leaves the file. The test that ran is ended, and
    /// nothing else uses the folder until it is gone.
    func testARestartInAShortStageEndsWithOneLanding() async throws {
        let (_, b) = try await r.two(b: ["b1", "b2", "b3", "b4"])
        for (n, stage) in [LandingStage.draining, .queued, .merging].enumerated() {
            let task = "b\(n + 1)"
            try r.gate("sleep 60")
            try await r.finish(task, in: b)
            let before = r.ran.count
            try await r.passes(until: "the test runs") { r.ran.count > before }
            let store = LandingStore(root: r.stateRoot)
            var (key, book) = try XCTUnwrap(store.load().first)
            book.runs[0].stage = stage
            book.runs[0].merge = nil
            book.runs[0].gates = []
            store.save(book, project: key)
            try r.gate("exit 0")
            r.relaunch()
            try await landed(b, task + ".swift")
            let merges = try await r.merges()
            XCTAssertEqual(merges, n + 1, "\(stage)")
            key = ""
            await r.pass(); await r.pass()
        }
    }

    /// The app quits between the fast-forward and the save.
    func testALandingThatWasNotNotedIsNotDoneAgain() async throws {
        let (_, b) = try await r.two()
        try r.write("mine", to: "b1.swift")
        try await r.finish("b1", in: b)
        try await r.passes(until: "it asks") { try r.view(b)?.needsYou == true }
        let run = try XCTUnwrap(r.landing.run(try XCTUnwrap(savedRuns().first).id)), merge = try XCTUnwrap(run.merge)
        try FileManager.default.removeItem(atPath: r.project + "/b1.swift")
        try await r.lane.git("merge", "-q", "--ff-only", merge, in: r.project)
        r.relaunch()
        try await landed(b, "b1.swift")
        let tip = try await r.tip(), merges = try await r.merges()
        XCTAssertEqual(tip, merge)
        XCTAssertEqual(merges, 1)
        XCTAssertEqual(r.ran.count, 1)
    }

    private func savedRuns() -> [LandingRun] { LandingStore(root: r.stateRoot).load().values.flatMap(\.runs) }

    /// Started, and the app quit before it noted the id.
    func testATestThatNobodyNotedIsEndedFirst() async throws {
        let (_, b) = try await r.two()
        try await r.finish("b1", in: b)
        try await landed(b, "b1.swift")
        let lost = try r.gates.start("sleep 60", in: r.folder, environment: ["PATH": "/usr/bin:/bin"])
        r.relaunch()
        await r.pass()
        try await r.finish("b2", in: b)
        try await landed(b, "b2.swift")
        XCTAssertNotEqual(r.gates.state(lost), .running)
    }

    func testAnAnswerThatWasNotNotedCounts() async throws {
        let (_, b, _) = try await conflict()
        try r.write("both", to: "first.swift", in: r.folder)
        try await r.lane.git("add", "first.swift", in: r.folder)
        let run = try XCTUnwrap(savedRuns().first)
        let git = LandingGit(runner: r.lane.runner, environment: { ProcessInfo.processInfo.environment })
        let built = await git.conclude(main: run.mainTip!, lane: run.source!, message: "x", in: r.folder)
        guard case .built = built else { return XCTFail("\(built)") }
        r.relaunch()
        try await r.passes(until: "it lands") { r.read("first.swift") == "both" }
        XCTAssertNil(try r.view(b))
    }

    // MARK: Main moves

    /// A landing that passed its tests and waits, because the person has a file in the way.
    private func waiting() async throws -> ReleasedIntakeRef {
        let (_, b) = try await r.two()
        try r.write("mine", to: "b1.swift")
        try await r.finish("b1", in: b)
        try await r.passes(until: "it waits") { try r.view(b)?.needsYou == true }
        XCTAssertEqual(r.ran.count, 1)
        return b
    }

    private func commitOnMain(_ path: String, _ text: String) async throws {
        try r.write(text, to: path)
        try await r.lane.git("add", path, in: r.project)
        try await r.lane.git("commit", "-q", "-m", "main " + text, "--", path, in: r.project)
    }

    func testMainMovingElsewhereIsNotTestedAgain() async throws {
        let b = try await waiting()
        try await commitOnMain("elsewhere.swift", "1")
        let moved = try await r.tip()
        try FileManager.default.removeItem(atPath: r.project + "/b1.swift")
        try await landed(b, "b1.swift")
        XCTAssertEqual(r.ran.count, 1)
        let parent = try await r.tip("main^1")
        XCTAssertEqual(parent, moved)
    }

    func testMainChangingOurFilesIsTestedAgainAndHaltsAtThree() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        // Main changes a file that the branch changes too, in another place, while each of the first three runs.
        let lines = (1...30).map { "line \($0)" }.joined(separator: "\n") + "\n"
        try await commitOnMain("shared.swift", lines)
        let lane = try r.lane.swarm(b).checkout
        try await r.lane.git("merge", "-q", "main", in: lane)
        try r.gate("""
            n=$(wc -l < '\(r.root)/ran' | tr -d ' ')
            [ $n -gt 3 ] || { sed -i '' "30s/.*/main $n/" '\(r.project)/shared.swift' && git -C '\(r.project)' commit -q -am "main $n"; }
            """)
        try await r.finish("b1", in: b, file: "shared", text: lines.replacingOccurrences(of: "line 1\n", with: "branch\n"))
        try await r.passes(until: "it stops") { try r.stage(b) == "halted" }
        XCTAssertEqual(r.ran.count, 3)
        XCTAssertEqual(try r.line(b), "Landing stopped: main changed the same files 3 times")
        XCTAssertEqual(r.alerts.map(\.title), ["A landing stopped"])
        let merges = try await r.merges()
        XCTAssertEqual(merges, 0)
        XCTAssertEqual(try r.lane.swarm(b).hold, .lastWave, "the landing's own hold is gone; the swarm's keeps the unlanded lane")
        let retry = await r.request(Op.retry, b)
        XCTAssertEqual(retry.status, "ok", retry.text ?? "")
        try await r.passes(until: "it lands") { r.read("shared.swift")?.hasPrefix("branch\n") == true }
        XCTAssertTrue(r.read("shared.swift")?.contains("main 3") == true)
    }

    // MARK: Tests that fail

    func testAFlakyFailureLands() async throws {
        let (_, b) = try await r.two()
        try r.gate("if [ ! -e '\(r.root)/once' ]; then touch '\(r.root)/once'; \(red("testX")); fi")
        try await r.finish("b1", in: b)
        try await landed(b, "b1.swift")
        XCTAssertEqual(r.ran.count, 2)
        XCTAssertEqual(Set(r.ran).count, 1)
        XCTAssertEqual(r.integrator.asked.count, 0)
    }

    func testARedMainIsFiledWithTheMainIntakeAndTheLaneLands() async throws {
        let (a, b) = try await r.two()
        try r.gate(red("testMain"))
        try await r.finish("b1", in: b)
        try await landed(b, "b1.swift")
        XCTAssertEqual(r.ran.count, 3)
        await r.pass(); await r.pass()
        let made = r.lane.rig.backend.createdTasks
        XCTAssertEqual(made.map(\.intake), [a.id])
        XCTAssertEqual(made.map(\.title), ["Main fails its own tests"])
        let body = try XCTUnwrap(made.first).description
        XCTAssertTrue(body.contains("- testMain"), body)
        XCTAssertFalse(body.contains(r.root), body)
        // What the task tells its agent to run.
        let log = await r.request(Op.log, a)
        XCTAssertEqual(log.text, "failed: testMain")
        XCTAssertTrue(FileManager.default.fileExists(atPath: log.landings.first?.log ?? ""))
        XCTAssertEqual(r.lane.rig.backend.reopened.count, 0)
        // The next wave does not file it again.
        try await r.finish("b2", in: b)
        try await landed(b, "b2.swift")
        await r.pass()
        XCTAssertEqual(r.lane.rig.backend.createdTasks.count, 1)
    }

    func testARedMainWithNoIntakeAsksTheUser() async throws {
        let (a, b) = try await r.two()
        r.lane.service.stop(swarm: try r.lane.swarm(a).id)
        try r.gate(red("testMain"))
        try await r.finish("b1", in: b)
        try await landed(b, "b1.swift")
        await r.pass()
        XCTAssertEqual(r.lane.rig.backend.createdNeeds.map(\.title), ["Main fails its own tests"])
        XCTAssertEqual(r.alerts.map(\.title), ["Main fails its own tests"])
        XCTAssertEqual(r.lane.rig.backend.createdTasks.count, 0)
    }

    func testABlamedTaskIsReopenedWithTheOutput() async throws {
        let (_, b) = try await r.two()
        try r.gate("echo '\(r.root)/repo.fc/_landing/b1.swift:3 is wrong'; " + redOnTheBranch())
        try await r.finish("b1", in: b)
        try await r.passes(until: "triage") { !r.integrator.asked.isEmpty }
        guard case .failed(let logs, let main, let failures, let undecided) = r.integrator.asked[0].ask else { return XCTFail() }
        XCTAssertEqual([logs.count, main == nil ? 0 : 1], [2, 1])
        XCTAssertEqual(failures, ["testB"])
        XCTAssertFalse(undecided)
        let about = r.integrator.asked[0].run.question, tab = ControlCaller.session(r.integrator.tab)
        let stranger = await r.request(Op.blame, tasks: ["a1"], text: "x", about: about, as: tab)
        XCTAssertEqual(stranger.status, "refused")
        let reply = await r.request(Op.blame, tasks: ["b1"], text: "testB wants more", about: about, as: tab)
        XCTAssertEqual(reply.status, "ok", reply.text ?? "")
        let comment = try XCTUnwrap(r.lane.rig.backend.reopened.first)
        XCTAssertEqual(comment.id, "b1")
        XCTAssertTrue(comment.comment.contains("testB wants more") && comment.comment.contains("b1.swift:3 is wrong"), comment.comment)
        XCTAssertFalse(comment.comment.contains(r.root), comment.comment)
        XCTAssertTrue(comment.comment.contains("flightdeck landing log \(b.id.uuidString.lowercased())"))
        XCTAssertEqual(try r.line(b), "Landing wave 1 · waiting for b1 to be fixed")
        await r.pass()
        XCTAssertNil(try r.lane.swarm(b).hold, "the lane has to claim the fix")
        XCTAssertEqual(r.lane.claimed.filter { $0 == "b1" }.count, 2)
        XCTAssertNil(r.read("b1.swift"))
        try r.gate("exit 0")
        try await r.finish("b1", in: b, file: "fix")
        try await landed(b, "fix.swift")
        XCTAssertNotNil(r.read("b1.swift"))
    }

    func testAFiledTaskIsTheBranchs() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        try r.gate(redOnTheBranch())
        try await r.finish("b1", in: b)
        try await r.passes(until: "triage") { !r.integrator.asked.isEmpty }
        let about = r.integrator.asked[0].run.question
        let reply = await r.request(Op.file, title: "--Make both fit", text: "they clash", about: about, as: .session(r.integrator.tab))
        XCTAssertEqual(reply.status, "ok", reply.text ?? "")
        XCTAssertEqual(r.lane.rig.backend.createdTasks.map(\.title), ["Make both fit"])
        XCTAssertEqual(r.lane.rig.backend.createdTasks.map(\.intake), [b.id])
        await r.pass()
        XCTAssertTrue(r.lane.claimed.contains("made-1"))
        try r.gate("exit 0")
        try await r.finish("made-1", in: b)
        try await landed(b, "made-1.swift")
    }

    func testTestsThatAreCutOffTwiceStopTheLanding() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        try r.gate("sleep 60")
        try await r.finish("b1", in: b)
        for n in 1...2 {
            try await r.passes(until: "test \(n) runs") { r.ran.count == n && !r.gates.unfinished(in: r.folder).isEmpty }
            r.gates.unfinished(in: r.folder).forEach(r.gates.cancel)
        }
        try await r.passes(until: "it stops") { try r.stage(b) == "halted" }
        XCTAssertEqual(try r.line(b), "Landing stopped: the tests were cut off twice")
        XCTAssertNil(r.read("b1.swift"))
        try r.gate("exit 0")
        _ = await r.request(Op.retry, b)
        try await landed(b, "b1.swift")
        XCTAssertEqual(r.ran.count, 3)
    }

    func testTestsThatNeverEndStopTheLanding() async throws {
        r.gateLimit = 1
        r.relaunch(swarms: false)
        let (_, b) = try await r.two(b: ["b1"])
        try r.gate("sleep 60")
        try await r.finish("b1", in: b)
        try await r.passes(until: "it stops") { try r.stage(b) == "halted" }
        XCTAssertEqual(try r.line(b), "Landing stopped: the tests took longer than 3 hours")
        XCTAssertEqual(r.ran.count, 1)
        XCTAssertNil(r.read("b1.swift"))
    }


    // MARK: The Integrator

    /// Main and the branch both changed first.swift.
    private func conflict(_ tasks: [String] = ["b1", "b2"]) async throws -> (ReleasedIntakeRef, ReleasedIntakeRef, about: String) {
        let (a, b) = try await r.two(b: tasks)
        try await commitOnMain("first.swift", "main's")
        try await r.finish("b1", in: b, file: "first", text: "the branch's")
        try await r.passes(until: "the question") { !r.integrator.asked.isEmpty }
        XCTAssertEqual(r.integrator.asked.map(\.ask), [.conflict(["first.swift"])])
        return (a, b, try XCTUnwrap(r.integrator.asked[0].run.question))
    }

    func testOnlyTheProjectsIntegratorMayAnswer() async throws {
        let (_, b, about) = try await conflict()
        let agent = try XCTUnwrap(try r.lane.swarm(b).agents.first).session
        XCTAssertEqual([agent, r.integrator.tab].map(r.landing.isIntegrator), [false, true])
        for caller in [ControlCaller.session(agent), .session(UUID()), .invalid, .intakeRunner(b.id)] {
            let reply = await r.request(Op.resolved, b, about: about, as: caller)
            XCTAssertEqual(reply.status, "refused")
            XCTAssertEqual(reply.text, LandingText.notYours)
        }
        let tab = ControlCaller.session(r.integrator.tab)
        for wrong in [nil, "an-older-one"] {
            let reply = await r.request(Op.resolved, about: wrong, as: tab)
            XCTAssertEqual(reply.status, "refused", "\(String(describing: wrong))")
            XCTAssertTrue(reply.text?.contains(about) == true)
        }
        let early = await r.request(Op.resolved, about: about, as: tab)
        XCTAssertEqual(early.text, "These files are not settled yet: first.swift.")
        let other = await r.request(Op.notOurs, text: "x", about: about, as: tab)
        XCTAssertEqual(other.status, "refused")
        XCTAssertEqual(try r.stage(b), "conflict")
        try r.write("both", to: "first.swift", in: r.folder)
        try await r.lane.git("add", "first.swift", in: r.folder)
        let reply = await r.request(Op.resolved, about: about, as: tab)
        XCTAssertEqual(reply.status, "ok", reply.text ?? "")
        try await r.passes(until: "it lands") { r.read("first.swift") == "both" }
        XCTAssertEqual(r.ran.count, 1, "what the Integrator wrote was tested")
        let late = await r.request(Op.resolved, about: about, as: tab)
        XCTAssertEqual(late.text, LandingText.questionIsOver)
    }

    func testAnIntegratorThatDoesNotAnswerStopsTheLanding() async throws {
        let (_, b, _) = try await conflict(["b1"])
        r.integrator.stopped = [.init(run: try XCTUnwrap(savedRuns().first).id, reason: "the Integrator cannot settle it: no idea")]
        await r.pass()
        XCTAssertEqual(try r.line(b), "Landing stopped: the Integrator cannot settle it: no idea")
        XCTAssertEqual(r.alerts.count, 1)
        // The same question again, after a Retry.
        _ = await r.request(Op.retry, b)
        try await r.passes(until: "it asks again") { r.integrator.asked.count == 2 }
    }

    /// A question can take minutes to get there, and nothing may wait for that.
    func testASlowQuestionHoldsUpNothing() async throws {
        let (_, b) = try await r.two()
        var go = false
        r.integrator.duringAsk = { while !go { try? await Task.sleep(nanoseconds: 2_000_000) } }
        r.integrator.takesQuestions = false
        r.integrator.why = "its tab did not open"
        try await commitOnMain("first.swift", "main's")
        try await r.finish("b1", in: b, file: "first", text: "the branch's")
        let end = Date() + 30
        while try r.stage(b) != "conflict", Date() < end { await r.landing.pass(); await r.lane.settle() }
        let passed = await r.lane.ends(within: 10) { [r] in await r!.landing.pass() }
        XCTAssertTrue(passed)
        XCTAssertEqual(try r.stage(b), "conflict")
        go = true
        await r.settle()
        XCTAssertEqual(try r.line(b), "Landing stopped: its tab did not open")
    }

    func testABlockSaidWhileNoAppRanIsHeard() async throws {
        _ = try await conflict()
        r.integrator.waiting = [r.integrator.tab]
        r.lastBlock = "they cannot both hold"
        r.relaunch()
        await r.pass()
        XCTAssertEqual(r.integrator.heardTexts, ["they cannot both hold"])
    }

#if canImport(AppKit)
    /// What the Integrator is told each side was for.
    func testTheTasksBehindEachSideAreFound() async throws {
        let (a, b, _) = try await conflict()
        for task in ["a1", "b1"] {
            r.lane.rig.backend.details[task] = TaskDetail(id: task, title: "Task " + task, description: "", acceptance: "", status: "closed", assignee: nil)
        }
        // Another task of main, after it, has nothing to do with the file.
        await r.lane.visibility.noteClose("a1", project: r.project, lane: "main", checkout: r.project)
        await r.lane.visibility.settle()
        r.lane.rig.now += 60
        try await commitOnMain("later.swift", "x")
        await r.lane.visibility.noteClose("a2", project: r.project, lane: "main", checkout: r.project)
        await r.lane.visibility.settle()
        let run = try XCTUnwrap(savedRuns().first)
        // Closes of weeks ago, which git must not be asked about one by one.
        let old = (0..<40).map { LaneVisibility.Closed(task: "old\($0)", commit: String(format: "%040d", $0), lane: "main", at: .distantPast) }
        let sides = LandingSides(git: LandingGit(runner: r.lane.runner, environment: { ProcessInfo.processInfo.environment }),
                                 closed: old + r.lane.visibility.closed(project: r.project), backend: r.lane.rig.backend)
        r.lane.runner.forget()
        let found = await sides.sides(of: run, files: ["first.swift"], plan: { $0 == a.id ? "docs/plans/search/plan.md" : nil },
                                      owners: ["a1": a.id, "b1": b.id])
        XCTAssertEqual(found.main.tasks.map(\.id), ["a1"])
        XCTAssertLessThan(r.lane.runner.calls.filter { $0.contains("rev-list") }.count, 10)
        XCTAssertEqual(found.main.plan, "docs/plans/search/plan.md")
        XCTAssertEqual(found.branch.tasks.map(\.id), ["b1"])
        let brought = await sides.tasks(of: run)
        XCTAssertEqual(brought.map(\.id), ["b1"])
    }
#endif

    // MARK: Several lanes

    /// A tab that works with no task ends by nothing but itself, so the person hears of it.
    func testAWaitThatNothingWatchesRingsAfterHalfAnHour() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        let agent = try XCTUnwrap(try r.lane.swarm(b).agents.first)
        r.lane.rig.host.busy = [agent.session]
        try await r.finish("b1", in: b)
        try await r.passes(until: "it waits") { try r.line(b) == "Landing wave 1 · waiting for \(agent.agentName) to finish" }
        XCTAssertEqual(try r.view(b)?.needsYou, false)
        await r.pass(after: 1_801)
        await r.pass()
        XCTAssertEqual(try r.view(b)?.needsYou, true)
        XCTAssertEqual(r.alerts.map(\.title), ["A landing is taking long"])
        r.lane.rig.host.busy = []
        try await landed(b, "b1.swift")
    }

    /// Git may fail for a moment. It is tried twice more, and then the person hears git's words.
    func testGitThatGoesOnFailingStopsTheLanding() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        let hook = r.project + "/.git/hooks/pre-merge-commit"
        for name in ["pre-merge-commit", "pre-commit"] {
            let path = r.project + "/.git/hooks/" + name
            try Data("#!/bin/sh\ncase $PWD in */_landing) echo x >> '\(r.root)/hooked'; echo \"no: $PWD/a.swift\" >&2; exit 1;; esac\n".utf8).write(to: URL(fileURLWithPath: path))
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        }
        XCTAssertTrue(r.lane.exists(hook))
        try await r.finish("b1", in: b)
        try await r.passes(until: "it stops") { try r.stage(b) == "halted" }
        XCTAssertEqual(try r.line(b), "Landing stopped: no: a.swift")
        XCTAssertEqual(r.read("hooked", in: r.root), "x\nx\nx\n")
        XCTAssertNil(r.read("b1.swift"))
    }

    // MARK: Order

    func testTwoLanesLandOneAfterTheOther() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        let c = r.lane.release(["c1"], title: "Export")
        r.waves[c.id] = [1: ["c1"]]
        await r.pass(); await r.pass()
        try r.gate("while [ ! -e '\(r.root)/go' ]; do sleep 0.05; done")
        try await r.finish("b1", in: b)
        try await r.passes(until: "b's tests run") { try r.stage(b) == "testing" && r.ran.count == 1 }
        try await r.finish("c1", in: c)
        await r.pass(); await r.pass()
        XCTAssertEqual(try r.line(c), "Landing wave 1 · after History")
        XCTAssertEqual(r.ran.count, 1)
        try r.write("", to: "go", in: r.root)
        try await landed(b, "b1.swift")
        try await landed(c, "c1.swift")
        XCTAssertEqual(r.ran.count, 2)
        let parent = try await r.tip("main^1")
        XCTAssertEqual(parent, r.ran[0], "c was tested on top of b")
    }

    func testALaneWaitingForCodeIsUpdated() async throws {
        let (_, b) = try await r.two()
        r.lane.open("b9", after: ["a1"])
        r.lane.intakes[1].idMap["n-b9"] = "b9"
        let swarm = try r.lane.swarm(b)
        try await commitOnMain("a1.swift", "a1")
        await r.close("a1")
        for _ in 0..<4 { await r.pass() }
        XCTAssertEqual(r.read("a1.swift", in: swarm.checkout), "a1")
        XCTAssertTrue(r.lane.claimed.contains("b9"), r.lane.why("b9"))
    }

    /// An agent that stopped to wait for the code of a task that main has holds its lane busy, so main goes in
    /// by the landing's own step, and the waker then wakes it (real git, both parts).
    func testAnAgentWaitingForCodeThatMainHasIsWokenOnceMainIsInItsLane() async throws {
        var sent: [String] = []
        r.lane.service.sendText = { text, _ in sent.append(text); return nil }
        let (_, b) = try await r.two(b: ["b1"])
        let swarm = try r.lane.swarm(b)
        let agent = try XCTUnwrap(swarm.agents.first { $0.task == "b1" })
        r.lane.rig.backend.dependsOn["b1"] = ["a1"]
        r.lane.service.recordSignals([.blocked("needs what a1 builds")], session: agent.session)
        // It is seen to wait while a1 is open.
        await r.lane.service.waker.pass()
        XCTAssertEqual(sent, [])
        try await commitOnMain("a1.swift", "a1")
        await r.close("a1")
        for _ in 0..<4 {
            await r.pass()
            await r.lane.service.waker.pass()
            await r.settle()
        }
        XCTAssertEqual(r.read("a1.swift", in: swarm.checkout), "a1", "main is in the lane")
        XCTAssertEqual(sent, [WorkWait.text(.landed(["a1"]), task: "b1", isForWork: false)])
    }

    /// An agent that stopped for a person, and names no task and has none that its own waits for, is no reason to
    /// change the code under the others of its lane.
    func testAnAgentBlockedOnAPersonDoesNotLetMainIn() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        let swarm = try r.lane.swarm(b)
        let agent = try XCTUnwrap(swarm.agents.first { $0.task == "b1" })
        r.lane.service.recordSignals([.blocked("which of the two colours do you want?")], session: agent.session)
        try await commitOnMain("a1.swift", "a1")
        await r.close("a1")
        for _ in 0..<4 { await r.pass() }
        XCTAssertNil(r.read("a1.swift", in: swarm.checkout), "main is not in the lane")
    }

    /// While another agent of the lane works, main waits for a quiet moment, though one agent waits for it.
    func testMainWaitsForAQuietLaneWhileAnotherAgentWorks() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        r.lane.open("b3"); r.lane.intakes[1].idMap["n-b3"] = "b3"
        await r.pass()
        let swarm = try r.lane.swarm(b)
        let waiting = try XCTUnwrap(swarm.agents.first { $0.task == "b1" }), other = try XCTUnwrap(swarm.agents.first { $0.task == "b3" })
        r.lane.rig.backend.dependsOn["b1"] = ["a1"]
        r.lane.service.recordSignals([.blocked("needs what a1 builds")], session: waiting.session)
        r.lane.rig.host.busy = [other.session]
        try await commitOnMain("a1.swift", "a1")
        await r.close("a1")
        for _ in 0..<4 { await r.pass() }
        XCTAssertNil(r.read("a1.swift", in: swarm.checkout), "main is not in the lane while b3 works")
        r.lane.rig.host.busy = []
        for _ in 0..<4 { await r.pass() }
        XCTAssertEqual(r.read("a1.swift", in: swarm.checkout), "a1", "at the next quiet moment")
    }

    /// The stopped agent is told once why main, which has what it waits for, did not come in.
    func testAStoppedAgentIsToldOnceWhyMainDidNotComeIn() async throws {
        var sent: [String] = []
        r.lane.service.sendText = { text, _ in sent.append(text); return nil }
        let (_, b) = try await r.two(b: ["b1"])
        let swarm = try r.lane.swarm(b)
        let agent = try XCTUnwrap(swarm.agents.first { $0.task == "b1" })
        r.lane.rig.backend.dependsOn["b1"] = ["a1"]
        r.lane.service.recordSignals([.blocked("needs what a1 builds")], session: agent.session)
        try await commitOnMain("a1.swift", "a1")
        await r.close("a1")
        // Its own edit of a file that main changed.
        try r.write("mine", to: "a1.swift", in: swarm.checkout)
        for _ in 0..<5 { await r.pass() }
        XCTAssertEqual(sent, [LandingText.mainDidNotCome(.changedHere(["a1.swift"]))])
        XCTAssertEqual(r.read("a1.swift", in: swarm.checkout), "mine")
        // Committed, it conflicts with main's: a second cause, and it is told once more.
        try await r.lane.git("add", "a1.swift", in: swarm.checkout)
        try await r.lane.git("commit", "-q", "-m", "mine", in: swarm.checkout)
        for _ in 0..<5 { await r.pass() }
        XCTAssertEqual(sent, [LandingText.mainDidNotCome(.changedHere(["a1.swift"])), LandingText.mainDidNotCome(.conflicts(["a1.swift"]))])
    }

    /// Its own lock on the file is not "another agent has it open": the sentence says so, or says you.
    func testAStoppedAgentThatHoldsTheFileItselfIsNotToldThatAnotherAgentDoes() async throws {
        var sent: [String] = []
        r.lane.service.sendText = { text, _ in sent.append(text); return nil }
        let (_, b) = try await r.two(b: ["b1"])
        let swarm = try r.lane.swarm(b)
        let agent = try XCTUnwrap(swarm.agents.first { $0.task == "b1" })
        r.locks.prepare(project: r.project, root: swarm.checkout)
        await r.locks.settle()
        let reply = await r.locks.handle(WireLockRequest(op: WireLockRequest.Op.edit, paths: [swarm.checkout + "/a1.swift"]), caller: .session(agent.session))
        XCTAssertEqual(reply.status, "ok", reply.text ?? "")
        r.lane.rig.backend.dependsOn["b1"] = ["a1"]
        r.lane.service.recordSignals([.blocked("needs what a1 builds")], session: agent.session)
        try await commitOnMain("a1.swift", "a1")
        await r.close("a1")
        for _ in 0..<5 { await r.pass() }
        XCTAssertEqual(sent, [LandingText.mainDidNotCome(.heldByYou(["a1.swift"]))])
        XCTAssertNil(r.read("a1.swift", in: swarm.checkout), "main is not in the lane")
    }

    // MARK: Settings

    func testAChangedGateCommandIsNotRunUntilApproved() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        var changed = r.settings
        changed.gate = "touch '\(r.root)/pwned'"
        r.lane.readiness = .needsApproval(changed)
        try await r.finish("b1", in: b)
        try await r.passes(until: "it stops") { try r.stage(b) == "halted" }
        XCTAssertEqual(try r.line(b), "Landing stopped: the setup, the test command, the failure pattern or the branch that Landing updates changed and wait for your approval")
        XCTAssertFalse(r.lane.exists(r.root + "/pwned"))
        XCTAssertEqual(r.alerts.count, 1)
        r.lane.readiness = .ready(changed)
        try await landed(b, "b1.swift")
        XCTAssertTrue(r.lane.exists(r.root + "/pwned"))
    }

    func testTheLandingFolderGetsTheSetupAndAgainWhenItChanges() async throws {
        r.settings.setup = "echo $FLIGHT_DECK_LANE_INDEX >> '\(r.root)/setup'"
        r.lane.readiness = .ready(r.settings)
        let (_, b) = try await r.two(b: ["b1", "b2", "b3"])
        func setups() -> [Substring] { (r.read("setup", in: r.root) ?? "").split(separator: "\n") }
        try await r.finish("b1", in: b)
        try await landed(b, "b1.swift")
        XCTAssertEqual(setups(), ["99"])
        await r.pass()
        try await r.finish("b2", in: b)
        try await landed(b, "b2.swift")
        XCTAssertEqual(setups(), ["99"])
        r.settings.setup! += "; true"
        r.lane.readiness = .ready(r.settings)
        await r.pass()
        try await r.finish("b3", in: b)
        try await landed(b, "b3.swift")
        XCTAssertEqual(setups(), ["99", "99"])
    }

    func testTheSharedStackIsTakenAndGivenBack() async throws {
        r.settings.stackName = "web"
        r.lane.readiness = .ready(r.settings)
        let (a, b) = try await r.two()
        let agent = try XCTUnwrap(try r.lane.swarm(a).agents.first)
        r.locks.prepare(project: r.project)
        await r.locks.settle()
        let taken = await r.locks.handle(WireLockRequest(op: "add", paths: ["stack:web"]), caller: .session(agent.session))
        XCTAssertEqual(taken.status, "ok")
        try await r.finish("b1", in: b)
        try await r.passes(until: "it waits") { try r.line(b) == "Landing wave 1 · waiting for \(agent.agentName) to free the stack web" }
        XCTAssertEqual(r.ran, [])
        _ = await r.locks.handle(WireLockRequest(op: "release", paths: ["stack:web"]), caller: .session(agent.session))
        try r.gate("while [ ! -e '\(r.root)/go' ]; do sleep 0.05; done")
        try await r.passes(until: "the tests run") { r.ran.count == 1 }
        XCTAssertEqual(r.locks.held(project: r.project).map(\.holder), ["Flight Deck"])
        // Neither a long test nor an app that starts again loses it.
        for _ in 0..<4 { r.lane.rig.now += 3_601; await r.locks.sweep() }
        XCTAssertEqual(r.locks.held(project: r.project).map(\.holder), ["Flight Deck"])
        r.relaunch()
        await r.pass()
        XCTAssertEqual(r.locks.held(project: r.project).map(\.holder), ["Flight Deck"])
        try r.write("", to: "go", in: r.root)
        try await landed(b, "b1.swift")
        XCTAssertEqual(r.locks.held(project: r.project), [])
    }

    // MARK: Stopped, turned off, asked for

    func testTurnOffEndsALandingAndTurnOnBeginsAnother() async throws {
        let (_, b) = try await r.two()
        try r.gate("while [ ! -e '\(r.root)/go' ]; do sleep 0.05; done")
        try await r.finish("b1", in: b)
        try await r.passes(until: "the tests run") { r.ran.count == 1 }
        r.isOn = false
        _ = await r.lane.service.turnOff(project: r.project)
        r.landing.turnedOff(r.project)
        try await r.passes(until: "the tests ended") { r.gates.unfinished(in: r.folder).isEmpty }
        XCTAssertNil(try r.view(b))
        XCTAssertEqual(r.locks.holds(project: r.project), [])
        XCTAssertNil(r.read("b1.swift"))
        r.isOn = true
        r.lane.open("a1"); r.lane.open("b2")
        r.lane.service.flightControlTurnedOn(project: r.project)
        try r.write("", to: "go", in: r.root)
        try await landed(b, "b1.swift")
    }

    func testALaneStoppedByHandLandsWhenThePersonAsks() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        try await r.lane.commit("more", in: try r.lane.swarm(b).checkout)
        r.lane.service.stop(swarm: try r.lane.swarm(b).id)
        r.lane.graph.beads["b1"]?.status = "open"
        await r.pass()
        let early = await r.request(Op.retry, b)
        XCTAssertEqual(early.text, LandingText.openTasks)
        r.lane.close("b1")
        for _ in 0..<2 { await r.pass() }
        try assertWaits(b, "Landing waits for you: its agents were stopped. Retry lands what they finished")
        let status = await r.request(Op.status)
        XCTAssertEqual(status.landings.map(\.landing?.needsYou), [true])
        let reply = await r.request(Op.retry, b)
        XCTAssertEqual(reply.status, "ok", reply.text ?? "")
        try await r.passes(until: "it lands") { r.read("more.swift") != nil }
    }

    private func assertWaits(_ intake: ReleasedIntakeRef, _ line: String, row: UInt = #line) throws {
        let view = try XCTUnwrap(try r.view(intake), line: row)
        XCTAssertEqual(view.line, line, line: row)
        XCTAssertTrue(view.needsYou, line: row)
    }

    /// Everything is closed and nothing can land: the card reads Landing, so it has to say why.
    func testFinishedWorkAlwaysSaysWhyItDoesNotLand() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        let swarm = try r.lane.swarm(b).id
        r.lane.service.pause(swarm: swarm)
        try await r.finish("b1", in: b)
        for _ in 0..<2 { await r.pass() }
        try assertWaits(b, "Landing waits until you resume this intake")
        XCTAssertEqual(r.ran, [])

        r.lane.readiness = .invalid("lanes.json is not valid")
        r.lane.service.resume(swarm: swarm)
        for _ in 0..<2 { await r.pass() }
        try assertWaits(b, "Landing stopped: the settings for separate branches cannot be used: lanes.json is not valid")

        r.lane.readiness = .notSetUp
        _ = await r.request(Op.retry, b)
        for _ in 0..<2 { await r.pass() }
        try assertWaits(b, "Landing stopped: the project's settings for separate branches are gone, or have no test command: restore the settings file in the project's .flightdeck folder, or set the project up again in Settings")

        var settings = r.settings
        settings.main = "trunk"
        r.lane.readiness = .ready(settings)
        for _ in 0..<2 { await r.pass() }
        try assertWaits(b, "Landing stopped: there is no branch trunk, which the project's settings name as main")

        r.lane.readiness = .ready(r.settings)
        _ = await r.request(Op.retry, b)
        try await landed(b, "b1.swift")
    }

    /// What is committed on another branch is not on ours, and would never land.
    func testAFolderOnAnotherBranchStopsTheLanding() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        let swarm = try r.lane.swarm(b)
        try await r.lane.git("checkout", "-q", "-b", "aside", in: swarm.checkout)
        try await r.finish("b1", in: b)
        try await r.passes(until: "it says so") { try r.view(b)?.needsYou == true }
        let line = try XCTUnwrap(try r.line(b))
        XCTAssertTrue(line.contains("aside"), line)
        XCTAssertEqual(r.ran, [])
        try await r.lane.git("branch", "-f", swarm.laneRef!.branch, "aside", in: r.project)
        try await r.lane.git("checkout", "-q", swarm.laneRef!.branch, in: swarm.checkout)
        if try r.lane.swarm(b).state == .paused { r.lane.service.resume(swarm: swarm.id) } else { _ = await r.request(Op.retry, b) }
        try await landed(b, "b1.swift")
    }

    /// The swarm paused itself, here over a file that nobody committed.
    func testAPauseOfItsOwnIsTheReason() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        let checkout = try r.lane.swarm(b).checkout, swarm = try r.lane.swarm(b).id
        r.lane.service.pause(swarm: swarm)
        try await r.finish("b1", in: b)
        r.lane.service.controller(id: swarm)?.pause(because: "Its worktree has changes nobody committed: x.swift")
        XCTAssertEqual(try r.lane.swarm(b).checkout, checkout)
        await r.pass()
        try assertWaits(b, "Landing waits for you: Its worktree has changes nobody committed: x.swift")
    }

    func testAStopDuringALandingStopsItQuietly() async throws {
        let (_, b) = try await r.two()
        try r.gate("sleep 60")
        try await r.finish("b1", in: b)
        try await r.passes(until: "the tests run") { r.ran.count == 1 }
        r.lane.service.stop(swarm: try r.lane.swarm(b).id)
        await r.pass()
        XCTAssertEqual(try r.line(b), "Landing stopped: its agents were stopped")
        XCTAssertEqual(r.alerts.count, 0)
        try await r.passes(until: "the tests ended") { r.gates.unfinished(in: r.folder).isEmpty }
        XCTAssertNil(r.read("b1.swift"))
    }

    func testRetryMindsItsScopeAndAnswersWhatItWaitsFor() async throws {
        let (a, b) = try await r.two()
        r.mayManage = false
        let refused = await r.request(Op.retry, b, as: .session(UUID()))
        XCTAssertEqual(refused.status, "refused")
        r.mayManage = true
        let nothing = await r.request(Op.retry, b)
        XCTAssertEqual(nothing.text, LandingText.allOnMain)
        let main = await r.request(Op.retry, a)
        XCTAssertEqual(main.status, "none")
        let status = await r.request(Op.status)
        XCTAssertEqual(status.landings.map(\.landing?.line), [LandingText.working])
    }

    func testTheLogIsTheEndOfTheLastTest() async throws {
        let (_, b) = try await r.two()
        let before = await r.request(Op.log, b)
        XCTAssertEqual(before.text, LandingText.noLog)
        try r.gate("i=0; while [ $i -lt 60 ]; do i=$((i+1)); echo line $i; done")
        try await r.finish("b1", in: b)
        try await landed(b, "b1.swift")
        let reply = await r.request(Op.log, b)
        XCTAssertEqual(reply.text?.split(separator: "\n").count, 40)
        XCTAssertTrue(reply.text?.hasSuffix("line 60") == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: reply.landings.first?.log ?? ""))
    }

    // MARK: No lane

    func testAProjectWithNoLaneCostsNothing() async throws {
        _ = r.lane.release(["a1"], title: "Search")
        await r.lane.pass()
        await r.settle()
        r.lane.runner.forget()
        let files = try FileManager.default.subpathsOfDirectory(atPath: r.stateRoot.path).sorted()
        for _ in 0..<5 { r.lane.rig.now += 21; await r.landing.pass(); await r.landing.settle() }
        XCTAssertEqual(r.lane.runner.calls, [])
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: r.stateRoot.path).sorted(), files)
        XCTAssertFalse(r.lane.exists(r.project + ".fc"))
        XCTAssertEqual(r.lane.settingsAsked, 0)
        let status = await r.request(Op.status)
        XCTAssertEqual(status.status, "none")
    }
}
