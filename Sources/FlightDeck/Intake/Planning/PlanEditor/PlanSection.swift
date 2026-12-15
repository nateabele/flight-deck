import IntakeKit
import SwiftUI

/// The plan part of an intake (spec §7): Plan · Diff vs Previous · Change set, with the plan
/// editable in place as live-preview Markdown on the head checkpoint and read-only on any
/// earlier one.
///
/// Inputs are injected: `loadFile(checkpointID, relativePath)` reads out
/// of `checkpoints/<id>/`, and `onSend` queues a `TapeCommand` (the caller binds the intake).
/// `selection` is the checkpoint the human picked on the timeline, nil to follow the head.
struct PlanSection: View {
    let intakeID: UUID
    let tape: Tape
    let loadFile: (Int, String) -> Data?
    let onSend: (TapeCommand) -> Void
    @Binding var selection: Int?
    var initialMode: ShapingModel.ViewerMode = .plan
    var editHooks = PlanEditHooks()
    /// Highlight-and-annotate (spec §7.3); nil leaves the plan unannotatable.
    var notes: PlanNotesController?
    /// The convergence churn lane for the head plan (spec §8.2) — see `churnLane(_:)`.
    var churn: ChurnLaneInput?
    /// A request to show one round's Diff vs Previous at a section — see `focus(_:)`.
    var focus: PlanFocus?
    /// Every checkpoint read-only, the head included — see `readOnly(_:)`.
    var readOnly = false
    /// The pane's tab, when the pane owns it (from review on, where Tasks is the takeover's) —
    /// see `tab(_:)`. Nil keeps the tab here.
    var tab: Binding<ShapingModel.ViewerMode>?
    /// Fill the room offered rather than sit in a page as tall as its content — see `fills(_:)`.
    var fills = false

    init(intakeID: UUID, tape: Tape, loadFile: @escaping (Int, String) -> Data?, onSend: @escaping (TapeCommand) -> Void,
         selection: Binding<Int?> = .constant(nil), mode: ShapingModel.ViewerMode = .plan, notes: PlanNotesController? = nil) {
        self.intakeID = intakeID
        self.tape = tape
        self.loadFile = loadFile
        self.onSend = onSend
        _selection = selection
        initialMode = mode
        self.notes = notes
    }

    var body: some View {
        // Keyed on the intake so switching intakes starts a fresh editor, instead of offering
        // the other intake's plan as "a new round landed".
        PlanSectionBody(tape: tape, loadFile: loadFile, onSend: onSend, selection: $selection, mode: initialMode,
                        hooks: editHooks, notes: notes, churn: churn, focus: focus, readOnly: readOnly, tab: tab, fills: fills)
            .id(intakeID)
    }

    /// Where the edit layer reports to the intake (`PlanEditHooks`).
    func editHooks(_ hooks: PlanEditHooks) -> PlanSection {
        var copy = self
        copy.editHooks = hooks
        return copy
    }

    /// Shows the churn lane beside the head plan's headings.
    func churnLane(_ input: ChurnLaneInput?) -> PlanSection {
        var view = self
        view.churn = input
        return view
    }

    /// Switches to Diff vs Previous and scrolls the page to `focus.section` whenever `focus` changes —
    /// how a heatmap cell shows that round's change to that section (spec §8.3). The caller
    /// selects the round itself, through `selection`.
    func focus(_ focus: PlanFocus?) -> PlanSection {
        var view = self
        view.focus = focus
        return view
    }

    /// The pane's tab lives with the pane: picking Tasks there hands the pane to its task views.
    func tab(_ tab: Binding<ShapingModel.ViewerMode>?) -> PlanSection {
        var view = self
        view.tab = tab
        return view
    }

    /// The final plan (review and after): the head is shown like any other checkpoint, with no
    /// "Viewing … · Go to latest" bar, since it IS the latest and there is nowhere to go.
    func readOnly(_ readOnly: Bool) -> PlanSection {
        var view = self
        view.readOnly = readOnly
        return view
    }

