import Foundation
import XCTest
@testable import IntakeKit

final class ProjectETATests: XCTestCase {
    private let at = Date(timeIntervalSince1970: 1_790_000_000)

    private func queued(_ id: String, _ work: Double, after deps: [String] = []) -> ETAInput.Task {
        ETAInput.Task(id: id, dependsOn: deps, state: .queued(work: work))
    }

    private func create(_ t: String, minutes: Int?, kind: KindID? = nil, priority: Int = 2) -> ChangeOp {
        .createBead(NewBead(tempId: t, title: t.uppercased(), priority: priority, description: "d", acceptance: "a",
                            taskKind: kind, estimateMinutes: minutes))
    }

    private func blocks(_ from: String, on to: BeadRef) -> ChangeOp {
        .addEdge(from: .new(from), to: to, kind: .blocks)
    }

    private func tasks(_ ops: [ChangeOp], graph: GraphSnapshot? = nil, live: [String: BeadSnapshot]? = nil,
                       idMap: [String: String] = [:]) -> TaskSet {
        TaskSet(changeSet: ChangeSet(graphObservedAt: at, ops: ops), graph: graph, live: live, idMap: idMap)
    }

    private func input(_ set: TaskSet, released: Bool = false, cap: Int = 3, ranking: [String] = [],
                       elapsed: @escaping (String) -> Double? = { _ in nil }) -> ETAInput? {
        ProjectETA.input(set: set, released: released, cap: cap, ranking: ranking, overhead: 0, elapsed: elapsed)
    }

    private func state(_ id: String, in input: ETAInput?) -> ETAInput.State? {
        input?.tasks.first { $0.id == id }?.state
    }

    // MARK: - Simulation

    func testTheWaveSumOverestimatesWhenTheCapIsHigh() {
        let result = ProjectETA.simulate(ETAInput(tasks: [queued("a", 10), queued("b", 60), queued("c", 10, after: ["a"])], cap: 3))
        XCTAssertEqual(result.makespan, 60)   // the wave sum would say 60 + 10 = 70
        XCTAssertEqual(result.start["c"], 10)
        XCTAssertEqual(result.floor, 60)
    }

    func testRestrictedKeepsTheSubsetAndWhatItWaitsOn() {
        var running = queued("r", 0)
        running.state = .running(remaining: 8)
        let input = ETAInput(tasks: [queued("a", 10), queued("b", 20, after: ["a"]), running, queued("x", 40)],
                             cap: 3, order: ["a", "b", "x"])
        let subset = input.restricted(to: ["b"])
        XCTAssertEqual(subset.tasks.map(\.id), ["a", "b"], "the unrelated tasks drop")
        XCTAssertEqual(subset.tasks[0].state, .outside(finish: nil), "a queued dependency outside the subset is somebody else's")
        XCTAssertEqual(subset.order, ["b"])
        let result = ProjectETA.simulate(subset)
        XCTAssertEqual(result.makespan, 20)
        XCTAssertEqual(result.waitingOutside, 1)
        XCTAssertEqual(ProjectETA.simulate(input.restricted(to: ["a", "b"])).makespan, 30, "in the subset, it runs")
        XCTAssertEqual(input.restricted(to: ["r"]).tasks.first?.state, .running(remaining: 8))
    }

    func testAWaveWiderThanTheCapSerializes() {
        let result = ProjectETA.simulate(ETAInput(tasks: (1...6).map { queued("t\($0)", 10) }, cap: 3))
        XCTAssertEqual(result.makespan, 20)
        XCTAssertEqual(result.floor, 10)
    }

    func testTheResultNamesTheCapItRanAt() {
        let tasks = (1...6).map { queued("t\($0)", 10) }
        XCTAssertEqual(ProjectETA.simulate(ETAInput(tasks: tasks, cap: 6)).cap, 6)
        XCTAssertEqual(ProjectETA.simulate(ETAInput(tasks: tasks, cap: 0)).cap, 1, "never below one agent")
        XCTAssertEqual(ProjectETA.simulate(ETAInput(tasks: tasks, cap: 6)).makespan, 10, "at auto, the wave runs at once")
    }

