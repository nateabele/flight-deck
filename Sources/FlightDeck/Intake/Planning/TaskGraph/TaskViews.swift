import Combine
import IntakeKit
import os
import SwiftUI

/// What the task views tell the inspector, and the inspector tells them: the tasks on screen and
/// the one in focus. Owned by the intake's detail pane and handed down through `PlanEditHooks`.
/// An `ObservableObject` of its own, not state in the pane, so a click on a task redraws the
/// inspector's Task mode and not the pane around it (as `InspectorModeStore`).
final class TaskFocusModel: ObservableObject {
    /// The tasks being shown; nil while no task view is on screen.
    @Published private(set) var tasks: TaskSet?
    /// Task Changes only: what the round changed, and the set it is against.
    @Published private(set) var diff: TaskSetDiff?
    @Published private(set) var previous: TaskSet?
    @Published var focus: String?
    /// The shown tasks are the review's own, which the inspector may edit: said by the view that
    /// shows them, so it holds across every republish of an edited set (never a comparison of
    /// two sets that update at different moments).
    @Published private(set) var editable = false
    /// The inspector's review fields that have the keyboard, by editor id. A set, not a flag:
    /// focus moving from one field to the next can report the new field before the old one lets go.
    @Published private(set) var editingFields: Set<String> = []
    /// The tasks selected in the task views (⇧/⌘-click adds), which Send Back sends.
    @Published private(set) var selection: Set<String> = []
    /// A send-back waiting on its note, which the review bar's sheet asks for.
    @Published var sendBack: SendBackRequest?

    /// The body of the plan's `fd-arch` blocks as the editor holds it, unsaved keystrokes included
    /// (`PlanTextView.observingText`); nil while no editor is showing the plan. The inspector's
    /// Architecture section draws from it. Published only when the blocks themselves change, so
    /// typing in prose parses nothing twice and redraws nothing.
    @Published private(set) var archBody: String?

    /// The plan's text changed (or went away: nil).
    func plan(text: String?) {
        let body = ArchInspectorSection.body(of: text)
        if body != archBody { archBody = body }
    }

    var hasTasks: Bool { tasks.map { !$0.nodes.isEmpty } ?? false }
    /// A review field has the keyboard: ⌘↩ commits it, so Release gives the key up.
    var editingField: Bool { !editingFields.isEmpty }

    func show(_ set: TaskSet, diff: TaskSetDiff? = nil, previous: TaskSet? = nil, editable: Bool = false) {
        if tasks != set { tasks = set }
        if self.diff != diff { self.diff = diff }
        if self.previous != previous { self.previous = previous }
        if self.editable != editable { self.editable = editable }
    }

    /// The selected tasks, in plan order: what Send Back sends.
    var chosen: [String] { tasks?.nodes.map(\.id).filter(selection.contains) ?? [] }

    func select(_ ids: Set<String>) { if selection != ids { selection = ids } }

    /// How each field in `editingFields` commits what it holds, by editor id: a click on Release
    /// does not take the keyboard, so the field's own focus-loss commit would come too late.
    private var pendingCommits: [String: () -> Bool] = [:]

    /// `commit` saves the field's draft now and says whether it landed (the field shows why not).
    func fieldFocus(_ editor: String, _ focused: Bool, commit: (() -> Bool)? = nil) {
        if focused {
            editingFields.insert(editor)
            pendingCommits[editor] = commit
        } else {
            editingFields.remove(editor)
            pendingCommits[editor] = nil
        }
    }

    /// Commits every field that has the keyboard, before Release writes; false if any refused.
    func commitPending() -> Bool {
        pendingCommits.values.map { $0() }.allSatisfy { $0 }
    }

    /// The view showing `set` is gone. Clears only if `set` is still what is shown: SwiftUI does not
    /// order a leaving view's `onDisappear` against its replacement's `onAppear`, and a newer
    /// `show` must not be wiped by the older view going away.
    func clear(ifShowing set: TaskSet) {
        guard tasks == set else { return }
        tasks = nil; diff = nil; previous = nil; focus = nil; editable = false; editingFields = []; pendingCommits = [:]; selection = []
    }
}

