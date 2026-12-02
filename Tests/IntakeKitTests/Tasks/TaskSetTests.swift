import Foundation
import XCTest
@testable import IntakeKit

final class TaskSetTests: XCTestCase {
    private let at = Date(timeIntervalSince1970: 1_790_000_000)
    private let open = Precondition(status: "open", assignee: nil)
    private let closed = Precondition(status: "closed", assignee: nil)
    private let graph = GraphSnapshot(beads: [
        "fd-9": BeadSnapshot(id: "fd-9", title: "Font at surface init", status: "open"),
        "fd-4": BeadSnapshot(id: "fd-4", title: "Prefs v1", status: "closed"),
        "fd-12": BeadSnapshot(id: "fd-12", title: "Settings window", status: "in_progress", assignee: "ana"),
    ])

    private func task(_ t: String, _ title: String, description: String = "d", acceptance: String? = "a", priority: Int = 2) -> ChangeOp {
        .createBead(NewBead(tempId: t, title: title, priority: priority, description: description, acceptance: acceptance,
                            labels: ["prefs"], taskKind: "storage"))
    }

    private func set(_ ops: [ChangeOp]) -> ChangeSet { ChangeSet(graphObservedAt: at, ops: ops) }

    /// store <- apply <- menu, all blocks; store also waits on the existing fd-12.
    private var chain: [ChangeOp] {
        [task("store", "Store"), task("apply", "Apply"), task("menu", "Menu"),
         .addEdge(from: .new("apply"), to: .new("store"), kind: .blocks),
         .addEdge(from: .new("menu"), to: .new("apply"), kind: .blocks),
         .addEdge(from: .new("store"), to: .existing("fd-12"), kind: .blocks)]
    }

    // MARK: - Ported from the old card list model tests

    func testReadsEveryTaskInFullWithItsDependenciesBothWays() throws {
        let tasks = TaskSet(changeSet: set([
            task("t1", "Store font size", description: "Per project.", acceptance: "Unit: round-trips."),
            task("t2", "Apply font size"),
            .addEdge(from: .new("t2"), to: .new("t1"), kind: .blocks),
            .addEdge(from: .new("t1"), to: .existing("fd-12"), kind: .blocks),
            .editBead(id: "fd-9", set: FieldSet(title: "Resolve font at surface init"), pre: open, delivery: nil),
            .followUp(tempId: "t3", of: "fd-4", title: "Migrate prefs", description: "Move v1 keys.", pre: closed, estimateMinutes: nil),
        ]), graph: graph)
        let t1 = try XCTUnwrap(tasks.node("new:t1"))
        XCTAssertEqual(t1.description, "Per project.")
        XCTAssertEqual(t1.acceptance, "Unit: round-trips.")
        XCTAssertEqual(t1.labels, ["prefs"])
        XCTAssertEqual(t1.taskKind, "storage")
        XCTAssertEqual(tasks.dependsOn("new:t1").map(\.id), ["fd-12"])
        XCTAssertEqual(tasks.dependsOn("new:t1").map(\.title), ["Settings window"])
        XCTAssertEqual(tasks.neededBy("new:t1").map(\.id), ["new:t2"])
        XCTAssertEqual(tasks.node("fd-12")?.origin, .existing)
        XCTAssertEqual(tasks.node("fd-12")?.rawStatus, "in_progress")
        XCTAssertEqual(tasks.node("fd-9")?.origin, .edit)
        XCTAssertEqual(tasks.node("fd-9")?.title, "Font at surface init", "the task as it is; the edit is listed with it")
        XCTAssertEqual(tasks.node("fd-9")?.edits?.title, "Resolve font at surface init")
        XCTAssertEqual(tasks.node("new:t3")?.origin, .followUp(of: "fd-4"))
        XCTAssertEqual(tasks.related("new:t3").map(\.title), ["Prefs v1"])
        XCTAssertEqual(tasks.related("fd-4").map(\.id), ["new:t3"], "related reads both directions")
        XCTAssertEqual(tasks.edges.count, 3)
    }

