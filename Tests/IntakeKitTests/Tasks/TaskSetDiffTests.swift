import Foundation
import XCTest
@testable import IntakeKit

final class TaskSetDiffTests: XCTestCase {
    private let at = Date(timeIntervalSince1970: 1_790_000_000)
    private let graph = GraphSnapshot(beads: [
        "fd-9": BeadSnapshot(id: "fd-9", title: "Font at surface init", status: "open"),
        "fd-12": BeadSnapshot(id: "fd-12", title: "Settings window", status: "in_progress"),
    ])

    private func task(_ t: String, _ title: String, description: String = "d", acceptance: String? = "a", priority: Int = 2) -> ChangeOp {
        .createBead(NewBead(tempId: t, title: title, priority: priority, description: description, acceptance: acceptance,
                            labels: ["prefs"], taskKind: "storage"))
    }

    private func plan(_ ops: [ChangeOp], graph: GraphSnapshot? = nil) -> TaskSet {
        TaskSet(changeSet: ChangeSet(graphObservedAt: at, ops: ops), graph: graph ?? self.graph)
    }

    private func entries(_ diff: TaskSetDiff, _ kind: TaskSetDiff.Kind) -> [TaskSetDiff.Entry] { diff.entries.filter { $0.kind == kind } }

    private var oldSet: TaskSet {
        plan([task("keep", "Keep"), task("gone", "Gone"), task("edit", "Edit me", description: "Store the size."),
             .addEdge(from: .new("edit"), to: .new("gone"), kind: .blocks)])
    }

    private var newSet: TaskSet {
        plan([task("keep", "Keep"), task("edit", "Edit me", description: "Store the font size.", priority: 1), task("fresh", "Fresh"),
             .addEdge(from: .new("edit"), to: .new("fresh"), kind: .blocks)])
    }

    // MARK: - Ported from the old card list model tests

    func testAddedRemovedAndChangedTasksWithWhatChanged() {
        let diff = TaskSetDiff(from: oldSet, to: newSet)
        XCTAssertEqual(entries(diff, .added).count, 1)
        XCTAssertEqual(entries(diff, .removed).count, 1)
        XCTAssertEqual(entries(diff, .changed).count, 1)
        XCTAssertEqual(diff.unchangedCount, 1)
        let changed = entries(diff, .changed).first
        XCTAssertEqual(changed?.id, "new:edit")
        XCTAssertEqual(changed?.fields, [
            .init(field: "Priority", old: "P2", new: "P1"),
            .init(field: "Description", old: "Store the size.", new: "Store the font size."),
        ])
        XCTAssertEqual(changed?.links, [.init(relation: "Depends on", added: ["new:fresh"], removed: ["new:gone"])])
        XCTAssertEqual(entries(diff, .removed).first?.title, "Gone", "a removed task keeps what it was")
    }

    func testAChangedEstimateShowsInTheDiff() {
        func estimated(_ minutes: Int?) -> TaskSet {
            plan([.createBead(NewBead(tempId: "t1", title: "One", priority: 2, description: "d", acceptance: "a",
                                      labels: [], estimateMinutes: minutes))])
        }
        let diff = TaskSetDiff(from: estimated(25), to: estimated(40))
        XCTAssertEqual(entries(diff, .changed).first?.fields, [.init(field: "Estimate", old: "25 min", new: "40 min")])
    }

    /// An edit that changes only its estimate is one line, "New estimate", not that and "Estimate"
    /// too, whether or not the task already had an estimate.
    func testAnEditsEstimateChangeIsOneLine() {
        let open = Precondition(status: "open", assignee: nil)
        func edit(_ minutes: Int?) -> ChangeOp {
            .editBead(id: "fd-9", set: FieldSet(title: "Font", estimateMinutes: minutes), pre: open, delivery: nil)
        }
        for graph in [self.graph, GraphSnapshot(beads: ["fd-9": BeadSnapshot(id: "fd-9", title: "Font", status: "open",
                                                                             estimatedMinutes: 30)])] {
            let diff = TaskSetDiff(from: plan([edit(nil)], graph: graph), to: plan([edit(45)], graph: graph))
            XCTAssertEqual(entries(diff, .changed).first?.fields, [.init(field: "New estimate", old: nil, new: "45 min")])
        }
    }

    func testTheFirstGraphIsAllAddedAndExistingTasksAreNeverAddedOrRemoved() {
        let new = plan([task("t1", "One"), .addEdge(from: .new("t1"), to: .existing("fd-12"), kind: .blocks)])
        let first = TaskSetDiff(from: plan([]), to: new)
        XCTAssertEqual(first.entries.map(\.id), ["new:t1"])
        XCTAssertEqual(entries(first, .added).count, 1)
        let dropped = plan([task("t1", "One")])
        let diff = TaskSetDiff(from: new, to: dropped)
        XCTAssertEqual(diff.entries.map(\.kind), [.changed], "only t1, which lost the dependency")
        XCTAssertEqual(diff.entries.first?.links.first?.removed, ["fd-12"])
    }

