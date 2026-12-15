import XCTest
import IntakeKit

final class LaneProposalTests: XCTestCase {
    private func ign(_ path: String, _ bytes: Int64 = 1000) -> LaneProposal.Ignored { .init(path: path, bytes: bytes) }
    private func copy(_ ignored: [LaneProposal.Ignored], files: Set<String> = []) -> [String] {
        LaneProposal.propose(ignored: ignored, files: files).copy
    }

    func testSmallIgnoredPathsAreProposed() {
        XCTAssertEqual(copy([ign(".env"), ign("config/local.json")]), [".env", "config/local.json"])
    }

    func testAPathOfFiveHundredMegabytesOrMoreIsNot() {
        XCTAssertEqual(copy([ign("big", 499_999_999), ign("huge", 500_000_000)]), ["big"])
    }

    func testNeverCopiedFolders() {
        let names = [".beads", ".git", "node_modules", "DerivedData", "target", ".build", "build", "dist",
                     "_build", "deps", ".venv", "__pycache__", "x.log", ".DS_Store"]
        XCTAssertEqual(copy(names.map { ign($0) }), [])
        XCTAssertEqual(copy([ign("pkg/node_modules"), ign("a/.beads/beads.db"), ign("logs/run.log")]), [])
    }

    func testBuildChildIsProposedWhenAScriptNamesIt() {
        let files: Set<String> = ["scripts/build-hostd-linux.sh", "README.md"]
        XCTAssertEqual(copy([ign("build/hostd")], files: files), ["build/hostd"])
        XCTAssertEqual(copy([ign("build/other")], files: files), [])
        XCTAssertEqual(copy([ign("build/hostd")], files: ["docs/hostd.md"]), [], "only a file under scripts/ counts")
        XCTAssertEqual(copy([ign("build/hostd/deep")], files: files), [])
    }

    func testGateIsTheFirstMatchInOrder() {
        func gate(_ f: Set<String>) -> String { LaneProposal.propose(ignored: [], files: f).gate }
        XCTAssertEqual(gate(["scripts/test-unit.sh", "scripts/test.sh", "Makefile"]), "scripts/test-unit.sh")
        XCTAssertEqual(gate(["scripts/test.sh", "Makefile"]), "scripts/test.sh")
        XCTAssertEqual(gate(["Makefile", "mix.exs"]), "make test")
        XCTAssertEqual(gate(["mix.exs", "Cargo.toml"]), "mix test")
        XCTAssertEqual(gate(["Cargo.toml", "package.json"]), "cargo test")
        XCTAssertEqual(gate(["package.json"]), "npm test")
        XCTAssertEqual(gate(["README.md"]), "")
    }
}
