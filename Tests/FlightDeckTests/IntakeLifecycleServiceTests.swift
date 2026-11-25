import XCTest
import FleetKit
import IntakeKit
@testable import FlightDeck

@MainActor
private final class StillRunnerController: IntakeRunnerControlling {
    var socketDirectory: URL = FileManager.default.temporaryDirectory
    func ensureRunning(_ id: UUID) -> Result<Void, RunnerStartError> { .success(()) }
    func isRunning(_ id: UUID, tape: Tape?) -> Bool { false }
    func reap(_ id: UUID) {}
    func socketPath(for id: UUID) -> String {
        socketDirectory.appendingPathComponent("intake-\(id.uuidString.lowercased()).sock").path
    }
}

private final class SilentRunner: FlywheelProcessRunner, @unchecked Sendable {
    func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) { ("", 127) }
}

private final class InertHeadless: HeadlessRunner, @unchecked Sendable {
    func run(_ command: (executable: String, arguments: [String], unsetEnvironment: [String]),
             cwd: URL) async throws -> (stdout: Data, stderr: String, exitCode: Int32) { (Data(), "", 1) }
}

/// Discard, Archive and Unarchive as the Mac applies them over the wire: the preconditions the
/// desktop's controls enforce, a named refusal for each state they refuse, and one effect per
/// token. Every intake here is a fixture in a temporary directory.
@MainActor
final class IntakeLifecycleServiceTests: XCTestCase {
    private var root: URL!
    private let runner = StillRunnerController()

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("IntakeLifecycle-\(UUID())", isDirectory: true)
        runner.socketDirectory = root
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func makeService() async -> IntakeService {
        let svc = IntakeService(store: IntakeStore(root: root), headless: InertHeadless(), processRunner: SilentRunner(),
                                triageSettings: TriageSettings(agent: .codex, model: "m1", effort: "high"),
                                availableModels: .defaults, runner: runner,
                                inject: { _, _, _, _ in true }, hasSession: { _, _ in false },
                                now: { Date(timeIntervalSince1970: 1_800_000_000) },
                                readFile: { try? Data(contentsOf: $0) }, announce: { _ in })
        await svc.launchRecovery?.value
        return svc
    }

    @discardableResult
    private func seed(_ state: IntakeState) throws -> Intake {
        var i = Intake(projectPath: "/p", intent: "Plan the thing")
        i.state = state
        try IntakeStore(root: root).save(i)
        return i
    }

    private static let discardable: [IntakeState] = [.triaging, .needsAnswers, .awaitingChoice, .parked, .review, .failed, .interrupted]

    func testDiscardIsAllowedInEveryStateTheDesktopOffersItIn() async throws {
        for state in Self.discardable {
            let i = try seed(state)
            let svc = await makeService()
            XCTAssertNil(svc.phoneDiscard(i.id, token: UUID()), "\(state)")
            XCTAssertEqual(svc.intake(i.id)?.state, .discarded, "\(state)")
        }
    }

    func testDiscardIsRefusedWhereTheDesktopRefusesIt() async throws {
        let expected: [(IntakeState, String)] = [
            (.releasing, "release_in_progress"), (.released, "intake_released"),
            (.partiallyReleased, "intake_released"), (.discarded, "intake_moved_on"),
        ]
        for (state, code) in expected {
            let i = try seed(state)
            let svc = await makeService()
            svc.setStateForTesting(i.id, state)
            XCTAssertEqual(svc.phoneDiscard(i.id, token: UUID()), code, "\(state)")
            XCTAssertEqual(svc.intake(i.id)?.state, state, "a refusal changes nothing: \(state)")
        }
        let svc = await makeService()
        XCTAssertEqual(svc.phoneDiscard(UUID(), token: UUID()), "unknown_intake")
    }

    /// The same token is a replay: it is acked and does nothing, even after the state it was
    /// refused in would have said otherwise. A refusal does not burn its token.
    func testDiscardIsIdempotentPerToken() async throws {
        let i = try seed(.review)
        let busy = try seed(.releasing)
        let svc = await makeService()
        svc.setStateForTesting(busy.id, .releasing)
        let token = UUID()
        XCTAssertNil(svc.phoneDiscard(i.id, token: token))
        XCTAssertNil(svc.phoneDiscard(i.id, token: token), "replay is acked")
        XCTAssertEqual(svc.phoneDiscard(i.id, token: UUID()), "intake_moved_on", "a new token sees the new state")

        let refused = UUID()
        XCTAssertEqual(svc.phoneDiscard(busy.id, token: refused), "release_in_progress")
        XCTAssertEqual(svc.phoneDiscard(busy.id, token: refused), "release_in_progress", "a refusal does not burn its token")
    }

