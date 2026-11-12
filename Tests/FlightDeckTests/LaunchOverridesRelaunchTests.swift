import XCTest
@testable import FlightDeck

/// `flightdeck new --model M --effort E` starts one tab off its project's settings. Every
/// relaunch of that tab — a reopen, an app restart — has to start it on the same model.
@MainActor
final class LaunchOverridesRelaunchTests: XCTestCase {
    private final class FakePersistence: SessionPersisting {
        var stored: SessionSnapshot?
        func load() -> SessionSnapshot? { stored }
        func save(_ snapshot: SessionSnapshot) { stored = snapshot }
    }

    private let overrides = LaunchOverrides(model: "grok-4.7-build-fast", knobs: ["effort": "low"])
    private var project: URL!

    override func setUpWithError() throws {
        project = FileManager.default.temporaryDirectory
            .appendingPathComponent("overrides-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: project) }

    func testATabKeepsTheOverridesItWasStartedOnAndTheyApplyToItsResume() throws {
        let store = SessionStore(provider: nil, persistence: nil)
        let created = store.newSession(in: project, overrides: overrides, agent: .grok)
        let session = try XCTUnwrap(store.repos.flatMap(\.sessions).first { $0.id == created.id })
        XCTAssertEqual(session.launchOverrides, overrides)

        let options = store.options(for: session, project: session.workingDirectory)
        guard case .grok(let grok) = options else { return XCTFail("\(options)") }
        XCTAssertEqual(grok.model, "grok-4.7-build-fast")
        XCTAssertEqual(grok.effort, "low")
        let adapter = store.adapter(for: .grok, account: nil)
        let resume = adapter.resumeCommand(adapter.binding(for: session), session, options)
        XCTAssertTrue(resume.contains("-m 'grok-4.7-build-fast'") || resume.contains("-m grok-4.7-build-fast"), resume)
        XCTAssertTrue(resume.contains("--effort"), resume)
    }

    func testATabOnItsProjectsSettingsKeepsNoOverrides() throws {
        let store = SessionStore(provider: nil, persistence: nil)
        let created = store.newSession(in: project, overrides: LaunchOverrides(model: nil, knobs: [:]), agent: .grok)
        XCTAssertNil(store.repos.flatMap(\.sessions).first { $0.id == created.id }?.launchOverrides)
    }

    func testTheOverridesSurviveAnAppRestart() throws {
        let persistence = FakePersistence()
        let first = SessionStore(provider: nil, persistence: persistence)
        let created = first.newSession(in: project, overrides: overrides, agent: .grok)
        let entry = try XCTUnwrap(persistence.stored?.sessions.first { $0.id == created.id })
        XCTAssertEqual(entry.launchOverrides, overrides)

        let data = try JSONEncoder().encode(try XCTUnwrap(persistence.stored))
        let reloaded = FakePersistence()
        reloaded.stored = try JSONDecoder().decode(SessionSnapshot.self, from: data)
        let second = SessionStore(provider: nil, persistence: reloaded)
        _ = second.restore()
        XCTAssertEqual(second.repos.flatMap(\.sessions).first { $0.id == created.id }?.launchOverrides, overrides)
    }

    func testASnapshotFromBeforeThisFieldStillDecodes() throws {
        let json = #"{"sessions":[{"id":"0199C6A0-1111-7AAA-8BBB-00000000000A","title":"t","workingDirectory":"/tmp/proj"}],"sessionCounter":1}"#
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: Data(json.utf8))
        XCTAssertNil(snapshot.sessions.first?.launchOverrides)
    }
}
