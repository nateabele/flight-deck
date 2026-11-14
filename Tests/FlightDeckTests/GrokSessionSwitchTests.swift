import XCTest
import FleetKit
import IntakeKit
@testable import FlightDeck

/// One grok process can move to another session without exiting (`/new`, `/clear`, `/fork`,
/// `/resume`; probed on grok 1.0.30). The registry says so, and the tab has to follow.
@MainActor
final class GrokSessionSwitchTests: XCTestCase {
    private let a = UUID(uuidString: "0199C6A0-1111-7AAA-8BBB-00000000000A")!
    private let b = UUID(uuidString: "0199C6A0-2222-7AAA-8BBB-00000000000B")!

    private func entry(_ id: UUID, pid: Int, at: String) -> GrokSessionFiles.RegistryEntry {
        GrokSessionFiles.RegistryEntry(sessionID: id.uuidString.lowercased(), pid: pid_t(pid), openedAt: at)
    }

    func testNewAndClearReplaceTheRowAndThePidFollowsIt() {
        XCTAssertEqual(GrokSessionFiles.successor(of: a, among: [entry(b, pid: 7, at: "2026-11-04T15:12:36.2Z")],
                                                  ownedPIDs: [7]), b)
    }

    func testForkAndResumeAddARowAndTheNewestWins() {
        let rows = [entry(a, pid: 7, at: "2026-11-04T15:00:00.1Z"), entry(b, pid: 7, at: "2026-11-04T15:05:00.2Z")]
        XCTAssertEqual(GrokSessionFiles.successor(of: a, among: rows, ownedPIDs: [7]), b)
        XCTAssertNil(GrokSessionFiles.successor(of: b, among: rows, ownedPIDs: [7]), "already on the newest")
    }

    /// `/resume` back to a session the process still lists moves nothing in the registry; that
    /// session's next turn is the first sign of it (probed 2026-11-12).
    func testAResumeBackIsFollowedOnceTheListedSessionWritesAgain() {
        let rows = [entry(a, pid: 7, at: "2026-11-12T15:54:15.000001Z"), entry(b, pid: 7, at: "2026-11-12T15:54:59.123456Z")]
        let opened = GrokSessionFiles.openedDate("2026-11-12T15:54:59.123456Z")!
        var writes = [b.uuidString.lowercased(): opened.addingTimeInterval(14)]
        XCTAssertNil(GrokSessionFiles.successor(of: b, among: rows, ownedPIDs: [7], lastWrite: { writes[$0] }))
        writes[a.uuidString.lowercased()] = opened.addingTimeInterval(65)
        XCTAssertEqual(GrokSessionFiles.successor(of: b, among: rows, ownedPIDs: [7], lastWrite: { writes[$0] }), a)
    }

    /// A row opened after the current session last wrote wins at once, before it writes anything.
    func testANewRowWinsBeforeItsFirstWrite() {
        let rows = [entry(a, pid: 7, at: "2026-11-12T15:00:00.1Z"), entry(b, pid: 7, at: "2026-11-12T15:05:00.2Z")]
        let aWrote = GrokSessionFiles.openedDate("2026-11-12T15:04:00Z")!
        XCTAssertEqual(GrokSessionFiles.successor(of: a, among: rows, ownedPIDs: [7],
                                                  lastWrite: { $0 == self.a.uuidString.lowercased() ? aWrote : nil }), b)
    }

    func testGroksMicrosecondStampsAreRead() {
        XCTAssertEqual(GrokSessionFiles.openedDate("2026-11-12T15:54:59.123456Z")?.timeIntervalSince1970 ?? 0,
                       GrokSessionFiles.openedDate("2026-11-12T15:54:59Z")!.timeIntervalSince1970 + 0.123, accuracy: 0.001)
        XCTAssertNotNil(GrokSessionFiles.openedDate("2026-11-12T15:54:59Z"))
    }

