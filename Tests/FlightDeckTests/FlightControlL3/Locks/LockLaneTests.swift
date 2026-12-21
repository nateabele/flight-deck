import FleetKit
import IntakeKit
import XCTest
@testable import FlightDeck

/// Each checkout of a project has its own file locks, and a landing holds files of the main one.
@MainActor
final class LockLaneTests: XCTestCase {
    private typealias Op = WireLockRequest.Op
    private var rig: LockRig!
    /// Two agents of main, and two of one branch lane.
    private var a: UUID!, b: UUID!, c: UUID!, d: UUID!
    private var lane: LaneRoot!

    override func setUp() async throws {
        rig = try LockRig()
        a = rig.agent("CopperDuck", task: "t1")
        b = rig.agent("BlueLake", task: "t2")
        await rig.start()
        lane = try await rig.lane("search-1a2b3c4d")
        c = rig.agent("RedFox", task: "t3", lane: lane)
        d = rig.agent("GreenElk", task: "t4", lane: lane)
    }
    override func tearDown() async throws {
        rig.git.hangs = false
        rig.git.releaseHeld()
        await rig.service?.settle()
        rig.remove()
        rig = nil
    }

    private var mainRoot: String { CheckoutPath.real(rig.project)! }
    private var laneRoot: String { CheckoutPath.real(lane.root)! }
    /// a.swift in the lane's checkout. A bare "a.swift" is main's.
    private var inLane: String { lane.root + "/a.swift" }

