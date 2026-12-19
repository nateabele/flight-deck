import XCTest
@testable import FlightDeck

/// What a guided tab is launched with, and the mark that tells a swarm worker from a tab a
/// person talks to.
@MainActor
final class GuideLaunchTests: XCTestCase {
    private final class MemoryPreferences: PreferencesPersisting {
        var stored: Preferences?
        func load() -> Preferences? { stored }
        func save(_ preferences: Preferences) { stored = preferences }
    }

    private final class FakePersistence: SessionPersisting {
        var stored: SessionSnapshot?
        func load() -> SessionSnapshot? { stored }
        func save(_ snapshot: SessionSnapshot) { stored = snapshot }
    }

    private static let script = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Resources/RouteShim/flightdeck-route-shim.sh")
    private static let keys = [GuideLaunch.guidedKey, GuideLaunch.explainKey, GuideLaunch.binKey, GuideLaunch.roleKey, "FD_GUIDE_ROOT"]

    private var temp: URL!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("guide launch \(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: temp) }

    // MARK: The pure half

    func testADeveloperTabGetsNothing() {
        let binary = URL(fileURLWithPath: "/b")
        XCTAssertEqual(GuideLaunch.environment(guided: false, explainMore: true, worker: false, guideBinary: binary), [:])
        XCTAssertEqual(GuideLaunch.tools(guided: false, guideBinary: binary), [:])
    }

    func testAGuidedTabGetsTheFlagAndTheBinary() {
        let binary = URL(fileURLWithPath: "/b")
        XCTAssertEqual(GuideLaunch.environment(guided: true, explainMore: false, worker: false, guideBinary: binary),
                       ["FD_GUIDED": "1", "FD_GUIDE_EXPLAIN": "normal", "FD_GUIDE_ROLE": "guide", "FLIGHTDECK_GUIDE_BIN": "/b"])
        XCTAssertEqual(GuideLaunch.environment(guided: true, explainMore: true, worker: false, guideBinary: binary)["FD_GUIDE_EXPLAIN"], "more")
        XCTAssertEqual(GuideLaunch.tools(guided: true, guideBinary: binary), ["fd-guide": binary])
    }

    func testASwarmWorkerIsMarked() {
        XCTAssertEqual(GuideLaunch.environment(guided: true, explainMore: false, worker: true, guideBinary: nil)["FD_GUIDE_ROLE"], "worker")
    }

    func testAGuidedTabIsToldWhereItsOffMarkerWouldBe() {
        let marker = URL(fileURLWithPath: "/state/guide-off/ab12")
        XCTAssertEqual(GuideLaunch.environment(guided: true, explainMore: false, worker: false, guideBinary: nil, offMarker: marker)["FD_GUIDE_OFF"],
                       "/state/guide-off/ab12")
        XCTAssertEqual(GuideLaunch.environment(guided: false, explainMore: false, worker: false, guideBinary: nil, offMarker: marker), [:])
    }

    /// A bundle without the tool still marks the tab as guided; it names no binary that is not there.
    func testWithoutABinaryNothingNamesOne() {
        XCTAssertNil(GuideLaunch.environment(guided: true, explainMore: false, worker: false, guideBinary: nil)["FLIGHTDECK_GUIDE_BIN"])
        XCTAssertEqual(GuideLaunch.tools(guided: true, guideBinary: nil), [:])
    }

    func testTheBundledBinaryIsFoundOnlyWhenItCanRun() throws {
        let fm = FileManager.default
        let app = temp.appendingPathComponent("Fake.app")
        let macOS = app.appendingPathComponent("Contents/MacOS")
        try fm.createDirectory(at: macOS, withIntermediateDirectories: true)
        let info = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": "test.fake", "CFBundlePackageType": "APPL"], format: .xml, options: 0)
        try info.write(to: app.appendingPathComponent("Contents/Info.plist"))
        let bundle = try XCTUnwrap(Bundle(url: app))
        XCTAssertNil(GuideLaunch.bundledBinary(bundle: bundle))

        let binary = macOS.appendingPathComponent("fd-guide")
        try Data("#!/bin/sh\n".utf8).write(to: binary)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: binary.path)
        XCTAssertNil(GuideLaunch.bundledBinary(bundle: bundle))

        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        XCTAssertEqual(GuideLaunch.bundledBinary(bundle: bundle)?.resolvingSymlinksInPath().path, binary.path)
    }

    // MARK: Through the store

    private func makeStore(persistence: SessionPersisting? = nil) -> SessionStore {
        let store = SessionStore(provider: nil, persistence: persistence,
                                 preferences: PreferencesStore(persistence: MemoryPreferences()))
        store.guideBinary = { URL(fileURLWithPath: "/Fake.app/Contents/MacOS/fd-guide") }
        store.delegationHooks = DelegationBootstrap(
            shims: RouteShims(root: temp.appendingPathComponent("route-shims"), script: Self.script), cli: nil)
        return store
    }

    private func environment(_ store: SessionStore, _ id: UUID) throws -> [String: String] {
        store.launchEnvironment(for: try XCTUnwrap(store.session(for: id)), adapter: ClaudeAdapter(), orphaned: false)
    }

