import XCTest
@testable import IntakeKit

final class EstimateHistoryTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("EstimateHistoryTests-\(UUID())", isDirectory: true)
    }
    override func tearDown() { if let directory { try? FileManager.default.removeItem(at: directory) } }

    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func testAppendThenReadRoundTrips() throws {
        let history = EstimateHistory(intakeDirectory: directory)
        let first = EstimateChange(task: "b1", from: nil, to: 20, source: "plan", reason: nil, at: t0)
        let second = EstimateChange(task: "b1", from: 20, to: 35, source: "intake:X", reason: "bigger", at: t0.addingTimeInterval(60))
        try history.append([first])
        try history.append([second])
        XCTAssertEqual(history.read(), [first, second])
    }

    func testReadingAMissingFileIsEmpty() {
        XCTAssertEqual(EstimateHistory(intakeDirectory: directory).read(), [])
    }

    func testEstimateAtADateIsTheLatestChangeBeforeIt() {
        let t1 = t0.addingTimeInterval(10), t2 = t0.addingTimeInterval(20), t3 = t0.addingTimeInterval(30)
        let changes = [
            EstimateChange(task: "b1", from: nil, to: 20, source: "plan", reason: nil, at: t0),
            EstimateChange(task: "b2", from: nil, to: 99, source: "plan", reason: nil, at: t1),
            EstimateChange(task: "b1", from: 20, to: 35, source: "review", reason: nil, at: t2),
        ]
        XCTAssertEqual(EstimateHistory.estimate(of: "b1", at: t1, in: changes), 20)
        XCTAssertEqual(EstimateHistory.estimate(of: "b1", at: t3, in: changes), 35)
        XCTAssertNil(EstimateHistory.estimate(of: "b1", at: t0.addingTimeInterval(-1), in: changes))
    }

    func testTwoChangesAtTheSameInstantTakeTheLaterOneInFileOrder() {
        let changes = [
            EstimateChange(task: "b1", from: nil, to: 20, source: "plan", reason: nil, at: t0),
            EstimateChange(task: "b1", from: 20, to: 35, source: "review", reason: nil, at: t0),
        ]
        XCTAssertEqual(EstimateHistory.estimate(of: "b1", at: t0, in: changes), 35)
        XCTAssertEqual(EstimateHistory.estimate(of: "b1", at: t0, in: changes.reversed()), 20)
    }

    /// The latest date wins wherever it sits in the file; of equal dates, the last one written.
    func testTheLatestChangeWinsWhateverTheFileOrder() {
        let t1 = t0.addingTimeInterval(10)
        let changes = [
            EstimateChange(task: "b1", from: nil, to: 20, source: "plan", reason: nil, at: t1),
            EstimateChange(task: "b1", from: 20, to: 35, source: "review", reason: nil, at: t0),
            EstimateChange(task: "b1", from: 35, to: 40, source: "review", reason: nil, at: t1),
            EstimateChange(task: "b1", from: 40, to: 45, source: "review", reason: nil, at: t0),
        ]
        XCTAssertEqual(EstimateHistory.estimate(of: "b1", at: t1, in: changes), 40)
        XCTAssertEqual(EstimateHistory.estimate(of: "b1", at: t0, in: changes), 45)
    }

    func testAGarbageLineIsSkipped() throws {
        let history = EstimateHistory(intakeDirectory: directory)
        let change = EstimateChange(task: "b1", from: nil, to: 20, source: "plan", reason: nil, at: t0)
        try history.append([change])
        let url = directory.appendingPathComponent("estimate-history.jsonl")
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("not json\n".utf8))
        try handle.close()
        try history.append([change])
        XCTAssertEqual(history.read(), [change, change])
    }
}
