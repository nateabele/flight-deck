import Foundation
import IntakeKit
import XCTest
@testable import FlightDeck

/// `fd-factory` runs for days and starts several commands a minute. One that leaves its pipes open ends it:
/// Foundation's `Process.run` crashes once this process has about 1,350 descriptors.
final class DescriptorTests: XCTestCase {
    private func open() -> Int { (try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd").count) ?? -1 }

    private func assertNoneLeft(_ what: String, _ body: () async throws -> Void) async throws {
        try await body()
        try await Task.sleep(nanoseconds: 300_000_000)
        let before = open()
        for _ in 0..<30 { try await body() }
        // What reads the output may end a moment after the answer.
        for _ in 0..<50 where open() > before + 3 { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertLessThanOrEqual(open(), before + 3, what)
    }

    private let environment = ["PATH": "/usr/bin:/bin"]
    private let folder = URL(fileURLWithPath: "/tmp")

    func testTheSwarmsCommands() async throws {
        let runner = SystemFlywheelProcessRunner(environment: { [environment] in environment })
        try await assertNoneLeft("br") { _ = try await runner.run("echo", ["a"], cwd: nil) }
    }

    func testThePlanningCommands() async throws {
        try await assertNoneLeft("Process") {
            _ = try await SystemCommandRunner().run(executable: "echo", arguments: ["a"], cwd: folder, environment: environment)
        }
        try await assertNoneLeft("own group") {
            _ = try await SystemCommandRunner().run(executable: "echo", arguments: ["a"], cwd: folder, environment: environment, processGroup: true, onSpawn: nil)
        }
    }
}