    func testEachTaskComesAfterWhatItDependsOn() {
        let tasks = TaskSet(changeSet: set([
            task("c", "C"), task("a", "A"), task("b", "B"),
            .addEdge(from: .new("c"), to: .new("b"), kind: .blocks),
            .addEdge(from: .new("b"), to: .new("a"), kind: .blocks),
        ]), graph: nil)
        XCTAssertEqual(tasks.nodes.map(\.id), ["new:a", "new:b", "new:c"])
    }

    func testACycleKeepsEveryTaskInChangeSetOrder() {
        let tasks = TaskSet(changeSet: set([
            task("a", "A"), task("b", "B"),
            .addEdge(from: .new("a"), to: .new("b"), kind: .blocks),
            .addEdge(from: .new("b"), to: .new("a"), kind: .blocks),
        ]), graph: nil)
        XCTAssertEqual(tasks.nodes.map(\.id), ["new:a", "new:b"])
        XCTAssertGreaterThanOrEqual(tasks.waveCount, 1, "a cycle terminates")
    }

    func testLoadsFromACheckpointAndFollowsTheNewestWithTasks() throws {
        let data = try set([task("t1", "One")]).encoded()
        let tape = Tape(checkpoints: [
            Checkpoint(id: 1, parent: nil, stage: .refine, round: 1, major: true, createdAt: at),
            Checkpoint(id: 2, parent: 1, stage: .encode, round: 0, major: true, createdAt: at),
            Checkpoint(id: 3, parent: 2, stage: .polish, round: 1, major: false, createdAt: at),
        ])
        let load: (Int, String) -> Data? = { id, name in name == "changeset.json" && id >= 2 ? data : nil }
        XCTAssertNil(TaskSet.load(checkpoint: 1, loadFile: load), "before Encode there are no tasks")
        XCTAssertEqual(try TaskSet.load(checkpoint: 3, loadFile: load)?.get().nodes.map(\.title), ["One"])
        XCTAssertEqual(TaskSet.latestWithChangeSet(upTo: 3, tape: tape, loadFile: load), 3)
        XCTAssertEqual(TaskSet.previousWithChangeSet(before: 3, tape: tape, loadFile: load), 2)
        XCTAssertNil(TaskSet.previousWithChangeSet(before: 2, tape: tape, loadFile: load))
        XCTAssertEqual(TaskSet.load(checkpoint: 2, loadFile: { _, _ in Data("x".utf8) }), .failure(.unreadable))
    }

    // MARK: - Waves, status, paths

    func testWavesFollowBlocksOnly() {
        let tasks = TaskSet(changeSet: set([
            task("store", "Store"), task("apply", "Apply"), task("menu", "Menu"),
            .addEdge(from: .new("apply"), to: .new("store"), kind: .blocks),
            .addEdge(from: .new("menu"), to: .new("apply"), kind: .blocks),
            .addEdge(from: .new("menu"), to: .new("store"), kind: .parentChild),
        ]), graph: nil)
        XCTAssertEqual(tasks.node("new:store")?.wave, 0)
        XCTAssertEqual(tasks.node("new:apply")?.wave, 1)
        XCTAssertEqual(tasks.node("new:menu")?.wave, 2)
        XCTAssertEqual(tasks.waveCount, 3)
        XCTAssertEqual(tasks.parents("new:menu").map(\.id), ["new:store"])
        XCTAssertEqual(tasks.children("new:store").map(\.id), ["new:menu"])
    }

    func testExistingNamedOnlyByEdgeIsExistingNode() throws {
        let tasks = TaskSet(changeSet: set(chain), graph: graph)
        let existing = try XCTUnwrap(tasks.node("fd-12"))
        XCTAssertEqual(existing.origin, .existing)
        XCTAssertEqual(existing.title, "Settings window")
        XCTAssertNil(existing.opIndex)
        XCTAssertEqual(existing.status, .inProgress)
        XCTAssertEqual(existing.holder, "ana")
        XCTAssertEqual(tasks.node("new:store")?.opIndex, 0)
    }