    func testAnotherProcessesRowsAreNotThisTabs() {
        XCTAssertNil(GrokSessionFiles.successor(of: a, among: [entry(b, pid: 8, at: "2026-11-04T15:12:36.2Z")],
                                                ownedPIDs: [7]))
        XCTAssertNil(GrokSessionFiles.successor(of: a, among: [], ownedPIDs: [7]))
    }

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("grok-switch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func writeRegistry(_ rows: [(UUID, Int, String)], bumping seconds: Double) throws {
        let json = rows.map {
            #"{"session_id":"\#($0.0.uuidString.lowercased())","pid":\#($0.1),"cwd":"/tmp/proj","opened_at":"\#($0.2)"}"#
        }.joined(separator: ",")
        let url = root.appendingPathComponent("active_sessions.json")
        try Data("[\(json)]".utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(seconds)], ofItemAtPath: url.path)
    }

    func testTheRuntimeAnnouncesTheSessionTheProcessMovedTo() throws {
        let directory = root.appendingPathComponent("sessions/%2Ftmp%2Fproj/\(a.uuidString.lowercased())")
        let moved = root.appendingPathComponent("sessions/%2Ftmp%2Fproj/\(b.uuidString.lowercased())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: true)
        let runtime = GrokRuntime()
        var events: [AgentEvent] = []
        _ = runtime.attach(AgentBinding(conversationID: a, transcriptURL: directory.appendingPathComponent("updates.jsonl")),
                           for: UUID()) { events.append($0) }
        try writeRegistry([(a, 7, "2026-11-04T15:00:00.1Z")], bumping: 0)
        runtime.drainForTesting()
        XCTAssertFalse(events.contains { if case .rebound = $0 { true } else { false } })

        try writeRegistry([(b, 7, "2026-11-04T15:12:36.2Z")], bumping: 5)
        runtime.drainForTesting()
        XCTAssertEqual(events.last, .rebound(AgentBinding(
            conversationID: b, transcriptURL: moved.appendingPathComponent("updates.jsonl"))))
    }

    /// `/resume` to a session on disk adds a row, which the pin follows; `/resume` back to the
    /// first session moves nothing in the registry, and the pin follows it on its next turn.
    func testThePinFollowsAResumeBackToASessionTheProcessStillLists() throws {
        let store = SessionStore(provider: nil, persistence: nil)
        store.overrideAdapter(GrokAdapter(home: { self.root }), for: .grok, account: nil)
        let created = store.newSession(in: URL(fileURLWithPath: "/tmp/proj", isDirectory: true), agent: .grok)
        let runtime = try XCTUnwrap(store.runtime(for: .grok, account: nil) as? GrokRuntime)
        let original = try XCTUnwrap(store.pinnedConversationID(of: created.id))
        let sessions = root.appendingPathComponent("sessions/%2Ftmp%2Fproj", isDirectory: true)
        let first = sessions.appendingPathComponent(original.uuidString.lowercased(), isDirectory: true)
        let other = sessions.appendingPathComponent(b.uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try writeRegistry([(original, 7, "2026-11-04T15:00:00.1Z")], bumping: 0)
        runtime.drainForTesting()

        // `/resume` of `other` from disk: a second row for the same pid.
        try writeRegistry([(original, 7, "2026-11-04T15:00:00.1Z"), (b, 7, "2026-11-04T15:12:36.2Z")], bumping: 5)
        runtime.drainForTesting()
        XCTAssertEqual(store.pinnedConversationID(of: created.id), b)

        // `/resume` back: the registry is untouched. Nothing moves until the first session writes.
        runtime.drainForTesting()
        XCTAssertEqual(store.pinnedConversationID(of: created.id), b)
        try Data((#"{"ts":"2026-11-12T15:56:04Z","type":"turn_started"}"# + "\n").utf8)
            .write(to: first.appendingPathComponent("events.jsonl"))
        runtime.drainForTesting()
        XCTAssertEqual(store.pinnedConversationID(of: created.id), original, "the pin follows the turn back")
    }

    /// The user's case (2026-11-04): `/clear`, then `/rename Audio Issues` in grok. The rename is
    /// written to the NEW session's `summary.json`, and the sidebar must show it.
    func testRenamingAfterASwitchReachesTheSidebarAndTheNewSessionIsTheOneResumed() throws {
        let store = SessionStore(provider: nil, persistence: nil)
        store.overrideAdapter(GrokAdapter(home: { self.root }), for: .grok, account: nil)
        let created = store.newSession(in: URL(fileURLWithPath: "/tmp/proj", isDirectory: true), agent: .grok)
        let runtime = try XCTUnwrap(store.runtime(for: .grok, account: nil) as? GrokRuntime)
        let original = try XCTUnwrap(store.pinnedConversationID(of: created.id))
        let sessions = root.appendingPathComponent("sessions/%2Ftmp%2Fproj", isDirectory: true)
        let old = sessions.appendingPathComponent(original.uuidString.lowercased(), isDirectory: true)
        let new = sessions.appendingPathComponent(b.uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: new, withIntermediateDirectories: true)

        try writeRegistry([(original, 7, "2026-11-04T15:00:00.1Z")], bumping: 0)
        runtime.drainForTesting()
        XCTAssertEqual(store.pinnedConversationID(of: created.id), original)

        // `/clear`: same pid, a fresh id.
        try writeRegistry([(b, 7, "2026-11-04T15:12:36.2Z")], bumping: 5)
        runtime.drainForTesting()
        XCTAssertEqual(store.pinnedConversationID(of: created.id), b, "the pin follows the process")

        // `/rename Audio Issues`
        try Data(#"{"generated_title":"Audio Issues","title_is_manual":true}"#.utf8)
            .write(to: new.appendingPathComponent("summary.json"))
        runtime.drainForTesting()
        XCTAssertEqual(store.title(of: created.id), "Audio Issues")

        // What a relaunch resumes, and what the next summary read follows.
        let session = try XCTUnwrap(store.repos.flatMap(\.sessions).first { $0.id == created.id })
        let adapter = store.adapter(for: .grok, account: nil)
        let options = AgentOptions.grok(GrokOptions())
        XCTAssertTrue(adapter.resumeCommand(adapter.binding(for: session), session, options)
            .contains("' sh \(b.uuidString.lowercased())"))
    }
}