    private func shimEntries(_ id: UUID) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: temp.appendingPathComponent("route-shims/\(id.uuidString)").path)
    }

    /// The store's own promise to everyone not using guided mode: nothing about their tabs moved.
    func testADeveloperProjectLaunchesExactlyAsItDidWithoutTheGuide() throws {
        let store = makeStore()
        let id = store.newSession(in: temp, swarmAgent: true).id
        let env = try environment(store, id)
        for key in Self.keys { XCTAssertNil(env[key], key) }
        XCTAssertEqual(try shimEntries(id), [])
        store.guideBinary = { nil }
        XCTAssertEqual(try environment(store, id), env)
    }

    func testAGuidedProjectsTabCarriesTheGuideAndCanRunIt() throws {
        let store = makeStore()
        store.preferences?.guideMode = .guidedExplain
        // A value typed into the Shell pane must not switch the gates off.
        store.preferences?.preferences.shell.environment[GuideLaunch.roleKey] = "worker"
        let id = store.newSession(in: temp).id
        let env = try environment(store, id)
        XCTAssertEqual(env["FD_GUIDED"], "1")
        XCTAssertEqual(env["FD_GUIDE_EXPLAIN"], "more")
        XCTAssertEqual(env["FD_GUIDE_ROLE"], "guide")
        XCTAssertEqual(env["FD_GUIDE_ROOT"], temp.path, "where the search for `.guide/` stops")
        XCTAssertEqual(env["FLIGHTDECK_GUIDE_BIN"], "/Fake.app/Contents/MacOS/fd-guide")
        let link = temp.appendingPathComponent("route-shims/\(id.uuidString)/fd-guide").path
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link), "/Fake.app/Contents/MacOS/fd-guide")
    }

    /// By the person's answer, not the project: someone who does not code sees the classic renderer and
    /// no question about it in every claude tab, and someone who codes keeps what claude gives them.
    func testOnlyAPersonWhoDoesNotCodeIsHeldToTheClassicRenderer() throws {
        let key = "CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN"
        let store = makeStore()
        let id = store.newSession(in: temp).id
        XCTAssertNil(try environment(store, id)[key])
        store.preferences?.setProjectSettings(temp.path, ProjectSettings(guided: true))
        XCTAssertNil(try environment(store, id)[key], "a coder with one guided project")
        for mode in [GuideMode.guided, .guidedExplain] {
            store.preferences?.guideMode = mode
            store.preferences?.preferences.shell.environment[key] = "0"
            XCTAssertEqual(try environment(store, id)[key], "1", "\(mode)")
        }
        store.preferences?.setProjectSettings(temp.path, ProjectSettings(guided: false))
        XCTAssertEqual(try environment(store, id)[key], "1", "guided mode off here; still not a coder")
    }

    // MARK: The worker mark

    /// A restored tab is relaunched before the swarm records are loaded, so the mark has to come
    /// back with the tab itself; without it every worker would wake up gated after a restart.
    func testAWorkerIsStillAWorkerAfterAnAppRestart() throws {
        let persistence = FakePersistence()
        let first = makeStore(persistence: persistence)
        let worker = first.newSession(in: temp, swarmAgent: true).id
        let person = first.newSession(in: temp).id
        let data = try JSONEncoder().encode(try XCTUnwrap(persistence.stored))
        XCTAssertNil(persistence.stored?.sessions.first { $0.id == person }?.swarmAgent, "absent for every ordinary tab")

        let reloaded = FakePersistence()
        reloaded.stored = try JSONDecoder().decode(SessionSnapshot.self, from: data)
        let second = makeStore(persistence: reloaded)
        second.preferences?.guideMode = .guided
        _ = second.restore()
        XCTAssertEqual(try environment(second, worker)["FD_GUIDE_ROLE"], "worker")
        XCTAssertEqual(try environment(second, person)["FD_GUIDE_ROLE"], "guide")
    }

    func testAWorkerReopenedAfterACloseIsStillAWorker() throws {
        let store = makeStore()
        let id = store.newSession(in: temp, swarmAgent: true).id
        store.closeSession(id)
        store.reopenLastClosed()
        XCTAssertEqual(store.session(for: id)?.isSwarmWorker, true)
    }

    /// A worker launched by a build from before the mark has only its intake stamp, which nothing
    /// but a swarm's agents ever get.
    func testATabStampedWithItsSwarmsIntakeIsAWorker() {
        var session = Session(title: "t", workingDirectory: "/p")
        XCTAssertFalse(session.isSwarmWorker)
        session.intake = UUID()
        XCTAssertTrue(session.isSwarmWorker)
    }

    func testASnapshotFromBeforeTheMarkStillDecodes() throws {
        let json = #"{"sessions":[{"id":"0199C6A0-1111-7AAA-8BBB-00000000000A","title":"t","workingDirectory":"/tmp/proj"}],"sessionCounter":1}"#
        let snapshot = try JSONDecoder().decode(SessionSnapshot.self, from: Data(json.utf8))
        XCTAssertNil(try XCTUnwrap(snapshot.sessions.first).swarmAgent)
    }
}
