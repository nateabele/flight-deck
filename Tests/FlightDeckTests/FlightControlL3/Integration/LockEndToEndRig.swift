import FleetKit
import IntakeKit
import XCTest
@testable import FlightDeck

/// Flight Control as it runs: the real store, swarm, leases, hand-off, locks and control socket; a real
/// repository with the real git hooks; the hook script and the `flightdeck` that were built. Not real:
/// `br` (`TaskTable`), the terminals (a spy is typed at) and the time (`clock`).
///
/// Nothing here can reach the user's own agents, homes, preferences or app:
/// - every account's home is a temp folder, and codex's adapter is overridden under each account's own id;
/// - `am` and each agent's CLI are stubs, first on PATH for this process and everything it starts. A stub
///   that is run says so in `trapped`;
/// - every environment names this rig's socket and state folder, which the CLI would otherwise look for
///   in the user's home.
@MainActor
final class LockEndToEndRig {
    /// One agent of the swarm.
    struct Agent: Equatable { let id: UUID; let name: String }

    enum Edit: Equatable {
        case allowed, refused(String)
        var isRefused: Bool { self != .allowed }
    }

    /// `LockTextTests.testNoMessageNamesAWayAround`'s list, which is in the other test bundle.
    static let waysAround = ["bypass", "no-verify", "override", "skip", "disable", "hookspath", "unset"]

