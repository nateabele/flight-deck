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

    func testTheChangeInForceNamesItsSource() {
        let t1 = t0.addingTimeInterval(10)
        let changes = [
            EstimateChange(task: "b1", from: nil, to: 300, source: "plan", reason: nil, at: t0),
            EstimateChange(task: "b1", from: 300, to: 25, source: "reestimate:2", reason: "ran short", at: t1),
        ]
        XCTAssertEqual(EstimateHistory.change(of: "b1", at: t0, in: changes)?.source, "plan")
        XCTAssertEqual(EstimateHistory.change(of: "b1", at: t1, in: changes)?.to, 25)
        XCTAssertNil(EstimateHistory.change(of: "b2", at: t1, in: changes))
        XCTAssertFalse(changes[0].isReestimate)
        XCTAssertTrue(changes[1].isReestimate)
        XCTAssertEqual(EstimateHistory.reestimatedTasks(in: changes), ["b1"])
        XCTAssertEqual(EstimateHistory.reestimatedTasks(in: changes + [EstimateChange(task: "b1", from: 25, to: 40, source: "review", at: t1.addingTimeInterval(1))]), [],
                       "a person's later edit is the estimate in force, and it is a planner's number again")
    }

    /// Every line written before `basis` existed (Quarry's 43) reads as legacy.
    func testAnOldLineReadsAsLegacyAndABasisRoundTrips() throws {
        let old = #"{"at":"2026-11-20T10:00:00Z","source":"plan","task":"b1","to":335}"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(EstimateChange.self, from: Data(old.utf8))
        XCTAssertNil(decoded.basis)
        XCTAssertEqual(decoded.effectiveBasis, .legacy)

        let history = EstimateHistory(intakeDirectory: directory)
        let line = EstimateChange(task: "b2", from: nil, to: 17, source: "plan", at: t0, basis: .agentWallTime)
        try history.append([line, EstimateChange(task: "b3", from: nil, to: 20, source: "plan", at: t0)])
        let read = history.read()
        XCTAssertEqual(read.map(\.effectiveBasis), [.agentWallTime, .legacy])
        let raw = try String(contentsOf: directory.appendingPathComponent("estimate-history.jsonl"), encoding: .utf8)
        XCTAssertEqual(raw.components(separatedBy: "agentWallTime").count - 1, 1)
        XCTAssertFalse(raw.contains("legacy"), "a legacy line stays as it always was")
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
