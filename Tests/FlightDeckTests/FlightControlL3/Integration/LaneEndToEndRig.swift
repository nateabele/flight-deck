import FleetKit
import IntakeKit
import XCTest
@testable import FlightDeck

/// Intakes in branches of their own, as they run: the real store, planning, swarms, reconciler, lanes, locks,
/// landings and control socket, wired by `FlightControlComposition`; a real repository with the real hooks;
/// real test runs; and the `flightdeck` that was built. Not real: `br` (`TaskTable`, behind an executable), the
/// terminals (a spy is typed at), the agents (shell scripts) and the time (`clock`).
///
/// Nothing here can reach the user's own git settings, agents or app: for as long as the rig lives, this
/// process and all it starts have a HOME, a PATH, a socket and a state folder of the rig's.
@MainActor
final class LaneEndToEndRig {
    /// A plan as a person reviewed it. `after`: what a task waits for, in this plan or an earlier one.
    struct Plan { var title: String; var tasks: [(id: String, after: [String])] }
    struct Agent: Equatable { let id: UUID; let name: String; let checkout: String }
    struct Late: Error {}

    let box: LockCLIRig
    let git: HookRig
    let br = TaskTable()
    let clock = UsageTestClock(Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded()))
    let preferences = PreferencesStore(persistence: nil)
    /// What the person was told, by every app.
    let notifier = UsageSpyNotifier()
    /// What agents were told by Flight Deck.
    fileprivate(set) var told: [(tab: UUID, text: String)] = []
    /// The last prompt typed at each tab.
    fileprivate(set) var prompts: [UUID: String] = [:]
    private(set) var app: App!
    private(set) var intakes: [String: UUID] = [:]

    private let plans: [Plan]
    private let accounts: [AgentAccount]
    private let sessions = Sessions()
    private let tasks: TaskServer
    private var before: [String: String?] = [:]

    fileprivate final class Sessions: SessionPersisting {
        var stored: SessionSnapshot?
        func load() -> SessionSnapshot? { stored }
        func save(_ snapshot: SessionSnapshot) { stored = snapshot }
    }

    /// The project's folder.
    var project: String { git.repo.path }
    /// As the records spell it.
    var key: String { SwarmService.key(project) }
    var landing: String { LaneNames.landing(checkout: project) }
    var store: SessionStore { app.store }
    var swarm: SwarmService { app.swarm }
    var landings: LandingService { app.store.flightControlGraph!.landings!.service }

    // MARK: Making it

    static func make(_ plans: Plan..., files: [String: String] = [:]) async throws -> LaneEndToEndRig {
        let rig = try LaneEndToEndRig(plans)
        do { try await rig.start(files) } catch {
            await rig.remove()
            throw error
        }
        return rig
    }

    private init(_ plans: [Plan]) throws {
        XCTAssertTrue(CodexTestGuard.isBlocking, "another test left the real agents reachable")
        self.plans = plans
        box = try LockCLIRig()
        git = try HookRig()
        let root = box.root
        accounts = try [(AgentID.claude, "Work"), (.claude, "Personal"), (.codex, "CodexOne")].map { agent, name in
            let home = root.appendingPathComponent("home-\(name)", isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            return AgentAccount(agent: agent, displayName: name, home: home)
        }
        preferences.preferences.accounts = accounts
        tasks = try TaskServer(table: br, folder: root.appendingPathComponent("br"))
    }

    private var bin: String { box.root.path + "/bin" }
    var home: String { git.root.path + "/home" }

    private func start(_ files: [String: String]) async throws {
        // An agent's own CLI, where anything here ran one.
        for name in ["am", "claude", "codex", "grok", "agy", "gemini", "opencode", "bv"] {
            try git.script(URL(fileURLWithPath: bin + "/" + name), "#!/bin/sh\nprintf '%s\\n' \"\(name) $*\" >>'\(box.root.path)/trapped'\nexit 1\n")
        }
        for folder in [bin, git.bin.path] {
            try git.script(URL(fileURLWithPath: folder + "/br"), tasks.script)
            try git.script(URL(fileURLWithPath: folder + "/flightdeck"), "#!/bin/sh\nexec '\(LockCLIRig.cli)' \"$@\"\n")
        }
        try Data("[user]\n\tname = T\n\temail = t@example.com\n[commit]\n\tgpgsign = false\n".utf8).write(to: URL(fileURLWithPath: home + "/.gitconfig"))
        let tied = ProcessInfo.processInfo.environment.keys.filter { key in
            ["FLIGHT_DECK_", "BEADS_", "BD_", "GIT_"].contains { key.hasPrefix($0) } || ["AGENT_NAME", "CODEX_THREAD_ID", "XDG_CONFIG_HOME", "ZDOTDIR"].contains(key)
        }
        for name in tied { set(name, nil) }
        set("HOME", home)
        set("PATH", "\(bin):/usr/bin:/bin:/usr/sbin:/sbin")
        set("FLIGHT_DECK_CONTROL_SOCKET", box.socket)
        set("FLIGHT_DECK_STATE_DIR", box.root.path)
        set("FLIGHTDECK_CLI", LockCLIRig.cli)

        // The project: its tests fail for each file that says "broken".
        try git.write("test.sh", "status=0\nfor file in *.txt; do\n  case $(cat \"$file\") in\n  *broken*) echo \"failed: $file\"; status=1 ;;\n  *) echo \"ok: $file\" ;;\n  esac\ndone\nexit $status\n")
        try git.write("shared.txt", Self.lines(1...12))
        for (path, text) in files { try git.write(path, text) }
        try git.write(".beads/.gitignore", "beads.db\n")
        br.keep(in: git.repo.appendingPathComponent(".beads"))
        try gate("sh ./test.sh")
        try LaneSettingsStore().save(settings, project: git.repo)
        try git.git("add", ".")
        try git.git("commit", "-qm", "the project")

        for plan in plans { intakes[plan.title] = try save(plan) }
        try await launch(isFirst: true)
        setup.approve(settings.commandDigest)
    }

    /// "line 1" to "line 12": far enough apart, two changes do not conflict.
    static func lines(_ numbers: ClosedRange<Int>, _ changed: [Int: String] = [:]) -> String {
        numbers.map { (changed[$0] ?? "line \($0)") + "\n" }.joined()
    }

    private func set(_ name: String, _ value: String?) {
        if before[name] == nil { before[name] = .some(ProcessInfo.processInfo.environment[name]) }
        if let value { setenv(name, value, 1) } else { unsetenv(name) }
    }

    func remove() async {
        release()
        if app != nil { await quit() }
        tasks.stop()
        for (name, value) in before { if let value { setenv(name, value, 1) } else { unsetenv(name) } }
        git.cleanUp()
        box.remove()
    }

    // MARK: The app

    /// Starts an app over what the last one saved.
    func launch(isFirst: Bool = false) async throws {
        app = App(self, sessions: sessions, restores: !isFirst)
        let store = app.store
        store.useSwarmService(app.swarm)
        store.restoreSwarmsIfPresent()
        store.flightControlRouting = RoutingServiceSupport.make(prefs: preferences)
        FlightControlComposition.install(on: store, preferences: preferences, usage: app.usage, commands: BrHandoffCommands(runner: br),
                                         logURL: box.root.appendingPathComponent("handoffs.jsonl"), allocator: app.usage.ledger, now: { [clock] in clock.now })
        let failure = await store.enableFlywheel(for: git.repo, reportingFailure: false)
        XCTAssertNil(failure)
        for (n, account) in accounts.enumerated() {
            app.usage.ingest(UsageReading(account: CapacityPreferences.accountRef(account), windows: [UsageWindow(name: "five_hour", utilization: 0.1 + Double(n) / 10, resetsAt: nil)],
                                          readAt: clock.now, source: "test", hardRejection: false))
        }
        try await app.harness.service.startLocal(at: URL(fileURLWithPath: box.socket))
        store.appNotice = { [unowned self] in told.append(($0, $1)); return true }
        // What the tabs of the last app show, as their agents' own records say it.
        for session in store.repos.flatMap(\.sessions) { app.show(session.id, .idle) }
        store.startSwarmReconciler()
        await settle()
    }

    /// The app is gone, as after a quit. Agents and tests go on.
    func quit(line: UInt = #line) async {
        await settle(line: line)
        await app.store.reapAllForQuit()
        app.harness.service.stop()
        weak var old = app.store
        app = nil
        for _ in 0..<1_000 where old != nil { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(old, "the old app still runs", line: line)
    }

    /// One running app.
    @MainActor
    final class App {
        let store: SessionStore
        let usage: UsageService
        let swarm: SwarmService
        let harness: FleetTestHarness
        private let watch = WatchClock(appIsActive: { true })
        private let spawner: BootingSpawner
        private var statuses: [UUID: SessionStatus] = [:]

        private final class Provider: SurfaceProvider {
            func makeSurface(_ config: Ghostty.SurfaceConfiguration) -> Ghostty.SurfaceView? { nil }
            func tick() {}
            var defaultFontSize: Float { 12 }
        }
        private struct Reporter: AgentLaunchFailureReporting { func report(_ error: AgentLaunchError) {} }

        fileprivate init(_ rig: LaneEndToEndRig, sessions: Sessions, restores: Bool) {
            let root = rig.box.root, clock = rig.clock, br = rig.br, preferences = rig.preferences
            var tools = FlywheelToolPaths.system
            tools.br = root.path + "/bin/br"
            let store = SessionStore(provider: Provider(), persistence: sessions, preferences: preferences, daemon: SessionDaemon(directory: root.appendingPathComponent("d")),
                                     flywheelSetup: rig.git.setup(br), flywheelObserveReads: FlywheelReadCommands(runner: br),
                                     intakesRoot: root.appendingPathComponent("intakes"), flywheelTools: tools, swarmsRoot: root)
            self.store = store
            store.now = { clock.now }
            store.launchFailureReporter = Reporter()
            store.notifier = rig.notifier
            store.injectorOverride = SpyInjector()
            store.injectionSettle = { $0() }
            store.transcriptsRootOverride = root.appendingPathComponent("transcripts")
            store.statusRootOverride = root.appendingPathComponent("status")
            store.hookEventDirectoryOverride = root.appendingPathComponent("events")
            store.codexIndexURLOverride = root.appendingPathComponent("session_index.jsonl")
            // Before the fleet's service is there, as in the app.
            if restores { XCTAssertTrue(store.restore()) }

            usage = UsageService(
                environment: UsageEnvironment(
                    sessions: { [weak store] in store?.repos.flatMap(\.sessions) ?? [] }, apiErrors: { [weak store] in store?.apiErrors ?? [:] },
                    accounts: { preferences.preferences.accounts }, resolvedAccountID: { _, stored in stored }, pools: { preferences.effectivePools },
                    usageDirectory: root.appendingPathComponent("usage", isDirectory: true),
                    codexRead: { _ in nil }, seatActivities: { [] }, notifier: { nil }, isSwarmSession: { _ in false }),
                ledger: CapacityLedger(now: { clock.now }), now: { clock.now })
            usage.reconfigure()

            harness = FleetTestHarness(store: store)
            harness.service.scopeLevel = { .full }
            store.controlSocket = URL(fileURLWithPath: rig.box.socket)
            store.controlSecret = harness.service.controlSecret

            let backend = BrSwarmBackend(runner: br)
            spawner = BootingSpawner(inner: StoreSwarmSpawner.live(store: store), backend: backend)
            swarm = SwarmService(store: SwarmStore(root: root), backend: backend, launcher: spawner, spawner: spawner, host: store,
                                 registry: store.routingCapabilities, clock: watch, now: { clock.now })
            // As `SessionStore.laneKeeper`, but for the Trash, which is the user's.
            let trash = root.appendingPathComponent("trash")
            swarm.laneKeeper = LaneKeeper(
                worktrees: LaneWorktree(trash: { url in
                    try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
                    try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent + "-" + UUID().uuidString))
                }),
                git: store.landingGit, settings: { [weak store] in store?.laneReadiness($0) ?? .notSetUp },
                setup: .live(gates: GateRunner(root: root.appendingPathComponent("lane-setup", isDirectory: true), limit: 3_600),
                             environment: { GateRunner.environment(base: await LandingGit.loginEnvironment(), shims: nil) }),
                laneStarted: { [weak store] in store?.laneVisibility.laneStarted(project: $0) },
                isStopped: { preferences.projectSettings($0).hasStoppedLanes })

            // A tab that opens, the Integrator's too, is ready for what is typed at it, and then at work.
            spawner.typing = { [weak self] in if self?.statuses[$0] == nil { self?.show($0, .idle) } }
            spawner.opened = { [weak self] in self?.show($0, .idle) }
            spawner.prompted = { [weak self, unowned rig] in rig.prompts[$0] = $1; self?.show($0, .busy) }
            spawner.discard = { [weak store] in store?.closeSession($0, recordingHistory: false) }
        }

        func show(_ tab: UUID, _ activity: SessionActivity?) {
            statuses[tab] = activity.map { SessionStatus(activity: $0) }
            store.applyRegistryForTesting(statuses)
        }

        func fire() {
            store.watchClock.fire()
            watch.fire()
        }
    }

    // MARK: Time

    /// Everything under way is done, but the tests and what agents do. What never ends fails its test, and
    /// does not hold up all the others.
    func settle(line: UInt = #line) async {
        let app = app!, (ends, end) = AsyncStream.makeStream(of: Bool.self)
        let work = Task {
            await app.store.swarmReconcilerIfStarted?.settle()
            await app.swarm.settle()
            await app.swarm.laneCode?.settle()
            await app.store.lockService.settle()
            await app.store.flightControlGraph?.landings?.service.settle()
            end.yield(true)
        }
        let timer = Task { if (try? await Task.sleep(for: .seconds(300))) != nil { end.yield(false) } }
        defer { work.cancel(); timer.cancel() }
        for await ended in ends {
            if !ended { XCTFail("something is still running after five minutes", line: line) }
            return
        }
    }

    /// `seconds` go by, the app's clock beats, and all that follows is done.
    func beat(_ seconds: TimeInterval = 5, line: UInt = #line) async {
        clock.advance(seconds)
        app.fire()
        await settle(line: line)
    }

    func beats(_ seconds: TimeInterval, line: UInt = #line) async { for _ in 0..<Int(seconds / 5) { await beat(line: line) } }

    /// Beats until it is so. The limit is of real time, for a Mac with much else to do. `wrong` says what has
    /// happened that must not, so that a test fails on that and not on the limit.
    func until(_ what: String, line: UInt = #line, unless wrong: () async throws -> String? = { nil }, _ done: () async throws -> Bool) async throws {
        let end = Date() + 420
        while try await !done() {
            if let wrong = try await wrong() {
                XCTFail("\(wrong), while the test waited for \(what). \(situation)", line: line)
                throw Late()
            }
            guard Date() < end else {
                XCTFail("never: \(what). \(situation)", line: line)
                throw Late()
            }
            await beat(line: line)
            try await Task.sleep(for: .milliseconds(80))
        }
    }

    var situation: String {
        (app?.swarm.allRecords ?? []).map { record in
            "\(record.laneRef?.branch ?? "main"): \(record.state), \(record.hold?.reason ?? "no hold"), \(record.banner ?? "no banner"), "
                + "\(record.agents.map { "\($0.agentName) \($0.state) \($0.task ?? "-")" }), waiting \(record.waiting.map { "\($0.task) \($0.reason)" }), "
                + (landings.view(record.id)?.line ?? "no landing")
        }.joined(separator: "\n") + "\ntasks: " + br.tasks.map { "\($0) \(br.status($0) ?? "?")" }.joined(separator: ", ")
            + "\n" + intakes.map { "\($0.key): \(app?.store.intakeService.intake($0.value)?.state.rawValue ?? "?") \(app?.store.intakeService.intake($0.value)?.failure ?? "")" }.joined(separator: ", ")
    }

    // MARK: The project's settings and tests

    var gateFile: String { box.root.path + "/gate.sh" }
    var settings: LaneSettings { LaneSettings(gate: "sh '\(gateFile)'", failurePattern: "^failed: (.+)$") }
    /// What the settings pane writes with.
    var setup: LaneSetupModel.Inputs { .live(project: project, preferences: preferences, lastLog: { nil }) }

    /// The test command notes the commit it runs on, waits while the test holds it, and runs `body`.
    private func gate(_ body: String) throws {
        try Data("git rev-parse HEAD >>'\(box.root.path)/ran'\nwhile [ -e '\(box.root.path)/hold' ]; do /bin/sleep 0.05; done\n\(body)\n".utf8)
            .write(to: URL(fileURLWithPath: gateFile))
    }
    /// The commits that were tested, in order.
    var tested: [String] { noted("ran") }
    func noted(_ name: String) -> [String] { (git.text(box.root.appendingPathComponent(name)) ?? "").split(separator: "\n").map(String.init) }
    /// Tests that start now go on until `release`.
    func hold() { FileManager.default.createFile(atPath: box.root.path + "/hold", contents: nil) }
    func release() { try? FileManager.default.removeItem(atPath: box.root.path + "/hold") }

    // MARK: Intakes

    /// On disk as a plan that waits for its review.
    private func save(_ plan: Plan) throws -> UUID {
        let own = Set(plan.tasks.map(\.id))
        var ops = plan.tasks.map { task in
            ChangeOp.createBead(NewBead(tempId: task.id, title: "Task \(task.id) of \(plan.title)", description: "Do \(task.id).", acceptance: "- done", estimateMinutes: 10))
        }
        for task in plan.tasks {
            for earlier in task.after { ops.append(.addEdge(from: .new(task.id), to: own.contains(earlier) ? .new(earlier) : .existing(earlier), kind: .blocks)) }
        }
        var intake = Intake(projectPath: project, intent: plan.title, createdAt: clock.now)
        intake.title = plan.title
        intake.state = .review
        intake.changeSet = ChangeSet(graphObservedAt: clock.now, ops: ops)
        try IntakeStore(root: box.root.appendingPathComponent("intakes")).save(intake)
        return intake.id
    }

    /// A person presses Release.
    func release(_ title: String, line: UInt = #line) async throws {
        let id = try XCTUnwrap(intakes[title], line: line), folder = IntakeStore(root: box.root.appendingPathComponent("intakes")).directory(for: id).appendingPathComponent("triage")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try IntakeJSON.encoder.encode(await IntakeGraphReader(runner: br).read(project: project)).write(to: folder.appendingPathComponent("graph.json"))
        await store.intakeService.release(id)
        XCTAssertEqual(store.intakeService.intake(id)?.state, .released, store.intakeService.intake(id)?.failure ?? "", line: line)
        await settle(line: line)
    }

    func record(_ title: String, line: UInt = #line) throws -> SwarmRecord {
        try XCTUnwrap(swarm.cardRecord(project: project, intake: XCTUnwrap(intakes[title], line: line)), "no swarm for \(title)", line: line)
    }
    func lane(_ title: String, line: UInt = #line) throws -> LaneRef { try XCTUnwrap(record(title, line: line).laneRef, "\(title) has no branch", line: line) }

    /// The word on the intake's row, and the lines of its card, as `LaneCardLines` draws them.
    func card(_ title: String, line: UInt = #line) throws -> (word: String?, lines: [String], needsYou: Bool) {
        // The row follows at the next beat.
        store.intakeService.syncExecution()
        let record = try record(title, line: line)
        let status = try store.intakeService.displayStatus(XCTUnwrap(store.intakeService.intake(XCTUnwrap(intakes[title], line: line)), line: line))
        let card = LaneCard(.init(record: record, landing: swarm.landings?.view(record.id), hasLog: swarm.landings?.log(record.id) != nil,
                                  waiting: status.waitingForCode.isEmpty == false ? status.waitingLine : nil, allTasksClosed: status.isEveryTaskClosed,
                                  hasFolder: record.state == .stopped && swarm.laneKeeper?.hasWorktree(record.checkout) == true), now: clock.now)
        return (status.execution?.word, card.lines.map(\.text), card.lines.contains(where: \.needsYou))
    }
    func stage(_ title: String) throws -> LandingStage? { try swarm.landings?.view(record(title).id).flatMap { LandingStage(rawValue: $0.stage) } }

    // MARK: Agents

    /// Waits for an agent to have the task, and to have been told so.
    @discardableResult
    func agent(on task: String, line: UInt = #line) async throws -> Agent {
        try await until("an agent on \(task)", line: line) { found(task) != nil }
        return try XCTUnwrap(found(task), line: line)
    }

    private func found(_ task: String) -> Agent? {
        for record in swarm.allRecords {
            guard let agent = record.agents.first(where: { $0.task == task && $0.state == .working }), br.assignee(task) == agent.agentName,
                  prompts[agent.session]?.contains(task) == true else { continue }
            return Agent(id: agent.session, name: agent.agentName, checkout: record.checkout)
        }
        return nil
    }

    /// A tab's own environment, as the app launches it, with the rig's home, tools and socket.
    func environment(of tab: UUID) throws -> [String: String] {
        let launched = store.launchEnvironment(for: try XCTUnwrap(store.session(for: tab)), adapter: ClaudeAdapter(), orphaned: false)
        return launched.merging(git.env.merging([
            "FLIGHT_DECK_CONTROL_SOCKET": box.socket, "FLIGHT_DECK_STATE_DIR": box.root.path, "FLIGHTDECK_CLI": LockCLIRig.cli,
            "PATH": "\(bin):\(git.bin.path):/usr/bin:/bin:/usr/sbin:/sbin",
        ]) { $1 }) { $1 }
    }

    /// Runs a script as a tab's agent, at work meanwhile and idle after it.
    @discardableResult
    func run(_ script: String, as tab: UUID, in folder: String, line: UInt = #line) async throws -> LockCLIRig.Run {
        app.show(tab, .busy)
        let run = try await box.run("/bin/sh", ["-c", "set -e\n" + script], cwd: URL(fileURLWithPath: folder), environment: environment(of: tab))
        XCTAssertEqual(run.status, 0, "\(script): \(run.stdout)\(run.stderr)", line: line)
        app.show(tab, .idle)
        return run
    }

    /// Asks with the hook that Claude runs before an edit, and writes the files once it has their locks.
    func edit(_ files: [String: String], as agent: Agent, line: UInt = #line) async throws {
        let hook = try XCTUnwrap(LockEndToEndRig.script)
        for (path, text) in files.sorted(by: { $0.key < $1.key }) {
            let file = agent.checkout + "/" + path
            let payload = try JSONSerialization.data(withJSONObject: ["cwd": agent.checkout, "tool_name": "Edit", "tool_input": ["file_path": file]])
            // A hook that a busy Mac answers too late lets the edit through with no lock.
            for _ in 0..<20 where !isLocked(path, by: agent) {
                try? FileManager.default.removeItem(at: box.marker)
                let run = try await box.run(hook, ["claude"], cwd: URL(fileURLWithPath: agent.checkout), stdin: .data(payload), environment: environment(of: agent.id))
                XCTAssertEqual(run.stdout, "", "\(path) was refused", line: line)
            }
            XCTAssertTrue(isLocked(path, by: agent), "\(path) is not locked: \(store.lockService.held(project: project))", line: line)
            try Data(text.utf8).write(to: URL(fileURLWithPath: file))
        }
    }

    private func isLocked(_ path: String, by agent: Agent) -> Bool {
        store.lockService.held(project: project).contains { $0.holder == agent.name && $0.pattern.hasSuffix(path) }
    }

    /// Commits these files through the project's hooks.
    func commit(_ files: [String], as agent: Agent, line: UInt = #line) async throws {
        let names = files.sorted().map { "'\($0)'" }.joined(separator: " ")
        try await run("git add -- \(names)\ngit commit -qm 'work of \(agent.name)' -- \(names)", as: agent.id, in: agent.checkout, line: line)
    }

    /// An agent does its whole task: edits, commits, closes, and its turn ends.
    @discardableResult
    func finish(_ task: String, _ files: [String: String], line: UInt = #line) async throws -> Agent {
        let agent = try await agent(on: task, line: line)
        try await edit(files, as: agent, line: line)
        try await commit(Array(files.keys), as: agent, line: line)
        try await close(task, as: agent, line: line)
        return agent
    }

    func close(_ task: String, as agent: Agent, line: UInt = #line) async throws {
        try await run("br close \(task)", as: agent.id, in: agent.checkout, line: line)
        XCTAssertEqual(br.status(task), "closed", line: line)
    }

    // MARK: The Integrator

    /// Waits for a question to the Integrator, and answers the tab with what it was asked.
    func question(line: UInt = #line) async throws -> (tab: UUID, text: String) {
        func asked() -> (tab: UUID, text: String)? {
            store.repos.flatMap(\.sessions).lazy.filter { SessionStore.isInLandingFolder($0) }.compactMap { [prompts] tab in prompts[tab.id].map { (tab.id, $0) } }.first
        }
        let before = try await merges().count
        try await until("a question to the Integrator", line: line, unless: { try await merges().count > before ? "it landed and nobody was asked" : nil }) { asked() != nil }
        return try XCTUnwrap(asked(), line: line)
    }

    /// Each `flightdeck landing …` that a question gives, whole.
    static func answers(in question: String) -> [String] {
        var found: [String] = [], isOpen = false
        for line in question.components(separatedBy: "\n") {
            if isOpen {
                found[found.count - 1] += "\n" + line
                isOpen = line != "LANDING_ANSWER"
            } else if line.hasPrefix("flightdeck landing ") {
                found.append(line)
                isOpen = line.hasSuffix("<<'LANDING_ANSWER'")
            }
        }
        return found
    }

    // MARK: What git has

    /// Runs git as a person would in a terminal, and answers what it said.
    @discardableResult
    func git(_ arguments: String..., in folder: String? = nil, line: UInt = #line) async throws -> String {
        let run = try await box.run("/usr/bin/git", arguments, cwd: URL(fileURLWithPath: folder ?? project), environment: git.env)
        XCTAssertEqual(run.status, 0, "git \(arguments): \(run.stderr)", line: line)
        return run.stdout.trimmingCharacters(in: .newlines)
    }
    /// Every `br` that anything here ran, by its arguments.
    var brRuns: [[String]] { tasks.asked }
    func main() async throws -> String { try await git("rev-parse", "refs/heads/main") }
    /// The file as main has it; nil when it has none.
    func onMain(_ path: String) async throws -> String? {
        let run = try await box.run("/usr/bin/git", ["show", "refs/heads/main:" + path], cwd: git.repo, environment: git.env)
        return run.status == 0 ? run.stdout : nil
    }
    /// The merges on main, newest first: each with its two parents and its subject.
    func merges() async throws -> [(commit: String, parents: [String], subject: String)] {
        try await git("log", "--first-parent", "--merges", "--format=%H%x09%P%x09%s", "main").split(separator: "\n").map { line in
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            return (parts[0], parts[1].split(separator: " ").map(String.init), parts[2])
        }
    }
    func bytes(_ path: String, in folder: String? = nil) -> Data? { FileManager.default.contents(atPath: (folder ?? project) + "/" + path) }
    /// What is not committed in the main checkout, the task store aside.
    func uncommitted() async throws -> [String] {
        try await git("status", "--porcelain", "--untracked-files=all", "--", ".", ":!.beads").split(separator: "\n").map(String.init).sorted()
    }
}

/// Answers each run of the `br` script from the table, so that agents, hooks and the app share one task store.
private final class TaskServer: @unchecked Sendable {
    private let folder: URL
    private let table: TaskTable
    private let timer: DispatchSourceTimer
    private let lock = NSLock()
    private var runs: [[String]] = []

    /// Every run of the `br` script so far, by its arguments.
    var asked: [[String]] { lock.lock(); defer { lock.unlock() }; return runs }

    init(table: TaskTable, folder: URL) throws {
        self.table = table
        self.folder = folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "task-server", qos: .userInitiated))
        timer.schedule(deadline: .now(), repeating: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.answer() }
        timer.resume()
    }
    func stop() { timer.cancel() }

    var script: String {
        """
        #!/bin/sh
        d=$(/usr/bin/mktemp -d '\(folder.path)/new.XXXXXXXX') || exit 1
        : >"$d/args"
        for a; do printf '%s\\0' "$a" >>"$d/args"; done
        asked=${d%/*}/asked.${d##*.}
        /bin/mv "$d" "$asked" || exit 1
        while [ ! -e "$asked/status" ]; do /bin/sleep 0.02; done
        /bin/cat "$asked/out"
        status=$(/bin/cat "$asked/status")
        /bin/rm -rf "$asked"
        exit "$status"

        """
    }

    private func answer() {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix("asked.") {
            let asked = folder.appendingPathComponent(name), status = asked.appendingPathComponent("status")
            guard !FileManager.default.fileExists(atPath: status.path), let data = try? Data(contentsOf: asked.appendingPathComponent("args")) else { continue }
            // Each argument ends with a NUL, and may be empty.
            let args = data.split(separator: 0, omittingEmptySubsequences: false).dropLast().map { String(decoding: $0, as: UTF8.self) }
            lock.lock(); runs.append(Array(args)); lock.unlock()
            let answer = table.answer("br", Array(args))
            try? Data(answer.stdout.utf8).write(to: asked.appendingPathComponent("out"))
            try? Data("\(answer.exitCode)\n".utf8).write(to: status, options: .atomic)
        }
    }
}
