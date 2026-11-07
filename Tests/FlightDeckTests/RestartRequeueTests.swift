import XCTest
@testable import FleetKit
@testable import FlightDeck

/// A phone prompt typed into a busy claude waits in claude's in-memory queue. If that process
/// exits before taking it, the prompt is lost. When the conversation resumes in a new process,
/// the Mac must type it again. On 2026-11-07 two phone messages were lost this way and reported
/// `neverApplied`. Their transcript held an `enqueue` for each, and nothing after it.
@MainActor
final class RestartRequeueTests: XCTestCase {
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

    private func entry(_ sid: UUID, _ activity: SessionActivity, pid: pid_t, start: String)
        -> ClaudeStatusFile.Entry {
        .init(pid: pid, sessionID: sid, activity: activity, waitingFor: nil,
              startedAt: Double(pid), cwd: tmp.path, procStart: start)
    }

    private func makeStore() -> (SessionStore, SpyInjector, Session) {
        let store = SessionStore(provider: StubProvider(), persistence: nil)
        store.transcriptsRootOverride = projectsRoot
        store.codexIndexURLOverride = projectsRoot.appendingPathComponent("session_index.jsonl")
        store.statusRootOverride = projectsRoot
        let spy = SpyInjector()
        store.injectorOverride = spy
        store.injectionSettle = { $0() }
        let session = store.newSession(in: tmp)
        store.applyRegistry([1: entry(session.pinnedConversationID, .busy, pid: 1, start: "start-a")])
        spy.events.removeAll()
        return (store, spy, session)
    }

    /// Writes the transcript the old process left: one `queue-operation` record per line.
    private func writeTranscript(for session: Session, _ records: [[String: String]]) throws {
        let url = ClaudeSession.transcriptURL(
            sessionID: session.pinnedConversationID, workingDirectory: session.transcriptDirectory,
            projectsRoot: projectsRoot)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let lines = try records.map { record -> String in
            var full: [String: String] = ["type": "queue-operation", "timestamp": Self.stamp()]
            full.merge(record) { $1 }
            return String(data: try JSONSerialization.data(withJSONObject: full), encoding: .utf8)!
        }
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    private static func stamp(_ date: Date = Date()) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }

    private func typedCount(_ replicator: FleetReplicator, _ id: UUID, _ token: UUID) -> Int {
        replicator.recorded.filter { $0 == .promptTyped(id: id, token: token) }.count
    }

    /// The process exits, and a new one resumes the conversation.
    private func restart(_ store: SessionStore, _ session: Session) {
        store.statusIsAlive = { _ in false }
        store.applyRegistry([:])
        store.applyRegistry([2: entry(session.pinnedConversationID, .idle, pid: 2, start: "start-b")])
    }

    func testAPromptStillQueuedWhenClaudeRestartsIsTypedIntoTheResumedProcess() throws {
        let (store, spy, session) = makeStore()
        let replicator = attachedReplicator(to: store)
        let token = UUID()
        store.submitPrompt("Just read the transcript.", token: token, to: session.id)
        XCTAssertEqual(spy.sent, ["Just read the transcript."], "the premise: typed mid-turn")
        try writeTranscript(for: session, [
            ["operation": "enqueue", "content": "Just read the transcript."],
        ])

        restart(store, session)

        XCTAssertEqual(spy.sent, ["Just read the transcript.", "Just read the transcript."],
                       "the resumed claude never had it, so it is typed again")
        XCTAssertEqual(typedCount(replicator, session.id, token), 2,
                       "under the same token, which the phone's outbox treats as one message")
        XCTAssertNil(store.promptQueue[session.id])
    }

    func testTwoQueuedPromptsComeBackInTheOrderTheyWereSent() throws {
        let (store, spy, session) = makeStore()
        store.submitPrompt("first", token: UUID(), to: session.id)
        store.submitPrompt("second", token: UUID(), to: session.id)
        try writeTranscript(for: session, [
            ["operation": "enqueue", "content": "first"],
            ["operation": "enqueue", "content": "second"],
        ])

        restart(store, session)
        // One prompt per pass (`flushPromptQueue`'s head-only rule), so the second needs a tick.
        store.applyRegistry([2: entry(session.pinnedConversationID, .idle, pid: 2, start: "start-b")])

        XCTAssertEqual(spy.sent, ["first", "second", "first", "second"])
    }

