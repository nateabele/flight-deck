import FleetKit
import IntakeKit
import XCTest
@testable import FlightDeck

/// The app really runs landings: the composition builds the service and the Integrator, the socket reaches
/// them, and the Integrator's tab is set up for its work.
@MainActor
final class LandingWiringTests: XCTestCase {
    private var rig: L3IntegrationRig!

    override func setUp() async throws { rig = try L3IntegrationRig.standard() }
    override func tearDown() async throws {
        await rig?.swarm.settle()
        rig = nil
    }

    func testTheCompositionBuildsTheLandings() throws {
        let landings = try XCTUnwrap(rig.store.flightControlGraph?.landings)
        XCTAssertTrue(rig.swarm.landings === landings.service)
        XCTAssertNotNil(rig.swarm.hasUnlandedWork)
        XCTAssertTrue(landings.service.helper === landings.integrator)
        XCTAssertNil(LiveLandings.route(rig.routing, project: rig.projectURL.path), "no rule names that kind, so Claude")
        let root = rig.store.resolvedSwarmsRoot.path
        landings.service.clockTick()
        for made in ["landings", "landing-tests"] { XCTAssertFalse(FileManager.default.fileExists(atPath: root + "/" + made), made) }
    }

    func testTheIntegratorsTabReadsTheLogsAndUsesTheOneTaskStore() async throws {
        let project = rig.projectURL.path, folder = LaneNames.landing(checkout: project)
        for path in [folder, project + "/.beads"] { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(atPath: project + ".fc") }
        FileManager.default.createFile(atPath: project + "/.beads/beads.db", contents: nil)
        let made = await rig.store.openIntegrator(project: project, .init(agent: .claude, overrides: LaunchOverrides(model: nil, knobs: [:]), readable: ["/logs"]),
                                                  folder: folder)
        let id = try XCTUnwrap(made), session = try XCTUnwrap(rig.store.session(for: id))
        XCTAssertEqual(session.title, "Integrator")
        XCTAssertFalse(session.swarmAgent)
        XCTAssertEqual(session.transcriptDirectory, folder)
        XCTAssertTrue(rig.store.isInLandingFolder(id))
        // Also when the tab starts again.
        guard case .claude(let flags) = rig.store.options(for: session, project: project) else { return XCTFail() }
        XCTAssertEqual(flags.values["--add-dir"], .list(["/logs"]))
        let environment = rig.store.launchEnvironment(for: session, adapter: rig.store.adapter(for: .claude, account: session.accountID), orphaned: false)
        XCTAssertEqual(environment["BEADS_DB"], project + "/.beads/beads.db")
        XCTAssertNil(environment["FLIGHT_DECK_SWARM"])
        let other = rig.store.newSession(in: rig.projectURL)
        XCTAssertFalse(rig.store.isInLandingFolder(other.id), "one that came back in the main checkout")
        guard case .claude(let plain) = rig.store.options(for: other, project: project) else { return XCTFail() }
        XCTAssertNil(plain.values["--add-dir"])
    }