    func testPlannedStatus() {
        let tasks = TaskSet(changeSet: set([
            task("a", "A"), task("b", "B"),
            .addEdge(from: .new("a"), to: .existing("fd-4"), kind: .blocks),
            .addEdge(from: .new("b"), to: .new("a"), kind: .blocks),
        ]), graph: graph)
        XCTAssertEqual(tasks.node("new:a")?.status, .ready, "its only blocker is closed")
        XCTAssertEqual(tasks.node("new:b")?.status, .blocked)
        XCTAssertEqual(tasks.node("fd-4")?.status, .done)
    }

    func testCriticalPath() {
        let tasks = TaskSet(changeSet: set(chain + [task("side", "Side")]), graph: graph)
        XCTAssertEqual(tasks.criticalPath, ["new:store", "new:apply", "new:menu"])
    }

    func testUpstreamDownstream() {
        let tasks = TaskSet(changeSet: set(chain), graph: graph)
        XCTAssertEqual(tasks.upstream(of: "new:menu"), ["new:apply", "new:store", "fd-12"])
        XCTAssertEqual(tasks.downstream(of: "new:store"), ["new:apply", "new:menu"])
        XCTAssertEqual(tasks.upstream(of: "fd-12"), [])
    }

    private func estimated(_ minutes: Int?) -> ChangeOp {
        .createBead(NewBead(tempId: "t1", title: "T", priority: 2, description: "d", acceptance: "a",
                            labels: [], estimateMinutes: minutes))
    }

    func testANodeCarriesItsPlannedEstimate() {
        let tasks = TaskSet(changeSet: set([estimated(25)]), graph: graph)
        XCTAssertEqual(tasks.node("new:t1")?.estimateMinutes, 25)
        XCTAssertNil(TaskSet(changeSet: set([estimated(nil)]), graph: graph).node("new:t1")?.estimateMinutes)
    }

    func testALiveEstimateWinsOverThePlannedOne() {
        let tasks = TaskSet(changeSet: set([estimated(25)]), graph: graph,
                            live: ["fd-50": BeadSnapshot(id: "fd-50", title: "T", status: "open", estimatedMinutes: 40)],
                            idMap: ["t1": "fd-50"])
        XCTAssertEqual(tasks.node("new:t1")?.estimateMinutes, 40)
        let unestimated = TaskSet(changeSet: set([estimated(25)]), graph: graph,
                                  live: ["fd-50": BeadSnapshot(id: "fd-50", title: "T", status: "open")],
                                  idMap: ["t1": "fd-50"])
        XCTAssertEqual(unestimated.node("new:t1")?.estimateMinutes, 25)
    }

    /// In review an edit's planned estimate is what the card shows, not the one the triage graph
    /// read; once released the live tracker's value is the truth again.
    func testAnEditsPlannedEstimateWinsOverTheGraphsInReview() {
        let estimated = GraphSnapshot(beads: ["fd-9": BeadSnapshot(id: "fd-9", title: "Font", status: "open", estimatedMinutes: 30)])
        let edit = ChangeOp.editBead(id: "fd-9", set: FieldSet(estimateMinutes: 45), pre: open, delivery: nil)
        XCTAssertEqual(TaskSet(changeSet: set([edit]), graph: estimated).node("fd-9")?.estimateMinutes, 45)
        let untouched = ChangeOp.editBead(id: "fd-9", set: FieldSet(title: "Font"), pre: open, delivery: nil)
        XCTAssertEqual(TaskSet(changeSet: set([untouched]), graph: estimated).node("fd-9")?.estimateMinutes, 30,
                       "an edit that leaves the estimate shows the task's own")
        let released = TaskSet(changeSet: set([edit]), graph: estimated,
                               live: ["fd-9": BeadSnapshot(id: "fd-9", title: "Font", status: "open", estimatedMinutes: 60)])
        XCTAssertEqual(released.node("fd-9")?.estimateMinutes, 60, "released, the live value wins")
    }

