import XCTest
@testable import FlightDeck

@MainActor
final class FlywheelWatcherTests: XCTestCase {
    /// The number of `reads.*` calls one repoll makes: `inProgressBeads` and `depEdges`. The agents
    /// and the file locks are Flight Deck's own (`LocalLanes`).
    let expectedReadsPerPoll = 2

    func testUnchangedMtimeDoesNotRepoll() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let beads = dir.appendingPathComponent("beads.db"); FileManager.default.createFile(atPath: beads.path, contents: Data())
        let fake = MultiRunner()
        let reads = FlywheelReadCommands(runner: fake, brPath: "br")
        var snaps = 0
        let w = FlywheelWatcher(project: dir.path, watchPaths: [beads], reads: reads, clock: nil,
                                onChange: { _ in snaps += 1 })
        await w.repollNow()                 // priming read
        let baseline = fake.argv.count
        w.drain(); w.drain()                // no file change between/after
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(fake.argv.count, baseline, "an unchanged mtime must not shell out again")
    }

    func testChangedMtimeCoalescesToOneRepoll() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let beads = dir.appendingPathComponent("beads.db"); FileManager.default.createFile(atPath: beads.path, contents: Data())
        let fake = MultiRunner()
        let reads = FlywheelReadCommands(runner: fake, brPath: "br")
        let w = FlywheelWatcher(project: dir.path, watchPaths: [beads], reads: reads, clock: nil,
                                debounce: .milliseconds(50), onChange: { _ in })
        // Priming via `repollNow()` establishes the baseline mtime synchronously (before this
        // call returns), same as `testUnchangedMtimeDoesNotRepoll` — an initial `drain()`
        // instead would itself schedule a spurious repoll (empty cache vs. a real mtime) that
        // only gets cancelled by the real write below landing inside its debounce window, which
        // rode a 20ms-sleep-vs-50ms-debounce margin rather than being structurally guaranteed.
        await w.repollNow()
        try? await Task.sleep(for: .milliseconds(20))
        try? "x".write(to: beads, atomically: true, encoding: .utf8)   // change it
        let before = fake.argv.count
        w.drain(); w.drain(); w.drain()             // a burst
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(fake.argv.count - before, expectedReadsPerPoll,
                       "a burst must coalesce into exactly one repoll")
    }

    /// A `FlywheelProcessRunner` that writes to a watched path the instant its first call
    /// lands and before it returns — simulating a real external mutation racing an in-flight
    /// repoll's subprocess round-trip.
    private final class WriteDuringReadRunner: FlywheelProcessRunner, @unchecked Sendable {
        let watchedPath: URL
        var responses: [String: (String, Int32)] = [:]
        /// Locked: a repoll issues its reads concurrently (`async let`), so `argv.append` and
        /// the `hasWritten` check-then-set raced across tasks. The unguarded append corrupted the
        /// array and segfaulted a unit shard (`Segmentation fault: 11` in
        /// `testWriteDuringInFlightReadIsNotDropped`) while a repoll made four reads —
        /// the same failure `MultiRunner` was locked for. Locking `hasWritten` also keeps the
        /// "first call writes, exactly once" contract this test depends on.
        private let lock = NSLock()
        private var recorded: [[String]] = []
        private var hasWritten = false
        var argv: [[String]] { lock.withLock { recorded } }

        init(watchedPath: URL) { self.watchedPath = watchedPath }

        func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) {
            let isFirst: Bool = lock.withLock {
                recorded.append([exe] + args)
                defer { hasWritten = true }
                return !hasWritten
            }
            if isFirst {
                // Mutates synchronously, before `run` returns — guarantees this write
                // happens-before the `await` in `repollNow()` completes, so the race is
                // deterministic rather than timing-dependent.
                try? "changed-during-read".write(to: watchedPath, atomically: true, encoding: .utf8)
            }
            let key = ([exe] + args.prefix(2)).joined(separator: " ")
            return lock.withLock { responses[key] ?? ("", 127) }
        }
    }

    /// Regression for the "Needs fixes" review finding: recording the mtime baseline *after*
    /// the reads land would stat the write below's newer mtime and fold it straight into
    /// "already seen" — dropping the change until some unrelated later write re-trips the
    /// gate. The baseline must be captured before the reads are issued instead, so a write
    /// landing mid-flight leaves a newer mtime than what got cached, and the very next
    /// `drain()` still schedules a follow-up repoll for it.
    func testWriteDuringInFlightReadIsNotDropped() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let beads = dir.appendingPathComponent("beads.db"); FileManager.default.createFile(atPath: beads.path, contents: Data())
        let fake = WriteDuringReadRunner(watchedPath: beads)
        let reads = FlywheelReadCommands(runner: fake, brPath: "br")
        let w = FlywheelWatcher(project: dir.path, watchPaths: [beads], reads: reads, clock: nil,
                                debounce: .milliseconds(50), onChange: { _ in })

        // The runner mutates `beads` while this read is in flight, before `repollNow()`
        // records its baseline mtime.
        await w.repollNow()
        let before = fake.argv.count

        // The mid-flight write must still show up as a moved mtime here.
        w.drain()
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(fake.argv.count - before, expectedReadsPerPoll,
                       "a write that lands during an in-flight repoll must not be silently absorbed into the new baseline")
    }

    /// br as it was when a read began: the first in-progress read answers only once the test lets it.
    /// Like the real runner, it has no answer for a task that was cancelled.
    private final class HeldRunner: FlywheelProcessRunner, @unchecked Sendable {
        private let lock = NSLock()
        private var lists = 0
        private var held: CheckedContinuation<Void, Never>?
        var isHeld: Bool { lock.withLock { held != nil } }
        func release() { lock.withLock { held }?.resume() }

        func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) {
            guard args.first == "list" else { return ("", 127) }
            let isFirst = lock.withLock { lists += 1; return lists == 1 }
            if isFirst { await withCheckedContinuation { c in lock.withLock { held = c } } }
            try Task.checkCancellation()
            guard isFirst else { return (#"{"issues":[]}"#, 0) }
            return (#"{"issues":[{"id":"t-1","title":"t","status":"in_progress","assignee":"CopperDuck"}]}"#, 0)
        }
    }

    /// The beat that sees the change uses it up, and the poll it asks for is refused while one runs.
    func testAChangeDuringAPollIsSeenWithoutAFurtherChange() async throws {
        try await changeDuringAPoll { await $0.repollNow() }
    }

    /// The same for a poll that a beat asked for: the next beat's wait replaces that one's.
    func testAChangeDuringAPollThatABeatAskedForIsSeenToo() async throws {
        try await changeDuringAPoll { $0.drain() }
    }

    private func changeDuringAPoll(line: UInt = #line, _ start: @escaping @MainActor (FlywheelWatcher) async -> Void) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let beads = dir.appendingPathComponent("beads.db")
        try Data().write(to: beads)
        let br = HeldRunner()
        var seen: [[String]?] = []       // nil: a read without an answer
        let w = FlywheelWatcher(project: dir.path, watchPaths: [beads], reads: FlywheelReadCommands(runner: br, brPath: "br"), clock: nil,
                                debounce: .milliseconds(10), onChange: { seen.append($0.beads?.map(\.id)) })
        let poll = Task { await start(w) }
        for _ in 0..<500 where !br.isHeld { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(br.isHeld, line: line)
        try "closed".write(to: beads, atomically: true, encoding: .utf8)
        w.drain()
        try await Task.sleep(for: .milliseconds(300))      // past the debounce, with the poll still running
        XCTAssertEqual(seen, [], line: line)
        br.release()
        await poll.value
        for _ in 0..<3 { w.drain(); try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(seen, [["t-1"], []], line: line)
    }

    // MARK: Local lanes

    /// A watcher over a br that has answered once, a settable clock and settable local lanes.
    private final class LocalRig {
        let fake = MultiRunner()
        var lanes = LocalLanes(agents: [.init(name: "CopperDuck")])
        var wanted = true
        var waited = false
        var reads = 0
        var now = Date(timeIntervalSince1970: 1_790_000_000)
        var polls: [FlywheelSnapshot] = []
        var local: [FlywheelSnapshot] = []
        private(set) var watcher: FlywheelWatcher!

        @MainActor init() {
            fake.responses["br list --status"] = (#"{"issues":[{"id":"t-1","title":"t","status":"in_progress","assignee":"CopperDuck"}]}"#, 0)
            watcher = FlywheelWatcher(project: "/tmp/local-lanes", watchPaths: [], reads: FlywheelReadCommands(runner: fake, brPath: "br"),
                                      localLanes: { [unowned self] in self.reads += 1; return self.lanes },
                                      wantsLocalLanes: { [unowned self] in self.wanted }, showsWaiter: { [unowned self] in self.waited }, now: { [unowned self] in self.now },
                                      onLocalChange: { [unowned self] in self.local.append($0) },
                                      onChange: { [unowned self] in self.polls.append($0) })
        }

        func lock(_ file: String) {
            lanes.reservations.append(.init(file: file, holder: "CopperDuck", since: now, waiters: []))
        }
    }

    func testAPollCarriesTheLocalLanes() async {
        let rig = LocalRig()
        rig.lock("a.swift")
        await rig.watcher.repollNow()
        XCTAssertEqual(rig.polls.map(\.agents), [[.init(name: "CopperDuck")]])
        XCTAssertEqual(rig.polls.first?.reservations?.map(\.file), ["a.swift"])
    }

    func testALockChangeRedrawsWithoutRunningBr() async {
        let rig = LocalRig()
        await rig.watcher.repollNow()
        let runs = rig.fake.argv.count
        XCTAssertEqual(runs, expectedReadsPerPoll)
        rig.lock("a.swift")
        rig.now += 2
        rig.watcher.drain()
        XCTAssertEqual(rig.local.map { $0.reservations?.map(\.file) }, [["a.swift"]])
        XCTAssertEqual(rig.local.first?.beads?.map(\.id), ["t-1"], "with the last br lanes")
        rig.now += 2
        rig.watcher.drain()
        try? await Task.sleep(for: .milliseconds(300))      // past the repoll debounce
        XCTAssertEqual(rig.local.count, 1, "nothing changed since")
        XCTAssertEqual(rig.fake.argv.count, runs)
        XCTAssertEqual(rig.polls.count, 1)
    }

    func testANewTabRedrawsWithoutRunningBr() async {
        let rig = LocalRig()
        await rig.watcher.repollNow()
        rig.lanes.agents.append(.init(name: "BlueLake"))
        rig.now += 2
        rig.watcher.drain()
        XCTAssertEqual(rig.local.last?.agents?.map(\.name), ["CopperDuck", "BlueLake"])
        XCTAssertEqual(rig.fake.argv.count, expectedReadsPerPoll)
    }

    func testLockChangesAreAtMostOnePerTwoSeconds() async {
        let rig = LocalRig()
        await rig.watcher.repollNow()
        // The app's beat for ten seconds, with a new lock before each.
        for beat in 0..<20 {
            rig.now += 0.5
            rig.lock("f\(beat).swift")
            rig.watcher.drain()
        }
        XCTAssertEqual(rig.local.count, 5)
        rig.lock("last.swift")
        rig.now += 0.5
        rig.watcher.drain()
        XCTAssertEqual(rig.local.count, 5)
        for _ in 0..<3 { rig.now += 0.5; rig.watcher.drain() }
        XCTAssertEqual(rig.local.count, 6)
        XCTAssertEqual(rig.local.last?.reservations?.last?.file, "last.swift", "a change held back is sent, not lost")
    }

    /// No drawer, no notification: the locks are not even read.
    func testNothingIsReadWhileNothingDependsOnIt() async {
        let rig = LocalRig()
        await rig.watcher.repollNow()
        let reads = rig.reads
        rig.wanted = false
        rig.lock("a.swift")
        for _ in 0..<10 { rig.now += 2; rig.watcher.drain() }
        XCTAssertEqual(rig.reads, reads)
        XCTAssertEqual(rig.local.count, 0)
        rig.wanted = true
        rig.watcher.drain()
        XCTAssertEqual(rig.local.last?.reservations?.map(\.file), ["a.swift"], "at the first beat that wants it")
    }

    func testALockChangeBeforeTheFirstPollWaitsForIt() async {
        let rig = LocalRig()
        rig.lock("a.swift")
        rig.now += 2
        rig.watcher.drain()
        XCTAssertEqual(rig.local.count, 0, "br has not been read yet")
        await rig.watcher.repollNow()
        XCTAssertEqual(rig.polls.last?.reservations?.map(\.file), ["a.swift"])
    }

    /// What a notification waits for can be time alone, so a standing wait is looked at once a minute.
    func testAStandingWaitIsSentOnceAMinuteThoughNothingChanged() async {
        let rig = LocalRig()
        await rig.watcher.repollNow()
        func beats(_ seconds: Int) { for _ in 0..<(seconds * 2) { rig.now += 0.5; rig.watcher.drain() } }
        beats(600)
        XCTAssertEqual(rig.local.count, 0, "nobody waits")
        rig.waited = true
        beats(59)
        let first = rig.local.count
        beats(600)
        XCTAssertEqual(rig.local.count - first, 10)
        rig.lock("a.swift")
        beats(2)
        let changed = rig.local.count
        XCTAssertEqual(changed - first, 11, "a change still goes at once")
        beats(57)
        XCTAssertEqual(rig.local.count, changed, "a minute from that")
        rig.wanted = false
        beats(600)
        XCTAssertEqual(rig.local.count, changed)
        XCTAssertEqual(rig.fake.argv.count, expectedReadsPerPoll, "and br is never run")
    }
}
