import XCTest
import IntakeKit
@testable import FlightDeck

private final class NoHeadless: HeadlessRunner, @unchecked Sendable {
    func run(_ command: (executable: String, arguments: [String], unsetEnvironment: [String]),
             cwd: URL) async throws -> (stdout: Data, stderr: String, exitCode: Int32) { (Data(), "", 1) }
}

private final class NoBr: FlywheelProcessRunner, @unchecked Sendable {
    func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) { ("", 127) }
}

/// The review's edits as the inspector and graph make them: each one is a single undo step that
/// puts the whole review state back, and redo takes it forward again.
@MainActor
final class TaskEditActionsTests: XCTestCase {
    private var root: URL!
    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("TaskEditActionsTests-\(UUID())", isDirectory: true)
    }
    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    /// 0 create n1, 1 create n2, 2 n2 depends on n1, 3 create n3 — in review, over a triage graph.
    private func actions() throws -> (TaskEditActions, IntakeService, UndoManager) {
        var i = Intake(projectPath: "/p", intent: "Do things")
        i.state = .review
        i.recommended = .fullPlan
        i.changeSet = ChangeSet(graphObservedAt: Date(timeIntervalSince1970: 1_800_000_000), ops: [
            .createBead(NewBead(tempId: "n1", title: "First", description: "d")),
            .createBead(NewBead(tempId: "n2", title: "Second", description: "d")),
            .addEdge(from: .new("n2"), to: .new("n1"), kind: .blocks),
            .createBead(NewBead(tempId: "n3", title: "Third", description: "d")),
        ])
        let store = IntakeStore(root: root)
        try store.save(i)
        let triage = store.directory(for: i.id).appendingPathComponent("triage", isDirectory: true)
        try FileManager.default.createDirectory(at: triage, withIntermediateDirectories: true)
        try IntakeJSON.encoder.encode(GraphSnapshot(beads: [:])).write(to: triage.appendingPathComponent("graph.json"))
        let service = IntakeService(store: store, headless: NoHeadless(), processRunner: NoBr(),
                                    triageSettings: TriageSettings(agent: .codex, model: "m1", effort: "high"),
                                    inject: { _, _, _, _ in true }, hasSession: { _, _ in false })
        let undo = UndoManager()
        // No run loop turns between edits here: each edit must be its own step without one.
        undo.groupsByEvent = false
        return (TaskEditActions(service: service, intakeID: i.id, undo: undo), service, undo)
    }

    func testUndoRestoresDrop() throws {
        let (edit, service, undo) = try actions()
        XCTAssertEqual(edit.cascadePreview(0), [0, 2], "the task and the dependency naming it")
        edit.drop(0)
        XCTAssertEqual(service.intake(edit.intakeID)?.droppedOps, [0, 2])
        XCTAssertEqual(undo.undoActionName, "Drop Task")
        undo.undo()
        XCTAssertNil(service.intake(edit.intakeID)?.reviewPatch)
        XCTAssertEqual(service.intake(edit.intakeID)?.reviewDrops, [:])
        XCTAssertEqual(undo.redoActionName, "Drop Task")
        undo.redo()
        XCTAssertEqual(service.intake(edit.intakeID)?.droppedOps, [0, 2], "redo drops it again")
        XCTAssertNotNil(service.intake(edit.intakeID)?.reviewDrops[0], "with its record, so Restore still works")
    }

    func testUndoRevertsField() throws {
        let (edit, service, undo) = try actions()
        XCTAssertNil(edit.setField(0, .title, "Renamed"))
        XCTAssertEqual(service.amendments(edit.intakeID)?.editedFields[0], [.title])
        XCTAssertEqual(undo.undoActionName, "Edit Title")
        undo.undo()
        XCTAssertNil(service.intake(edit.intakeID)?.reviewPatch)
        undo.redo()
        XCTAssertEqual(service.amendments(edit.intakeID)?.editedFields[0], [.title])
    }

    func testUndoRemovesAddedEdge() throws {
        let (edit, service, undo) = try actions()
        XCTAssertNil(edit.addEdge(from: "new:n3", to: "new:n1", kind: .blocks))
        XCTAssertEqual(service.intake(edit.intakeID)?.reviewPatch?.add, [.addEdge(from: .new("n3"), to: .new("n1"), kind: .blocks)])
        XCTAssertEqual(undo.undoActionName, "Add Dependency")
        undo.undo()
        XCTAssertNil(service.intake(edit.intakeID)?.reviewPatch)
        undo.redo()
        XCTAssertEqual(service.intake(edit.intakeID)?.reviewPatch?.add.count, 1)
    }

    func testAddEdgeErrorSurfaced() throws {
        let (edit, service, undo) = try actions()
        // n2 already depends on n1; n1 depending on n2 closes the loop.
        let error = edit.addEdge(from: "new:n1", to: "new:n2", kind: .blocks)
        guard case .invalid? = error else { return XCTFail("\(String(describing: error))") }
        XCTAssertFalse(error!.message.isEmpty)
        XCTAssertFalse(undo.canUndo, "a refused edit is no undo step")
        XCTAssertNil(service.intake(edit.intakeID)?.reviewPatch)
    }

    func testConfirmAndRatingUndo() throws {
        let (edit, service, undo) = try actions()
        edit.confirmDrift(1)
        XCTAssertEqual(undo.undoActionName, "Confirm Change")
        undo.undo()
        XCTAssertEqual(service.intake(edit.intakeID)?.confirmedDrift, [])
        edit.setRating(1, .invalidating)
        XCTAssertEqual(undo.undoActionName, "Set Rating")
        undo.undo()
        XCTAssertEqual(service.intake(edit.intakeID)?.ratingOverrides, [:])
    }

    func testUndoPutsBackARemovedEdge() throws {
        let (edit, service, undo) = try actions()
        edit.removeEdge(2)
        XCTAssertEqual(undo.undoActionName, "Remove Dependency")
        XCTAssertEqual(service.intake(edit.intakeID)?.droppedOps, [2])
        undo.undo()
        XCTAssertNil(service.intake(edit.intakeID)?.reviewPatch)
    }

    func testOutsideReviewNothingIsRegistered() throws {
        let (edit, service, undo) = try actions()
        var i = service.intake(edit.intakeID)!
        i.state = .released
        try IntakeStore(root: root).save(i)
        let reloaded = IntakeService(store: IntakeStore(root: root), headless: NoHeadless(), processRunner: NoBr(),
                                     triageSettings: TriageSettings(agent: .codex, model: "m1", effort: "high"),
                                     inject: { _, _, _, _ in true }, hasSession: { _, _ in false })
        let released = TaskEditActions(service: reloaded, intakeID: edit.intakeID, undo: undo)
        released.drop(0)
        XCTAssertFalse(undo.canUndo)
        XCTAssertNil(reloaded.intake(edit.intakeID)?.reviewPatch)
    }

    func testDropPreviewListsTheCascadeInWords() throws {
        let (edit, _, _) = try actions()
        let preview = edit.dropPreview(0)
        XCTAssertEqual(preview.dependencies, ["Second waits on First"])
        XCTAssertEqual(preview.followUps, [])
        XCTAssertEqual(TaskInspector.cascadeLine(dependencies: preview.dependencies.count, followUps: preview.followUps.count),
                       "Also drops 1 dependency")
    }

    /// Restoring a task, then undoing that, drops it again — with its record, so it restores again.
    func testUndoOfRestoreDropsAgain() throws {
        let (edit, service, undo) = try actions()
        edit.drop(0)
        edit.restore(0)
        XCTAssertNil(service.intake(edit.intakeID)?.reviewPatch)
        XCTAssertEqual(undo.undoActionName, "Restore Task")
        undo.undo()
        XCTAssertEqual(service.intake(edit.intakeID)?.droppedOps, [0, 2])
        XCTAssertNotNil(service.intake(edit.intakeID)?.reviewDrops[0])
    }

    /// The inspector's "−" removes only real edges: the implied link of a follow-up is no edge op.
    func testEdgeOpIsOnlyForEdges() throws {
        let (edit, service, _) = try actions()
        let set = TaskSet.review(amendments: try XCTUnwrap(service.amendments(edit.intakeID)), graph: nil)
        var edge = try XCTUnwrap(set.edges.first)
        XCTAssertEqual(edit.edgeOp(edge), 2)
        edge.opIndex = 0
        XCTAssertNil(edit.edgeOp(edge), "op 0 creates a task")
    }

    /// G1: an edge removed on its own is a ghost with Restore, which puts it back as one step.
    func testRestoreEdgeBringsBackARemovedEdge() throws {
        let (edit, service, undo) = try actions()
        edit.removeEdge(2)
        let set = TaskSet.review(amendments: try XCTUnwrap(service.amendments(edit.intakeID)), graph: nil)
        let ghost = try XCTUnwrap(set.edges.first { $0.isDropped })
        XCTAssertEqual(edit.restorableEdge(ghost, in: set), 2)
        edit.restoreEdge(2)
        XCTAssertNil(service.intake(edit.intakeID)?.reviewPatch)
        XCTAssertEqual(undo.undoActionName, "Restore Dependency")
    }

    /// An edge a task's drop took is not restorable on its own: it names the dropped task.
    func testAnEdgeDroppedWithItsTaskIsNotRestorableAlone() throws {
        let (edit, service, _) = try actions()
        edit.drop(0)
        let set = TaskSet.review(amendments: try XCTUnwrap(service.amendments(edit.intakeID)), graph: nil)
        let ghost = try XCTUnwrap(set.edges.first { $0.isDropped })
        XCTAssertNil(edit.restorableEdge(ghost, in: set))
    }

    /// m3: blocks edges are dependencies, others links.
    func testDropPreviewSplitsDependenciesFromLinks() throws {
        let (edit, _, _) = try actions()
        XCTAssertNil(edit.addEdge(from: "new:n3", to: "new:n1", kind: .related))
        let preview = edit.dropPreview(0)
        XCTAssertEqual(preview.dependencies.count, 1)
        XCTAssertEqual(preview.links.count, 1)
    }

    /// I4: once the intake leaves review its steps go from the menu, and no other target's do.
    func testForgetUndoRemovesOnlyThisIntakesSteps() throws {
        let (edit, service, undo) = try actions()
        final class Other { var undone = false }
        let other = Other()
        undo.beginUndoGrouping()
        undo.registerUndo(withTarget: other) { $0.undone = true }
        undo.endUndoGrouping()
        edit.drop(0)
        TaskEditActions.forgetUndo(edit.intakeID, in: undo)
        while undo.canUndo { undo.undo() }
        XCTAssertTrue(other.undone, "the other target's step stays")
        XCTAssertEqual(service.intake(edit.intakeID)?.droppedOps, [0, 2], "the forgotten drop is not undone")
    }
}