    /// Task Changes from review on: the task views fill the pane under its header, as Tasks
    /// does, instead of sitting in a box inside a scrolling page.
    func fills(_ fills: Bool) -> PlanSection {
        var view = self
        view.fills = fills
        return view
    }

    /// What the plan tab shows for a checkpoint: the effective plan (`plan.user.md` if the
    /// human edited it, else what the round generated) — the same layer the next round reads.
    /// `PlanLayers.effectivePlan` takes a directory; this is its rule over `loadFile`.
    static func effectivePlan(checkpoint: Int, tape: Tape, loadFile: (Int, String) -> Data?) -> String? {
        if let edited = loadFile(checkpoint, PlanLayers.userName) { return PlanLayers.readPlan(edited) }
        return ShapingModel.planText(checkpoint: checkpoint, in: tape, loadFile: loadFile)
    }

    /// The checkpoint edits go to: the newest one with a plan (`TapeStore.headPlanCheckpoint`'s
    /// rule) — encode and polish checkpoints carry a change set, not a plan, so "the head" alone
    /// would leave nothing editable once encoding starts.
    static func planHead(tape: Tape, loadFile: (Int, String) -> Data?) -> Int? {
        tape.checkpoints.last { ShapingModel.planText(checkpoint: $0.id, in: tape, loadFile: loadFile) != nil }?.id
    }

    /// The line above Diff vs Previous: what the marks are against.
    static func diffCaption(round: String, previous: String?, unchanged: Bool) -> String {
        guard let previous else { return "First version: nothing to compare" }
        return unchanged ? "No changes in \(round) since \(previous)" : "Changes in \(round) since \(previous)"
    }

    /// "Refine 2" — the full name for the read-only bar, where there is room for it.
    static func checkpointName(_ checkpoint: Checkpoint) -> String {
        switch checkpoint.stage {
        case .draft: "Drafts"
        case .synthesis: "Synthesis"
        case .refine: "Refine \(checkpoint.round)"
        case .encode: "Encode"
        case .polish: "Polish \(checkpoint.round)"
        case .freshEyes: "Fresh eyes"
        case .dedup: "Dedup"
        case .yourReview, .revise: checkpoint.stage.versionName(round: checkpoint.round)
        }
    }
}

struct PlanSectionBody: View {
    let tape: Tape
    let loadFile: (Int, String) -> Data?
    let onSend: (TapeCommand) -> Void
    @Binding var selection: Int?
    @State private var ownMode: ShapingModel.ViewerMode
    /// The pane's tab, when the pane keeps it (`PlanSection.tab`); else `ownMode`.
    let tab: Binding<ShapingModel.ViewerMode>?
    /// Which of the four tabs shows: one control for the pane, Plan | Diff vs Previous | Tasks |
    /// Task Changes (`PaneTabPicker`).
    private var mode: ShapingModel.ViewerMode {
        get { tab?.wrappedValue ?? ownMode }
        nonmutating set { if let tab { tab.wrappedValue = newValue } else { ownMode = newValue } }
    }
    private var modeBinding: Binding<ShapingModel.ViewerMode> {
        tab ?? $ownMode
    }

