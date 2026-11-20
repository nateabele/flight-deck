import XCTest
import IntakeKit
@testable import FlightDeck

/// The swarm logs decoded once per change to the file, and the actual task times built from them
/// once per change to any of their files: an unchanged log is never decoded again.
@MainActor
final class SwarmLogCacheTests: XCTestCase {
    private var root: URL!
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("SwarmLogCacheTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    /// A whole second, so the date set is the date read back (a `Date` drops a file's nanoseconds).
    private func pin(_ url: URL) throws {
        try FileManager.default.setAttributes([.modificationDate: t0], ofItemAtPath: url.path)
    }

    func testAnUnchangedLogIsNotReadAgain() throws {
        let store = SwarmStore(root: root)
        let swarm = UUID()
        store.append(SwarmLogEntry(at: t0, kind: .claim, task: "fd-1", session: UUID()), swarm: swarm)
        let url = store.logURL(swarm: swarm)
        try pin(url)
        let cache = SwarmLogCache(store: store)
        XCTAssertEqual(cache.logs([swarm]).first?.map(\.task), ["fd-1"])

        // Same size, same date, other words: only a re-read could see them.
        let text = try String(contentsOf: url, encoding: .utf8)
        try text.replacingOccurrences(of: "fd-1", with: "fd-2").write(to: url, atomically: false, encoding: .utf8)
        try pin(url)
        XCTAssertEqual(cache.logs([swarm]).first?.map(\.task), ["fd-1"], "unchanged by size and date: the decoded log")

        store.append(SwarmLogEntry(at: t0.addingTimeInterval(600), kind: .close, task: "fd-2"), swarm: swarm)
        XCTAssertEqual(cache.logs([swarm]).first?.map(\.task), ["fd-2", "fd-2"], "it grew: read again")
    }

    func testActualsAreBuiltOncePerChangeToTheirLogs() throws {
        let store = SwarmStore(root: root)
        let a = UUID(), b = UUID()
        store.append(SwarmLogEntry(at: t0, kind: .claim, task: "fd-1", session: UUID()), swarm: a)
        let cache = SwarmLogCache(store: store)
        XCTAssertNil(cache.actuals([a, b]).actual("fd-1"), "claimed, not closed; b has no log yet")

        store.append(SwarmLogEntry(at: t0.addingTimeInterval(20 * 60), kind: .close, task: "fd-1"), swarm: b)
        XCTAssertEqual(try XCTUnwrap(cache.actuals([a, b]).actual("fd-1")), 20, accuracy: 0.001,
                       "a log that appeared is read: the close is in the second swarm's")
        XCTAssertEqual(cache.actuals([a, b]), cache.actuals([a, b]))
        XCTAssertNil(cache.actuals([a]).actual("fd-1"), "another list of swarms is its own")
    }
}