    func testRunningTasksHoldSlotsFromTimeZero() {
        let running = ETAInput.Task(id: "r", state: .running(remaining: 5))
        let result = ProjectETA.simulate(ETAInput(tasks: [running, queued("a", 10), queued("b", 10)], cap: 2))
        XCTAssertEqual(result.makespan, 15)
        XCTAssertEqual(result.start, ["r": 0, "a": 0, "b": 5])
        XCTAssertEqual(result.finish, ["r": 5, "a": 10, "b": 15])
        XCTAssertEqual(result.floor, 10)
    }

    func testAnOutsideBlockerWithAnEstimateDelaysItsDependents() {
        let outside = ETAInput.Task(id: "fd-9", state: .outside(finish: 30))
        // Cap 1: the independent task still starts at once, so the outside task takes no slot.
        let result = ProjectETA.simulate(ETAInput(tasks: [outside, queued("a", 10, after: ["fd-9"]), queued("b", 10)], cap: 1))
        XCTAssertEqual(result.makespan, 40)
        XCTAssertEqual(result.start["b"], 0)
        XCTAssertEqual(result.start["a"], 30)
        XCTAssertNil(result.finish["fd-9"])
        XCTAssertEqual(result.waitingOutside, 0)
        XCTAssertEqual(result.floor, 40)
    }

    func testTiedFinishesAllReleaseBeforeSlotsFill() {
        let input = ETAInput(tasks: [ETAInput.Task(id: "a", state: .running(remaining: 10)),
                                     ETAInput.Task(id: "b", state: .running(remaining: 10)),
                                     queued("c", 10, after: ["b"]), queued("d", 10, after: ["a"]), queued("e", 10)],
                             cap: 2, order: ["c", "d", "e"])
        let result = ProjectETA.simulate(input)
        // Both finish at 10: c (unblocked by b) outranks e, though a alone would have let e in.
        XCTAssertEqual(result.start["c"], 10)
        XCTAssertEqual(result.start["d"], 10)
        XCTAssertEqual(result.start["e"], 20)
        XCTAssertEqual(result.makespan, 30)
    }

    func testADeadlockReleasesTheFirstRemainingTaskInOrder() {
        let cycle = [queued("a", 10, after: ["b"]), queued("b", 20, after: ["a"])]
        let result = ProjectETA.simulate(ETAInput(tasks: cycle, cap: 1))
        XCTAssertEqual(result.makespan, 30)
        XCTAssertEqual(result.start, ["a": 0, "b": 10])

        let reordered = ProjectETA.simulate(ETAInput(tasks: cycle, cap: 1, order: ["b"]))
        XCTAssertEqual(reordered.makespan, 30)
        XCTAssertEqual(reordered.start, ["b": 0, "a": 20])
    }

    func testADeadlockWaitsForAPendingOutsideTask() {
        let input = ETAInput(tasks: [ETAInput.Task(id: "fd-9", state: .outside(finish: 30)),
                                     queued("a", 10, after: ["b"]), queued("b", 20, after: ["a"])], cap: 1)
        let result = ProjectETA.simulate(input)
        // The cycle is only forced once nothing else (here the outside task) can still finish.
        XCTAssertEqual(result.start, ["a": 30, "b": 40])
        XCTAssertEqual(result.makespan, 60)
    }

    /// a(1) waits on b and c, which wait on each other; e(1000) waits on b.
    private var tangle: ETAInput {
        ETAInput(tasks: [queued("a", 1, after: ["b", "c"]), queued("b", 10, after: ["c"]),
                         queued("c", 100, after: ["b"]), queued("e", 1000, after: ["b"])], cap: 3)
    }

