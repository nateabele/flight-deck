import Darwin
import XCTest
@testable import IntakeKit

/// A Gemini seat's result line is its answer, even when agy runs on after printing it
/// (2026-11-27: a Draft seat answered at 17:05, was killed at 19:30, and was counted failed).
final class AgentResultWatchTests: XCTestCase {
    private static let result = Data(#"{"event":"result","result":{"conversation_id":"c1","status":"SUCCESS","structured_output":{"plan":"P"}}}"#.utf8)
    private static let step = Data(#"{"event":"step_update","step_update":{"tool_name":"finish","parameters":{"plan":"{\"event\":\"result\"}"}}}"#.utf8)

    private final class Signals: @unchecked Sendable {
        private let lock = NSLock()
        private var sent: [(Int32, Int32)] = []
        func record(_ pid: Int32, _ signal: Int32) { lock.lock(); sent.append((pid, signal)); lock.unlock() }
        var all: [(Int32, Int32)] { lock.lock(); defer { lock.unlock() }; return sent }
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 10, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertTrue(condition(), what)
    }

    func testOnlyAWholeResultEventCounts() {
        XCTAssertTrue(AgentResultWatch.isResult(Self.result))
        XCTAssertFalse(AgentResultWatch.isResult(Self.step), "a step that quotes a result event is not one")
        XCTAssertFalse(AgentResultWatch.isResult(Data(#"{"event":"result","res"#.utf8)), "half a line is not one")
        XCTAssertNil(AgentResultWatch(agent: .claude, label: "t"), "claude and codex end their streams by exiting")
        XCTAssertNil(AgentResultWatch(agent: .codex, label: "t"))
    }

    /// The result line split across chunks, then nothing: SIGTERM after the grace, SIGKILL after
    /// that, both to the group, and the run settles as a clean exit with the stop in stderr.
    func testACLIThatRunsOnAfterItsResultIsStoppedAndItsAnswerKept() {
        let signals = Signals()
        let watch = AgentResultWatch(agent: .gemini, label: "t", grace: 0.2, killAfter: 0.2) { signals.record($0, $1) }!
        watch.spawned(4242)
        watch.feed(Self.step + Data("\n".utf8))
        let half = Self.result.count / 2
        watch.feed(Self.result.prefix(half))
        watch.feed(Self.result.dropFirst(half) + Data("\n".utf8))
        waitUntil("SIGTERM then SIGKILL") { signals.all.count == 2 }
        XCTAssertEqual(signals.all.map(\.0), [4242, 4242])
        XCTAssertEqual(signals.all.map(\.1), [SIGTERM, SIGKILL])
        let settled = watch.settle(CommandResult(stdout: Self.result, stderr: "terminated by signal 15", exitCode: 143))
        XCTAssertEqual(settled.exitCode, 0)
        XCTAssertTrue(settled.stderr.hasPrefix("Flight Deck stopped the CLI"), settled.stderr)
        XCTAssertTrue(settled.stderr.contains("terminated by signal 15"))
    }

    /// The usual case: agy exits on its own right after the line, and nothing is signalled.
    func testACLIThatExitsAfterItsResultIsLeftAlone() {
        let signals = Signals()
        let watch = AgentResultWatch(agent: .gemini, label: "t", grace: 0.2, killAfter: 0.2) { signals.record($0, $1) }!
        watch.spawned(4242)
        watch.feed(Self.result + Data("\n".utf8))
        let failed = CommandResult(stdout: Data(), stderr: "boom", exitCode: 1)
        XCTAssertEqual(watch.settle(failed).exitCode, 1, "a run the watch never stopped keeps its own exit")
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        XCTAssertTrue(signals.all.isEmpty, "no signal after the run returned")
        XCTAssertFalse(watch.stopped)
    }

    /// No result line, no stop: a long turn still working is never cut short.
    func testATurnWithoutAResultIsNeverStopped() {
        let signals = Signals()
        let watch = AgentResultWatch(agent: .gemini, label: "t", grace: 0.1, killAfter: 0.1) { signals.record($0, $1) }!
        watch.spawned(4242)
        watch.feed(Self.step + Data("\n".utf8) + Self.result)
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        XCTAssertTrue(signals.all.isEmpty, "a result line with no newline yet is still being written")
        watch.finished()
    }

    /// A real process group: a shell prints the result and sleeps on, as agy did. The real
    /// runner returns once the watch stops it, and the settled run parses as Gemini's answer.
    func testARealChildThatSleepsAfterItsResultIsStoppedAndParses() async throws {
        let line = String(decoding: Self.result, as: UTF8.self)
        let script = "printf '%s\\n' '\(line)'; sleep 60 & wait"
        let watch = AgentResultWatch(agent: .gemini, label: "t", grace: 0.3, killAfter: 1)!
        let started = Date()
        let ran = try await SystemCommandRunner().run(executable: "/bin/sh", arguments: ["-c", script],
                                                      cwd: FileManager.default.temporaryDirectory,
                                                      environment: ["PATH": "/usr/bin:/bin"], processGroup: true,
                                                      onSpawn: { watch.spawned($0) }, onStdout: { watch.feed($0) })
        let settled = watch.settle(ran)
        XCTAssertLessThan(Date().timeIntervalSince(started), 15, "stopped, not left to sleep")
        XCTAssertNotEqual(ran.exitCode, 0)
        XCTAssertEqual(settled.exitCode, 0)
        let parsed = try HeadlessOutput.parse(.gemini, stdout: settled.stdout)
        XCTAssertEqual(parsed.sessionID, "c1")
        XCTAssertEqual(String(decoding: parsed.structured, as: UTF8.self), #"{"plan":"P"}"#)
    }
}

/// The turn log keeps why each sweep removed a turn's folders.
final class AgentTurnLogTests: XCTestCase {
    func testASweepWritesWhyItRemovedATurnsFolders() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fd-turnlog-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root); AgentTurnLog.destination = nil }
        let temp = root.appendingPathComponent("tmp", isDirectory: true)
        let log = root.appendingPathComponent("turns.log")
        AgentTurnLog.destination = log
        let exited = Process()
        exited.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try exited.run()
        exited.waitUntilExit()
        try FileManager.default.createDirectory(at: temp.appendingPathComponent("fd-agent-GONE0002-hb"), withIntermediateDirectories: true)
        try Data("\(exited.processIdentifier):1".utf8).write(to: temp.appendingPathComponent("fd-agent-GONE0002-owner"))
        AgentContainer.removeStaleTurnFolders(in: temp)
        let text = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(text.contains("sweep: removing the folders of fd-agent-GONE0002 (fd-agent-GONE0002-hb)"), text)
        XCTAssertTrue(text.contains("runner \(exited.processIdentifier):1 is not running"), text)
        XCTAssertTrue(text.contains("[\(getpid())]"), "the line names the process that swept")
    }
}
