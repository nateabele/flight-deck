import Darwin
import XCTest
@testable import IntakeKit

/// The heartbeat a turn's `fd-watchdog` reads through a bind mount. Over OrbStack's file sharing a
/// file renamed into place reads empty, or cut to the old file's length, for about half a second,
/// and one failed read stops the turn: every beat must keep the same file and the same length.
final class AgentHeartbeatTests: XCTestCase {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func stat(_ url: URL) -> (inode: UInt64, size: Int64) {
        var s = Darwin.stat()
        XCTAssertEqual(lstat(url.path, &s), 0)
        return (UInt64(s.st_ino), Int64(s.st_size))
    }

    func testEveryBeatKeepsTheSameFileAndLengthAcrossANewDigit() throws {
        let hb = try folder(), beat = hb.appendingPathComponent("beat")
        XCTAssertTrue(AgentHeartbeat.beat(0, in: hb))
        let first = stat(beat)
        for n in [9, 10, 99, 100, 12_345_678] {
            XCTAssertTrue(AgentHeartbeat.beat(n, in: hb))
            let now = stat(beat)
            XCTAssertEqual(now.inode, first.inode, "beat \(n) wrote a new file: a container may read it as empty")
            XCTAssertEqual(now.size, first.size, "beat \(n) changed the length: a container may read it cut short")
            XCTAssertEqual(try String(contentsOf: beat, encoding: .utf8), AgentHeartbeat.line(n))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: hb.path), ["beat"], "no temporary file is left beside it")
    }

    func testALineIsOneFixedWidthNumberTheWatchdogReadsWhole() {
        XCTAssertEqual(AgentHeartbeat.line(10), "0000000000000000010\n")
        XCTAssertEqual(AgentHeartbeat.line(Int.max), "\(Int.max)\n")
        XCTAssertEqual(AgentHeartbeat.line(7).count, AgentHeartbeat.line(Int.max).count)
    }

    func testABeatFollowsNoLink() throws {
        let hb = try folder(), elsewhere = try folder().appendingPathComponent("target")
        try Data("untouched\n".utf8).write(to: elsewhere)
        XCTAssertEqual(symlink(elsewhere.path, hb.appendingPathComponent("beat").path), 0)
        XCTAssertFalse(AgentHeartbeat.beat(1, in: hb))
        XCTAssertEqual(try String(contentsOf: elsewhere, encoding: .utf8), "untouched\n")
    }
}
