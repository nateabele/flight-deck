import FleetKit
import IntakeKit
import XCTest
@testable import FlightDeck

/// What the first review found: half a landing in main, a folder that two use at once, a wave that is noted
/// without its work, results of another command, and waits that say the wrong thing or nothing.
@MainActor
final class LandingSafetyTests: XCTestCase {
    private typealias Op = WireLandingRequest.Op
    private var r: LandingServiceRig!

    override func setUp() async throws {
        r = try LandingServiceRig()
        try await r.start()
    }
    override func tearDown() async throws { await r.remove() }

    private let lines = (1...30).map { "line \($0)" }.joined(separator: "\n") + "\n"
    private func lane(_ intake: ReleasedIntakeRef) throws -> String { try r.lane.swarm(intake).checkout }
    private func said(_ intake: ReleasedIntakeRef) -> String { ((try? r.line(intake)) ?? nil) ?? "nothing" }
    private var go: String { "while [ ! -e '\(r.root)/go' ]; do sleep 0.05; done\n" }
    private func letGo() throws { try r.write("", to: "go", in: r.root) }
    private func isOnMain(_ commit: String) async -> Bool {
        (try? await r.lane.git("merge-base", "--is-ancestor", commit, "main", in: r.project)) != nil
    }

    // MARK: Half a landing in main (A1)

    func testHalfALandingInMainIsNobodysToCommit() async throws {
        let (a, b) = try await r.two()
        let stuck = r.project + "/first.swift"
        try r.write("from the branch", to: "first.swift", in: try lane(b))
        XCTAssertEqual(chflags(stuck, UInt32(UF_IMMUTABLE)), 0)
        defer { chflags(stuck, 0) }
        try await r.finish("b1", in: b)
        try await r.passes(until: "it stops") { try r.stage(b) == "halted" }
        XCTAssertEqual(chflags(stuck, 0), 0)
        XCTAssertEqual(r.read("b1.swift"), "b1", "precondition: git left a copy")

        func assertHeld(_ what: String, isEdited: Bool = false, row: UInt = #line) async throws {
            let view = try XCTUnwrap(try r.view(b), what, line: row)
            XCTAssertTrue(view.needsYou, what, line: row)
            XCTAssertTrue(view.line.contains("git stopped halfway") && view.line.contains("b1.swift"), "\(what): \(view.line)", line: row)
            // A copy may go to the Trash. What somebody wrote there since may not.
            XCTAssertEqual(view.line.contains("Trash"), !isEdited, "\(what): \(view.line)", line: row)
            XCTAssertEqual(view.line.contains("Look at b1.swift first"), isEdited, "\(what): \(view.line)", line: row)
            XCTAssertNil(view.line.range(of: "commit", options: .caseInsensitive), "\(what): \(view.line)", line: row)
            XCTAssertEqual(r.messages.count, 0, what, line: row)
            let merges = try await r.merges()
            XCTAssertEqual(merges, 0, what, line: row)
        }
        let retry = await r.request(Op.retry, b)
        XCTAssertEqual(retry.status, "refused")
        for _ in 0..<3 { await r.pass() }
        try await assertHeld("a Retry")
        // An agent of main takes the file for its own.
        _ = try await r.edit("b1.swift", by: a)
        await r.pass(after: 301); await r.pass()
        try await assertHeld("an agent that has the file open", isEdited: true)
        // The next wave.
        await r.pass()
        try await r.finish("b2", in: b)
        for _ in 0..<3 { await r.pass() }
        try await assertHeld("the next wave", isEdited: true)
        r.relaunch()
        for _ in 0..<2 { await r.pass() }
        try await assertHeld("a restart", isEdited: true)
        XCTAssertEqual(r.read("b1.swift"), "edited by an agent", "nobody's file is touched")
        XCTAssertEqual(r.alerts.filter { $0.title == "A landing stopped" }.count, 1)

        try FileManager.default.removeItem(atPath: r.project + "/b1.swift")
        // The agent's lock on the clean file ends by itself.
        for _ in 0..<3 { r.lane.rig.now += 121; await r.locks.sweep() }
        try await r.landed(b, "b2.swift")
        XCTAssertEqual(r.read("b1.swift"), "b1")
    }

    /// The app was quit, or the Mac lost power, while git wrote main's files. Nothing but the book says whose they are.
    func testAQuitInTheMiddleOfTheUpdateIsNoticed() async throws {
        let b = try await waiting()
        let (key, saved) = try XCTUnwrap(LandingStore(root: r.stateRoot).load().first)
        var book = saved
        book.moving = .init(files: ["b1.swift"], branch: try r.lane.swarm(b).laneRef!.branch, merge: try XCTUnwrap(book.runs.first?.merge))
        LandingStore(root: r.stateRoot).save(book, project: key)
        try r.write("b1", to: "b1.swift")
        r.relaunch()
        for _ in 0..<2 { await r.pass() }
        XCTAssertTrue(said(b).contains("git stopped halfway") && said(b).contains("Trash"), said(b))
        // Neither main's nor the branch's: somebody's, and only they know whether to keep it.
        var theirs = saved
        theirs.moving = book.moving
        LandingStore(root: r.stateRoot).save(theirs, project: key)
        try r.write("mine", to: "b1.swift")
        r.relaunch()
        for _ in 0..<2 { await r.pass() }
        XCTAssertTrue(said(b).contains("Look at b1.swift first") && !said(b).contains("Trash"), said(b))
        try clear()
        try await r.landed(b, "b1.swift")
        XCTAssertNil(LandingStore(root: r.stateRoot).load().values.first?.moving)
    }

    // MARK: The landing folder (A2)

    /// Main and the branch both changed first.swift, and another branch waits behind it.
    private func conflictAndAnother() async throws -> (b: ReleasedIntakeRef, c: ReleasedIntakeRef) {
        let (_, b) = try await r.two(b: ["b1"])
        let c = r.lane.release(["c1"], title: "Export")
        r.waves[c.id] = [1: ["c1"]]
        await r.pass(); await r.pass()
        try await r.commitOnMain("first.swift", "main's")
        try await r.finish("b1", in: b, file: "first", text: "the branch's")
        try await r.passes(until: "the question") { !r.integrator.asked.isEmpty }
        return (b, c)
    }

    func testNothingUsesTheFolderWhileTheIntegratorWorksThere() async throws {
        let (b, c) = try await conflictAndAnother()
        r.integrator.working = "Integrator"
        try await r.finish("c1", in: c)
        r.lane.service.stop(swarm: try r.lane.swarm(b).id)
        for _ in 0..<4 { await r.pass() }
        XCTAssertEqual(r.ran, [])
        XCTAssertEqual(try r.stage(c), "merging")
        XCTAssertEqual(try r.line(c), "Landing wave 1 · waiting until the tab Integrator stops working in the landing folder")
        let alerts = r.alerts.count
        await r.pass(after: 601); await r.pass()
        XCTAssertEqual(r.alerts.count, alerts + 1, "\(r.alerts)")
        XCTAssertEqual(r.alerts.last?.body.contains("Integrator"), true)
        XCTAssertEqual(try r.view(c)?.needsYou, true)
        r.integrator.working = nil
        try await r.landed(c, "c1.swift")
        XCTAssertEqual(r.alerts.count, alerts + 1)
    }