    func testTheFloorOfACycleIsTheSameOnEveryRun() {
        // Walked from a, then its dependencies in `tasks` order: b → c, cut at c → b.
        XCTAssertEqual(ProjectETA.simulate(tangle).floor, 1110)
    }

    func testABadTimeNeverStallsTheClock() {
        let bad = ETAInput(tasks: [ETAInput.Task(id: "r", state: .running(remaining: -.infinity)),
                                   queued("a", .nan), queued("b", -5, after: ["a"]), queued("c", 10, after: ["b"]),
                                   ETAInput.Task(id: "fd-9", state: .outside(finish: .nan)), queued("d", 5, after: ["fd-9"])],
                           cap: 1)
        let result = ProjectETA.simulate(bad)
        XCTAssertEqual(result.makespan, 15)
        XCTAssertEqual(result.start, ["r": 0, "a": 0, "b": 0, "c": 0, "d": 10])
        XCTAssertEqual(result.floor, 10)
    }

    func testWaveSpansAreFirstStartToLastFinish() {
        let input = ETAInput(tasks: [ETAInput.Task(id: "gone", state: .done), queued("a", 10), queued("b", 60),
                                     queued("c", 10, after: ["a"])], cap: 3)
        let result = ProjectETA.simulate(input, waves: ["gone": 2, "a": 0, "b": 0, "c": 1])
        XCTAssertEqual(result.waveSpans, [0: 60, 1: 10])
    }

    func testNothingLeftGivesAZeroMakespan() {
        let result = ProjectETA.simulate(ETAInput(tasks: [ETAInput.Task(id: "a", state: .done)], cap: 3))
        XCTAssertEqual(result.makespan, 0)
        XCTAssertEqual(result.floor, 0)
        XCTAssertEqual(result.start, [:])
    }

    // MARK: - Input from a task set

    func testAnOverrunningTaskKeepsAFloorOfWork() {
        let working = BeadSnapshot(id: "", title: "", status: "in_progress")
        let set = tasks([create("a", minutes: 20), create("b", minutes: 5), create("c", minutes: 30)],
                        live: ["fd-a": working, "fd-b": working, "fd-c": working],
                        idMap: ["a": "fd-a", "b": "fd-b", "c": "fd-c"])
        let input = input(set, released: true) { $0 == "fd-c" ? nil : 50 }
        XCTAssertEqual(state("new:a", in: input), .running(remaining: 2))   // 10% of 20
        XCTAssertEqual(state("new:b", in: input), .running(remaining: 1))   // 1 min
        XCTAssertEqual(state("new:c", in: input), .running(remaining: 30))  // no elapsed counts as 0
    }

    func testAnOutsideBlockerWithoutAnEstimateIsCountedAndTreatedAsDone() throws {
        let graph = GraphSnapshot(beads: ["fd-9": BeadSnapshot(id: "fd-9", title: "Open", status: "open"),
                                          "fd-4": BeadSnapshot(id: "fd-4", title: "Closed", status: "closed")])
        let set = tasks([create("a", minutes: 10), blocks("a", on: .existing("fd-9")), blocks("a", on: .existing("fd-4"))],
                        graph: graph)
        let eta = try XCTUnwrap(input(set))
        XCTAssertEqual(state("fd-9", in: eta), .outside(finish: nil))
        XCTAssertEqual(state("fd-4", in: eta), .done)
        let result = ProjectETA.simulate(eta)
        XCTAssertEqual(result.waitingOutside, 1)
        XCTAssertEqual(result.makespan, 10)
    }

    func testAnOutsideBlockerWithAnEstimateIsItsFinish() {
        let graph = GraphSnapshot(beads: ["fd-9": BeadSnapshot(id: "fd-9", title: "Open", status: "open", estimatedMinutes: 30)])
        let set = tasks([create("a", minutes: 10), blocks("a", on: .existing("fd-9"))], graph: graph)
        XCTAssertEqual(state("fd-9", in: input(set)), .outside(finish: 30))
        XCTAssertEqual(input(set)?.tasks.first { $0.id == "new:a" }?.dependsOn, ["fd-9"])
    }

