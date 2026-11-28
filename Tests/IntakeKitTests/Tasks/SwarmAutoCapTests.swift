import Foundation
import XCTest
@testable import IntakeKit

/// "Auto" agents-at-once: the most tasks that can be in flight together, the biggest wave of the
/// work the swarm will run (clamped to what the launch sheet's stepper allows).
final class SwarmAutoCapTests: XCTestCase {
    private let at = Date(timeIntervalSince1970: 1_790_000_000)

    private func create(_ t: String) -> ChangeOp {
        .createBead(NewBead(tempId: t, title: t.uppercased(), priority: 2, description: "d", acceptance: "a"))
    }

    private func blocks(_ from: String, on to: String) -> ChangeOp {
        .addEdge(from: .new(from), to: .new(to), kind: .blocks)
    }

    private func snap(_ id: String, _ status: String) -> BeadSnapshot { BeadSnapshot(id: id, title: id, status: status) }

    /// A wave-0 `root` that `width` tasks wait on, so they share wave 1.
    private func fanOut(_ width: Int) -> [ChangeOp] {
        let leaves = (0..<width).map { "t\($0)" }
        return [create("root")] + leaves.map(create) + leaves.map { blocks($0, on: "root") }
    }

    private func released(_ ops: [ChangeOp], _ statuses: [String: String] = [:]) -> TaskSet {
        let ids = Set(ops.compactMap { op -> String? in if case .createBead(let b) = op { b.tempId } else { nil } })
        return TaskSet(changeSet: ChangeSet(graphObservedAt: at, ops: ops), graph: nil,
                       live: Dictionary(uniqueKeysWithValues: ids.map { ("fd-\($0)", snap("fd-\($0)", statuses[$0] ?? "open")) }),
                       idMap: Dictionary(uniqueKeysWithValues: ids.map { ($0, "fd-\($0)") }))
    }

    private func allIDs(_ set: TaskSet) -> Set<String> { Set(set.nodes.map(\.taskID)) }

    func testTheBiggestWaveSetsTheCap() {
        // Waves: 1 (root), 4 (t0...t3).
        let set = released(fanOut(4))
        XCTAssertEqual(SwarmAutoCap.waveWidth(of: set, only: allIDs(set)), 4)
    }

    func testClosedTasksDoNotCount() {
        let set = released(fanOut(4), ["t0": "closed", "t1": "closed"])
        XCTAssertEqual(SwarmAutoCap.waveWidth(of: set, only: allIDs(set)), 2)
    }

    func testOnlyTheIntakesReleasedTasksCount() {
        let set = released(fanOut(4))
        XCTAssertEqual(SwarmAutoCap.waveWidth(of: set, only: ["fd-t0", "fd-t1", "fd-root"]), 2)
        XCTAssertEqual(SwarmAutoCap.waveWidth(of: set, only: []), 0)
    }

    func testAReviewCountsEveryKeptTaskTheReleaseWillCreate() {
        let set = TaskSet(changeSet: ChangeSet(graphObservedAt: at, ops: fanOut(5)), graph: nil,
                          dropped: .init(ops: [:]))
        XCTAssertEqual(SwarmAutoCap.waveWidth(of: set), 5)
    }

    func testADroppedTaskDoesNotCount() {
        let set = TaskSet(changeSet: ChangeSet(graphObservedAt: at, ops: [create("a"), create("b")]), graph: nil,
                          dropped: .init(ops: [2: create("c")]), stableIndices: [0, 1])
        XCTAssertEqual(set.nodes.count, 3, "the ghost is drawn")
        XCTAssertEqual(SwarmAutoCap.waveWidth(of: set), 2)
    }

    func testResolveClampsToTheSteppersRange() {
        XCTAssertEqual(SwarmAutoCap.resolve(width: 0), 1)
        XCTAssertEqual(SwarmAutoCap.resolve(width: 9), 9)
        XCTAssertEqual(SwarmAutoCap.resolve(width: 40), 16)
    }

    // MARK: - The record

    private func record(cap: Int, auto: Bool) -> SwarmRecord {
        SwarmRecord(id: UUID(), project: "/p", cap: cap, poolCaps: [:], filter: .allReady, state: .running,
                    agents: [], createdAt: at, autoCap: auto)
    }

    func testAutoRecordRaisesButNeverLowersItsCap() {
        var r = record(cap: 5, auto: true)
        XCTAssertTrue(r.raiseAutoCap(to: 9))
        XCTAssertEqual(r.cap, 9)
        XCTAssertFalse(r.raiseAutoCap(to: 4), "agents may be running at 9")
        XCTAssertEqual(r.cap, 9)
    }

    func testAManualRecordKeepsItsCap() {
        var r = record(cap: 3, auto: false)
        XCTAssertFalse(r.raiseAutoCap(to: 9))
        XCTAssertEqual(r.cap, 3)
    }

    func testAutoRaiseStaysInRange() {
        var r = record(cap: 3, auto: true)
        XCTAssertTrue(r.raiseAutoCap(to: 40))
        XCTAssertEqual(r.cap, 16)
    }

    func testAnOldRecordIsManual() throws {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        XCTAssertTrue(try dec.decode(SwarmRecord.self, from: enc.encode(record(cap: 9, auto: true))).autoCap)

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: enc.encode(record(cap: 9, auto: true))) as? [String: Any])
        object["autoCap"] = nil
        let old = try dec.decode(SwarmRecord.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertFalse(old.autoCap, "a swarm saved before auto existed chose its cap by hand")
        XCTAssertEqual(old.cap, 9)
    }
}