    /// A token is one op's: archive then unarchive under the same token applies both.
    func testATokenIsRememberedPerOp() async throws {
        let i = try seed(.shaping)
        let svc = await makeService()
        let token = UUID()
        XCTAssertNil(svc.phoneArchive(i.id, token: token))
        XCTAssertTrue(svc.isArchived(i.id))
        XCTAssertNil(svc.phoneUnarchive(i.id, token: token))
        XCTAssertFalse(svc.isArchived(i.id), "the unarchive was applied, not acked as the archive's replay")
    }

    func testArchiveWorksInAnyStateButReleasingAndDiscarded() async throws {
        for state in Self.discardable + [.shaping, .released, .partiallyReleased] {
            let i = try seed(state)
            let svc = await makeService()
            XCTAssertNil(svc.phoneArchive(i.id, token: UUID()), "\(state)")
            XCTAssertTrue(svc.isArchived(i.id), "\(state)")
        }
        let releasing = try seed(.releasing)
        let discarded = try seed(.discarded)
        let svc = await makeService()
        svc.setStateForTesting(releasing.id, .releasing)
        XCTAssertEqual(svc.phoneArchive(releasing.id, token: UUID()), "release_in_progress")
        XCTAssertFalse(svc.isArchived(releasing.id))
        XCTAssertEqual(svc.phoneArchive(discarded.id, token: UUID()), "intake_moved_on")
        XCTAssertEqual(svc.phoneArchive(UUID(), token: UUID()), "unknown_intake")
    }

    /// "Stop and archive?" is asked while `isRoundRunning`: shaping with a running tape. Without the
    /// yes the intake is untouched and the token is not burned; with it the round is stopped.
    func testARunningRoundIsOnlyArchivedOnTheYes() async throws {
        var i = Intake(projectPath: "/p", intent: "Plan the thing")
        i.state = .shaping
        i.chosenPreset = .fullPlan
        i.roundConfig = PresetExpansion.config(for: .fullPlan, available: .defaults)
        try IntakeStore(root: root).save(i)
        let tapes = TapeStore(intakeDirectory: IntakeStore(root: root).directory(for: i.id))
        var tape = tapes.loadTape()
        tape.status = .running
        tape.roundInProgress = PlannedRound(stage: .refine, round: 1, major: false)
        tape.heartbeat = Date()
        try tapes.saveTape(tape)
        let svc = await makeService()
        svc.pollTapes()
        XCTAssertTrue(svc.isRoundRunning(i.id), "the fixture is the desktop's running case")

        let token = UUID()
        XCTAssertEqual(svc.phoneArchive(i.id, token: token), "round_running")
        XCTAssertFalse(svc.isArchived(i.id))
        XCTAssertNil(svc.phoneArchive(i.id, token: token, stopRunning: true), "the same token carries the yes")
        XCTAssertTrue(svc.isArchived(i.id))
    }

    func testArchivedListsOnlyThisProjectsArchivedIntakesNewestFirst() async throws {
        let mine = try seed(.released)
        let kept = try seed(.review)
        var other = Intake(projectPath: "/elsewhere", intent: "Other")
        other.state = .review
        try IntakeStore(root: root).save(other)
        let svc = await makeService()
        XCTAssertEqual(svc.phoneArchivedIntakes(project: "/p"), [])
        XCTAssertNil(svc.phoneArchive(mine.id, token: UUID()))
        XCTAssertNil(svc.phoneArchive(other.id, token: UUID()))
        let listed = svc.phoneArchivedIntakes(project: "/p")
        XCTAssertEqual(listed.map(\.id), [mine.id], "not the active one, not another project's")
        XCTAssertEqual(listed.first?.state, "released")
        XCTAssertFalse(listed.first?.title.isEmpty ?? true)
        XCTAssertNotNil(listed.first?.archivedAt)
        _ = kept
        XCTAssertNil(svc.phoneUnarchive(mine.id, token: UUID()))
        XCTAssertEqual(svc.phoneArchivedIntakes(project: "/p"), [])
    }

