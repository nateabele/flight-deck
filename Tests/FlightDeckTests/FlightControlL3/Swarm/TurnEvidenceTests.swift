import XCTest
@testable import FlightDeck

/// Whether an agent has started a turn since it was prompted, from what is on disk. "Not started"
/// takes a task away from an agent, so it needs an agent whose silence means something.
@MainActor
final class TurnEvidenceTests: XCTestCase {
    private let prompted = Date(timeIntervalSince1970: 1_790_000_000)

    private func transcript(writtenAt date: Date) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("evidence-\(UUID().uuidString).jsonl")
        try "{}\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func claudeTab() -> (SessionStore, UUID) {
        let store = SessionStore(provider: nil, persistence: nil)
        return (store, store.newSession(in: URL(fileURLWithPath: "/tmp/evidence-\(UUID().uuidString)", isDirectory: true)).id)
    }

    func testAClaudeTabWithNoTranscriptHasNotStarted() {
        let (store, id) = claudeTab()
        XCTAssertEqual(store.turnEvidence(for: id, transcript: nil, since: prompted), .notStarted)
    }

    func testATranscriptWrittenSinceThePromptIsATurn() throws {
        let (store, id) = claudeTab()
        let after = try transcript(writtenAt: prompted + 1)
        XCTAssertEqual(store.turnEvidence(for: id, transcript: after, since: prompted), .started)
        let before = try transcript(writtenAt: prompted - 1)
        XCTAssertEqual(store.turnEvidence(for: id, transcript: before, since: prompted), .notStarted)
    }

    func testATabThatIsGoneSaysNothing() {
        XCTAssertEqual(SessionStore(provider: nil, persistence: nil).turnEvidence(for: UUID(), transcript: nil, since: prompted), .unknown)
    }
}