    /// `<lane> <path> <holder>` for each lock, from what is saved.
    private var locks: [String] {
        struct File: Decodable { var locks: [LockEntry] }
        rig.service.saveNow()
        let folder = rig.base.appendingPathComponent("state/locks")
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }
            .flatMap { (try? JSONDecoder().decode(File.self, from: Data(contentsOf: $0)).locks) ?? [] }
            .map { "\($0.holder.lane) \($0.resource) \($0.holder.agentName)" }.sorted()
    }

    private func wait(_ paths: String..., as session: UUID) async -> WireLockReply { await rig.ask(Op.wait, paths, as: .session(session)) }

    @discardableResult
    private func land(_ paths: Set<String>, branch: String = "fc/landing-11111111") -> UUID {
        let run = UUID()
        rig.service.hold(LandingHold(run: run, branch: branch, paths: paths, since: rig.now), project: rig.project)
        return run
    }

    /// The file that the `flightdeck lock <verb>` command in a message names, run by an agent in `checkout`.
    private func file(after verb: String, in reply: WireLockReply, from checkout: String) throws -> String {
        let text = try XCTUnwrap(reply.text)
        let after = try XCTUnwrap(text.components(separatedBy: "flightdeck lock \(verb) ").dropFirst().first, text)
        let quote = try XCTUnwrap(after.first)
        let typed = try XCTUnwrap(after.split(separator: quote).first.map(String.init))
        return typed.hasPrefix(":/") ? checkout + "/" + typed.dropFirst(2) : typed
    }

    // MARK: A lane has its own locks

    func testTwoLanesHoldOnePathAtOnce() async {
        rig.git.dirty = ["a.swift"]
        let main = await rig.edit("a.swift", as: a), branch = await rig.edit(inLane, as: c)
        XCTAssertEqual([main.status, branch.status], ["ok", "ok"])
        XCTAssertEqual(locks, ["fc/search-1a2b3c4d a.swift RedFox", "main a.swift CopperDuck"])
        XCTAssertTrue(rig.denied.isEmpty)
    }

    func testTwoAgentsInOneLaneDoNot() async {
        rig.git.dirty = ["a.swift"]
        await rig.edit(inLane, as: c)
        let reply = await rig.edit(inLane, as: d)
        XCTAssertEqual(reply.status, "held")
        XCTAssertTrue((reply.text ?? "").contains("RedFox (task t3)"), reply.text ?? "")
        XCTAssertEqual(rig.denied.map(\.session), [d])
        XCTAssertEqual(rig.service.held(project: rig.project).map(\.waiters), [["GreenElk"]])
    }

    /// A free file is granted from memory, however many lanes there are.
    func testAFreeFileInALaneIsTakenWhileGitHangs() async throws {
        _ = try await rig.lane("export-5e6f7a8b")
        rig.git.hangs = true
        let reply = await rig.edit(inLane, as: c)
        XCTAssertEqual(reply.status, "ok")
        XCTAssertEqual(rig.git.statusCount, 0)
        XCTAssertEqual(locks, ["fc/search-1a2b3c4d a.swift RedFox"])
        rig.git.hangs = false
    }

    func testALaneAgentInTheMainCheckoutLocksThere() async throws {
        rig.git.dirty = ["a.swift", "b.swift"]
        await rig.edit("a.swift", as: c)
        XCTAssertEqual(locks, ["main a.swift RedFox"])
        let onMain = await rig.edit("a.swift", as: a), sibling = await rig.edit(inLane, as: d)
        XCTAssertEqual([onMain.status, sibling.status], ["held", "ok"])
        XCTAssertEqual(try file(after: "wait", in: onMain, from: mainRoot), mainRoot + "/a.swift")
        // The other way round. Its shell is in the lane, where `:/b.swift` is another file.
        await rig.edit("b.swift", as: a)
        let refused = await rig.edit("b.swift", as: c), commit = await rig.commit("b.swift", as: .session(c))
        XCTAssertEqual([refused.status, commit.status], ["held", "held"])
        for reply in [refused, commit] { XCTAssertEqual(try file(after: "wait", in: reply, from: laneRoot), mainRoot + "/b.swift") }
    }

    func testOnePatchAcrossTwoCheckouts() async {
        rig.git.dirty = ["a.swift", "b.swift"]
        await rig.edit("a.swift", as: a)
        await rig.edit(lane.root + "/b.swift", as: d)
        let before = locks
        let refused = await rig.edit(lane.root + "/b.swift", "a.swift", lane.root + "/free.swift", as: c)
        XCTAssertEqual(refused.status, "held")
        XCTAssertEqual(refused.locks.map(\.agent).sorted(), ["CopperDuck", "GreenElk"])
        XCTAssertEqual(locks, before)
        let half = await rig.edit(lane.root + "/free.swift", "a.swift", as: c)
        XCTAssertEqual(half.status, "held")
        XCTAssertEqual(locks, before, "both checkouts or neither")
        let granted = await rig.edit(inLane, "c.swift", as: c)
        XCTAssertEqual(granted.status, "ok")
        XCTAssertEqual(locks, (before + ["fc/search-1a2b3c4d a.swift RedFox", "main c.swift RedFox"]).sorted())
    }

    /// A worktree may be inside the main checkout, or have a name that starts as another's does.
    func testAPathBelongsToTheLongestRootAroundIt() async throws {
        let inside = try await rig.lane("in", at: rig.project + "/.worktrees/in")
        let longer = try await rig.lane("search-1a2b3c4d-more")
        await rig.edit(inside.root + "/a.swift", longer.root + "/a.swift", inLane, "a.swift", as: c)
        XCTAssertEqual(locks, ["fc/in a.swift RedFox", "fc/search-1a2b3c4d a.swift RedFox", "fc/search-1a2b3c4d-more a.swift RedFox",
                               "main a.swift RedFox"])
    }

    /// Git finds the checkout around such a folder, so its files are that checkout's.
    func testAFolderThatIsNoCheckoutOfItsOwnIsNoLane() async throws {
        let folder = rig.project + "/sub"
        rig.git.setTop(rig.project, of: folder)
        let broken = try await rig.lane("sub", at: folder)
        await rig.edit("sub/a.swift", as: a)
        XCTAssertEqual(locks, ["main sub/a.swift CopperDuck"])
        let reply = await rig.edit(folder + "/b.swift", as: rig.agent("GreyOwl", task: "t5", lane: broken))
        XCTAssertEqual(reply.status, "unmanaged")
    }

    func testATokenIsOneLockInEveryLane() async {
        _ = await rig.ask(Op.add, "stack:db", as: a)
        let other = await rig.ask(Op.add, "stack:db", as: c)
        XCTAssertEqual(other.status, "held")
        XCTAssertTrue((other.text ?? "").contains("flightdeck lock wait 'stack:db'"), other.text ?? "")
    }

    // MARK: Git is read in the lane's own checkout

    func testACleanMainDoesNotFreeALanesLock() async {
        rig.git.setDirty(["a.swift"], in: lane.root)
        await rig.edit(inLane, as: c)
        await rig.sweeps(for: 200)
        XCTAssertEqual(locks, ["fc/search-1a2b3c4d a.swift RedFox"])
        let denied = await rig.edit(inLane, as: d)
        rig.now += 6
        let again = await rig.edit(inLane, as: d)
        XCTAssertEqual([denied.status, again.status], ["held", "held"])
    }

    func testADirtyMainDoesNotKeepALanesLock() async {
        rig.git.dirty = ["a.swift"]
        await rig.edit("a.swift", as: a)
        await rig.edit(inLane, as: c)
        await rig.sweeps(for: 20)
        rig.git.setDirty([], in: lane.root)
        await rig.sweeps(for: 40)
        XCTAssertEqual(locks, ["main a.swift CopperDuck"])
    }

    /// With real git, in a real worktree.
    func testACommitInALaneFreesItsLock() async throws {
        let repo = try LockGitRepo()
        defer { repo.remove() }
        try repo.write("x", to: "a.swift")
        try repo.commit("a.swift")
        try FileManager.default.removeItem(atPath: rig.project)
        try FileManager.default.createSymbolicLink(atPath: rig.project, withDestinationPath: repo.root.path)
        try FileManager.default.removeItem(atPath: lane.root)
        try repo.git("worktree", "add", "-q", "-b", lane.lane, lane.root)
        await rig.start(git: SystemCommandRunner())
        rig.service.prepare(project: rig.project, root: lane.root)
        await rig.service.settle()

        await rig.edit("a.swift", as: a)
        try repo.write("main's edit", to: "a.swift")
        await rig.edit(inLane, as: c)
        try Data("the lane's edit".utf8).write(to: URL(fileURLWithPath: inLane))
        let dirty = await rig.edit(inLane, as: d)
        XCTAssertEqual(dirty.status, "held")
        try repo.git("commit", "-qam", "x", in: URL(fileURLWithPath: lane.root, isDirectory: true))
        rig.now += 1
        let once = await rig.edit(inLane, as: d)
        XCTAssertEqual(once.status, "held")
        rig.now += 5
        let granted = await rig.edit(inLane, as: d)
        XCTAssertEqual(granted.status, "ok")
        await rig.sweeps(for: 40)
        XCTAssertTrue(locks.contains("main a.swift CopperDuck"), "main's own edit is not committed")
    }

    /// One session, one path, one moment, two files: each has its own answer from git.
    func testOneSessionsLocksInTwoLanesAreFreedApart() async {
        rig.git.dirty = ["a.swift"]
        await rig.edit("a.swift", inLane, as: c)
        await rig.sweeps(for: 20)
        rig.git.setDirty([], in: lane.root)
        await rig.sweeps(for: 40)
        XCTAssertEqual(locks, ["main a.swift RedFox"])
    }

    /// An answer for the lane, newer than main's, says nothing of main's file.
    func testAReadingInOneLaneDoesNotDropAnOlderOneInAnother() async {
        rig.git.dirty = ["a.swift"]
        await rig.edit("a.swift", as: a)
        await rig.edit(inLane, as: c)
        await rig.service.sweep()
        rig.git.setDirty([], in: rig.project)
        await rig.sweeps(for: 20)
        rig.now += 5
        rig.git.holdNext()
        let asked = rig.git.statusCount, rig = rig!, b = b!
        let older = Task { await rig.edit("a.swift", as: b) }
        await rig.waitUntil("main is asked") { rig.git.statusCount > asked }
        let newer = await rig.edit(inLane, as: d)
        XCTAssertEqual(newer.status, "held")
        rig.git.releaseHeld()
        let granted = await older.value
        XCTAssertEqual(granted.status, "ok", "main's second clean reading still counts")
    }

    /// A stopped swarm keeps its locks, so git is still asked about them in its worktree.
    func testALockInALaneThatIsNoLongerLiveStillEndsWithItsCommit() async {
        rig.git.setDirty(["a.swift"], in: lane.root)
        await rig.edit(inLane, as: c)
        rig.lanes = []
        rig.managed[c] = nil
        await rig.sweeps(for: 40)
        XCTAssertEqual(locks, ["fc/search-1a2b3c4d a.swift RedFox"])
        rig.git.setDirty([], in: lane.root)
        await rig.sweeps(for: 40)
        XCTAssertEqual(locks, [])
    }

    /// The files are gone, so their locks protect nothing. A token is not in the worktree.
    func testTheLocksOfAWorktreeThatIsGoneGo() async throws {
        rig.git.dirty = ["a.swift"]
        await rig.edit("a.swift", inLane, as: c)
        _ = await rig.ask(Op.add, ["stack:db", lane.root + "/Sources/**"], as: .session(c))
        await rig.sweeps(for: 20)
        let before = locks
        // Away for one reading only, as while a worktree is moved or made again.
        try FileManager.default.removeItem(atPath: lane.root)
        await rig.sweeps(for: 20)
        try FileManager.default.createDirectory(atPath: lane.root, withIntermediateDirectories: true)
        await rig.sweeps(for: 20)
        try FileManager.default.removeItem(atPath: lane.root)
        await rig.sweeps(for: 20)
        XCTAssertEqual(locks, before)
        rig.now += 4
        await rig.service.sweep()
        XCTAssertEqual(locks, before, "two readings as far apart as those that free a clean file")
        await rig.sweeps(for: 20)
        XCTAssertEqual(locks, ["fc/search-1a2b3c4d stack:db RedFox", "main a.swift RedFox"])
    }

    func testTheLocksOfAWorktreeThatGitCannotReadStay() async throws {
        rig.git.dirty = ["a.swift"]
        await rig.edit(inLane, as: c)
        await rig.sweeps(for: 20)
        rig.git.dirty = nil
        await rig.sweeps(for: 200)
        XCTAssertEqual(locks, ["fc/search-1a2b3c4d a.swift RedFox"])
        // A volume that is away takes the project's own checkout with it.
        let project = rig.project, away = project + "-away"
        try FileManager.default.moveItem(atPath: project, toPath: away)
        try FileManager.default.moveItem(atPath: lane.root, toPath: lane.root + "-away")
        await rig.sweeps(for: 200)
        XCTAssertEqual(locks, ["fc/search-1a2b3c4d a.swift RedFox"])
    }

    /// As a hand-off and a returned task name them, to a reader in the agent's own checkout.
    func testFilesHeldInAnotherCheckoutAreNamedInFull() async {
        await rig.edit("a.swift", "b.swift", inLane, as: c)
        _ = await rig.ask(Op.add, "stack:db", as: c)
        await rig.edit("m.swift", lane.root + "/m.swift", as: a)
        XCTAssertEqual(rig.service.paths(heldBy: c), [mainRoot + "/a.swift", mainRoot + "/b.swift", "a.swift"])
        XCTAssertEqual(rig.service.paths(heldBy: a), [laneRoot + "/m.swift", "m.swift"])
    }

    // MARK: The guard

    func testTheGuardJudgesACommitInItsOwnLane() async {
        rig.git.dirty = ["a.swift", "b.swift"]
        await rig.edit("a.swift", as: a)
        await rig.edit(lane.root + "/b.swift", as: d)
        let free = await rig.commit("a.swift", as: .session(c), checkout: lane.root)
        XCTAssertEqual(free.status, "ok", "CopperDuck's a.swift is main's")
        let refused = await rig.commit("b.swift", as: .session(c), checkout: lane.root)
        XCTAssertEqual(refused.status, "held")
        XCTAssertEqual(refused.locks.map(\.agent), ["GreenElk"])
        // A lane agent that commits in the main checkout.
        let mine = await rig.commit("b.swift", as: .session(c)), theirs = await rig.commit("a.swift", as: .session(c))
        XCTAssertEqual([mine.status, theirs.status], ["ok", "held"])
        rig.log = []
        _ = await rig.commit("b.swift", as: .human, checkout: lane.root)
        XCTAssertEqual(rig.log.filter { $0.contains("b.swift") && $0.contains("GreenElk") }.count, 1)
    }

    func testACommitInTheLandingWorktreeIsAllowed() async throws {
        rig.git.dirty = ["a.swift"]
        await rig.edit("a.swift", as: a)
        await rig.edit(inLane, as: d)
        let landing = rig.base.appendingPathComponent("repo.fc/_landing").path
        try FileManager.default.createDirectory(atPath: landing, withIntermediateDirectories: true)
        for session in [b!, c!] {
            let reply = await rig.commit("a.swift", as: .session(session), checkout: landing)
            XCTAssertEqual(reply.status, "ok")
        }
    }

    /// For the commit check, while the app is away.
    func testEveryLiveCheckoutIsWrittenForTheGuard() async {
        let file = rig.base.appendingPathComponent("state/locks/" + LiveCheckouts.fileName)
        rig.service.liveProjects = [rig.project]
        await rig.service.settle()
        XCTAssertTrue(LiveCheckouts.lists(rig.project, at: file))
        XCTAssertTrue(LiveCheckouts.lists(lane.root, at: file))
        rig.lanes = []
        await rig.service.sweep()
        XCTAssertTrue(LiveCheckouts.lists(rig.project, at: file))
        XCTAssertFalse(LiveCheckouts.lists(lane.root, at: file))
    }

    // MARK: Ready in time

    func testTheFirstEditAfterARestoreIsLocked() async {
        rig.git.dirty = ["a.swift"]
        await rig.edit(inLane, as: d)
        await rig.service.settle()
        await rig.start(ready: false)
        rig.service.prepare(project: rig.project, root: lane.root)
        await rig.service.settle()
        let first = await rig.edit(lane.root + "/b.swift", as: c), held = await rig.edit(inLane, as: c)
        XCTAssertEqual([first.status, held.status], ["ok", "held"])
        XCTAssertEqual(locks, ["fc/search-1a2b3c4d a.swift GreenElk", "fc/search-1a2b3c4d b.swift RedFox"])
    }

    /// Something asked about the lane before its worktree was made. Its agent must not wait out the retry.
    func testAWorktreeMadeAfterAFailedReadIsReadAgainAtOnce() async throws {
        let late = LaneRoot(lane: "fc/late", root: rig.base.appendingPathComponent("repo.fc/late").path)
        rig.lanes.append(late)
        await rig.edit("a.swift", as: a)
        await rig.service.settle()
        try FileManager.default.createDirectory(atPath: late.root, withIntermediateDirectories: true)
        rig.service.prepare(project: rig.project, root: late.root)
        await rig.service.settle()
        await rig.edit(late.root + "/a.swift", as: rig.agent("GreyOwl", task: "t5", lane: late))
        XCTAssertEqual(locks, ["fc/late a.swift GreyOwl", "main a.swift CopperDuck"])
    }

    // MARK: Verbs

    func testWhyAndReleaseReadThePathsOwnLane() async {
        rig.git.dirty = ["a.swift"]
        await rig.edit("a.swift", as: a)
        await rig.edit(inLane, as: c)
        for caller in [ControlCaller.session(b), .session(d), .human] {
            let main = await rig.ask(Op.why, ["a.swift"], as: caller), branch = await rig.ask(Op.why, [inLane], as: caller)
            XCTAssertEqual(main.text, "a.swift is being edited by CopperDuck (task t1).")
            XCTAssertEqual(branch.text, "a.swift is being edited by RedFox (task t3).")
        }
        let others = await rig.ask(Op.release, "a.swift", as: c)
        XCTAssertEqual(others.status, "held")
        XCTAssertEqual(locks.count, 2)
        let own = await rig.ask(Op.release, inLane, as: c)
        XCTAssertEqual(own.status, "ok")
        XCTAssertEqual(locks, ["main a.swift CopperDuck"])
    }

    func testAShellReleasesTheCheckoutItNames() async {
        await rig.edit("a.swift", as: a)
        await rig.edit(inLane, as: c)
        let reply = await rig.service.handle(.init(op: Op.release, checkout: lane.root, all: true), caller: .human)
        XCTAssertEqual(reply.status, "ok")
        XCTAssertEqual(locks, ["main a.swift CopperDuck"])
        await rig.edit(inLane, as: c)
        _ = await rig.service.handle(.init(op: Op.release, checkout: rig.project, all: true), caller: .human)
        XCTAssertEqual(locks, ["fc/search-1a2b3c4d a.swift RedFox"])
    }

    // MARK: A landing

    func testALandingStopsANewEditAndMarksNobody() async throws {
        let run = land(["a.swift"])
        for (session, checkout) in [(a!, mainRoot), (c!, laneRoot)] {
            for op in [Op.edit, Op.add, Op.wait] {
                let reply = await rig.ask(op, "a.swift", as: session)
                XCTAssertEqual(reply.status, "held", op)
                XCTAssertTrue((reply.text ?? "").hasPrefix("Flight Deck: a.swift is about to change on main: the branch fc/landing-11111111 is landing."),
                              reply.text ?? "")
                XCTAssertEqual(reply.locks, [], op)
                XCTAssertEqual(try file(after: "wait", in: reply, from: checkout), mainRoot + "/a.swift", op)
            }
        }
        XCTAssertTrue(rig.denied.isEmpty, "no agent is in its way")
        XCTAssertFalse(rig.service.hasWaiters(project: rig.project))
        XCTAssertEqual(locks, [])
        let commit = await rig.commit("a.swift", as: .session(a)), branch = await rig.edit(inLane, as: c)
        XCTAssertEqual([commit.status, branch.status], ["ok", "ok"], "neither a commit, nor the lane's own file")
        rig.service.endHold(run: run, project: rig.project)
        let free = await wait("a.swift", as: a)
        XCTAssertEqual(free.status, "ok")
        XCTAssertEqual(locks, ["fc/search-1a2b3c4d a.swift RedFox", "main a.swift CopperDuck"])
    }

    /// It finished its task, or lost it, and may still be editing.
    func testALandingStopsAnAgentWithNoTask() async {
        land(["a.swift"])
        rig.managed[a]?.holder.task = nil
        let held = await rig.edit("a.swift", as: a), free = await rig.edit("b.swift", as: a)
        XCTAssertEqual([held.status, free.status], ["held", "ok"])
        XCTAssertEqual(locks, [])
    }

    /// `lock wait` would refuse them at once: an agent with no task, and a tab of the user's own.
    func testOnlyACallerThatCanWaitIsToldTo() async {
        rig.git.dirty = ["a.swift"]
        await rig.edit("a.swift", as: a)
        land(["b.swift"])
        let hand = rig.tab("Hand")
        func texts(_ session: UUID, _ op: String) async -> [String?] {
            [await rig.ask(op, "a.swift", as: session).text, await rig.ask(op, "b.swift", as: session).text]
        }
        let claimed = await texts(b, Op.edit) + [await rig.commit("a.swift", as: .session(b)).text]
        rig.managed[b]?.holder.task = nil
        let former = await texts(b, Op.edit) + [await rig.commit("a.swift", as: .session(b)).text]
        let byHand = await texts(hand, Op.add) + [await rig.ask(Op.release, "a.swift", as: hand).text]
        XCTAssertEqual(claimed.count, 3)
        for text in claimed { XCTAssertTrue((text ?? "").contains("\n- Wait for it: flightdeck lock wait "), text ?? "nil") }
        for text in former + byHand {
            XCTAssertFalse((text ?? "wait").contains("wait"), text ?? "nil")
            XCTAssertTrue((text ?? "").contains("your own f"), text ?? "nil")
        }
        for text in [former[0], former[2], byHand[0], byHand[2]] {
            XCTAssertTrue((text ?? "").contains("\n- Ask CopperDuck: flightdeck peer send "), text ?? "nil")
        }
    }

    func testAWaitOnAPatternWaitsForALandingInIt() async {
        let run = land(["Sources/a.swift"])
        let held = await wait("Sources/**", as: a), other = await wait("Tests/**", as: a)
        XCTAssertEqual([held.status, other.status], ["held", "ok"])
        rig.service.endHold(run: run, project: rig.project)
        let free = await wait("Sources/**", as: a)
        XCTAssertEqual(free.status, "ok")
        XCTAssertEqual(locks, [], "a pattern is only waited for")
    }

    /// Git names a file as it was added; the disk, and an agent, may spell it another way.
    func testALandingHoldsAFileHoweverItsCaseIsSpelled() async throws {
        try XCTSkipUnless(CheckoutPath.ignoresCase(rig.project))
        let run = land(["Readme.md"])
        let new = await rig.edit("README.md", as: a)
        XCTAssertEqual(new.status, "held")
        rig.service.endHold(run: run, project: rig.project)

        // The other way round: the agent was there first, and its spelling stands.
        await rig.edit("README.md", as: a)
        let second = land(["Readme.md"])
        XCTAssertEqual(rig.service.inTheWay(of: second, project: rig.project)?.map(\.holder.agentName), ["CopperDuck"])
        let own = await rig.edit("readme.MD", as: a)
        XCTAssertEqual(own.status, "ok", "the landing waits for it, so it must be able to finish")
        rig.service.releaseAll(session: a, reason: "test")
        let after = await rig.edit("readme.md", as: a)
        XCTAssertEqual(after.status, "held")
    }

    /// The path and the branch in a refusal are of one landing.
    func testOfTwoLandingsTheTextNamesOne() async {
        land(["b.swift"], branch: "fc/first-11111111")
        land(["a.swift"], branch: "fc/second-22222222")
        for paths in [["a.swift", "b.swift"], ["b.swift", "a.swift"], ["free.swift", "a.swift", "b.swift"]] {
            for op in [Op.edit, Op.add, Op.wait] {
                let text = await rig.ask(op, paths, as: .session(a)).text ?? ""
                XCTAssertTrue(text.hasPrefix("Flight Deck: b.swift is about to change on main: the branch fc/first-11111111 is landing."), text)
            }
        }
        let one = await rig.edit("a.swift", as: a).text ?? ""
        XCTAssertTrue(one.hasPrefix("Flight Deck: a.swift is about to change on main: the branch fc/second-22222222 is landing."), one)
    }

    func testWhoIsInTheWayOfALanding() async {
        await rig.edit("a.swift", as: a)
        await rig.edit("b.swift", as: c)
        await rig.edit(inLane, as: d)
        let run = land(["a.swift", "b.swift", "c.swift"])
        XCTAssertEqual(rig.service.inTheWay(of: run, project: rig.project)?.map { "\($0.resource) \($0.holder.agentName)" },
                       ["a.swift CopperDuck", "b.swift RedFox"])
        XCTAssertEqual(rig.service.inTheWay(of: UUID(), project: rig.project), [])
        XCTAssertEqual(rig.service.holds(project: rig.project)?.map(\.run), [run])
    }

    func testAHoldSurvivesARestart() async {
        let run = land(["a.swift"])
        await rig.service.settle()
        await rig.start()
        XCTAssertEqual(rig.service.holds(project: rig.project)?.map(\.run), [run])
        let reply = await rig.edit("a.swift", as: a)
        XCTAssertEqual(reply.status, "held")
        rig.service.endHold(run: run, project: rig.project)
        await rig.service.settle()
        await rig.start()
        XCTAssertEqual(rig.service.holds(project: rig.project), [])
    }

    /// Git freeing a lock, and a release, both build the table again.
    func testAHoldOutlivesTheLocksAroundIt() async {
        await rig.edit("a.swift", "b.swift", as: a)
        let run = land(["a.swift"])
        _ = await rig.ask(Op.release, "b.swift", as: a)
        await rig.sweeps(for: 200)
        XCTAssertEqual(locks, [])
        XCTAssertEqual(rig.service.holds(project: rig.project)?.map(\.run), [run])
    }

    func testAHoldMadeBeforeThisInstanceIsTheWriterTakesEffect() async {
        let second = rig.make()
        let hold = LandingHold(run: UUID(), branch: "fc/x", paths: ["a.swift"], since: rig.now)
        second.hold(hold, project: rig.project)
        XCTAssertFalse(second.isReady)
        XCTAssertNil(second.holds(project: rig.project), "not known, which is not none")
        XCTAssertNil(second.inTheWay(of: hold.run, project: rig.project))
        await rig.service.settle()
        rig.service = nil
        rig.now += 20
        XCTAssertEqual(second.holds(project: rig.project), [hold])
        await second.settle()
    }

    // MARK: Waits that never end

    func testAWaitForALandingThatWaitsForTheCallerIsRefused() async {
        rig.git.dirty = ["a.swift"]
        await rig.edit("a.swift", as: a)
        land(["a.swift", "b.swift"])
        let reply = await wait("b.swift", as: a)
        XCTAssertEqual(reply.status, "deadlock")
        XCTAssertEqual(reply.text, "Waiting would never end: the branch fc/landing-11111111 is waiting to land until a.swift, which you hold, "
            + "are committed. Commit those files first, then wait again.")
        XCTAssertEqual(reply.locks.map(\.path), ["a.swift"])
        XCTAssertFalse(rig.service.isWaiting(a))
        // It does as it is told. Its lock goes 5 s after git first shows that, and until then it may wait.
        rig.git.dirty = []
        for _ in 0..<4 {
            let again = await wait("b.swift", as: a)
            XCTAssertEqual(again.status, "held")
            rig.now += 2
        }
        XCTAssertEqual(locks, [], "the landing has nobody left to wait for")
    }

    /// Its wait is known while only a landing is in the way, so the next agent's circle is seen.
    func testAWaitForALandingIsRecorded() async {
        rig.git.dirty = ["a.swift", "b.swift"]
        await rig.edit("a.swift", as: a)
        await rig.edit("b.swift", as: b)
        land(["a.swift", "x.swift"])
        let first = await wait("x.swift", as: b)
        XCTAssertEqual(first.status, "held")
        XCTAssertTrue(rig.service.isWaiting(b))
        let second = await wait("b.swift", as: a)
        XCTAssertEqual(second.status, "deadlock", "BlueLake waits for the landing, which waits for CopperDuck")
        XCTAssertTrue((second.text ?? "").contains("the branch fc/landing-11111111 is waiting to land until a.swift"), second.text ?? "")
    }

    /// The text must work for the agent that reads it: here one in a lane, whose hand lock in main is its
    /// own, or was made by the last agent on its task.
    func testTheAdviceForACircleWorks() async throws {
        for holder in [rig.agent("OldFox", task: "t3", lane: lane), c!] {
            _ = await rig.ask(Op.add, "a.swift", as: holder)
            let run = land(["a.swift", "b.swift"])
            let reply = await wait("b.swift", as: c)
            XCTAssertEqual(reply.status, "deadlock")
            XCTAssertFalse((reply.text ?? "").contains("Commit those files"), reply.text ?? "")
            let release = await rig.ask(Op.release, try file(after: "release", in: reply, from: laneRoot), as: c)
            XCTAssertEqual(release.status, "ok")
            XCTAssertEqual(release.locks.map(\.path), ["a.swift"])
            let again = await wait("b.swift", as: c)
            XCTAssertEqual(again.status, "held")
            rig.service.endHold(run: run, project: rig.project)
        }
        XCTAssertEqual(locks, [])
    }

    /// The new agent of a task may not know of the lock that its last one left in main.
    func testALockThatTheTasksLastAgentLeftInMainIsInACircle() async {
        rig.git.dirty = ["a.swift", "b.swift"]
        await rig.edit("a.swift", as: rig.agent("OldFox", task: "t3", lane: lane))
        await rig.edit(lane.root + "/b.swift", as: d)
        let other = await wait("a.swift", as: d)
        XCTAssertEqual(other.status, "held")
        let reply = await wait(lane.root + "/b.swift", as: c)
        XCTAssertEqual(reply.status, "deadlock")
        XCTAssertEqual(reply.text, "Waiting would never end: GreenElk is waiting for \(mainRoot)/a.swift, which you hold. Commit those files first, then wait again.")
    }

    /// A wait it has given up, in the other checkout, says nothing of what it waits for now.
    func testANewWaitReplacesTheOneInTheOtherCheckout() async {
        rig.git.dirty = ["a.swift", "b.swift", "m.swift"]
        await rig.edit("m.swift", as: c)
        await rig.edit("a.swift", as: a)
        await rig.edit(lane.root + "/b.swift", as: d)
        _ = await wait("a.swift", as: c)
        _ = await wait(lane.root + "/b.swift", as: c)
        let main = await wait("m.swift", as: a), branch = await wait("m.swift", as: d)
        XCTAssertEqual([main.status, branch.status], ["held", "deadlock"])
    }

    /// One wait for files in two checkouts waits in both.
    func testAWaitAcrossTwoCheckoutsIsJudgedInEach() async {
        rig.git.dirty = ["a.swift", "b.swift", "m.swift"]
        await rig.edit("m.swift", as: c)
        await rig.edit("a.swift", as: a)
        await rig.edit(lane.root + "/b.swift", as: d)
        let both = await wait("a.swift", lane.root + "/b.swift", as: c)
        XCTAssertEqual(both.status, "held")
        XCTAssertEqual(both.locks.map(\.agent).sorted(), ["CopperDuck", "GreenElk"])
        // BlueLake's b.swift is main's, which nobody waits for.
        await rig.edit("b.swift", as: b)
        let none = await wait("m.swift", as: b)
        XCTAssertEqual(none.status, "held")
        let main = await wait("m.swift", as: a), branch = await wait("m.swift", as: d)
        XCTAssertEqual(main.status, "deadlock", "RedFox waits for a.swift in main")
        XCTAssertEqual(branch.status, "deadlock", "and for b.swift in its lane")
        XCTAssertEqual(branch.locks.map(\.agent), ["GreenElk"])
        XCTAssertTrue((main.text ?? "").contains("RedFox is waiting for a.swift, which you hold"), main.text ?? "")
    }

    // MARK: What a landing asks

    func testWhoHoldsFilesIsAskedByLane() async {
        await rig.edit("a.swift", as: a)
        await rig.edit(inLane, as: c)
        XCTAssertEqual(rig.service.holders(of: ["a.swift", "b.swift"], lane: "main", project: rig.project)?.map(\.holder.agentName), ["CopperDuck"])
        XCTAssertEqual(rig.service.holders(of: ["a.swift"], lane: lane.lane, project: rig.project)?.map(\.holder.agentName), ["RedFox"])
        XCTAssertEqual(rig.service.holders(of: ["b.swift"], lane: "main", project: rig.project), [])
    }

    func testALandingTakesATokenAndKeepsItOnlyWhileItSaysSo() async {
        let landing = UUID()
        XCTAssertEqual(rig.service.take(token: "stack:web", forLanding: landing, project: rig.project), [])
        XCTAssertEqual(rig.service.take(token: "stack:web", forLanding: landing, project: rig.project), [], "asked again")
        XCTAssertEqual(rig.service.take(token: "stack:web", forLanding: UUID(), project: rig.project)?.map(\.holder.agentName), ["Flight Deck"])
        rig.landings = [landing]
        for _ in 0..<5 { rig.now += 3_601; await rig.service.sweep() }
        XCTAssertEqual(rig.service.held(project: rig.project).count, 1, "a test may take hours")
        rig.landings = []
        for _ in 0..<5 { rig.now += 60; await rig.service.sweep() }
        XCTAssertEqual(rig.service.held(project: rig.project).count, 0, "nobody else would give it back after a crash")
    }
}