    func testLiveStatusViaIdMap() {
        let tasks = TaskSet(changeSet: set(chain), graph: graph,
                            live: ["fd-40": BeadSnapshot(id: "fd-40", title: "Store", status: "closed", assignee: "bo"),
                                   "fd-12": BeadSnapshot(id: "fd-12", title: "Settings window", status: "closed")],
                            idMap: ["store": "fd-40", "apply": "fd-41", "menu": "fd-42"])
        XCTAssertEqual(tasks.node("new:store")?.status, .done)
        XCTAssertEqual(tasks.node("new:store")?.holder, "bo")
        XCTAssertEqual(tasks.node("new:apply")?.status, .ready, "its blocker is done")
        XCTAssertEqual(tasks.node("new:menu")?.status, .blocked)
        let working = TaskSet(changeSet: set(chain), graph: graph,
                              live: ["fd-41": BeadSnapshot(id: "fd-41", title: "Apply", status: "in_progress")],
                              idMap: ["apply": "fd-41"])
        XCTAssertEqual(working.node("new:apply")?.status, .inProgress)
        XCTAssertEqual(working.node("new:apply")?.rawStatus, "in_progress")
    }

    func testPartialReleaseMarksNotReleased() {
        let tasks = TaskSet(changeSet: set(chain), graph: graph, applied: [0])
        XCTAssertEqual(tasks.node("new:store")?.status, .blocked, "applied, but waits on fd-12")
        XCTAssertEqual(tasks.node("new:apply")?.status, .notReleased)
        XCTAssertEqual(tasks.node("new:menu")?.status, .notReleased)
    }

    func testABlockerClosedSinceTriageLeavesAnExistingTaskReady() {
        // fd-9 waits on fd-12 (in progress at triage), by an edge only the graph knows.
        let waiting = GraphSnapshot(beads: graph.beads, edges: [DepEdge(dependent: "fd-9", dependency: "fd-12")])
        let ops = [ChangeOp.editBead(id: "fd-9", set: FieldSet(title: "Font"), pre: open, delivery: nil)]
        XCTAssertEqual(TaskSet(changeSet: set(ops), graph: waiting).node("fd-9")?.status, .blocked)
        let live = ["fd-9": BeadSnapshot(id: "fd-9", title: "Font", status: "open"),
                    "fd-12": BeadSnapshot(id: "fd-12", title: "Settings window", status: "closed")]
        XCTAssertEqual(TaskSet(changeSet: set(ops), graph: waiting, live: live).node("fd-9")?.status, .ready)
    }

    /// A dependency added in br after release (an edge the plan never had) holds a created task
    /// back too, whether the task it waits on is in the intake or outside it, deferred or open.
    func testALiveEdgeToAnUnclosedOutsideTaskBlocksACreatedTask() {
        func status(_ gate: String?, edge: Bool = true) -> TaskSet.Status? {
            var apply = BeadSnapshot(id: "fd-41", title: "Apply", status: "open")
            if edge { apply.blockedBy = ["gate-1"] }
            var live = ["fd-40": BeadSnapshot(id: "fd-40", title: "Store", status: "closed"),
                        "fd-12": BeadSnapshot(id: "fd-12", title: "Settings window", status: "closed"),
                        "fd-41": apply]
            if let gate { live["gate-1"] = BeadSnapshot(id: "gate-1", title: "Sign-off", status: gate) }
            return TaskSet(changeSet: set(chain), graph: graph, live: live,
                           idMap: ["store": "fd-40", "apply": "fd-41", "menu": "fd-42"]).node("new:apply")?.status
        }
        XCTAssertEqual(status("deferred"), .blocked)
        XCTAssertEqual(status("open"), .blocked)
        XCTAssertEqual(status("closed"), .ready)
        XCTAssertEqual(status("tombstone"), .ready)
        XCTAssertEqual(status(nil), .ready, "a dependency with no live status is not known to block")
        XCTAssertEqual(status("deferred", edge: false), .ready)
    }

    func testStatusCounts() {
        let tasks = TaskSet(changeSet: set(chain), graph: graph,
                            live: ["fd-40": BeadSnapshot(id: "fd-40", title: "Store", status: "closed"),
                                   "fd-41": BeadSnapshot(id: "fd-41", title: "Apply", status: "in_progress"),
                                   "fd-12": BeadSnapshot(id: "fd-12", title: "Settings window", status: "closed")],
                            idMap: ["store": "fd-40", "apply": "fd-41", "menu": "fd-42"])
        XCTAssertEqual(tasks.statusCounts, [.done: 1, .inProgress: 1, .blocked: 1],
                       "the three released tasks; fd-12, only named by an edge, is not counted")
        let partial = TaskSet(changeSet: set(chain), graph: graph, applied: [0])
        XCTAssertEqual(partial.statusCounts, [.blocked: 1, .notReleased: 2])
    }

