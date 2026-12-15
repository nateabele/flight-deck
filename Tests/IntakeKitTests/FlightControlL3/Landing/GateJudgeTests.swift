import XCTest
@testable import IntakeKit

final class GateJudgeTests: XCTestCase {
    private let pattern = "failed: (.+)"
    private let green = GateResult(exitCode: 0)

    private func red(_ failures: String...) -> GateResult { GateResult(exitCode: 1, failures: Set(failures)) }
    private func judge(_ runs: [GateResult], main: GateResult? = nil, pattern: String? = "failed: (.+)") -> GateVerdict {
        GateJudge.judge(runs: runs, main: main, pattern: pattern)
    }

    // MARK: The table

    func testAGreenLastRunPasses() {
        XCTAssertEqual(judge([green]), .pass)
        XCTAssertEqual(judge([red("a"), green]), .pass)
        XCTAssertEqual(judge([red("a"), green], main: red("a")), .pass)
    }

    func testOneRedRunIsRepeated() {
        XCTAssertEqual(judge([red("a")]), .again)
        XCTAssertEqual(judge([red("a")], main: green), .again, "a cached result of main must not blame one run")
    }

    func testNoRunYetIsARunToDo() {
        XCTAssertEqual(judge([]), .again)
    }

    func testTwoRedRunsThatShareNoFailurePass() {
        XCTAssertEqual(judge([red("a"), red("b")]), .pass)
        XCTAssertEqual(judge([red("a"), red("b")], main: green), .pass)
    }

    func testTwoRedRunsAskForMain() {
        XCTAssertEqual(judge([red("a"), red("a", "b")]), .testMain)
        XCTAssertEqual(judge([red("a"), red()]), .testMain, "a run that names nothing is not a different failure")
        XCTAssertEqual(judge([red(), red()]), .testMain)
        XCTAssertEqual(judge([red("a"), red("b")], pattern: nil), .testMain)
    }

    func testAGreenMainMakesItOurs() {
        XCTAssertEqual(judge([red("c", "a", "b"), red("b", "c", "d")], main: green), .ours(["b", "c"]))
        XCTAssertEqual(judge([red(), red()], main: green, pattern: nil), .ours([]))
    }

    func testARedMainIsComparedByName() {
        XCTAssertEqual(judge([red("a", "b"), red("a", "b")], main: red("a")), .ours(["b"]))
        XCTAssertEqual(judge([red("a"), red("a")], main: red("a", "z")), .mainIsRed(["a", "z"]))
        XCTAssertEqual(judge([red("a", "b"), red("a", "c")], main: red("a")), .mainIsRed(["a"]), "b and c failed once each")
    }

    func testARedMainThatCannotBeComparedIsUndecided() {
        XCTAssertEqual(judge([red(), red()], main: red(), pattern: nil), .undecided)
        XCTAssertEqual(judge([red("a"), red("a")], main: red("a"), pattern: nil), .undecided)
        XCTAssertEqual(judge([red("a"), red("a")], main: red()), .undecided)
        XCTAssertEqual(judge([red("a"), red()], main: red("a")), .undecided)
    }

    /// A list that stopped at the limit does not prove that a name is missing from it.
    func testACutListNeverClearsOrBlames() {
        func full(_ prefix: String) -> GateResult {
            GateResult(exitCode: 1, failures: Set((0..<GateResult.mostFailures).map { "\(prefix)\($0)" }))
        }
        XCTAssertEqual(judge([full("a"), full("b")]), .testMain)
        XCTAssertEqual(judge([red("x"), red("x")], main: full("a")), .undecided)
        XCTAssertEqual(judge([full("a"), full("a")], main: red("a1")), .undecided)
    }

    // MARK: Reading a log

    func testGroupOneOfEachMatchingLineIsAFailure() {
        let log = "ok: one\r\nfailed: testA \r\nnoise failed: testB\nfailed: testA\nfailed:  \nfailed: testC"
        let r = GateResult.read(exitCode: 65, log: log, pattern: pattern)
        XCTAssertEqual(r, GateResult(exitCode: 65, failures: ["testA", "testB", "testC"]))
    }

    func testAPatternSeesOneLineAtATime() {
        let r = GateResult.read(exitCode: 1, log: "failed:\ntestA\nfailed: testB", pattern: #"^failed:\s+([\s\S]+)$"#)
        XCTAssertEqual(r.failures, ["testB"])
    }

    func testAnInvalidPatternNamesNoFailures() {
        for bad in ["failed: (.+", "", "failed: .+", "failed(: x)?"] as [String?] + [nil] {
            XCTAssertEqual(GateResult.read(exitCode: 1, log: "failed: testA", pattern: bad), red(), bad ?? "nil")
        }
        XCTAssertEqual(judge([red(), red()], pattern: "failed: (.+"), .testMain)
        XCTAssertEqual(judge([red(), red()], main: red(), pattern: "failed: (.+"), .undecided)
    }

    func testALongLineIsCut() {
        let pad = String(repeating: "é", count: GateResult.longestLine)
        let r = GateResult.read(exitCode: 1, log: "\(pad)failed: late\nfailed: \(pad)\nfailed: next", pattern: pattern)
        XCTAssertEqual(r.failures.count, 2)
        XCTAssertTrue(r.failures.contains("next"))
        XCTAssertFalse(r.failures.contains("late"))
        XCTAssertTrue(r.failures.allSatisfy { $0.utf8.count <= GateResult.longestLine + 2 })
    }

    func testTheNumberOfFailuresIsLimited() {
        let log = (0..<GateResult.mostFailures * 2).map { "failed: test\($0)" }.joined(separator: "\n")
        XCTAssertEqual(GateResult.read(exitCode: 1, log: log, pattern: pattern).failures.count, GateResult.mostFailures)
    }

    /// This pattern needs about 2^60 steps on the second line. What was read before it is dropped:
    /// half a list would make two runs look as if they shared no failure.
    func testASlowPatternIsGivenUpAndNamesNothing() {
        let log = "aaa\n" + String(repeating: "a", count: 60) + "!\naaa"
        let started = Date()
        let r = GateResult.read(exitCode: 1, log: log, pattern: "^((a+)+)$", within: 0.2)
        XCTAssertEqual(r, red())
        XCTAssertLessThan(Date().timeIntervalSince(started), 60)
        XCTAssertEqual(GateResult.read(exitCode: 1, log: "aaa\naa", pattern: "^((a+)+)$").failures, ["aaa", "aa"])
    }

    func testAResultSurvivesARoundTrip() throws {
        let r = red("a", "b")
        XCTAssertEqual(try JSONDecoder().decode(GateResult.self, from: JSONEncoder().encode(r)), r)
        XCTAssertEqual(try JSONDecoder().decode(GateResult.self, from: Data(#"{"exitCode":2}"#.utf8)), GateResult(exitCode: 2))
    }
}
