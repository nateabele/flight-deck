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

    func testSavingMakesNoProjectFolder() throws {
        let gone = dir.appendingPathComponent("gone", isDirectory: true)
        XCTAssertThrowsError(try store.save(sample(), project: gone)) {
            XCTAssertEqual(($0 as? LaneSettingsUnwritable)?.why, "the project's folder is gone")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: gone.path))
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

    func testEntriesThatMeanTheWholeCheckoutAreInvalid() throws {
        for bad in [".", "./", "./.", "//", "./.beads", ".beads/", "*", "**", ".*", ".b*", ".g*", "?git", ".BE*", "*/x"] {
            try write(#"{"v":1,"gate":"g","copy":[\#(String(data: try JSONEncoder().encode(bad), encoding: .utf8)!)]}"#)
            guard case .invalid = store.load(project: dir) else { return XCTFail("\(bad) must be invalid") }
        }
    }

    func testDotSlashEntriesAreNormalisedNotRejected() throws {
        try write(#"{"v":1,"gate":"g","copy":["./.env","config/./local.json","logs/"]}"#)
        guard case .loaded = store.load(project: dir) else { return XCTFail() }
    }

    func testAVersionThatIsNotAPositiveIntegerIsInvalid() throws {
        for v in ["0", "-1", "\"1\"", "1.5", "true", "null"] {
            try write(#"{"v":\#(v),"gate":"g"}"#)
            guard case .invalid = store.load(project: dir) else { return XCTFail("v=\(v) must be invalid") }
        }
    }

    func testStackNameIsOneToThirtyTwoSlugCharacters() throws {
        for bad in ["", "Dev", "a b", "x;y", "a_b", String(repeating: "a", count: 33)] {
            try write(#"{"v":1,"gate":"g","stackName":\#(String(data: try JSONEncoder().encode(bad), encoding: .utf8)!)}"#)
            guard case .invalid = store.load(project: dir) else { return XCTFail("\(bad) must be invalid") }
            XCTAssertThrowsError(try store.save(LaneSettings(gate: "g", stackName: bad), project: dir.appendingPathComponent("other")))
        }
        try? FileManager.default.removeItem(at: LaneSettingsStore.fileURL(project: dir))  // the last bad file is invalid, so save would refuse
        for good in ["a", "dev-1", String(repeating: "a", count: 32)] {
            try store.save(LaneSettings(gate: "g", stackName: good), project: dir)
            XCTAssertEqual(store.load(project: dir), .loaded(LaneSettings(gate: "g", stackName: good)))
        }
        try store.save(LaneSettings(gate: "g", stackName: nil), project: dir)
    }

    func testAWhitespaceGateIsNotSetUpAndAWhitespaceEditNeedsApproval() {
        XCTAssertEqual(LaneReadiness.of(.loaded(LaneSettings(gate: "  \n")), approved: LaneSettings(gate: "  \n").commandDigest), .notSetUp)
        let approved = LaneSettings(gate: "make test").commandDigest
        let edited = LaneSettings(gate: "make test ")
        XCTAssertEqual(LaneReadiness.of(.loaded(edited), approved: approved), .needsApproval(edited))
    }

    /// `main` decides where branches are cut from and land, and `failurePattern` decides whether a red branch is let
    /// through, so a change of either has to be approved like a command.
    func testTheMainBranchAndTheFailurePatternAreApproved() throws {
        var settings = sample()
        let digest = settings.commandDigest
        settings.main = "release/2.x"
        try store.save(settings, project: dir)
        XCTAssertEqual(store.load(project: dir), .loaded(settings))
        XCTAssertNotEqual(settings.commandDigest, digest)
        XCTAssertEqual(LaneReadiness.of(.loaded(settings), approved: digest), .needsApproval(settings))
        var pattern = sample(); pattern.failurePattern = "(FAIL).*"
        XCTAssertEqual(LaneReadiness.of(.loaded(pattern), approved: digest), .needsApproval(pattern))
        XCTAssertEqual(LaneReadiness.of(.loaded(pattern), approved: pattern.commandDigest), .ready(pattern))
    }

    /// Four parts, each with its length: no split between neighbours reads as another.
    func testDigestSeparatesTheFourTexts() {
        let a = LaneSettings(setup: "s", gate: "g", failurePattern: "ab", main: "c")
        let b = LaneSettings(setup: "s", gate: "g", failurePattern: "a", main: "bc")
        XCTAssertNotEqual(a.commandDigest, b.commandDigest)
        XCTAssertEqual(LaneSettings(gate: "g", failurePattern: nil, main: nil).commandDigest,
                       LaneSettings(gate: "g", failurePattern: "", main: "").commandDigest)
    }

    /// The name goes into git's arguments.
    func testABadMainBranchMakesTheFileInvalid() throws {
        func load(_ name: String) throws -> LaneSettingsLoad {
            let json = try JSONSerialization.data(withJSONObject: ["v": 1, "gate": "make test", "main": name])
            try write(String(decoding: json, as: UTF8.self))
            return store.load(project: dir)
        }
        for bad in ["", "-f", "a b", "a..b", "a~1", "a^", "a:b", "a?", "a*", "a[b", "a\\b", "/a", "a/", "a//b", ".a", "a/.b", "a.", "a.lock",
                    "a.lock/b", "@", "a@{1}", "HEAD", "a\tb", "a\u{7f}b"] {
            guard case .invalid = try load(bad) else { XCTFail("\(bad) must be invalid"); continue }
        }
        for good in ["main", "master", "release/2.x", "fc-lanes", "über", "a@b"] {
            guard case .loaded = try load(good) else { XCTFail("\(good) must be valid"); continue }
        }
    }
}