    func testAPartialReleaseAppliedTheCreatesWithAnIdMapEntry() {
        let amendments = ReviewAmendments(base: set(chain), patch: nil)
        let partial = TaskSet.review(amendments: amendments, graph: graph, live: [:], idMap: ["store": "fd-40"], partial: true)
        XCTAssertEqual(partial.node("new:store")?.status, .blocked)
        XCTAssertEqual(partial.node("new:apply")?.status, .notReleased)
        let whole = TaskSet.review(amendments: amendments, graph: graph, live: [:], idMap: ["store": "fd-40"])
        XCTAssertEqual(whole.node("new:apply")?.status, .blocked, "a whole release has no unreleased task")
    }

    // MARK: - Review state

    func testDroppedOpsAreGhosts() throws {
        let gone = ChangeOp.createBead(NewBead(tempId: "gone", title: "Gone", description: "d"))
        let tasks = TaskSet(changeSet: set([task("keep", "Keep")]), graph: nil,
                            dropped: .init(ops: [5: gone, 6: .addEdge(from: .new("gone"), to: .new("keep"), kind: .blocks)]))
        let ghost = try XCTUnwrap(tasks.node("new:gone"))
        XCTAssertTrue(ghost.isDropped)
        XCTAssertEqual(ghost.opIndex, 5)
        XCTAssertEqual(ghost.tone, .none)
        XCTAssertEqual(tasks.edges.first?.isDropped, true)
        XCTAssertEqual(tasks.edges.first?.opIndex, 6)
        XCTAssertEqual(tasks.node("new:keep")?.wave, 0, "a dropped edge does not push a wave")
        XCTAssertEqual(tasks.node("new:keep")?.isDropped, false)
    }

    func testStableIndicesDriftHeldAndReviewEdits() throws {
        let tasks = TaskSet(changeSet: set(chain), graph: graph,
                            drift: [7: .drifted(reason: "moved", suggested: nil)],
                            heldOps: [9], reviewEdited: [7: [.title, .priority]],
                            stableIndices: [7, 8, 9, 10, 11, 12])
        let store = try XCTUnwrap(tasks.node("new:store"))
        XCTAssertEqual(store.opIndex, 7)
        XCTAssertEqual(store.drift, .drifted(reason: "moved", suggested: nil))
        XCTAssertEqual(store.reviewEdited, [.title, .priority])
        XCTAssertEqual(store.tone, .none, "tone comes from a diff, not from review marks")
        XCTAssertEqual(tasks.node("new:menu")?.opIndex, 9)
        XCTAssertEqual(tasks.edges.map(\.opIndex), [10, 11, 12])
        XCTAssertEqual(tasks.edges.map(\.isHeld), [false, false, false])
        let held = TaskSet(changeSet: set(chain), graph: graph, heldOps: [11], stableIndices: [7, 8, 9, 10, 11, 12])
        XCTAssertEqual(held.edges.map(\.isHeld), [false, true, false])
    }

    func testDroppedEditNeverTouchesATaskAKeptEdgeNames() throws {
        let edit = ChangeOp.editBead(id: "fd-9", set: FieldSet(title: "New"), pre: open, delivery: nil)
        let tasks = TaskSet(changeSet: set([task("a", "A"), .addEdge(from: .new("a"), to: .existing("fd-9"), kind: .blocks)]),
                            graph: graph, dropped: .init(ops: [9: edit]))
        let node = try XCTUnwrap(tasks.node("fd-9"))
        XCTAssertEqual(node.origin, .existing)
        XCTAssertFalse(node.isDropped)
        XCTAssertNil(node.edits)
        XCTAssertNil(node.opIndex)
        let kept = TaskSet(changeSet: set([.editBead(id: "fd-9", set: FieldSet(title: "Kept"), pre: open, delivery: nil)]),
                           graph: graph, dropped: .init(ops: [9: edit]))
        XCTAssertEqual(kept.node("fd-9")?.edits?.title, "Kept")
        XCTAssertFalse(kept.node("fd-9")?.isDropped ?? true)
    }

