import XCTest
import IntakeKit

final class WorkWaitTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_790_000_000)
    private func blocked(_ deps: Set<String>, named: Set<String> = []) -> WorkWait.Reading { .init(isForWork: false, named: named, dependencies: deps) }
    private func waiting(_ named: Set<String>, deps: Set<String> = []) -> WorkWait.Reading { .init(isForWork: true, named: named, dependencies: deps) }

    func testATaskThatClosesWakesTheAgentOnce() {
        var wait = WorkWait(task: "a", since: t0)
        XCTAssertNil(wait.step(blocked(["b"]), statuses: ["a": "in_progress", "b": "in_progress"], now: t0))
        let closed = ["a": "in_progress", "b": "closed"]
        XCTAssertEqual(wait.step(blocked(["b"]), statuses: closed, now: t0), .landed(["b"]))
        XCTAssertEqual(wait.step(blocked(["b"]), statuses: closed, now: t0), .landed(["b"]), "until it starts a turn")
        wait.turnStarted(now: t0)
        XCTAssertNil(wait.step(blocked(["b"]), statuses: closed, now: t0 + 1_000_000))
        XCTAssertNil(wait.step(blocked(["b"]), statuses: ["b": "open"], now: t0), "reopened")
        XCTAssertEqual(wait.step(blocked(["b"]), statuses: closed, now: t0), .landed(["b"]))
    }

    /// Most of what a task depends on was closed before it began: that is no news.
    func testADependencyClosedAllAlongWakesNobody() {
        var wait = WorkWait(task: "a", since: t0)
        XCTAssertNil(wait.step(blocked(["b"], named: ["b"]), statuses: ["b": "closed"], now: t0 + 1_000_000))
        XCTAssertNil(wait.step(waiting([], deps: ["b"]), statuses: ["b": "closed"], now: t0))
    }

    func testANamedTaskThatClosedWhileTheAgentWroteWakesItOnce() {
        var wait = WorkWait(task: "a", since: t0)
        XCTAssertEqual(wait.step(waiting(["b"]), statuses: ["b": "closed"], now: t0), .landed(["b"]))
        wait.turnStarted(now: t0)
        XCTAssertNil(wait.step(waiting(["b"]), statuses: ["b": "closed"], now: t0))
    }

    func testOnlyAWaitForWorkIsLookedAtAgainEachTimeLater() {
        var wait = WorkWait(task: "a", since: t0)
        var at = t0
        for expected in WorkWait.recheckWaits + [WorkWait.recheckWaits.last!] {
            XCTAssertNil(wait.step(waiting([]), statuses: ["a": "open"], now: at + expected - 1))
            XCTAssertNil(wait.step(blocked([]), statuses: ["a": "open"], now: at + expected), "a person is not hurried")
            XCTAssertEqual(wait.step(waiting([]), statuses: ["a": "open"], now: at + expected), .lookAgain)
            at += expected
            wait.lookedAgain(now: at)
        }
    }

    func testItsOwnTaskAndUnknownOnesAreNotWaitedFor() {
        var wait = WorkWait(task: "a", since: t0)
        XCTAssertNil(wait.step(waiting(["a", "zz"]), statuses: ["a": "closed"], now: t0))
        XCTAssertEqual(wait.open, [])
    }

    func testTaskIDsAreFoundInWords() {
        let known: Set<String> = ["tessera-god", "tessera-b28", "fd-5.1"]
        XCTAssertEqual(WorkWait.tasks(in: "tessera-god: `fd-5.1`, not tessera-b288 or history/h2a.", known: known), ["tessera-god", "fd-5.1"])
    }

    // MARK: The line

    private func signals(_ text: String) throws -> [AgentOutputSignal] {
        let record: [String: Any] = ["type": "assistant", "message": ["content": [["type": "text", "text": text]]]]
        return AgentOutputScan.signals(line: String(decoding: try JSONSerialization.data(withJSONObject: record), as: UTF8.self), record: record)
    }

    func testAWaitingLineIsNotABlock() throws {
        XCTAssertEqual(try signals("Not yet.\nWAITING: fd-1: the merge"), [.waiting("fd-1: the merge")])
        XCTAssertEqual(try signals("WAITING: fd-1: the merge\nBLOCKED: which key?"), [.blocked("which key?")], "a person is needed")
        XCTAssertEqual(try signals("The state WAITING: is drawn grey."), [.spoke])
    }

    func testTheLastBlockSaysWhomItIsFor() throws {
        func line(_ text: String) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: ["type": "assistant", "message": ["content": [["type": "text", "text": text]]]]), as: UTF8.self)
        }
        XCTAssertEqual(AgentOutputScan.lastBlock(inLines: [try line("WAITING: fd-1: x")])?.isForWork, true)
        XCTAssertEqual(AgentOutputScan.lastBlock(inLines: [try line("BLOCKED: x")])?.isForWork, false)
    }

    func testDependenciesAreTheBlockingEdges() {
        let json = #"[{"id":"a","dependencies":[{"id":"b","status":"closed","dependency_type":"blocks"},{"id":"e","dependency_type":"parent-child"}]}]"#
        XCTAssertEqual(SwarmTaskDecoding.dependencies(Data(json.utf8)), ["b"])
        XCTAssertEqual(SwarmTaskDecoding.dependencies(Data(#"[{"id":"a"}]"#.utf8)), [])
        XCTAssertNil(SwarmTaskDecoding.dependencies(Data("no".utf8)))
    }
}