    /// The app's state folder, and the processes.
    let box: LockCLIRig
    /// The repository.
    let git: HookRig
    let br = TaskTable()
    let clock = UsageTestClock(Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded()))
    let preferences = PreferencesStore(persistence: nil)
    let store: SessionStore
    let usage: UsageService
    let harness: FleetTestHarness
    let spy = SpyInjector()
    let swarm: SwarmService
    let work, personal, codexOne, codexTwo: AgentAccount
    /// What agents and hand-run tabs were told by a hook or by git.
    private(set) var said: [String] = []
    /// The lock service's log.
    private(set) var logged: [String] = []
    /// Each tab's first prompt.
    private(set) var prompts: [UUID: String] = [:]

    private let watch = WatchClock(appIsActive: { true })
    private let notifier = UsageSpyNotifier()
    private let daemon: SessionDaemon
    private let spawner: BootingSpawner
    private var statuses: [UUID: SessionStatus] = [:]
    private var terminals: [UUID] = []
    private let pathBefore = ProcessInfo.processInfo.environment["PATH"] ?? ""

    var project: String { git.repo.path }
    var now: Date { clock.now }

    private final class Provider: SurfaceProvider {
        func makeSurface(_ config: Ghostty.SurfaceConfiguration) -> Ghostty.SurfaceView? { nil }
        func tick() {}
        var defaultFontSize: Float { 12 }
    }
    private struct Reporter: AgentLaunchFailureReporting { func report(_ error: AgentLaunchError) {} }

    private init() throws {
        XCTAssertTrue(CodexTestGuard.isBlocking, "another test left the real agents reachable")
        box = try LockCLIRig()
        git = try HookRig()
        let root = box.root
        func account(_ agent: AgentID, _ name: String) throws -> AgentAccount {
            let home = root.appendingPathComponent("home-\(name)", isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            return AgentAccount(agent: agent, displayName: name, home: home)
        }
        work = try account(.claude, "Work")
        personal = try account(.claude, "Personal")
        codexOne = try account(.codex, "CodexOne")
        codexTwo = try account(.codex, "CodexTwo")
        preferences.preferences.accounts = [work, personal, codexOne, codexTwo]

        let clock = self.clock, br = self.br, prefs = preferences
        let checkout = URL(fileURLWithPath: #filePath).pathComponents.prefix { $0 != "Tests" }.dropFirst().joined(separator: "/")
        daemon = SessionDaemon(directory: root.appendingPathComponent("d"),
                               bundledBinary: URL(fileURLWithPath: "/\(checkout)/vendor/fd-abduco-artifacts/fd-abduco"))
        var tools = FlywheelToolPaths.system
        tools.br = root.path + "/app/br"
        store = SessionStore(provider: Provider(), persistence: nil, preferences: preferences, daemon: daemon,
                             flywheelSetup: git.setup(br), flywheelObserveReads: FlywheelReadCommands(runner: br),
                             intakesRoot: root.appendingPathComponent("intakes"),
                             flywheelTools: tools, swarmsRoot: root)
        store.now = { clock.now }
        store.launchFailureReporter = Reporter()
        store.notifier = notifier
        store.injectorOverride = spy
        store.injectionSettle = { $0() }
        store.transcriptsRootOverride = root.appendingPathComponent("transcripts")
        store.statusRootOverride = root.appendingPathComponent("status")
        store.hookEventDirectoryOverride = root.appendingPathComponent("events")
        store.codexIndexURLOverride = root.appendingPathComponent("session_index.jsonl")

        usage = UsageService(
            environment: UsageEnvironment(
                sessions: { [weak store] in store?.repos.flatMap(\.sessions) ?? [] }, apiErrors: { [weak store] in store?.apiErrors ?? [:] },
                accounts: { prefs.preferences.accounts }, resolvedAccountID: { _, stored in stored }, pools: { prefs.effectivePools },
                usageDirectory: root.appendingPathComponent("usage", isDirectory: true),
                codexRead: { _ in nil }, seatActivities: { [] }, notifier: { nil }, isSwarmSession: { _ in false }),
            ledger: CapacityLedger(now: { clock.now }), now: { clock.now })
        usage.reconfigure()

        harness = FleetTestHarness(store: store)
        harness.service.scopeLevel = { .full }
        store.controlSocket = URL(fileURLWithPath: box.socket)
        store.controlSecret = harness.service.controlSecret

        let backend = BrSwarmBackend(runner: br)
        spawner = BootingSpawner(inner: StoreSwarmSpawner.live(store: store), backend: backend)
        swarm = SwarmService(store: SwarmStore(root: root), backend: backend, launcher: spawner, spawner: spawner, host: store,
                             registry: store.routingCapabilities, clock: watch, now: { clock.now })
        spawner.opened = { [weak self] in self?.show($0, .idle) }
        spawner.prompted = { [weak self] in self?.prompts[$0] = $1; self?.show($0, .busy) }
        spawner.canType = { [spy] in spy.viewportIsReadable }
        spawner.discard = { [weak store] in store?.closeSession($0, recordingHistory: false) }
    }

    /// With the project on, its hooks in place, and the app listening.
    static func make() async throws -> LockEndToEndRig {
        let rig = try LockEndToEndRig()
        do { try await rig.start() } catch {
            await rig.remove()
            throw error
        }
        return rig
    }

    private func start() async throws {
        try setTraps()
        try FileManager.default.createDirectory(at: git.repo.appendingPathComponent(".beads"), withIntermediateDirectories: true)
        for file in ["a.txt", "b.txt", "c.txt"] { try git.write(file, "1\n") }
        try git.write(".beads/issues.jsonl", "")
        try git.git("add", ".")
        try git.git("commit", "-qm", "files")

        store.useSwarmService(swarm)
        store.flightControlRouting = RoutingServiceSupport.make(prefs: preferences)
        FlightControlComposition.install(on: store, preferences: preferences, usage: usage,
                                         commands: BrHandoffCommands(runner: br), logURL: box.root.appendingPathComponent("handoffs.jsonl"),
                                         allocator: usage.ledger, now: { [clock] in clock.now })
        store.lockService.log = { [weak self] in self?.logged.append($0) }
        store.lockService.prepare(project: project)
        await store.lockService.settle()
        let failure = await store.enableFlywheel(for: git.repo, reportingFailure: false)
        XCTAssertNil(failure)
        XCTAssertNotNil(git.text(git.gitHooks.appendingPathComponent("hooks.d/pre-commit/50-flight-deck-guard")), "the real guard")
        feed(work, 0.30)
        feed(personal, 0.10)
        try await harness.service.startLocal(at: URL(fileURLWithPath: box.socket))
    }

    func remove() async {
        await swarm.settle()
        await store.lockService.settle()
        harness.service.stop()
        let control = PosixDaemonControl(daemon: daemon)
        for tab in terminals { control.terminate(tab) }
        setenv("PATH", pathBefore, 1)
        git.cleanUp()
        box.remove()
    }

    // MARK: Traps

    private var bin: String { box.root.path + "/bin" }
    private var trapLog: URL { box.root.appendingPathComponent("trapped") }

    private func setTraps() throws {
        for name in ["am", "claude", "codex", "grok", "agy", "gemini", "opencode", "bv"] {
            try git.script(URL(fileURLWithPath: bin + "/" + name),
                           "#!/bin/sh\nprintf '%s\\n' \"\(name) $*\" >>'\(trapLog.path)'\nexit 1\n")
        }
        // The app's own br runs go to `br`. One that does not is no harm, and fails.
        try git.script(box.root.appendingPathComponent("app/br"), "#!/bin/sh\nexit 1\n")
        setenv("PATH", "\(bin):\(box.root.path)/app:/usr/bin:/bin:/usr/sbin:/sbin", 1)
    }

    /// Every `am` and agent CLI that anything here ran.
    var trapped: [String] { (git.text(trapLog) ?? "").split(separator: "\n").map(String.init) }
    func clearTraps() { try? FileManager.default.removeItem(at: trapLog) }

    // MARK: The swarm

    static let block = ExecutionBlock(kind: "tests", agent: .claude, model: "opus", pool: CapacityPool.defaultID(for: .claude),
                                      source: AssignmentSource(by: .rule, reason: "test", at: SwarmFixtures.at))

    /// A swarm with one agent on each of these tasks, all at work.
    func launch(_ tasks: String...) async throws -> [Agent] {
        for task in tasks { br.add(task, try ExecutionBlockCodec.encode(Self.block, into: nil)) }
        _ = try XCTUnwrap(swarm.launch(project: project, cap: tasks.count, poolCaps: [:], filter: .allReady))
        await swarm.settle()
        await store.lockService.settle()
        return try tasks.map { try XCTUnwrap(agent(on: $0), "nobody took \($0)") }
    }

    /// The swarm's agent that has the task now, by the swarm's record and by br.
    func agent(on task: String) -> Agent? {
        let holders = swarm.allRecords.flatMap(\.agents).filter { $0.task == task && $0.state == .working }
        guard holders.count == 1, br.assignee(task) == holders[0].agentName else { return nil }
        return Agent(id: holders[0].session, name: holders[0].agentName)
    }

    func feed(_ account: AgentAccount, _ utilization: Double) {
        clock.advance(1)
        usage.ingest(UsageReading(account: CapacityPreferences.accountRef(account),
                                  windows: [UsageWindow(name: "five_hour", utilization: utilization, resetsAt: nil)],
                                  readAt: now, source: "test", hardRejection: false))
    }

    /// The tab shows this; nil is no status at all.
    func show(_ tab: UUID, _ activity: SessionActivity?) {
        statuses[tab] = activity.map { SessionStatus(activity: $0) }
        store.applyRegistryForTesting(statuses)
    }

    /// `seconds` pass, and everything the app does on its clock is done.
    func pass(_ seconds: TimeInterval) async {
        clock.advance(seconds)
        watch.fire()
        await store.agentProcessWatch.settle()
        await swarm.settle()
        store.flushPromptQueueForTesting()
        await store.lockService.sweep()
    }

    /// Twenty seconds at a time, as the leases and locks look. They count no more than 60 of any one step.
    func beats(_ seconds: TimeInterval, by step: TimeInterval = 20) async {
        for _ in 0..<Int(seconds / step) { await pass(step) }
    }

    /// Waits a moment of real time for something that is already on its way.
    func soon(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        return condition()
    }

    /// The tab's account runs out while its agent is idle, so its task goes to a fresh one.
    func handOff(_ agent: Agent, _ task: String) async throws -> Agent {
        show(agent.id, .idle)
        feed(work, 0.97)
        await pass(5)
        let next = try XCTUnwrap(self.agent(on: task), "nobody took \(task)")
        XCTAssertNotEqual(next.id, agent.id)
        return next
    }

    // MARK: Locks

    /// "<file> <agent>", sorted.
    var held: [String] { store.lockService.held(project: project).map { "\($0.pattern) \($0.holder)" }.sorted() }

    // MARK: Terminals

    /// A real terminal for the tab, with a process called `claude` in it, whose pid this is.
    func startTerminal(_ tab: UUID) async throws -> pid_t {
        let binary = try XCTUnwrap(daemon.bundledBinary)
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: binary.path), "fd-abduco is not built")
        try daemon.ensureDirectory()
        terminals.append(tab)
        let script = "/bin/bash -c 'exec -a claude /bin/sleep 300'; exec /bin/sh"
        let run = try await box.run(binary.path, ["-n", daemon.socketPath(for: tab), "/bin/sh", "-c", script])
        XCTAssertEqual(run.status, 0, run.stderr)
        let control = PosixDaemonControl(daemon: daemon)
        func claude() -> pid_t? {
            control.daemonPID(tab).flatMap { pid in
                ProcessTree().descendants(of: pid).map(\.pid).first { ProcessArguments.argv0(of: $0) == "claude" }
            }
        }
        let started = await soon { claude() != nil }
        XCTAssertTrue(started)
        return try XCTUnwrap(claude())
    }

    // MARK: What agents and people do

    /// What every environment here has: no way to the user's own app.
    private var base: [String: String] {
        git.env.merging(["FLIGHT_DECK_CONTROL_SOCKET": box.socket, "FLIGHT_DECK_STATE_DIR": box.root.path, "FLIGHTDECK_CLI": LockCLIRig.cli,
                         "PATH": "\(bin):\(git.bin.path):/usr/bin:/bin:/usr/sbin:/sbin"]) { $1 }
    }

    /// The tab's own environment, as the app launches it.
    func environment(of tab: UUID) throws -> [String: String] {
        let session = try XCTUnwrap(store.session(for: tab))
        let launched = store.launchEnvironment(for: session, adapter: ClaudeAdapter(), orphaned: false)
        XCTAssertEqual(launched["FLIGHT_DECK_CONTROL_SOCKET"], box.socket)
        XCTAssertEqual(launched["FLIGHT_DECK_SESSION_ID"], tab.uuidString)
        XCTAssertNotNil(launched["FLIGHT_DECK_CALLER"])
        XCTAssertNotNil(launched["AGENT_NAME"])
        return launched.merging(base) { $1 }
    }

    /// A shell with nothing of Flight Deck's in it but the way to it.
    var shell: [String: String] { base }

    static let script = Bundle(for: LockEndToEndRig.self).url(forResource: "ClaudePlugin", withExtension: nil)?
        .appendingPathComponent("scripts/lock-edit.sh").path

    func payload(_ path: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["cwd": project, "tool_name": "Edit", "tool_input": ["file_path": project + "/" + path]])
    }

    /// Claude asks before it edits: the real hook script, then the built CLI, then the app.
    func edit(_ path: String, as tab: UUID, line: UInt = #line) async throws -> Edit {
        let run = try await box.run(try XCTUnwrap(Self.script), ["claude"], cwd: git.repo, stdin: .data(payload(path)),
                                    environment: environment(of: tab))
        XCTAssertEqual(run.status, 0, line: line)
        XCTAssertEqual(run.stderr, "", line: line)
        XCTAssertLessThan(run.seconds, 2, "a hook the app does not answer allows everything", line: line)
        guard !run.stdout.isEmpty else { return .allowed }
        let answer = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(run.stdout.utf8)) as? [String: [String: String]], line: line)
        XCTAssertEqual(answer["hookSpecificOutput"]?["permissionDecision"], "deny", line: line)
        let reason = try XCTUnwrap(answer["hookSpecificOutput"]?["permissionDecisionReason"], line: line)
        said.append(reason)
        return .refused(reason)
    }

    /// Asks, must be allowed, and writes the file.
    func write(_ path: String, as tab: UUID, _ text: String = UUID().uuidString, line: UInt = #line) async throws {
        let answer = try await edit(path, as: tab, line: line)
        XCTAssertEqual(answer, .allowed, line: line)
        try git.write(path, text + "\n")
    }

    /// `git add` and `git commit` of these files alone.
    func commit(_ paths: String..., as environment: [String: String]) async throws -> LockCLIRig.Run {
        let add = try await run("/usr/bin/git", ["add", "--"] + paths, environment)
        XCTAssertEqual(add.status, 0, add.stderr)
        let commit = try await run("/usr/bin/git", ["commit", "-qm", "work", "--"] + paths, environment)
        said.append(commit.stderr)
        return commit
    }

    func commit(_ path: String, as tab: UUID) async throws -> LockCLIRig.Run {
        try await commit(path, as: environment(of: tab))
    }

    func run(_ executable: String, _ arguments: [String], _ environment: [String: String]) async throws -> LockCLIRig.Run {
        try await box.run(executable, arguments, cwd: git.repo, environment: environment)
    }

    /// The commit the branch is at.
    func head() async throws -> String {
        try await run("/usr/bin/git", ["rev-parse", "HEAD"], base).stdout
    }

    /// The file as it is in the last commit.
    func committed(_ path: String) async throws -> String {
        try await run("/usr/bin/git", ["show", "HEAD:" + path], base).stdout
    }

    /// The app is gone, as after a quit.
    func quit() async {
        await store.reapAllForQuit()
        harness.service.stop()
    }

    /// Nothing anyone was told names a way past the locks.
    func assertNoWayAround(_ texts: [String], line: UInt = #line) {
        for text in texts {
            for word in Self.waysAround { XCTAssertFalse(text.lowercased().contains(word), "\(word) in: \(text)", line: line) }
        }
    }
}