    func testArchiveAndUnarchiveRoundTripAndAreIdempotentByStateAndToken() async throws {
        let i = try seed(.released)
        let svc = await makeService()
        let token = UUID()
        XCTAssertNil(svc.phoneArchive(i.id, token: token))
        XCTAssertNil(svc.phoneArchive(i.id, token: token), "same token")
        XCTAssertNil(svc.phoneArchive(i.id, token: UUID()), "already archived is an ack")
        XCTAssertTrue(svc.isArchived(i.id))
        XCTAssertTrue(IntakeStore(root: root).isArchived(id: i.id), "the marker is on disk")

        XCTAssertNil(svc.phoneUnarchive(i.id, token: UUID()))
        XCTAssertFalse(svc.isArchived(i.id))
        XCTAssertFalse(IntakeStore(root: root).isArchived(id: i.id))
        XCTAssertNil(svc.phoneUnarchive(i.id, token: UUID()), "not archived is an ack")
        XCTAssertEqual(svc.phoneUnarchive(UUID(), token: UUID()), "unknown_intake")
    }
}

/// `project.flightControl` and the three intake ops through the real `FleetService` arm over a
/// real socket: the toggle has to reach the same preferences the Settings and the project menu
/// write, by the same store methods.
@MainActor
final class FlightControlToggleWireTests: XCTestCase {
    private final class Runner: FlywheelProcessRunner, @unchecked Sendable {
        let exitCode: Int32
        init(exitCode: Int32) { self.exitCode = exitCode }
        func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) {
            ("", exitCode)
        }
    }

    private final class SpyReporter: AgentLaunchFailureReporting {
        var reported: [AgentLaunchError] = []
        func report(_ error: AgentLaunchError) { reported.append(error) }
    }

    private var harness: FleetTestHarness!
    private var client: FleetClient!
    private var repo: URL!
    private var intakes: URL!

    override func setUp() {
        super.setUp()
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("FlightControlToggle-\(UUID())", isDirectory: true)
        repo = base.appendingPathComponent("repo", isDirectory: true)
        intakes = base.appendingPathComponent("intakes", isDirectory: true)
        // `.beads` makes it a flywheel project, so on is the hook install and not the bootstrap.
        for sub in [".git/hooks", ".beads"] {
            try? FileManager.default.createDirectory(at: repo.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        try? FileManager.default.createDirectory(at: intakes, withIntermediateDirectories: true)
    }

    override func tearDown() {
        client?.disconnect()
        client = nil
        harness = nil
        try? FileManager.default.removeItem(at: repo.deletingLastPathComponent())
        super.tearDown()
    }

    private func send(_ command: FleetCommand) async throws -> ServerFrame {
        let answered = expectation(description: "answered")
        var reply: ServerFrame?
        var sent = 0
        client = FleetClient(key: harness.key)
        client.onFrame = { frame in
            if let cid = frame.correlationID, cid == sent { reply = frame; answered.fulfill() }
        }
        client.onReady = { [weak self] in sent = self?.client.send(command) ?? 0 }
        client.connect(to: try harness.service.loopbackEndpoint(), lastSeq: 0)
        await fulfillment(of: [answered], timeout: 15)
        client.disconnect()
        return try XCTUnwrap(reply)
    }

    private func sendRequest(_ request: FleetRequest) async throws -> ServerFrame {
        let answered = expectation(description: "answered")
        var reply: ServerFrame?
        var sent = 0
        client = FleetClient(key: harness.key)
        client.onFrame = { frame in
            if let cid = frame.correlationID, cid == sent { reply = frame; answered.fulfill() }
        }
        client.onReady = { [weak self] in sent = self?.client.send(request) ?? 0 }
        client.connect(to: try harness.service.loopbackEndpoint(), lastSeq: 0)
        await fulfillment(of: [answered], timeout: 15)
        client.disconnect()
        return try XCTUnwrap(reply)
    }

    private func makeStore(setupExit: Int32 = 0) -> (SessionStore, PreferencesStore, SpyReporter) {
        let prefs = PreferencesStore(persistence: PreferencesStoreTests.MemoryPersistence())
        let store = SessionStore(provider: nil, persistence: SessionPersistenceTests.FakePersistence(), preferences: prefs,
                                 flywheelSetup: FlywheelSetup(runner: Runner(exitCode: setupExit), amPath: "am"),
                                 intakesRoot: intakes)
        let reporter = SpyReporter()
        store.launchFailureReporter = reporter
        store.newSession(in: repo)
        return (store, prefs, reporter)
    }

    private func enabled(_ prefs: PreferencesStore, _ store: SessionStore) -> Bool {
        prefs.projectSettings(store.repos[0].url.path).flywheelEnabled == true
    }

    func testOnReachesPreferencesAndOffClearsThemAgain() async throws {
        let (store, prefs, reporter) = makeStore()
        harness = FleetTestHarness(store: store)
        try await harness.start()
        let project = store.repos[0].id

        let on = try await send(.setFlightControl(project: project, enabled: true))
        guard case .ack = on else { return XCTFail("\(on)") }
        XCTAssertTrue(enabled(prefs, store))
        XCTAssertTrue(reporter.reported.isEmpty)

        let again = try await send(.setFlightControl(project: project, enabled: true))
        guard case .ack = again else { return XCTFail("already on is an ack: \(again)") }

        let off = try await send(.setFlightControl(project: project, enabled: false))
        guard case .ack = off else { return XCTFail("\(off)") }
        XCTAssertFalse(enabled(prefs, store))

        let offAgain = try await send(.setFlightControl(project: project, enabled: false))
        guard case .ack = offAgain else { return XCTFail("already off is an ack: \(offAgain)") }
    }

    func testAFailedSetupAnswersWithItsWordsAndLeavesItOffWithoutAnAlert() async throws {
        let (store, prefs, reporter) = makeStore(setupExit: 1)
        harness = FleetTestHarness(store: store)
        try await harness.start()

        let reply = try await send(.setFlightControl(project: store.repos[0].id, enabled: true))
        guard case .err(_, let code, let message) = reply else { return XCTFail("\(reply)") }
        XCTAssertEqual(code, "flight_control_setup_failed")
        XCTAssertFalse((message ?? "").isEmpty)
        XCTAssertFalse(enabled(prefs, store))
        XCTAssertTrue(reporter.reported.isEmpty, "the caller is told; no alert on the Mac")
    }

    func testAnUnknownProjectIsRefused() async throws {
        let (store, _, _) = makeStore()
        harness = FleetTestHarness(store: store)
        try await harness.start()
        let reply = try await send(.setFlightControl(project: UUID(), enabled: true))
        guard case .err(_, let code, _) = reply else { return XCTFail("\(reply)") }
        XCTAssertEqual(code, "unknown_project")
    }

    /// Turning it on is what `intake.create` was refusing for: the same project now accepts one.
    func testTheToggleIsWhatIntakeCreateReadsAndTheIntakeOpsAreRefusedByName() async throws {
        let (store, _, _) = makeStore()
        harness = FleetTestHarness(store: store)
        try await harness.start()
        let project = store.repos[0].id

        let before = try await send(.intakeCreate(id: UUID(), token: UUID(), project: project, intent: ""))
        guard case .err(_, let off, _) = before else { return XCTFail("\(before)") }
        XCTAssertEqual(off, "no_flight_control")
        _ = try await send(.setFlightControl(project: project, enabled: true))
        let after = try await send(.intakeCreate(id: UUID(), token: UUID(), project: project, intent: "  "))
        guard case .err(_, let on, _) = after else { return XCTFail("\(after)") }
        XCTAssertEqual(on, "empty_intent", "past the Flight Control check")

        let listed = try await sendRequest(.intakeArchived(project: project))
        guard case .archivedIntakes(_, let none) = listed else { return XCTFail("\(listed)") }
        XCTAssertEqual(none, [])
        let unknownProject = try await sendRequest(.intakeArchived(project: UUID()))
        guard case .err(_, let unknownCode, _) = unknownProject else { return XCTFail("\(unknownProject)") }
        XCTAssertEqual(unknownCode, "unknown_project")

        for command in [FleetCommand.intakeDiscard(id: UUID(), token: UUID()), .intakeArchive(id: UUID(), token: UUID()),
                        .intakeUnarchive(id: UUID(), token: UUID())] {
            let reply = try await send(command)
            guard case .err(_, let code, _) = reply else { return XCTFail("\(reply)") }
            XCTAssertEqual(code, "unknown_intake")
        }
    }

    func testControlScopeDecidesEveryNewCommand() {
        let me = UUID()
        let commands: [FleetCommand] = [.intakeDiscard(id: UUID(), token: UUID()), .intakeArchive(id: UUID(), token: UUID()),
                                        .intakeUnarchive(id: UUID(), token: UUID()),
                                        .setFlightControl(project: UUID(), enabled: true)]
        for command in commands {
            XCTAssertTrue(ControlScope.permits(command, level: .full, caller: .session(me)), "\(command)")
            XCTAssertTrue(ControlScope.permits(command, level: .ownSession, caller: .human), "\(command)")
            XCTAssertFalse(ControlScope.permits(command, level: .ownSession, caller: .session(me)), "\(command)")
            XCTAssertFalse(ControlScope.permits(command, level: .full, caller: .intakeRunner(UUID())), "\(command)")
        }
        let read = FleetRequest.intakeArchived(project: UUID())
        XCTAssertTrue(ControlScope.permits(read, level: .ownSession, caller: .session(me)), "a read, like the other intake reads")
        XCTAssertFalse(ControlScope.permits(read, level: .full, caller: .intakeRunner(UUID())))
    }
}
