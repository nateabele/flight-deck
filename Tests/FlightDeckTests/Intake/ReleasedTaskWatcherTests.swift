import Combine
import IntakeKit
import XCTest
@testable import FlightDeck

@MainActor
final class ReleasedTaskWatcherTests: XCTestCase {
    private final class Reads: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        var snapshot = GraphSnapshot()
        var count: Int { lock.withLock { n } }
        func read() -> GraphSnapshot { lock.withLock { n += 1; return snapshot } }
    }

    private func project() throws -> (URL, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let beads = dir.appendingPathComponent(".beads")
        try FileManager.default.createDirectory(at: beads, withIntermediateDirectories: true)
        let db = beads.appendingPathComponent("beads.db")
        FileManager.default.createFile(atPath: db.path, contents: Data())
        return (dir, db)
    }

    private func bead(_ id: String, _ status: String, _ assignee: String? = nil) -> BeadSnapshot {
        BeadSnapshot(id: id, title: id, status: status, assignee: assignee)
    }

    /// Writes the store so its mtime is strictly later than before, whatever the file system's tick.
    private func touch(_ db: URL) throws {
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(.random(in: 5...50))],
                                              ofItemAtPath: db.path)
    }

    func testNoReadWithoutMtimeChange() async throws {
        let (dir, db) = try project()
        let reads = Reads()
        let watcher = ReleasedTaskWatcher(project: dir, ids: ["a"], clock: nil, read: { reads.read() })
        await watcher.drain()
        XCTAssertEqual(reads.count, 1, "the first beat primes the snapshot")
        let ticks = 200
        for _ in 0..<ticks { await watcher.drain() }
        XCTAssertEqual(reads.count, 1, "\(ticks) idle ticks read nothing")
        try touch(db)
        await watcher.drain()
        XCTAssertEqual(reads.count, 2, "one change, one read")
        for _ in 0..<ticks { await watcher.drain() }
        XCTAssertEqual(reads.count, 2, "and the read's own baseline does not retrigger")
    }

    func testWatchesNeedsFiledMidRunAndEdgesTouchingWatchedIds() async throws {
        let (dir, _) = try project()
        let reads = Reads()
        var need = bead("n", "deferred")
        need.labels = ["need", "need:credential"]
        reads.snapshot = GraphSnapshot(
            beads: ["a": bead("a", "open"), "n": need, "plain": bead("plain", "open"), "other": bead("other", "open")],
            edges: [DepEdge(dependent: "a", dependency: "n"), DepEdge(dependent: "a", dependency: "plain"),
                    DepEdge(dependent: "other", dependency: "plain")])
        let watcher = ReleasedTaskWatcher(project: dir, ids: ["a"], clock: nil, read: { reads.read() })
        await watcher.drain()
        XCTAssertEqual(Set(watcher.live.keys), ["a", "n", "plain"], "what a watched task waits on is watched; what waits on a dependency is not")
        XCTAssertEqual(watcher.liveEdges, [DepEdge(dependent: "a", dependency: "n"), DepEdge(dependent: "a", dependency: "plain")])
    }

    /// The reconciler plans over the whole project, so the watcher keeps the read whole beside
    /// the slice it publishes.
    func testTheWholeGraphOfTheLastReadIsKept() async throws {
        let (dir, _) = try project()
        let reads = Reads()
        reads.snapshot = GraphSnapshot(beads: ["a": bead("a", "open"), "other": bead("other", "open")],
                                       edges: [DepEdge(dependent: "other", dependency: "a")])
        let watcher = ReleasedTaskWatcher(project: dir, ids: ["a"], clock: nil, read: { reads.read() })
        XCTAssertNil(watcher.graph, "nothing read yet")
        await watcher.drain()
        XCTAssertEqual(Set(watcher.live.keys), ["a"])
        XCTAssertEqual(watcher.graph?.beads.keys.sorted(), ["a", "other"], "a task outside the watched ids is kept")
        XCTAssertEqual(watcher.graph?.edges, [DepEdge(dependent: "other", dependency: "a")])
    }

    /// What a watched task waits on is read with it, whatever it is: its status is what decides
    /// whether the task can run. The task's snapshot carries the ids it waits on.
    func testWatchesTheStatusOfEveryDependencyAndStampsWhatATaskWaitsOn() async throws {
        let (dir, _) = try project()
        let reads = Reads()
        reads.snapshot = GraphSnapshot(
            beads: ["a": bead("a", "open"), "gate": bead("gate", "deferred"), "dependent": bead("dependent", "open"),
                    "other": bead("other", "open")],
            edges: [DepEdge(dependent: "a", dependency: "gate"), DepEdge(dependent: "dependent", dependency: "a")])
        let watcher = ReleasedTaskWatcher(project: dir, ids: ["a"], clock: nil, read: { reads.read() })
        await watcher.drain()
        XCTAssertEqual(Set(watcher.live.keys), ["a", "gate"], "a task's dependencies are read; what waits on it is not")
        XCTAssertEqual(watcher.live["gate"]?.status, "deferred")
        XCTAssertEqual(watcher.live["a"]?.blockedBy, ["gate"])
        XCTAssertEqual(watcher.live["gate"]?.blockedBy, [])
    }

    func testFollowDeliversWhenOnlyEdgesChange() async throws {
        let (dir, db) = try project()
        let reads = Reads()
        reads.snapshot = GraphSnapshot(beads: ["a": bead("a", "open")])
        let watcher = ReleasedTaskWatcher(project: dir, ids: ["a"], clock: nil, read: { reads.read() })
        await watcher.drain()
        var got = 0
        var edges: Set<DepEdge> = []
        let consumer = Task { await watcher.follow { _, delivered in got += 1; edges = delivered } }
        await Task.yield()
        var need = bead("n", "deferred")
        need.labels = ["need"]
        reads.snapshot = GraphSnapshot(beads: ["a": bead("a", "open"), "n": need], edges: [DepEdge(dependent: "a", dependency: "n")])
        try touch(db)
        await watcher.drain()
        let before = got
        reads.snapshot = GraphSnapshot(beads: ["a": bead("a", "open"), "n": need],
                                       edges: [DepEdge(dependent: "a", dependency: "n"), DepEdge(dependent: "a", dependency: "zz")])
        try touch(db)
        await watcher.drain()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertGreaterThan(got, before, "an edge-only change reaches the follower")
        XCTAssertEqual(edges, [DepEdge(dependent: "a", dependency: "n"), DepEdge(dependent: "a", dependency: "zz")],
                       "with the edges of the same read (final review M11)")
        consumer.cancel()
    }

    func testReadFiltersToReleasedIds() async throws {
        let (dir, _) = try project()
        let reads = Reads()
        reads.snapshot = GraphSnapshot(beads: ["a": bead("a", "in_progress", "ana"), "b": bead("b", "open"),
                                               "other": bead("other", "closed")])
        let watcher = ReleasedTaskWatcher(project: dir, ids: ["a", "b"], clock: nil, read: { reads.read() })
        await watcher.drain()
        XCTAssertEqual(Set(watcher.live.keys), ["a", "b"])
        XCTAssertEqual(watcher.live["a"]?.assignee, "ana")
    }

    func testStopHaltsPolling() async throws {
        let (dir, db) = try project()
        let reads = Reads()
        let clock = WatchClock()
        let watcher = ReleasedTaskWatcher(project: dir, ids: ["a"], clock: clock, read: { reads.read() })
        XCTAssertTrue(clock.isRegistered(watcher))
        await watcher.drain()
        watcher.stop()
        XCTAssertFalse(clock.isRegistered(watcher))
        try touch(db)
        await watcher.drain()
        XCTAssertEqual(reads.count, 1, "a stopped watcher reads nothing more")
    }

    func testAChangeDuringAReadReadsOnceMore() async throws {
        let (dir, db) = try project()
        let reads = Reads()
        var watcher: ReleasedTaskWatcher!
        watcher = ReleasedTaskWatcher(project: dir, ids: ["a"], clock: nil, read: { [self] in
            let n = reads.read()
            if reads.count == 1 {
                try? touch(db)
                await watcher.drain()           // a beat lands while the first read is out
            }
            return n
        })
        await watcher.drain()
        XCTAssertEqual(reads.count, 2, "the change that landed mid-read is read once, not dropped or doubled")
    }

    func testAFailedReadIsRetriedOnTheNextTick() async throws {
        let (dir, _) = try project()
        let reads = Reads()
        struct Boom: Error {}
        var time = Date(timeIntervalSince1970: 1_000_000)
        let watcher = ReleasedTaskWatcher(project: dir, ids: ["a"], clock: nil, now: { time }, read: {
            if reads.count == 0 { _ = reads.read(); throw Boom() }
            return reads.read()
        })
        await watcher.drain()
        XCTAssertEqual(reads.count, 1)
        await watcher.drain()
        XCTAssertEqual(reads.count, 1, "inside the first 2 s of backoff nothing is spawned")
        time.addTimeInterval(2)
        await watcher.drain()
        XCTAssertEqual(reads.count, 2, "no mtime moved, yet the failed read is tried again once the wait is up")
        await watcher.drain()
        XCTAssertEqual(reads.count, 2, "and once it lands the gate is shut again")
    }

    func testAnEmptyFirstReadStillPublishes() async throws {
        let (dir, _) = try project()
        let watcher = ReleasedTaskWatcher(project: dir, ids: ["a"], clock: nil, read: { GraphSnapshot() })
        var seen = 0
        let cancel = watcher.$live.dropFirst().sink { _ in seen += 1 }
        await watcher.drain()
        XCTAssertEqual(seen, 1, "an empty read still tells the view it is live")
        cancel.cancel()
    }

    func testCancellingTheConsumerStopsTheWatcherAndLeavesTheClock() async throws {
        let (dir, db) = try project()
        let reads = Reads()
        let clock = WatchClock()
        let watcher = ReleasedTaskWatcher(project: dir, ids: ["a"], clock: clock, read: { reads.read() })
        var got: [[String: BeadSnapshot]] = []
        let consumer = Task { await watcher.follow { live, _ in got.append(live) } }
        // Waited for by deadline, not by a count of yields: the consumer skips the value already
        // there when it starts listening, so a read that lands before then never reaches it. Each
        // round lands a different read until one does.
        let deadline = Date().addingTimeInterval(10)
        var round = 0
        while got.isEmpty, Date() < deadline {
            round += 1
            reads.snapshot = GraphSnapshot(beads: ["a": bead("a", "open", "agent-\(round)")])
            if round > 1 { try touch(db) }
            await watcher.drain()
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(got.last?["a"]?.status, "open", "a read reached the consumer within 10 s")
        XCTAssertTrue(clock.isRegistered(watcher))
        consumer.cancel()
        await consumer.value
        XCTAssertFalse(clock.isRegistered(watcher), "leaving the view takes the watcher off the clock")
    }

    func testAFailingReadBacksOffAndAChangeEndsIt() async throws {
        let (dir, db) = try project()
        let reads = Reads()
        struct Boom: Error {}
        var time = Date(timeIntervalSince1970: 1_000_000)
        let watcher = ReleasedTaskWatcher(project: dir, ids: ["a"], clock: nil, now: { time },
                                          read: { _ = reads.read(); throw Boom() })
        // 120 s of beats at the clock's 500 ms, every read failing.
        for _ in 0..<240 {
            await watcher.drain()
            time.addTimeInterval(0.5)
        }
        XCTAssertEqual(reads.count, 6, "reads at 0, 2, 6, 14, 30 and 62 s: 2 s doubling to 60 s, not 240")
        try touch(db)
        await watcher.drain()
        XCTAssertEqual(reads.count, 7, "a real change to the store reads at once, mid-backoff")
    }
}