/// The app's own spawner, with an agent that is ready for its prompt as soon as its tab opens.
@MainActor
final class BootingSpawner: SwarmSpawner, SwarmAgentLauncher {
    private let inner: StoreSwarmSpawner
    private let backend: SwarmBackend
    var opened: (UUID) -> Void = { _ in }
    var prompted: (UUID, String) -> Void = { _, _ in }
    var discard: (UUID) -> Void = { _ in }
    var canType: () -> Bool = { true }
    /// Before anything is typed at a tab, also at one that no swarm opened.
    var typing: (UUID) -> Void = { _ in }

    init(inner: StoreSwarmSpawner, backend: SwarmBackend) { self.inner = inner; self.backend = backend }

    func createAgent(task: TaskRef, block: ExecutionBlock, lease: AccountLease?) async -> Result<SessionRef, SpawnError> {
        let made = await inner.createAgent(task: task, block: block, lease: lease)
        if case .success(let ref) = made { opened(ref.id) }
        return made
    }
    func deliver(_ prompt: String, to session: UUID) async -> Result<Void, SpawnError> {
        // Where nothing can be typed the app waits two minutes, really, and then says so.
        guard canType() else { return .failure(.composerTimeout) }
        typing(session)
        let sent = await inner.deliver(prompt, to: session)
        if case .success = sent { prompted(session, prompt) }
        return sent
    }
    func close(_ session: UUID) { inner.close(session) }
    func canReset(_ session: UUID) -> Bool { inner.canReset(session) }
    func resetContext(_ session: UUID) async -> ResetOutcome { await inner.resetContext(session) }
    func spawn(task: TaskRef, block: ExecutionBlock, lease: AccountLease?, firstPrompt: String) async -> Result<SessionRef, SpawnError> {
        await ContractSpawn.run(
            create: {
                let made = await self.createAgent(task: task, block: block, lease: lease)
                return (made, try? made.get().id)
            },
            claim: { await self.backend.claim(task.id, actor: $0.agentName ?? "", project: task.project) },
            deliver: { await self.deliver(firstPrompt, to: $0) }, discard: discard, task: task)
    }
}