    func testDroppedEditNamedOnlyByALaterKeptOpKeepsItsRecord() throws {
        let edit = ChangeOp.editBead(id: "fd-9", set: FieldSet(title: "Dropped"), pre: open, delivery: nil)
        let later = ChangeOp.reopen(id: "fd-9", reason: "again", pre: open)
        let tasks = TaskSet(changeSet: set([later]), graph: graph, dropped: .init(ops: [9: edit]))
        let node = try XCTUnwrap(tasks.node("fd-9"))
        XCTAssertEqual(node.droppedOp, 9)
        XCTAssertNil(node.edits, "the dropped op's fields are not the task's")
        XCTAssertFalse(node.isDropped)
    }

    func testDroppedEditOnADrawnTaskKeepsItsStableIndex() throws {
        let edit = ChangeOp.editBead(id: "fd-9", set: FieldSet(title: "New"), pre: open, delivery: nil)
        let tasks = TaskSet(changeSet: set([task("a", "A"), .addEdge(from: .new("a"), to: .existing("fd-9"), kind: .blocks)]),
                            graph: graph, dropped: .init(ops: [9: edit]))
        XCTAssertEqual(tasks.node("fd-9")?.droppedOp, 9)
        XCTAssertNil(tasks.node("new:a")?.droppedOp)
    }

    func testTaskOnlyDroppedEdgesNameIsAGhost() {
        let edge = ChangeOp.addEdge(from: .new("a"), to: .existing("fd-9"), kind: .blocks)
        let tasks = TaskSet(changeSet: set([]), graph: graph, dropped: .init(ops: [0: task("a", "A"), 1: edge]))
        XCTAssertEqual(tasks.node("fd-9")?.isDropped, true)
        let kept = TaskSet(changeSet: set([.addEdge(from: .new("b"), to: .existing("fd-9"), kind: .blocks), task("b", "B")]),
                           graph: graph, dropped: .init(ops: [5: task("a", "A"), 6: edge]))
        XCTAssertEqual(kept.node("fd-9")?.isDropped, false, "a kept edge names it too")
    }

    func testDroppedFollowUpLeavesItsTargetAGhost() {
        let fu = ChangeOp.followUp(tempId: "fu", of: "fd-9", title: "L", description: "d", pre: open, estimateMinutes: nil)
        let tasks = TaskSet(changeSet: set([]), graph: graph, dropped: .init(ops: [0: fu]))
        XCTAssertEqual(tasks.node("fd-9")?.isDropped, true)
    }

    func testReleasedIDOfACreateComesFromTheIdMap() {
        let live = TaskSet(changeSet: set(chain), graph: graph, live: [:], idMap: ["store": "fd-40"])
        XCTAssertEqual(live.node("new:store")?.releasedID, "fd-40")
        XCTAssertNil(live.node("new:apply")?.releasedID)
        XCTAssertNil(live.node("fd-12")?.releasedID)
        XCTAssertNil(TaskSet(changeSet: set(chain), graph: graph).node("new:store")?.releasedID)
    }

    func testDroppedEditOfAnUnreferencedTaskIsAGhost() {
        let edit = ChangeOp.editBead(id: "fd-9", set: FieldSet(title: "New"), pre: open, delivery: nil)
        let tasks = TaskSet(changeSet: set([task("a", "A")]), graph: graph, dropped: .init(ops: [9: edit]))
        XCTAssertEqual(tasks.node("fd-9")?.isDropped, true)
        XCTAssertEqual(tasks.node("fd-9")?.origin, .edit)
    }

    func testDependencyOutsideTheGraphDoesNotBlock() {
        let ops = set([task("a", "A"), .addEdge(from: .new("a"), to: .existing("fd-99"), kind: .blocks)])
        XCTAssertEqual(TaskSet(changeSet: ops, graph: graph).node("new:a")?.status, .ready)
        XCTAssertEqual(TaskSet(changeSet: ops, graph: nil).node("new:a")?.status, .ready)
        let known = set([task("a", "A"), .addEdge(from: .new("a"), to: .existing("fd-9"), kind: .blocks)])
        XCTAssertEqual(TaskSet(changeSet: known, graph: graph).node("new:a")?.status, .blocked, "fd-9 is open in the graph")
    }

