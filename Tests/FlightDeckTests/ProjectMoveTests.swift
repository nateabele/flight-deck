import XCTest
@testable import FleetKit
@testable import FlightDeck

/// `flightdeck move`: a tab's conversation moved into another project, in the same tab. On
/// 2026-11-07 the only way to do it was by hand: close the tab, move the transcript between
/// `~/.claude/projects` directories, and `/resume` it in a tab opened in the other project.
/// Filing alone (a sidebar drag, `flightdeck open --project`) leaves `claude` running in the old
/// directory, so the conversation still lives there.
@MainActor
final class ProjectMoveTests: XCTestCase {
    private final class Daemons: DaemonControlling {
        var terminated: [UUID] = []
        func isLive(_ id: UUID) -> Bool { false }
        func isLive(socketPath: String) -> Bool { false }
        func daemonPID(_ id: UUID) -> pid_t? { 99_999_999 }
        func daemonPID(socketPath: String) -> pid_t? { nil }
        func terminate(_ id: UUID) { terminated.append(id) }
        func terminate(socketPath: String) {}
        func peerPID(socketPath: String) -> pid_t? { nil }
        func terminate(pid: pid_t, socketPath: String) {}
        func stop(_ id: UUID) {}
        func cont(_ id: UUID) {}
    }

    private final class Provider: SurfaceProvider {
        var configs: [Ghostty.SurfaceConfiguration] = []
        func makeSurface(_ config: Ghostty.SurfaceConfiguration) -> Ghostty.SurfaceView? { configs.append(config); return nil }
        func tick() {}
        var defaultFontSize: Float { 12 }
    }

    /// An idle claude screen with `draft` in its composer.
    private final class Composer: TextInjecting {
        let row: String
        init(_ draft: String = "") { row = draft.isEmpty ? "❯" : "❯\u{a0}\(draft)" }
        func sendText(_ text: String) {}
        func sendReturn() {}
        func sendKillLine() {}
        func sendYank() {}
        func sendArrowDown() {}
        func sendArrowUp() {}
        func sendTab() {}
        func sendEscape() {}
        func sendCharacterKey(_ character: Character) {}
        func sendControlKey(_ letter: Character) {}
        func readViewport() -> String? {
            let rule = String(repeating: "─", count: 40)
            return [rule, row, rule, "  ? for shortcuts"].joined(separator: "\n")
        }
    }

    /// Asleep, and a waker that cannot wake it: the display a Mac has overnight.
    private final class SleepingDisplay: DisplayInspecting, @unchecked Sendable { var isDrawable = false }
    private final class UnwakeableDisplay: DisplayWaking, @unchecked Sendable {
        private(set) var calls = 0
        func wakeAndWaitForDrawable(timeout: TimeInterval) -> Bool { calls += 1; return false }
        func wakeAndWaitForDrawable(timeout: TimeInterval) async -> Bool { calls += 1; return false }
    }

    private final class Notices: Notifying {
        var posted: [(title: String, body: String)] = []
        func requestAuthorization() {}
        func notify(sessionID: UUID, title: String, subtitle: String, body: String) { posted.append((title, body)) }
        func withdraw(sessionID: UUID) {}
    }

    private var suite: URL!
    private var retained: [AnyObject] = []