    func testIdenticalGraphsHaveNoChanges() {
        let a = plan([task("t1", "One"), task("t2", "Two")])
        let diff = TaskSetDiff(from: a, to: a)
        XCTAssertTrue(diff.entries.isEmpty)
        XCTAssertEqual(diff.unchangedCount, 2)
    }

    func testWordDiffMarksOnlyTheWordsThatChanged() {
        XCTAssertEqual(WordDiff.runs("Store the size.", "Store the font size."), [
            .init(text: "Store the ", kind: .same), .init(text: "font ", kind: .added), .init(text: "size.", kind: .same),
        ])
        let runs = WordDiff.runs("a b c", "a x c")
        XCTAssertEqual(runs.filter { $0.kind != .added }.map(\.text).joined(), "a b c", "the old text, back out")
        XCTAssertEqual(runs.filter { $0.kind != .removed }.map(\.text).joined(), "a x c", "the new text, back out")
        XCTAssertEqual(WordDiff.runs("", "new words"), [.init(text: "new words", kind: .added)])
        XCTAssertEqual(WordDiff.runs("old", ""), [.init(text: "old", kind: .removed)])
    }

    // MARK: - Overlay

    func testOverlayTonesAddedChangedRemoved() throws {
        let new = newSet
        let overlaid = TaskSetDiff(from: oldSet, to: new).overlay(new)
        XCTAssertEqual(overlaid.node("new:fresh")?.tone, .added)
        XCTAssertEqual(overlaid.node("new:edit")?.tone, .changed)
        XCTAssertEqual(overlaid.node("new:keep")?.tone, TaskSet.Tone.none)
        let gone = try XCTUnwrap(overlaid.node("new:gone"), "the removed task is appended as a ghost")
        XCTAssertEqual(gone.tone, .removed)
        XCTAssertFalse(gone.isDropped, "isDropped means dropped in review only")
        XCTAssertEqual(gone.title, "Gone")
        XCTAssertEqual(overlaid.nodes.count, new.nodes.count + 1)
        XCTAssertEqual(overlaid.edges, new.edges, "a ghost brings no edges")
        XCTAssertEqual(overlaid.waveCount, new.waveCount, "a ghost does not stretch the waves")
        XCTAssertEqual(new.node("new:edit")?.tone, TaskSet.Tone.none, "overlay returns a copy")
    }

    func testOverlayRevisedTone() {
        let new = newSet
        let overlaid = TaskSetDiff(from: oldSet, to: new).overlay(new, changedTone: .revised)
        XCTAssertEqual(overlaid.node("new:edit")?.tone, .revised)
        XCTAssertEqual(overlaid.node("new:fresh")?.tone, .added)
        XCTAssertEqual(overlaid.node("new:gone")?.tone, .removed)
    }

    func testOverlayMarksAnExistingTaskThatGainedADependencyAsChanged() {
        let old = plan([task("t1", "One"), .addEdge(from: .existing("fd-9"), to: .existing("fd-12"), kind: .blocks)])
        let new = plan([task("t1", "One"), .addEdge(from: .existing("fd-9"), to: .new("t1"), kind: .blocks)])
        let overlaid = TaskSetDiff(from: old, to: new).overlay(new)
        XCTAssertEqual(overlaid.node("fd-9")?.tone, .changed)
        XCTAssertEqual(overlaid.node("new:t1")?.tone, TaskSet.Tone.none)
    }

    func testARemovedTailTaskSitsInTheLastSurvivingWaveAndAddsNoColumn() throws {
        let head: [ChangeOp] = [task("a", "A"), task("b", "B"), .addEdge(from: .new("b"), to: .new("a"), kind: .blocks)]
        let old = plan(head + [task("c", "C"), .addEdge(from: .new("c"), to: .new("b"), kind: .blocks)])
        let new = plan(head)
        XCTAssertEqual(old.node("new:c")?.wave, 2)
        let overlaid = TaskSetDiff(from: old, to: new).overlay(new)
        XCTAssertEqual(overlaid.waveCount, new.waveCount)
        XCTAssertEqual(try XCTUnwrap(overlaid.node("new:c")).wave, new.waveCount - 1)
    }

    func testAnUnchangedExistingTaskIsNotCounted() {
        let a = plan([task("t1", "One"), .addEdge(from: .new("t1"), to: .existing("fd-12"), kind: .blocks)])
        let diff = TaskSetDiff(from: a, to: a)
        XCTAssertEqual(diff.unchangedCount, 1, "t1 only; fd-12 is the graph's")
    }

    func testAChangedKindOfChangeIsAFieldChange() {
        let old = plan([task("t1", "One")])
        let new = plan([.followUp(tempId: "t1", of: "fd-4", title: "One", description: "d", pre: Precondition(status: "closed", assignee: nil), estimateMinutes: nil)])
        let change = TaskSetDiff(from: old, to: new).entries.first?.fields.first { $0.field == "Kind of change" }
        XCTAssertEqual(change, .init(field: "Kind of change", old: "New task", new: "Follow-up on fd-4"))
    }
}