    func testOrderFollowsTheRankingThenPriority() throws {
        let set = tasks([create("c", minutes: 10, priority: 2), create("b", minutes: 10, priority: 3),
                         create("a", minutes: 10, priority: 1)],
                        idMap: ["a": "fd-a", "b": "fd-b", "c": "fd-c"])
        let eta = try XCTUnwrap(input(set, released: true, cap: 1, ranking: ["fd-b"]))
        XCTAssertEqual(eta.order, ["new:b", "new:a", "new:c"])
        let result = ProjectETA.simulate(eta)
        XCTAssertEqual(result.start, ["new:b": 0, "new:a": 10, "new:c": 20])
    }

    func testAMissingPriorityGoesLast() throws {
        // A follow-up carries no priority; the create after it, even at P4, dispatches first.
        let followUp = ChangeOp.followUp(tempId: "f", of: "fd-1", title: "F", description: "d",
                                         pre: Precondition(status: "closed", assignee: nil), estimateMinutes: 10)
        let set = tasks([followUp, create("a", minutes: 10, priority: 4)])
        XCTAssertNil(set.node("new:f")?.priority)
        XCTAssertEqual(try XCTUnwrap(input(set)).order, ["new:a", "new:f"])
    }

    func testADeferredTaskIsDone() {
        let set = tasks([create("a", minutes: 10), create("b", minutes: 20)],
                        live: ["fd-a": BeadSnapshot(id: "fd-a", title: "A", status: "deferred")],
                        idMap: ["a": "fd-a", "b": "fd-b"])
        XCTAssertEqual(state("new:a", in: input(set, released: true)), .done)
        XCTAssertEqual(state("new:b", in: input(set, released: true)), .queued(work: 20))
    }

    func testANaNOverheadAndElapsedStillFinish() throws {
        let working = BeadSnapshot(id: "fd-a", title: "A", status: "in_progress")
        let set = tasks([create("a", minutes: 20), create("b", minutes: 10), blocks("b", on: .new("a"))],
                        live: ["fd-a": working], idMap: ["a": "fd-a", "b": "fd-b"])
        let eta = try XCTUnwrap(ProjectETA.input(set: set, released: true, cap: 1, ranking: [], overhead: .nan,
                                                 elapsed: { _ in .nan }))
        XCTAssertEqual(state("new:a", in: eta), .running(remaining: 20))
        XCTAssertEqual(state("new:b", in: eta), .queued(work: 10))
        let result = ProjectETA.simulate(eta)
        XCTAssertTrue(result.makespan.isFinite)
        XCTAssertEqual(result.makespan, 30)
    }

    func testReleasedCountsOnlyTheTasksTheReleaseCreated() {
        let set = tasks([create("a", minutes: 10), create("b", minutes: 10)], idMap: ["a": "fd-a"])
        XCTAssertEqual(input(set, released: true)?.tasks.map(\.id), ["new:a"])
        XCTAssertEqual(input(set)?.tasks.map(\.id), ["new:a", "new:b"])
    }

    func testAMissingEstimateUsesTheKindMedianThenTheSetMedian() throws {
        // Kind: storage has 10 and 40, whose lower median is 10 (the set's would be 40).
        let byKind = try XCTUnwrap(input(tasks([create("s1", minutes: 10, kind: "storage"), create("s2", minutes: 40, kind: "storage"),
                                                create("s3", minutes: nil, kind: "storage"), create("u1", minutes: 90, kind: "ui")])))
        let s3 = try XCTUnwrap(byKind.tasks.first { $0.id == "new:s3" })
        XCTAssertEqual(s3.state, .queued(work: 10))
        XCTAssertTrue(s3.isFallback)
        XCTAssertEqual(byKind.tasks.filter(\.isFallback).map(\.id), ["new:s3"])
        XCTAssertEqual(ProjectETA.simulate(byKind).unestimated, 1)

        // No docs task has one: the set's lower median of 10, 20, 40, 90 is 20.
        let bySet = try XCTUnwrap(input(tasks([create("s1", minutes: 10, kind: "storage"), create("s2", minutes: 40, kind: "storage"),
                                               create("u1", minutes: 90, kind: "ui"), create("u2", minutes: 20, kind: "ui"),
                                               create("x", minutes: nil, kind: "docs")])))
        let x = try XCTUnwrap(bySet.tasks.first { $0.id == "new:x" })
        XCTAssertEqual(x.state, .queued(work: 20))
        XCTAssertTrue(x.isFallback)
    }

