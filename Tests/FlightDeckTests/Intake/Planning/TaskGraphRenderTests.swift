import AppKit
import IntakeKit
import SwiftUI
import XCTest
@testable import FlightDeck

/// The plan area's Task Graph and Task Changes tabs, for design review — skipped unless
/// `FD_PLANNING_RENDER_DIR` names an output directory. Pictures, not assertions.
@MainActor
final class TaskGraphRenderTests: XCTestCase {
    private let pre = Precondition(status: "open", assignee: nil)
    private let graph = GraphSnapshot(beads: [
        "fd-12": BeadSnapshot(id: "fd-12", title: "Settings window", status: "in_progress"),
        "fd-9": BeadSnapshot(id: "fd-9", title: "Font at surface init", status: "open"),
    ])

    private func task(_ t: String, _ title: String, _ description: String, _ acceptance: String, priority: Int = 2) -> ChangeOp {
        .createBead(NewBead(tempId: t, title: title, priority: priority, description: description, acceptance: acceptance,
                            labels: ["prefs"], taskKind: "storage"))
    }

    private var before: ChangeSet {
        ChangeSet(graphObservedAt: Date(timeIntervalSince1970: 0), ops: [
            task("store", "Store font size per project",
                 "Persist the chosen font size in the project's settings file so it survives a relaunch.",
                 "Unit: the size round-trips through the settings file. End-to-end: relaunch keeps it."),
            task("apply", "Apply the project's font size to new tabs",
                 "When a tab opens in a project, read its font size and hand it to the terminal surface.",
                 "Unit: a new tab gets the project's size."),
            task("menu", "Font size menu items", "Bigger, Smaller and Reset in the View menu.", "UI: each item changes the size."),
            .addEdge(from: .new("apply"), to: .new("store"), kind: .blocks),
            .addEdge(from: .new("store"), to: .existing("fd-12"), kind: .blocks),
            .addEdge(from: .new("menu"), to: .new("apply"), kind: .blocks),
        ])
    }

    private var after: ChangeSet {
        ChangeSet(graphObservedAt: Date(timeIntervalSince1970: 0), ops: [
            task("store", "Store font size per project",
                 "Persist the chosen font size in the project's own settings file so it survives a relaunch and a sync.",
                 "Unit: the size round-trips through the settings file. End-to-end: relaunch keeps it.", priority: 1),
            task("apply", "Apply the project's font size to new tabs",
                 "When a tab opens in a project, read its font size and hand it to the terminal surface.",
                 "Unit: a new tab gets the project's size."),
            task("migrate", "Migrate the global font size", "Copy the old global setting into every project once.",
                 "Unit: a project with no size gets the global one."),
            .addEdge(from: .new("apply"), to: .new("store"), kind: .blocks),
            .addEdge(from: .new("store"), to: .existing("fd-12"), kind: .blocks),
            .addEdge(from: .new("apply"), to: .new("migrate"), kind: .blocks),
            .editBead(id: "fd-9", set: FieldSet(title: "Resolve font at surface init", priority: 1), pre: pre, delivery: nil),
        ])
    }

    func testRenderTaskGraphAndTaskChanges() throws {
        guard let dir = ProcessInfo.processInfo.environment["FD_PLANNING_RENDER_DIR"] else {
            throw XCTSkip("set FD_PLANNING_RENDER_DIR to render the planning PNGs")
        }
        let out = URL(fileURLWithPath: dir)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let old = TaskSet(changeSet: before, graph: graph), new = TaskSet(changeSet: after, graph: graph)
        let diff = TaskSetDiff(from: old, to: new)
        for (appearance, suffix) in [(NSAppearance.Name.darkAqua, "dark"), (.aqua, "light")] {
            try PlanningRender.write(TaskViews(set: new, mode: .graph, focus: TaskFocusModel()).background(Color(nsColor: .windowBackgroundColor)),
                                     size: NSSize(width: 1000, height: 620),
                                     to: out.appendingPathComponent("task-graph-\(suffix).png"), appearance: appearance)
            try PlanningRender.write(TaskViews(set: diff.overlay(new), diff: diff, previous: old, mode: .outline, modes: [.graph, .outline],
                                      focus: TaskFocusModel())
                                        .background(Color(nsColor: .windowBackgroundColor)),
                                     size: NSSize(width: 900, height: 700),
                                     to: out.appendingPathComponent("task-changes-\(suffix).png"), appearance: appearance)
        }
    }