/// `br`, as a table of tasks in memory. It keeps every command that was run through it.
final class TaskTable: FlywheelProcessRunner, @unchecked Sendable {
    private struct Row {
        var status = "open"; var assignee: String?; var context: String?
        var title: String?; var description: String?; var reference: String?
        var waitsFor: Set<String> = []
        /// As br moves `updated_at` at every write.
        var written = 0
    }
    private let lock = NSLock()
    private var rows: [String: Row] = [:]
    private var writes = 0
    private var commented: [(task: String, text: String)] = []
    private var recorded: [[String]] = []
    private var folder: URL?

    /// Every command, its executable first.
    var commands: [[String]] { lock.withLock { recorded } }
    var comments: [(task: String, text: String)] { lock.withLock { commented } }
    var tasks: [String] { lock.withLock { rows.keys.sorted() } }
    func status(_ task: String) -> String? { lock.withLock { rows[task]?.status } }
    func assignee(_ task: String) -> String? { lock.withLock { rows[task]?.assignee } }
    func title(_ task: String) -> String? { lock.withLock { rows[task]?.title } }
    func description(_ task: String) -> String? { lock.withLock { rows[task]?.description } }
    func reference(_ task: String) -> String? { lock.withLock { rows[task]?.reference } }

    /// The project's `.beads`, whose files then change as br changes them: the app looks at those first.
    func keep(in folder: URL) { lock.withLock { self.folder = folder; write(nil) } }

