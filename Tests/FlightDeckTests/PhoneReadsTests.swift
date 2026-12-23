import FleetKit
import XCTest
@testable import FlightDeck

/// A phone's `file.read` and `timeline.page` must be answered without the main queue, which
/// under load (2026-12-23, ~63 on 18 cores) took 3-15 s to reach. Every test here blocks main —
/// the thread it runs on — and waits on a semaphore that only the socket side can signal.
@MainActor
final class PhoneReadsTests: XCTestCase {
    private var root: URL!
    private var project: URL!
    private var projects: URL!
    private var harness: FleetTestHarness!
    private var client: FleetClient?
    private let queue = DispatchQueue(label: "test.phone")
    private let inbox = Inbox()

    /// Filled on the client's queue, read on main.
    private final class Inbox: @unchecked Sendable {
        private let lock = NSLock()
        private var frames: [Int: ServerFrame] = [:]
        let arrived = DispatchSemaphore(value: 0)

        func take(_ frame: ServerFrame) {
            guard let cid = frame.correlationID else { return }
            lock.withLock { frames[cid] = frame }
            arrived.signal()
        }

        subscript(cid: Int) -> ServerFrame? { lock.withLock { frames[cid] } }
        var count: Int { lock.withLock { frames.count } }
    }

    override func setUp() async throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("phone-reads-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        project = root.appendingPathComponent("repo", isDirectory: true)
        projects = root.appendingPathComponent("claude-projects", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        harness = FleetTestHarness()
        harness.store.transcriptsRootOverride = projects
    }

    override func tearDown() async throws {
        client?.disconnect()
        client = nil
        harness.service.stop()
        harness = nil
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Fixtures

    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func writeTranscript(_ text: String, conversation: UUID, cwd: String) throws {
        let line = #"{"type":"user","isSidechain":false,"message":{"role":"user","content":"\#(text)"}}"#
        try write(line + "\n", to: ClaudeSession.transcriptURL(
            sessionID: conversation, workingDirectory: cwd, projectsRoot: projects))
    }

    /// A tab with `notes.md` in its project and one turn in its transcript.
    private func openTab() throws -> Session {
        try write("from the project", to: project.appendingPathComponent("notes.md"))
        let session = harness.store.newSession(in: project)
        try writeTranscript("first", conversation: session.pinnedConversationID, cwd: session.transcriptDirectory)
        return session
    }

    private func attachPhone() async throws {
        try await harness.start()
        let client = FleetClient(key: harness.key, queue: queue)
        self.client = client
        let ready = expectation(description: "snapshot")
        let inbox = self.inbox
        client.onFrame = { frame in
            if case .snapshot = frame { ready.fulfill() }
            inbox.take(frame)
        }
        client.connect(to: try harness.service.loopbackEndpoint(), lastSeq: 0)
        await fulfillment(of: [ready], timeout: 15)
    }

    /// Sends from the client's queue, so nothing here needs main to move.
    private func send(_ requests: [FleetRequest]) -> [Int] {
        let client = self.client!
        return queue.sync { requests.map { client.send($0) } }
    }

    /// Blocks main until `count` more replies land or `seconds` pass.
    private func blockMain(for count: Int, seconds: TimeInterval = 5) -> Bool {
        let deadline = DispatchTime.now() + seconds
        return (0..<count).allSatisfy { _ in inbox.arrived.wait(timeout: deadline) == .success }
    }

    /// Replies that arrive once main is free again.
    private func settle(_ count: Int) async {
        let inbox = self.inbox
        let arrived = expectation(description: "\(count) replies")
        DispatchQueue.global().async {
            for _ in 0..<count { inbox.arrived.wait() }
            arrived.fulfill()
        }
        await fulfillment(of: [arrived], timeout: 15)
    }

    private func readNotes(_ tab: UUID, path: String = "notes.md") -> FleetRequest {
        .fileRead(session: tab, path: path, offset: 0, limit: 1024, maxPixel: nil)
    }

    private func latest(_ tab: UUID) -> FleetRequest {
        .timeline(session: tab, anchor: .latest, limit: 40)
    }

    private func text(_ cid: Int) -> String? {
        switch inbox[cid] {
        case .fileChunk(_, let chunk): String(decoding: chunk.data, as: UTF8.self)
        case .page(_, let page): page.items.map(\.body.text).joined(separator: ",")
        default: nil
        }
    }

    private func errorCode(_ cid: Int) -> String? {
        if case .err(_, let code, _) = inbox[cid] { return code }
        return nil
    }

    /// One `claude` registry row, which is how the store learns a tab moved or changed
    /// conversation.
    private func registry(_ conversation: UUID, cwd: String) {
        harness.store.applyRegistry([4242: .init(
            pid: 4242, sessionID: conversation, activity: .idle, waitingFor: nil,
            startedAt: 1, cwd: cwd, procStart: "a")])
    }

    // MARK: - Answered while main is blocked

    func testBothReadsAreAnsweredWhileMainIsBlocked() async throws {
        let tab = try openTab()
        try await attachPhone()

        let cids = send([readNotes(tab.id), latest(tab.id)])

        XCTAssertTrue(blockMain(for: 2), "a phone read waited for the main thread")
        XCTAssertEqual(text(cids[0]), "from the project")
        XCTAssertEqual(text(cids[1]), "first")
    }

    func testAFollowIntoAWorktreeIsReadThereWhileMainIsBlocked() async throws {
        let tab = try openTab()
        try await attachPhone()
        let worktree = project.appendingPathComponent(".claude/worktrees/w", isDirectory: true)
        try write("from the worktree", to: worktree.appendingPathComponent("notes.md"))
        try writeTranscript("in the worktree", conversation: tab.pinnedConversationID, cwd: worktree.path)
        registry(tab.pinnedConversationID, cwd: tab.transcriptDirectory)
        registry(tab.pinnedConversationID, cwd: worktree.path)
        XCTAssertEqual(harness.store.transcriptDirectory(of: tab.id), worktree.path)

        let cids = send([readNotes(tab.id), latest(tab.id)])

        XCTAssertTrue(blockMain(for: 2), "a phone read waited for the main thread")
        XCTAssertEqual(text(cids[0]), "from the worktree")
        XCTAssertEqual(text(cids[1]), "in the worktree")
    }

    func testANewConversationIsReadWhileMainIsBlocked() async throws {
        let tab = try openTab()
        try await attachPhone()
        let next = UUID()
        try writeTranscript("second", conversation: next, cwd: tab.transcriptDirectory)
        registry(tab.pinnedConversationID, cwd: tab.transcriptDirectory)
        registry(next, cwd: tab.transcriptDirectory)
        XCTAssertEqual(harness.store.pinnedConversationID(of: tab.id), next)

        let cids = send([latest(tab.id)])

        XCTAssertTrue(blockMain(for: 1), "a phone read waited for the main thread")
        XCTAssertEqual(text(cids[0]), "second")
    }

    // MARK: - Falling back to main

    func testAClosedTabIsAskedOfTheMainActorWhichRefusesIt() async throws {
        let tab = try openTab()
        try await attachPhone()
        harness.store.closeSession(tab.id)

        let cids = send([readNotes(tab.id), latest(tab.id)])

        XCTAssertFalse(blockMain(for: 1, seconds: 1), "a closed tab was answered from a stale copy")
        await settle(2)
        XCTAssertEqual(errorCode(cids[0]), "unknown_session")
        XCTAssertEqual(errorCode(cids[1]), "unknown_session")
    }

    func testAReadThatFailsIsAskedOfTheMainActor() async throws {
        let tab = try openTab()
        try await attachPhone()

        let cids = send([readNotes(tab.id, path: "absent.md"), latest(UUID())])

        XCTAssertFalse(blockMain(for: 1, seconds: 1), "a refusal must be the main actor's")
        await settle(2)
        XCTAssertEqual(errorCode(cids[0]), "not_found")
        XCTAssertEqual(errorCode(cids[1]), "unknown_session")
    }

    func testASubagentIsReadWhileMainIsBlockedAndATraversalIsNot() async throws {
        let tab = try openTab()
        let transcript = ClaudeSession.transcriptURL(
            sessionID: tab.pinnedConversationID, workingDirectory: tab.transcriptDirectory,
            projectsRoot: projects)
        let line = #"{"type":"user","isSidechain":true,"message":{"role":"user","content":"child"}}"#
        try write(line + "\n", to: transcript.deletingPathExtension()
            .appendingPathComponent("subagents/agent-a1b2c3d.jsonl"))
        try await attachPhone()

        let child = send([.timeline(session: tab.id, anchor: .latest, limit: 40, agent: "a1b2c3d")])[0]
        XCTAssertTrue(blockMain(for: 1), "a phone read waited for the main thread")
        XCTAssertEqual(text(child), "child")

        let escape = send([.timeline(session: tab.id, anchor: .latest, limit: 40, agent: "../../x")])[0]
        XCTAssertFalse(blockMain(for: 1, seconds: 1), "a refusal must be the main actor's")
        await settle(1)
        XCTAssertEqual(errorCode(escape), "unknown_agent")
    }

    // MARK: - Local callers keep the scope check

    func testALocalCallerStillGoesThroughTheScopeCheckOnMain() async throws {
        let tab = try openTab()
        let path = "/tmp/fdpr-\(UUID().uuidString.prefix(8)).sock"
        try await harness.service.startLocal(at: URL(fileURLWithPath: path))
        let token = ControlEnvironment.intakeRunnerToken(for: UUID(), secret: harness.service.controlSecret)
        let client = FleetClient(localCaller: token, queue: queue)
        self.client = client
        let ready = expectation(description: "snapshot")
        let inbox = self.inbox
        client.onFrame = { frame in
            if case .snapshot = frame { ready.fulfill() }
            inbox.take(frame)
        }
        client.connect(toLocal: path, lastSeq: 0)
        await fulfillment(of: [ready], timeout: 5)

        let cids = send([readNotes(tab.id), latest(tab.id)])

        XCTAssertFalse(blockMain(for: 1, seconds: 1), "a local read skipped the scope check")
        await settle(2)
        XCTAssertEqual(errorCode(cids[0]), "out_of_scope")
        XCTAssertEqual(errorCode(cids[1]), "out_of_scope")
    }

    // MARK: - The copy

    /// Every tab the store has, and `gone`, answered the same by the copy as by the store.
    private func assertCopyMatches(_ store: SessionStore, gone: [UUID] = [], _ step: String,
                                   file: StaticString = #filePath, line: UInt = #line) {
        for id in store.repos.flatMap(\.sessions).map(\.id) {
            let tab = store.phoneReadFacts.tab(id)
            XCTAssertEqual(tab?.source, store.timelineSource(of: id), step, file: file, line: line)
            XCTAssertEqual(tab?.bases, store.fileBases(of: id), step, file: file, line: line)
        }
        for id in gone { XCTAssertNil(store.phoneReadFacts.tab(id), step, file: file, line: line) }
    }

    func testTheCopyMatchesTheStoreThroughEveryChange() throws {
        let store = harness.store
        let tab = try openTab()
        assertCopyMatches(store, "opened")
        let worktree = project.appendingPathComponent(".claude/worktrees/w").path
        registry(tab.pinnedConversationID, cwd: tab.transcriptDirectory)
        registry(tab.pinnedConversationID, cwd: worktree)
        XCTAssertEqual(store.phoneReadFacts.tab(tab.id)?.bases, [worktree, tab.workingDirectory])
        assertCopyMatches(store, "followed")
        registry(UUID(), cwd: worktree)
        assertCopyMatches(store, "new conversation")
        store.moveSession(tab.id, toProjectAt: root.appendingPathComponent("other"))
        assertCopyMatches(store, "moved")
        store.transcriptsRootOverride = root.appendingPathComponent("elsewhere")
        assertCopyMatches(store, "root moved")
        store.closeSession(tab.id)
        assertCopyMatches(store, gone: [tab.id], "closed")
    }

    /// grok's directory appears on disk with no change to the store, so the copy holds what
    /// the path is derived from rather than a path.
    func testAGrokTranscriptIsFoundWhereItAppearsAfterThePublish() throws {
        let conversation = UUID()
        let tab = PhoneReadFacts.Tab(
            agent: .grok,
            transcript: .grok(home: root, workingDirectory: project.path, conversation: conversation),
            subagents: nil, bases: [])
        let directory = GrokSessionFiles.sessionsRoot(home: root)
            .appendingPathComponent("named-by-grok", isDirectory: true)
            .appendingPathComponent(conversation.uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        guard case .file(_, let url) = tab.source else { return XCTFail("no transcript") }
        XCTAssertEqual(url.deletingLastPathComponent().resolvingSymlinksInPath().path,
                       directory.resolvingSymlinksInPath().path)
    }

    /// An account's home is in the path and not in `repos`.
    func testAChangeOfAccountsEmptiesTheCopyUntilItHasLanded() async throws {
        let preferences = PreferencesStore(persistence: nil)
        let store = SessionStore(provider: nil, persistence: nil, preferences: preferences)
        store.transcriptsRootOverride = projects
        let tab = store.newSession(in: project)
        XCTAssertNotNil(store.phoneReadFacts.tab(tab.id))

        preferences.preferences.accounts.append(AgentAccount(
            agent: .claude, displayName: "Work", home: root.appendingPathComponent("home")))
        XCTAssertNil(store.phoneReadFacts.tab(tab.id), "a phone must ask the main actor meanwhile")

        await Task { @MainActor in }.value
        assertCopyMatches(store, "accounts changed")
        XCTAssertNotNil(store.phoneReadFacts.tab(tab.id))
    }

    // MARK: - The slow-hop log

    func testASlowHopIsReportedByNameAndTimeAlone() {
        let request = FleetRequest.fileRead(session: UUID(), path: "/secret", offset: 0, limit: 1, maxPixel: nil)
        XCTAssertEqual(FleetService.mainWaitReport(request, milliseconds: 4000), "check=main_wait op=fileRead ms=4000")
        XCTAssertEqual(FleetService.mainWaitReport(FleetRequest.recentlyClosed, milliseconds: 251),
                       "check=main_wait op=recentlyClosed ms=251")
        XCTAssertEqual(FleetService.mainWaitReport(FleetCommand.markRead(id: UUID()), milliseconds: 251),
                       "check=main_wait op=markRead ms=251")
        XCTAssertNil(FleetService.mainWaitReport(request, milliseconds: 250))
    }
}
