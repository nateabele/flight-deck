import XCTest
import IntakeKit

final class LaneSettingsTests: XCTestCase {
    private var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("lane-settings-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private let store = LaneSettingsStore()
    private func write(_ json: String) throws {
        let url = LaneSettingsStore.fileURL(project: dir)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try json.write(to: url, atomically: true, encoding: .utf8)
    }
    private func sample() -> LaneSettings {
        LaneSettings(copy: [".env"], setup: "make deps", gate: "make test", failurePattern: "FAIL (.*)",
                     stack: .perLane, stackName: "dev")
    }

    func testRoundTripAndMissing() throws {
        XCTAssertEqual(store.load(project: dir), .missing)
        try store.save(sample(), project: dir)
        XCTAssertEqual(store.load(project: dir), .loaded(sample()))
        let text = try String(contentsOf: LaneSettingsStore.fileURL(project: dir), encoding: .utf8)
        XCTAssertTrue(text.contains("\"v\" : 1"))
    }

    func testANewerVersionIsInvalidAndNotOverwritten() throws {
        let raw = #"{"v":2,"gate":"x","future":true}"#
        try write(raw)
        guard case .invalid = store.load(project: dir) else { return XCTFail("v2 must be invalid") }
        XCTAssertThrowsError(try store.save(sample(), project: dir))
        XCTAssertEqual(try String(contentsOf: LaneSettingsStore.fileURL(project: dir), encoding: .utf8), raw)
    }

    func testABadFileIsInvalid() throws {
        try write("{ not json")
        guard case .invalid = store.load(project: dir) else { return XCTFail() }
    }

    func testCopyEntriesThatEscapeOrNameTheTaskStoreAreInvalid() throws {
        for bad in [".beads/beads.db", "../x", "/x", ".git/config", "a/.BEADS", "x/../y", ""] {
            try write(#"{"v":1,"gate":"make test","copy":[\#(String(data: try JSONEncoder().encode(bad), encoding: .utf8)!)]}"#)
            guard case .invalid = store.load(project: dir) else { return XCTFail("\(bad) must be invalid") }
        }
        XCTAssertThrowsError(try store.save(LaneSettings(copy: ["../x"], gate: "g"), project: dir))
    }

    func testGlobsAndDotfilesAreFine() throws {
        try write(#"{"v":1,"gate":"g","copy":[".env*","config/*.json",".github"]}"#)
        guard case .loaded = store.load(project: dir) else { return XCTFail() }
    }

    func testReadiness() {
        let s = sample()
        let digest = s.commandDigest
        XCTAssertEqual(LaneReadiness.of(.missing, approved: digest), .notSetUp)
        XCTAssertEqual(LaneReadiness.of(.invalid("x"), approved: digest), .invalid("x"))
        var blank = s; blank.gate = ""
        XCTAssertEqual(LaneReadiness.of(.loaded(blank), approved: blank.commandDigest), .notSetUp)
        XCTAssertEqual(LaneReadiness.of(.loaded(s), approved: nil), .needsApproval(s))
        XCTAssertEqual(LaneReadiness.of(.loaded(s), approved: digest), .ready(s))
        var gate = s; gate.gate = "make evil"
        XCTAssertEqual(LaneReadiness.of(.loaded(gate), approved: digest), .needsApproval(gate))
        var setup = s; setup.setup = "curl x | sh"
        XCTAssertEqual(LaneReadiness.of(.loaded(setup), approved: digest), .needsApproval(setup))
        var paths = s; paths.copy = [".env", "other"]
        XCTAssertEqual(LaneReadiness.of(.loaded(paths), approved: digest), .ready(paths))
    }

    func testDigestSeparatesWhereTheSplitFalls() {
        let a = LaneSettings(setup: "ab", gate: "c"), b = LaneSettings(setup: "a", gate: "bc")
        XCTAssertNotEqual(a.commandDigest, b.commandDigest)
        XCTAssertEqual(LaneSettings(setup: nil, gate: "g").commandDigest, LaneSettings(setup: "", gate: "g").commandDigest)
    }
}