/// The task views' host: one row with the pane's tabs (when it is handed them), the Graph |
/// Board | Outline view style, search, filters, zoom-to-fit and the Outline's expand and
/// collapse, over whichever view is showing. Selecting a task puts it in `focus.focus`, where
/// the inspector reads it; ⌘1, ⌘2 and ⌘3 switch view style and ⌘F searches.
struct TaskViews: View {
    let set: TaskSet
    /// Task Changes: what the round changed, so the inspector can say how.
    var diff: TaskSetDiff?
    var previous: TaskSet?
    /// The views on offer: Task Changes has no Board.
    var modes: [TaskViewMode] = TaskViewMode.allCases
    @ObservedObject var focus: TaskFocusModel
    /// Review only: what makes the views editable. Every other state passes none and stays read-only.
    var editing: TaskEditActions?
    /// The plan's ETA, for the estimate badges and the wave spans; nil draws neither.
    var eta: TaskETA?
    var onModeChange: (TaskViewMode) -> Void = { _ in }
    /// The pane's tabs (Plan | Diff vs Previous | Tasks | Task Changes), drawn first in this
    /// row so the pane has one row of controls; nil for none (a single task, renders).
    var tabs: Binding<ShapingModel.ViewerMode>?

    @State private var state: TaskViewState
    /// Built when Graph is first shown (and as the set or filters change), not on every parent redraw.
    @State private var layout: TaskGraphLayout?
    @State private var fitRequest = 0
    @FocusState private var searching: Bool