    // MARK: - Scaling to measured agent time

    private func scaledInput(_ set: TaskSet, ratio: Double, unscaled: Set<String> = [], released: Bool = false,
                             elapsed: @escaping (String) -> Double? = { _ in nil }) -> ETAInput? {
        ProjectETA.input(set: set, released: released, cap: 3, ranking: [], overhead: 1, elapsed: elapsed,
                         scaling: EstimateScaling(legacy: EstimateScale(ratio: ratio, sampleCount: 4), agentWallTime: .identity,
                                                  unscaled: unscaled))
    }

    /// A fresh plan's 17-minute task, an agent-time estimate with nothing measured, stays 17; the
    /// same set with a legacy default is a tenth. A mixed set takes each task's own basis.
    func testEachTaskIsScaledByTheScaleOfItsOwnBasis() {
        let set = tasks([create("old", minutes: 300), create("new", minutes: 17)], idMap: ["old": "fd-old", "new": "fd-new"])
        let scaling = EstimateScaling(legacy: EstimateScale(ratio: 0.1, sampleCount: 4), agentWallTime: .identity,
                                      basisByTask: ["fd-new": .agentWallTime], defaultBasis: .legacy)
        let mixed = ProjectETA.input(set: set, released: true, cap: 3, ranking: [], overhead: 0, elapsed: { _ in nil }, scaling: scaling)
        XCTAssertEqual(state("new:old", in: mixed), .queued(work: 30))
        XCTAssertEqual(state("new:new", in: mixed), .queued(work: 17))
        var fresh = scaling
        fresh.defaultBasis = .agentWallTime
        fresh.basisByTask = [:]
        let allNew = ProjectETA.input(set: set, released: true, cap: 3, ranking: [], overhead: 0, elapsed: { _ in nil }, scaling: fresh)
        XCTAssertEqual(state("new:old", in: allNew), .queued(work: 300))
        XCTAssertEqual(state("new:new", in: allNew), .queued(work: 17), "a fresh agent-time plan is unscaled")
    }

    func testQueuedEstimatesAreScaledAndTheOverheadIsNot() {
        let set = tasks([create("a", minutes: 200), create("b", minutes: 100, kind: "ui")])
        let scaled = scaledInput(set, ratio: 0.1)
        XCTAssertEqual(state("new:a", in: scaled), .queued(work: 21))   // 200 x 0.1 + 1 overhead
        XCTAssertEqual(state("new:b", in: scaled), .queued(work: 11))
    }

    func testTheFallbackMedianIsScaledToo() throws {
        let set = tasks([create("a", minutes: 100), create("b", minutes: nil)])
        let b = try XCTUnwrap(scaledInput(set, ratio: 0.1)?.tasks.first { $0.id == "new:b" })
        XCTAssertEqual(b.state, .queued(work: 11))
        XCTAssertTrue(b.isFallback)
    }

    func testTheRunningFloorUsesTheScaledEstimate() {
        let working = BeadSnapshot(id: "", title: "", status: "in_progress")
        let set = tasks([create("a", minutes: 200), create("b", minutes: 200)],
                        live: ["fd-a": working, "fd-b": working], idMap: ["a": "fd-a", "b": "fd-b"])
        // Scaled to 20 min: 15 min in leaves 5, and 25 min in leaves the 10% floor of 2 (not 20).
        let input = scaledInput(set, ratio: 0.1, released: true) { $0 == "fd-a" ? 15 : 25 }
        XCTAssertEqual(state("new:a", in: input), .running(remaining: 5))
        XCTAssertEqual(state("new:b", in: input), .running(remaining: 2))
    }