    /// The checkpoint whose plan the editor holds, and whether it may be edited — both fixed
    /// when the text is loaded, so a round landing mid-edit neither retargets the edit nor
    /// flips the editor read-only under the caret.
    @State private var shown: Loaded?
    @State private var text = ""
    @State private var incoming: Loaded?
    /// `incoming` is the human's own choice of round, not a head that landed — see `reload`.
    @State private var incomingIsNavigation = false
    /// `incoming` is the checkpoint on screen with an accept or a merge in it, not a new round:
    /// the editor applies it in place (N4).
    @State private var incomingIsAccept = false
    /// The selection the last reload saw, to tell a round chosen on the timeline apart from
    /// a new head arriving while the view follows the head.
    @State private var loadedSelection: Int??
    /// Where commits go, and the edits sent but maybe not yet applied by the runner
    /// (`PlanEditRouter.sent`): reloading the checkpoint from disk before then would offer the
    /// pre-edit plan back as if it were news. The intake's own (`PlanEditHooks.router`) when
    /// the pane hands one in, so an intake switch doesn't forget what is stuck or sent.
    @State private var ownRouter = PlanEditRouter()
    private var router: PlanEditRouter { hooks.router ?? ownRouter }
    /// Revert all acts through the editor, so it is one undoable change.
    @State private var editor = PlanEditorHandle()
    @State private var confirmingRevertAll = false
    /// What the Task Graph tab draws, and Task Changes: the round's tasks against the
    /// previous round that had any.
    @State private var taskGraph: TaskSet?
    @State private var taskChanges: TaskChangesLoaded?
    /// The newest tasks the plan has, read only while the plan holds an `fd-arch` block: what the
    /// block's task chips come from (`ArchTaskChips`).
    @State private var archTasks: TaskSet?
    /// The tasks a chip click put on the focus (none were showing); taken away when the plan goes.
    @State private var archInstalled: TaskSet?
    /// The task views' focus when the pane hands none in (renders, tests).
    @State private var ownTaskFocus = TaskFocusModel()

    struct TaskChangesLoaded: Equatable {
        /// The head's tasks with the round's changes as tones, removed tasks as ghosts.
        var overlay: TaskSet
        var diff: TaskSetDiff
        var current: TaskSet
        var previousSet: TaskSet?
        var checkpoint: Int
        var previous: Int?
    }
    /// What Diff vs Previous shows: the round's plan and the plan before it (`ShapingModel.roundDiff`).
    @State private var diff: ShapingModel.RoundDiff?
    /// Where the diff's page goes: a heatmap cell's section, or the first change of the round.
    @State private var diffJump: PlanJump?
    @State private var loadedMode: ShapingModel.ViewerMode?
    @State private var pendingFocus: PlanFocus?
    @State private var message: String?
    let hooks: PlanEditHooks
    /// Each checkpoint's generated plan — the edit layer's base. Written once per checkpoint
    /// and never modified, so it is read once.
    @State private var generated: [Int: String] = [:]
    /// "Your edits are kept…", up in this section since it first showed (`PlanEditHooks`).
    @State private var showKeptNote = false
    let notes: PlanNotesController?
    let churn: ChurnLaneInput?
    let focus: PlanFocus?
    let readOnly: Bool
    /// `PlanSection.fills`: the content takes the height offered, edge to edge.
    let fills: Bool

    struct Loaded: Equatable {
        var checkpoint: Int
        var text: String
        var editable: Bool
    }

    init(tape: Tape, loadFile: @escaping (Int, String) -> Data?, onSend: @escaping (TapeCommand) -> Void,
         selection: Binding<Int?>, mode: ShapingModel.ViewerMode, hooks: PlanEditHooks,
         notes: PlanNotesController? = nil, churn: ChurnLaneInput? = nil, focus: PlanFocus? = nil, readOnly: Bool = false,
         tab: Binding<ShapingModel.ViewerMode>? = nil, fills: Bool = false) {
        self.readOnly = readOnly
        self.tab = tab
        self.fills = fills
        self.churn = churn
        self.focus = focus
        self.tape = tape
        self.loadFile = loadFile
        self.onSend = onSend
        _selection = selection
        _ownMode = State(initialValue: mode)
        self.hooks = hooks
        self.notes = notes
    }

