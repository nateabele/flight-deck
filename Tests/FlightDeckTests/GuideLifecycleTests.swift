import FleetKit
import GuideKit
import IntakeKit
import XCTest
@testable import FlightDeck

/// Guided mode switched on or off under tabs that are already open, and the project it is looked up
/// by. Each tab is judged by what its shell was really given: the typed command and the environment.
@MainActor
final class GuideLifecycleTests: XCTestCase {
    private final class RecordingProvider: SurfaceProvider {
        var configs: [Ghostty.SurfaceConfiguration] = []
        func makeSurface(_ config: Ghostty.SurfaceConfiguration) -> Ghostty.SurfaceView? { configs.append(config); return nil }
        func tick() {}
        var defaultFontSize: Float { 12 }
    }

    private final class Daemons: DaemonControlling {
        var pids: [UUID: pid_t] = [:]
        func isLive(_ id: UUID) -> Bool { false }
        func isLive(socketPath: String) -> Bool { false }
        func daemonPID(_ id: UUID) -> pid_t? { pids[id] }
        func daemonPID(socketPath: String) -> pid_t? { nil }
        func terminate(_ id: UUID) {}
        func terminate(socketPath: String) {}
        func peerPID(socketPath: String) -> pid_t? { nil }
        func terminate(pid: pid_t, socketPath: String) {}
        func stop(_ id: UUID) {}
        func cont(_ id: UUID) {}
    }

    /// A shell (pid 2) under the tab's daemon (pid 1), running one command that is not an agent.
    private struct BusyShell: ProcessInspecting {
        func children(of ppid: pid_t) -> Set<pid_t> { [1: [2], 2: [999_999]][ppid] ?? [] }
        func descendants(of pid: pid_t) -> [ProcessIdentity] { [] }
        func startTime(of pid: pid_t) -> UInt64? { nil }
        func isAlive(_ identity: ProcessIdentity) -> Bool { false }
        func pgid(of pid: pid_t) -> pid_t? { nil }
    }

    private let provider = RecordingProvider(), daemons = Daemons()
    private let preferences = PreferencesStore(persistence: nil)
    private var temp: URL!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("guide lifecycle \(UUID().uuidString)")
        for name in ["home", "other"] {
            try FileManager.default.createDirectory(at: project(name), withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: temp) }

    private func project(_ name: String) -> URL { temp.appendingPathComponent(name) }

    private func makeStore() -> SessionStore {
        let store = SessionStore(provider: provider, preferences: preferences, daemonControl: daemons)
        store.transcriptsRootOverride = temp.appendingPathComponent("transcripts")
        store.guideBinary = { URL(fileURLWithPath: "/Fake.app/fd-guide") }
        store.guidePack = { nil }
        store.titleResolver = { _, _, done in done(nil) }
        store.homeFolder = project("home")   // never the real ~/Products
        return store
    }

    private func tabs(_ store: SessionStore) -> [Session] { store.repos.flatMap(\.sessions) }

    private func assertGuided(_ config: Ghostty.SurfaceConfiguration?, _ expected: Bool = true, line: UInt = #line) {
        XCTAssertEqual(config?.environmentVariables["FD_GUIDED"], expected ? "1" : nil, line: line)
        XCTAssertEqual(config?.initialInput?.contains("--permission-mode"), expected, config?.initialInput ?? "nothing typed", line: line)
    }

    // MARK: The first tab

    private var products: URL { project("home/Products") }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// The tab left after "No" to an untouched first tab that worked in `folder`.
    private func replacement(of folder: String = "home", answering mode: GuideMode = .guided) throws -> (SessionStore, Session) {
        let store = makeStore()
        preferences.preferences.guide = nil
        store.seedInitialSession(homeURL: project(folder))
        let first = try XCTUnwrap(tabs(store).first)
        assertGuided(provider.configs.last, false)
        FirstRun.answer(mode, in: preferences, for: store)
        XCTAssertEqual(tabs(store).count, 1)
        let tab = try XCTUnwrap(tabs(store).first)
        XCTAssertNotEqual(tab.id, first.id)
        XCTAssertEqual(store.selectedSessionID, tab.id)
        XCTAssertTrue(store.recentlyClosedSessions.isEmpty)
        store.reopenLastClosed()
        XCTAssertEqual(tabs(store).map(\.id), [tab.id], "nothing for ⌘⇧T to bring back either")
        XCTAssertTrue(preferences.firstRunAnswered)
        assertGuided(provider.configs.last)
        return (store, tab)
    }