    func testReadableFoldersAreAddedToTheUsersOwn() {
        var overrides = LaunchOverrides(model: nil, knobs: [:])
        XCTAssertTrue(overrides.isEmpty)
        overrides.readable = ["/logs", "/mine"]
        XCTAssertFalse(overrides.isEmpty)
        guard case .supported(.claude(let flags)) = ClaudeLaunchOverrides.apply(overrides, to: .claude(FlagSet(values: ["--add-dir": .list(["/mine"])]))) else { return XCTFail() }
        XCTAssertEqual(flags.values["--add-dir"], .list(["/mine", "/logs"]))
        let old = try? JSONDecoder().decode(LaunchOverrides.self, from: Data(#"{"knobs":{}}"#.utf8))
        XCTAssertEqual(old, LaunchOverrides(model: nil, knobs: [:]), "a tab saved before them")
    }

    func testTheSocketReachesTheLandingsAsTheRightCaller() async throws {
        let harness = FleetTestHarness(store: rig.store)
        harness.service.scopeLevel = { .full }
        let socket = "/tmp/fdlw-\(UUID().uuidString.prefix(8)).sock"
        try await harness.service.startLocal(at: URL(fileURLWithPath: socket))
        defer { harness.service.stop() }
        func ask(_ op: String, as caller: String?) async -> String {
            let client = FleetClient(localCaller: caller)
            defer { client.disconnect() }
            let ready = expectation(description: "snapshot"), answered = expectation(description: "reply")
            var said = ""
            client.onFrame = { frame in
                switch frame {
                case .snapshot: ready.fulfill()
                case .landing(_, let reply): said = reply.text ?? reply.status; answered.fulfill()
                case .err(_, let code, _): said = code; answered.fulfill()
                default: break
                }
            }
            client.connect(toLocal: socket, lastSeq: 0)
            await fulfillment(of: [ready], timeout: 10)
            _ = client.send(FleetRequest.landing(WireLandingRequest(op: op)))
            await fulfillment(of: [answered], timeout: 10)
            return said
        }
        // codex runs its tabs' commands in one process, with no token when a person started it.
        let thread = "#codex-thread=" + UUID().uuidString.lowercased()
        let status = await ask("status", as: thread), person = await ask("resolved", as: nil), stranger = await ask("resolved", as: thread)
        XCTAssertEqual(status, LandingText.noBranches)
        XCTAssertNotEqual(person, "out_of_scope")
        XCTAssertEqual(stranger, "out_of_scope", "a thread of no tab is not a person")
        let tab = await ask("resolved", as: ControlEnvironment.token(for: UUID(), secret: harness.service.controlSecret))
        XCTAssertNotEqual(tab, "out_of_scope")
    }

    // MARK: Who says what

    private var projectKey: String { SwarmService.key(rig.projectURL.path) }

    /// The Integrator of the project, as the file names it, with a question open.
    private func integrator(_ tab: UUID) throws {
        let folder = rig.store.resolvedSwarmsRoot.appendingPathComponent("landings")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let question: [String: Any] = ["run": UUID().uuidString, "about": "x", "askedAt": 0]
        try JSONSerialization.data(withJSONObject: ["v": 1, "projects": [projectKey: ["session": tab.uuidString, "question": question]]])
            .write(to: folder.appendingPathComponent("agents.json"))
        let integrator = try XCTUnwrap(rig.store.flightControlGraph?.landings?.integrator)
        integrator.load()
        XCTAssertTrue(integrator.isIntegrator(tab, project: projectKey), "precondition")
    }

    /// A tab with no Flight Control name is the Integrator's too, and the rest of that event is not for it.
    func testTheIntegratorIsHeardWithNoIdentity() throws {
        let tab = rig.store.newSession(in: rig.projectURL)
        XCTAssertNil(tab.flywheelIdentity, "precondition")
        try integrator(tab.id)
        rig.store.apply(.outputSignals([.blocked("they cannot both hold")]), to: tab.id)
        let saved = try String(contentsOf: rig.store.resolvedSwarmsRoot.appendingPathComponent("landings/agents.json"), encoding: .utf8)
        XCTAssertTrue(saved.contains("they cannot both hold"), saved)
    }

    private final class Codex: CodexTransport {
        nonisolated static let thread = "01a01269-baa6-7493-8d15-8fa21bcb602b"
        var onLine: ((String) -> Void)?
        func send(_ line: String) {
            guard let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any], let id = object["id"] as? Int else { return }
            onLine?(object["method"] as? String == "thread/start"
                ? #"{"id":\#(id),"result":{"thread":{"id":"\#(Self.thread)","cwd":"/tmp","path":"/r/x.jsonl"}}}"# : #"{"id":\#(id),"result":{}}"#)
        }
    }

    /// codex runs all its tabs' commands in one process, under the token of whichever tab started it. The thread
    /// says whose command it is: here the Integrator's, under another tab's token.
    func testAnAnswerCountsAsTheTabsWhoseThreadItIs() async throws { try await answerAsAThread(socket: "/tmp/codex.sock") }

    /// Just launched, or reconnecting to codex. Only here do `lockCaller` and `controlCaller` differ for a tab's
    /// own thread: the second falls back to the tab whose token it is.
    func testAnAnswerCountsAsTheTabsWithNoConnectionToCodex() async throws { try await answerAsAThread(socket: nil) }

    private func answerAsAThread(socket path: String?) async throws {
        var adapter = CodexAdapter(rpc: CodexRPC(transport: Codex()), rolloutExists: { _ in true })
        adapter.sharedSocketPath = path
        let account = try XCTUnwrap(rig.preferences.account(for: .codex, project: rig.projectURL.path)?.id)
        for key in [account, nil] { rig.store.overrideAdapter(adapter, for: .codex, account: key) }
        let codex = try await rig.store.createSession(agent: .codex, in: rig.projectURL.path, selecting: false).get()
        try integrator(codex)
        var book = LandingBook()
        book.behind = ["fc/x"]
        LandingStore(root: rig.store.resolvedSwarmsRoot).save(book, project: projectKey)
        for _ in 0..<200 where !rig.store.lockService.isReady { try await Task.sleep(nanoseconds: 10_000_000) }
        let harness = FleetTestHarness(store: rig.store)
        harness.service.scopeLevel = { .full }
        let socket = "/tmp/fdlt-\(UUID().uuidString.prefix(8)).sock"
        try await harness.service.startLocal(at: URL(fileURLWithPath: socket))
        defer { harness.service.stop() }
        func ask(_ caller: String) async -> String {
            let client = FleetClient(localCaller: caller)
            defer { client.disconnect() }
            let ready = expectation(description: "snapshot"), answered = expectation(description: "reply")
            var said = ""
            client.onFrame = { frame in
                switch frame {
                case .snapshot: ready.fulfill()
                case .landing(_, let reply): said = reply.text ?? reply.status; answered.fulfill()
                case .err(_, let code, _): said = code; answered.fulfill()
                default: break
                }
            }
            client.connect(toLocal: socket, lastSeq: 0)
            await fulfillment(of: [ready], timeout: 10)
            _ = client.send(FleetRequest.landing(WireLandingRequest(op: "resolved", about: "x")))
            await fulfillment(of: [answered], timeout: 10)
            return said
        }
        let starter = ControlEnvironment.token(for: UUID(), secret: harness.service.controlSecret)
        let alone = await ask(starter), pinned = await ask(starter + "#codex-thread=" + Codex.thread)
        XCTAssertEqual(alone, LandingText.notYours)
        XCTAssertEqual(pinned, LandingText.questionIsOver, "it is the Integrator, and nothing is asked")
    }

    func testATabMayManageTheLandingsOfItsOwnProjectOnly() {
        let mine = rig.store.newSession(in: rig.projectURL).id, other = rig.store.newSession(in: rig.secondProjectURL).id
        func may(_ caller: ControlCaller, _ level: FlightControlScopeLevel) -> Bool { LiveLandings.mayManage(caller, rig.projectURL.path, in: rig.store, level: level) }
        XCTAssertTrue(may(.session(mine), .ownProject))
        XCTAssertFalse(may(.session(other), .ownProject))
        XCTAssertFalse(may(.session(UUID()), .ownProject), "a tab that is gone")
        XCTAssertTrue(may(.session(other), .followsLevel))
        XCTAssertTrue(may(.human, .ownProject))
    }

    /// A landing has no tab to go to.
    func testAClickOnALandingsNotificationOpensItsProject() throws {
        let service = try XCTUnwrap(rig.store.flightControlGraph?.landings?.service)
        let other = rig.store.newSession(in: rig.secondProjectURL), tab = rig.store.newSession(in: rig.projectURL)
        rig.store.selectSession(other.id)
        XCTAssertNil(service.intake(ofAlert: UUID()))
        let run = LandingRun(project: projectKey, intake: UUID(), swarm: UUID(), title: "t", branch: "fc/x", worktree: "/w", waves: [1], stage: .halted,
                             since: Date(), startedAt: Date(), reason: "r")
        var book = LandingBook()
        book.runs = [run]
        LandingStore(root: rig.store.resolvedSwarmsRoot).save(book, project: projectKey)
        service.clockTick()
        XCTAssertEqual(service.intake(ofAlert: run.id)?.intake, run.intake)
        rig.store.openAlert(run.id)
        XCTAssertEqual(rig.store.selectedProjectID, rig.store.projectID(ofSession: tab.id))
        rig.store.openAlert(other.id)
        XCTAssertEqual(rig.store.selectedSessionID, other.id)
    }

    /// The Integrator's tab, as the store knows it: idle itself, with a command of its own that goes on.
    func testAnIntegratorWithABackgroundCommandIsAtWork() async throws {
        let project = rig.projectURL.path, folder = LaneNames.landing(checkout: project)
        for path in [folder, project + "/.beads"] { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(atPath: project + ".fc") }
        let made = await rig.store.openIntegrator(project: project, .init(agent: .claude, overrides: LaunchOverrides(model: nil, knobs: [:])), folder: folder)
        let tab = try XCTUnwrap(made), integrator = try XCTUnwrap(rig.store.flightControlGraph?.landings?.integrator)
        rig.store.applyRegistryForTesting([tab: SessionStatus(activity: .idle)], backgroundWork: [])
        XCTAssertNil(integrator.atWork(project: projectKey))
        rig.store.applyRegistryForTesting([tab: SessionStatus(activity: .idle)], backgroundWork: [tab])
        XCTAssertEqual(integrator.atWork(project: projectKey)?.session, tab)
        rig.store.applyRegistryForTesting([tab: SessionStatus(activity: .idle, subagentCount: 1)], backgroundWork: [])
        XCTAssertEqual(integrator.atWork(project: projectKey)?.session, tab)
    }
}
