import FleetKit
import IntakeKit
import XCTest
@testable import FlightDeck

/// `git` as the lock service asks it: what is dirty, where the checkout is, which globs are exempt.
final class FakeGit: CommandRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var dirtyPaths: [String]? = []
    private var dirtyByRoot: [String: [String]] = [:]
    private var tops: [String: String] = [:]
    private var globs: [String] = []
    private var badPaths: Set<String> = []
    private var asked: [[String]] = []
    private var held = false
    private var holdsNext = false
    private var heldCalls: Set<Int> = []

    /// `git status` fails when it is asked about one of these.
    var unreadable: Set<String> {
        get { lock.withLock { badPaths } }
        set { lock.withLock { badPaths = newValue } }
    }
    /// Nil: `git status` fails.
    var dirty: [String]? {
        get { lock.withLock { dirtyPaths } }
        set { lock.withLock { dirtyPaths = newValue } }
    }
    var exempt: [String] {
        get { lock.withLock { globs } }
        set { lock.withLock { globs = newValue } }
    }
    /// While true, `git status` does not answer. What it then says was read when it was asked.
    var hangs: Bool {
        get { lock.withLock { held } }
        set { lock.withLock { held = newValue } }
    }
    var statusCount: Int { lock.withLock { asked.count } }
    /// What `git status` says in one checkout, whatever `dirty` says for the rest.
    func setDirty(_ paths: [String], in root: String) { lock.withLock { dirtyByRoot[CheckoutPath.real(root)!] = paths } }
    /// Has git find `folder` in the checkout at `top`, as it does when `folder` has no `.git` of its own.
    func setTop(_ top: String, of folder: String) { lock.withLock { tops[folder] = top } }
    /// The next `git status` alone does not answer until `releaseHeld`.
    func holdNext() { lock.withLock { holdsNext = true } }
    func releaseHeld() { lock.withLock { heldCalls = [] } }

    func run(executable: String, arguments: [String], cwd: URL, environment: [String: String],
             processGroup: Bool, onSpawn: (@Sendable (Int32) -> Void)?) async throws -> CommandResult {
        func answer(_ text: String?) -> CommandResult {
            CommandResult(stdout: Data((text ?? "").utf8), stderr: "", exitCode: text == nil ? 128 : 0)
        }
        if arguments.contains("rev-parse") {
            guard FileManager.default.fileExists(atPath: cwd.path) else { return answer(nil) }
            return answer(CheckoutPath.real(lock.withLock { tops[cwd.path] } ?? cwd.path).map { $0 + "\n" })
        }
        if arguments.contains("config") { return answer(exempt.map { $0 + "\0" }.joined()) }
        guard arguments.contains("status"), FileManager.default.fileExists(atPath: cwd.path) else { return answer(nil) }
        let (now, call) = lock.withLock { () -> ([String]?, Int) in
            asked.append(arguments)
            if holdsNext { heldCalls.insert(asked.count); holdsNext = false }
            return (dirtyByRoot[cwd.path] ?? dirtyPaths, asked.count)
        }
        while hangs || lock.withLock({ heldCalls.contains(call) }) { try await Task.sleep(nanoseconds: 2_000_000) }
        if arguments.contains(where: { $0.hasPrefix(":(") && unreadable.contains(String($0.drop { $0 != ")" }.dropFirst())) }) { return answer(nil) }
        return answer(now.map { $0.map { " M \($0)\0" }.joined() })
    }
}

@MainActor
final class LockRig {
    let base: URL
    /// The project: a real folder, so paths resolve as they do on disk. Behind a link (/var).
    var project: String { base.appendingPathComponent("repo").path }
    let git = FakeGit()
    var now = Date(timeIntervalSince1970: 1_790_000_000)
    var managed: [UUID: LockService.Managed] = [:]
    var tabs: [UUID: (name: String, project: String)] = [:]
    var working: Set<UUID> = []
    var enabled = true
    var landings: Set<UUID> = []
    /// The project's live branch lanes.
    var lanes: [LaneRoot] = []
    var closed: [String: Bool] = [:]
    var closedReads: [String] = []
    var onClosedRead: (() -> Void)?
    /// Tasks whose read never comes back.
    var hungTasks: Set<String> = []
    var readsRunning = 0
    var denied: [(session: UUID, block: GuardBlock)] = []
    var changes: [String] = []
    var log: [String] = []
    var service: LockService!

    init() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("lock-service-\(UUID().uuidString)")
        let repo = base.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
    }

    func remove() { service = nil; try? FileManager.default.removeItem(at: base) }

    /// Builds the service as a launch does, and waits until the project's checkout is known.
    func start(ready: Bool = true, git runner: CommandRunner? = nil) async {
        service = nil
        service = make(runner)
        if ready { await prime(project) }
    }

    /// Waits until a project's checkout is known.
    func prime(_ project: String) async {
        let probe = UUID()
        managed[probe] = .init(holder: LockHolder(session: probe, agentName: "Probe", task: nil, lane: "main"), project: project)
        _ = await service.handle(.init(op: WireLockRequest.Op.edit, paths: []), caller: .session(probe))
        managed[probe] = nil
        await service.settle()
    }

    func make(_ runner: CommandRunner? = nil) -> LockService {
        let inputs = LockService.Inputs(
            managed: { [unowned self] in self.managed[$0] },
            tab: { [unowned self] in self.tabs[$0] },
            working: { [unowned self] in self.working.contains($0) },
            isEnabled: { [unowned self] _ in self.enabled },
            lanes: { [unowned self] in $0 == FlywheelObserveService.key(self.project) ? self.lanes : [] },
            taskClosed: { [unowned self] task, _ in
                self.closedReads.append(task)
                self.readsRunning += 1
                defer { self.readsRunning -= 1 }
                self.onClosedRead?()
                // Deaf to cancellation, until the test ends it.
                let end = Date() + 15
                while self.hungTasks.contains(task), Date() < end { await withCheckedContinuation { c in DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { c.resume() } } }
                return self.closed[task]
            },
            denied: { [unowned self] in self.denied.append(($0, $1)) },
            isLanding: { [unowned self] in self.landings.contains($0) })
        let service = LockService(inputs: inputs, store: LockStore(root: base.appendingPathComponent("state")),
                                  git: CheckoutGit(runner: runner ?? git), clock: nil, now: { [unowned self] in self.now })
        service.onChange = { [unowned self] in self.changes.append($0) }
        service.log = { [unowned self] in self.log.append($0) }
        return service
    }

    /// A swarm agent with a tab and a task.
    func agent(_ name: String, task: String, in other: String? = nil, lane: LaneRoot? = nil) -> UUID {
        let id = UUID()
        managed[id] = .init(holder: LockHolder(session: id, agentName: name, task: task, lane: lane?.lane ?? "main"),
                            project: other ?? project, root: lane?.root)
        tabs[id] = (name, other ?? project)
        working.insert(id)
        return id
    }

    /// Another project, in a checkout of its own, with an agent that holds `paths`.
    func otherProject(_ paths: String..., agent name: String = "GreenElk", task: String = "o1") async throws -> (path: String, agent: UUID) {
        let path = base.appendingPathComponent("other").path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        await prime(path)
        let id = agent(name, task: task, in: path)
        _ = await ask(WireLockRequest.Op.add, paths.map { $0.contains(":") ? $0 : path + "/" + $0 }, as: .session(id))
        return (path, id)
    }

    /// A live branch lane with a folder of its own, where the project's worktrees go.
    func lane(_ name: String, at folder: String? = nil, ready: Bool = true) async throws -> LaneRoot {
        let lane = LaneRoot(lane: "fc/" + name, root: folder ?? base.appendingPathComponent("repo.fc/" + name).path)
        try FileManager.default.createDirectory(atPath: lane.root, withIntermediateDirectories: true)
        lanes.append(lane)
        if ready {
            service.prepare(project: project, root: lane.root)
            await service.settle()
        }
        return lane
    }

    /// A tab Flight Control does not manage.
    func tab(_ name: String) -> UUID {
        let id = UUID()
        tabs[id] = (name, project)
        return id
    }

    func ask(_ op: String, _ paths: [String], as caller: ControlCaller, shared: Bool? = nil, all: Bool? = nil) async -> WireLockReply {
        let full = paths.map { $0.hasPrefix("/") || $0.contains(":") ? $0 : project + "/" + $0 }
        return await service.handle(.init(op: op, paths: full, shared: shared, all: all), caller: caller)
    }
    func ask(_ op: String, _ paths: String..., as session: UUID) async -> WireLockReply {
        await ask(op, paths, as: .session(session))
    }
    @discardableResult
    func edit(_ paths: String..., as session: UUID) async -> WireLockReply {
        await ask(WireLockRequest.Op.edit, paths, as: .session(session))
    }
    func commit(_ paths: String..., as caller: ControlCaller, checkout: String? = nil) async -> WireLockReply {
        await service.handle(.init(op: WireLockRequest.Op.check, paths: paths, checkout: checkout ?? project), caller: caller)
    }
    /// Advances the clock by `seconds` in the app's own 20 s sweeps.
    func sweeps(for seconds: Int) async {
        for _ in 0..<(seconds / 20) { now += 20; await service.sweep() }
    }
    var held: [String] { service.held(project: project).map { "\($0.pattern) \($0.holder)" }.sorted() }

    func waitUntil(_ what: String, _ done: () -> Bool) async {
        for _ in 0..<2000 {
            if done() { return }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTFail("never happened: \(what)")
    }
}

