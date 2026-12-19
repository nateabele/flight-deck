#if os(macOS)
import XCTest
@testable import FleetKit

/// One real Haiku turn, through the same argument builder the app uses. Skipped unless
/// `TEST_RUNNER_FD_TOWER_LIVE=1`, plus `TEST_RUNNER_CLAUDE_CONFIG_DIR` when claude is signed in under a custom home (xcodebuild forwards only TEST_RUNNER_-prefixed variables, and
/// strips the prefix). It spends a model turn: never loop it.
final class TowerClaudeLiveTests: XCTestCase {
    func testHaikuPlansAPromptForS1() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FD_TOWER_LIVE"] == "1", "set TEST_RUNNER_FD_TOWER_LIVE=1")
        let system = """
        You are the control tower for a fleet of coding agents. Turn the person's spoken request into JSON \
        matching this schema, using only the session handles listed.
        \(TowerPlan.jsonSchema)
        """
        let user = """
        Sessions:
        s1 "api" (project server) idle
        s2 "web" (project site) working

        Request: tell s1 to run the tests
        """
        let args = TowerClaudeArguments.build(model: "claude-haiku-5-5", effort: nil, system: system, user: user,
                                              schema: TowerPlan.jsonSchema)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["claude"] + args
        p.environment = ProcessInfo.processInfo.environment.merging(["PATH": (ProcessInfo.processInfo.environment["PATH"] ?? "") + ":\(NSHomeDirectory())/.local/bin:/opt/homebrew/bin:/usr/local/bin"]) { _, n in n }
        let out = Pipe()
        // A closed stdin, as the app's CommandRunner gives it: with an open one inherited from
        // xctest, claude waits on it for input and every turn stalls about 3 s, which made
        // the measured latency a property of the test rather than of the tower.
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = out
        p.standardError = Pipe()
        let start = Date()
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let elapsed = Date().timeIntervalSince(start)
        let plan = try TowerPlan.decode(try TowerClaudeOutput.parse(data))
        print("TOWER-LIVE seconds=\(elapsed) plan=\(plan)")
        XCTAssertFalse(plan.actions.isEmpty)
    }
}
#endif
