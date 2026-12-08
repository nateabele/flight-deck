import Darwin
import XCTest
@testable import FlightDeck

/// What an agent waits before each edit: the built `flightdeck`, run as the hook runs it, against a test
/// app whose main thread is idle, busy or stuck.
///
/// The budgets are printed with what was measured, not asserted: this Mac may be building something else.
/// What is asserted holds under any load: the hook never fails, never takes more than 2.5 s, and after a
/// miss does not wait again for 30 s.
///
/// | Main thread | Budget |
/// |---|---|
/// | idle | p50 60 ms, p95 150 ms |
/// | blocked 80% of the time, 50 ms at a time | p95 500 ms |
/// | blocked | the first 2.5 s, the rest 150 ms |
@MainActor
final class LockHookLatencyTests: XCTestCase {
    private static let runs = 100
    /// The hook gives up at 2 s.
    private static let most = 2_500.0

    private var rig: LockEndToEndRig!
    private var agent: LockEndToEndRig.Agent!

    override func setUp() async throws {
        rig = try await LockEndToEndRig.make()
        agent = try await rig.launch("fx-1", "fx-2")[0]
        // The first run of a freshly built binary pays for its signature check.
        _ = try await rig.box.flightdeck(["--help"])
    }
    override func tearDown() async throws {
        XCTAssertEqual(rig?.trapped, [], "am, or an agent's own CLI, was run")
        await rig?.remove()
        rig = nil
    }

    // MARK: Idle

    func testAnIdleApp() async throws {
        let direct = try await measure("idle", files("idle"), budget: "p50 60, p95 150")
        assertPromises(direct)
        XCTAssertEqual(locked("idle"), Self.runs, "each was answered: a hook that is not answered locks nothing")

        let script = try await measure("idle, through lock-edit.sh", files("script"), throughScript: true, budget: "none")
        assertPromises(script)
        XCTAssertEqual(locked("script"), Self.runs)

        // The app greets each hook with the whole fleet, so the more tabs, the more there is to read.
        for _ in 0..<100 { _ = rig.store.newSession(in: rig.git.repo, selecting: false) }
        let crowded = try await measure("idle, 100 more tabs", files("crowded"), budget: "p50 60, p95 150")
        assertPromises(crowded)
        XCTAssertEqual(locked("crowded"), Self.runs)

        let nothing = Array(repeating: Call(executable: "/usr/bin/true", arguments: [], environment: [:], stdin: "/dev/null"), count: Self.runs)
        report("for comparison, /usr/bin/true", Samples(await offMain { nothing.map { $0.run() } }), budget: "none")
    }

    // MARK: Busy

    func testAMainThreadThatIsBlockedMostOfTheTime() async throws {
        let blocker = Blocker()
        blocker.start()
        let samples = try await measure("main thread blocked 80%", files("busy"), budget: "p95 500")
        let share = blocker.stop()
        print("[lock hook] main thread blocked 80%: it really was blocked \(Int(share * 100))% of the time; \(locked("busy")) of \(Self.runs) answered")
        XCTAssertGreaterThan(share, 0.6, "or this measured nothing")
        assertPromises(samples)
        XCTAssertGreaterThan(locked("busy"), 0, "it is slow, not stuck")
    }

    // MARK: Stuck

    func testAMainThreadThatIsBlocked() async throws {
        let calls = try files("stuck").map { try call($0) }
        let began = Date(), load = Samples.load
        let samples = blockMainThread { calls.map { $0.run() } }
        let elapsed = Date().timeIntervalSince(began)
        report("main thread blocked, the first", Samples([samples[0]]), budget: "max 2500", loadBefore: load)
        report("main thread blocked, the rest", Samples(Array(samples.dropFirst())), budget: "max 150", loadBefore: load)
        assertPromises(Samples(samples))
        XCTAssertGreaterThan(samples[0].milliseconds, 1_500, "it waited for an answer, so the app really was stuck")
        // One more wait is right only once the 30 s of the last one are over.
        let waits = samples.filter { $0.milliseconds > 1_000 }.count
        XCTAssertLessThanOrEqual(waits, 1 + Int(elapsed / 30), "after a miss, no waiting")
        XCTAssertTrue(rig.box.markerExists)
        XCTAssertEqual(locked("stuck"), 0)
    }

    // MARK: Measuring

    /// The hook for one edit, with everything it needs read already: the main thread may be stuck.
    private struct Call: Sendable {
        let executable: String, arguments: [String], environment: [String: String], stdin: String
        func run() -> Child { Child.run(executable, arguments, environment: environment, stdin: stdin) }
    }