    var body: some View {
        let key = ShapingModel.viewerKey(selected: selection, mode: mode, tape: tape, accepted: hooks.acceptedStamp)
        let hunks = userHunks
        VStack(alignment: .leading, spacing: 6) {
            // The task tabs carry the tabs in their own toolbar, beside the view style and search,
            // so the pane never stacks two rows of controls.
            if !Self.showsTasks(mode, message: message) {
                HStack(spacing: 10) {
                    PaneTabPicker(selection: modeBinding)
                    if mode == .plan, let chip = EditLayer.chip(hunks) { editChip(chip) }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, fills ? Self.fillInset : 0)
                .padding(.top, fills ? Self.fillInset : 0)
            }
            if mode == .plan, showKeptNote, !hunks.isEmpty { keptNote }

            if mode == .plan, let shown, !shown.editable, !readOnly {
                pastBar(shown.checkpoint)
            }
            if mode == .diff, message == nil, let diff { diffBar(diff) }
            if mode == .taskChanges, message == nil, let taskChanges {
                taskChangesBar(taskChanges)
                    .padding(.horizontal, fills ? Self.fillInset : 0)
                    .padding(.top, fills ? 8 : 0)
            }
            if fills {
                // The room offered, edge to edge, like the Tasks tab: the views pan and scroll
                // on their own.
                content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                // As tall as what it shows: the plan, the diff and the task tabs are all part of
                // the page, which does the scrolling (`PlanEditorContainer`).
                content
                    .frame(minHeight: PlanEditorContainer.minimumTextHeight, alignment: .topLeading)
                    .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .frame(maxHeight: fills ? .infinity : nil, alignment: .top)
        .accessibilityIdentifier("plan-viewer")
        .onAppear { notes?.showPlan = { [modeBinding] in modeBinding.wrappedValue = .plan } }
        .onChange(of: key, initial: true) { _, key in reload(key) }
        .onChange(of: !hunks.isEmpty, initial: true) { _, edited in
            // Once per plan: the first time it carries edits, and never again for this intake.
            guard edited, !hooks.noteShown, !showKeptNote else { return }
            showKeptNote = true
            hooks.onNoteShown()
        }
        // The next-round tooltip's "3 edits" is the chip's count, taken only on the head: a
        // past round's edits are not what the next round is sent.
        .onChange(of: shown?.editable == true ? hunks.count : nil, initial: true) { _, count in
            if let count { notes?.setEdits(count) }
        }
        .onChange(of: tape, initial: true) { _, tape in bindRouter(tape) }
        .onChange(of: focus, initial: true) { _, focus in
            guard let focus else { return }
            pendingFocus = focus
            if mode == .diff { reload(ShapingModel.viewerKey(selected: selection, mode: mode, tape: tape, accepted: hooks.acceptedStamp)) } else { mode = .diff }
        }
    }

    /// The inset of the rows over filled content, matching the task views' own toolbar.
    static let fillInset: CGFloat = 8

    /// Whether the task views are on screen (and so hold the tabs in their toolbar).
    static func showsTasks(_ mode: ShapingModel.ViewerMode, message: String?) -> Bool {
        message == nil && (mode == .taskGraph || mode == .taskChanges)
    }

    // MARK: - Edit layer

    /// The human's edits on the checkpoint shown, as of the last commit (the editor's own
    /// marks follow every keystroke; the chip catches up within `EditPolicy.idle`).
    private var userHunks: [PlanHunk] {
        guard let shown, let base = generated[shown.checkpoint] else { return [] }
        return PlanLayers.userDiff(generated: base, edited: text)
    }

    /// "3 edits by you · Revert all" (spec §7.2), green like the edits it counts.
    private func editChip(_ chip: String) -> some View {
        HStack(spacing: 5) {
            Text(chip)
            if shown?.editable == true {
                Text("·").foregroundStyle(.secondary)
                Button("Revert all") { confirmingRevertAll = true }
                    .buttonStyle(.plain)
                    .fontWeight(.semibold)
                    .accessibilityIdentifier("plan-edit-revert-all")
                    .popover(isPresented: $confirmingRevertAll, arrowEdge: .bottom) {
                        RevertAllConfirmation(prompt: EditLayer.revertAllPrompt(userHunks.count),
                                              onRevert: { confirmingRevertAll = false; editor.revertAll() },
                                              onCancel: { confirmingRevertAll = false })
                    }
            }
        }
        .font(.caption)
        .foregroundStyle(Color(nsColor: EditLayer.barColor))
        .padding(.horizontal, 9)
        .frame(height: 22)
        .background(Color(nsColor: EditLayer.barColor).opacity(0.12), in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("plan-edit-chip")
    }

    private var keptNote: some View {
        HStack(spacing: 8) {
            Image(systemName: "pin").foregroundStyle(.secondary)
            Text(EditLayer.keptNote)
            HStack(spacing: 4) {
                RoundedRectangle(cornerRadius: 1.5).fill(Color(nsColor: EditLayer.barColor)).frame(width: 3, height: 11)
                Text("you").foregroundStyle(.tertiary)
            }
            .padding(.leading, 4)
            Spacer(minLength: 0)
            Button { showKeptNote = false } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
                .help("Hide")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("plan-edit-kept-note")
    }

    /// Sends an edit — for the checkpoint it was typed on, or merged onto a newer head
    /// (`PlanEditRouter`).
    private func commitEdit(_ markdown: String, to loaded: Loaded) {
        bindRouter(tape)
        router.commit(markdown, typedOn: loaded.checkpoint, loaded: loaded.text, editable: loaded.editable)
    }

    /// Points the router at this intake: the live tape (the service's, else the latest this
    /// view was handed), where to send, and how a merged plan reaches the editor.
    private func bindRouter(_ latest: Tape) {
        let live = hooks.liveTape
        router.env = PlanEditRouter.Env(tape: { live?() ?? latest }, loadFile: loadFile, send: onSend,
                                        onConflict: hooks.onConflict,
                                        deliver: { checkpoint, plan in deliver(plan, to: checkpoint) },
                                        runner: hooks.runner, queued: hooks.queuedPlan,
                                        typingWon: hooks.typingWon)
    }

    /// A merge's plan for `checkpoint`: offered to the editor as `incoming` — never written
    /// into `text`, which is a load and would replace whatever the human is typing. The
    /// editor's own rule (`EditPolicy`) then shows it at once or holds it behind the banner.
    private func deliver(_ plan: String, to checkpoint: Int) {
        if let next = PlanSectionBody.offer(plan, for: checkpoint, shown: shown, incoming: incoming) {
            incomingIsNavigation = false
            incomingIsAccept = next.checkpoint == shown?.checkpoint
            incoming = next
        }
    }

    /// What `incoming` becomes when a merge wrote `plan` for `checkpoint`: the new text for a
    /// head waiting behind the banner, or for the head on screen; nil when neither shows it
    /// (the human is on an earlier round — the head's reload picks up the merge).
    static func offer(_ plan: String, for checkpoint: Int, shown: Loaded?, incoming: Loaded?) -> Loaded? {
        if var waiting = incoming, waiting.checkpoint == checkpoint {
            waiting.text = plan
            return waiting
        }
        guard let shown, shown.checkpoint == checkpoint else { return nil }
        return Loaded(checkpoint: checkpoint, text: plan, editable: shown.editable)
    }

    /// `PlanNSTextView.performKeyEquivalent`'s fold chords, for the ⌘/ overlay.
    private static let foldShortcuts = [
        ShortcutItem("Fold Section (in the plan)", .leftArrow, [.command, .option]),
        ShortcutItem("Unfold Section (in the plan)", .rightArrow, [.command, .option]),
    ]

    @ViewBuilder private var content: some View {
        if let message {
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(8)
        } else if mode == .plan, let shown {
            PlanTextView(text: $text, editable: shown.editable,
                         onCommit: { markdown in commitEdit(markdown, to: shown) },
                         incoming: incoming?.text,
                         onShowIncoming: {
                             guard let incoming else { return }
                             self.shown = incoming
                             text = incoming.text
                             self.incoming = nil
                             incomingIsNavigation = false
                         },
                         incomingIsNavigation: incomingIsNavigation, incomingIsAccept: incomingIsAccept)
                .editLayer(generated: generated[shown.checkpoint])
                .handle(editor)
                .folds(hooks.folds)
                .remembering(hooks.scroll)
                .links(projectPath: hooks.projectPath)
                // The head shows its visuals as `block.json` has them now (A2-2); an older version
                // as its checkpoint recorded them.
                .visuals(hooks.visuals, checkpoint: shown.checkpoint == PlanSection.planHead(tape: tape, loadFile: loadFile)
                         ? nil : shown.checkpoint)
                .architecture(chips: ArchTaskChips.chips(archTasks), onSelect: { selectArchTask($0) })
                .observingText { (hooks.tasks ?? ownTaskFocus).plan(text: $0) }
                .churnLane(shown.editable ? churn : nil)
                .annotating(notes)
                .listsShortcuts(Self.foldShortcuts)
                .onChange(of: shown.checkpoint, initial: true) { _, checkpoint in notes?.checkpoint = checkpoint }
                // The inspector stops reading this editor's text, and a task set a chip put on the focus goes with the plan.
                .onDisappear {
                    let focus = hooks.tasks ?? ownTaskFocus
                    focus.plan(text: nil)
                    if let installed = archInstalled { focus.clear(ifShowing: installed); archInstalled = nil }
                }
        } else if mode == .diff, let diff {
            // The plan in its own typography, read-only, with the round's changes drawn by the
            // edit layer over the previous plan: the same marks as the human's edits, only the
            // base differs. No reading-position memory (the jump places the page) and no churn
            // lane (that describes the head plan).
            PlanTextView(text: .constant(diff.plan), editable: false, onCommit: { _ in }, incoming: nil,
                         onShowIncoming: {}, identifier: "plan-diff")
                .editLayer(generated: diff.base)
                .jump(diffJump)
                .folds(hooks.folds)
                .links(projectPath: hooks.projectPath)
                .visuals(hooks.visuals, checkpoint: diff.checkpoint)
                .annotating(notes)
                .listsShortcuts(Self.foldShortcuts)
                .onChange(of: diff.checkpoint, initial: true) { _, checkpoint in notes?.checkpoint = checkpoint }
        } else if mode == .taskGraph, let taskGraph {
            TaskViews(set: taskGraph, mode: hooks.taskViewMode(), focus: hooks.tasks ?? ownTaskFocus,
                      onModeChange: hooks.onTaskViewMode, tabs: modeBinding)
        } else if mode == .taskChanges, let taskChanges {
            TaskViews(set: taskChanges.overlay, diff: taskChanges.diff, previous: taskChanges.previousSet,
                      mode: hooks.taskViewMode(), modes: [.graph, .outline], focus: hooks.tasks ?? ownTaskFocus,
                      onModeChange: hooks.onTaskViewMode, tabs: modeBinding)
        }
    }

    /// "Task changes in Polish 1 since Encode" — what the colours below are against.
    private func taskChangesBar(_ loaded: TaskChangesLoaded) -> some View {
        func name(_ id: Int) -> String { tape.checkpoints.first { $0.id == id }.map(PlanSection.checkpointName) ?? "an earlier round" }
        return HStack(spacing: 8) {
            Image(systemName: "plusminus").foregroundStyle(.secondary)
            Text(loaded.previous.map { "Task changes in \(name(loaded.checkpoint)) since \(name($0))" }
                 ?? "\(name(loaded.checkpoint)) wrote the first task graph, so every task is new")
                .font(.callout)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("task-changes-bar")
    }

    /// "Changes in Refine 2 since Refine 1" — what the marks below are against.
    private func diffBar(_ diff: ShapingModel.RoundDiff) -> some View {
        func name(_ id: Int) -> String { tape.checkpoints.first { $0.id == id }.map(PlanSection.checkpointName) ?? "an earlier round" }
        return HStack(spacing: 8) {
            Image(systemName: "plusminus").foregroundStyle(.secondary)
            Text(PlanSection.diffCaption(round: name(diff.checkpoint), previous: diff.previous.map(name), unchanged: diff.base == diff.plan))
                .font(.callout)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("plan-diff-bar")
    }

    private func pastBar(_ checkpoint: Int) -> some View {
        let name = tape.checkpoints.first { $0.id == checkpoint }.map(PlanSection.checkpointName) ?? "an earlier round"
        return HStack(spacing: 8) {
            Image(systemName: "clock.arrow.circlepath").foregroundStyle(.secondary)
            Text("Viewing \(name)").font(.callout)
            Text("·").foregroundStyle(.tertiary)
            Button("Go to latest") { selection = nil }
                .buttonStyle(.link)
                .accessibilityIdentifier("plan-go-to-latest")
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("plan-past-bar")
    }

    /// The task tabs: the chosen round's change set, or — following the head — the newest one,
    /// the way the plan follows the newest plan. A round before Encode has none.
    private func loadTasks(_ mode: ShapingModel.ViewerMode, checkpoint chosen: Int) {
        let checkpoint = selection == nil
            ? TaskSet.latestWithChangeSet(upTo: chosen, tape: tape, loadFile: loadFile) ?? chosen
            : chosen
        switch TaskSet.load(checkpoint: checkpoint, loadFile: loadFile) {
        case nil:
            message = "No tasks yet: Encode turns the plan into tasks."
        case .failure:
            message = "The tasks at this round couldn't be read."
        case .success(let current):
            if mode == .taskGraph {
                taskGraph = current
            } else {
                let previous = TaskSet.previousWithChangeSet(before: checkpoint, tape: tape, loadFile: loadFile)
                var old: TaskSet?
                if let previous {
                    // An earlier round that can't be read is not "the first task graph": diffing
                    // against nothing would call every task added.
                    guard case .success(let set)? = TaskSet.load(checkpoint: previous, loadFile: loadFile) else {
                        message = "The tasks before this round couldn't be read."
                        return
                    }
                    old = set
                }
                // The first task set has nothing before it: every task is new.
                let diff = TaskSetDiff(from: old ?? TaskSet(changeSet: ChangeSet(graphObservedAt: .distantPast, ops: []), graph: nil), to: current)
                taskChanges = TaskChangesLoaded(overlay: diff.overlay(current), diff: diff, current: current, previousSet: old,
                                                checkpoint: checkpoint, previous: old == nil ? nil : previous)
            }
        }
    }

    /// The newest task set at or before `checkpoint`, nil when there is none or it can't be read.
    private func loadArchTasks(upTo checkpoint: Int) -> TaskSet? {
        guard let id = TaskSet.latestWithChangeSet(upTo: checkpoint, tape: tape, loadFile: loadFile),
              case .success(let set)? = TaskSet.load(checkpoint: id, loadFile: loadFile) else { return nil }
        return set
    }

    /// A chip on an architecture block selects its task in the inspector, as a click in the task views does.
    private func selectArchTask(_ id: String) {
        if let installed = ArchTaskChips.select(id, tasks: archTasks, focus: hooks.tasks ?? ownTaskFocus) { archInstalled = installed }
    }

    /// What the editor loads for `checkpoint`: the newest plan queued for it, whoever queued it —
    /// a hand edit, or a thread's accept that came later and was composed on it (and so supersedes
    /// it) — else the plan on disk. Without the service's queue (renders, tests), the router's own
    /// last send stands in for it: reloading from disk before the runner applied it would offer
    /// the pre-edit plan back as if it were news.
    static func planToShow(checkpoint: Int, tape: Tape, loadFile: (Int, String) -> Data?,
                           queued: ((Int) -> String?)?, sent: [Int: String]) -> String? {
        if let queued, let plan = queued(checkpoint) { return plan }
        if queued == nil, let plan = sent[checkpoint] { return plan }
        return PlanSection.effectivePlan(checkpoint: checkpoint, tape: tape, loadFile: loadFile)
    }

    private func reload(_ key: ShapingModel.ViewerKey) {
        let navigated = loadedSelection.map { $0 != selection } ?? false
        loadedSelection = .some(selection)
        guard var checkpoint = key.checkpoint else {
            message = "No rounds yet."
            return
        }
        defer { loadedMode = key.mode }
        guard key.mode == .plan else {
            message = nil
            guard key.mode == .diff else {
                loadTasks(key.mode, checkpoint: checkpoint)
                return
            }
            if selection == nil, let head = PlanSection.planHead(tape: tape, loadFile: loadFile) { checkpoint = head }
            guard let round = ShapingModel.roundDiff(checkpoint: checkpoint, in: tape, loadFile: loadFile) else {
                message = "No plan at this checkpoint."
                return
            }
            diff = round
            // A heatmap cell names its section; choosing a round, or the mode, opens at the
            // round's first change. A head landing while the diff is open moves nothing.
            if let focus = pendingFocus {
                diffJump = PlanJump(section: focus.section, seq: (diffJump?.seq ?? 0) + 1)
            } else if navigated || loadedMode != .diff {
                diffJump = PlanJump(section: nil, seq: (diffJump?.seq ?? 0) + 1)
            }
            pendingFocus = nil
            return
        }
        // Following the head, the plan follows the newest checkpoint WITH a plan: an encode or
        // polish checkpoint carries a change set, and resolving to it literally made the
        // editor vanish into "No plan at this checkpoint" the moment encoding began.
        if selection == nil, let head = PlanSection.planHead(tape: tape, loadFile: loadFile) { checkpoint = head }
        guard let plan = Self.planToShow(checkpoint: checkpoint, tape: tape, loadFile: loadFile, queued: hooks.queuedPlan,
                                         sent: router.sent) else {
            message = "No plan at this checkpoint."
            return
        }
        message = nil
        archTasks = plan.contains("fd-arch") ? loadArchTasks(upTo: checkpoint) : nil
        if generated[checkpoint] == nil {
            generated[checkpoint] = ShapingModel.planText(checkpoint: checkpoint, in: tape, loadFile: loadFile)
        }
        let loaded = Loaded(checkpoint: checkpoint, text: plan,
                            editable: !readOnly && checkpoint == PlanSection.planHead(tape: tape, loadFile: loadFile))
        if shown == nil {
            shown = loaded
            text = plan
        } else if loaded.checkpoint == shown?.checkpoint, loaded.text == text {
            shown = loaded
            incoming = nil
        } else {
            // A new head: the editor decides whether it can take it now (`EditPolicy`) or must
            // hold it behind the banner. A round the human chose is never held — the editor
            // commits their edit to its own checkpoint and loads the choice.
            incomingIsNavigation = navigated
            incomingIsAccept = !navigated && loaded.checkpoint == shown?.checkpoint
            incoming = loaded
        }
    }
}

/// A request to show `checkpoint`'s Diff vs Previous scrolled to `section` — sent by a heatmap
/// cell. `seq` makes a second click on the same cell a new request, so it scrolls back there.
struct PlanFocus: Equatable {
    var checkpoint: Int
    var section: String?
    var seq: Int
}

/// "Revert all 3 edits?" under the chip — Revert destructive and deliberately not the default
/// button, so Return can't throw away a plan's worth of edits; Esc cancels.
private struct RevertAllConfirmation: View {
    let prompt: String
    let onRevert: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(prompt).font(.callout.weight(.semibold))
            Text("⌘Z brings them back.").font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button("Cancel", role: .cancel, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Revert", role: .destructive, action: onRevert)
                    .accessibilityIdentifier("plan-edit-revert-all-confirm")
            }
            .controlSize(.small)
        }
        .padding(12)
        .frame(width: 220)
    }
}