    override func setUpWithError() throws {
        suite = FileManager.default.temporaryDirectory
            .appendingPathComponent("project-move-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: suite, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: suite)
        retained.removeAll()
    }

    private func dir(_ name: String) -> URL {
        let url = suite.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private struct Rig {
        let store: SessionStore
        let daemons: Daemons
        let provider: Provider
        let tab: Session
        let from: URL
        let to: URL
        let root: URL
    }

    /// A claude tab in `from`, idle, with a transcript and a sidecar folder; `to` is open too.
    private func rig(draft: String = "") throws -> Rig {
        let daemons = Daemons(), provider = Provider()
        retained.append(provider)
        let store = SessionStore(provider: provider, persistence: nil,
                                 preferences: PreferencesStore(persistence: nil), daemonControl: daemons)
        let root = dir("projects")
        store.transcriptsRootOverride = root
        store.statusRootOverride = dir("status")
        store.hookEventDirectoryOverride = dir("hooks")
        store.titleResolver = { _, _, done in done(nil) }
        store.accountSwitchDelay = .zero
        store.accountSwitchGrace = .zero
        store.accountSwitchWindDownLimit = .zero
        store.injectorOverride = Composer(draft)
        let from = dir("from"), to = dir("to")
        let tab = store.newSession(in: from)
        _ = store.newSession(in: to)
        store.apply(.activity(.idle), to: tab.id)
        let transcript = transcriptURL(tab, in: tab.transcriptDirectory, root: root)
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "{\"turn\":1}\n".write(to: transcript, atomically: true, encoding: .utf8)
        let sidecar = transcript.deletingLastPathComponent()
            .appendingPathComponent(tab.pinnedConversationID.uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: sidecar, withIntermediateDirectories: true)
        try "spilled".write(to: sidecar.appendingPathComponent("tool-result.txt"), atomically: true, encoding: .utf8)
        return Rig(store: store, daemons: daemons, provider: provider, tab: tab, from: from, to: to, root: root)
    }

    private func transcriptURL(_ tab: Session, in directory: String, root: URL) -> URL {
        ClaudeSession.transcriptURL(sessionID: tab.pinnedConversationID, workingDirectory: directory, projectsRoot: root)
    }

    private func session(_ rig: Rig) -> Session? {
        rig.store.repos.flatMap(\.sessions).first { $0.id == rig.tab.id }
    }

    private func project(of rig: Rig) -> String? {
        rig.store.repos.first { $0.sessions.contains { $0.id == rig.tab.id } }?.url.path
    }

    private func settle(_ rig: Rig) async {
        for _ in 0..<2000 where rig.store.rollingOver.contains(rig.tab.id) { try? await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertFalse(rig.store.rollingOver.contains(rig.tab.id), "the move finished")
    }

    func testAMoveCarriesTheTranscriptAndResumesTheAgentInTheNewProject() async throws {
        let rig = try rig(draft: "half a thought")
        let id = rig.tab.pinnedConversationID
        let configsBefore = rig.provider.configs.count

        let result = rig.store.requestProjectMove(rig.tab.id, toProjectAt: rig.to.path)

        XCTAssertTrue(result.ok, result.message)
        XCTAssertEqual(result.to, rig.to.path)
        XCTAssertTrue(rig.daemons.terminated.isEmpty, "answered before anything is stopped")
        await settle(rig)

        let cwd = rig.to.resolvingSymlinksInPath().path
        XCTAssertEqual(project(of: rig), rig.to.path, "filed under the new project")
        XCTAssertEqual(session(rig)?.workingDirectory, rig.to.path)
        XCTAssertEqual(session(rig)?.transcriptDirectory, cwd, "claude's cwd, as it will report it")
        XCTAssertEqual(session(rig)?.pinnedConversationID, id, "the same conversation")
        let moved = transcriptURL(rig.tab, in: cwd, root: rig.root)
        XCTAssertEqual(try String(contentsOf: moved, encoding: .utf8), "{\"turn\":1}\n")
        XCTAssertEqual(session(rig)?.transcriptPath, moved.path)
        let movedSidecar = moved.deletingLastPathComponent()
            .appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: movedSidecar.appendingPathComponent("tool-result.txt").path))
        let old = transcriptURL(rig.tab, in: rig.tab.transcriptDirectory, root: rig.root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path), "moved, not copied")
        XCTAssertEqual(rig.daemons.terminated, [rig.tab.id], "the old agent is retired")
        let relaunch = try XCTUnwrap(rig.provider.configs.dropFirst(configsBefore).last)
        XCTAssertEqual(relaunch.workingDirectory, cwd, "the resumed agent runs in the new project")
        XCTAssertTrue(relaunch.initialInput?.contains("claude --resume \(id.uuidString.lowercased())") ?? false,
                      "resumed, not launched fresh: \(relaunch.initialInput ?? "nil")")
        XCTAssertEqual(rig.store.pendingDrafts[rig.tab.id]?.text, "half a thought", "the draft comes along")
        XCTAssertNil(rig.store.pendingPrompts[rig.tab.id], "nothing was running, so nothing to continue")
    }

    /// The resumed agent's first registry tick reports the new directory. With the old project
    /// still open that must not file the tab back anywhere.
    func testTheResumedAgentsFirstTickLeavesTheTabWhereItMoved() async throws {
        let rig = try rig()
        XCTAssertTrue(rig.store.requestProjectMove(rig.tab.id, toProjectAt: rig.to.path).ok)
        await settle(rig)

        let cwd = rig.to.resolvingSymlinksInPath().path
        rig.store.applyRegistry([2: .init(pid: 2, sessionID: rig.tab.pinnedConversationID, activity: .idle,
                                          waitingFor: nil, startedAt: 2, cwd: cwd, procStart: "b")])

        XCTAssertEqual(project(of: rig), rig.to.path)
    }

    /// The DuckDB shape: filed under the new project already, but `claude` and its transcript
    /// still in the old one. That is not "already there"; the transcript still has to move.
    func testATabOnlyFiledUnderTheProjectStillHasItsConversationMoved() async throws {
        let rig = try rig()
        rig.store.moveSession(rig.tab.id, toProjectAt: rig.to)
        XCTAssertEqual(project(of: rig), rig.to.path, "precondition: filed there")

        let result = rig.store.requestProjectMove(rig.tab.id, toProjectAt: rig.to.path)
        XCTAssertTrue(result.ok, result.message)
        XCTAssertNotNil(result.to, "a move, not \"already there\"")
        await settle(rig)

        let moved = transcriptURL(rig.tab, in: rig.to.resolvingSymlinksInPath().path, root: rig.root)
        XCTAssertTrue(FileManager.default.fileExists(atPath: moved.path))
        XCTAssertEqual(rig.daemons.terminated, [rig.tab.id])
    }

