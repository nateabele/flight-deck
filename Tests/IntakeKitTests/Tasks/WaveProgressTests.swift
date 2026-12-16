import Foundation
import XCTest
@testable import IntakeKit

final class WaveProgressTests: XCTestCase {
    private let at = Date(timeIntervalSince1970: 1_790_000_000)

    private func create(_ t: String) -> ChangeOp {
        .createBead(NewBead(tempId: t, title: t.uppercased(), priority: 2, description: "d", acceptance: "a"))
    }

    private func blocks(_ from: String, on to: BeadRef) -> ChangeOp {
        .addEdge(from: .new(from), to: to, kind: .blocks)
    }

    private func snap(_ id: String, _ status: String) -> BeadSnapshot { BeadSnapshot(id: id, title: id, status: status) }

    /// a (wave 1) and b (wave 2, after a) are released; `live` gives each one's status.
    private func released(_ ops: [ChangeOp], _ statuses: [String: String], graph: GraphSnapshot? = nil) -> TaskSet {
        let ids = Set(ops.compactMap { op -> String? in if case .createBead(let b) = op { b.tempId } else { nil } })
        return TaskSet(changeSet: ChangeSet(graphObservedAt: at, ops: ops), graph: graph,
                       live: Dictionary(uniqueKeysWithValues: statuses.map { ("fd-\($0.key)", snap("fd-\($0.key)", $0.value)) }),
                       idMap: Dictionary(uniqueKeysWithValues: ids.map { ($0, "fd-\($0)") }))
    }

    func testWavesCompleteOutOfOrder() {
        // Wave 0: a, b; wave 1: c after a. b is still working in wave 0; c done.
        let set = released([create("a"), create("b"), create("c"), blocks("c", on: .new("a"))],
                           ["a": "closed", "b": "in_progress", "c": "closed"])
        let progress = WaveProgress.of(set)
        XCTAssertEqual(progress.waves, [0, 1])
        XCTAssertEqual(progress.completed, [1])
        XCTAssertEqual(progress.current, 0)
        XCTAssertEqual(progress.unfinished, 1)
    }

    func testDeferredCountsAsComplete() {
        let set = released([create("a"), create("b")], ["a": "deferred", "b": "closed"])
        let progress = WaveProgress.of(set)
        XCTAssertEqual(progress.completed, [0])
        XCTAssertEqual(progress.unfinished, 0)
        XCTAssertNil(progress.current)
        XCTAssertNil(progress.displayIndex)
    }

    func testOutsideTasksDoNotDefineWaves() {
        let graph = GraphSnapshot(beads: ["fd-9": snap("fd-9", "open")])
        let set = released([create("a"), blocks("a", on: .existing("fd-9"))], ["a": "open"], graph: graph)
        XCTAssertEqual(set.nodes.first { $0.id == "fd-9" }?.wave, 0)
        let progress = WaveProgress.of(set)
        XCTAssertEqual(progress.waves, [1])
        XCTAssertEqual(progress.current, 1)
        XCTAssertEqual(progress.displayIndex, 2, "the planned wave, the outside blocker's wave 1 included")
        XCTAssertEqual(progress.displayCount, 2)
    }

    func testDisplayNumbersArePlannedWavesWhateverTheSwarmsPlace() {
        let graph = GraphSnapshot(beads: ["fd-9": snap("fd-9", "open")])
        let set = released([create("a"), create("b"), blocks("a", on: .existing("fd-9")), blocks("b", on: .new("a"))],
                           ["a": "open", "b": "open"], graph: graph)
        let progress = WaveProgress.of(set)
        XCTAssertEqual(progress.waves, [1, 2])
        XCTAssertEqual(progress.displayIndex, 2)
        XCTAssertEqual(progress.displayCount, 3)
    }

    func testNothingFiresOnceNothingIsLeft() {
        let progress = WaveProgress.of(released([create("a"), create("b"), blocks("b", on: .new("a"))],
                                                ["a": "closed", "b": "closed"]))
        XCTAssertEqual(progress.completed, [0, 1])
        XCTAssertEqual(progress.newlyCompleted(since: []), [])
    }

    func testAWaveThatReopensIsNotCompleteButStaysRecorded() {
        let progress = WaveProgress.of(released([create("a"), create("b"), blocks("b", on: .new("a"))],
                                                ["a": "open", "b": "open"]))
        XCTAssertEqual(progress.completed, [])
        XCTAssertEqual(progress.newlyCompleted(since: [0]), [])
    }

    func testANewlyCompletedWaveFiresOnce() {
        let progress = WaveProgress.of(released([create("a"), create("b"), blocks("b", on: .new("a"))],
                                                ["a": "closed", "b": "open"]))
        XCTAssertEqual(progress.newlyCompleted(since: []), [0])
        XCTAssertEqual(progress.newlyCompleted(since: [0]), [])
    }

    /// What a landing brings: from 1, and with the ids that the project knows the tasks by.
    func testTheFinishedWavesWithTheirTasks() {
        let set = released([create("a"), create("b"), create("c"), create("d"), blocks("c", on: .new("a")), blocks("d", on: .new("c"))],
                           ["a": "closed", "b": "closed", "c": "open", "d": "closed"])
        XCTAssertEqual(WaveProgress.finished(set), [1: ["fd-a", "fd-b"], 3: ["fd-d"]])
    }
}
