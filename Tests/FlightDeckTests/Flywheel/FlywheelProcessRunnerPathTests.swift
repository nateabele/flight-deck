import XCTest
@testable import FlightDeck

/// An app opened from the Finder or Dock inherits launchd's `/usr/bin:/bin:/usr/sbin:/sbin`,
/// where `br` (in `~/.local/bin`) is not found: every review's task-graph read failed with 127
/// and Release stayed disabled. The runner hands children the login shell's PATH.
final class FlywheelProcessRunnerPathTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("fd-path-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tool = dir.appendingPathComponent("fd-fake-br")
        try "#!/bin/sh\necho found\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    /// A tool only on the login shell's PATH runs by its bare name under launchd's PATH.
    func testABareNameResolvesOnTheRepairedPath() async throws {
        let launchd = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        let path = dir.path
        let runner = SystemFlywheelProcessRunner(environment: { LoginShellPath.repairing(launchd, path: path) })
        let (out, code) = try await runner.run("fd-fake-br", [], cwd: nil)
        XCTAssertEqual(code, 0)
        XCTAssertEqual(out.trimmingCharacters(in: .whitespacesAndNewlines), "found")
    }

    /// Without the repair, the same call is the failure that disabled Release: 127.
    func testLaunchdPathAloneDoesNotFindIt() async throws {
        let runner = SystemFlywheelProcessRunner(environment: { ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"] })
        let (_, code) = try await runner.run("fd-fake-br", [], cwd: nil)
        XCTAssertEqual(code, 127)
    }

    /// The default environment is the repaired one: every login-shell PATH entry is on it.
    func testTheDefaultEnvironmentCarriesTheLoginShellPath() throws {
        let entries = Set((SystemFlywheelProcessRunner().environment()["PATH"] ?? "").split(separator: ":").map(String.init))
        let login = (LoginShellPath.resolve() ?? "").split(separator: ":").map(String.init).filter { !$0.isEmpty }
        XCTAssertTrue(login.allSatisfy(entries.contains), "missing: \(login.filter { !entries.contains($0) })")
    }
}