    func testAReestimatedTaskKeepsItsEstimateAsWritten() {
        let set = tasks([create("a", minutes: 200), create("b", minutes: 30)], idMap: ["a": "fd-a", "b": "fd-b"])
        let scaled = scaledInput(set, ratio: 0.1, unscaled: ["fd-b"])
        XCTAssertEqual(state("new:a", in: scaled), .queued(work: 21))
        XCTAssertEqual(state("new:b", in: scaled), .queued(work: 31), "an agent-time estimate is not scaled twice")
    }

    func testAnOutsideBlockersEstimateIsScaled() {
        let graph = GraphSnapshot(beads: ["fd-9": BeadSnapshot(id: "fd-9", title: "Open", status: "open", estimatedMinutes: 100)])
        let set = tasks([create("a", minutes: 10), blocks("a", on: .existing("fd-9"))], graph: graph)
        XCTAssertEqual(state("fd-9", in: scaledInput(set, ratio: 0.1)), .outside(finish: 10))
    }

    func testTheDefaultScaleChangesNothing() {
        let set = tasks([create("a", minutes: 200)])
        XCTAssertEqual(state("new:a", in: input(set)), .queued(work: 200))
    }

    func testNoEstimatesGivesNoETA() {
        XCTAssertNil(input(tasks([create("a", minutes: nil), create("b", minutes: nil)])))
    }

    func testEffectiveCapIsAtLeastOne() {
        XCTAssertEqual(ProjectETA.effectiveCap(cap: 3, poolCaps: ["local": 0]), 1)
        XCTAssertEqual(ProjectETA.effectiveCap(cap: 3, poolCaps: [:]), 3)
        XCTAssertEqual(ProjectETA.effectiveCap(cap: 3, poolCaps: ["a": 1, "b": 1]), 2)
    }

    // MARK: - Determinism and performance

    /// 150 seeded tasks with 300 `blocks` edges, every one estimated, a few done and a few running.
    private var sample: TaskSet {
        let (changeSet, graph) = TaskSet.sample(nodes: 150, edges: 300, seed: 7)
        var set = TaskSet(changeSet: changeSet, graph: graph)
        set.nodes = set.nodes.enumerated().map { index, node in
            var node = node
            node.estimateMinutes = 5 + (index * 37) % 120
            node.status = index % 10 == 0 ? .done : index % 7 == 0 ? .inProgress : node.status
            return node
        }
        return set
    }

    func testDeterministic() throws {
        let set = sample
        let first = try XCTUnwrap(input(set, ranking: ["new:t40", "new:t3"]))
        let second = try XCTUnwrap(input(set, ranking: ["new:t40", "new:t3"]))
        XCTAssertEqual(first, second)
        let waves = Dictionary(uniqueKeysWithValues: set.nodes.map { ($0.id, $0.wave) })
        XCTAssertEqual(ProjectETA.simulate(first, waves: waves), ProjectETA.simulate(second, waves: waves))
        XCTAssertEqual(ProjectETA.simulate(tangle), ProjectETA.simulate(tangle))
    }

    func testPerfOn150Tasks() throws {
        let set = sample
        let waves = Dictionary(uniqueKeysWithValues: set.nodes.map { ($0.id, $0.wave) })
        let result = try XCTUnwrap(input(set).map { ProjectETA.simulate($0, waves: waves) })
        XCTAssertGreaterThanOrEqual(result.makespan, result.floor)
        XCTAssertEqual(result.start.count, set.nodes.filter { $0.status != .done }.count)
        // What a refresh costs on the main thread: building the input and simulating it.
        measure {
            _ = input(set).map { ProjectETA.simulate($0, waves: waves) }
        }
    }
}
