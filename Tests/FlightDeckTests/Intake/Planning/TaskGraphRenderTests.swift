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

    /// The detail pane from review on (spec §7.1): the Tasks | Plan toggle over the task views,
    /// the review bar under them — closed, then with its details open on a drifted edit — the
    /// Plan side, and the released bar. Driven through a real `IntakeService` over files on disk,
    /// with the triage graph where `finishShaping` writes it; the drift read is handed in, as
    /// `reviewModel`'s `br` hop never lands inside an offscreen render.
    func testReviewTakeoverRenders() throws {
        guard let dir = ProcessInfo.processInfo.environment["FD_PLANNING_RENDER_DIR"] else {
            throw XCTSkip("set FD_PLANNING_RENDER_DIR to render the planning PNGs")
        }
        let out = URL(fileURLWithPath: dir)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("TaskGraphRenderTests-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = IntakeStore(root: root)

        func intake(_ state: IntakeState, _ configure: (inout Intake) -> Void = { _ in }) throws -> Intake {
            var i = Intake(projectPath: "/tmp/project", intent: "Remember the terminal font size per project",
                           createdAt: Date().addingTimeInterval(-3600))
            i.state = state
            i.chosenPreset = .featurePlan
            i.changeSet = after
            configure(&i)
            try store.save(i)
            let triage = store.directory(for: i.id).appendingPathComponent("triage", isDirectory: true)
            try FileManager.default.createDirectory(at: triage, withIntermediateDirectories: true)
            try IntakeJSON.encoder.encode(graph).write(to: triage.appendingPathComponent("graph.json"))
            return i
        }
        let review = try intake(.review)
        let planSide = try intake(.review)
        let released = try intake(.released) {
            $0.release = ReleaseRecord(releasedAt: Date(), appliedSteps: 7, idMap: ["store": "fd-20", "apply": "fd-21", "migrate": "fd-22"],
                                       warnings: ["BlueFalcon was not told that fd-12 changed: the comment on the task failed (exit 1): database is locked"])
        }
        let service = IntakeService(store: store, triageSettings: TriageSettings(agent: .codex, model: "gpt-6-sol", effort: "high"),
                                    availableModels: .defaults, inject: { _, _, _, _ in true }, hasSession: { _, _ in false })
        let titled = try intake(.released) {
            $0.title = "Per-Project Terminal Font Size"
            $0.exchanges = [TriageExchange(questions: ["Per project or per tab?", "Should a new tab inherit it?"],
                                           answers: ["Per project.", "Yes."])]
            $0.release = ReleaseRecord(releasedAt: Date(), appliedSteps: 7, idMap: ["store": "fd-20", "apply": "fd-21", "migrate": "fd-22"],
                                       warnings: [])
        }
        let rig = SwarmRig()
        var paused = SwarmRecord(id: UUID(), project: titled.projectPath, cap: 3, poolCaps: [:],
                                 filter: .intake(id: titled.id, tasks: ["fd-20", "fd-21", "fd-22"]), state: .paused,
                                 agents: [rig.agent("CopperDuck", state: .working, task: "fd-21")], createdAt: Date())
        paused.banner = "Paused: 3 launches in a row failed for claude|opus||pool-1 — Agent Mail start-session failed (exit 1)"
        rig.store.save([paused])
        let swarm = SwarmService(store: rig.store, backend: rig.backend, launcher: rig.launcher, spawner: nil, host: rig.host,
                                 registry: RoutingCapabilityRegistry([]), clock: nil, now: { Date() })
        service.setPaneTab(.plan, for: planSide.id)

        // fd-9 was claimed since triage: its edit (op 6) is drifted and blocks Release.
        let live = Precondition(status: "in_progress", assignee: "BlueFalcon")
        func read(_ i: Intake) -> ReleaseReview {
            var r = ReleaseReview(intake: i, drift: [6: .drifted(reason: "BlueFalcon started it since triage", suggested: .scopeChange)],
                                  summary: "", canRelease: false)
            r.livePre = [6: live]
            r.titles = graph.beads.mapValues(\.title)
            return r
        }
        // What the watcher would have read: one task claimed, one done, one still waiting.
        let liveStatus = [
            "fd-20": BeadSnapshot(id: "fd-20", title: "Store", status: "closed", assignee: "BlueFalcon"),
            "fd-21": BeadSnapshot(id: "fd-21", title: "Apply", status: "in_progress", assignee: "GreenOtter"),
            "fd-22": BeadSnapshot(id: "fd-22", title: "Migrate", status: "open"),
        ]
        let size = NSSize(width: 1200, height: 780)
        for (appearance, suffix) in [(NSAppearance.Name.darkAqua, "dark"), (.aqua, "light")] {
            try PlanningRender.write(IntakeDetailView(service: service, intake: review, review: read(review)), size: size,
                                     to: out.appendingPathComponent("review-takeover-\(suffix).png"), appearance: appearance)
            try PlanningRender.write(IntakeDetailView(service: service, intake: review, review: read(review), reviewExpanded: true),
                                     size: size, to: out.appendingPathComponent("review-takeover-details-\(suffix).png"),
                                     appearance: appearance)
            try PlanningRender.write(IntakeDetailView(service: service, intake: planSide, review: read(planSide)), size: size,
                                     to: out.appendingPathComponent("review-takeover-plan-\(suffix).png"), appearance: appearance)
            try PlanningRender.write(IntakeDetailView(service: service, intake: released, onRunTasks: { _ in }, liveTasks: liveStatus), size: size,
                                     to: out.appendingPathComponent("review-takeover-released-\(suffix).png"), appearance: appearance)
            // The header: a model's title, the Triage link, and the project's paused swarm with
            // what went wrong; then the same with the request and the questions opened.
            try PlanningRender.write(IntakeDetailView(service: service, intake: titled, onRunTasks: { _ in }, swarm: swarm,
                                                      liveTasks: liveStatus), size: size,
                                     to: out.appendingPathComponent("released-header-swarm-\(suffix).png"), appearance: appearance)
            try PlanningRender.write(IntakeDetailView(service: service, intake: titled, onRunTasks: { _ in }, swarm: swarm,
                                                      expandedRounds: [0], requestExpanded: true, liveTasks: liveStatus), size: size,
                                     to: out.appendingPathComponent("released-header-open-\(suffix).png"), appearance: appearance)
            // A re-read that failed over an earlier one: the bar keeps the read and says so.
            try PlanningRender.write(ReviewBar(service: service, intake: review, review: read(review), loadFailed: true)
                                        .frame(maxHeight: .infinity, alignment: .bottom),
                                     size: NSSize(width: 1200, height: 120),
                                     to: out.appendingPathComponent("review-bar-stale-\(suffix).png"), appearance: appearance)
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

    /// The inspector in review: a new task with two fields edited, fd-9's edit drifted and in
    /// progress (Confirm, Drop, the holder and rating), a dropped task with Restore; the drop
    /// popover's cascade; and the graph's handles with a selected edge.
    func testInspectorEditing() throws {
        guard let dir = ProcessInfo.processInfo.environment["FD_PLANNING_RENDER_DIR"] else {
            throw XCTSkip("set FD_PLANNING_RENDER_DIR to render the planning PNGs")
        }
        let out = URL(fileURLWithPath: dir)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("TaskGraphRenderTests-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = IntakeStore(root: root)
        var i = Intake(projectPath: "/tmp/project", intent: "Remember the terminal font size per project")
        i.state = .review
        i.chosenPreset = .featurePlan
        i.changeSet = after
        try store.save(i)
        let triage = store.directory(for: i.id).appendingPathComponent("triage", isDirectory: true)
        try FileManager.default.createDirectory(at: triage, withIntermediateDirectories: true)
        try IntakeJSON.encoder.encode(graph).write(to: triage.appendingPathComponent("graph.json"))
        let service = IntakeService(store: store, triageSettings: TriageSettings(agent: .codex, model: "gpt-6-sol", effort: "high"),
                                    availableModels: .defaults, inject: { _, _, _, _ in true }, hasSession: { _, _ in false })
        var review = ReleaseReview(intake: i, drift: [6: .drifted(reason: "BlueFalcon started it since triage", suggested: .scopeChange)],
                                   summary: "", canRelease: false)
        review.livePre = [6: Precondition(status: "in_progress", assignee: "BlueFalcon")]
        review.titles = graph.beads.mapValues(\.title)
        let edit = TaskEditActions(service: service, intakeID: i.id, undo: nil, review: review)
        XCTAssertNil(edit.setField(0, .title, "Store the font size per project"))
        XCTAssertNil(edit.setField(0, .description, "Persist the chosen size in the project's **own** settings file, so it survives a relaunch."))
        edit.drop(2)
        // apply's dependency on store removed on its own (a ghost with Restore); apply's on
        // migrate went with migrate's drop (a ghost without).
        edit.removeEdge(3)
        let set = TaskSet.review(amendments: try XCTUnwrap(service.amendments(i.id)), graph: graph, drift: review.drift)
        var state = TaskViewState(mode: .graph)
        state.showDropped = true
        state.selectedEdge = set.edges.first { $0.from == "new:store" && $0.to == "fd-12" }
        for (appearance, suffix) in [(NSAppearance.Name.darkAqua, "dark"), (.aqua, "light")] {
            for (name, id) in [("new", "new:store"), ("drifted", "fd-9"), ("dropped", "new:migrate"), ("ghost-links", "new:apply")] {
                try PlanningRender.write(
                    ScrollView { TaskInspector(set: set, id: id, editing: edit, onSelect: { _ in }).padding(16) }
                        .background(Color(nsColor: .windowBackgroundColor)),
                    size: NSSize(width: 360, height: 900),
                    to: out.appendingPathComponent("task-inspector-editing-\(name)-\(suffix).png"), appearance: appearance)
            }
            try PlanningRender.write(
                TaskDropConfirmation(editing: edit, node: try XCTUnwrap(set.node("new:store"))) {}
                    .background(Color(nsColor: .windowBackgroundColor)),
                size: NSSize(width: 300, height: 220),
                to: out.appendingPathComponent("task-drop-confirmation-\(suffix).png"), appearance: appearance)
            try PlanningRender.write(CanvasHost(set: set, state: state, editing: edit), size: NSSize(width: 1000, height: 520),
                                     to: out.appendingPathComponent("task-graph-review-handles-\(suffix).png"), appearance: appearance)
        }
    }

    /// Send Back (spec §7.5): the sheet empty, and opened from a drifted task with its note and a
    /// refusal; the review bar with two tasks selected; the drifted inspector's Send Back…; and the
    /// graph after a Revise round, its changes marked revised.
    func testSendBackRenders() throws {
        guard let dir = ProcessInfo.processInfo.environment["FD_PLANNING_RENDER_DIR"] else {
            throw XCTSkip("set FD_PLANNING_RENDER_DIR to render the planning PNGs")
        }
        let out = URL(fileURLWithPath: dir)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("TaskGraphRenderTests-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = IntakeStore(root: root)
        var i = Intake(projectPath: "/tmp/project", intent: "Remember the terminal font size per project")
        i.state = .review
        i.chosenPreset = .featurePlan
        i.roundConfig = PresetExpansion.config(for: .featurePlan, available: .defaults)
        i.changeSet = after
        try store.save(i)
        let triage = store.directory(for: i.id).appendingPathComponent("triage", isDirectory: true)
        try FileManager.default.createDirectory(at: triage, withIntermediateDirectories: true)
        try IntakeJSON.encoder.encode(graph).write(to: triage.appendingPathComponent("graph.json"))
        let service = IntakeService(store: store, triageSettings: TriageSettings(agent: .codex, model: "gpt-6-sol", effort: "high"),
                                    availableModels: .defaults, inject: { _, _, _, _ in true }, hasSession: { _, _ in false })
        var review = ReleaseReview(intake: i, drift: [6: .drifted(reason: "BlueFalcon started it since triage", suggested: .scopeChange)],
                                   summary: "", canRelease: false)
        review.livePre = [6: Precondition(status: "in_progress", assignee: "BlueFalcon")]
        review.titles = graph.beads.mapValues(\.title)
        let set = TaskSet.review(amendments: try XCTUnwrap(service.amendments(i.id)), graph: graph, drift: review.drift)
        let edit = TaskEditActions(service: service, intakeID: i.id, undo: nil, review: review)
        let focus = TaskFocusModel()
        focus.show(set, editable: true)
        focus.select(["new:store", "new:migrate"])
        let revised = IntakeService.markingRevised(set, by: TaskSetDiff(from: TaskSet(changeSet: before, graph: graph), to: set))
        let drifted = TaskInspector.sendBackNote(reason: "BlueFalcon started it since triage", suggested: .scopeChange)
        for (appearance, suffix) in [(NSAppearance.Name.darkAqua, "dark"), (.aqua, "light")] {
            try PlanningRender.write(
                SendBackSheet(titles: ["Store font size per project", "Migrate the global font size"], onSend: { _ in nil }, onCancel: {})
                    .background(Color(nsColor: .windowBackgroundColor)),
                size: NSSize(width: 440, height: 360), to: out.appendingPathComponent("send-back-sheet-\(suffix).png"),
                appearance: appearance)
            try PlanningRender.write(
                SendBackSheet(titles: ["Resolve font at surface init"], note: drifted,
                              refusal: "send-back 1 is already on the tape; a new one must be numbered 2",
                              onSend: { _ in nil }, onCancel: {})
                    .background(Color(nsColor: .windowBackgroundColor)),
                size: NSSize(width: 440, height: 380), to: out.appendingPathComponent("send-back-sheet-drift-\(suffix).png"),
                appearance: appearance)
            try PlanningRender.write(ReviewBar(service: service, intake: i, review: review, tasks: focus)
                                        .frame(maxHeight: .infinity, alignment: .bottom),
                                     size: NSSize(width: 1200, height: 80),
                                     to: out.appendingPathComponent("review-bar-send-back-\(suffix).png"), appearance: appearance)
            for (name, id) in [("new", "new:store"), ("drifted", "fd-9")] {
                try PlanningRender.write(
                    ScrollView { TaskInspector(set: set, id: id, editing: edit, onSelect: { _ in }, onSendBack: { _, _ in }).padding(16) }
                        .background(Color(nsColor: .windowBackgroundColor)),
                    size: NSSize(width: 360, height: 700),
                    to: out.appendingPathComponent("task-inspector-send-back-\(name)-\(suffix).png"), appearance: appearance)
            }
            try PlanningRender.write(CanvasHost(set: revised, state: TaskViewState(mode: .graph)), size: NSSize(width: 1000, height: 480),
                                     to: out.appendingPathComponent("task-graph-revised-\(suffix).png"), appearance: appearance)
        }
    }

    // MARK: - Graph canvas

    private struct CanvasHost: View {
        let set: TaskSet
        let showRelated: Bool
        var editing: TaskEditActions?
        var eta: TaskETA?
        @State var state: TaskViewState
        init(set: TaskSet, state: TaskViewState, showRelated: Bool = true, editing: TaskEditActions? = nil, eta: TaskETA? = nil) {
            self.set = set
            self.showRelated = showRelated
            self.editing = editing
            self.eta = eta
            _state = State(initialValue: state)
        }
        var body: some View {
            let layout = TaskGraphLayout.make(set, showRelated: state.showRelated, showDropped: state.showDropped)
            TaskGraphCanvas(set: set, layout: layout, state: $state, editing: editing, eta: eta)
        }
    }

    private func renderGraph(_ set: TaskSet, state: TaskViewState, size: NSSize, name: String, eta: TaskETA? = nil) throws {
        guard let dir = ProcessInfo.processInfo.environment["FD_PLANNING_RENDER_DIR"] else {
            throw XCTSkip("set FD_PLANNING_RENDER_DIR to render the planning PNGs")
        }
        let out = URL(fileURLWithPath: dir)
        for (appearance, suffix) in [(NSAppearance.Name.darkAqua, "dark"), (.aqua, "light")] {
            try PlanningRender.write(CanvasHost(set: set, state: state, eta: eta), size: size,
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
            .followUp(tempId: "fu", of: "fd-12", title: "Follow up on the settings window", description: "Later.", pre: pre, estimateMinutes: nil),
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

    /// D6: the cards' origin and drift badges, a released task's real id, and no raw `new:` id.
    func testGraphCardBadges() throws {
        var set = kitchenSink
        if let i = set.nodes.firstIndex(where: { $0.id == "fd-9" }) { set.nodes[i].drift = .drifted(reason: "claimed", suggested: nil) }
        if let i = set.nodes.firstIndex(where: { $0.id == "fd-3" }) { set.nodes[i].drift = .impossible(reason: "gone") }
        if let i = set.nodes.firstIndex(where: { $0.id == "new:store" }) { set.nodes[i].releasedID = "fd-123" }
        var state = TaskViewState(mode: .graph)
        state.showRelated = true
        state.showDropped = true
        try renderGraph(set, state: state, size: NSSize(width: 1100, height: 560), name: "graph-badges")
    }

    func testGraph150Nodes() throws {
        let sample = TaskSet.sample(nodes: 150, edges: 300, seed: 7)
        let set = TaskSet(changeSet: sample.changeSet, graph: sample.graph)
        try renderGraph(set, state: TaskViewState(mode: .graph), size: NSSize(width: 1400, height: 900), name: "graph-150")
    }

    /// Round 2, D6: at fit, 150 cards are titles only; the drifted three still carry a corner dot.
    func testGraph150NodesDriftAtFit() throws {
        let sample = TaskSet.sample(nodes: 150, edges: 300, seed: 7)
        var set = TaskSet(changeSet: sample.changeSet, graph: sample.graph)
        for (n, i) in [10, 70, 130].enumerated() {
            set.nodes[i].drift = n == 2 ? .impossible(reason: "gone") : .drifted(reason: "claimed", suggested: nil)
        }
        try renderGraph(set, state: TaskViewState(mode: .graph), size: NSSize(width: 1400, height: 900), name: "graph-150-drift")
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
        var eta: TaskETA?
        @State var state: TaskViewState
        init(set: TaskSet, state: TaskViewState, outline: Bool, eta: TaskETA? = nil) {
            self.set = set
            self.outline = outline
            self.eta = eta
            _state = State(initialValue: state)
        }
        var body: some View {
            if outline { TaskOutlineView(set: set, state: $state, eta: eta) } else { TaskBoardView(set: set, state: $state, eta: eta) }
        }
    }

    private func renderList(_ set: TaskSet, state: TaskViewState, outline: Bool, size: NSSize, name: String, eta: TaskETA? = nil) throws {
        guard let dir = ProcessInfo.processInfo.environment["FD_PLANNING_RENDER_DIR"] else {
            throw XCTSkip("set FD_PLANNING_RENDER_DIR to render the planning PNGs")
        }
        let out = URL(fileURLWithPath: dir)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for (appearance, suffix) in [(NSAppearance.Name.darkAqua, "dark"), (.aqua, "light")] {
            try PlanningRender.write(ListHost(set: set, state: state, outline: outline, eta: eta), size: size,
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

    // MARK: - Estimates

    private let etaNow = Date(timeIntervalSince1970: 1_800_000_000)

    /// The kitchen sink released at two agents: every task estimated, "Store font size" claimed 35 minutes
    /// ago against 30 (overrun), the follow-up with none (a median stand-in); its snapshot, the
    /// estimate history, and the release's own ids.
    private var releasedETA: (set: TaskSet, eta: TaskETA) {
        var set = kitchenSink
        let estimates = ["new:store": 30, "new:apply": 20, "new:menu": 15, "new:migrate": 10, "new:polish": 5]
        for i in set.nodes.indices where set.nodes[i].id.hasPrefix("new:") {
            set.nodes[i].estimateMinutes = estimates[set.nodes[i].id]
            set.nodes[i].releasedID = "fd-\(100 + i)"
            set.nodes[i].isDropped = false
        }
        let store = set.nodes.firstIndex { $0.id == "new:store" }!
        set.nodes[store].status = .inProgress
        let actuals = TaskActuals(byTask: [set.nodes[store].taskID: .init(closedMinutes: 0, runningSince: etaNow.addingTimeInterval(-35 * 60),
                                                                          firstClaim: etaNow.addingTimeInterval(-35 * 60))])
        let input = ProjectETA.input(set: set, released: true, cap: 2, ranking: [], overhead: 1,
                                     elapsed: { actuals.elapsed($0, now: self.etaNow) })!
        let result = ProjectETA.simulate(input, waves: Dictionary(uniqueKeysWithValues: set.nodes.map { ($0.id, $0.wave) }))
        let snapshot = ETASnapshot(result: result, computedAt: etaNow, etaAt: etaNow.addingTimeInterval(result.makespan * 60), paused: false,
                                   progress: WaveProgress.of(set), reestimatedAfterWave: 1, reestimating: false, actuals: actuals,
                                   set: set, fallbacks: Set(input.tasks.filter(\.isFallback).map(\.id)))
        let id = set.nodes[store].taskID
        let history = [EstimateChange(task: id, from: nil, to: 20, source: "plan", reason: "one table and a migration", at: etaNow),
                       EstimateChange(task: id, from: 20, to: 25, source: "review", at: etaNow),
                       EstimateChange(task: id, from: 25, to: 30, source: "reestimate:1", reason: "the settings pane reads it too", at: etaNow)]
        return (set, TaskETA(snapshot: snapshot, history: history, now: etaNow))
    }

    func testGraphRendersEstimates() throws {
        let (set, eta) = releasedETA
        var state = TaskViewState(mode: .graph)
        state.showRelated = true
        try renderGraph(set, state: state, size: NSSize(width: 1100, height: 560), name: "graph-eta", eta: eta)
    }

    func testBoardAndOutlineRenderEstimates() throws {
        let (set, eta) = releasedETA
        try renderList(set, state: TaskViewState(mode: .board), outline: false, size: NSSize(width: 1100, height: 520), name: "task-board-eta", eta: eta)
        try renderList(set, state: TaskViewState(mode: .outline), outline: true, size: NSSize(width: 1100, height: 460), name: "task-outline-eta", eta: eta)
    }

    func testInspectorRendersTheEstimateSection() throws {
        guard let dir = ProcessInfo.processInfo.environment["FD_PLANNING_RENDER_DIR"] else {
            throw XCTSkip("set FD_PLANNING_RENDER_DIR to render the planning PNGs")
        }
        let out = URL(fileURLWithPath: dir)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let (set, eta) = releasedETA
        for (appearance, suffix) in [(NSAppearance.Name.darkAqua, "dark"), (.aqua, "light")] {
            for id in ["new:store", "new:menu"] {
                try PlanningRender.write(
                    ScrollView { TaskInspector(set: set, id: id, onSelect: { _ in }, eta: eta).padding(16) }
                        .background(Color(nsColor: .windowBackgroundColor)),
                    size: NSSize(width: 340, height: 520),
                    to: out.appendingPathComponent("task-inspector-eta-\(id.dropFirst(4))-\(suffix).png"), appearance: appearance)
            }
        }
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