@MainActor
final class LockServiceTests: XCTestCase {
    private typealias Op = WireLockRequest.Op
    private var rig: LockRig!
    private var a: UUID!
    private var b: UUID!

    override func setUp() async throws {
        rig = try LockRig()
        a = rig.agent("CopperDuck", task: "t1")
        b = rig.agent("BlueLake", task: "t2")
        await rig.start()
    }
    override func tearDown() async throws {
        rig.hungTasks = []
        rig.git.hangs = false
        rig.git.releaseHeld()
        await rig.waitUntil("every task read ends") { rig.readsRunning == 0 }
        await rig.service?.settle()
        rig.remove()
        rig = nil
    }

    // MARK: Who waits

    /// The agents the table says wait for `path`.
    private func waiters(_ path: String) -> [String]? { rig.service.held(project: rig.project).first { $0.pattern == path }?.waiters }

    private func refuse() async {
        await rig.edit("a.swift", as: a)
        rig.now += 1
        let refused = await rig.edit("a.swift", as: b)
        XCTAssertEqual(refused.status, "held")
    }

    func testARefusedAgentWaitsUntilTheFileIsFreed() async {
        await rig.edit("a.swift", as: a)
        XCTAssertEqual(waiters("a.swift"), [])
        XCTAssertFalse(rig.service.hasWaiters(project: rig.project))
        await rig.edit("a.swift", as: b)
        XCTAssertEqual(waiters("a.swift"), ["BlueLake"])
        XCTAssertTrue(rig.service.hasWaiters(project: rig.project))
        _ = await rig.ask(Op.release, "a.swift", as: a)
        XCTAssertNil(waiters("a.swift"))
        XCTAssertFalse(rig.service.hasWaiters(project: rig.project), "nothing to look at any more")
        rig.now += 1
        await rig.edit("a.swift", as: a)
        XCTAssertEqual(waiters("a.swift"), [], "the lock that refused it is gone; this one has not")
    }

    func testARefusedAgentThatGetsTheFileWaitsNoMore() async {
        await refuse()
        _ = await rig.ask(Op.release, "a.swift", as: a)
        await rig.edit("a.swift", as: b)
        XCTAssertEqual(rig.held, ["a.swift BlueLake"])
        XCTAssertEqual(waiters("a.swift"), [])
    }

    func testARefusedAgentThatEditsAnotherFileHasMovedOn() async {
        await refuse()
        await rig.edit("package-lock.json", as: b)
        await rig.edit(rig.base.path + "/notes.txt", as: b)
        XCTAssertEqual(waiters("a.swift"), ["BlueLake"], "files that are never locked say nothing")
        await rig.edit("b.swift", as: b)
        XCTAssertEqual(waiters("a.swift"), [])
        XCTAssertFalse(rig.service.hasWaiters(project: rig.project))
    }

    func testARefusedAgentWithAnotherTaskOrNoneHasMovedOn() async {
        await refuse()
        rig.managed[b]!.holder.task = "t9"
        XCTAssertEqual(waiters("a.swift"), [])
        rig.managed[b]!.holder.task = "t2"
        await rig.edit("a.swift", as: b)
        XCTAssertEqual(waiters("a.swift"), ["BlueLake"])
        rig.managed[b] = nil
        XCTAssertEqual(waiters("a.swift"), [])
        XCTAssertFalse(rig.service.hasWaiters(project: rig.project))
    }

    func testARefusedAgentGivesUpAfterTenMinutesUnlessItAsksAgain() async {
        rig.git.dirty = ["a.swift"]
        await refuse()
        rig.now += 599
        XCTAssertEqual(waiters("a.swift"), ["BlueLake"])
        await rig.edit("a.swift", as: b)
        rig.now += 600
        XCTAssertEqual(waiters("a.swift"), ["BlueLake"])
        rig.now += 1
        XCTAssertEqual(waiters("a.swift"), [])
        XCTAssertFalse(rig.service.hasWaiters(project: rig.project))
    }

    /// Each `lock wait` poll renews it, so the pause between one wait and the next is not "gave up".
    func testAnAgentInLockWaitWaitsUntilTenMinutesAfterItStopsAsking() async {
        rig.git.dirty = ["a.swift"]
        await rig.edit("a.swift", as: a)
        for _ in 0..<400 { _ = await rig.ask(Op.wait, "a.swift", as: b); rig.now += 2 }
        XCTAssertEqual(waiters("a.swift"), ["BlueLake"])
        rig.now += 598
        XCTAssertEqual(waiters("a.swift"), ["BlueLake"])
        XCTAssertTrue(rig.service.hasWaiters(project: rig.project))
        rig.now += 1
        XCTAssertEqual(waiters("a.swift"), [])
        XCTAssertFalse(rig.service.hasWaiters(project: rig.project))
    }

    func testAWaitForSeveralFilesWaitsForTheOneThatIsHeld() async {
        rig.git.dirty = ["a.swift"]
        await rig.edit("a.swift", as: a)
        _ = await rig.ask(Op.wait, "free.swift", "a.swift", as: b)
        XCTAssertEqual(waiters("a.swift"), ["BlueLake"])
        XCTAssertEqual(rig.denied.last?.block.file, "a.swift")
        XCTAssertEqual(rig.denied.last?.block.message, "Flight Deck: a.swift is being edited by CopperDuck (task t1), who has not committed it yet.")
    }

    func testARefusedCommitIsARefusal() async {
        rig.git.dirty = ["a.swift", "b.swift"]
        await rig.edit("a.swift", as: a)
        let refused = await rig.commit("b.swift", "a.swift", as: .session(b))
        XCTAssertEqual(refused.status, "held")
        XCTAssertEqual(waiters("a.swift"), ["BlueLake"])
        XCTAssertEqual(rig.denied.map(\.session), [b])
        XCTAssertEqual(rig.denied.first?.block, GuardBlock(file: "a.swift", pattern: "a.swift", holder: "CopperDuck",
                                                          message: "Flight Deck refused this commit: a.swift is being edited by CopperDuck (task t1)."))
        _ = await rig.commit("b.swift", as: .session(b))
        XCTAssertEqual(waiters("a.swift"), [], "`git add -A` was a mistake: it commits its own files, and waits for nothing")
        XCTAssertFalse(rig.service.hasWaiters(project: rig.project))
        let byHand = rig.tab("Hand")
        _ = await rig.commit("a.swift", as: .session(byHand))
        _ = await rig.commit("a.swift", as: .human)
        XCTAssertEqual(rig.denied.count, 1, "an unmanaged commit is never refused")
    }

    /// It wanted those files, so committing others does not end that.
    func testACommitOfOtherFilesDoesNotEndARefusedEditOrWait() async {
        rig.git.dirty = ["a.swift", "b.swift"]
        await rig.edit("a.swift", as: a)
        for op in [Op.edit, Op.wait] {
            _ = await rig.ask(op, "a.swift", as: b)
            _ = await rig.commit("b.swift", as: .session(b))
            XCTAssertEqual(waiters("a.swift"), ["BlueLake"], op)
            // Refused a commit of it, then an edit: now it does want it.
            rig.service.releaseAll(session: b, reason: "test")
            _ = await rig.commit("a.swift", as: .session(b))
            _ = await rig.ask(op, "a.swift", as: b)
            _ = await rig.commit("b.swift", as: .session(b))
            XCTAssertEqual(waiters("a.swift"), ["BlueLake"], op)
            rig.service.releaseAll(session: b, reason: "test")
            XCTAssertEqual(waiters("a.swift"), [])
        }
    }

