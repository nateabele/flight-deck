import XCTest
import IntakeKit
@testable import FlightDeck

/// The released bar's ETA line under the gauge (spec §9.1).
final class TaskGaugeTests: XCTestCase {
    static let now = Date(timeIntervalSince1970: 1_790_000_000)

    /// A chain of four released tasks, the first done: 105 minutes of work left, in wave 2 of 4.
    /// `allDone`: every task is done, so nothing is left.
    static func snapshot(paused: Bool, reestimatedAfterWave: Int? = nil, allDone: Bool = false) -> ETASnapshot {
        let changes = ChangeSet(graphObservedAt: Date(timeIntervalSince1970: 0), ops: [
            .createBead(NewBead(tempId: "a", title: "A", description: "")),
            .createBead(NewBead(tempId: "b", title: "B", description: "")),
            .createBead(NewBead(tempId: "c", title: "C", description: "")),
            .createBead(NewBead(tempId: "d", title: "D", description: "")),
            .addEdge(from: .new("b"), to: .new("a"), kind: .blocks),
            .addEdge(from: .new("c"), to: .new("b"), kind: .blocks),
            .addEdge(from: .new("d"), to: .new("c"), kind: .blocks),
        ])
        var set = TaskSet(changeSet: changes, graph: nil)
        let estimates = ["new:a": 15, "new:b": 45, "new:c": 30, "new:d": 30]
        for i in set.nodes.indices where set.nodes[i].id.hasPrefix("new:") {
            set.nodes[i].estimateMinutes = estimates[set.nodes[i].id]
            set.nodes[i].releasedID = "fd-\(i)"
            set.nodes[i].status = allDone || set.nodes[i].id == "new:a" ? .done : .ready
        }
        let input = ProjectETA.input(set: set, released: true, cap: 3, ranking: [], overhead: 1, elapsed: { _ in nil })!
        let result = ProjectETA.simulate(input, waves: Dictionary(uniqueKeysWithValues: set.nodes.map { ($0.id, $0.wave) }))
        return ETASnapshot(result: result, computedAt: now, etaAt: paused ? nil : now.addingTimeInterval(result.makespan * 60),
                           paused: paused, progress: WaveProgress.of(set), reestimatedAfterWave: reestimatedAfterWave,
                           reestimating: false, actuals: TaskActuals(byTask: [:]), set: set, fallbacks: [])
    }

    func testProgressLineWhilePaused() {
        let snapshot = Self.snapshot(paused: true)
        XCTAssertEqual(snapshot.progressLine(now: Self.now.addingTimeInterval(3600)), "~1h 45m of work left · paused",
                       "a pause shows the work left, whatever the clock says")
    }

    func testProgressLineCountsDownFromTheEtaAndNamesTheReestimate() throws {
        let snapshot = Self.snapshot(paused: false, reestimatedAfterWave: 1)
        let line = try XCTUnwrap(snapshot.progressLine(now: Self.now.addingTimeInterval(15 * 60)))
        XCTAssertTrue(line.hasPrefix("~1h 30m left · done ≈ "), line)
        XCTAssertTrue(line.hasSuffix(" · re-estimated after wave 1"), line)
        XCTAssertTrue(Self.snapshot(paused: false).progressLine(now: Self.now.addingTimeInterval(86_400))?.hasPrefix("~5m left") == true,
                      "past its ETA the line never goes below the floor")
    }

    /// Every task done: no work is left, so there is no line, not "~5m left".
    func testNoProgressLineOnceNothingIsLeft() {
        let done = Self.snapshot(paused: false, allDone: true)
        XCTAssertEqual(done.result.makespan, 0)
        XCTAssertNil(done.progressLine(now: Self.now))
        XCTAssertNil(Self.snapshot(paused: true, allDone: true).progressLine(now: Self.now))
    }
}
