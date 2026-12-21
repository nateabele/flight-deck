import XCTest
@testable import IntakeKit

final class GateJudgeTests: XCTestCase {
    private let pattern = "failed: (.+)"
    private let green = GateResult(exitCode: 0, pattern: "failed: (.+)")

    private func red(_ failures: String..., pattern: String? = "failed: (.+)", cut: Bool = false) -> GateResult {
        GateResult(exitCode: 1, failures: Set(failures), pattern: pattern, cut: cut)
    }
    private func judge(_ runs: GateResult..., main: GateResult? = nil) -> GateVerdict {
        GateJudge.judge(runs: runs, main: main)
    }

    // MARK: The table

    func testAGreenLastRunPasses() {
        XCTAssertEqual(judge(green), .pass)
        XCTAssertEqual(judge(red("a"), green), .pass)
        XCTAssertEqual(judge(red("a"), red("b"), green), .pass)
        XCTAssertEqual(judge(red("a"), green, main: red("a")), .pass)
    }

    func testOneRedRunIsRepeated() {
        XCTAssertEqual(judge(red("a")), .again)
        XCTAssertEqual(judge(red("a"), main: green), .again, "a cached result of main must not blame one run")
        XCTAssertEqual(judge(), .again, "no run yet is a run to do")
    }

    /// Two different failures can be two flaky tests, or one change that breaks a different test each
    /// time. Only a green run tells.
    func testTwoRedRunsThatShareNoFailureAreRunAThirdTime() {
        XCTAssertEqual(judge(red("a"), red("b")), .again)
        XCTAssertEqual(judge(red("a"), red("b"), main: green), .again)
        XCTAssertEqual(judge(red("a"), red("b"), main: red("a")), .again)
    }

    func testTwoOrThreeRedRunsAskForMain() {
        XCTAssertEqual(judge(red("a"), red("a", "b")), .testMain)
        XCTAssertEqual(judge(red("a"), red("b"), red("c")), .testMain)
        XCTAssertEqual(judge(red("a"), red("b"), red("a")), .testMain)
        XCTAssertEqual(judge(red("a"), red()), .testMain, "a run that names nothing is not a different failure")
        XCTAssertEqual(judge(red(pattern: nil), red(pattern: nil)), .testMain)
        XCTAssertEqual(judge(red("a"), red("b", pattern: "(.+)")), .testMain, "two patterns share no name anyway")
    }

    func testAGreenMainMakesWhatFailedTwiceOurs() {
        XCTAssertEqual(judge(red("c", "a", "b"), red("b", "c", "d"), main: green), .ours(["b", "c"]))
        XCTAssertEqual(judge(red("a"), red("b"), red("a", "c"), main: green), .ours(["a"]))
        XCTAssertEqual(judge(red("a"), red("b"), red("c"), main: green), .undecided)
        XCTAssertEqual(judge(red(), red(), main: green), .undecided, "the pattern named nothing")
        XCTAssertEqual(judge(red("a"), red("a", pattern: "(.+)"), main: green), .undecided)
    }

    func testWithoutAPatternAGreenMainIsEnough() {
        XCTAssertEqual(judge(red(pattern: nil), red(pattern: nil), main: GateResult(exitCode: 0)), .ours([]))
    }

    func testARedMainIsComparedByName() {
        XCTAssertEqual(judge(red("a", "b"), red("a", "b"), main: red("a")), .ours(["b"]))
        XCTAssertEqual(judge(red("a"), red("a"), main: red("a", "z")), .mainIsRed(["a", "z"]))
        XCTAssertEqual(judge(red("a", "b"), red("a", "c"), main: red("a")), .mainIsRed(["a"]), "b and c failed once each")
        XCTAssertEqual(judge(red("a"), red("b"), red("c"), main: red("a", "b", "c")), .undecided, "no failure repeated")
    }

    func testARedMainThatCannotBeComparedIsUndecided() {
        XCTAssertEqual(judge(red(pattern: nil), red(pattern: nil), main: red(pattern: nil)), .undecided)
        XCTAssertEqual(judge(red("a"), red("a"), main: red("a", pattern: "(.+)")), .undecided)
        XCTAssertEqual(judge(red("a"), red("a"), main: red()), .undecided)
        XCTAssertEqual(judge(red("a"), red(), main: red("a")), .undecided)
        XCTAssertEqual(judge(red("a"), red("a"), red(), main: red("a")), .undecided, "one run failed in a way nobody can name")
    }

    /// What a cut list names did fail, but it does not show that nothing else did.
    func testACutListMaySupportOursAndNeverMainIsRed() {
        XCTAssertEqual(judge(red("a", cut: true), red("a", cut: true), main: green), .ours(["a"]))
        XCTAssertEqual(judge(red("a", "b", cut: true), red("a", "b"), main: red("a")), .ours(["b"]))
        XCTAssertEqual(judge(red("a", cut: true), red("a"), main: red("a")), .undecided)
        XCTAssertEqual(judge(red("a"), red("a"), main: red("a", cut: true)), .undecided)
        XCTAssertEqual(judge(red("b"), red("b"), main: red("a", cut: true)), .undecided, "main may fail b too")
    }