    private func editing(_ rest: String = "") throws { try r.gate("echo edited > first.swift\n" + rest) }
    /// The n-th run waits for the file go<n>.
    private var turn: String { "n=$(wc -l < '\(r.root)/ran' | tr -d ' '); while [ ! -e '\(r.root)/go'$n ]; do sleep 0.05; done\n" }
    private func letGo(_ n: Int) throws { try r.write("", to: "go\(n)", in: r.root) }

    /// A lock file or a snapshot that the tests write themselves says nothing against them.
    func testASuiteThatRewritesATrackedFileLands() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        try editing()
        try await r.finish("b1", in: b)
        try await r.landed(b, "b1.swift")
        XCTAssertEqual(r.ran.count, 1)
        XCTAssertEqual(r.read("first.swift"), "first")
    }

    /// The same, but somebody else was there.
    func testChangedFilesDoNotCountWhenTheIntegratorWasAtWork() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        try editing(turn)
        try await r.finish("b1", in: b)
        try await r.passes(until: "the tests run") { r.ran.count == 1 }
        r.integrator.working = "Integrator 2"
        await r.pass()
        r.integrator.working = nil
        try letGo(1)
        try await r.passes(until: "they run again") { r.ran.count == 2 }
        XCTAssertEqual(try r.line(b), "Landing wave 1 · running tests. The tests run again: Integrator 2 was at work in the landing folder meanwhile")
        // A turn that began and ended between two passes.
        r.integrator.turned = ("Integrator 2", Date())
        try letGo(2)
        try await r.passes(until: "it stops") { try r.stage(b) == "halted" }
        XCTAssertEqual(try r.line(b), "Landing stopped: Integrator 2 was at work in the landing folder during both runs of the tests, and first.swift changed there. Nobody knows what they ran on")
        XCTAssertNil(r.read("b1.swift"))
    }

    /// An unchanged folder needs no question about tabs.
    func testAGreenTestCountsWithTheIntegratorAtWorkWhenNothingChanged() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        try r.gate(turn)
        try await r.finish("b1", in: b)
        try await r.passes(until: "the tests run") { r.ran.count == 1 }
        r.integrator.working = "Integrator"
        await r.pass()
        try letGo(1)
        try await r.passes(until: "it is over") { r.read("b1.swift") != nil }
        XCTAssertEqual(r.ran.count, 1)
    }

    /// Nobody saw who was there while the app was closed. A person who swaps the app often must still get it landed.
    func testASwapDuringTheRunTestsAgainAndNeverStopsIt() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        try editing(turn)
        try await r.finish("b1", in: b)
        for n in 1...3 {
            try await r.passes(until: "run \(n)") { r.ran.count == n }
            r.relaunch()
            await r.pass()
            try letGo(n)
        }
        try await r.passes(until: "run 4") { r.ran.count == 4 }
        XCTAssertEqual(try r.line(b), "Landing wave 1 · running tests. The tests run again: Flight Deck was closed for a part of them, and first.swift changed")
        try letGo(4)
        try await r.landed(b, "b1.swift")
    }

    /// An Integrator tab from an earlier conflict, as the real agent keeps it, in a tab that the app restored: idle,
    /// and stamped with the time of the start, as the store stamps every first status.
    /// The service holds its helper weakly.
    private var agents: [LandingAgent] = []
    private func restoredIntegrator(_ tab: UUID, stamp: @escaping () -> Date?) throws -> LandingAgent {
        let folder = r.stateRoot.appendingPathComponent("landings")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{\"v\":1,\"projects\":{\"\(r.integrator.project)\":{\"session\":\"\(tab.uuidString)\"}}}".utf8).write(to: folder.appendingPathComponent("agents.json"))
        let agent = LandingAgent(root: r.stateRoot, inputs: .init(
            open: { _, _, _ in nil }, deliver: { _, _ in false }, exists: { _ in true }, ended: { _ in false },
            status: { _ in SessionStatus(activity: .idle) }, lastActive: { _ in stamp() }, close: { _ in },
            route: { _ in nil }, codexHasFullAccess: { _ in false }, readable: { _ in [] }, run: { _ in nil },
            sides: { _, _ in (.init(), .init()) }, tasks: { _ in [] }))
        agent.load()
        agents.append(agent)
        return agent
    }

    /// The store stamps every restored tab at the start. That is no turn, and two swaps must not stop the landing.
    func testAnIdleIntegratorTabIsNoTurnAfterASwap() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        try editing(turn)
        try await r.finish("b1", in: b)
        let tab = UUID()
        for n in 1...3 {
            try await r.passes(until: "run \(n)") { r.ran.count == n }
            r.relaunch()
            let startedAt = Date()
            r.landing.helper = try restoredIntegrator(tab, stamp: { startedAt })
            await r.pass()
            try letGo(n)
        }
        try await r.passes(until: "run 4") { r.ran.count == 4 }
        XCTAssertEqual(try r.line(b), "Landing wave 1 · running tests. The tests run again: Flight Deck was closed for a part of them, and first.swift changed")
        try letGo(4)
        try await r.landed(b, "b1.swift")
    }

    /// A real turn of that tab in a run that this app watched from its start still counts.
    func testARealTurnInAWatchedRunStillCounts() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        try editing(turn)
        try await r.finish("b1", in: b)
        let tab = UUID()
        var stamp = Date(timeIntervalSince1970: 1)
        try await r.passes(until: "run 1") { r.ran.count == 1 }
        r.relaunch()
        r.landing.helper = try restoredIntegrator(tab, stamp: { stamp })
        await r.pass()
        try letGo(1)
        try await r.passes(until: "run 2") { r.ran.count == 2 }
        stamp = Date()
        try letGo(2)
        try await r.passes(until: "run 3") { r.ran.count == 3 }
        XCTAssertEqual(try r.line(b), "Landing wave 1 · running tests. The tests run again: Integrator was at work in the landing folder meanwhile")
    }

    /// Git cannot read a folder that somebody removed during the tests. The wait ends with a reason, and Retry goes on.
    func testALandingFolderRemovedDuringTheTestsEndsTheRunWithAReason() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        try r.gate(turn)
        try await r.finish("b1", in: b)
        try await r.passes(until: "the tests run") { r.ran.count == 1 }
        try FileManager.default.removeItem(atPath: r.folder)
        try letGo(1)
        try await r.passes(until: "it stops") { try r.stage(b) == "halted" }
        XCTAssertEqual(try r.line(b), "Landing stopped: the landing folder was removed while the tests ran, so they say nothing about this branch. Retry makes it again")
        try r.gate("true")
        let retry = await r.request(Op.retry, b)
        XCTAssertEqual(retry.status, "ok", retry.text ?? "")
        try await r.landed(b, "b1.swift")
    }

    /// What ran is not the merge then, whoever made that commit.
    func testAnotherCommitInTheFolderNeverCounts() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        try r.gate("git commit -q --allow-empty -m x")
        try await r.finish("b1", in: b)
        try await r.passes(until: "it stops") { try r.stage(b) == "halted" }
        XCTAssertEqual(r.ran.count, 2)
        XCTAssertTrue(said(b).contains("another commit was checked out in the landing folder"), said(b))
        XCTAssertNil(r.read("b1.swift"))
    }

    /// Red on the branch's files, in the run that should say what main does alone.
    func testMainsRunIsLookedAtWhateverItsResult() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        try r.gate("[ -e b1.swift ] || git checkout -q -f --detach $(head -1 '\(r.root)/ran')\necho 'failed: t'; exit 1")
        try await r.finish("b1", in: b)
        try await r.passes(until: "it stops") { try r.stage(b) == "halted" || r.read("b1.swift") != nil }
        XCTAssertNil(r.read("b1.swift"), "main is not red")
        XCTAssertEqual(r.lane.rig.backend.createdTasks.count, 0)
    }

    // MARK: Waves (A3)

    func testAWaveOnAnotherBranchIsNotNotedAsLanded() async throws {
        let (_, b) = try await r.two()
        let swarm = try r.lane.swarm(b), branch = swarm.laneRef!.branch
        try await r.lane.git("checkout", "-q", "-b", "aside", in: swarm.checkout)
        try await r.finish("b1", in: b)
        for _ in 0..<4 { await r.pass() }
        XCTAssertEqual(try r.lane.swarm(b).state, .paused)
        // The person puts it right, and the lane can go on with wave 2.
        try await r.lane.git("branch", "-f", branch, "aside", in: r.project)
        try await r.lane.git("checkout", "-q", branch, in: swarm.checkout)
        r.lane.service.resume(swarm: swarm.id)
        try await r.landed(b, "b1.swift")
        XCTAssertNotEqual(r.lane.graph.beads["b2"]?.status, "closed")
    }

    func testAClosedTaskWhoseWorkIsNotOnTheBranchIsTold() async throws {
        let (_, b) = try await r.two(b: ["b1", "b2", "b3"], waves: [1: ["b1", "b2"], 2: ["b3"]])
        let checkout = try lane(b)
        try await r.finish("b1", in: b)
        await r.pass()
        // An agent takes the closed task's commit off the branch again.
        try await r.lane.git("branch", "aside", in: checkout)
        try await r.lane.git("reset", "-q", "--hard", "HEAD~1", in: checkout)
        try await r.finish("b2", in: b)
        for _ in 0..<3 { await r.pass() }
        XCTAssertEqual(r.ran, [], "the wave is not whole")
        let view = try XCTUnwrap(try r.view(b))
        XCTAssertTrue(view.needsYou)
        XCTAssertTrue(view.line.contains("b1 was closed with work that is not on"), view.line)
        XCTAssertEqual(r.alerts.map(\.title), ["A landing waits for you"])
        // Its work arrives, and the wave lands with the next.
        try await r.lane.git("merge", "-q", "aside", in: checkout)
        try await r.finish("b3", in: b)
        try await r.passes(until: "it lands") { ["b1", "b2", "b3"].allSatisfy { r.read($0 + ".swift") != nil } }
    }

    /// Closed on another branch, and then only the folder came back.
    func testAFolderThatComesBackWithoutTheWorkIsTold() async throws {
        let (_, b) = try await r.two()
        let swarm = try r.lane.swarm(b)
        try await r.lane.git("checkout", "-q", "-b", "aside", in: swarm.checkout)
        try await r.finish("b1", in: b)
        for _ in 0..<3 { await r.pass() }
        try await r.lane.git("checkout", "-q", swarm.laneRef!.branch, in: swarm.checkout)
        r.lane.service.resume(swarm: swarm.id)
        for _ in 0..<3 { await r.pass() }
        XCTAssertTrue(said(b).contains("b1 was closed with work that is not on"), said(b))
        XCTAssertEqual(try r.view(b)?.needsYou, true)
        // The person says that nothing is missing.
        let retry = await r.request(Op.retry, b)
        XCTAssertEqual(retry.text, LandingText.allOnMain)
        for _ in 0..<2 { await r.pass() }
        XCTAssertNil(try r.view(b))
    }

    /// On no branch, nobody can say yet where the work is.
    func testACloseWithNoCommitYetIsNamedAndNotNoted() async throws {
        let (_, b) = try await r.two(b: ["b1", "b2", "b3"], waves: [1: ["b1", "b2"], 2: ["b3"]])
        r.unread = ["b1"]
        try await r.finish("b1", in: b)
        await r.pass()
        try await r.finish("b2", in: b)
        for _ in 0..<3 { await r.pass() }
        XCTAssertEqual(r.ran, [])
        XCTAssertTrue(said(b).contains("it is not known yet where the work of b1 is"), said(b))
        r.unread = []
        try await r.finish("b3", in: b)
        try await r.landed(b, "b3.swift")
    }

    /// An agent may tidy its commit after it closed the task. The old one is on no branch any more.
    func testAnAmendedCommitIsNothingToWaitFor() async throws {
        let (_, b) = try await r.two(b: ["b1", "b2", "b3"], waves: [1: ["b1", "b2"], 2: ["b3"]])
        try await r.finish("b1", in: b)
        await r.pass()
        try await r.lane.git("commit", "-q", "--amend", "-m", "b1, better", in: try lane(b))
        try await r.finish("b2", in: b)
        try await r.landed(b, "b2.swift")
        XCTAssertEqual(r.alerts.count, 0)
    }

    /// The work was closed on another branch and then cherry-picked, and that branch was kept.
    func testTheSameChangesUnderAnotherIdAreThere() async throws {
        let (_, b) = try await r.two(b: ["b1", "b2", "b3"], waves: [1: ["b1", "b2"], 2: ["b3"]])
        let checkout = try lane(b), branch = try XCTUnwrap(try r.lane.swarm(b).laneRef).branch
        try await r.lane.git("checkout", "-q", "-b", "aside", in: checkout)
        try await r.finish("b1", in: b)
        await r.pass()
        try await r.lane.git("checkout", "-q", branch, in: checkout)
        try await r.lane.git("commit", "-q", "--allow-empty", "-m", "before", in: checkout)
        try await r.lane.git("cherry-pick", "aside", in: checkout)
        r.lane.service.resume(swarm: try r.lane.swarm(b).id)
        try await r.finish("b2", in: b)
        try await r.landed(b, "b1.swift")
        XCTAssertFalse(r.alerts.contains { $0.body.contains("b1 was closed") }, "\(r.alerts)")
    }

    /// Git does not say whether the changes are there. That is not "they are not".
    func testNoAnswerAboutTheSameChangesIsNotSaidToBeMissing() async throws {
        let (_, b) = try await r.two(b: ["b1", "b2", "b3"], waves: [1: ["b1", "b2"], 2: ["b3"]])
        let checkout = try lane(b), branch = try XCTUnwrap(try r.lane.swarm(b).laneRef).branch
        try await r.lane.git("checkout", "-q", "-b", "aside", in: checkout)
        try await r.finish("b1", in: b)
        await r.pass()
        try await r.lane.git("checkout", "-q", branch, in: checkout)
        try await r.lane.git("commit", "-q", "--allow-empty", "-m", "before", in: checkout)
        try await r.lane.git("cherry-pick", "aside", in: checkout)
        r.lane.service.resume(swarm: try r.lane.swarm(b).id)
        r.lane.runner.fail { $0.first == "cherry" }
        try await r.finish("b2", in: b)
        for _ in 0..<4 { await r.pass() }
        XCTAssertFalse(said(b).contains("is not on"), said(b))
        XCTAssertFalse(r.alerts.contains { $0.body.contains("b1 was closed") }, "\(r.alerts)")
        XCTAssertNil(r.read("b1.swift"), "nothing landed on a guess")
    }

    /// One press says that nothing is missing, and lands the rest.
    func testOneRetryLandsWhatIsThere() async throws {
        let (_, b) = try await r.two(b: ["b1", "b2", "b3", "b4"], waves: [1: ["b1", "b2"], 2: ["b3"], 3: ["b4"]])
        let checkout = try lane(b), branch = try XCTUnwrap(try r.lane.swarm(b).laneRef).branch
        try await r.lane.git("checkout", "-q", "-b", "aside", in: checkout)
        try await r.finish("b1", in: b)
        await r.pass()
        try await r.lane.git("checkout", "-q", branch, in: checkout)
        r.lane.service.resume(swarm: try r.lane.swarm(b).id)
        await r.pass()
        try await r.finish("b2", in: b)
        for _ in 0..<3 { await r.pass() }
        XCTAssertTrue(said(b).contains("b1 was closed"), said(b))
        let retry = await r.request(Op.retry, b)
        XCTAssertEqual(retry.status, "ok", retry.text ?? "")
        // The next wave began while this one waited for the person.
        try await r.finish("b3", in: b)
        try await r.landed(b, "b2.swift")
        for _ in 0..<3 { await r.pass() }
        XCTAssertEqual(try r.lane.swarm(b).state, .running, "precondition: b4 is open")
        XCTAssertNil(try r.view(b), "one press was enough")
        XCTAssertNil(r.read("b1.swift"))
    }

    /// The task is closed and the branch has nothing of it: its files lie in the folder.
    func testUncommittedWorkOfAWaveWithNothingToLandIsTold() async throws {
        let (_, b) = try await r.two()
        try r.write("b1", to: "b1.swift", in: try lane(b))
        await r.close("b1")
        for _ in 0..<3 { await r.pass() }
        XCTAssertEqual(r.alerts.count, 1, "\(r.alerts)")
        XCTAssertEqual(r.alerts.first?.body.contains("b1.swift"), true, "\(r.alerts)")
    }

    func testALandingGoesOnWhenItsBranchIsBack() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        let swarm = try r.lane.swarm(b), ref = "refs/heads/" + swarm.laneRef!.branch, agent = try XCTUnwrap(swarm.agents.first).session
        r.lane.rig.host.busy = [agent]
        try await r.finish("b1", in: b)
        for _ in 0..<2 { await r.pass() }
        XCTAssertEqual(try r.stage(b), "draining", "precondition")
        let tip = try await r.tip(ref)
        try await r.lane.git("update-ref", "-d", ref, in: r.project)
        r.lane.rig.host.busy = []
        for _ in 0..<2 { await r.pass() }
        XCTAssertTrue(said(b).hasPrefix("Landing stopped: the branch") && said(b).hasSuffix("is gone"), said(b))
        try await r.lane.git("update-ref", ref, tip, in: r.project)
        try await r.passes(until: "it lands") { r.read("b1.swift") != nil }
        // With no branch every file of the folder looked new, and the swarm paused itself over that.
        r.lane.service.resume(swarm: swarm.id)
        try await r.landed(b, "b1.swift")
    }

    func testABranchThatIsGoneLandsNothing() async throws {
        let (_, b) = try await r.two()
        let swarm = try r.lane.swarm(b), ref = "refs/heads/" + swarm.laneRef!.branch
        r.lane.service.pause(swarm: swarm.id)
        try await r.finish("b1", in: b)
        let tip = try await r.tip(ref)
        try await r.lane.git("update-ref", "-d", ref, in: r.project)
        r.lane.service.resume(swarm: swarm.id)
        for _ in 0..<3 { await r.pass() }
        let view = try XCTUnwrap(try r.view(b))
        XCTAssertTrue(view.needsYou)
        XCTAssertTrue(view.line.contains("is gone"), view.line)
        XCTAssertEqual(r.alerts.count, 1)
        try await r.lane.git("update-ref", ref, tip, in: r.project)
        try await r.finish("b2", in: b)
        try await r.passes(until: "it lands") { r.read("b1.swift") != nil && r.read("b2.swift") != nil }
    }

    // MARK: The command and the settings (A4)

    /// Passed, and waits for the person over b1.swift.
    private func waiting(_ tasks: [String] = ["b1"]) async throws -> ReleasedIntakeRef {
        let (_, b) = try await r.two(b: tasks)
        try r.write("mine", to: "b1.swift")
        try await r.finish("b1", in: b)
        try await r.passes(until: "it waits") { try r.view(b)?.needsYou == true }
        return b
    }
    private func clear() throws { try FileManager.default.removeItem(atPath: r.project + "/b1.swift") }
    private func second() -> LaneSettings {
        var changed = r.settings
        changed.gate = "git rev-parse HEAD >> '\(r.root)/second'"
        return changed
    }

    func testACommandApprovedWhileItWaitsRunsBeforeItLands() async throws {
        let b = try await waiting()
        r.lane.readiness = .ready(second())
        try clear()
        try await r.landed(b, "b1.swift")
        let tip = try await r.tip()
        XCTAssertEqual(r.read("second", in: r.root), tip + "\n")
    }

    func testACommandApprovedWhileTheOldOneRunsIsTheOneThatCounts() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        try r.gate(go)
        try await r.finish("b1", in: b)
        try await r.passes(until: "the tests run") { r.ran.count == 1 }
        r.lane.readiness = .ready(second())
        try letGo()
        try await r.landed(b, "b1.swift")
        XCTAssertNotNil(r.read("second", in: r.root))
    }

    func testALandingThatWaitsStopsWithItsSettings() async throws {
        let b = try await waiting()
        for (readiness, why) in [(LaneReadiness.notSetUp, LandingText.notSetUp), (.needsApproval(r.settings), LandingText.needsApproval)] {
            r.lane.readiness = readiness
            if r.read("b1.swift") != nil { try clear() }
            for _ in 0..<2 { await r.pass() }
            XCTAssertNil(r.read("b1.swift"))
            XCTAssertEqual(try r.line(b), "Landing stopped: " + why)
        }
        r.lane.readiness = .ready(r.settings)
        try await r.landed(b, "b1.swift")
    }

    // MARK: Main into the branches (A5)

    /// The lane went on while its landing waited for the person.
    func testMainIsNotBroughtInUnderAgentsAtWork() async throws {
        let b = try await waiting(["b1", "b2"])
        for _ in 0..<2 { await r.pass() }
        XCTAssertEqual(try r.lane.swarm(b).agents.contains { $0.task == "b2" }, true, "precondition")
        let before = try await r.lane.git("rev-parse", "HEAD", in: try lane(b))
        try clear()
        try await r.landed(b, "b1.swift")
        for _ in 0..<2 { await r.pass() }
        let after = try await r.lane.git("rev-parse", "HEAD", in: try lane(b))
        XCTAssertEqual(after, before)
        try await r.finish("b2", in: b)
        try await r.landed(b, "b2.swift")
    }

    // MARK: What a task is told (A6, B4)

    private let token = "ghp_" + String(repeating: "a1", count: 20)

    func testNoPlaceOfThisMacAndNoSecretGoesIntoATask() async throws {
        let (_, b) = try await r.two()
        try r.gate("""
            echo 'cache in /private/var/folders/zz/cache.db with \(token)'
            echo 'failed: /Users/someone/work/Deep/X.swift:12 token=\(token)'
            exit 1
            """)
        try await r.finish("b1", in: b)
        try await r.landed(b, "b1.swift")
        await r.pass()
        let task = try XCTUnwrap(r.lane.rig.backend.createdTasks.first)
        for text in [task.title, task.description] {
            for hidden in ["/Users/", "/private/", "someone", token, r.root] { XCTAssertFalse(text.contains(hidden), "\(hidden) in \(text)") }
        }
        XCTAssertTrue(task.description.contains("- X.swift:12"), task.description)
        XCTAssertTrue(task.description.contains("cache.db"), task.description)
    }

    /// A color's code ends in a letter, right before what must not get through, or stands in the middle of it.
    func testColorsHideNeitherAPlaceNorASecret() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        let middle = token.index(token.startIndex, offsetBy: 9)
        try r.gate("""
            printf '\\033[32m\(token)\\033[0m in \\033[1;31m/private/var/folders/zz/cache.db\\033[0m\\n'
            printf '\(token[..<middle])\\033[0m\(token[middle...])\\n'
            echo 'failed: t'; exit 1
            """)
        try await r.finish("b1", in: b)
        try await r.landed(b, "b1.swift")
        await r.pass()
        let text = try XCTUnwrap(r.lane.rig.backend.createdTasks.first).description
        for hidden in [token, String(token.suffix(20)), "/private/", "\u{1B}", "[32m"] { XCTAssertFalse(text.contains(hidden), "\(hidden) in \(text)") }
        XCTAssertTrue(text.contains("[redacted] in cache.db"), text)
    }

    func testABlamedTasksCommentHoldsNoneEither() async throws {
        let (_, b) = try await r.two()
        try r.gate("echo 'cache in /private/var/folders/zz/cache.db with \(token)'; [ ! -e b1.swift ] || { echo 'failed: t'; exit 1; }")
        try await r.finish("b1", in: b)
        try await r.passes(until: "triage") { !r.integrator.asked.isEmpty }
        let reply = await r.request(Op.blame, tasks: ["b1"], text: "see /private/tmp/zz/log.txt and \(token)", about: r.integrator.asked[0].run.question,
                                    as: .session(r.integrator.tab))
        XCTAssertEqual(reply.status, "ok", reply.text ?? "")
        let comment = try XCTUnwrap(r.lane.rig.backend.reopened.first?.comment)
        for hidden in ["/private/", token] { XCTAssertFalse(comment.contains(hidden), comment) }
        XCTAssertTrue(comment.contains("see log.txt"), comment)
    }

    // MARK: The logs of other projects (AM2, B3)

    func testAnotherProjectsLogsAreKept() async throws {
        let other = UUID(), log = try r.gates.start("echo theirs", in: r.root, environment: ["PATH": "/usr/bin:/bin"])
        var book = LandingBook()
        book.logs = [other.uuidString: log]
        LandingStore(root: r.stateRoot).save(book, project: "/p/other")
        r.relaunch()
        let (_, b) = try await r.two(b: ["b1"])
        // Ten newer runs are kept in any case.
        for _ in 0..<11 { _ = try r.gates.start("true", in: r.root, environment: ["PATH": "/usr/bin:/bin"]) }
        try await r.finish("b1", in: b)
        try await r.landed(b, "b1.swift")
        XCTAssertTrue(FileManager.default.fileExists(atPath: r.gates.log(log).path))
    }

    // MARK: What the card says (B2, B6)

    /// The person did what the card asked while another landing has the turn.
    func testACommittedFileIsNoLongerAskedFor() async throws {
        try await r.commitOnMain("shared.swift", lines)
        let (_, b) = try await r.two(b: ["b1"])
        let c = r.lane.release(["c1"], title: "Export")
        r.waves[c.id] = [1: ["c1"]]
        await r.pass(); await r.pass()
        let mine = lines.replacingOccurrences(of: "line 30\n", with: "mine\n")
        try r.write(mine, to: "shared.swift")
        try await r.finish("b1", in: b, file: "shared", text: lines.replacingOccurrences(of: "line 1\n", with: "the branch's\n"))
        try await r.passes(until: "it asks") { try r.view(b)?.needsYou == true }
        let busy = await r.request(Op.retry, b)
        XCTAssertFalse(busy.text?.contains("under way") == true, busy.text ?? "")
        try r.gate(go)
        try await r.finish("c1", in: c)
        try await r.passes(until: "c is tested") { r.ran.count == 2 }
        try await r.lane.git("commit", "-q", "-am", "mine", in: r.project)
        for _ in 0..<2 { await r.pass() }
        let view = try XCTUnwrap(try r.view(b))
        XCTAssertEqual(view.line, "Landing wave 1 · after Export")
        XCTAssertFalse(view.needsYou)
        XCTAssertEqual(r.locks.holds(project: r.project), [], "nobody is kept from the files meanwhile")
        try letGo()
        try await r.landed(c, "c1.swift")
        try await r.passes(until: "b lands") { r.read("shared.swift") == mine.replacingOccurrences(of: "line 1\n", with: "the branch's\n") }
    }

    func testAnotherReasonIsToldToo() async throws {
        let b = try await waiting()
        XCTAssertEqual(r.alerts.count, 1)
        try await r.lane.git("checkout", "-q", "-b", "feature", in: r.project)
        try clear()
        for _ in 0..<3 { await r.pass() }
        XCTAssertEqual(try r.line(b), "Landing waits for you: the main checkout is on feature, not on main")
        XCTAssertEqual(r.alerts.count, 2)
        XCTAssertEqual(r.alerts.last?.body.contains("feature"), true)
    }

    func testARedMainThatCannotBeFiledIsTold() async throws {
        let (_, b) = try await r.two()
        r.lane.rig.backend.createTaskFails = true
        try r.gate("echo 'failed: testMain'; exit 1")
        try await r.finish("b1", in: b)
        try await r.landed(b, "b1.swift")
        for _ in 0..<6 { await r.pass() }
        XCTAssertEqual(r.alerts.map(\.title), ["Main fails its own tests"])
        XCTAssertEqual(r.alerts.first?.body.contains("No intake works on main"), false, r.alerts.first?.body ?? "")
        XCTAssertLessThanOrEqual(r.lane.rig.backend.createTaskCalls, 3)
    }

    // MARK: The setup command (B5)

    func testTurnOffAndAStopEndTheSetupCommand() async throws {
        r.settings.setup = "echo x >> '\(r.root)/setup'; [ -e '\(r.root)/go' ] || sleep 60"
        r.lane.readiness = .ready(r.settings)
        let (_, b) = try await r.two(b: ["b1"])
        try await r.finish("b1", in: b)
        try await r.passes(until: "the setup runs") { r.read("setup", in: r.root) != nil }
        r.lane.service.stop(swarm: try r.lane.swarm(b).id)
        await r.pass()
        try await r.passes(until: "it ended") { r.gates.unfinished(in: r.folder).isEmpty }
        // Cut off by us, so it simply runs again.
        let retry = await r.request(Op.retry, b)
        XCTAssertEqual(retry.status, "ok", retry.text ?? "")
        try await r.passes(until: "it runs again") { r.read("setup", in: r.root) == "x\nx\n" }
        r.isOn = false
        _ = await r.lane.service.turnOff(project: r.project)
        r.landing.turnedOff(r.project)
        try await r.passes(until: "it ended") { r.gates.unfinished(in: r.folder).isEmpty }
        XCTAssertNil(r.read("b1.swift"))
    }

    // MARK: Nothing ran (C1)

    private func profile(_ text: String) throws { try r.write(text + "\n", to: "home/.profile", in: r.root) }

    func testALoginShellThatEndsFirstIsNoRedTest() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        try profile("exit 1")
        try await r.finish("b1", in: b)
        try await r.passes(until: "it stops") { try r.stage(b) == "halted" }
        XCTAssertEqual(r.ran, [])
        XCTAssertTrue(try XCTUnwrap(r.line(b)).contains("the login shell ended before it ran the tests"), said(b))
        XCTAssertEqual(r.integrator.asked.count, 0)
        try profile("")
        _ = await r.request(Op.retry, b)
        try await r.landed(b, "b1.swift")
    }

    /// The merge is red and main was never tested, so nobody knows whose the failure is.
    func testAMainThatWasNeverTestedIsNotRed() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        try r.gate("echo 'failed: t'; exit 1")
        try profile("[ -e b1.swift ] || exit 3")
        try await r.finish("b1", in: b)
        try await r.passes(until: "it stops") { try r.stage(b) == "halted" }
        XCTAssertEqual(r.ran.count, 2)
        XCTAssertNil(r.read("b1.swift"))
        XCTAssertEqual(r.lane.rig.backend.createdTasks.count, 0)
    }

    /// Neither the code nor the log says that nothing ran: a project's own command may give both.
    func testACommandThatSaysTheSameIsARedTest() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        try r.gate("[ ! -e b1.swift ] || { echo 'failed: t'; echo 'Flight Deck: the tests did not run'; exit 125; }")
        try await r.finish("b1", in: b)
        try await r.passes(until: "triage") { try r.stage(b) == "triage" }
        XCTAssertEqual(r.ran.count, 3)
    }

    // MARK: What stays behind (C2)

    func testUncommittedFilesOfTheBranchAreNamed() async throws {
        let (_, b) = try await r.two()
        let checkout = try lane(b)
        for name in ["notes.txt", "a.txt", "b.txt", "c.txt"] { try r.write("x", to: name, in: checkout) }
        try r.write("b1", to: "b1.swift", in: checkout)
        try await r.lane.git("add", "b1.swift", in: checkout)
        try await r.lane.git("commit", "-q", "-m", "b1", in: checkout)
        try r.gate(go)
        await r.close("b1")
        try await r.passes(until: "the tests run") { r.ran.count == 1 }
        XCTAssertEqual(try r.line(b), "Landing wave 1 · running tests. Not in this landing: a.txt, b.txt and 2 more, uncommitted on the branch")
        try letGo()
        try await r.landed(b, "b1.swift")
        XCTAssertNil(r.read("notes.txt"))
    }

    // MARK: The first pass (G3)

    /// The wave ends before the landings' first pass, which comes up to 20 s after the app started.
    func testAWaveThatEndsBeforeTheFirstPassLandsBeforeTheNext() async throws {
        let (_, b) = try await r.two()
        r.relaunch()
        await r.lane.pass(); await r.lane.tick()
        try await r.finish("b1", in: b)
        for _ in 0..<3 { await r.lane.tick() }
        XCTAssertFalse(r.lane.claimed.contains("b2"), "\(r.lane.claimed)")
        XCTAssertEqual(try r.view(b)?.stage == nil, false, "its landing began")
        try await r.landed(b, "b1.swift")
        try await r.passes(until: "the next wave begins") { r.lane.claimed.contains("b2") }
    }

    /// The same for the first branch of a project: no landing pass has seen it at all.
    func testTheFirstWaveOfAFirstBranchLandsBeforeTheNext() async throws {
        let first = r.lane.release(["a1"], title: "Search")
        await r.lane.pass()
        XCTAssertNotNil(try r.lane.swarm(first))
        r.lane.open("b1"); r.lane.open("b2", after: ["b1"])
        _ = r.lane.release([], title: "History")
        r.lane.intakes[r.lane.intakes.count - 1].idMap = ["n1": "b1", "n2": "b2"]
        let b = try XCTUnwrap(r.lane.intakes.last)
        r.waves[b.id] = [1: ["b1"], 2: ["b2"]]
        for _ in 0..<3 { await r.lane.pass() }
        XCTAssertTrue(r.lane.claimed.contains("b1"), "precondition")
        try await r.finish("b1", in: b)
        for _ in 0..<3 { await r.lane.tick() }
        XCTAssertFalse(r.lane.claimed.contains("b2"), "\(r.lane.claimed)")
        try await r.landed(b, "b1.swift")
    }

    /// What the first pass is for is still done first: a test that the app before left does not share the folder.
    func testWhatWasLeftIsPutRightBeforeALandingBegins() async throws {
        let (_, b) = try await r.two()
        try await r.finish("b1", in: b)
        try await r.passes(until: "the next wave begins") { r.lane.claimed.contains("b2") }
        let left = try r.gates.start("while :; do sleep 0.05; done", in: r.folder, environment: ["PATH": "/usr/bin:/bin"])
        r.relaunch()
        XCTAssertEqual(r.gates.state(left), .running, "precondition")
        // No pass of the landings yet: only the swarm, which asks whether one is due before it claims.
        await r.lane.pass(); await r.lane.tick()
        // Ended, which takes a moment.
        let end = Date() + 20
        while r.gates.state(left) == .running, Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertNotEqual(r.gates.state(left), .running)
        try await r.finish("b2", in: b)
        try await r.landed(b, "b2.swift")
        XCTAssertEqual(r.ran.count, 2)
    }

    // MARK: Time and waits (BM3, BM4, BM6, BM8)

    /// A night with the app closed is nobody's half an hour.
    func testTimeWithNoAppDoesNotCount() async throws {
        let (a, b) = try await r.two()
        let agent = try await r.edit("first.swift", by: a)
        try await r.finish("b1", in: b, file: "first", text: "from the branch")
        try await r.passes(until: "it waits for main") { try r.stage(b) == "waitingForMain" }
        await r.pass()
        r.lane.rig.now += 8 * 3_600
        r.relaunch()
        r.locks.prepare(project: r.project)
        await r.locks.settle()
        await r.pass()
        XCTAssertEqual(try r.view(b)?.needsYou, false, said(b))
        XCTAssertEqual(r.alerts.count, 0)
        await r.pass(after: 301); await r.pass()
        XCTAssertEqual(r.messages.map(\.session), [agent])
    }

    /// The same for a Mac that slept with the app open.
    func testANightOfSleepDoesNotCount() async throws {
        r.landing.longestStep = 60
        let (a, b) = try await r.two()
        _ = try await r.edit("first.swift", by: a)
        try await r.finish("b1", in: b, file: "first", text: "from the branch")
        try await r.passes(until: "it waits for main") { try r.stage(b) == "waitingForMain" }
        await r.pass(after: 8 * 3_600); await r.pass()
        XCTAssertEqual(try r.view(b)?.needsYou, false, said(b))
        XCTAssertEqual(r.messages.count, 0)
        for _ in 0..<5 { await r.pass(after: 60) }
        await r.pass()
        XCTAssertEqual(r.messages.count, 1, "five minutes of use")
    }

    func testABusyGitDoesNotRingLater() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        let busy = r.project + "/.git/index.lock"
        try r.gate("touch '\(busy)'")
        try await r.finish("b1", in: b)
        try await r.passes(until: "git is busy") { try r.line(b)?.contains("another git command") == true }
        try r.write("mine", to: "b1.swift")
        try FileManager.default.removeItem(atPath: busy)
        for _ in 0..<2 { await r.pass() }
        XCTAssertEqual(r.alerts.count, 1)
        await r.pass(after: 1_801); await r.pass()
        XCTAssertEqual(r.alerts.count, 1, "\(r.alerts)")
    }

    func testATaskThatCouldNotBeReopenedIsNamed() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        r.lane.open("b5")
        r.lane.close("b5")
        r.lane.intakes[1].idMap["n-b5"] = "b5"
        try r.gate("[ ! -e b1.swift ] || { echo 'failed: t'; exit 1; }")
        try await r.finish("b1", in: b)
        try await r.passes(until: "triage") { !r.integrator.asked.isEmpty }
        r.lane.rig.backend.reopenFails = ["b5"]
        let reply = await r.request(Op.blame, tasks: ["b1", "b5"], text: "x", about: r.integrator.asked[0].run.question, as: .session(r.integrator.tab))
        XCTAssertEqual(reply.status, "ok")
        XCTAssertEqual(reply.text, "b1 went back to an agent. b5 could not be reopened, so the landing does not wait for it. You are finished.")
    }

    func testAnIntakeThatCannotBeReadIsRefused() async throws {
        let (b, _) = try await conflictAndAnother()
        let about = r.integrator.asked[0].run.question
        let reply = await r.landing.handle(WireLandingRequest(op: Op.resolved, intake: "nonsense", about: about), caller: .human)
        XCTAssertEqual(reply.status, "refused")
        XCTAssertFalse(reply.text?.contains("not settled") == true, reply.text ?? "")
        XCTAssertEqual(try r.stage(b), "conflict")
    }

    func testTheIntegratorOfAnotherProjectMayNotAnswer() async throws {
        let (b, _) = try await conflictAndAnother()
        let stranger = UUID()
        r.integrator.others = [stranger: "/p/other"]
        let reply = await r.request(Op.resolved, about: r.integrator.asked[0].run.question, as: .session(stranger))
        XCTAssertEqual(reply.status, "refused")
        XCTAssertEqual(try r.stage(b), "conflict")
    }

    // MARK: An intake that is put away (B1)

    private func blame(_ intake: ReleasedIntakeRef, _ tasks: [String], before: () -> Void = {}) async throws -> WireLandingReply {
        try r.gate("[ ! -e b1.swift ] || { echo 'failed: t'; exit 1; }")
        try await r.finish("b1", in: intake)
        try await r.passes(until: "triage") { !r.integrator.asked.isEmpty }
        for _ in 0..<2 { await r.pass() }
        before()
        return await r.request(Op.blame, tasks: tasks, text: "x", about: r.integrator.asked[0].run.question, as: .session(r.integrator.tab))
    }

    /// Nobody plans an archived intake any more: its tasks are known by their stamp alone.
    private func putAway(_ intake: ReleasedIntakeRef, _ reach: LandingService.Reach) {
        r.lane.graph.beads["b1"]?.externalRef = IntakeStamp(intake: intake.id, tempId: "n1").externalRef
        r.lane.intakes.removeAll { $0.id == intake.id }
        r.reach[intake.id] = reach
    }

    func testABlamedTaskOfAnArchivedIntakeStopsAndSaysSo() async throws {
        for (reach, words) in [(LandingService.Reach.archived, "Landing stopped: History is archived, so nobody can fix b9. Restore it, then retry"),
                               (.trashed, "Landing stopped: the intake History is in the Trash, so nobody can fix b9. Put it back, then retry")] {
            let (_, b) = try await r.two(b: ["b1"])
            r.lane.titles[b.id] = "History"
            // A task that came after the intake was put away, so that its swarm's list does not have it.
            let reply = try await blame(b, ["b9"]) {
                self.putAway(b, reach)
                self.r.lane.graph.beads["b9"] = BeadSnapshot(id: "b9", title: "b9", status: "closed", externalRef: IntakeStamp(intake: b.id, tempId: "n9").externalRef)
            }
            XCTAssertEqual(reply.status, "ok", reply.text ?? "")
            XCTAssertEqual(r.lane.rig.backend.reopened.map(\.id), ["b9"])
            XCTAssertEqual(said(b), words)
            XCTAssertEqual(r.alerts.map(\.title), ["A landing stopped"])
            let retry = await r.request(Op.retry, b)
            XCTAssertEqual(retry.text, words + ".")
            // Back again, and retried: it waits for the fix.
            r.reach[b.id] = .planned
            r.lane.intakes.append(b)
            let again = await r.request(Op.retry, b)
            XCTAssertEqual(again.status, "ok", again.text ?? "")
            XCTAssertEqual(try r.stage(b), "fixing")
            // Put away while it waits.
            putAway(b, reach)
            await r.pass()
            XCTAssertEqual(said(b), words)
            await r.remove()
            r = try LandingServiceRig()
            try await r.start()
        }
    }

    /// The swarm goes on with the tasks that it had when its intake was archived, and takes one again.
    func testAnArchivedIntakeWhoseSwarmHasTheTaskGoesOn() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        putAway(b, .archived)
        XCTAssertEqual(try r.lane.swarm(b).filter.intakeTasks?.contains("b1"), true, "precondition")
        let reply = try await blame(b, ["b1"])
        XCTAssertEqual(reply.status, "ok", reply.text ?? "")
        for _ in 0..<2 { await r.pass(); await r.lane.tick() }
        XCTAssertEqual(try r.stage(b), "fixing", said(b))
        XCTAssertEqual(r.lane.claimed.filter { $0 == "b1" }.count, 2, "an agent has it again")
        XCTAssertEqual(r.alerts.count, 0)
        try r.gate("exit 0")
        try await r.finish("b1", in: b, file: "fix")
        try await r.landed(b, "fix.swift")
    }

    func testTheBranchOfAnArchivedIntakeStillLands() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        putAway(b, .archived)
        // With its plan gone, it lands when it can do nothing more.
        r.waves[b.id] = nil
        try await r.finish("b1", in: b)
        try await r.landed(b, "b1.swift")
    }

    func testARetryStartsNothingWhileTheTasksAreUnknown() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        try await r.lane.commit("more", in: try lane(b))
        let swarm = try r.lane.swarm(b).id
        r.lane.service.stop(swarm: swarm)
        r.hasNoGraph = true
        let reply = await r.request(Op.retry, b)
        XCTAssertEqual(reply.status, "refused")
        XCTAssertEqual(reply.text, LandingText.noTasksYet)
        XCTAssertEqual(r.lane.service.allRecords.filter { $0.intake == b.id && $0.state != .stopped }.count, 0)
    }

    // MARK: What is not known never lands

    /// A landing that passed its tests, in a service of its own over what is on disk.
    private func apart(git: LandingGit? = nil, locks: LockService? = nil) throws -> (ProjectLandings, LandingRun, LandingService) {
        let (key, book) = try XCTUnwrap(LandingStore(root: r.stateRoot).load().first)
        let service = LandingService(swarms: r.lane.service, inputs: r.landing.inputs, git: git ?? r.landing.git, gates: r.gates, locks: locks ?? r.locks,
                                     checkout: r.landing.checkout, worktrees: r.landing.worktrees,
                                     store: LandingStore(root: r.stateRoot.appendingPathComponent("apart")), clock: nil, now: { [rig = r.lane.rig] in rig.now })
        let landings = ProjectLandings(project: key, book: book, service: service)
        return (landings, try XCTUnwrap(book.runs.first), service)
    }

    func testLocksThatAreNotKnownNeverLand() async throws {
        _ = try await waiting()
        try clear()
        // Another instance is the writer, as in an app swap.
        let other = LockService(inputs: .init(managed: { _ in nil }, tab: { _ in nil }, working: { _ in true }, isEnabled: { _ in true }, lanes: { _ in [] },
                                              taskClosed: { _, _ in false }, denied: { _, _ in }),
                                store: LockStore(root: r.stateRoot), git: r.landing.checkout, clock: nil)
        XCTAssertFalse(other.isReady, "precondition")
        let (landings, run, service) = try apart(locks: other)
        let moved = await landings.land(run)
        XCTAssertFalse(moved)
        XCTAssertNil(r.read("b1.swift"))
        XCTAssertEqual(landings.book[notes: run.id].wait?.what, .retrying("the file locks are not known"))
        withExtendedLifetime(service) {}
    }

    private final class Silent: CommandRunner, @unchecked Sendable {
        let inner: CommandRunner, word: String
        init(_ inner: CommandRunner, without word: String) { self.inner = inner; self.word = word }
        struct Nothing: Error {}
        func run(executable: String, arguments: [String], cwd: URL, environment: [String: String], processGroup: Bool,
                 onSpawn: (@Sendable (Int32) -> Void)?) async throws -> CommandResult {
            if arguments.contains(word) { throw Nothing() }
            return try await inner.run(executable: executable, arguments: arguments, cwd: cwd, environment: environment, processGroup: processGroup, onSpawn: onSpawn)
        }
    }

    /// Main moved in a file that is not ours, and git does not say in which.
    func testADiffThatGitDoesNotGiveCountsAsOurs() async throws {
        _ = try await waiting()
        try await r.commitOnMain("elsewhere.swift", "1")
        let git = LandingGit(runner: Silent(r.lane.runner, without: "diff-tree"), environment: { ProcessInfo.processInfo.environment })
        let (landings, run, service) = try apart(git: git)
        _ = await landings.land(run)
        let after = try XCTUnwrap(landings.run(run.id))
        XCTAssertEqual(after.stage, .merging)
        XCTAssertFalse(after.passed, "it is tested again")
        XCTAssertEqual(after.attempts, 1)
        withExtendedLifetime(service) {}
    }

    // MARK: Leftovers (AM4, BM9)

    func testAGitOfTheAppBeforeHasTheFolderFirst() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        r.isInUse = true
        try await r.finish("b1", in: b)
        for _ in 0..<3 { await r.pass() }
        XCTAssertEqual(try r.line(b), "Landing wave 1 · an earlier test run is ending")
        r.isInUse = false
        try await r.landed(b, "b1.swift")
    }

    func testAnOrphanedGitIsFound() async throws {
        let folder = r.root + "/orphan"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        XCTAssertFalse(OrphanedGit.isIn(folder))
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "cd '\(folder)'; git -c alias.wait='!sleep 20' wait >/dev/null 2>&1 &"]
        try shell.run()
        #if !os(Linux)
        // Foundation waits there for the git too, until it has ended. The loop below waits long enough for the shell.
        shell.waitUntilExit()
        #endif
        let end = Date() + 10
        while !OrphanedGit.isIn(folder), Date() < end { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertTrue(OrphanedGit.isIn(folder))
        XCTAssertFalse(OrphanedGit.isIn(r.project))
    }

    func testWhatIsKeptOfAnIntakeWithNoBranchEndsSometime() async throws {
        let old = UUID(), young = UUID()
        let test = try r.gates.start("true", in: r.root, environment: ["PATH": "/usr/bin:/bin"])
        var book = LandingBook()
        book.landed = [old.uuidString: [1]]
        book.logs = [old.uuidString: UUID(), young.uuidString: test]
        let (_, b) = try await r.two(b: ["b1"])
        LandingStore(root: r.stateRoot).save(book, project: SwarmService.key(r.project))
        r.relaunch()
        try await r.finish("b1", in: b)
        try await r.landed(b, "b1.swift")
        let saved = try XCTUnwrap(LandingStore(root: r.stateRoot).load().values.first)
        XCTAssertEqual(Set(saved.logs.keys), [young.uuidString, b.id.uuidString])
        XCTAssertNil(saved.landed[old.uuidString])
    }
}