    func testAPromptClaudeAbsorbedBeforeItExitedIsNotTypedAgain() throws {
        let (store, spy, session) = makeStore()
        store.submitPrompt("ship it", token: UUID(), to: session.id)
        try writeTranscript(for: session, [
            ["operation": "enqueue", "content": "ship it"],
            ["operation": "remove", "content": "ship it", "reason": "absorbed_mid_turn"],
        ])

        restart(store, session)

        XCTAssertEqual(spy.sent, ["ship it"], "the old process took it, so it is not lost")
    }

    func testAPromptClaudeDequeuedBeforeItExitedIsNotTypedAgain() throws {
        let (store, spy, session) = makeStore()
        store.submitPrompt("ship it", token: UUID(), to: session.id)
        try writeTranscript(for: session, [
            ["operation": "enqueue", "content": "ship it"],
            ["operation": "dequeue"],
        ])

        restart(store, session)

        XCTAssertEqual(spy.sent, ["ship it"])
    }

    /// An anchor can drop for a tick and come back as the same process, for example on a second
    /// account's first scan. That is not a restart, and claude still holds the prompt.
    func testTheSameProcessReappearingIsNotARestart() throws {
        let (store, spy, session) = makeStore()
        store.submitPrompt("ship it", token: UUID(), to: session.id)
        try writeTranscript(for: session, [["operation": "enqueue", "content": "ship it"]])

        store.statusIsAlive = { _ in true }
        store.applyRegistry([:])
        store.applyRegistry([1: entry(session.pinnedConversationID, .busy, pid: 1, start: "start-a")])

        XCTAssertEqual(spy.sent, ["ship it"])
    }

    /// The usual restart is a close followed by a reopen with the same tab id.
    func testAPromptLostToACloseAndReopenIsTypedIntoTheReopenedTab() throws {
        let (store, spy, session) = makeStore()
        _ = store.newSession(in: tmp)   // so closing the tab does not close its project
        store.submitPrompt("Just read the transcript.", token: UUID(), to: session.id)
        try writeTranscript(for: session, [
            ["operation": "enqueue", "content": "Just read the transcript."],
        ])

        store.closeSession(session.id)
        store.reopenClosedSession(id: session.id, directoryExists: { _ in true })
        XCTAssertTrue(store.repos.flatMap(\.sessions).contains { $0.id == session.id }, "the premise: it reopens")
        store.applyRegistry([2: entry(session.pinnedConversationID, .idle, pid: 2, start: "start-b")])

        XCTAssertEqual(spy.sent, ["Just read the transcript.", "Just read the transcript."])
    }
}

final class ClaudeQueueLedgerTests: XCTestCase {
    private func line(_ op: String, _ content: String?, at seconds: TimeInterval) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var record: [String: String] = [
            "type": "queue-operation", "operation": op,
            "timestamp": f.string(from: Date(timeIntervalSince1970: seconds)),
        ]
        record["content"] = content
        return String(data: try! JSONSerialization.data(withJSONObject: record), encoding: .utf8)!
    }

    func testDequeuePopsTheHeadAndRemoveTakesTheNamedItem() {
        let lines = [
            line("enqueue", "a", at: 100), line("enqueue", nil, at: 101),
            line("enqueue", "b", at: 102), line("enqueue", "c", at: 103),
            line("dequeue", nil, at: 104), line("remove", "c", at: 105),
            #"{"type":"user","message":{"content":"queue-operation"}}"#,
        ]
        XCTAssertEqual(
            ClaudeQueueLedger.orphanedEnqueues(lines: lines, since: .distantPast), ["b"],
            "the dequeue takes a, the peer message holds its place, and the remove takes c")
    }

    /// An orphan from an older crash must not absorb a later dequeue. If it did, the prompt the
    /// dequeue really took would look orphaned and be typed twice.
    func testRecordsBeforeTheWindowAreIgnored() {
        let lines = [
            line("enqueue", "yes", at: 100),
            line("enqueue", "yes", at: 500), line("dequeue", nil, at: 501),
        ]
        XCTAssertEqual(
            ClaudeQueueLedger.orphanedEnqueues(lines: lines, since: Date(timeIntervalSince1970: 400)),
            [])
    }

    func testEndsAreTrimmed() {
        XCTAssertEqual(
            ClaudeQueueLedger.orphanedEnqueues(
                lines: [line("enqueue", "  as well. \n", at: 1)], since: .distantPast),
            ["as well."])
    }
}