    /// In the home folder the brief went to `~/.guide`, the next product's over it, and no file edit was
    /// approved. The second answer stands for a second product.
    func testAnsweringNoOpensEachProductInAFolderOfItsOwn() throws {
        for (mode, name) in [(GuideMode.guided, "First product"), (.guidedExplain, "First product 2")] {
            let (store, tab) = try replacement(answering: mode)
            let folder = products.appendingPathComponent(name)
            XCTAssertEqual(store.repos.map(\.url.path), [folder.path], "the home folder is gone from the sidebar")
            XCTAssertEqual(tab.workingDirectory, folder.path)
            XCTAssertEqual(provider.configs.last?.workingDirectory, folder.path)
            XCTAssertEqual(provider.configs.last?.environmentVariables["FD_GUIDE_ROOT"], folder.path)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [], "a plain folder, and no repository")
            let brief = GuideProject(root: folder)
            try FileManager.default.createDirectory(at: brief.guideDirectory, withIntermediateDirectories: true)
            try Data(name.utf8).write(to: brief.briefURL)
        }
        XCTAssertEqual(try String(contentsOf: GuideProject(root: products.appendingPathComponent("First product")).briefURL, encoding: .utf8), "First product")
        XCTAssertFalse(exists(project("home/.guide")))
    }

    // MARK: What is known of the folder

    private func trustScreen(_ folder: URL) -> String {
        "────\n Accessing workspace:\n\n \(folder.path)\n\n Quick safety check\n\n ❯ No, exit\n   Yes, I trust this folder\n\n Enter to confirm · Esc to cancel\n"
    }

    /// Only the folder Flight Deck made itself, in this run, and only while nothing is in it.
    func testOnlyAFolderJustMadeAndStillEmptyIsKnownToBeSafe() throws {
        let (store, tab) = try replacement(), spy = SpyInjector(), folder = URL(fileURLWithPath: tab.workingDirectory)
        store.injectorOverride = spy
        XCTAssertFalse(store.asksToTrustNewFolder(tab.id), "nothing is asked")
        spy.viewportOverride = trustScreen(folder)
        XCTAssertTrue(store.asksToTrustNewFolder(tab.id))
        spy.viewportOverride = trustScreen(project("other"))
        XCTAssertFalse(store.asksToTrustNewFolder(tab.id), "the question is about another folder")
        spy.viewportOverride = trustScreen(folder)
        try Data().write(to: folder.appendingPathComponent("from-somebody.txt"))
        XCTAssertFalse(store.asksToTrustNewFolder(tab.id))
        let other = store.newSession(in: project("other"))
        spy.viewportOverride = trustScreen(project("other"))
        XCTAssertFalse(store.asksToTrustNewFolder(other.id), "empty, and not made by Flight Deck")
    }

    func testWithNowhereToPutAProductTheGuidedTabStaysInTheHomeFolder() throws {
        try Data().write(to: products)
        let (store, tab) = try replacement()
        XCTAssertEqual(store.repos.map(\.url.path), [project("home").path])
        XCTAssertEqual(tab.workingDirectory, project("home").path)
    }

    /// `-FlightDeckSeedProjectDir`. The tab is in a project already.
    func testAFirstTabThatIsNotInTheHomeFolderStaysInItsProject() throws {
        let (_, tab) = try replacement(of: "other")
        XCTAssertEqual(tab.workingDirectory, project("other").path)
        XCTAssertFalse(exists(products))
    }

    func testAnsweringYesLeavesTheFirstTabAlone() {
        let store = makeStore()
        store.seedInitialSession(homeURL: project("home"))
        let before = tabs(store)
        FirstRun.answer(.developer, in: preferences, for: store)
        XCTAssertEqual(tabs(store), before)
        XCTAssertFalse(exists(products))
        XCTAssertEqual(provider.configs.count, 1)
        XCTAssertTrue(preferences.firstRunAnswered)
    }

    private func assertKeptBesideAGuidedTab(_ used: (SessionStore, Session) throws -> Void, line: UInt = #line) throws {
        let store = makeStore()
        preferences.preferences.guide = nil
        store.seedInitialSession(homeURL: project("home"))
        let first = try XCTUnwrap(tabs(store).first)
        try used(store, first)
        FirstRun.answer(.guided, in: preferences, for: store)
        XCTAssertEqual(tabs(store).map(\.id).first, first.id, line: line)
        XCTAssertEqual(tabs(store).count, 2, line: line)
        XCTAssertEqual(store.selectedSessionID, tabs(store).last?.id, line: line)
        XCTAssertEqual(store.repos.map(\.url.lastPathComponent), ["home", "First product"], line: line)
        assertGuided(provider.configs.last, line: line)
    }

    func testATabThatTookATurnIsKept() throws {
        try assertKeptBesideAGuidedTab { store, tab in
            let transcript = store.expectedTranscriptURL(for: tab, cwd: tab.transcriptDirectory)
            try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("{}\n".utf8).write(to: transcript)
        }
    }

    func testATabRunningSomethingElseIsKept() throws {
        try assertKeptBesideAGuidedTab { store, tab in
            self.daemons.pids[tab.id] = 1
            store.processInspector = BusyShell()
        }
    }

    /// No terminal could be made, with the display asleep: the person keeps the tab they have.
    func testTheFirstTabStaysWhenItsReplacementCannotBeOpened() {
        struct Asleep: DisplayInspecting { var isDrawable: Bool { false } }
        let store = makeStore()
        store.launchFailureReporter = SilentReporter()
        store.seedInitialSession(homeURL: project("home"))
        let before = tabs(store)
        store.display = Asleep()
        FirstRun.answer(.guided, in: preferences, for: store)
        XCTAssertEqual(tabs(store), before)
        XCTAssertEqual(try? FileManager.default.contentsOfDirectory(atPath: products.path), [], "no empty product left behind")
    }

    private struct SilentReporter: AgentLaunchFailureReporting { func report(_ error: AgentLaunchError) {} }

    // MARK: Switching off

    private var markers: URL { temp.appendingPathComponent("state/guide-off") }

    /// What a hook in the tab most recently launched would read now.
    private func hookIsGuided(_ environment: [String: String], in name: String) -> Bool {
        GuideContext.current(environment: environment, cwd: project(name)).guided
    }

    func testSwitchingOffReachesTheHooksOfOpenTabsAtOnceAndSwitchingOnAgainUndoesIt() throws {
        let store = makeStore()
        store.guideOff = GuideOffMarker(folder: markers)
        preferences.guideMode = .guided
        store.newSession(in: project("home"))
        let home = try XCTUnwrap(provider.configs.last?.environmentVariables)
        store.newSession(in: project("other"))
        let other = try XCTUnwrap(provider.configs.last?.environmentVariables)
        XCTAssertTrue(hookIsGuided(home, in: "home"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: markers.path), "nothing is off")

        preferences.setProjectSettings(project("home").path, ProjectSettings(guided: false))
        XCTAssertFalse(hookIsGuided(home, in: "home"))
        XCTAssertTrue(hookIsGuided(other, in: "other"))

        preferences.guideMode = .developer
        XCTAssertFalse(hookIsGuided(other, in: "other"))

        preferences.setProjectSettings(project("home").path, ProjectSettings(guided: true))
        XCTAssertTrue(hookIsGuided(home, in: "home"))
        XCTAssertFalse(hookIsGuided(other, in: "other"))
    }

    /// Guided again while it had no tab open, so nothing was watching it: the next launch clears it.
    func testATabLaunchedGuidedIsNeverBornSwitchedOff() throws {
        let store = makeStore(), marker = GuideOffMarker(folder: markers)
        store.guideOff = marker
        try marker.write(for: project("home").path)
        preferences.guideMode = .guided
        store.newSession(in: project("home"))
        XCTAssertTrue(hookIsGuided(try XCTUnwrap(provider.configs.last?.environmentVariables), in: "home"))
    }

    func testADeveloperGetsNoMarkerFolder() {
        let store = makeStore()
        store.guideOff = GuideOffMarker(folder: markers)
        store.newSession(in: project("home"))
        preferences.setProjectSettings(project("home").path, ProjectSettings(guided: false))
        preferences.preferences.terminalFontSize = 15
        preferences.guideMode = .developer
        store.newSession(in: project("home"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: markers.deletingLastPathComponent().path))
        XCTAssertNil(provider.configs.last?.environmentVariables["FD_GUIDE_OFF"])
    }

    // MARK: A project opened through a link

    /// The index and the agents name a project by its resolved path; its settings are kept under the
    /// path it was opened by.
    func testAResumedConversationGetsTheSettingsOfAProjectOpenedThroughALink() throws {
        let link = temp.appendingPathComponent("link"), real = project("home").resolvingSymlinksInPath()
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        preferences.setProjectSettings(link.path, ProjectSettings(guided: true))
        let store = makeStore()
        store.newSession(in: link)

        let id = try XCTUnwrap(store.openConversation(.resume(
            conversationID: UUID().uuidString, projectPath: real.path, title: "Resumed", agent: .claude,
            workingDirectory: real.path, transcriptPath: "")))
        assertGuided(provider.configs.last)
        let tab = try XCTUnwrap(store.session(for: id))
        XCTAssertEqual(tab.workingDirectory, link.path)
        XCTAssertEqual(tab.transcriptDirectory, real.path, "claude finds the conversation by the folder it runs in")
        XCTAssertEqual(provider.configs.last?.workingDirectory, real.path)
        XCTAssertEqual(store.repos.count, 1)

        store.newSession(in: real)
        assertGuided(provider.configs.last)
    }
}