    func testInspectorRenders() throws {
        guard let dir = ProcessInfo.processInfo.environment["FD_PLANNING_RENDER_DIR"] else {
            throw XCTSkip("set FD_PLANNING_RENDER_DIR to render the planning PNGs")
        }
        let out = URL(fileURLWithPath: dir)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let old = TaskSet(changeSet: before, graph: graph), new = TaskSet(changeSet: after, graph: graph)
        let entries = TaskSetDiff(from: old, to: new).entries
        let cases: [(String, String?, TaskSetDiff.Entry?)] = [
            ("task", "new:apply", entries.first { $0.id == "new:apply" }),
            ("changed", "new:store", entries.first { $0.id == "new:store" }),
            ("edit", "fd-9", entries.first { $0.id == "fd-9" }),
            ("none", nil, nil),
        ]
        for (appearance, suffix) in [(NSAppearance.Name.darkAqua, "dark"), (.aqua, "light")] {
            for (name, id, entry) in cases {
                try PlanningRender.write(
                    ScrollView { TaskInspector(set: new, id: id, diff: entry, previous: old, onSelect: { _ in }).padding(16) }
                        .background(Color(nsColor: .windowBackgroundColor)),
                    size: NSSize(width: 340, height: 520),
                    to: out.appendingPathComponent("task-inspector-\(name)-\(suffix).png"), appearance: appearance)
            }
        }
    }

    // MARK: - Graph canvas

    private struct CanvasHost: View {
        let set: TaskSet
        let showRelated: Bool
        @State var state: TaskViewState
        init(set: TaskSet, state: TaskViewState, showRelated: Bool = true) {
            self.set = set
            self.showRelated = showRelated
            _state = State(initialValue: state)
        }
        var body: some View {
            let layout = TaskGraphLayout.make(set, showRelated: state.showRelated, showDropped: state.showDropped)
            TaskGraphCanvas(set: set, layout: layout, state: $state)
        }
    }

    private func renderGraph(_ set: TaskSet, state: TaskViewState, size: NSSize, name: String) throws {
        guard let dir = ProcessInfo.processInfo.environment["FD_PLANNING_RENDER_DIR"] else {
            throw XCTSkip("set FD_PLANNING_RENDER_DIR to render the planning PNGs")
        }
        let out = URL(fileURLWithPath: dir)
        for (appearance, suffix) in [(NSAppearance.Name.darkAqua, "dark"), (.aqua, "light")] {
            try PlanningRender.write(CanvasHost(set: set, state: state), size: size,
                                     to: out.appendingPathComponent("\(name)-\(suffix).png"), appearance: appearance)
        }
    }

    /// A plan with every edge kind, a held edge, an edit, a reopen, a follow-up and a dropped task.
    private var kitchenSink: TaskSet {
        let changes = ChangeSet(graphObservedAt: Date(timeIntervalSince1970: 0), ops: [
            task("store", "Store font size per project", "Persist it.", "Round-trips."),
            task("apply", "Apply the project's font size to new tabs", "Hand it to the surface.", "A new tab gets it."),
            task("menu", "Font size menu items", "View menu.", "Each item works."),
            task("migrate", "Migrate the global font size", "Copy once.", "Projects get it."),
            task("polish", "Polish the settings pane", "Spacing.", "Looks right."),
            .followUp(tempId: "fu", of: "fd-12", title: "Follow up on the settings window", description: "Later.", pre: pre),
            .editBead(id: "fd-9", set: FieldSet(title: "Resolve font at surface init"), pre: pre, delivery: nil),
            .reopen(id: "fd-3", reason: "Regressed", pre: pre),
            .addEdge(from: .new("apply"), to: .new("store"), kind: .blocks),
            .addEdge(from: .new("store"), to: .existing("fd-12"), kind: .blocks),
            .addEdge(from: .new("menu"), to: .new("apply"), kind: .blocks),
            .addEdge(from: .new("migrate"), to: .new("store"), kind: .blocks),
            .addEdge(from: .new("menu"), to: .new("store"), kind: .blocks),
            .addEdge(from: .new("polish"), to: .new("menu"), kind: .parentChild),
            .addEdge(from: .new("polish"), to: .existing("fd-9"), kind: .related),
            .addEdge(from: .new("migrate"), to: .existing("fd-9"), kind: .blocks),
        ])
        let live = GraphSnapshot(beads: [
            "fd-12": BeadSnapshot(id: "fd-12", title: "Settings window", status: "in_progress"),
            "fd-9": BeadSnapshot(id: "fd-9", title: "Font at surface init", status: "open"),
            "fd-3": BeadSnapshot(id: "fd-3", title: "Tab restore", status: "closed"),
        ])
        var set = TaskSet(changeSet: changes, graph: live, heldOps: [10])
        if let i = set.nodes.firstIndex(where: { $0.id == "new:migrate" }) { set.nodes[i].tone = .added }
        if let i = set.nodes.firstIndex(where: { $0.id == "new:polish" }) { set.nodes[i].tone = .removed }
        if let i = set.nodes.firstIndex(where: { $0.id == "new:menu" }) { set.nodes[i].tone = .revised }
        if let i = set.nodes.firstIndex(where: { $0.id == "new:apply" }) { set.nodes[i].isDropped = true }
        return set
    }