    /// Refused an edit, then a `git add -A` that takes in more of the same agent's files.
    func testARefusedCommitDoesNotForgetTheEditRefusedBeforeIt() async {
        rig.git.dirty = ["a.swift", "b.swift", "c.swift"]
        await rig.edit("c.swift", as: a)
        await rig.edit("a.swift", as: a)
        await rig.edit("a.swift", as: b)
        _ = await rig.commit("a.swift", "b.swift", "c.swift", as: .session(b))
        XCTAssertEqual(waiters("a.swift"), ["BlueLake"])
        XCTAssertEqual(waiters("c.swift"), ["BlueLake"])
        _ = await rig.commit("b.swift", as: .session(b))
        XCTAssertEqual(waiters("a.swift"), ["BlueLake"], "it was refused this one for itself")
        XCTAssertEqual(waiters("c.swift"), [])
        await rig.edit("d.swift", as: b)
        XCTAssertEqual(waiters("a.swift"), [], "moved on")
    }

    /// One instant, so only the check can be what ended it: the new lock is as old as the refusal.
    func testACommitThatIsAllowedEndsTheRefusedEditOfItsFiles() async {
        await rig.edit("a.swift", as: a)
        await rig.edit("a.swift", as: b)
        _ = await rig.ask(Op.release, "a.swift", as: a)
        let allowed = await rig.commit("a.swift", as: .session(b))
        XCTAssertEqual(allowed.status, "ok")
        await rig.edit("a.swift", as: a)
        XCTAssertEqual(waiters("a.swift"), [])
    }

    func testAWaiterIsOnlyInItsOwnProject() async throws {
        let other = try await rig.otherProject("a.swift")
        await refuse()
        XCTAssertEqual(rig.service.held(project: other.path).map(\.waiters), [[]])
        XCTAssertFalse(rig.service.hasWaiters(project: other.path))
    }

    // MARK: Edits

    func testAFreeFileIsTakenAndASecondAgentIsDenied() async {
        rig.git.dirty = ["a.swift"]
        let first = await rig.edit("a.swift", as: a)
        XCTAssertEqual(first.status, "ok")
        XCTAssertEqual(rig.held, ["a.swift CopperDuck"])
        XCTAssertEqual(rig.changes, [FlywheelObserveService.key(rig.project)])

        let second = await rig.edit("b.swift", "a.swift", as: b)
        XCTAssertEqual(second.status, "held")
        let entry = LockEntry(resource: "a.swift", mode: .exclusive, holder: rig.managed[a]!.holder, since: rig.now,
                              touchedAt: rig.now, sawDirty: true, byHand: false)
        XCTAssertEqual(second.text, LockText.denied(entry))
        XCTAssertTrue((second.text ?? "").contains("CopperDuck (task t1)"))
        XCTAssertEqual(second.locks.map(\.path), ["a.swift"])
        XCTAssertEqual(second.locks.map(\.session), [a])
        XCTAssertEqual(rig.denied.map(\.session), [b])
        XCTAssertEqual(rig.denied.first?.block.file, "a.swift")
        XCTAssertEqual(rig.denied.first?.block.holder, "CopperDuck")
        XCTAssertEqual(rig.log.filter { $0.contains("denied") && $0.contains("a.swift") }.count, 1)
        XCTAssertEqual(rig.held, ["a.swift CopperDuck"], "an edit of two files takes both or neither")
    }

    func testARepeatEditIsNotAChange() async {
        await rig.edit("a.swift", as: a)
        rig.now += 5
        await rig.edit("a.swift", as: a)
        XCTAssertEqual(rig.changes.count, 1)
    }

    /// The free path asks nobody: not git, which hangs here, and not the task store.
    func testAFreeFileIsTakenWhileGitHangs() async {
        rig.git.hangs = true
        let reply = await rig.edit("a.swift", as: a)
        XCTAssertEqual(reply.status, "ok")
        XCTAssertEqual(rig.git.statusCount, 0)
        rig.git.hangs = false
    }

    func testADeniedEditIsGrantedOnceTheHolderCommits() async {
        await rig.edit("a.swift", as: a)
        rig.git.dirty = ["a.swift"]
        let denied = await rig.edit("a.swift", as: b)
        XCTAssertEqual(denied.status, "held")
        rig.git.dirty = []
        rig.now += 1
        let first = await rig.edit("a.swift", as: b)
        XCTAssertEqual(first.status, "held", "one clean reading may be a stash")
        rig.now += 5
        let granted = await rig.edit("a.swift", as: b)
        XCTAssertEqual(granted.status, "ok")
        XCTAssertEqual(rig.held, ["a.swift BlueLake"])
    }

    /// The pre-edit hook runs before the file changes: clean and new is not "committed".
    func testANewLocksCleanFileIsNotFreedUntilTwoMinutesAfterTheLastEdit() async {
        await rig.edit("a.swift", as: a)
        rig.now += 60
        await rig.edit("a.swift", as: a)
        rig.now += 119
        let early = await rig.edit("a.swift", as: b)
        XCTAssertEqual(early.status, "held")
        rig.now += 5
        let late = await rig.edit("a.swift", as: b)
        XCTAssertEqual(late.status, "ok")
    }

    /// Checking one path must not touch the state of the others: they were not asked about.
    func testADenialSettlesOnlyThePathItAskedAbout() async {
        await rig.edit("a.swift", "c.swift", as: a)
        rig.git.dirty = ["a.swift"]
        _ = await rig.edit("a.swift", as: b)                  // marks a.swift seen dirty, says nothing of c.swift
        rig.git.dirty = []
        await rig.service.sweep()
        rig.now += 5
        await rig.service.sweep()
        XCTAssertEqual(rig.held, ["c.swift CopperDuck"], "a.swift was committed; c.swift's edit has not landed yet")
    }

    func testTheSameTasksNewAgentTakesOver() async {
        await rig.edit("a.swift", as: a)
        let next = rig.agent("RedFox", task: "t1")
        let reply = await rig.edit("a.swift", as: next)
        XCTAssertEqual(reply.status, "ok")
        XCTAssertEqual(rig.held, ["a.swift RedFox"])
        XCTAssertEqual(rig.changes.count, 2)
    }

    // MARK: Who is never denied

    func testAHandRunTabIsNeverDenied() async {
        await rig.edit("a.swift", as: a)
        let hand = rig.tab("Hand")
        let edit = await rig.edit("a.swift", as: hand)
        let wait = await rig.ask(Op.wait, "a.swift", as: hand)
        XCTAssertEqual([edit.status, wait.status], ["unmanaged", "unmanaged"])
        XCTAssertEqual(rig.held, ["a.swift CopperDuck"])
        XCTAssertTrue(rig.denied.isEmpty)
    }

    /// An agent whose task was taken back, or handed on: refused like any other, and it takes no lock,
    /// by hand included.
    func testAManagedCallerWithNoTaskIsRefusedAndTakesNothing() async {
        await rig.edit("a.swift", as: a)
        rig.git.dirty = ["a.swift", "own.swift"]
        let former = rig.agent("OldFox", task: "t9")
        await rig.edit("own.swift", as: former)
        _ = await rig.ask(Op.add, "stack:old", as: former)
        rig.managed[former]?.holder.task = nil
        let held = ["a.swift CopperDuck", "own.swift OldFox", "stack:old OldFox"]
        XCTAssertEqual(rig.held, held)

        let edit = await rig.edit("a.swift", as: former)
        let check = await rig.commit("a.swift", as: .session(former))
        XCTAssertEqual([edit.status, check.status], ["held", "held"])
        XCTAssertEqual(rig.denied.map(\.session), [former, former])
        let freeEdit = await rig.edit("b.swift", as: former)
        let freeCheck = await rig.commit("b.swift", as: .session(former))
        XCTAssertEqual([freeEdit.status, freeCheck.status], ["ok", "ok"])
        for (op, path) in [(Op.add, "b.swift"), (Op.add, "stack:db"), (Op.add, "a.swift"), (Op.wait, "b.swift"), (Op.wait, "a.swift")] {
            let reply = await rig.ask(op, path, as: former)
            XCTAssertEqual(reply, WireLockReply(status: "unmanaged", text: LockText.noTask), "\(op) \(path)")
        }
        XCTAssertEqual(rig.held, held)

        let others = await rig.ask(Op.release, "a.swift", as: former)
        XCTAssertEqual(others.status, "held")
        let own = await rig.ask(Op.release, "stack:old", as: former)
        XCTAssertEqual(own.locks.map(\.path), ["stack:old"])
        XCTAssertEqual(rig.held, ["a.swift CopperDuck", "own.swift OldFox"])
    }