    init(set: TaskSet, diff: TaskSetDiff? = nil, previous: TaskSet? = nil, mode: TaskViewMode,
         modes: [TaskViewMode] = TaskViewMode.allCases, focus: TaskFocusModel = TaskFocusModel(),
         editing: TaskEditActions? = nil, eta: TaskETA? = nil, onModeChange: @escaping (TaskViewMode) -> Void = { _ in },
         tabs: Binding<ShapingModel.ViewerMode>? = nil) {
        self.set = set
        self.tabs = tabs
        self.diff = diff
        self.previous = previous
        self.modes = modes
        self.focus = focus
        self.editing = editing
        self.eta = eta
        self.onModeChange = onModeChange
        let start = modes.contains(mode) ? mode : (modes.first ?? .graph)
        _state = State(initialValue: TaskViewState(mode: start))
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            Group {
                switch state.mode {
                case .graph:
                    if let layout { TaskGraphCanvas(set: set, layout: layout, state: $state, fitRequest: fitRequest, editing: editing, eta: eta) }
                case .board: TaskBoardView(set: set, state: $state, eta: eta)
                case .outline: TaskOutlineView(set: set, state: $state, editing: editing, eta: eta)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .focusable()
            // The system ring is drawn outside the frame, over the inspector on the trailing
            // edge; the focused task's own accent ring already shows where the keys go.
            .focusEffectDisabled()
            .onKeyPress(.upArrow) { move(.up) }
            .onKeyPress(.downArrow) { move(.down) }
            .onKeyPress(.leftArrow) { move(.left) }
            .onKeyPress(.rightArrow) { move(.right) }
            .onKeyPress(.escape) { state.escape(); return .handled }
            .onKeyPress(keys: [.delete, .deleteForward]) { _ in deleteSelection() }
        }
        .background { shortcuts }
        .listsShortcuts(listedShortcuts)
        .onAppear { publish() }
        .onDisappear { focus.clear(ifShowing: set) }
        .onChange(of: set) { old, new in
            // A drop in review leaves a ghost, with Restore in its inspector: show it, in this view.
            if editing != nil, Self.droppedCount(new) > Self.droppedCount(old) { state.showDropped = true }
            if let edge = state.selectedEdge, !new.edges.contains(edge) { state.selectedEdge = nil }
            publish()
        }
        .onChange(of: state.focus) { _, id in if focus.focus != id { focus.focus = id } }
        .onChange(of: state.selection) { _, ids in focus.select(ids) }
        // The inspector's link buttons select a task too.
        .onChange(of: focus.focus) { _, id in if state.focus != id, let id { state.select(id, extend: false) } }
        .onChange(of: state.mode) { _, mode in onModeChange(mode) }
        .task(id: LayoutKey(set: set, showRelated: state.showRelated, showDropped: state.showDropped, graph: state.mode == .graph)) {
            guard state.mode == .graph else { return }
            layout = Self.signposter.withIntervalSignpost("TaskGraphLayout.make") {
                TaskGraphLayout.make(set, showRelated: state.showRelated, showDropped: state.showDropped)
            }
        }
        .accessibilityIdentifier("task-views")
    }

    /// Instruments' Points of Interest lane: each graph layout, and each frame the canvas draws
    /// (`TaskGraphCanvas`), against spec §9's budgets (layout < 50 ms, 60 fps at 150 tasks).
    static let signposter = OSSignposter(subsystem: "dev.flightdeck.FlightDeck", category: .pointsOfInterest)

    /// What the layout is drawn from; it moves with the set and the two filters.
    private struct LayoutKey: Equatable {
        var set: TaskSet
        var showRelated: Bool
        var showDropped: Bool
        var graph: Bool
    }

    /// Hands the inspector this set, dropping a focus or selection the set no longer has.
    private func publish() {
        focus.show(set, diff: diff, previous: previous, editable: editing != nil)
        state.selection = state.selection.filter { set.node($0) != nil }
        focus.select(state.selection)
        if let id = state.focus, set.node(id) == nil { state.focus = nil }
        if let id = focus.focus, set.node(id) == nil { focus.focus = nil }
        if let id = focus.focus {
            if state.focus != id { state.select(id, extend: false) }
        } else {
            focus.focus = state.focus
        }
    }

    static func droppedCount(_ set: TaskSet) -> Int {
        set.nodes.filter(\.isDropped).count + set.edges.filter(\.isDropped).count
    }

    /// Delete in review: removes the selected edge, or asks to drop the task in focus (its
    /// cascade listed first). The Board has nowhere to anchor the question, so it passes.
    private func deleteSelection() -> KeyPress.Result {
        guard let editing, state.mode != .board else { return .ignored }
        if let edge = state.selectedEdge {
            guard let op = editing.edgeOp(edge), !edge.isDropped else { return .handled }
            editing.removeEdge(op)
            state.selectedEdge = nil
            return .handled
        }
        guard let id = state.focus, let node = set.node(id), node.opIndex != nil, !node.isDropped else { return .ignored }
        state.pendingDrop = id
        return .handled
    }

    private func move(_ direction: MoveDirection) -> KeyPress.Result {
        state.move(direction, in: set, layout: state.mode == .graph ? layout : nil)
        return .handled
    }

    // MARK: - Toolbar

    private var toolbar: some View {
        HStack(spacing: 10) {
            if let tabs { PaneTabPicker(selection: tabs) }
            TaskViewStylePicker(modes: modes, selection: $state.mode)
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search tasks", text: $state.search)
                    .textFieldStyle(.plain)
                    .focused($searching)
                    .onExitCommand { state.escape(); searching = false }
                    .accessibilityIdentifier("task-search")
                if !state.search.isEmpty {
                    Button { state.search = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 7)
            .frame(width: 200, height: 22)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
            Menu {
                if state.mode == .graph {
                    Toggle("Critical path", isOn: $state.showCriticalPath)
                    Toggle("Show related", isOn: $state.showRelated)
                }
                Toggle("Show dropped", isOn: $state.showDropped)
            } label: {
                Label("Filter", systemImage: "line.3.horizontal.decrease.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityIdentifier("task-filter")
            if state.mode == .graph {
                Button { fitRequest += 1 } label: { Label("Zoom to fit", systemImage: "arrow.up.left.and.down.right.magnifyingglass") }
                    .buttonStyle(.borderless)
                    .labelStyle(.iconOnly)
                    .help("Zoom to fit")
                    .accessibilityIdentifier("task-zoom-to-fit")
            }
            if state.mode == .outline {
                Button { state.collapsed = [] } label: { Label("Expand All", systemImage: "rectangle.expand.vertical") }
                    .buttonStyle(.borderless)
                    .labelStyle(.iconOnly)
                    .help("Expand All")
                    .accessibilityIdentifier("task-outline-expand")
                Button {
                    state.collapsed = Set(TaskViewState.outline(set, collapsed: [], showDropped: state.showDropped)
                        .filter(\.hasChildren).map(\.node.id))
                } label: { Label("Collapse All", systemImage: "rectangle.compress.vertical") }
                    .buttonStyle(.borderless)
                    .labelStyle(.iconOnly)
                    .help("Collapse All")
                    .accessibilityIdentifier("task-outline-collapse")
            }
            Spacer(minLength: 0)
            if state.mode == .outline {
                Text("\(set.nodes.count) tasks").font(.caption).foregroundStyle(.secondary)
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    /// `shortcuts`, and the ⌫ the focused view takes, as the ⌘/ overlay lists them.
    private var listedShortcuts: [ShortcutItem] {
        var items = TaskViewMode.allCases.enumerated().filter { modes.contains($0.element) }.map { index, mode in
            ShortcutItem("Tasks as \(mode.title)", KeyEquivalent(Character("\(index + 1)")))
        }
        items.append(ShortcutItem("Search Tasks", "f"))
        if editing != nil, state.mode != .board {
            items.append(ShortcutItem("Drop Selected Task (in the \(state.mode.title.lowercased()))", .delete, []))
        }
        return items
    }

    /// ⌘1, ⌘2, ⌘3 and ⌘F, as buttons nothing sees.
    private var shortcuts: some View {
        ZStack {
            ForEach(Array(TaskViewMode.allCases.enumerated()), id: \.element) { index, mode in
                if modes.contains(mode) {
                    Button(mode.title) { state.mode = mode }
                        .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
                }
            }
            Button("Search tasks") { searching = true }
                .keyboardShortcut("f", modifiers: .command)
        }
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The pane's tabs, the same four in every state: Plan | Diff vs Previous | Tasks | Task
/// Changes. One control for the pane, drawn in the plan's row or the task views' toolbar,
/// whichever is showing, so the tabs never stack. Graph, Board and Outline are how Tasks is
/// drawn (`TaskViewStylePicker`), not tabs of their own.
struct PaneTabPicker: View {
    @Binding var selection: ShapingModel.ViewerMode

    var body: some View {
        Picker("Show", selection: $selection) {
            ForEach(ShapingModel.ViewerMode.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .accessibilityIdentifier("pane-tab")
    }
}

/// Graph | Board | Outline: how the tasks are drawn, as icons, like a Finder window's view
/// buttons. Hidden when there is only one style on offer.
struct TaskViewStylePicker: View {
    let modes: [TaskViewMode]
    @Binding var selection: TaskViewMode

    static func symbol(_ mode: TaskViewMode) -> String {
        switch mode {
        case .graph: "point.3.connected.trianglepath.dotted"
        case .board: "rectangle.split.3x1"
        case .outline: "list.bullet.indent"
        }
    }

    var body: some View {
        if modes.count > 1 {
            Picker("View", selection: $selection) {
                ForEach(modes, id: \.self) { mode in
                    Label(mode.title, systemImage: Self.symbol(mode)).labelStyle(.iconOnly).tag(mode)
                        .help(mode.title)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .accessibilityIdentifier("task-view-mode")
        }
    }
}