    /// A file for each run, so that an answered hook can be told from one that gave up: both are silent.
    private func files(_ name: String) -> [String] { (0..<Self.runs).map { "\(name)-\($0).txt" } }
    private func locked(_ name: String) -> Int { rig.held.filter { $0.hasPrefix(name + "-") && $0.hasSuffix(" " + agent.name) }.count }

    private func call(_ path: String, throughScript: Bool = false) throws -> Call {
        let stdin = rig.box.root.appendingPathComponent("payload-" + path)
        try rig.payload(path).write(to: stdin)
        let environment = try rig.environment(of: agent.id)
        return throughScript
            ? Call(executable: try XCTUnwrap(LockEndToEndRig.script), arguments: ["claude"], environment: environment, stdin: stdin.path)
            : Call(executable: LockCLIRig.cli, arguments: ["lock", "edit-hook", "--agent", "claude"], environment: environment, stdin: stdin.path)
    }

    private func measure(_ what: String, _ files: [String], throughScript: Bool = false, budget: String) async throws -> Samples {
        let calls = try files.map { try call($0, throughScript: throughScript) }
        let before = Samples.load
        let samples = Samples(await offMain { calls.map { $0.run() } })
        report(what, samples, budget: budget, loadBefore: before)
        return samples
    }

    private func report(_ what: String, _ samples: Samples, budget: String, loadBefore: String? = nil) {
        print("[lock hook] \(what): \(samples) (budget, ms: \(budget)); load \(loadBefore.map { $0 + " before, " } ?? "")\(Samples.load) after")
    }

    private func assertPromises(_ samples: Samples, line: UInt = #line) {
        XCTAssertEqual(samples.all.map(\.status), Array(repeating: 0, count: Self.runs), "every hook exits 0", line: line)
        XCTAssertLessThan(samples.worst, Self.most, line: line)
    }

    private func offMain<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async { done.resume(returning: work()) }
        }
    }

    /// Runs `work` elsewhere and lets nothing run on the main thread until it is done.
    private func blockMainThread<T: Sendable>(_ work: @escaping @Sendable () -> T) -> T {
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: T?
        DispatchQueue.global(qos: .userInitiated).async {
            result = work()
            done.signal()
        }
        done.wait()
        return result!
    }

    /// Blocks the main thread for 50 ms, lets it run for 12.5, and so on.
    @MainActor
    private final class Blocker {
        private var began = ContinuousClock.now, blocked = Duration.zero, running = false

        func start() {
            began = .now
            running = true
            block()
        }
        /// The part of the time it was blocked.
        func stop() -> Double {
            running = false
            return blocked / began.duration(to: .now)
        }
        private func block() {
            guard running else { return }
            let from = ContinuousClock.now
            usleep(50_000)
            blocked += from.duration(to: .now)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.0125) { self.block() }
        }
    }
}

/// One process, timed from just before it was started until it was reaped.
private struct Child: Sendable {
    let milliseconds: Double
    let status: Int32

    /// `posix_spawn` and `waitpid`: `Process` may need a run loop, and here the main one may be stuck.
    static func run(_ executable: String, _ arguments: [String], environment: [String: String], stdin: String) -> Child {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, stdin, O_RDONLY, 0)
        for output: Int32 in [1, 2] { posix_spawn_file_actions_addopen(&actions, output, "/dev/null", O_WRONLY, 0) }
        var argv = ([executable] + arguments).map { strdup($0) } + [nil]
        var envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var pid: pid_t = 0
        let from = ContinuousClock.now
        let error = posix_spawn(&pid, executable, &actions, nil, &argv, &envp)
        guard error == 0 else { return Child(milliseconds: 0, status: -error) }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1, errno == EINTR {}
        let took = from.duration(to: .now) / .milliseconds(1)
        // Ended by itself: its exit status. Else the signal that ended it, as a shell gives it.
        return Child(milliseconds: took, status: status & 0x7f == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f))
    }
}

private struct Samples: CustomStringConvertible {
    let all: [Child]
    init(_ all: [Child]) { self.all = all }

    private var sorted: [Double] { all.map(\.milliseconds).sorted() }
    var worst: Double { sorted.last ?? 0 }
    private func percentile(_ p: Double) -> Double {
        sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, max(0, Int((p * Double(sorted.count)).rounded(.up)) - 1))]
    }
    var description: String {
        func ms(_ value: Double) -> String { String(format: "%.1f", value) }
        return "n=\(all.count) p50=\(ms(percentile(0.5))) p95=\(ms(percentile(0.95))) max=\(ms(worst)) ms"
    }

    /// The load average of the last minute.
    static var load: String {
        var average = [0.0]
        return getloadavg(&average, 1) == 1 ? String(format: "%.1f", average[0]) : "?"
    }
}