    /// Its claim is over, so what it still holds goes as a hand-run tab's does.
    func testAManagedCallerWithNoTaskLosesItsLocksAfterAnHourNotWorking() async {
        let former = rig.agent("OldFox", task: "t9")
        _ = await rig.ask(Op.add, "c.swift", as: former)
        rig.managed[former]?.holder.task = nil
        rig.working.remove(former)
        rig.closed["t9"] = false
        await rig.sweeps(for: 3600)
        XCTAssertEqual(rig.held, ["c.swift OldFox"])
        await rig.sweeps(for: 40)
        XCTAssertEqual(rig.held, [])
    }

    func testAnInvalidCallerIsNeverDenied() async {
        await rig.edit("a.swift", as: a)
        for caller in [ControlCaller.invalid, .human, .intakeRunner(UUID()), .session(UUID())] {
            let edit = await rig.ask(Op.edit, ["a.swift"], as: caller)
            let check = await rig.commit("a.swift", as: caller)
            let wait = await rig.ask(Op.wait, ["a.swift"], as: caller)
            XCTAssertEqual([edit.status, check.status, wait.status], ["unmanaged", "ok", "unmanaged"], "\(caller)")
        }
    }

    func testFlightControlOffLocksNothing() async {
        await rig.edit("a.swift", as: a)
        rig.enabled = false
        let edit = await rig.edit("a.swift", as: b)
        let check = await rig.commit("a.swift", as: .session(b))
        XCTAssertEqual([edit.status, check.status], ["unmanaged", "unmanaged"])
    }

    func testASecondAppInstanceLocksNothing() async {
        await rig.edit("a.swift", as: a)
        let second = rig.make()
        for op in [Op.edit, Op.check, Op.wait, Op.add, Op.release, Op.list, Op.why] {
            let reply = await second.handle(.init(op: op, paths: [rig.project + "/a.swift"]), caller: .session(b))
            XCTAssertEqual(reply.status, "unmanaged", op)
        }
        await second.settle()
        await second.sweep()
        XCTAssertEqual(second.held(project: rig.project), [])
        XCTAssertEqual(rig.held, ["a.swift CopperDuck"])

        // An app swap: the old instance quits, and the new one reads what it saved.
        await rig.service.settle()
        rig.service = nil
        rig.now += 20
        XCTAssertEqual(second.held(project: rig.project).map(\.holder), ["CopperDuck"])
    }

    func testAnUnknownCheckoutLocksNothingAndIsReadOnce() async {
        await rig.start(ready: false)
        let first = await rig.edit("a.swift", as: a)
        XCTAssertEqual(first.status, "unmanaged")
        await rig.service.settle()
        let second = await rig.edit("a.swift", as: a)
        XCTAssertEqual(second.status, "ok")
    }

    func testAnUnknownOpChangesNothing() async {
        let reply = await rig.ask("teleport", "a.swift", as: a)
        XCTAssertEqual(reply.status, "unmanaged")
        XCTAssertEqual(rig.held, [])
    }

    // MARK: Which files

    func testExemptFilesAreNeverLocked() async {
        rig.git.exempt = ["Generated/**"]
        await rig.start()
        let reply = await rig.edit(".beads/issues.jsonl", "web/package-lock.json", "Generated/deep/A.swift", as: a)
        XCTAssertEqual(reply.status, "ok")
        XCTAssertEqual(rig.held, [])
        let other = await rig.edit("Generated/deep/A.swift", as: b)
        let add = await rig.ask(Op.add, "Generated/deep/A.swift", as: b)
        XCTAssertEqual([other.status, add.status], ["ok", "ok"])
        XCTAssertEqual(rig.held, [])
    }

    func testAnExemptGlobAddedLaterIsReadByTheSweep() async {
        await rig.edit("gen/a.swift", as: a)
        rig.git.dirty = ["gen/a.swift"]
        rig.git.exempt = ["gen/**"]
        await rig.service.sweep()
        let edit = await rig.edit("gen/a.swift", as: b)
        let check = await rig.commit("gen/a.swift", as: .session(b))
        XCTAssertEqual([edit.status, check.status], ["ok", "ok"])
    }

    /// In no lane's checkout. The landing worktree is none.
    func testAFileOutsideTheCheckoutIsNeverLocked() async throws {
        _ = try await rig.lane("x")
        let nested = rig.project + "/vendor/lib"
        try FileManager.default.createDirectory(atPath: nested + "/.git", withIntermediateDirectories: true)
        for path in ["/tmp/a.swift", rig.base.path + "/repo-other/a.swift", rig.base.path + "/repo.fc/_landing/a.swift",
                     rig.base.path + "/repo.fc/x-other/a.swift", rig.base.path + "/repo.fc/x/.git/config", nested + "/a.c", rig.project + "/.git/config", "a.swift", ""] {
            let reply = await rig.service.handle(.init(op: Op.edit, paths: [path]), caller: .session(a))
            XCTAssertEqual(reply.status, "ok", path)
        }
        XCTAssertEqual(rig.held, [])
    }