    // MARK: - Sample

    func testSampleIsDeterministicAndAcyclic() {
        let a = TaskSet.sample(nodes: 60, edges: 120, seed: 7)
        let b = TaskSet.sample(nodes: 60, edges: 120, seed: 7)
        XCTAssertEqual(a.changeSet, b.changeSet)
        XCTAssertNotEqual(a.changeSet, TaskSet.sample(nodes: 60, edges: 120, seed: 8).changeSet)
        let tasks = TaskSet(changeSet: a.changeSet, graph: a.graph)
        XCTAssertEqual(tasks.nodes.count, 60)
        let blocks = tasks.edges.filter { $0.kind == .blocks }
        XCTAssertEqual(blocks.count, 120)
        for edge in blocks {
            XCTAssertGreaterThan(tasks.node(edge.from)!.wave, tasks.node(edge.to)!.wave, "acyclic: a task is later than what it needs")
        }
        XCTAssertTrue(tasks.edges.contains { $0.kind == .parentChild })
    }

    // MARK: - Needs

    func testNeedNodesAreFlaggedAndOutsideWavesAndCounts() throws {
        let need = Need(kind: .approval, source: .declared)
        let tasks = TaskSet(changeSet: set([
            task("a", "A"), task("b", "B"),
            .createBead(NewBead(tempId: "k", title: "Sign-off", description: "d", labels: need.labels, need: need)),
            .addEdge(from: .new("a"), to: .new("k"), kind: .blocks),
            .addEdge(from: .new("b"), to: .new("a"), kind: .blocks),
        ]), graph: nil)
        XCTAssertEqual(tasks.node("new:k")?.need, need)
        XCTAssertNil(tasks.node("new:a")?.need)
        XCTAssertEqual(tasks.node("new:a")?.wave, 0, "a need does not push its dependents a wave later")
        XCTAssertEqual(tasks.node("new:b")?.wave, 1)
        XCTAssertEqual(tasks.waveCount, 2)
        XCTAssertEqual(tasks.statusCounts.values.reduce(0, +), 2, "the need is not a ready or blocked task")
        XCTAssertEqual(tasks.swarmNodes(released: false).map(\.id), ["new:a", "new:b"])
        XCTAssertFalse(tasks.criticalPath.contains("new:k"))
    }

    private func needTasks(met: Bool) -> TaskSet {
        var need = Need(kind: .approval, source: .declared)
        if met { need.met = NeedResolution(reason: "ok", at: at) }
        return TaskSet(changeSet: set([
            task("a", "A"),
            .createBead(NewBead(tempId: "k", title: "Sign-off", description: "d", labels: need.labels, need: need)),
            .addEdge(from: .new("a"), to: .new("k"), kind: .blocks),
        ]), graph: nil)
    }

    func testTaskOnUnmetNeedReadsBlockedAndOnMetNeedReady() {
        XCTAssertEqual(needTasks(met: false).node("new:a")?.status, .blocked)
        XCTAssertEqual(needTasks(met: true).node("new:a")?.status, .ready)
    }

    func testExistingNeedBeadParsesFromGraph() {
        let need = Need(kind: .credential, source: .declared, probe: .env("K"))
        let g = GraphSnapshot(beads: [
            "n1": BeadSnapshot(id: "n1", title: "Key", status: "deferred", labels: need.labels,
                               description: NeedBlock.appending(need, to: "p")),
            "n2": BeadSnapshot(id: "n2", title: "Odd", status: "deferred", labels: ["need", "need:infra"], description: "no block"),
        ])
        let tasks = TaskSet(changeSet: set([task("a", "A"),
                                            .addEdge(from: .new("a"), to: .existing("n1"), kind: .blocks),
                                            .addEdge(from: .new("a"), to: .existing("n2"), kind: .blocks)]), graph: g)
        XCTAssertEqual(tasks.node("n1")?.need, need)
        XCTAssertEqual(tasks.node("n2")?.need, Need(kind: .infra, source: .declared))
        XCTAssertEqual(NeedQueue.items(tasks: tasks, live: nil).count, 2)
    }
}
