import XCTest
@testable import FleetKit
@testable import FlightDeck

/// A phone prompt to an idle claude tab expired unsent because the screen read joined the
/// composer row to the rule under it.
///
/// **What happened (2026-11-12, tabs 6FC6FEAD and 7D1D9908).** After a relaunch, each tab's new
/// surface is fed the tab's fd-abduco output log, a 4 MB history that spans frames claude drew
/// at older widths (222, 225 and 360 columns) into today's 356-column grid. Those frames ran
/// past the right edge, and libghostty marked the rows they wrapped. Claude's later frames
/// rewrite the cells of those rows but never clear the soft-wrap flag. `ghostty_surface_read_text`
/// unwraps soft-wrapped rows, so the composer row came back with its bottom rule glued onto its
/// end: `❯ Build the state machine class` + blanks + `────…` on one line.
/// `ClaudeTextChannel.isComposerBox` then found no rule below the marker, `injectionGate`
/// refused on every tick for the whole `phonePromptWindow`, and the phone was told
/// "Your Mac stayed busy".
///
/// Both captures here are that tab's real screen, replayed through vendor/ghostty's own
/// Terminal (see `idle-stale-softwrap.captured.provenance.json`). The unwrapped read was
/// 16446 characters long, the exact viewport length the app logged for the refused prompt.
@MainActor
final class StaleSoftWrapViewportTests: XCTestCase {
    private final class StubProvider: SurfaceProvider {
        func makeSurface(_ config: Ghostty.SurfaceConfiguration) -> Ghostty.SurfaceView? { nil }
        func tick() {}
        var defaultFontSize: Float { 12 }
    }

    private var projectsRoot: URL!
    private var tmp: URL { URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true) }

    override func setUpWithError() throws {
        projectsRoot = tmp.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: projectsRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: projectsRoot)
    }

    private func capture(_ name: String) throws -> String {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: name, withExtension: "txt", subdirectory: "Fixtures/Claude"))
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// A busy claude tab (stale subagents fold into `busy`, as on the real tab) with no hook
    /// events yet, so its readiness is `.unknown` and `hasComposerBox` decides.
    private func makeStore(screen: String) -> (SessionStore, SpyInjector, UUID) {
        let store = SessionStore(provider: StubProvider(), persistence: nil)
        store.transcriptsRootOverride = projectsRoot
        store.codexIndexURLOverride = projectsRoot.appendingPathComponent("session_index.jsonl")
        store.statusRootOverride = projectsRoot
        let spy = SpyInjector()
        store.injectorOverride = spy
        store.injectionSettle = { $0() }
        let session = store.newSession(in: tmp)
        store.applyRegistry([1: .init(pid: 1, sessionID: session.pinnedConversationID,
                                      activity: .busy, waitingFor: nil, startedAt: 1,
                                      cwd: tmp.path, procStart: "start-a")])
        spy.events.removeAll()
        spy.viewportOverride = screen
        return (store, spy, session.id)
    }

    /// The read libghostty gives for the whole active area: the composer row and the rule
    /// under it come back as one line, and no screen rule can find the box in that.
    func testTheUnwrappedReadGluesTheComposerToItsRule() throws {
        let screen = try capture("idle-stale-softwrap.ghostty-read.captured")
        let marker = try XCTUnwrap(screen.components(separatedBy: "\n").last { $0.first == "❯" })
        XCTAssertTrue(marker.hasSuffix("─"), "the bottom rule is glued onto the composer row")
        XCTAssertFalse(ClaudeTextChannel.isComposerBox(screen))

        let (store, spy, id) = makeStore(screen: screen)
        store.submitPrompt("Give me the latest", token: UUID(), to: id)
        XCTAssertEqual(spy.sent, [], "this is the refusal that held the phone's prompt for 15 minutes")
    }

    /// The same screen read one physical row at a time is an ordinary composer, and the
    /// phone's prompt is typed into it.
    func testTheSameScreenReadByPhysicalRowTakesThePrompt() throws {
        let screen = try capture("idle-stale-softwrap.rows.captured")
        XCTAssertTrue(ClaudeTextChannel.isComposerBox(screen))

        let (store, spy, id) = makeStore(screen: screen)
        let token = UUID()
        store.submitPrompt("Give me the latest", token: token, to: id)
        XCTAssertEqual(spy.sent, ["Give me the latest"])
        XCTAssertFalse(store.isPromptQueued(token, for: id))
    }

    /// The single whole-area read is kept unless it shows a join, and the captured read does.
    /// The physical rows of the same 356-column screen do not, the titled rule included: its 🤖
    /// takes two cells, which brings that line to exactly 356.
    func testAJoinedReadIsToldApartFromAHealthyOne() throws {
        let joined = try capture("idle-stale-softwrap.ghostty-read.captured")
        let rows = try capture("idle-stale-softwrap.rows.captured")
        XCTAssertTrue(Ghostty.SurfaceView.joinsRows(joined, columns: 356))
        XCTAssertFalse(Ghostty.SurfaceView.joinsRows(rows, columns: 356))

        // Exactly full is one row; one cell more is two.
        XCTAssertFalse(Ghostty.SurfaceView.joinsRows(String(repeating: "─", count: 10), columns: 10))
        XCTAssertTrue(Ghostty.SurfaceView.joinsRows(String(repeating: "─", count: 11), columns: 10))
        // A wide character counts two, so six of them overflow ten cells.
        XCTAssertTrue(Ghostty.SurfaceView.joinsRows(String(repeating: "🤖", count: 6), columns: 10))
        XCTAssertFalse(Ghostty.SurfaceView.joinsRows("", columns: 10))
    }

    /// `Ghostty.SurfaceView`'s viewport is assembled from one read per physical row, so a
    /// soft-wrap flag can never join two rows. Every row is kept, blank ones included, and a
    /// row that cannot be read makes the whole screen unreadable rather than shorter.
    func testTheViewportIsOneLinePerPhysicalRow() {
        let rows = ["─── title ─", "❯\u{a0}Build the state machine class", "────────", "", "  footer"]
        var asked: [UInt32] = []
        let text = Ghostty.SurfaceView.activeScreenText(rowCount: rows.count) { y in
            asked.append(y)
            return rows[Int(y)]
        }
        XCTAssertEqual(text, rows.joined(separator: "\n"))
        XCTAssertEqual(asked, [0, 1, 2, 3, 4])

        XCTAssertNil(Ghostty.SurfaceView.activeScreenText(rowCount: 3) { $0 == 1 ? nil : "row" })
        XCTAssertNil(Ghostty.SurfaceView.activeScreenText(rowCount: 0) { _ in "row" })
    }
}
