import XCTest
import IntakeKit

final class LaneProposalTests: XCTestCase {
    private func ign(_ path: String, _ bytes: Int64 = 1000) -> LaneProposal.Ignored { .init(path: path, bytes: bytes) }
    private func copy(_ ignored: [LaneProposal.Ignored], files: Set<String> = [], scripts: [String] = []) -> [String] {
        LaneProposal.propose(ignored: ignored, files: files, scripts: scripts).copy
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

    func testBuildChildIsProposedWhenAScriptTextNamesIt() {
        let scripts = ["cp build/hostd-release/x .\n", "echo hi"]
        XCTAssertEqual(copy([ign("build/hostd-release")], scripts: scripts), ["build/hostd-release"])
        XCTAssertEqual(copy([ign("build/other")], scripts: scripts), [])
        XCTAssertEqual(copy([ign("build/hostd-release/deep")], scripts: scripts), [])
        XCTAssertEqual(copy([ign("build/hostd-release")], files: ["scripts/hostd-release.sh"]), [], "a path is not a text")
    }

    func testBuildChildNeedsTheWholeName() {
        XCTAssertEqual(copy([ign("build/a")], scripts: ["use build/abc here"]), [])
        XCTAssertEqual(copy([ign("build/a")], scripts: ["use build/a.tar"]), [])
        XCTAssertEqual(copy([ign("build/a")], scripts: ["use build/a"]), ["build/a"])
        XCTAssertEqual(copy([ign("build/a")], scripts: ["use build/abc and \"build/a\" too"]), ["build/a"])
        XCTAssertEqual(copy([ign("build/a")], scripts: ["use build/a/sub"]), ["build/a"])
    }

    func testGateIsTheFirstMatchInOrder() {
        func gate(_ f: Set<String>) -> String { LaneProposal.propose(ignored: [], files: f, scripts: []).gate }
        XCTAssertEqual(gate(["scripts/test-unit.sh", "scripts/test.sh", "Makefile"]), "scripts/test-unit.sh")
        XCTAssertEqual(gate(["scripts/test.sh", "Makefile"]), "scripts/test.sh")
        XCTAssertEqual(gate(["Makefile", "mix.exs"]), "make test")
        XCTAssertEqual(gate(["mix.exs", "Cargo.toml"]), "mix test")
        XCTAssertEqual(gate(["Cargo.toml", "package.json"]), "cargo test")
        XCTAssertEqual(gate(["package.json"]), "npm test")
        XCTAssertEqual(gate(["README.md"]), "")
    }

    func testTheBranchThatIsCheckedOutIsProposed() {
        XCTAssertEqual(LaneProposal.propose(ignored: [], files: [], scripts: [], main: "develop").main, "develop")
        XCTAssertNil(LaneProposal.propose(ignored: [], files: [], scripts: []).main)
    }
}