    /// Why `failurePattern` is part of the approval: main is red for M, the branch for B, and a pattern whose group
    /// is the same text for every failure turns B into M. The change must not run unapproved.
    func testAConstantGroupLetsAFailureOfTheBranchPassAsMains() {
        let mainLog = "failed: M", branchLog = "failed: B"
        func verdict(_ pattern: String) -> GateVerdict {
            let run = { GateResult.read(exitCode: 1, log: branchLog, pattern: pattern) }
            return GateJudge.judge(runs: [run(), run()], main: GateResult.read(exitCode: 1, log: mainLog, pattern: pattern))
        }
        XCTAssertEqual(verdict("failed: (.+)"), .ours(["B"]), "B is a failure of its own")
        XCTAssertEqual(verdict("(failed): .+"), .mainIsRed(["failed"]))
        let approved = LaneSettings(gate: "make test", failurePattern: "failed: (.+)")
        let changed = LaneSettings(gate: "make test", failurePattern: "(failed): .+")
        XCTAssertEqual(LaneReadiness.of(.loaded(changed), approved: approved.commandDigest), .needsApproval(changed))
    }

    // MARK: Reading a log

    func testGroupOneOfEachMatchingLineIsAFailure() {
        let log = "ok: one\r\nfailed: testA \r\nnoise failed: testB\nfailed: testA\nfailed:  \nfailed: testC"
        let r = GateResult.read(exitCode: 65, log: log, pattern: pattern)
        XCTAssertEqual(r, GateResult(exitCode: 65, failures: ["testA", "testB", "testC"], pattern: pattern))
    }

    func testAPatternSeesOneLineAtATime() {
        let r = GateResult.read(exitCode: 1, log: "failed:\ntestA\nfailed: testB", pattern: #"^failed:\s+([\s\S]+)$"#)
        XCTAssertEqual(r.failures, ["testB"])
    }

    /// `error` alone is the first match on the line, and has no group 1.
    func testTheFirstMatchThatHasGroupOneCounts() {
        let r = GateResult.read(exitCode: 1, log: "error: 1 failed: testA failed: testB", pattern: #"error|failed: (\S+)"#)
        XCTAssertEqual(r.failures, ["testA"])
        XCTAssertEqual(GateResult.read(exitCode: 1, log: "ok", pattern: "(x)?").failures, [])
    }

    func testAnInvalidPatternNamesNoFailures() {
        for bad in ["failed: (.+", "failed: .+", "failed(: x)?"] {
            XCTAssertEqual(GateResult.read(exitCode: 1, log: "failed: testA", pattern: bad), red(pattern: bad), bad)
        }
        XCTAssertEqual(judge(red(pattern: "("), red(pattern: "(")), .testMain)
        XCTAssertEqual(judge(red(pattern: "("), red(pattern: "("), main: green), .undecided)
        for none in ["", nil] {
            XCTAssertEqual(GateResult.read(exitCode: 1, log: "failed: testA", pattern: none), red(pattern: nil))
        }
    }

    func testALongLineIsCut() {
        let pad = String(repeating: "é", count: GateResult.longestLine)
        let named = GateResult.read(exitCode: 1, log: "failed: \(pad)\nfailed: next", pattern: pattern)
        XCTAssertEqual(named.failures.count, 2)
        XCTAssertTrue(named.failures.contains("next"))
        XCTAssertTrue(named.failures.allSatisfy { $0.utf8.count <= GateResult.longestLine + 2 })
        XCTAssertFalse(named.cut, "the line was named, so nothing is missing")
        XCTAssertEqual(GateResult.read(exitCode: 1, log: "\(pad)failed: late\nfailed: next", pattern: pattern), red("next", cut: true))
    }

    func testTheNumberOfFailuresIsLimited() {
        func read(_ n: Int) -> GateResult {
            GateResult.read(exitCode: 1, log: (0..<n).map { "failed: test\($0)" }.joined(separator: "\n"), pattern: pattern)
        }
        XCTAssertEqual(read(GateResult.mostFailures).failures.count, GateResult.mostFailures)
        XCTAssertFalse(read(GateResult.mostFailures).cut)
        XCTAssertEqual(read(GateResult.mostFailures * 2).failures.count, GateResult.mostFailures)
        XCTAssertTrue(read(GateResult.mostFailures * 2).cut)
    }

    /// This pattern needs about 2^60 steps on the second line.
    func testASlowPatternIsGivenUpAndTheListIsCut() {
        let slow = "^((a+)+)$", log = "aaa\n" + String(repeating: "a", count: 60) + "!\naa"
        let started = Date()
        XCTAssertEqual(GateResult.read(exitCode: 1, log: log, pattern: slow, within: 0.2), red("aaa", pattern: slow, cut: true))
        XCTAssertLessThan(Date().timeIntervalSince(started), 60)
        XCTAssertEqual(GateResult.read(exitCode: 1, log: "aaa\naa", pattern: slow), red("aaa", "aa", pattern: slow))
    }

    func testAResultSurvivesARoundTrip() throws {
        let r = red("a", "b", cut: true)
        XCTAssertEqual(try JSONDecoder().decode(GateResult.self, from: JSONEncoder().encode(r)), r)
        XCTAssertEqual(try JSONDecoder().decode(GateResult.self, from: Data(#"{"exitCode":2}"#.utf8)), GateResult(exitCode: 2))
    }
}
