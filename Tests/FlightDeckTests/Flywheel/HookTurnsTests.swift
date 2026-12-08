import IntakeKit
import XCTest
@testable import FlightDeck

/// One at a time in each repository, whoever asks.
@MainActor
final class HookTurnsTests: XCTestCase {
    private struct Failed: Error {}
    private var made: [HookRig] = []
    private var events: [String] = []
    override func tearDown() { made.forEach { $0.cleanUp() }; made = []; events = [] }
    private func rig() throws -> HookRig {
        let r = try HookRig()
        made.append(r)
        return r
    }

    /// Takes a turn on `hooks` that ends when `gate` opens.
    private func turn(_ name: String, _ turns: HookTurns, _ hooks: RepoHooks, until gate: Gate) -> Task<Void, Error> {
        Task { @MainActor in
            try await turns.take(hooks) {
                events.append("\(name) began")
                await gate.wait()
                events.append("\(name) ended")
            }
        }
    }
    @MainActor private final class Gate {
        private var isOpen = false
        func open() { isOpen = true }
        func wait() async { while !isOpen { try? await Task.sleep(for: .milliseconds(5)) } }
    }
    private func wait(for event: String, line: UInt = #line) async {
        let end = Date().addingTimeInterval(20)
        while !events.contains(event), Date() < end { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(events.contains(event), "\(event): \(events)", line: line)
    }

    func testTwoHookTurnsExcludeEachOtherInOneRepository() async throws {
        let r = try rig(), gate = Gate()
        let worktree = r.root.appendingPathComponent("tree")
        try r.git("worktree", "add", "-q", "-b", "side", worktree.path)
        let first = turn("first", HookTurns(), r.hooks(), until: gate)
        await wait(for: "first began")
        let second = turn("second", HookTurns(), r.hooks(at: worktree), until: gate)
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(events, ["first began"])
        gate.open()
        try await first.value
        try await second.value
        XCTAssertEqual(events, ["first began", "first ended", "second began", "second ended"])
    }

    func testTwoRepositoriesDoNotWaitForEachOther() async throws {
        let one = try rig(), two = try rig(), gate = Gate(), open = Gate()
        open.open()
        let first = turn("first", HookTurns(), one.hooks(), until: gate)
        await wait(for: "first began")
        try await turn("second", HookTurns(), two.hooks(), until: open).value
        XCTAssertEqual(events, ["first began", "second began", "second ended"])
        gate.open()
        try await first.value
    }

    /// The turns live as long as the app, so one that is never given back would stop every later one.
    func testATurnThatFailsOrIsCancelledIsGivenBack() async throws {
        let r = try rig(), gate = Gate()
        do {
            try await HookTurns().take(r.hooks()) { throw Failed() }
            XCTFail("it threw nothing")
        } catch is Failed {}
        let running = turn("running", HookTurns(), r.hooks(), until: gate)
        await wait(for: "running began")
        let waiting = turn("waiting", HookTurns(), r.hooks(), until: gate)
        try await Task.sleep(for: .milliseconds(300))
        running.cancel()
        waiting.cancel()
        gate.open()
        _ = await running.result
        _ = await waiting.result
        try await HookTurns().take(r.hooks()) { events.append("after") }
        XCTAssertEqual(events.last, "after")
        let key = try XCTUnwrap(try r.hooks().repository()?.path)
        XCTAssertFalse(HookTurns.isTaken(key))
    }
}
