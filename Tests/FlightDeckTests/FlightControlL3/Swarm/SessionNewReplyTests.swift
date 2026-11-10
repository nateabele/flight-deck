import FleetKit
import XCTest
@testable import FlightDeck

/// Spec §5: `session.new` used to ack before creating and never named the tab. It now answers
/// after creation with the tab's id, which is what lets the CLI and the phone address what they
/// started. Driven over the real local socket.
@MainActor
final class SessionNewReplyTests: XCTestCase {
    private var harness: FleetTestHarness!
    private var client: FleetClient?
    private var path = ""

    override func setUp() async throws {
        harness = FleetTestHarness()
        path = "/tmp/fdsn-\(UUID().uuidString.prefix(8)).sock"
        try await harness.service.startLocal(at: URL(fileURLWithPath: path))
    }
    override func tearDown() async throws {
        client?.disconnect(); harness.service.stop(); harness = nil
    }

    private func send(_ command: FleetCommand) async -> ServerFrame? {
        let client = FleetClient(localCaller: nil); self.client = client
        let ready = expectation(description: "snapshot")
        let replied = expectation(description: "reply")
        var cid = 0
        var reply: ServerFrame?
        client.onFrame = { frame in
            if case .snapshot = frame { ready.fulfill() }
            if frame.correlationID == cid, cid != 0 { reply = frame; replied.fulfill() }
        }
        client.connect(toLocal: path, lastSeq: 0)
        await fulfillment(of: [ready], timeout: 5)
        cid = client.send(command)
        await fulfillment(of: [replied], timeout: 5)
        return reply
    }

    func testSessionNewAnswersWithTheNewTabsID() async throws {
        let existing = harness.store.newSession(in: URL(fileURLWithPath: "/w/alpha", isDirectory: true))
        let project = try XCTUnwrap(harness.store.repos.first { $0.sessions.contains { $0.id == existing.id } }?.id)
        guard case .session(_, let id)? = await send(.newSession(project: project)) else {
            return XCTFail("expected a .session reply")
        }
        XCTAssertNotEqual(id, existing.id)
        XCTAssertTrue(harness.store.sessionExists(id))
    }

    /// A real repository with one commit, removed with the test.
    private func makeRepo() throws -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionNewWorktree-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let git = ShellGit()
        _ = try git.run(["init", "-q", "-b", "main"], in: dir.path)
        try "x".write(to: dir.appendingPathComponent("x"), atomically: true, encoding: .utf8)
        _ = try git.run(["add", "x"], in: dir.path)
        _ = try git.run(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "x"], in: dir.path)
        return dir.path
    }

    func testAWorktreeSessionRunsInTheWorktreeAndStaysFiledUnderTheProject() async throws {
        let repo = try makeRepo()
        let existing = harness.store.newSession(in: URL(fileURLWithPath: repo, isDirectory: true))
        let project = try XCTUnwrap(harness.store.repos.first { $0.sessions.contains { $0.id == existing.id } }?.id)
        guard case .sessionWorktree(_, let id, let worktree)? = await send(.newSession(project: project, worktree: "job"))
        else { return XCTFail("expected a .sessionWorktree reply") }
        XCTAssertEqual(worktree, repo + "/.claude/worktrees/job")
        XCTAssertTrue(FileManager.default.fileExists(atPath: worktree + "/x"))
        let tab = try XCTUnwrap(harness.store.repos.flatMap(\.sessions).first { $0.id == id })
        XCTAssertEqual(tab.workingDirectory, repo, "filed under the project")
        XCTAssertEqual(tab.transcriptDirectory, worktree, "and running in the worktree")
    }

    func testARefusedWorktreeOpensNoTab() async throws {
        let repo = try makeRepo()
        let existing = harness.store.newSession(in: URL(fileURLWithPath: repo, isDirectory: true))
        let project = try XCTUnwrap(harness.store.repos.first { $0.sessions.contains { $0.id == existing.id } }?.id)
        let before = harness.store.repos.flatMap(\.sessions).count
        guard case .err(_, let code, _)? = await send(.newSession(project: project, worktree: "bad name")),
              code == "worktree_invalid_name" else { return XCTFail("expected worktree_invalid_name") }
        XCTAssertEqual(harness.store.repos.flatMap(\.sessions).count, before)
    }

    func testAWorktreeOfAFolderThatIsNotARepoIsRefused() async throws {
        let existing = harness.store.newSession(in: URL(fileURLWithPath: "/w/alpha", isDirectory: true))
        let project = try XCTUnwrap(harness.store.repos.first { $0.sessions.contains { $0.id == existing.id } }?.id)
        guard case .err(_, let code, _)? = await send(.newSession(project: project, worktree: "job")),
              code == "worktree_not_repo" else { return XCTFail("expected worktree_not_repo") }
    }

    func testAnUnknownProjectIsStillRefused() async {
        guard case .err(_, let code, _)? = await send(.newSession(project: UUID())), code == "unknown_project" else {
            return XCTFail("expected unknown_project")
        }
    }
}