    func testGraphRendersWavesAndEdgeKinds() throws {
        var state = TaskViewState(mode: .graph, selection: ["new:store"], focus: "new:store")
        state.showRelated = true
        state.showDropped = true
        try renderGraph(kitchenSink, state: state, size: NSSize(width: 1100, height: 560), name: "graph-kinds")
    }

    func testGraphFocusMode() throws {
        var state = TaskViewState(mode: .graph, selection: ["new:apply"], focus: "new:apply")
        state.showRelated = true
        try renderGraph(kitchenSink, state: state, size: NSSize(width: 1100, height: 560), name: "graph-focus")
    }

    func testGraph150Nodes() throws {
        let sample = TaskSet.sample(nodes: 150, edges: 300, seed: 7)
        let set = TaskSet(changeSet: sample.changeSet, graph: sample.graph)
        try renderGraph(set, state: TaskViewState(mode: .graph), size: NSSize(width: 1400, height: 900), name: "graph-150")
    }

    func testGraphEmptyAndSingle() throws {
        let empty = TaskSet(changeSet: ChangeSet(graphObservedAt: Date(timeIntervalSince1970: 0), ops: []), graph: nil)
        try renderGraph(empty, state: TaskViewState(mode: .graph), size: NSSize(width: 600, height: 360), name: "graph-empty")
        let single = TaskSet(changeSet: ChangeSet(graphObservedAt: Date(timeIntervalSince1970: 0),
                                                  ops: [task("only", "The only task", "Alone.", "Done.")]), graph: nil)
        try renderGraph(single, state: TaskViewState(mode: .graph), size: NSSize(width: 600, height: 360), name: "graph-single")
    }

    // MARK: - Board and outline

    private struct ListHost: View {
        let set: TaskSet
        let outline: Bool
        @State var state: TaskViewState
        init(set: TaskSet, state: TaskViewState, outline: Bool) {
            self.set = set
            self.outline = outline
            _state = State(initialValue: state)
        }
        var body: some View {
            if outline { TaskOutlineView(set: set, state: $state) } else { TaskBoardView(set: set, state: $state) }
        }
    }

    private func renderList(_ set: TaskSet, state: TaskViewState, outline: Bool, size: NSSize, name: String) throws {
        guard let dir = ProcessInfo.processInfo.environment["FD_PLANNING_RENDER_DIR"] else {
            throw XCTSkip("set FD_PLANNING_RENDER_DIR to render the planning PNGs")
        }
        let out = URL(fileURLWithPath: dir)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for (appearance, suffix) in [(NSAppearance.Name.darkAqua, "dark"), (.aqua, "light")] {
            try PlanningRender.write(ListHost(set: set, state: state, outline: outline), size: size,
                                     to: out.appendingPathComponent("\(name)-\(suffix).png"), appearance: appearance)
        }
    }

    func testBoardRenders() throws {
        var state = TaskViewState(mode: .board, selection: ["new:store"], focus: "new:store")
        state.showDropped = true
        try renderList(kitchenSink, state: state, outline: false, size: NSSize(width: 1100, height: 520), name: "task-board")
        let sample = TaskSet.sample(nodes: 150, edges: 300, seed: 7)
        let big = TaskSet(changeSet: sample.changeSet, graph: sample.graph)
        try renderList(big, state: TaskViewState(mode: .board), outline: false, size: NSSize(width: 1400, height: 800), name: "task-board-150")
    }

    /// An epic with two children, one of which has a grandchild, and a standalone task.
    private var tree: TaskSet {
        let changes = ChangeSet(graphObservedAt: Date(timeIntervalSince1970: 0), ops: [
            task("epic", "Per-project font size", "The whole feature.", "Shipped."),
            task("store", "Store font size per project", "Persist it.", "Round-trips."),
            task("ui", "Font size controls", "View menu and pane.", "Each works."),
            task("menu", "Font size menu items", "View menu.", "Each item works."),
            task("solo", "Document the setting", "Docs.", "Written."),
            .addEdge(from: .new("store"), to: .new("epic"), kind: .parentChild),
            .addEdge(from: .new("ui"), to: .new("epic"), kind: .parentChild),
            .addEdge(from: .new("menu"), to: .new("ui"), kind: .parentChild),
            .addEdge(from: .new("menu"), to: .new("store"), kind: .blocks),
        ])
        return TaskSet(changeSet: changes, graph: nil)
    }

    func testOutlineRenders() throws {
        var state = TaskViewState(mode: .outline, selection: ["new:menu"], focus: "new:menu")
        state.showDropped = true
        try renderList(kitchenSink, state: state, outline: true, size: NSSize(width: 1100, height: 460), name: "task-outline")
        try renderList(tree, state: state, outline: true, size: NSSize(width: 1100, height: 360), name: "task-outline-tree")
        state.collapsed = ["new:epic"]
        try renderList(tree, state: state, outline: true, size: NSSize(width: 1100, height: 360), name: "task-outline-collapsed")
    }
}