    func testOneFileIsOneLockHoweverItIsSpelled() async throws {
        let real = try XCTUnwrap(CheckoutPath.real(rig.project))
        XCTAssertNotEqual(real, rig.project, "the project is behind a link")
        let link = rig.base.appendingPathComponent("link").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: rig.project)
        await rig.edit("New \n file.swift", as: a)            // not on disk yet
        var spellings = [real + "/New \n file.swift", link + "/New \n file.swift", rig.project + "/./x/../New \n file.swift"]
        if CheckoutPath.ignoresCase(real) { spellings.append(rig.project + "/new \n FILE.swift") }
        for path in spellings {
            let reply = await rig.ask(Op.edit, path, as: b)
            XCTAssertEqual(reply.status, "held", path)
        }
        XCTAssertEqual(rig.held, ["New \n file.swift CopperDuck"])
        let commit = await rig.commit("New \n file.swift", as: .session(b), checkout: link)
        XCTAssertEqual(commit.status, "held")
    }

    // MARK: Re-entrancy: the table changes while git is asked

    /// Runs `during` while `b`'s edit of a.swift waits on git, then lets git answer.
    private func whileGitIsAsked(_ during: () async -> Void) async -> WireLockReply {
        rig.git.hangs = true
        let asked = rig.git.statusCount
        let rig = rig!, b = b!
        let reply = Task { await rig.edit("a.swift", as: b) }
        await rig.waitUntil("git is asked") { rig.git.statusCount > asked }
        rig.now += 1
        await during()
        rig.git.hangs = false
        return await reply.value
    }

    /// `a` committed a.swift and one clean reading saw it: the next one frees it.
    private func oneReadingFromFree() async {
        await rig.edit("a.swift", as: a)
        rig.git.dirty = ["a.swift"]
        await rig.service.sweep()
        rig.git.dirty = []
        await rig.sweeps(for: 20)
        rig.now += 5
        XCTAssertEqual(rig.held, ["a.swift CopperDuck"])
    }

    func testTheNextReadingWouldHaveFreedIt() async {
        await oneReadingFromFree()
        let reply = await whileGitIsAsked {}
        XCTAssertEqual(reply.status, "ok", "or the tests below prove nothing")
    }

    /// X reads clean before the write, Y reads dirty after it, and then X's answer arrives.
    func testAnAnswerOlderThanOneAlreadyAppliedIsDropped() async { await olderAnswer(seenDirtyFirst: false) }

    /// The same when Y changes nothing the table could notice: it was seen dirty already.
    func testAnOlderAnswerIsDroppedWhenTheNewerOneChangedNothing() async { await olderAnswer(seenDirtyFirst: true) }

    private func olderAnswer(seenDirtyFirst: Bool) async {
        await rig.edit("a.swift", as: a)
        if seenDirtyFirst {
            rig.git.dirty = ["a.swift"]
            await rig.service.sweep()
            rig.git.dirty = []
        }
        rig.now += 1
        rig.git.holdNext()
        let asked = rig.git.statusCount, rig = rig!, b = b!
        let x = Task { await rig.edit("a.swift", as: b) }
        await rig.waitUntil("X is asked") { rig.git.statusCount > asked }
        rig.git.dirty = ["a.swift"]
        rig.now += 1
        await rig.service.sweep()                             // Y
        rig.git.releaseHeld()
        let reply = await x.value
        XCTAssertEqual(reply.status, "held")
        XCTAssertEqual(rig.held, ["a.swift CopperDuck"])
        // Nor was X the first of the two clean readings: these are.
        rig.git.dirty = []
        rig.now += 6
        await rig.service.sweep()
        XCTAssertEqual(rig.held, ["a.swift CopperDuck"])
        rig.now += 5
        await rig.service.sweep()
        XCTAssertEqual(rig.held, [])
    }

    func testALockEditedAgainWhileGitAnsweredIsNotFreed() async {
        await oneReadingFromFree()
        let reply = await whileGitIsAsked { await rig.edit("a.swift", as: a) }
        XCTAssertEqual(reply.status, "held", "git's answer is from before the new edit")
        XCTAssertEqual(rig.held, ["a.swift CopperDuck"])
    }

    func testALockTakenByAnotherWhileGitAnsweredIsNotFreed() async {
        await oneReadingFromFree()
        let c = rig.agent("RedFox", task: "t3")
        let reply = await whileGitIsAsked {
            rig.service.releaseAll(session: a, reason: "test")
            await rig.edit("a.swift", as: c)
        }
        XCTAssertEqual(reply.status, "held")
        XCTAssertTrue((reply.text ?? "").contains("RedFox"), "names who holds it now")
        XCTAssertEqual(rig.held, ["a.swift RedFox"])
    }

    func testALockMovedWhileGitAnsweredIsNotFreed() async {
        await oneReadingFromFree()
        let c = rig.agent("RedFox", task: "t3")
        let reply = await whileGitIsAsked {
            rig.service.carry(from: a, to: rig.managed[c]!.holder)
            rig.git.dirty = ["a.swift"]                       // the first answer, "clean", is now out of date
        }
        XCTAssertEqual(reply.status, "held")
        XCTAssertEqual(rig.held, ["a.swift RedFox"])
    }

    func testALockReleasedWhileGitAnsweredDeniesNobody() async {
        await rig.edit("a.swift", as: a)
        rig.git.dirty = ["a.swift"]
        let reply = await whileGitIsAsked { rig.service.releaseAll(session: a, reason: "test") }
        XCTAssertEqual(reply.status, "ok")
        XCTAssertEqual(rig.held, ["a.swift BlueLake"])
        XCTAssertTrue(rig.denied.isEmpty)
    }

    func testACallerThatLostItsTaskWhileGitAnsweredIsNotDenied() async {
        await rig.edit("a.swift", as: a)
        rig.git.dirty = ["a.swift"]
        let reply = await whileGitIsAsked { rig.managed[b] = nil }
        XCTAssertEqual(reply.status, "unmanaged")
        XCTAssertTrue(rig.denied.isEmpty)
    }

    func testTwoAgentsAskingForACommittedFileGetItOnce() async {
        await oneReadingFromFree()
        let c = rig.agent("RedFox", task: "t3")
        rig.git.hangs = true
        let asked = rig.git.statusCount, rig = rig!, b = b!
        let one = Task { await rig.edit("a.swift", as: b) }, two = Task { await rig.edit("a.swift", as: c) }
        await rig.waitUntil("both ask git") { rig.git.statusCount >= asked + 2 }
        rig.git.hangs = false
        let statuses = await [one.value.status, two.value.status].sorted()
        XCTAssertEqual(statuses, ["held", "ok"])
        XCTAssertEqual(rig.held.count, 1)
    }

    func testAHungGitDeniesAfterOneSecondAndStopsNobodyElse() async {
        await oneReadingFromFree()
        rig.git.hangs = true
        let asked = rig.git.statusCount, began = Date()
        let rig = rig!, b = b!
        let denied = Task { await rig.edit("a.swift", as: b) }
        await rig.waitUntil("git is asked") { rig.git.statusCount > asked }
        let free = await rig.edit("other.swift", as: b)
        XCTAssertEqual(free.status, "ok")
        XCTAssertLessThan(Date().timeIntervalSince(began), 0.9, "a free file does not wait for the check")
        let reply = await denied.value
        XCTAssertEqual(reply.status, "held")
        XCTAssertLessThan(Date().timeIntervalSince(began), 1.8, "the edit hook gives up at 2 s")
        rig.git.hangs = false
    }

    // MARK: Freeing

    func testACommitFreesTheLockOnTheSecondCleanSweep() async {
        await rig.edit("a.swift", "c.swift", as: a)
        rig.git.dirty = ["a.swift", "c.swift"]
        await rig.sweeps(for: 20)
        XCTAssertEqual(rig.held.count, 2)
        rig.git.dirty = ["c.swift"]
        await rig.sweeps(for: 20)
        XCTAssertEqual(rig.held.count, 2)
        await rig.sweeps(for: 20)
        XCTAssertEqual(rig.held, ["c.swift CopperDuck"])
        XCTAssertEqual(rig.changes.count, 2, "one change when taken, one when freed")
    }

    /// Dirty for someone else's reason is still dirty: the lock stays until the file is clean.
    func testAFileThatWasAlreadyDirtyStaysLockedWhileItIs() async {
        rig.git.dirty = ["a.swift"]
        await rig.edit("a.swift", as: a)
        await rig.sweeps(for: 400)
        XCTAssertEqual(rig.held, ["a.swift CopperDuck"])
    }

    func testACommitMadeWhileTheAppWasDownIsFreed() async {
        await rig.edit("a.swift", as: a)
        rig.git.dirty = ["a.swift"]
        await rig.sweeps(for: 20)
        await rig.service.settle()
        rig.git.dirty = []
        await rig.start(ready: false)
        XCTAssertEqual(rig.held, ["a.swift CopperDuck"])
        await rig.service.sweep()
        await rig.sweeps(for: 20)
        XCTAssertEqual(rig.held, [])
    }

    func testAnUnreadableGitFreesNothing() async {
        await rig.edit("a.swift", as: a)
        rig.git.dirty = ["a.swift"]
        await rig.sweeps(for: 20)
        rig.git.dirty = nil
        await rig.sweeps(for: 600)
        XCTAssertEqual(rig.held, ["a.swift CopperDuck"])
        // Only the one held file is refused; every other file is free.
        let same = await rig.edit("a.swift", as: b), other = await rig.edit("b.swift", as: b)
        XCTAssertEqual([same.status, other.status], ["held", "ok"])
        // And a lock still ends with its task or its tab.
        rig.service.releaseAll(session: a, reason: "test")
        let after = await rig.edit("a.swift", as: b)
        XCTAssertEqual(after.status, "ok")
    }

    /// Such as a file whose Git LFS filter cannot run.
    func testOnePathGitCannotReadHoldsNoOther() async {
        rig.git.dirty = ["a.swift", "b.swift", "lfs.bin"]
        await rig.edit("a.swift", "b.swift", "lfs.bin", as: a)
        await rig.sweeps(for: 20)
        rig.git.unreadable = ["lfs.bin"]
        rig.git.dirty = ["b.swift"]
        rig.log = []
        await rig.sweeps(for: 40)
        XCTAssertEqual(rig.held, ["b.swift CopperDuck", "lfs.bin CopperDuck"], "what could not be read is not clean")
        XCTAssertEqual(rig.log.filter { $0.contains("could not read git status") }.count, 2, "once a sweep")
        rig.git.unreadable = []
        rig.git.dirty = []
        await rig.sweeps(for: 40)
        XCTAssertEqual(rig.held, [])
    }

    /// A read that failed is not "dirty" either: that would free a new lock before its first edit is made.
    func testAPathGitCannotReadWasNotSeenDirty() async {
        rig.git.unreadable = ["lfs.bin"]
        await rig.edit("a.swift", "lfs.bin", as: a)
        await rig.sweeps(for: 20)
        rig.git.unreadable = []
        await rig.sweeps(for: 40)
        XCTAssertEqual(rig.held, ["a.swift CopperDuck", "lfs.bin CopperDuck"])
    }

    func testTheHoldersTabIsAskedOnlyWhileItIsOpen() async {
        rig.git.dirty = ["a.swift"]
        let mine = rig.tab("session 5")
        await rig.edit("a.swift", as: a)
        _ = await rig.ask(Op.add, "hand.swift", as: mine)
        func texts() async -> [String] {
            [await rig.edit("a.swift", as: b), await rig.commit("a.swift", as: .session(b)), await rig.ask(Op.wait, "a.swift", as: b),
             await rig.ask(Op.release, "a.swift", as: b), await rig.ask(Op.add, "hand.swift", as: b)].map { $0.text ?? "" }
        }
        let ids = [a, a, a, a, mine].map { $0!.uuidString.lowercased() }
        for (text, id) in zip(await texts(), ids) { XCTAssertTrue(text.contains("flightdeck peer send '\(id)' '<your message>'"), text) }
        rig.tabs[a] = nil
        rig.tabs[mine] = nil
        for text in await texts() {
            XCTAssertFalse(text.contains("peer send"), text)
            XCTAssertTrue(text.contains("flightdeck lock wait"), text)
        }
    }

    func testAClosedTabsLocksGoAfterTwoMinutes() async {
        rig.git.dirty = ["a.swift"]
        await rig.edit("a.swift", as: a)
        rig.tabs[a] = nil
        await rig.service.sweep()
        await rig.sweeps(for: 100)
        XCTAssertEqual(rig.held, ["a.swift CopperDuck"])
        await rig.sweeps(for: 20)
        XCTAssertEqual(rig.held, [])
    }

    func testATabThatComesBackKeepsItsLocksAndASleepingMacCountsOneMinute() async {
        rig.git.dirty = ["a.swift"]
        await rig.edit("a.swift", as: a)
        let tab = rig.tabs.removeValue(forKey: a)
        await rig.service.sweep()
        rig.now += 8 * 3600
        await rig.service.sweep()
        XCTAssertEqual(rig.held.count, 1, "8 hours asleep counts 60 s")
        rig.tabs[a] = tab
        await rig.sweeps(for: 20)
        rig.tabs[a] = nil
        await rig.sweeps(for: 120)
        XCTAssertEqual(rig.held.count, 1, "the count started again")
    }

    func testAClosedTasksLocksAreFreedOnceNoAgentHasIt() async {
        rig.git.dirty = ["a.swift"]
        await rig.edit("a.swift", as: a)
        rig.closed["t1"] = true
        await rig.sweeps(for: 60)
        XCTAssertEqual(rig.held.count, 1)
        XCTAssertEqual(rig.closedReads, [], "a live agent has it")
        rig.managed[a] = nil
        rig.closed["t1"] = nil                                // the store cannot be read
        await rig.sweeps(for: 60)
        XCTAssertEqual(rig.closedReads, ["t1"], "one read per task per 60 s")
        XCTAssertEqual(rig.held.count, 1)
        rig.closed["t1"] = false
        await rig.sweeps(for: 60)
        XCTAssertEqual(rig.held.count, 1)
        rig.closed["t1"] = true
        await rig.sweeps(for: 60)
        XCTAssertEqual(rig.held, [])
        XCTAssertEqual(rig.closedReads.count, 3)
    }

    func testATaskTakenAgainWhileItWasReadKeepsItsLocks() async {
        rig.git.dirty = ["a.swift"]
        await rig.edit("a.swift", as: a)
        let again = rig.managed.removeValue(forKey: a)
        rig.closed["t1"] = true
        rig.onClosedRead = { [rig, a] in rig!.managed[a!] = again }
        await rig.sweeps(for: 20)
        XCTAssertEqual(rig.held.count, 1)
    }

    func testAHandRunTabsLocksGoAfterAnHourNotWorking() async {
        let hand = rig.tab("Hand")
        _ = await rig.ask(Op.add, "a.swift", as: hand)
        await rig.service.sweep()
        await rig.sweeps(for: 3580)
        rig.working.insert(hand)
        await rig.sweeps(for: 20)
        rig.working.remove(hand)
        await rig.sweeps(for: 3600)
        XCTAssertEqual(rig.held, ["a.swift Hand"], "working started the hour again")
        await rig.sweeps(for: 20)
        XCTAssertEqual(rig.held, [])
    }

    /// A stopped swarm, a limit, an agent that exited: the claim is over and nothing released it.
    func testALockWhoseClaimEndedGoesAfterAnHourNotWorking() async {
        rig.git.dirty = ["a.swift", "b.swift"]
        await rig.edit("a.swift", as: a)
        await rig.edit("b.swift", as: b)
        rig.managed[a] = nil
        rig.working = []
        rig.closed["t1"] = false
        await rig.service.sweep()
        await rig.sweeps(for: 3580)
        XCTAssertEqual(rig.held, ["a.swift CopperDuck", "b.swift BlueLake"])
        await rig.sweeps(for: 20)
        XCTAssertEqual(rig.held, ["b.swift BlueLake"], "a managed agent's silence is the lease's business")
    }

    func testCallsMadeBeforeThisInstanceIsTheWriterTakeEffect() async {
        rig.git.dirty = ["a.swift", "b.swift", "c.swift", "d.swift"]
        let c = rig.agent("RedFox", task: "t3"), d = rig.agent("GreyOwl", task: "t4")
        await rig.edit("a.swift", as: a)
        await rig.edit("b.swift", as: b)
        await rig.edit("d.swift", as: d)
        let second = rig.make()
        rig.now += 1
        second.releaseAll(session: a, reason: "test")
        second.carry(from: b, to: rig.managed[c]!.holder)
        second.releaseAll(task: "t4", project: rig.project, reason: "test")
        XCTAssertEqual(rig.held.count, 3, "the writer is another instance")
        rig.now += 1
        await rig.edit("c.swift", as: a)                      // after the release: not what it was about
        await rig.service.settle()
        rig.service = nil
        rig.now += 20
        XCTAssertEqual(second.held(project: rig.project).map { "\($0.pattern) \($0.holder)" }.sorted(),
                       ["b.swift RedFox", "c.swift CopperDuck"])
    }

    func testAnInstanceThatIsNotTheWriterTriesOncePerSweepPeriod() async {
        await rig.edit("a.swift", as: a)
        let second = rig.make()
        await rig.service.settle()
        rig.service = nil
        rig.now += 19
        for _ in 0..<3 { second.clockTick() }
        XCTAssertEqual(second.held(project: rig.project).count, 0)
        rig.now += 1
        second.clockTick()
        XCTAssertEqual(second.held(project: rig.project).count, 1)
        await second.settle()
    }

    func testAHungTaskReadStopsNoSweep() async throws {
        let other = try await rig.otherProject()
        rig.git.dirty = ["a.swift", "b.swift"]
        await rig.edit("a.swift", as: a)
        _ = await rig.ask(Op.edit, [other.path + "/b.swift"], as: .session(other.agent))
        await rig.service.sweep()
        rig.hungTasks = ["o1"]                                // "other" sorts before "repo"
        rig.managed[other.agent] = nil
        rig.git.dirty = ["b.swift"]
        let began = Date()
        rig.now += 20
        rig.service.clockTick()
        await rig.waitUntil("the read hangs") { rig.closedReads == ["o1"] }
        rig.now += 20
        rig.service.clockTick()
        await rig.waitUntil("the other project is swept twice") { rig.held.isEmpty }
        XCTAssertLessThan(Date().timeIntervalSince(began), 4, "without waiting for the hung read")
        // Read as "could not read" after 5 s; the hung read is not piled on.
        await rig.service.settle()
        XCTAssertLessThan(Date().timeIntervalSince(began), 8)
        rig.now += 60
        rig.service.clockTick()
        await rig.service.settle()
        XCTAssertEqual(rig.closedReads, ["o1"])
        XCTAssertEqual(rig.service.held(project: other.path).count, 1)
    }

    func testReleaseAndCarry() async {
        await rig.edit("a.swift", "c.swift", as: a)
        await rig.edit("b.swift", as: b)
        XCTAssertEqual(rig.service.paths(heldBy: a), ["a.swift", "c.swift"])
        let c = rig.agent("RedFox", task: "t1")
        rig.service.carry(from: a, to: rig.managed[c]!.holder)
        XCTAssertEqual(rig.service.paths(heldBy: a), [])
        XCTAssertEqual(rig.service.paths(heldBy: c), ["a.swift", "c.swift"])
        rig.service.releaseAll(task: "t1", project: rig.project, reason: "closed")
        XCTAssertEqual(rig.held, ["b.swift BlueLake"])
        await rig.edit("a.swift", as: a)
        XCTAssertEqual(rig.service.releaseAll(project: rig.project), 2)
        XCTAssertEqual(rig.held, [])
        let changes = rig.changes.count
        XCTAssertEqual(rig.service.releaseAll(project: rig.project), 0)
        XCTAssertEqual(rig.changes.count, changes, "nothing freed is no change")
    }

    func testSavesAreAtMostOnePerSecond() async throws {
        func saved() throws -> Int {
            let dir = rig.base.appendingPathComponent("state/locks")
            let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: dir.path).first { $0.hasSuffix(".json") })
            let json = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent(file))) as? [String: Any]
            return (json?["locks"] as? [Any])?.count ?? -1
        }
        await rig.edit("a.swift", as: a)
        XCTAssertEqual(try saved(), 1)
        rig.now += 0.4
        await rig.edit("b.swift", as: a)
        rig.service.clockTick()
        XCTAssertEqual(try saved(), 1)
        rig.now += 0.6
        rig.service.clockTick()
        XCTAssertEqual(try saved(), 2, "the clock saves what an edit could not")
    }

    func testASaveThatFailedIsTriedAgain() async throws {
        let locks = rig.base.appendingPathComponent("state/locks").path
        await rig.edit("a.swift", as: a)
        let before = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: locks).first { $0.hasSuffix(".json") })
        try FileManager.default.removeItem(atPath: locks + "/" + before)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: locks)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locks) }
        rig.now += 1
        await rig.edit("b.swift", as: a)
        XCTAssertFalse(FileManager.default.fileExists(atPath: locks + "/" + before))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locks)
        rig.now += 1
        rig.service.clockTick()
        XCTAssertTrue(FileManager.default.fileExists(atPath: locks + "/" + before))
    }

    func testTheClockSweepsEveryTwentySeconds() async {
        await rig.edit("a.swift", as: a)
        for _ in 0..<3 { rig.service.clockTick(); await rig.service.settle() }
        XCTAssertEqual(rig.git.statusCount, 1)
        rig.now += 19
        rig.service.clockTick(); await rig.service.settle()
        XCTAssertEqual(rig.git.statusCount, 1)
        rig.now += 1
        rig.service.clockTick(); await rig.service.settle()
        XCTAssertEqual(rig.git.statusCount, 2)
        rig.service.releaseAll(session: a, reason: "test")
        rig.now += 20
        rig.service.clockTick(); await rig.service.settle()
        XCTAssertEqual(rig.git.statusCount, 2, "a project with no locks is not swept")
    }

    // MARK: The guard

    func testTheGuardTakesNoLocks() async {
        let reply = await rig.commit("a.swift", as: .session(a))
        XCTAssertEqual(reply.status, "ok")
        XCTAssertEqual(rig.held, [])
        XCTAssertTrue(rig.changes.isEmpty)
    }

    func testTheGuardRefusesAFileAnotherAgentHolds() async {
        rig.git.dirty = ["a.swift"]
        await rig.edit("a.swift", as: a)
        let mine = await rig.commit("a.swift", as: .session(a))
        XCTAssertEqual(mine.status, "ok")
        let theirs = await rig.commit("b.swift", "a.swift", as: .session(b))
        XCTAssertEqual(theirs.status, "held")
        XCTAssertTrue((theirs.text ?? "").hasPrefix("Flight Deck refused this commit: a.swift is being edited by CopperDuck (task t1)."))
        rig.git.dirty = []
        let once = await rig.commit("a.swift", as: .session(b))
        XCTAssertEqual(once.status, "held")
        rig.now += 5
        let after = await rig.commit("a.swift", as: .session(b))
        XCTAssertEqual(after.status, "ok", "the holder committed: checked before refusing")
    }

    /// One that is no lane.
    func testACommitInAnotherWorktreeIsAllowed() async throws {
        rig.git.dirty = ["a.swift"]
        await rig.edit("a.swift", as: a)
        let lane = try await rig.lane("x")
        _ = await rig.edit(lane.root + "/a.swift", as: a)
        let other = rig.base.appendingPathComponent("worktree").path
        try FileManager.default.createDirectory(atPath: other, withIntermediateDirectories: true)
        let reply = await rig.commit("a.swift", as: .session(b), checkout: other)
        XCTAssertEqual(reply.status, "ok")
        let link = rig.base.appendingPathComponent("link").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: rig.project)
        let same = await rig.commit("a.swift", as: .session(b), checkout: link)
        XCTAssertEqual(same.status, "held", "the same checkout by another name")
    }

    func testAHandRunCommitOverAHeldFileIsAllowedAndLogged() async {
        rig.git.dirty = ["a.swift"]
        await rig.edit("a.swift", as: a)
        let hand = rig.tab("Hand")
        for caller in [ControlCaller.session(hand), .human, .invalid] {
            rig.log = []
            let reply = await rig.commit("a.swift", as: caller)
            XCTAssertEqual(reply.status, "ok")
            XCTAssertEqual(rig.log.filter { $0.contains("a.swift") && $0.contains("CopperDuck") }.count, 1, "\(caller)")
        }
        rig.log = []
        _ = await rig.commit("b.swift", as: .session(hand))
        XCTAssertEqual(rig.log, [], "nobody holds it")
    }

    // MARK: Waiting

    func testTwoWaitersOnEachOtherAreRefused() async {
        rig.git.dirty = ["a.swift", "b.swift"]
        await rig.edit("a.swift", as: a)
        await rig.edit("b.swift", as: b)
        let first = await rig.ask(Op.wait, "a.swift", as: b)
        XCTAssertEqual(first.status, "held")
        let second = await rig.ask(Op.wait, "b.swift", as: a)
        XCTAssertEqual(second.status, "deadlock")
        XCTAssertTrue((second.text ?? "").contains("BlueLake is waiting for a.swift"), second.text ?? "")
        rig.now += 10                                         // b stopped polling
        let third = await rig.ask(Op.wait, "b.swift", as: a)
        XCTAssertEqual(third.status, "held")
    }

    /// It did what the refusal said. Its lock goes 5 s after git first shows that, so the wait does end.
    func testAnAgentThatCommittedItsFileIsNotRefusedAgain() async {
        rig.git.dirty = ["a.swift", "b.swift"]
        await rig.edit("a.swift", as: a)
        await rig.edit("b.swift", as: b)
        _ = await rig.ask(Op.wait, "a.swift", as: b)
        let circle = await rig.ask(Op.wait, "b.swift", as: a)
        XCTAssertEqual(circle.status, "deadlock")
        rig.git.dirty = ["b.swift"]
        for _ in 0..<4 {
            let again = await rig.ask(Op.wait, "b.swift", as: a)
            XCTAssertEqual(again.status, "held")
            rig.now += 2
        }
        XCTAssertEqual(rig.held, ["b.swift BlueLake"])
    }

    func testAWaitTakesTheFileOnceItIsFree() async {
        rig.git.dirty = ["a.swift"]
        await rig.edit("a.swift", as: a)
        let held = await rig.ask(Op.wait, "a.swift", as: b)
        XCTAssertEqual(held.status, "held")
        XCTAssertEqual(rig.denied.map(\.session), [b], "its row shows Contested")
        rig.git.dirty = []
        var polls: [String] = []
        for _ in 0..<4 {
            polls.append(await rig.ask(Op.wait, "a.swift", as: b).status)
            rig.now += 2
        }
        XCTAssertEqual(polls, ["held", "held", "held", "ok"])
        XCTAssertEqual(rig.held, ["a.swift BlueLake"])
    }

    /// The refusal names a hand lock's glob as what to wait for; waiting must not then lock the tree.
    func testAWaitOnAGlobTakesNothing() async {
        _ = await rig.ask(Op.add, "Sources/**", as: a)
        let held = await rig.ask(Op.wait, "Sources/**", as: b)
        XCTAssertEqual(held.status, "held")
        rig.service.releaseAll(session: a, reason: "test")
        let free = await rig.ask(Op.wait, "Sources/**", as: b)
        XCTAssertEqual(free.status, "ok")
        XCTAssertEqual(rig.held, [])
    }

    // MARK: By hand

    func testAnyTabAddsAndReleasesItsOwn() async {
        let hand = rig.tab("Hand")
        let add = await rig.ask(Op.add, ["a.swift", "stack:db"], as: .session(hand))
        XCTAssertEqual(add.status, "ok")
        XCTAssertEqual(rig.held, ["a.swift Hand", "stack:db Hand"])
        rig.now += 500
        await rig.service.sweep()
        XCTAssertEqual(rig.held.count, 2, "a hand lock is not freed by a clean file")
        let blocked = await rig.edit("a.swift", as: a)
        XCTAssertEqual(blocked.status, "held")
        let again = await rig.ask(Op.add, "a.swift", as: a)
        XCTAssertEqual(again.status, "held")
        let one = await rig.ask(Op.release, "a.swift", as: hand)
        XCTAssertEqual(one.status, "ok")
        XCTAssertEqual(rig.held, ["stack:db Hand"])
        let all = await rig.ask(Op.release, [], as: .session(hand), all: true)
        XCTAssertEqual(all.status, "ok")
        XCTAssertEqual(rig.held, [])
    }

    func testSharedLocksSitTogether() async {
        let one = await rig.ask(Op.add, ["a.swift"], as: .session(rig.tab("One")), shared: true)
        let two = await rig.ask(Op.add, ["a.swift"], as: .session(rig.tab("Two")), shared: true)
        XCTAssertEqual([one.status, two.status], ["ok", "ok"])
        XCTAssertEqual(rig.held, ["a.swift One", "a.swift Two"])
    }

    func testOnlyAHumanReleasesAnotherTabsLock() async {
        await rig.edit("a.swift", "c.swift", as: a)
        let refused = await rig.ask(Op.release, "a.swift", as: b)
        XCTAssertEqual(refused.status, "held")
        _ = await rig.ask(Op.release, [], as: .session(b), all: true)
        _ = await rig.ask(Op.release, ["a.swift"], as: .invalid)
        XCTAssertEqual(rig.held.count, 2)
        let human = await rig.service.handle(.init(op: Op.release, paths: [rig.project + "/a.swift"], checkout: rig.project), caller: .human)
        XCTAssertEqual(human.status, "ok")
        XCTAssertEqual(rig.held, ["c.swift CopperDuck"])
        _ = await rig.service.handle(.init(op: Op.release, checkout: rig.project, all: true), caller: .human)
        XCTAssertEqual(rig.held, [])
    }

    func testARequestReachesOnlyItsOwnProject() async throws {
        let other = try await rig.otherProject("stack:db", "a.swift")
        _ = await rig.ask(Op.add, ["stack:db"], as: .session(a))
        func others() -> Int { rig.service.held(project: other.path).count }

        // By name or by path, from a tab of this project.
        let theirs = await rig.ask(Op.release, ["stack:db", other.path + "/a.swift"], as: .session(b))
        XCTAssertEqual(theirs.status, "held")
        XCTAssertEqual(theirs.locks.map(\.agent), ["CopperDuck"], "says nothing of the other project")
        let why = await rig.ask(Op.why, [other.path + "/a.swift"], as: .session(b))
        XCTAssertEqual(why.locks, [])
        XCTAssertNil(why.text)

        // A shell frees the checkout it names; with none named it is told to name one.
        for all in [true, nil] {
            let lost = await rig.ask(Op.release, ["stack:db", rig.project + "/a.swift"], as: .human, all: all)
            XCTAssertEqual(lost.status, "unmanaged")
            XCTAssertEqual(lost.text, "Run this in the project whose locks you want to release.")
        }
        XCTAssertEqual([rig.held.count, others()], [1, 2])
        let here = await rig.service.handle(.init(op: Op.release, paths: ["stack:db"], checkout: rig.project), caller: .human)
        XCTAssertEqual(here.status, "ok")
        XCTAssertEqual([rig.held.count, others()], [0, 2])
        let there = await rig.service.handle(.init(op: Op.release, checkout: other.path, all: true), caller: .human)
        XCTAssertEqual(there.status, "ok")
        XCTAssertEqual(others(), 0)
    }

    func testAnOddNameIsShownOnOneLine() async {
        await rig.edit("a\nb.swift", as: a)
        rig.git.dirty = ["a\nb.swift"]
        let why = await rig.ask(Op.why, ["a\nb.swift"], as: .human)
        XCTAssertEqual(why.text, "a?b.swift is being edited by CopperDuck (task t1).")
        let free = await rig.ask(Op.why, ["c\nd.swift"], as: .human)
        XCTAssertEqual(free.text, "Nobody is editing c?d.swift.")
        _ = await rig.edit("a\nb.swift", as: b)
        XCTAssertTrue(rig.log.allSatisfy { !$0.contains("\n") }, "\(rig.log)")
        XCTAssertTrue(rig.log.contains { $0.contains("a?b.swift") })
        // The suggested command, resolved as the CLI does, waits for that file and takes nothing else.
        let wait = await rig.ask(Op.wait, "a?b.swift", as: b)
        XCTAssertEqual(wait.status, "held")
    }

    func testListAndWhy() async {
        await rig.edit("a.swift", as: a)
        for caller in [ControlCaller.session(b), .human, .invalid] {
            let list = await rig.service.handle(.init(op: Op.list), caller: caller)
            XCTAssertEqual(list.status, "ok")
            XCTAssertEqual(list.locks, [WireLock(path: "a.swift", agent: "CopperDuck", task: "t1", session: a, mode: "exclusive",
                                                 since: rig.now, project: FlywheelObserveService.key(rig.project))])
            let why = await rig.ask(Op.why, ["a.swift"], as: caller)
            XCTAssertEqual(why.status, "held")
            XCTAssertEqual(why.text, "a.swift is being edited by CopperDuck (task t1).")
            let free = await rig.ask(Op.why, ["b.swift"], as: caller)
            XCTAssertEqual(free.status, "ok")
            XCTAssertEqual(free.text, "Nobody is editing b.swift.")
        }
        let here = await rig.service.handle(.init(op: Op.list, paths: [rig.project]), caller: .human)
        let elsewhere = await rig.service.handle(.init(op: Op.list, paths: ["/tmp"]), caller: .human)
        XCTAssertEqual([here.locks.count, elsewhere.locks.count], [1, 0])
    }

    // MARK: Real git

    func testACommitInARealRepositoryFreesTheFile() async throws {
        let repo = try LockGitRepo()
        defer { repo.remove() }
        try FileManager.default.removeItem(atPath: rig.project)
        try FileManager.default.createSymbolicLink(atPath: rig.project, withDestinationPath: repo.root.path)
        await rig.start(git: SystemCommandRunner())
        let path = "sp ace/New file.swift"
        try repo.write("x", to: "first.swift")
        try repo.commit("first.swift")
        let first = await rig.edit(path, as: a)
        XCTAssertEqual(first.status, "ok")
        try repo.write("x", to: path)
        let denied = await rig.edit(path, as: b)
        XCTAssertEqual(denied.status, "held")
        // A stash, as a commit hook makes one, and its pop.
        rig.now += 1
        try repo.git("stash", "-q", "-u")
        let stashed = await rig.edit(path, as: b)
        rig.now += 3
        try repo.git("stash", "pop", "-q")
        let popped = await rig.edit(path, as: b)
        rig.now += 3
        try repo.git("stash", "-q", "-u")
        let again = await rig.edit(path, as: b)
        try repo.git("stash", "pop", "-q")
        XCTAssertEqual([stashed, popped, again].map(\.status), ["held", "held", "held"])
        rig.now += 1
        _ = await rig.edit(path, as: b)

        try repo.commit(path)
        rig.now += 1
        let once = await rig.edit(path, as: b)
        XCTAssertEqual(once.status, "held")
        rig.now += 5
        let granted = await rig.edit(path, as: b)
        XCTAssertEqual(granted.status, "ok")
        XCTAssertEqual(rig.held, ["\(path) BlueLake"])
    }
}
