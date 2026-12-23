import XCTest
@testable import FlightDeck

/// Holds a status scan where it asks whether a pid is alive, so a test can see what the main
/// thread does meanwhile. Gives up after 5s rather than deadlocking a scan that runs on main.
final class ScanGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var isOpen = false
    private var entries = 0

    /// Calls that have reached the gate.
    var entered: Int { condition.withLock { entries } }

    func pass() {
        condition.lock()
        defer { condition.unlock() }
        entries += 1
        let deadline = Date().addingTimeInterval(5)
        while !isOpen, condition.wait(until: deadline) {}
    }

    func open() { condition.withLock { isOpen = true; condition.broadcast() } }
    func close() { condition.withLock { isOpen = false } }
}

@MainActor
final class SessionStatusWatcherTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func write(pid: Int, sid: UUID, status: String,
                       waitingFor: String? = nil, startedAt: Double = 1000,
                       cwd: String = "/tmp",
                       procStart: String = "Mon Aug 10 15:03:38 2026") throws {
        var obj: [String: Any] = [
            "pid": pid, "sessionId": sid.uuidString.lowercased(),
            "status": status, "startedAt": startedAt,
            "cwd": cwd, "procStart": procStart,
        ]
        if let waitingFor { obj["waitingFor"] = waitingFor }
        try JSONSerialization.data(withJSONObject: obj)
            .write(to: dir.appendingPathComponent("\(pid).json"))
    }

    /// Every process is alive, and started at an unknown time, unless a test says otherwise.
    /// The pids here are made up, and some name real processes on the machine running the suite.
    private func watcher(
        alive: @escaping (pid_t) -> Bool = { _ in true },
        startTime: @escaping (pid_t) -> UInt64? = { _ in nil },
        onChange: @escaping ([pid_t: ClaudeStatusFile.Entry]) -> Void
    ) -> SessionStatusWatcher {
        SessionStatusWatcher(root: dir, isAlive: alive, startTime: startTime, onChange: onChange)
    }

    /// A watcher on a clock that beats only when told, with its one scan held at `gate`.
    private func gated(
        _ gate: ScanGate, onChange: @escaping () -> Void
    ) throws -> (WatchClock, SessionStatusWatcher) {
        try write(pid: 100, sid: UUID(), status: "busy")
        let clock = WatchClock(appIsActive: { true })
        clock.runsTimer = false
        let w = SessionStatusWatcher(
            root: dir, isAlive: { _ in gate.pass(); return true }, startTime: { _ in nil },
            clock: clock, onChange: { _ in onChange() })
        w.start()
        return (clock, w)
    }

    private func settle() async throws { try await Task.sleep(nanoseconds: 300_000_000) }

    /// The beat is on main, where the phone's commands run too.
    func testABeatDoesNotWaitForTheScan() async throws {
        let gate = ScanGate()
        var reports = 0
        let (clock, w) = try gated(gate) { reports += 1 }

        let began = Date()
        clock.fire()
        XCTAssertLessThan(Date().timeIntervalSince(began), 1, "the beat waited for the scan")
        XCTAssertEqual(reports, 0)

        gate.open()
        try await waitUntil { reports == 1 }
        w.stop()
    }

    func testASlowScanDoesNotQueueMoreScans() async throws {
        let gate = ScanGate()
        var reports = 0
        let (clock, w) = try gated(gate) { reports += 1 }

        clock.fire()
        clock.fire()
        clock.fire()
        gate.open()
        try await waitUntil { reports >= 1 }
        try await settle()

        XCTAssertEqual(reports, 1)
        XCTAssertEqual(gate.entered, 1)
        w.stop()
    }

    func testAResultThatLandsAfterStopIsDropped() async throws {
        let gate = ScanGate()
        var reports = 0
        let (clock, w) = try gated(gate) { reports += 1 }

        clock.fire()
        try await waitUntil { gate.entered == 1 }
        w.stop()
        gate.open()
        try await settle()

        XCTAssertEqual(reports, 0)
    }

    func testAScanOvertakenByADrainIsDropped() async throws {
        let gate = ScanGate()
        var reports = 0
        let (clock, w) = try gated(gate) { reports += 1 }

        clock.fire()
        try await waitUntil { gate.entered == 1 }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { gate.open() }
        w.drain()
        XCTAssertEqual(reports, 1, "drain() still reports before it returns")
        try await settle()

        XCTAssertEqual(reports, 1, "the older scan must not replace the newer one")
        w.stop()
    }

    /// Microseconds since the epoch, `ProcessTree.startTime`'s unit, from a file's milliseconds.
    private func micros(_ milliseconds: Double) -> UInt64 { UInt64(milliseconds * 1000) }

    func testMapsFileToSessionID() throws {
        let sid = UUID()
        try write(pid: 100, sid: sid, status: "waiting", waitingFor: "permission prompt")

        var seen: [pid_t: ClaudeStatusFile.Entry] = [:]
        watcher { seen = $0 }.drain()

        XCTAssertEqual(seen[100]?.activity, .waiting)
        XCTAssertEqual(seen[100]?.waitingFor, "permission prompt")
    }

    func testPicksUpStatusChangeOnSecondDrain() throws {
        let sid = UUID()
        try write(pid: 100, sid: sid, status: "busy")

        var seen: [pid_t: ClaudeStatusFile.Entry] = [:]
        let w = watcher { seen = $0 }
        w.drain()
        XCTAssertEqual(seen[100]?.activity, .busy)

        try write(pid: 100, sid: sid, status: "idle")
        w.drain()
        XCTAssertEqual(seen[100]?.activity, .idle)
    }

    /// `claude` unlinks its file only on a clean exit, so a crash leaks one.
    func testSkipsDeadProcesses() throws {
        let sid = UUID()
        try write(pid: 100, sid: sid, status: "busy")

        var seen: [pid_t: ClaudeStatusFile.Entry] = [:]
        watcher(alive: { _ in false }) { seen = $0 }.drain()

        XCTAssertTrue(seen.isEmpty)
    }

    /// A torn read must not look like "session gone" — the last good status stands.
    func testTornFileKeepsLastKnownStatus() throws {
        let sid = UUID()
        try write(pid: 100, sid: sid, status: "busy")

        var seen: [pid_t: ClaudeStatusFile.Entry] = [:]
        let w = watcher { seen = $0 }
        w.drain()

        // Truncate mid-object, exactly as an in-place rewrite can be observed.
        try Data(#"{"pid":100,"sessi"#.utf8)
            .write(to: dir.appendingPathComponent("100.json"))
        w.drain()

        XCTAssertEqual(seen[100]?.activity, .busy)
    }

    func testRemovedFileDropsSession() throws {
        let sid = UUID()
        try write(pid: 100, sid: sid, status: "busy")

        var seen: [pid_t: ClaudeStatusFile.Entry] = [:]
        let w = watcher { seen = $0 }
        w.drain()

        try FileManager.default.removeItem(at: dir.appendingPathComponent("100.json"))
        w.drain()

        XCTAssertTrue(seen.isEmpty)
    }

    func testIgnoresNonPIDFiles() throws {
        try Data("{}".utf8).write(to: dir.appendingPathComponent("notes.json"))

        var called = false
        watcher { _ in called = true }.drain()

        XCTAssertTrue(called, "drain still reports an empty map")
    }

    func testMissingRootIsNotAnError() {
        let missing = dir.appendingPathComponent("nope", isDirectory: true)
        var seen: [pid_t: ClaudeStatusFile.Entry] = [:]
        SessionStatusWatcher(root: missing, isAlive: { _ in true }) { seen = $0 }.drain()
        XCTAssertTrue(seen.isEmpty)
    }

    func testReportsRowsKeyedByPID() throws {
        let sid = UUID()
        try write(pid: 4242, sid: sid, status: "busy")

        var reported: [pid_t: ClaudeStatusFile.Entry] = [:]
        watcher { reported = $0 }.drain()

        XCTAssertEqual(reported[4242]?.sessionID, sid)
    }

    /// Two processes on one conversation used to collapse into one row, keeping only the
    /// newest `startedAt`. Both are real and both must survive.
    func testTwoProcessesOnOneConversationAreBothReported() throws {
        let sid = UUID()
        try write(pid: 100, sid: sid, status: "busy", startedAt: 1)
        try write(pid: 200, sid: sid, status: "waiting", startedAt: 2)

        var reported: [pid_t: ClaudeStatusFile.Entry] = [:]
        watcher { reported = $0 }.drain()

        XCTAssertEqual(reported.count, 2)
        XCTAssertEqual(reported[100]?.activity, .busy)
        XCTAssertEqual(reported[200]?.activity, .waiting)
    }

    /// A crash leaks its file, and macOS later hands the pid to somebody else. The pid is alive,
    /// but the process that wrote the file is not.
    func testSkipsAFileLeftByAnEarlierHolderOfItsPID() throws {
        let written = 1_795_960_799_496.0
        try write(pid: 100, sid: UUID(), status: "idle", startedAt: written)

        var seen: [pid_t: ClaudeStatusFile.Entry] = [:]
        let week = 7 * 24 * 3600 * 1000.0
        let w = watcher(startTime: { _ in self.micros(written + week) }) { seen = $0 }
        w.drain()
        XCTAssertTrue(seen.isEmpty, "the process now on this pid started after the file was written")

        w.drain()
        XCTAssertTrue(seen.isEmpty, "and an unchanged file stays skipped when it is served from cache")
    }

    /// `claude` writes its file some seconds into its boot, so a genuine row always starts after
    /// its process does.
    func testKeepsAFileWrittenByTheProcessHoldingItsPID() throws {
        let written = 1_795_960_799_496.0
        try write(pid: 100, sid: UUID(), status: "busy", startedAt: written)

        var seen: [pid_t: ClaudeStatusFile.Entry] = [:]
        watcher(startTime: { _ in self.micros(written - 18_000) }) { seen = $0 }.drain()

        XCTAssertEqual(seen[100]?.activity, .busy)
    }

    /// A clock stepped back during boot must not hide a live agent.
    func testToleratesASmallClockStep() throws {
        let written = 1_795_960_799_496.0
        try write(pid: 100, sid: UUID(), status: "busy", startedAt: written)

        var seen: [pid_t: ClaudeStatusFile.Entry] = [:]
        watcher(startTime: { _ in self.micros(written + 5_000) }) { seen = $0 }.drain()

        XCTAssertEqual(seen[100]?.activity, .busy)
    }

    /// The process that inherited the pid is a `claude` on the same account, so it overwrites
    /// the leaked file with its own.
    func testAFileRewrittenByThePIDsNewHolderIsReported() throws {
        let leaked = 1_795_960_799_496.0
        let started = leaked + 7 * 24 * 3600 * 1000
        let mine = UUID()
        try write(pid: 100, sid: UUID(), status: "idle", startedAt: leaked)

        var seen: [pid_t: ClaudeStatusFile.Entry] = [:]
        let w = watcher(startTime: { _ in self.micros(started) }) { seen = $0 }
        w.drain()
        XCTAssertTrue(seen.isEmpty, "the premise: the leaked file is skipped")

        try write(pid: 100, sid: mine, status: "busy", startedAt: started + 8_000)
        w.drain()
        XCTAssertEqual(seen[100]?.sessionID, mine)
    }
}
