import XCTest
@testable import FlightDeck

// @MainActor: mirrors FlywheelWatcherTests — FlywheelObserveService is @MainActor, so its
// init and every call below must run on the main actor; annotating the class lets the
// brief's test bodies call it without an explicit `await`.
@MainActor
final class FlywheelObserveServiceTests: XCTestCase {
    func testEnableThenDisableIsIdempotentAndScoped() async {
        let fake = MultiRunner()
        let svc = FlywheelObserveService(reads: FlywheelReadCommands(runner: fake, brPath: "br"), clock: nil)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        svc.enable(project: dir.path, watchPaths: [])
        svc.enable(project: dir.path, watchPaths: [])       // idempotent — no second watcher
        try? await Task.sleep(for: .milliseconds(150))      // let the priming poll land
        XCTAssertNotNil(svc.projection(forProject: dir.path), "enabled ⇒ a projection exists")
        svc.disable(project: dir.path)
        XCTAssertNil(svc.projection(forProject: dir.path), "disabled ⇒ nil")
    }

    func testKeyStandardizesLikePreferencesStore() {
        XCTAssertEqual(FlywheelObserveService.key("/tmp/p/"), FlywheelObserveService.key("/tmp/p"))
    }

    func testProjectionChangeInvokesNotifierHook() async {
        let fake = MultiRunner()
        let svc = FlywheelObserveService(reads: FlywheelReadCommands(runner: fake, brPath: "br"), clock: nil)
        var fired = 0
        svc.onProjectionsChanged = { _ in fired += 1 }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        svc.enable(project: dir.path, watchPaths: [])
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertGreaterThan(fired, 0)
    }

    func testDisableBeforePrimingPollDoesNotResurrectProjection() async {
        let fake = MultiRunner()
        let svc = FlywheelObserveService(reads: FlywheelReadCommands(runner: fake, brPath: "br"), clock: nil)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        svc.enable(project: dir.path, watchPaths: [])
        svc.disable(project: dir.path)                       // synchronous, before the unawaited priming Task runs its body
        try? await Task.sleep(for: .milliseconds(150))       // let the in-flight repoll complete
        XCTAssertNil(svc.projection(forProject: dir.path),
                     "a repoll in flight at disable time must not resurrect a disabled projection")
    }

    // MARK: Local lanes

    private final class Counts { var polls = 0; var local: [[String: FlywheelProjection]] = []; var now = Date(timeIntervalSince1970: 1_790_000_000) }

    private func observing(_ dir: String, _ counts: Counts) async -> FlywheelObserveService {
        let svc = FlywheelObserveService(reads: FlywheelReadCommands(runner: MultiRunner(), brPath: "br"), clock: nil, now: { counts.now })
        svc.localLanes = { _ in LocalLanes(agents: [.init(name: "CopperDuck"), .init(name: "BlueLake")]) }
        svc.onProjectionsChanged = { _ in counts.polls += 1 }
        svc.onLocalLanesChanged = { counts.local.append($0) }
        svc.enable(project: dir, watchPaths: [])
        for _ in 0..<200 where svc.projection(forProject: dir) == nil { try? await Task.sleep(for: .milliseconds(5)) }
        return svc
    }

    func testALockChangeIsProjectedAndIsNotAPoll() async {
        let counts = Counts(), dir = "/tmp/observe-\(UUID().uuidString)"
        let svc = await observing(dir, counts)
        XCTAssertEqual(svc.projection(forProject: dir)?.agents.map(\.name), ["CopperDuck", "BlueLake"])
        XCTAssertEqual(counts.polls, 1)
        svc.localLanes = { [now = counts.now] _ in
            LocalLanes(agents: [.init(name: "CopperDuck"), .init(name: "BlueLake")],
                       reservations: [.init(file: "a.swift", holder: "CopperDuck", since: now, waiters: ["BlueLake"])])
        }
        counts.now += 2
        svc.drain()
        let agents = svc.projection(forProject: dir)?.agents
        XCTAssertEqual(agents?.first?.holds, ["a.swift"])
        XCTAssertEqual(agents?.last?.waitsOn.map(\.file), ["a.swift"])
        XCTAssertEqual(counts.local.count, 1)
        XCTAssertEqual(counts.polls, 1, "onProjectionsChanged makes the swarm read br")
    }

    func testALockChangeAfterDisableIsDropped() async {
        let counts = Counts(), dir = "/tmp/observe-\(UUID().uuidString)"
        let svc = await observing(dir, counts)
        svc.disable(project: dir)
        svc.localLanes = { _ in LocalLanes() }
        counts.now += 2
        svc.drain()
        XCTAssertNil(svc.projection(forProject: dir))
        XCTAssertEqual(counts.local.count, 0)
    }

    /// A row that says someone waits must be able to stop saying it, whoever is looking.
    func testAProjectWithAWaiterIsFollowedUntilNobodyWaits() async {
        let counts = Counts(), dir = "/tmp/observe-\(UUID().uuidString)"
        let svc = await observing(dir, counts)
        var reads = 0
        var held: [FlywheelReadCommands.RawReservation] = [.init(file: "a.swift", holder: "CopperDuck", since: counts.now, waiters: ["BlueLake"])]
        svc.localLanes = { _ in reads += 1; return LocalLanes(reservations: held) }
        counts.now += 2
        svc.drain()
        svc.wantsLocalLanes = { _ in false }
        held = []
        counts.now += 2
        svc.drain()
        XCTAssertEqual(svc.projection(forProject: dir)?.reservations, [])
        let after = reads
        counts.now += 2
        svc.drain()
        XCTAssertEqual(reads, after, "nothing depends on it any more")
    }
}