    func testAMoveIntoADirectoryNoProjectHoldsOpensItAsOne() async throws {
        let rig = try rig()
        let elsewhere = dir("elsewhere")

        XCTAssertTrue(rig.store.requestProjectMove(rig.tab.id, toProjectAt: elsewhere.path).ok)
        await settle(rig)

        XCTAssertEqual(project(of: rig), elsewhere.path)
    }

    /// How `guide-start` takes a conversation out of the home folder. With the variables it was launched
    /// with, the agent would still look for its brief there.
    func testAGuidedConversationMovedToANewFolderIsGuidedByThatFolder() async throws {
        let rig = try rig(), product = dir("Products/Card shop")
        rig.store.preferences?.guideMode = .guided
        rig.store.guidePack = { nil }

        XCTAssertTrue(rig.store.requestProjectMove(rig.tab.id, toProjectAt: product.path).ok)
        await settle(rig)

        let environment = rig.provider.configs.last?.environmentVariables
        XCTAssertEqual(environment?["FD_GUIDED"], "1")
        XCTAssertEqual(environment?["FD_GUIDE_ROOT"], product.path)
    }

    /// Seen live on 2026-11-07: a move made while the display slept retired the agent and built
    /// an inert terminal, leaving the tab with no claude at all. Nothing may be stopped until a
    /// terminal can be built.
    func testAMoveWithTheDisplayAsleepAndUnwakeableStopsNothingAndMovesNothing() async throws {
        let rig = try rig()
        let notices = Notices(), waker = UnwakeableDisplay()
        rig.store.notifier = notices
        rig.store.display = SleepingDisplay()
        rig.store.displayWaker = waker
        let configsBefore = rig.provider.configs.count

        XCTAssertTrue(rig.store.requestProjectMove(rig.tab.id, toProjectAt: rig.to.path).ok)
        await settle(rig)

        XCTAssertGreaterThan(waker.calls, 0, "the display was asked to wake")
        XCTAssertEqual(rig.daemons.terminated, [], "the agent was not stopped")
        XCTAssertEqual(rig.provider.configs.count, configsBefore, "no inert terminal was built")
        XCTAssertEqual(project(of: rig), rig.from.path, "still filed where it was")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: transcriptURL(rig.tab, in: rig.tab.transcriptDirectory, root: rig.root).path), "transcript untouched")
        XCTAssertTrue(notices.posted.last?.body.contains("display is asleep") ?? false, "\(notices.posted)")
    }

    func testTheProjectItIsAlreadyInMovesNothing() throws {
        let rig = try rig()
        let result = rig.store.requestProjectMove(rig.tab.id, toProjectAt: rig.from.path)
        XCTAssertTrue(result.ok)
        XCTAssertNil(result.to)
        XCTAssertTrue(result.message.hasPrefix("Already in"), result.message)
        XCTAssertTrue(rig.store.rollingOver.isEmpty)
    }

    func testADirectoryThatDoesNotExistIsRefused() throws {
        let rig = try rig()
        let result = rig.store.requestProjectMove(rig.tab.id, toProjectAt: suite.appendingPathComponent("nope").path)
        XCTAssertFalse(result.ok)
        XCTAssertTrue(rig.daemons.terminated.isEmpty)
    }

    func testAnUnknownTabIsRefused() throws {
        let rig = try rig()
        XCTAssertFalse(rig.store.requestProjectMove(UUID(), toProjectAt: rig.to.path).ok)
    }

    func testASecondRequestWhileOneIsMovingIsRefused() async throws {
        let rig = try rig()
        XCTAssertTrue(rig.store.requestProjectMove(rig.tab.id, toProjectAt: rig.to.path).ok)
        let again = rig.store.requestProjectMove(rig.tab.id, toProjectAt: dir("third").path)
        XCTAssertFalse(again.ok)
        await settle(rig)
        XCTAssertEqual(project(of: rig), rig.to.path, "only the first request moved it")
    }

    /// A tab whose conversation was never written has nothing to carry: it moves and starts
    /// in the new project all the same.
    func testATabWithNoTranscriptYetStillMoves() async throws {
        let rig = try rig()
        try FileManager.default.removeItem(at: transcriptURL(rig.tab, in: rig.tab.transcriptDirectory, root: rig.root))
        XCTAssertTrue(rig.store.requestProjectMove(rig.tab.id, toProjectAt: rig.to.path).ok)
        await settle(rig)
        XCTAssertEqual(project(of: rig), rig.to.path)
        XCTAssertEqual(session(rig)?.transcriptDirectory, rig.to.resolvingSymlinksInPath().path)
    }
}