    func add(_ task: String, _ context: String?) { lock.withLock { rows[task] = Row(context: context); write(task) } }
    /// As its agent closes it: `br close`.
    func close(_ task: String) { lock.withLock { rows[task]?.status = "closed"; write(task) } }
    func put(_ task: String, inProgress agent: String) { lock.withLock { rows[task] = Row(status: "in_progress", assignee: agent); write(task) } }

    func run(_ executable: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) { answer(executable, args) }

    func answer(_ executable: String, _ args: [String]) -> (stdout: String, exitCode: Int32) {
        lock.withLock {
            recorded.append([executable] + args)
            guard (executable as NSString).lastPathComponent == "br" else { return ("", 127) }
            func value(_ flag: String) -> String? { args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
            func listed(_ status: String?) -> [[String: Any]] {
                rows.keys.sorted().filter { status == nil || rows[$0]?.status == status }.map(json)
            }
            func change(_ task: String?, _ body: (inout Row) -> Void) -> (stdout: String, exitCode: Int32) {
                guard let task, var row = rows[task] else { return ("not found", 1) }
                body(&row)
                rows[task] = row
                write(task)
                return ("{}", 0)
            }
            let task = args.count > 1 ? args[1] : nil
            switch args.first {
            case "ready":
                return (text(listed("open").filter { row in
                    rows[row["id"] as? String ?? ""]?.waitsFor.allSatisfy { rows[$0]?.status == "closed" } ?? false
                }), 0)
            case "scheduler": return (#"{"schema":"br.scheduler.v1","recommendations":[]}"#, 0)
            case "list":
                // Needs are deferred tasks.
                return (text(["issues": listed(args.contains("--all") ? nil : value("--status"))]), 0)
            case "graph": return (text(["components": components()]), 0)
            case "show":
                guard let task, rows[task] != nil else { return ("not found", 1) }
                return (text([json(task)]), 0)
            case "create":
                let reference = value("--external-ref")
                if let reference, let owner = rows.first(where: { $0.value.reference == reference })?.key {
                    return ("External reference '\(reference)' already exists on issue \(owner)", 1)
                }
                // A plan's task is called as the plan calls it, so that a test can say which one it means.
                let planned = IntakeStamp.parse(reference)?.tempId
                let id = planned.flatMap { $0.count < 6 && rows[$0] == nil ? $0 : nil } ?? "fd-\(rows.count + 1)"
                rows[id] = Row(status: value("--status") ?? "open", context: value("--agent-context"), title: value("--title"),
                               description: value("--description"), reference: reference)
                write(id)
                return (text(json(id)), 0)
            case "update":
                if args.contains("--claim") {
                    guard let task, let row = rows[task] else { return ("not found", 1) }
                    guard row.status == "open" else { return (#"{"error":{"code":"VALIDATION_FAILED"}}"#, 1) }
                }
                return change(task) { row in
                    if args.contains("--claim") { (row.status, row.assignee) = ("in_progress", value("--actor")) }
                    if let status = value("--status") { row.status = status }
                    if let assignee = value("--assignee") { row.assignee = assignee.isEmpty ? nil : assignee }
                    if let context = value("--agent-context") { row.context = context }
                    if let reference = value("--external-ref") { row.reference = reference }
                }
            case "close": return change(task) { $0.status = "closed" }
            // It keeps the assignee (probed, br 0.6.0).
            case "reopen": return change(task) { $0.status = "open" }
            case "dep":
                guard args.count > 3, rows[args[3]] != nil else { return ("not found", 1) }
                return change(args[2]) { $0.waitsFor.insert(args[3]) }
            case "comments":
                guard args.count > 3 else { return ("", 0) }
                commented.append((args[2], args[3]))
                _ = change(args[2]) { _ in }
                return ("", 0)
            // Each write has put it there already.
            case "sync": return ("", 0)
            default: return ("", 1)
            }
        }
    }

    /// `br graph --all`: the dependencies among tasks that are connected, unless all of those are closed.
    private func components() -> [[String: Any]] {
        var left = Set(rows.keys), found: [[String: Any]] = []
        while let start = left.first {
            var group: Set<String> = [], next = [start]
            while let task = next.popLast() {
                guard left.remove(task) != nil else { continue }
                group.insert(task)
                next += Array(rows[task]?.waitsFor ?? []) + rows.filter { $0.value.waitsFor.contains(task) }.map(\.key)
            }
            guard group.contains(where: { rows[$0]?.status != "closed" }) else { continue }
            found.append(["edges": group.sorted().flatMap { task in (rows[task]?.waitsFor ?? []).sorted().map { [task, $0] } }])
        }
        return found
    }

    private func write(_ task: String?) {
        writes += 1
        if let task { rows[task]?.written = writes }
        guard let folder else { return }
        // Both, wherever br was run: in a branch's folder it changes the main checkout's files (probed, br 0.6.0).
        let lines = rows.keys.sorted().map { text(json($0)) + "\n" }.joined()
        for (name, text) in [("issues.jsonl", lines), ("beads.db", "\(writes)")] { try? Data(text.utf8).write(to: folder.appendingPathComponent(name)) }
    }

    private func json(_ task: String) -> [String: Any] {
        let row = rows[task] ?? Row()
        var json: [String: Any] = ["id": task, "title": row.title ?? "Task \(task)", "status": row.status, "priority": 1, "issue_type": "task",
                                   "description": row.description ?? "Do \(task).", "acceptance_criteria": "- done", "labels": [String](),
                                   "created_at": "2026-12-01T00:00:00Z",
                                   "updated_at": String(format: "2026-12-01T%02d:%02d:%02dZ", row.written / 3_600, row.written / 60 % 60, row.written % 60)]
        json["assignee"] = row.assignee
        json["agent_context"] = row.context
        json["external_ref"] = row.reference
        return json
    }

    private func text(_ object: Any) -> String {
        (try? JSONSerialization.data(withJSONObject: object)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
}
