import Combine
import IntakeKit
import SwiftUI

/// The right-hand pane of `ProjectView`'s Intakes split, one selected `Intake` at a time: one
/// calm scrolling document (spec §3, Direction D) — the header, the answered Clarifications, the
/// stage's live card or body, the plan while shaping — over a pinned action bar, with the
/// inspector on the trailing edge. From review on the task views take the document's place, with
/// the plan, its diff and the task changes a tab away, over the review or released bar (spec §7.1).
/// `DetailLayout` decides which parts show and what the bars say; this view lays them out and
/// wires them to the service.
///
/// **What redraws when.** The running round's seats change about once a second; they publish on
/// this intake's channel of `service.seats`, which only `SeatReader`s observe — the live card,
/// the pinned block and the seat inspector. Everything else here re-evaluates on the service's own, rarer publishes, and
/// the header, the Clarifications and the plan are `Equatable` views on plain values, so even
/// then they redraw only when what they show changed (`RenderProbe` counts it in tests).
struct IntakeDetailView: View {
    /// Observed, not just held: a tape advancing changes `service.tapes` without changing
    /// `intake`, and a plain `let` would let SwiftUI skip this body on exactly that update.
    /// Seat beats are not among its publishes (`SeatFeed`).
    @ObservedObject var service: IntakeService
    let intake: Intake
    /// Opens the launch sheet for the tasks this intake released (L3-S). Nil hides the button.
    var onRunTasks: (([String]) -> Void)? = nil
    /// The project's swarm, whose state and controls a released intake's header carries. nil
    /// (Flight Control not built yet, a test) leaves Run Tasks… alone there.
    var swarm: SwarmService? = nil
    /// Flight Control's live ETAs, whose snapshot for this intake the task views show once it is
    /// released. nil (a test) shows each task's own estimate only.
    var etaCoordinator: ETACoordinator? = nil
    /// Per project, held by `IntakeService` (`inspectorShown(forProject:)`); `ProjectView`'s
    /// toolbar button (⌥⌘I) toggles it, and Edit in Inspector and the notes open it.
    @Binding var showsInspector: Bool
    /// What the inspector column is actually handed — `showsInspector`, except that a close
    /// pressed while the column is still opening is held until the open is done
    /// (`presentColumn`). Seeded from `showsInspector`: `ProjectView` keys this view on the
    /// intake's id, so a project coming back with its inspector open starts with it open.
    @State private var columnPresented: Bool
    /// When the column was last asked to open, which is what dates the open animation.
    @State private var columnOpenedAt: Date?
    /// Bumped by every `presentColumn`, so a held close acts only if nothing has asked for the
    /// column since it was held (`presentColumn`).
    @State private var columnGeneration = 0

    /// Answer drafts for `.needsAnswers`, one per presented question and in the same order. Reloaded via `.task(id:)` below whenever the question set changes — the
    /// same `IntakeDetailView` instance lives across a `needsAnswers` → `triaging` →
    /// `needsAnswers` round trip (selection doesn't change), so a plain `@State` seeded
    /// once at init would still hold the previous round's drafts. Mirrored to
    /// `answer-drafts.json` through the service so a relaunch (a release swap) keeps them.
    @State private var structuredAnswers: [StructuredAnswer] = []
    /// Why the last Send took nothing (`IntakeService.AnswerRefusal`), in words, under the form;
    /// cleared by the next edit. Dropped silently, a refused Send looked like a Send that did
    /// nothing.
    @State private var answerRefusal: String?
    @State private var selectedPreset: Preset = .bead
    /// Indices into `intake.exchanges` whose Clarifications section is open. Collapsed by
    /// default: answered rounds are there to look back at, not to push the live work down.
    @State private var expandedRounds: Set<Int>
    /// Whether the header's request disclosure shows the whole intent. Collapsed by default and
    /// kept per intake the same way `expandedRounds` is: `ProjectView` keys this view on the
    /// intake's id, so another row starts closed and coming back starts closed again.
    @State private var requestExpanded: Bool
    /// Whether the answered rounds show, once triage is done: the header's Triage link toggles
    /// them. Before that they always show, since there is no link yet to open them with.
    @State private var clarificationsShown: Bool
    @State private var confirmingDiscard = false
    /// Stop asks first (`PlanningActions.shaping`): set by the bar's key and ⌘. alike.
    @State private var confirmingStop = false
    /// The config `startShaping` hands to `beginShaping` — `nil` until the preset's expansion
    /// seeds it. `beginShaping` rather than `choose` so the edited config is what actually runs.
    @State private var editedConfig: RoundConfig?

    /// The checkpoint the plan section shows; nil follows the plan head. The board, the round
    /// cards and the control bar's Back all move it.
    @State private var selectedCheckpoint: Int?
    /// The finished round whose detail panel is open under the round cards (`FinishedRounds`);
    /// nil for none. Here rather than in the strip so it outlives the live card's 1 Hz redraws,
    /// and per intake like the rest: `ProjectView` keys this view on the intake's id.
    @State private var openRound: Int?
    /// The seat the inspector details (`LiveSeat.id`) — the Rounds mode drilled in on it.
    @State private var selectedSeat: String?
    /// The Rounds section a round's stack last asked the inspector to show, which the inspector
    /// scrolls to and briefly marks (`showRoundConfig`). A fresh value per click, so clicking the
    /// same round twice scrolls back to it.
    @State private var roundsReveal: RoundsReveal?
    /// The round picked in the Rounds timeline, shared both ways with the main view: a chip
    /// clicked on a card or the live header picks it there, a chip picked there shows its round
    /// here, and a card or board pick moves it. Plain view state on purpose — nothing above this
    /// pane and no menu reads it, so a pick redraws the pane and nothing app-wide.
    @State private var roundPick: RoundTimeline.Selection?
    /// A fresh value each time a chip picked in the inspector asks the document to bring the
    /// live card (and its round cards) into view.
    @State private var mainReveal: UUID?
    /// The seat rows' headline holds, shared with the seat inspector so it never says what the
    /// row is still holding back (`DwellBank.peek`). A fresh bank per intake (`bindNotes`).
    @State private var dwell = DwellBank()
    /// The play button being hovered, shared by the control bar and the board so both preview
    /// the same stop.
    @State private var preview: PlayMode?
    /// The plan's notes (spec §7.3), shared by the editor, its selection toolbar and the rail.
    /// `@State`, not `@StateObject`: this body must not re-render on every draft keystroke or
    /// scroll beat — only the views that draw notes observe it.
    @State private var notes = PlanNotesController()
    /// The task shown in the plan area's task views and the inspector's Task mode. `@State` for
    /// the same reason as `notes`: only the inspector and the task views observe it, so a click
    /// on a task never re-renders this body.
    @State private var taskFocus: TaskFocusModel
    /// The plan section being read, for the pinned board's breadcrumb (`PlanReadingPosition`).
    @State private var reading = PlanReadingPosition()
    /// Whether the control bar and board have scrolled above the document's top edge and are
    /// drawn pinned under the toolbar instead — see `pinnedBar`.
    @State private var pinned = false
    /// The bar-and-board block's height as last laid out in the card, so the card can hold
    /// exactly that much room while the block is pinned.
    @State private var barHeight: CGFloat = 0
    @State private var boardHeight: CGFloat = 0
    /// The open heatmap's share of `boardHeight` — the pinned copy never draws it, so the height
    /// the pinned block covers leaves it out (`DetailLayout.pinnedBlockHeight`).
    @State private var heatmapHeight: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.undoManager) private var undoManager
    /// Derived from files, so kept rather than re-read on every service publish (a running
    /// round publishes about once a second): see `refreshDerived`.
    @State private var summary: [ProgressItem] = []
    @State private var planHead: Int?
    /// The head plan's `fd-arch` blocks, read when the derived state refreshes.
    @State private var archDiskBody: String?
    /// The section heatmap under the board (spec §8.3): nil while closed.
    @State private var heatmap: HeatmapFocus?
    /// What the plan was last asked to show by a heatmap cell (`PlanSection.focus`): the diff it
    /// opens scrolls the page to the section's first change (`PlanJump`).
    @State private var planFocus: PlanFocus?
    /// The tape read from disk once the intake is past shaping (`service.tapes` drops it), for
    /// the read-only final plan. Re-read with the other derived values.
    @State private var finalTape: Tape?
    /// The review's read of the live graph (`IntakeService.reviewModel`): drift, titles and the
    /// export, for the review bar and the task views. Kept across a failed re-read.
    @State private var review: ReleaseReview?
    /// The last read came back empty.
    @State private var reviewFailed = false
    /// Bumped by the review bar's Retry, which re-runs the read.
    @State private var reviewRetry = 0
    /// From review on, the tasks the task views draw: the change set over the triage graph, with
    /// drift and drops (`TaskSet.review`). Rebuilt when one of those changes, not per redraw.
    @State private var reviewTasks: TaskSet?
    /// Before review, the tasks the plan stands on so far (`IntakeService.workingTasks`), for the
    /// Needs inspector alone; re-read with the derived state when a round finishes.
    @State private var workingTasks: TaskSet?
    /// Released only: task id → its swarm agent's block (`SwarmService.blockers(project:)`).
    @State private var blockers: [String: TaskBlocker] = [:]
    /// Once released, the released tasks' live snapshots while the Tasks view is on screen
    /// (`ReleasedTaskWatcher`); nil until the first read lands. Kept when the view leaves.
    @State private var liveTasks: [String: BeadSnapshot]?
    /// The dependency edges read with `liveTasks`, so the Needs inspector sees a need filed mid-run.
    @State private var liveEdges: Set<DepEdge> = []
    /// Released only: this intake's project ETA as its swarm runs (`ETACoordinator.snapshots`).
    @State private var etaSnapshot: ETASnapshot?
    /// Released with no swarm running it: what its swarms' logs say the tasks took
    /// (`IntakeService.loggedActuals`), so a done task keeps its actual once the swarm stops.
    @State private var loggedActuals: TaskActuals?
    /// Before release: the review's tasks simulated at their auto cap (`IntakeService.reviewETA`).
    @State private var reviewETA: ETAResult?
    /// The estimate history the inspector shows, read once per snapshot (`estimateHistory()`).
    @State private var historyCache = EstimateHistoryCache()
    /// The pane tab the human last chose here from review on, as `IntakeService` keeps it.
    @State private var paneTabChoice: ShapingModel.ViewerMode?
    /// The Tasks tab's header at its full height, measured, so its box is exactly as tall as it
    /// (`takeoverHeader`) up to the cap.
    @State private var takeoverHeaderHeight: CGFloat?
    private let reviewExpanded: Bool
    /// The document's own scroll view, which the pinned block hands its wheel events to.
    @State private var documentScroll = DocumentScroll()
    /// Opens the CONVERGENCE cell's card without a hover — for offscreen renders.
    private let opensConvergenceCard: Bool

    /// `review` seeds the review's drift read rather than waiting on its `.task` — only renders
    /// pass one: `reviewModel()` hops off the main actor for its `br` reads, and an offscreen
    /// render's `RunLoop.run(until:)` pumping never redelivers the hop back, so the bar would
    /// otherwise draw its "checking" state. `reviewExpanded` opens the review bar's details.
    init(service: IntakeService, intake: Intake,
         onRunTasks: (([String]) -> Void)? = nil, swarm: SwarmService? = nil, etaCoordinator: ETACoordinator? = nil,
         showsInspector: Binding<Bool> = .constant(false), expandedRounds: Set<Int> = [], requestExpanded: Bool = false,
         selectedSeat: String? = nil,
         heatmap: HeatmapFocus? = nil, opensConvergenceCard: Bool = false,
         review: ReleaseReview? = nil, reviewExpanded: Bool = false,
         liveTasks: [String: BeadSnapshot]? = nil, taskFocus: TaskFocusModel = TaskFocusModel()) {
        _heatmap = State(initialValue: heatmap)
        self.opensConvergenceCard = opensConvergenceCard
        self.service = service
        self.intake = intake
        self.onRunTasks = onRunTasks
        self.swarm = swarm
        self.etaCoordinator = etaCoordinator
        _review = State(initialValue: review)
        _liveTasks = State(initialValue: liveTasks)
        _taskFocus = State(initialValue: taskFocus)
        self.reviewExpanded = reviewExpanded
        _paneTabChoice = State(initialValue: service.paneTab(intake.id))
        _showsInspector = showsInspector
        _columnPresented = State(initialValue: showsInspector.wrappedValue)
        _expandedRounds = State(initialValue: expandedRounds)
        _clarificationsShown = State(initialValue: !expandedRounds.isEmpty)
        _requestExpanded = State(initialValue: requestExpanded)
        _selectedSeat = State(initialValue: selectedSeat)
    }

    private static let scrollSpace = "intake-document"

    private enum Metrics {
        static let margin: CGFloat = 20
        /// `LiveCard`'s own padding: the pinned copy of the bar sits at the card's inset, so it
        /// lands exactly where the card's copy left off.
        static let cardInset: CGFloat = 14
        /// How much the pinned block is taken to cover before its first measurement.
        static let pinnedEstimate: CGFloat = 300
    }

    var body: some View {
        let _ = RenderProbe.hit("detail")
        let sections = DetailLayout.sections(for: intake.state, hasClarifications: !answeredRounds.isEmpty)
        VStack(spacing: 0) {
            // In a reader, which takes the room it is offered and asks for none, in every state:
            // what is pinned over the bars must never be taller than the window. Under
            // `.inspector` the pane is sized from its content, and a pinned header with the
            // plan under it (larkOS: a long request, its questions, a 143-line plan) ran past
            // the window — the whole window's content, both sidebars with it, was pushed up out
            // of reach and stayed up under the toolbar after the plan was left.
            GeometryReader { proxy in
                Group {
                    // Tasks and Task Changes alike: the task views fill the pane under the
                    // header; only the Plan and Diff tabs read as a page.
                    if sections.contains(.tasksOrPlan) && (paneTab == .taskGraph || paneTab == .taskChanges) {
                        taskTakeover(sections, height: proxy.size.height)
                    } else {
                        // Every other tab, and every state before review: one scrolling page,
                        // the header at its top and the tabs in the plan's own row.
                        document(sections)
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            }
            // Pinned outside the ScrollView so the way forward (and out) is always in reach,
            // however long the questions or the plan run.
            if sections.contains(.actionBar) {
                Divider()
                actionBar
            }
            if sections.contains(.reviewBar) {
                Divider()
                ReviewBar(service: service, intake: intake, review: review, loadFailed: reviewFailed,
                          expanded: reviewExpanded,
                          // A review finishing a partial release has tasks in br already: nothing to discard.
                          onDiscard: DetailLayout.closeAction(for: intake.state) != nil && intake.priorRelease == nil
                              ? { confirmingDiscard = true } : nil,
                          onNextDrifted: showNextDrifted, onRetry: { reviewRetry += 1 }, eta: reviewETA, tasks: taskFocus, swarm: swarm)
            }
            if sections.contains(.releasedBar) {
                Divider()
                ReleasedBar(record: intake.release, counts: liveTasks == nil ? [:] : reviewTasks?.statusCounts ?? [:], eta: etaSnapshot, primaryKey: DetailLayout.primaryKey(for: intake.state),
                            onRunTasks: nil,
                            onFinishRelease: intake.state == .partiallyReleased
                                ? { [service, id = intake.id] in service.resumeRelease(id) } : nil,
                            onDismiss: { [service, undoManager, id = intake.id, project = intake.projectPath] in
                                guard service.dismissReleased(id) else { return }
                                undoManager?.registerUndo(withTarget: service) { service in
                                    service.unarchive(id)
                                    service.select(id, inProject: project)
                                }
                                undoManager?.setActionName("Archive Plan")
                            })
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityIdentifier("intake-detail")
        .confirmationDialog("Discard this intake?", isPresented: $confirmingDiscard, titleVisibility: .visible) {
            Button("Discard", role: .destructive) { service.discard(intake.id) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It leaves the list. Nothing already written to tasks is undone.")
        }
        .task(id: ReviewKey(id: intake.id, state: intake.state, confirmed: intake.confirmedDrift,
                            patch: intake.reviewPatch, retry: reviewRetry)) { await loadReview() }
        // Another intake's snapshots must not colour this one's tasks.
        .onChange(of: intake.id) { liveTasks = nil; liveEdges = [] }
        .onChange(of: reviewTasksKey, initial: true) { refreshReviewTasks(); refreshReviewETA(); refreshLoggedActuals() }
        .onReceive(etaCoordinator?.$snapshots.map { $0[intake.id] }.removeDuplicates().eraseToAnyPublisher()
                   ?? Empty().eraseToAnyPublisher()) { etaSnapshot = $0; refreshLoggedActuals() }
        // Swarm agents that said BLOCKED: — the badge on their cards and the inspector's form.
        .onReceive(swarm?.$revision.map { _ in () }.eraseToAnyPublisher() ?? Empty().eraseToAnyPublisher()) { refreshBlockers() }
        .onChange(of: intake.state) { refreshBlockers() }
        // Review is over (released, discarded, sent back): its undo steps go from the menu. A
        // release refused before writing lands back in review, so `.releasing` keeps them.
        .onChange(of: intake.state) { old, new in
            if [.review, .releasing].contains(old), ![.review, .releasing].contains(new) {
                TaskEditActions.forgetUndo(intake.id, in: undoManager)
            }
        }
        // Leaving the intake (another one, another project; the pane is keyed on the id) takes
        // its steps too: ⌘Z elsewhere must not restore a drop here, unseen.
        .onDisappear { TaskEditActions.forgetUndo(intake.id, in: undoManager) }
        .inspector(isPresented: inspectorPresented) {
            inspector
                .inspectorColumnWidth(min: 300, ideal: 440, max: 640)
        }
        // The Run menu's target, per window, not per focus: nothing in the document takes focus
        // on a click (the transport keys are plain buttons), and a focus-scoped value left its
        // items dark the whole time a run was on screen. A registry the AppKit menu reads on demand,
        // never a focused value, whose every change rebuilt the menu bar (`RunMenuController`).
        // One modifier with an optional value, not one per branch: switching branches gave the
        // pane a new identity each time the run started or stopped, resetting the state below.
        .background(PaneMenuAnchor(registry: PaneMenus.planning, value: planningActions))
        // Esc closes the heatmap from anywhere in the pane, not only while it holds focus: a
        // click into the plan moves focus to the editor, and the map stayed open under it.
        // The round panel likewise, once no heatmap is open over it.
        .onExitCommand(perform: heatmap != nil ? { heatmap = nil }
                       : openRound != nil ? { withAnimation(reduceMotion ? nil : .smooth(duration: 0.3)) { openRound = nil } }
                       : nil)
        // Stop is destructive, so neither its key nor ⌘. acts without this (spec §2). Cancel is
        // the default: a Return on a reflex ⌘. must not throw the round away.
        .confirmationDialog("Stop the run?", isPresented: $confirmingStop, titleVisibility: .visible) {
            Button("Stop", role: .destructive) { [service, id = intake.id] in service.send(id, .stop) }
            Button("Cancel", role: .cancel) {}.keyboardShortcut(.defaultAction)
        } message: {
            Text(PlanningActions.stopMessage(tape: tape ?? .empty))
        }
        .onChange(of: derivedKey, initial: true) { refreshDerived() }
        .onChange(of: intake.id, initial: true) { bindNotes() }
        .onChange(of: showsInspector, initial: true) { _, shown in presentColumn(shown) }
        .onChange(of: service.notes(intake.id), initial: true) { _, onTape in notes.tapeNotes = onTape }
        // Choosing a seat is asking the inspector about the run: the switch to Rounds is made
        // here, in the open, by the click — the segmented control moves with it — where focus
        // used to swap the column's content with nothing on screen saying so.
        .onChange(of: selectedSeat) { _, seat in if seat != nil { showInspector(.rounds) } }
        // Likewise a task chosen in any task view: the inspector shows it.
        .onReceive(taskFocus.$focus.removeDuplicates()) { id in if id != nil { showInspector(.task) } }
        // View ▸ Inspector's target, in a registry the AppKit menu reads on demand — never a
        // focused value, whose every change rebuilt the menu bar (`PaneMenuRegistry`).
        .background(PaneMenuAnchor(registry: PaneMenus.inspector, value: inspectorModeActions))
        // An open round panel follows the plan's round when the board, ⌘[ or a banner moves
        // it: a panel describing one round over a plan showing another reads as a stale pane.
        .onChange(of: selectedCheckpoint) { _, checkpoint in
            // The plan moved to a round (a card, the board, ⌘[): the inspector's pick follows,
            // so its chip and the card picked here are the same round.
            if let tape, let pick = RoundTimeline.selection(forPlanCheckpoint: checkpoint, in: tape, config: intake.roundConfig), pick != roundPick {
                roundPick = pick
            }
            guard openRound != nil, let round = checkpoint ?? tape?.head?.id, round != openRound else { return }
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.3)) { openRound = round }
        }
    }

    /// The scrolling document every state but the review's Tasks side reads as.
    private func document(_ sections: [DetailLayout.Section]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    headerBlock(sections)
                    if sections.contains(.liveCard) { liveCard.id(Self.cardAnchor) }
                    if sections.contains(.stageBody) { stageBody }
                    if sections.contains(.plan) { planSection() }
                    // From review on, every tab but Tasks: the final plan, its diff, or its
                    // task changes, under the same tabs.
                    if sections.contains(.tasksOrPlan) { planSection() }
                }
                .padding(.horizontal, Metrics.margin)
                .padding(.vertical, 18)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .background(DocumentScrollAnchor(scroll: documentScroll))
            }
            .coordinateSpace(name: Self.scrollSpace)
            .onPreferenceChange(BarGeometryKey.self, perform: barMoved)
            // An overlay, not `.safeAreaInset`: an inset changes the scroll view's content
            // insets, which moves the very geometry the pin is decided from — pinning would
            // unpin it, and the block would flicker at the threshold.
            .overlay(alignment: .top) { pinnedBar }
            // The heatmap lives in the card's board, never the pinned copy's: opened
            // while the block is pinned (the cell on the pinned bar, the Run menu), it
            // would open out of sight, so the document brings the card to it.
            // A chip picked in the inspector: its round's card or the live header is in the
            // live card, which may be scrolled out of sight under the plan.
            .onChange(of: mainReveal) { _, reveal in
                guard reveal != nil else { return }
                withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo(Self.cardAnchor, anchor: .top) }
            }
            .onChange(of: heatmap == nil) { _, closed in
                guard !closed, pinned else { return }
                withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo(Self.cardAnchor, anchor: .top) }
            }
        }
    }

    /// The header and the answered rounds, atop the document and the takeover alike. A
    /// released intake's header also carries its project's swarm: Run Tasks… before one runs,
    /// its state, controls and trouble after.
    @ViewBuilder
    private func headerBlock(_ sections: [DetailLayout.Section]) -> some View {
        let linked = sections.contains(.clarifications) && summary.contains { $0.label == ProgressSummary.triageLabel }
        HStack(alignment: .top, spacing: 16) {
            DetailHeader(state: intake.state, status: service.displayStatus(intake),
                         needsYou: service.executionAttention.contains(intake.id), title: IntakeTitle(intake: intake), intent: intake.intent, namedPaths: intake.namedPaths, summary: summary,
                         requestShown: requestExpanded, clarificationsLinked: linked,
                         clarificationsShown: clarificationsShown,
                         setRequestShown: { requestExpanded = $0 }, setClarificationsShown: { clarificationsShown = $0 })
                .equatable()
            if intake.state == .released || intake.state == .partiallyReleased {
                IntakeSwarmSlot(swarm: swarm, project: intake.projectPath, intake: intake.id, status: service.displayStatus(intake),
                                tasks: intake.release?.idMap.values.sorted() ?? [], onRunTasks: onRunTasks)
            }
        }
        if sections.contains(.clarifications) && (!linked || clarificationsShown) {
            ClarificationsSection(exchanges: intake.exchanges, expanded: expandedRounds,
                                  setExpanded: { index, open in
                                      if open { expandedRounds.insert(index) } else { expandedRounds.remove(index) }
                                  })
                .equatable()
        }
    }

    // MARK: - Pane tabs

    /// The takeover's tab (`DetailLayout.paneTab`): Tasks unless the human chose another here,
    /// and always Tasks for a single task.
    private var paneTab: ShapingModel.ViewerMode {
        DetailLayout.paneTab(stored: paneTabChoice, preset: intake.chosenPreset)
    }

    private func show(_ tab: ShapingModel.ViewerMode) {
        paneTabChoice = tab
        service.setPaneTab(tab, for: intake.id)
    }

    /// The tabs from review on, shared by the task views' toolbar and the plan's row; nil for a
    /// single task, which has only its task to show.
    private var paneTabs: Binding<ShapingModel.ViewerMode>? {
        guard DetailLayout.showsPlanToggle(preset: intake.chosenPreset) else { return nil }
        return Binding(get: { paneTab }, set: { show($0) })
    }

    /// The header and answered rounds over the Tasks tab, then a divider: as tall as it is up to
    /// `DetailLayout.pinnedHeaderShare` of the pane, then scrolling inside that, so an open
    /// request or a long round of questions never squeezes the task views out.
    @ViewBuilder
    private func takeoverHeader(_ sections: [DetailLayout.Section], height: CGFloat) -> some View {
        let header = VStack(alignment: .leading, spacing: 14) { headerBlock(sections) }
            .padding(.horizontal, Metrics.margin)
            .padding(.top, 18)
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        ScrollView {
            header.background(GeometryReader { Color.clear.preference(key: TakeoverHeaderHeightKey.self, value: $0.size.height) })
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: min(takeoverHeaderHeight ?? 120, height * DetailLayout.pinnedHeaderShare))
        .onPreferenceChange(TakeoverHeaderHeightKey.self) { takeoverHeaderHeight = $0 }
        Divider()
    }

    /// From review on, the Tasks side: the header and the toggle over the task views, which fill
    /// the pane down to the bar (spec §7.1). Not in the document's scroller: the graph pans and
    /// zooms on its own, and a page scrolling around it would fight it for the wheel.
    private func taskTakeover(_ sections: [DetailLayout.Section], height: CGFloat) -> some View {
        VStack(spacing: 0) {
            takeoverHeader(sections, height: height)
            Group {
                if paneTab == .taskChanges {
                    // The final round's task changes, in the same room as Tasks.
                    planSection(fills: true)
                } else if let reviewTasks, !reviewTasks.nodes.isEmpty {
                    // A running task's elapsed time (and its turning orange) moves a minute at a time.
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        TaskViews(set: reviewTasks, mode: service.taskViewMode(intake.id) ?? TaskViewState.defaultMode(for: intake.state),
                                  focus: taskFocus, editing: editActions, eta: taskETA(now: context.date),
                                  onModeChange: { [service, id = intake.id] in service.setTaskViewMode($0, for: id) },
                                  tabs: paneTabs)
                    }
                    .task(id: releasedWatchKey) { await watchReleasedTasks() }
                } else {
                    InspectorPlaceholder(title: "No Tasks", message: "This change set writes no tasks.")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// What the review's tasks are built from; the set is rebuilt only when this moves.
    private var reviewTasksKey: ReviewTasksKey? {
        guard DetailLayout.planIsFinal(for: intake.state), let amendments = service.amendments(intake.id) else { return nil }
        // Drift is the review's question; once released it is answered, and its marks would
        // only read as trouble that is no longer there.
        let drift = intake.state == .review ? review?.drift ?? [:] : [:]
        return ReviewTasksKey(id: intake.id, amendments: amendments, drift: drift, live: liveTasks,
                              idMap: intake.release?.idMap ?? [:], partial: intake.state == .partiallyReleased,
                              blocked: Set(blockers.keys))
    }

    /// Reads the project's blocked swarm tasks; a released intake's only, since only those run.
    private func refreshBlockers() {
        let next = (intake.state == .released || intake.state == .partiallyReleased)
            ? swarm?.blockers(project: intake.projectPath) ?? [:] : [:]
        if next != blockers { blockers = next }
    }

    /// Which released intake's Tasks view is on screen, or nil in any other state. `.task(id:)`
    /// starts the watch with the view and ends it when the view leaves, so Tasks to Plan stops it.
    private var releasedWatchKey: ReleasedWatchKey? {
        guard intake.state == .released || intake.state == .partiallyReleased, let release = intake.release else { return nil }
        return ReleasedWatchKey(id: intake.id, idMap: release.idMap)
    }

    /// Reads the released tasks' live status for as long as the Tasks view or the Needs inspector
    /// stays up, then stops.
    private func watchReleasedTasks() async {
        guard releasedWatchKey != nil, reviewTasks != nil else { return }
        let ids = service.releasedWatchIDs(intake.id, graph: service.triageGraph(intake.id))
        let watcher = service.releasedTaskWatcher(project: intake.projectPath, ids: ids)
        // The last read stays up after the watch ends: the bar's gauge still reads true on Plan.
        await watcher.follow { live, edges in
            liveEdges = edges
            liveTasks = live
        }
    }

    /// The Needs inspector's watch: a released intake's, while the inspector shows Needs.
    private var needsWatchKey: ReleasedWatchKey? { inspectorMode == .needs && showsInspector ? releasedWatchKey : nil }

    /// The tasks the needs are read from: the review's from review on, else the working change set.
    private var needsTasks: TaskSet? { DetailLayout.planIsFinal(for: intake.state) ? reviewTasks : workingTasks }

    /// The plan's human needs: the change set's before release, the live graph's after it (nothing
    /// to list until the first live read lands).
    private var needItems: [NeedItem] {
        guard let reviewTasks = needsTasks else { return [] }
        let live = isReleased ? liveTasks.map { GraphSnapshot(beads: $0, edges: liveEdges) } : nil
        return NeedQueue.items(tasks: reviewTasks, live: live)
    }

    /// A task's title for a need's "Blocks" chip: its own, else its id.
    private func needTaskTitle(_ id: String) -> String {
        reviewTasks?.nodes.first { $0.taskID == id || $0.id == id }?.title ?? id
    }

    private var needActions: NeedActions {
        let (service, id) = (service, intake.id)
        return NeedActions(
            open: { [taskFocus] task in
                // The views focus a task by its node id; a released task's live id is its release id.
                taskFocus.focus = taskFocus.tasks?.nodes.first { $0.taskID == task || $0.id == task }?.id ?? task
                showInspector(.task)
            },
            markMet: { await service.markNeedMet($0, intake: id, note: $1) },
            check: { await service.checkNeed($0, intake: id) },
            notNeeded: { await service.markNeedNotNeeded($0, intake: id, reason: $1) },
            merge: { await service.mergeNeed($0, into: $1, intake: id) },
            addNote: { await service.addNeedNote($0, intake: id, note: $1) })
    }

    /// The change set over the triage graph — the graph its tasks were written against — with the
    /// review's drift and drops, and, after a send-back, what its Revise round changed marked
    /// "revised" (spec §7.5). Released states draw the same, read-only; live status is Task 15.
    private func refreshReviewTasks() {
        guard let key = reviewTasksKey else {
            reviewTasks = nil
            return
        }
        if intake.state == .released || intake.state == .partiallyReleased {
            reviewTasks = service.releasedTaskSet(intake.id, graph: service.triageGraph(intake.id), live: key.live, blocked: key.blocked)
            return
        }
        let set = TaskSet.review(amendments: key.amendments, graph: service.triageGraph(intake.id), drift: key.drift,
                                 live: key.live, idMap: key.idMap, partial: key.partial)
        let marked = key.blocked.isEmpty ? set : set.markingAgentBlocked(key.blocked)
        reviewTasks = service.reviseDiff(intake.id).map { IntakeService.markingRevised(marked, by: $0) } ?? marked
    }

    /// What the task views and the inspector show of the ETA: the snapshot once released, else
    /// the review's simulation; a task's own estimate when neither is there, with a stopped
    /// swarm's logged actuals.
    private func taskETA(now: Date, history: [EstimateChange] = []) -> TaskETA? {
        reviewTasks == nil ? nil : TaskETA(snapshot: etaSnapshot, review: reviewETA, actuals: loggedActuals,
                                           history: history, now: now)
    }

    /// Read when the tasks or the snapshot move (a cache hit unless a log file did), never per body.
    private func refreshLoggedActuals() {
        loggedActuals = isReleased && etaSnapshot == nil ? service.loggedActuals(intake.id) : nil
    }

    private var isReleased: Bool { intake.state == .released || intake.state == .partiallyReleased }

    /// The review's tasks as the views show them (drift and drops in), simulated at their auto cap.
    private func refreshReviewETA() {
        let scaling = service.estimateScale(intake.id)
        reviewETA = reviewTasks.flatMap {
            isReleased ? nil : IntakeService.reviewETA($0, scaling: scaling)
        }
    }

    /// Every estimate change the plans made, for the inspector's task; only a released intake has any
    /// beyond its plan's, and it is read again only when the snapshot (a re-estimate) moves.
    private func estimateHistory() -> [EstimateChange] {
        guard isReleased else { return [] }
        let key = etaSnapshot?.tag ?? "-"
        if historyCache.key != key {
            historyCache.key = key
            historyCache.rows = service.estimateHistory(intake.id)
        }
        return historyCache.rows
    }

    /// The review's read of the live graph, again whenever a confirm or an edit changes the answer.
    /// A re-read waits out `reviewDebounce` first: a key change cancels this task, so a burst of
    /// edits reads once, after the last. A failed re-read keeps the last one on screen rather
    /// than blanking the bar.
    private func loadReview() async {
        guard intake.state == .review else { return }
        if review != nil { guard (try? await Task.sleep(for: Self.reviewDebounce)) != nil else { return } }
        let latest = await service.reviewModel(intake.id)
        // A newer edit cancelled this read; its answer is for a plan that is gone.
        guard !Task.isCancelled else { return }
        if let latest {
            review = latest
            reviewFailed = false
        } else {
            reviewFailed = true
        }
    }

    /// The review bar's drift count: the next drifted task, on the Tasks side, in the inspector's
    /// Task mode, where its Confirm and Drop are.
    private func showNextDrifted() {
        guard let reviewTasks, let review else { return }
        let model = ReviewBarModel(ops: service.reviewOps(intake.id), drift: review.drift, dropped: intake.droppedOps,
                                   confirmed: intake.confirmedDrift, titles: review.titles)
        guard let id = model.nextDriftedTask(after: taskFocus.focus, in: reviewTasks) else { return }
        show(.taskGraph)
        taskFocus.focus = id
        showInspector(.task)
    }

    /// What edits the review's tasks (spec §7.2–§7.4): in `.review` only, so every other state's
    /// task views and inspector stay read-only. Edits are undone through the window's undo manager.
    private var editActions: TaskEditActions? {
        guard intake.state == .review else { return nil }
        return TaskEditActions(service: service, intakeID: intake.id, undo: undoManager, review: review)
    }

    /// Quiet time after the last review edit before the review is read again (FOLLOWUPS:2567).
    static let reviewDebounce = Duration.milliseconds(300)

    /// How long the column's open animation is taken to run. It took about a second with the
    /// plan relaying out beside it (`ProjectViewInspectorLiveTests`, offscreen, a cold window);
    /// the rest is margin. A cold open slower than this can still lose a close.
    static let openSettle: TimeInterval = 1.2

    /// The column as `.inspector` is handed it. A close pressed while the column is still
    /// opening is lost two ways, and this guards the one `presentColumn` can't: AppKit finishes
    /// the open and writes `true` back over the human's close — ⌥⌘I or the toolbar hid the
    /// inspector and it came straight back. Nothing but this pane's own openers has a reason
    /// to open the column, so an open it reports while closed is that lost close: accept what
    /// it says, then close again, now that nothing is animating. A drag that collapses the
    /// column is a real close and lands as is.
    ///
    /// Known opposite gap, not handled: a reopen pressed while the column is still collapsing
    /// is undone when that collapse's late write-back of `false` lands. Label and column then
    /// agree that it's closed, so nothing is out of step, but the reopen is lost.
    private var inspectorPresented: Binding<Bool> {
        Binding(get: { columnPresented }, set: { shown in
            columnPresented = shown
            guard shown && !showsInspector else {
                showsInspector = shown
                return
            }
            // Through `presentColumn`, not straight to `false`: inside the open window this
            // write-back lands while the close is still held, and closing at once started a
            // collapse mid-open whose own late write-back of `false` then undid a reopen.
            DispatchQueue.main.async { presentColumn(showsInspector) }
        })
    }

    /// Follows `showsInspector` into the column, holding a close that arrives within
    /// `openSettle` of the open until that window ends. The other way the close is lost:
    /// `.inspector(isPresented:)` drops a `false` that lands mid-animation without a word —
    /// AppKit never writes back, so the write-back guard above never runs, and the toolbar
    /// said "Show Inspector" over a column that stayed open for good (6 s later, still open;
    /// a log in the binding's setter never fired). Re-sending `false` is no cure, since SwiftUI
    /// pushes a binding only on a change. The held close re-reads `showsInspector` when it
    /// fires, so a reopen in between cancels it rather than closing the column under it.
    /// It also checks that it is still the latest request (`columnGeneration`). Without that,
    /// an old hold could fire into a later open (a drag-collapse mid-open, then a reopen and
    /// a close) and close it early, inside that open's own window, where the `false` is
    /// dropped.
    private func presentColumn(_ shown: Bool) {
        columnGeneration += 1
        if shown {
            if !columnPresented { columnOpenedAt = Date() }
            columnPresented = true
            return
        }
        guard columnPresented else { return }
        let remaining = columnOpenedAt.map { Self.openSettle + $0.timeIntervalSinceNow } ?? 0
        guard remaining > 0 else {
            columnPresented = false
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining) {
            [$showsInspector, $columnPresented, $columnGeneration, generation = columnGeneration] in
            guard $columnGeneration.wrappedValue == generation, !$showsInspector.wrappedValue else { return }
            $columnPresented.wrappedValue = false
        }
    }

    // MARK: - Header

    /// Everything the header summary and Back's "plan head" depend on — what re-derives them.
    private var derivedKey: DerivedKey {
        DerivedKey(state: intake.state, exchanges: intake.exchanges.count,
                   checkpoints: tape?.checkpoints.map(\.id) ?? [],
                   triageFinished: service.triageActivity(intake.id)?.finished ?? false)
    }

    private func refreshDerived() {
        finalTape = DetailLayout.planIsFinal(for: intake.state) ? service.storedTape(intake.id) : nil
        workingTasks = DetailLayout.planIsFinal(for: intake.state) ? nil : service.workingTasks(intake.id)
        let tape = planTape ?? .empty
        let load: (Int, String) -> Data? = { [service, id = intake.id] in service.checkpointFile(id, checkpoint: $0, $1) }
        summary = ProgressSummary.line(intake: intake, tape: tape, triage: service.triageActivity(intake.id), loadFile: load)
            .map { ProgressItem(label: $0.label, detail: $0.detail) }
        planHead = PlanSection.planHead(tape: tape, loadFile: load)
        archDiskBody = planHead.flatMap { ArchInspectorSection.body(of: PlanSection.effectivePlan(checkpoint: $0, tape: tape, loadFile: load)) }
    }

    // MARK: - Live card

    private var tape: Tape? { service.tapes[intake.id] }
    /// The tape the plan section reads: the live one while shaping, the stored one after.
    private var planTape: Tape? { DetailLayout.planIsFinal(for: intake.state) ? finalTape : tape }

    @ViewBuilder
    private var liveCard: some View {
        switch intake.state {
        case .triaging:
            LiveCard.triage(intake: intake, activity: service.triageActivity(intake.id), pending: service.pending[intake.id])
        case .shaping:
            let tape = tape ?? .empty
            SeatReader(feed: service.seats, id: intake.id) { seats in
                let _ = RenderProbe.hit("liveCard")
                LiveCard.shaping(intake: intake, tape: tape, activities: seats.activities, records: seats.records,
                                 results: seats.results, pending: service.pending[intake.id],
                                 editConflict: service.editConflictNotice(intake.id, tape: tape, head: planHead),
                                 selectedRound: $selectedCheckpoint,
                                 openRound: $openRound,
                                 selectedSeat: $selectedSeat,
                                 dwell: dwell,
                                 showConfig: { showRoundConfig($0) },
                                 pickedRound: roundPick?.round,
                                 controlBar: { now in
                                     AnyView(inCard(.bar, height: barHeight) { controlBar(tape, now: now, seats: seats) })
                                 },
                                 board: { now in AnyView(inCard(.board, height: boardHeight) { board(tape, now: now, pinned: false) }) },
                                 halt: haltStatus(tape: tape, activities: seats.activities).map { AnyView(haltPanel($0, tape: tape)) })
            }
        default:
            EmptyView()
        }
    }

    /// The card's copy of the bar or board, or — while the block is pinned — a clear stand-in
    /// of the same height, so exactly one copy is ever live: two would each play the split-flap
    /// for a new value, and the one scrolled out of sight could spend the flap the visible one
    /// should have shown. Both report where they are, which is what decides the pin.
    private func inCard(_ part: BarGeometryKey.Part, height: CGFloat, @ViewBuilder content: () -> some View) -> some View {
        Group {
            if pinned { Color.clear.frame(height: height) } else { content() }
        }
        .background(GeometryReader { geo in
            let frame = geo.frame(in: .named(Self.scrollSpace))
            Color.clear.preference(key: BarGeometryKey.self,
                                   value: part == .bar ? BarFrames(bar: frame) : BarFrames(board: frame))
        })
    }

    private func barMoved(_ geometry: BarFrames) {
        let pins = DetailLayout.pinsBar(barTop: geometry.bar?.minY)
        if pins != pinned { pinned = pins }
        // Only the live copies measure their content; a stand-in reports back what it was given.
        if !pinned {
            if let bar = geometry.bar, abs(bar.height - barHeight) > 0.5 { barHeight = bar.height }
            if let board = geometry.board, abs(board.height - boardHeight) > 0.5 { boardHeight = board.height }
            let map = geometry.heatmap?.height ?? 0
            if abs(map - heatmapHeight) > 0.5 { heatmapHeight = map }
        }
    }

    /// The bar and board, pinned under the toolbar once the card's copy scrolls out (spec §3).
    /// Its own `LiveClock` — the card's clock is scrolled away with the card — on the same whole
    /// seconds as the card's (`LiveClockSchedule`), so it never reads a second apart from the
    /// rows still visible below it.
    @ViewBuilder
    private var pinnedBar: some View {
        if pinned, intake.state == .shaping, let tape {
            SeatReader(feed: service.seats, id: intake.id) { seats in
                LiveClock(mode: .shaping(tape: tape, pending: service.pending[intake.id])) { now in
                    VStack(spacing: DetailLayout.pinnedGap) {
                        controlBar(tape, now: now, seats: seats)
                        board(tape, now: now, pinned: true)
                    }
                }
            }
            .padding(.horizontal, Metrics.margin + Metrics.cardInset)
            .padding(.top, DetailLayout.pinnedInset)
            .padding(.bottom, 10)
            .background(Color(nsColor: .windowBackgroundColor).shadow(.drop(color: .black.opacity(0.35), radius: 6, y: 2)))
            // Clear of the document's scroller, which the block would otherwise cover: the
            // scroller is how the human sees where in the document they are.
            .padding(.trailing, Self.scrollerWidth)
            // The block is not inside the document's scroll view, so a wheel over it reached
            // nothing that scrolls: hand it to the document instead.
            .background(WheelToDocument(scroll: documentScroll))
            .accessibilityIdentifier("intake-pinned-bar")
        }
    }

    @ViewBuilder
    private func controlBar(_ tape: Tape, now: Date, seats: SeatFiles) -> some View {
        if let config = intake.roundConfig {
            let board = boardModel(tape, config: config, now: now)
            let cell = convergenceCell
            let coverage = coverageCell(tape, config: config)
            let lcd = LCDModel(tape: tape, config: config, board: board,
                               seats: seatModels(tape, config: config, now: now, seats: seats),
                               convergence: cell, coverage: coverage, preview: preview, now: now)
            ControlBar(lcd: lcd, convergence: cell, coverage: coverage, actions: planningActions ?? PlanningActions(enabled: [], perform: { _ in }),
                       status: tape.status, defaultPlay: config.defaultPlay,
                       halting: service.halts[intake.id]?.label(for: tape), policy: service.flapPolicy(for: intake.id),
                       preview: $preview,
                       setDefaultPlay: { [service, id = intake.id] in service.setDefaultPlay(id, $0) },
                       onBack: backAction(tape), nextRound: notes.summary.tooltip, heatmapOpen: heatmap != nil,
                       onConvergence: { heatmap = heatmap == nil ? HeatmapFocus() : nil },
                       opensConvergenceCard: opensConvergenceCard)
                .clipShape(RoundedRectangle(cornerRadius: 10))
        }
    }

    /// `pinned`: the pinned copy has no heatmap. Carried there, a cell's jump to the plan pinned
    /// the block and the opaque map covered the very section it had jumped to; the card's copy
    /// keeps it, and reports its height so the pinned room can leave it out.
    @ViewBuilder
    private func board(_ tape: Tape, now: Date, pinned: Bool) -> some View {
        if let config = intake.roundConfig {
            let model = boardModel(tape, config: config, now: now)
            DeparturesBoard(model: model, policy: service.flapPolicy(for: intake.id),
                            preview: $preview,
                            onSelect: { select($0) },
                            onExtend: { [service, id = intake.id] in service.send(id, .extend($0, by: 1)) },
                            onTrim: { [service, id = intake.id] in service.send(id, .trim($0, by: 1)) },
                            disclosure: pinned ? nil : heatmapView(tape, board: model).map { map in
                                AnyView(map.background(GeometryReader { geo in
                                    Color.clear.preference(key: BarGeometryKey.self,
                                                           value: BarFrames(heatmap: geo.frame(in: .named(Self.scrollSpace))))
                                }))
                            },
                            footer: pinned ? AnyView(PlanReadingCrumb(position: reading)) : nil)
                .clipShape(RoundedRectangle(cornerRadius: 10))
        }
    }

    // MARK: - Convergence

    private var cycles: [ConvergenceCycle] { service.convergence[intake.id] ?? [] }

    /// The CONVERGENCE cell: the current cycle, with the rounds past its planned length marked.
    private var convergenceCell: ConvergenceCellModel? { cell(cycles) }

    /// The cell for the last of `cycles`, told how many rounds its stage was planned to run.
    private func cell(_ cycles: [ConvergenceCycle]) -> ConvergenceCellModel? {
        let planned = cycles.last.flatMap { cycle in
            intake.roundConfig.map { cycle.stage == .refine ? $0.refinementCap : $0.polishCap }
        }
        return ConvergenceCellModel(cycles: cycles, plannedRounds: planned)
    }

    /// The COVERAGE cell, from the folded readings beside the convergence series.
    private func coverageCell(_ tape: Tape, config: RoundConfig) -> CoverageCellModel? {
        CoverageCellModel(intake: intake, tape: tape, config: config, readings: service.coverage[intake.id] ?? [], cycles: cycles)
    }

    /// The cycle the heatmap and the churn lane describe (`HeatmapModel.sectionCycle`).
    private var sectionCycle: ConvergenceCycle? { HeatmapModel.sectionCycle(cycles) }

    private func heatmapView(_ tape: Tape, board: BoardModel) -> AnyView? {
        guard let heatmap, let cycle = sectionCycle else { return nil }
        let map = HeatmapModel(cycle: cycle)
        return AnyView(ConvergenceHeatmap(
            model: map, cell: cell([cycle]),
            columns: { DeparturesBoard.slotColumns(board, slotIDs: map.slotIDs, width: $0) },
            focusSection: heatmap.section, selectedCheckpoint: selectedCheckpoint ?? tape.head?.id,
            onSelect: { checkpoint, section in
                select(checkpoint)
                planFocus = PlanFocus(checkpoint: checkpoint, section: section, seq: (planFocus?.seq ?? 0) + 1)
            },
            onAnnotate: { [notes] section in notes.annotate(section: section) },
            onClose: { self.heatmap = nil }))
    }

    private func churnLane() -> ChurnLaneInput? {
        guard let cycle = sectionCycle else { return nil }
        let load: (Int, String) -> Data? = { [service, id = intake.id] in service.checkpointFile(id, checkpoint: $0, $1) }
        return ChurnLaneInput(cycle: cycle,
                              versions: { ChurnLaneModel.versions(cycle: cycle, section: $0, loadFile: load) },
                              onOpen: { heatmap = HeatmapFocus(section: $0) })
    }

    private func boardModel(_ tape: Tape, config: RoundConfig, now: Date) -> BoardModel {
        BoardModel(intake: intake, tape: tape, config: config, now: now, selected: selectedCheckpoint, preview: preview)
    }

    /// The round in progress's seats, as the card's rows draw them — AGENTS DONE and BILLED count
    /// the same seats the rows below show. A start not yet heard from shows none, as the card does.
    private func seatModels(_ tape: Tape, config: RoundConfig, now: Date, seats: SeatFiles) -> [SeatRowModel] {
        guard let round = tape.roundInProgress, service.pending[intake.id] == nil else { return [] }
        return LiveSeats.rows(round: round, config: config, seats: seats, now: now).map(\.model)
    }

    /// Back is navigation in the plan viewer (the `ControlBar.onBack` contract): one checkpoint
    /// before the one shown, which is the plan head while following. Nil dims the key.
    private func backAction(_ tape: Tape) -> (() -> Void)? {
        guard let previous = DetailLayout.previousCheckpoint(before: selectedCheckpoint ?? planHead, in: tape) else { return nil }
        return { select(previous) }
    }

    /// Choosing the plan head goes back to following it, so the next round's plan arrives
    /// without a second click — the same rule the round cards follow.
    private func select(_ checkpoint: Int) {
        selectedCheckpoint = checkpoint == planHead ? nil : checkpoint
    }

    /// What the Run menu and the bar's keys press (`PlanningActions`); nil outside shaping, which
    /// leaves every Run item disabled.
    private var planningActions: PlanningActions? {
        guard intake.state == .shaping, let tape else { return nil }
        var actions = PlanningActions.shaping(intake.id, service: service, model: ShapingModel(intake: intake, tape: tape),
                                              annotate: { [notes] in notes.annotate() },
                                              confirmStop: { [$confirmingStop] in $confirmingStop.wrappedValue = true })
        if sectionCycle != nil {
            actions.heatmap = PlanningActions.HeatmapToggle(open: heatmap != nil) { [$heatmap] in
                $heatmap.wrappedValue = $heatmap.wrappedValue == nil ? HeatmapFocus() : nil
            }
        }
        return actions
    }

    /// A different intake starts with a clean slate of notes, sending to itself.
    private func bindNotes() {
        dwell = DwellBank()
        notes.reset()
        notes.send = { [service, id = intake.id] in service.send(id, $0) }
        notes.threads = service.threadBinding(for: intake.id)
        notes.projectPath = intake.projectPath
        notes.intakeID = intake.id
        notes.versionOf = { [service, id = intake.id] entry in
            let tape = service.storedTape(id)
            return NoteVersion.resolve(entry, checkpoints: tape.checkpoints) { checkpoint in
                PlanSection.effectivePlan(checkpoint: checkpoint, tape: tape) { service.checkpointFile(id, checkpoint: $0, $1) }
            }
        }
        notes.versionLabel = { [service, id = intake.id] checkpoint in
            service.storedTape(id).checkpoints.first { $0.id == checkpoint }.map(NoteVersion.label(of:))
        }
        notes.openCheckpoint = { [$selectedCheckpoint, $planHead] checkpoint in
            $selectedCheckpoint.wrappedValue = checkpoint == $planHead.wrappedValue ? nil : checkpoint
        }
        notes.showRail = { [$showsInspector, service, id = intake.id] in
            service.setInspectorMode(.notes, for: id)
            $showsInspector.wrappedValue = true
        }
    }

    // MARK: - Plan

    /// The plan as part of the document: as tall as its text, scrolled by the document's one
    /// scroller, under the pinned bar and board like everything else. The block's height is
    /// what the editor keeps clear above its caret and a heatmap jump lands below
    /// (`pageObscuredTop`). The final plan (review on) has no pinned block over it.
    private func planSection(fills: Bool = false) -> some View {
        let final = DetailLayout.planIsFinal(for: intake.state)
        let pinnedHeight = final ? 0
            : DetailLayout.pinnedBlockHeight(bar: barHeight, board: boardHeight, heatmap: heatmapHeight) ?? Metrics.pinnedEstimate
        return DocumentPlan(service: service, intakeID: intake.id, projectPath: intake.projectPath, title: DetailLayout.planTitle(for: intake.state),
                            tape: planTape ?? .empty, final: final,
                            selection: final ? nil : selectedCheckpoint, select: final ? .constant(nil) : $selectedCheckpoint,
                            focus: final ? nil : planFocus, churn: final ? nil : churnLane(),
                            noteShown: service.editNoteShown.contains(intake.id), notes: final ? nil : notes,
                            acceptedStamp: final ? nil : service.threadEditStamp(intake.id),
                            taskFocus: taskFocus, defaultTaskView: TaskViewState.defaultMode(for: intake.state),
                            tab: final ? paneTabs : nil, fills: fills,
                            onOpenNotes: { showInspector(.notes) })
            .equatable()
            .environment(\.pageObscuredTop, pinnedHeight)
            .environment(\.planReading, final ? nil : reading)
    }

    // MARK: - Stage bodies

    @ViewBuilder
    private var stageBody: some View {
        switch intake.state {
        case .needsAnswers: needsAnswersBody
        case .awaitingChoice: awaitingChoiceBody
        case .parked: parkedBody
        case .failed, .interrupted: failedBody
        // Triage and shaping draw a live card instead, review on the task views and their bars;
        // a discarded intake is never listed.
        case .triaging, .shaping, .review, .releasing, .released, .partiallyReleased, .discarded: EmptyView()
        }
    }

    private var openQuestions: [StructuredQuestion] {
        guard let open = intake.exchanges.last, open.answers == nil else { return [] }
        return open.presentedQuestions
    }

    /// What the drafts task re-runs on: the intake and the open round's questions, options
    /// included, so a follow-up round never inherits the previous round's choices.
    private struct OpenRound: Equatable {
        var intakeID: UUID
        var questions: [StructuredQuestion]
    }

    /// The open round as a grouped form: numbered, fully wrapped questions, each over the
    /// controls its kind calls for. Sent rounds leave this form and reappear under Clarifications.
    private var needsAnswersBody: some View {
        let questions = openQuestions
        let round = intake.exchanges.count - 1
        return VStack(alignment: .leading, spacing: 6) {
            Text(questions.count == 1 ? "Question" : "Questions").font(.headline)
            GroupedRows(count: questions.count) { i in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\(i + 1).")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 8) {
                        Text(questions[i].text)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                        StructuredQuestionView(question: questions[i], answer: answerBinding(questions[i]),
                                               projectPath: intake.projectPath)
                    }
                }
            }
            if let answerRefusal {
                Text(answerRefusal)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("intake.answer.refusal")
            }
            Text("Triage continues once every question has an answer. Press ⌘↩ to send.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        // Keyed on the questions' CONTENTS (and the intake): a follow-up round with the same
        // number of questions used to keep the previous round's answers typed into the new
        // questions' fields, ready to send against questions they never answered.
        .task(id: OpenRound(intakeID: intake.id, questions: questions)) {
            let saved = service.answerDrafts(intake.id, round: round) ?? []
            structuredAnswers = questions.map { q in saved.first { $0.questionID == q.id } ?? q.initialAnswer }
        }
        // Debounced write-through: every keystroke restarts this task, so the file is written
        // once typing pauses. `saveAnswerDrafts` refuses a round already sent, so a write
        // racing Send can't resurrect it.
        .onChange(of: structuredAnswers) { answerRefusal = nil }
        .task(id: structuredAnswers) { [structuredAnswers, id = intake.id] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled, !structuredAnswers.isEmpty else { return }
            service.saveAnswerDrafts(id, round: round, answers: structuredAnswers)
        }
    }

    /// Until the drafts task lands the list is empty (or last round's), so a question without
    /// an answer shows its recommendation rather than nothing, and writes extend the list.
    private func answerBinding(_ question: StructuredQuestion) -> Binding<StructuredAnswer> {
        Binding(
            get: { structuredAnswers.first { $0.questionID == question.id } ?? question.initialAnswer },
            set: { newValue in
                if let i = structuredAnswers.firstIndex(where: { $0.questionID == question.id }) {
                    structuredAnswers[i] = newValue
                } else {
                    structuredAnswers.append(newValue)
                }
            }
        )
    }

    /// Every question complete, and at least one question — otherwise "Send answers" would ship
    /// blank text answers straight to `IntakeService.answer`, which has no guard of its own
    /// against that (it only checks `state == .needsAnswers` and a non-empty exchange). A
    /// question with no answer yet is incomplete, never vacuously complete.
    static func canSendAnswers(_ questions: [StructuredQuestion], _ answers: [StructuredAnswer]) -> Bool {
        !questions.isEmpty && questions.allSatisfy { q in
            answers.first { $0.questionID == q.id }.map(q.isComplete) ?? false
        }
    }

    /// Spec §9: the recommendation, the fidelity as a segmented choice, and the rounds it will
    /// run in one line — the grid itself lives in the inspector, where it can be as wide as it
    /// needs without pushing Start Planning off screen.
    private var awaitingChoiceBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let recommended = intake.recommended {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Recommended: \(UIText.presetName(recommended))").font(.callout.weight(.semibold))
                    if let reason = intake.recommendationReason {
                        Text(reason)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Picker("Fidelity", selection: $selectedPreset) {
                ForEach(Self.allPresets, id: \.self) { preset in
                    Text(UIText.presetName(preset)).tag(preset)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .accessibilityIdentifier("intake-fidelity-picker")
            if selectedPreset == .bead {
                Text("Writes one task straight from triage, with no planning rounds.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if let config = editedConfig {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(RoundConfigEditor.summary(preset: selectedPreset, config: config))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Edit in Inspector") { showInspector(.rounds) }
                        .buttonStyle(.link)
                        // The only way to change a stage's round count before the run: say so,
                        // since the summary line alone reads as a fixed description.
                        .help("Change the agents and how many rounds each stage runs — a cap of 0 removes the stage")
                        .accessibilityIdentifier("intake-edit-in-inspector")
                }
            }
        }
        .task(id: intake.id) { selectedPreset = intake.recommended ?? .bead; seedConfig() }
        .onChange(of: selectedPreset) { seedConfig() }
        // Detection lands after launch, often after this plan is already on screen: seeded from
        // the stock fallback (codex and claude), the editor would keep a config without Gemini or
        // Grok and Start would run it. Re-seed when the detected agents change — but never over
        // the human's own edits.
        .onChange(of: service.availableModelsCache) {
            editedConfig = Self.reseeded(editedConfig, preset: selectedPreset, available: service.availableModels())
        }
    }

    /// The config to show once the detected agents change: the preset's fresh expansion, unless
    /// the human has edited the one in hand (`customized`), which is kept as it is.
    static func reseeded(_ current: RoundConfig?, preset: Preset, available: AvailableModels) -> RoundConfig? {
        current?.customized == true ? current : PresetExpansion.config(for: preset, available: available)
    }

    /// Re-seeded whenever the preset changes, so an edit to Full plan's config never leaks
    /// into Sketch's.
    private func seedConfig() {
        editedConfig = PresetExpansion.config(for: selectedPreset, available: service.availableModels())
    }

    private func startShaping() {
        guard let config = editedConfig ?? PresetExpansion.config(for: selectedPreset, available: service.availableModels())
        else { return }
        service.beginShaping(intake.id, preset: selectedPreset, config: config)
    }

    /// Chosen before planning rounds existed; the same choice as `.awaitingChoice` resumes it.
    private var parkedBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Parked before planning rounds existed. Choose a fidelity to continue.").foregroundStyle(.secondary)
            awaitingChoiceBody
        }
    }

    /// An intake that failed or was interrupted: the halt panel, whose Retry is the primary
    /// button's own (`performPrimary`).
    @ViewBuilder
    private var failedBody: some View {
        if let status = haltStatus(tape: nil) {
            haltPanel(status)
        }
    }

    // MARK: - Halt panel

    /// What stopped planning, if anything: the model's one reading (`HaltStatus`), here with the
    /// failed seat's output read only while a round is failed. `activities` carries the seats'
    /// rate-limit marks, so a seat waiting on one still shows when the tape runs.
    private func haltStatus(tape: Tape?, activities: [String: SeatActivity] = [:]) -> HaltStatus? {
        let failedSeat = tape?.status == .failed ? service.failedSeat(intake.id) : nil
        return HaltStatus.make(intake: intake, tape: tape, config: intake.roundConfig, failedSeatOutput: failedSeat?.output,
                               rateLimitedAt: activities.values.compactMap(\.rateLimitedAt).max(),
                               available: service.availableModels(project: intake.projectPath), failedRole: failedSeat?.role)
    }

    private func haltPanel(_ status: HaltStatus, tape: Tape? = nil) -> some View {
        // The round the editor opens on: the one that failed, which the tape has not recorded.
        let failed = tape.flatMap { t in intake.roundConfig.flatMap { TapePlanner.upcoming(after: t, config: $0).first } }
        let available = service.availableModels(project: intake.projectPath)
        let slot = status.slot
        return HaltPanel(
            status: status,
            reseat: slot.flatMap { s in intake.roundConfig.map { HaltReseat.options(for: s, config: $0, available: available) } } ?? [],
            perform: { performHalt($0) },
            choose: { choice in
                guard let slot, let config = intake.roundConfig.flatMap({ HaltReseat.applying(choice, to: slot, in: $0) })
                else { return }
                // A refused save (the runner is live, say) leaves the seat as it was: retrying
                // would run the very agent the human just chose against.
                guard service.saveRoundConfig(intake.id, config) == nil else { return }
                service.send(intake.id, .step)
            },
            openRounds: failed.map { round in { showRoundConfig(RoundKey(stage: round.stage, round: round.round)) } },
            naming: { available.modelLabel(agent: $0.agent, model: $0.model, account: $0.account) })
    }

    /// The controls' presses, on the paths the transport keys and the primary button take.
    private func performHalt(_ action: HaltStatus.Action) {
        switch action {
        case .retry:
            if intake.state == .shaping { service.send(intake.id, .step) } else { service.retry(intake.id) }
        case .toReview: service.send(intake.id, .toReview)
        case .resume:
            switch intake.roundConfig?.defaultPlay ?? .step {
            case .step: service.send(intake.id, .step)
            case .nextMajor: service.send(intake.id, .nextMajor)
            case .toReview: service.send(intake.id, .toReview)
            }
        case .retryOther, .showOutput: break
        }
    }

    // MARK: - Answered rounds

    /// "Round 1 · 3 questions" — numbered by position in `exchanges`, so a round keeps its
    /// number whichever state the intake is reviewed from.
    static func roundLabel(index: Int, exchange: TriageExchange) -> String {
        let n = exchange.questions.count
        return "Round \(index + 1) · \(n) question\(n == 1 ? "" : "s")"
    }

    // MARK: - Inspector

    /// The fidelity the inspector's modes are decided from: the one chosen, or the one being
    /// chosen; nil before either exists (triage), which offers both modes, each empty.
    private var inspectorPreset: Preset? {
        if let chosen = intake.chosenPreset { return chosen }
        switch intake.state {
        case .awaitingChoice, .parked: return selectedPreset
        default: return nil
        }
    }

    private var inspectorMode: DetailLayout.InspectorMode {
        DetailLayout.inspectorMode(stored: service.inspectorMode(intake.id), preset: inspectorPreset, hasTasks: taskFocus.hasTasks)
    }

    /// Switches the mode — the header's control, ⌥⌘1/⌥⌘2 and the View menu all come here.
    private func selectInspectorMode(_ mode: DetailLayout.InspectorMode) {
        service.setInspectorMode(mode, for: intake.id)
    }

    /// Switches to `mode` and opens the column: every opener that names what it opens onto
    /// (Edit in Inspector, a note being started, an agent selected, a round's stack).
    private func showInspector(_ mode: DetailLayout.InspectorMode) {
        selectInspectorMode(mode)
        showsInspector = true
    }

    /// A round's chip, clicked in the main view: the Rounds mode with that chip picked and its
    /// stage scrolled to — out of an agent's drill-in, since the round is what the click asked for.
    private func showRoundConfig(_ key: RoundKey) {
        selectedSeat = nil
        showInspector(.rounds)
        roundPick = .round(key)
        roundsReveal = RoundsReveal(section: .of(key.stage, config: intake.roundConfig))
    }

    /// A chip picked in the inspector: the round it names, shown here — a finished round's
    /// checkpoint (the head by following it), or the live card for the running one. A round
    /// still to run has nothing here to show (`RoundTimeline.mainTarget`).
    private func showRoundInMain(_ chip: RoundChipModel) {
        guard let config = intake.roundConfig else { return }
        let rows = RoundTimeline.rows(config: service.roundConfigDrafts[intake.id] ?? config, tape: tape)
        switch RoundTimeline.mainTarget(for: chip.key, rows: rows, tape: tape) {
        case .checkpoint(let id):
            selectedCheckpoint = id
            mainReveal = UUID()
        case .live:
            mainReveal = UUID()
        case .none:
            break
        }
    }

    /// What the View ▸ Inspector items and their chords act on. The mode is a closure the menu
    /// calls when it validates, so the pane never reads it here: reading it would make a mode
    /// switch this pane's business again.
    private var inspectorModeActions: InspectorModeActions {
        let preset = inspectorPreset
        return InspectorModeActions(intakeID: intake.id, modes: DetailLayout.inspectorModes(preset: preset),
                                    hasTasks: { [taskFocus] in taskFocus.hasTasks },
                                    mode: { [service, taskFocus, id = intake.id] in
                                        DetailLayout.inspectorMode(stored: service.inspectorMode(id), preset: preset, hasTasks: taskFocus.hasTasks)
                                    },
                                    select: { [service, $showsInspector, id = intake.id] mode in
                                        service.setInspectorMode(mode, for: id)
                                        $showsInspector.wrappedValue = true
                                    })
    }

    /// The column, redrawn on its own when the mode changes (`InspectorModeReader`): the pane
    /// around it doesn't observe the mode, so a Notes/Rounds switch redraws this alone.
    private var inspector: some View {
        InspectorModeReader(store: service.inspectorModeStore, tasks: taskFocus) { inspectorContent }
    }

    /// The mode control over the column, then the mode's content. The rail fills the column edge
    /// to edge and scrolls with the editor, not on its own, so it sits outside the ScrollView
    /// every other content shares.
    private var inspectorContent: some View {
        let _ = RenderProbe.hit("inspector")
        let preset = inspectorPreset
        let mode = inspectorMode
        // A selection only counts while its round is in flight: once the run pauses the Rounds
        // mode goes back to the editor, the thing there is to change.
        let content = DetailLayout.inspector(for: intake.state, preset: preset, mode: mode,
                                             seatSelected: selectedSeat != nil && tape?.roundInProgress != nil,
                                             hasRoundConfig: intake.roundConfig != nil, hasTasks: taskFocus.hasTasks)
        let needs = needItems
        return VStack(spacing: 0) {
            InspectorModeHeader(modes: DetailLayout.inspectorModes(preset: preset, hasTasks: taskFocus.hasTasks), mode: mode,
                                unmetNeeds: DetailLayout.unmetNeedsBadge(
                                    released: isReleased, items: needs, liveRead: liveTasks != nil,
                                    swarmBlockers: swarm?.needBlockers(forProject: intake.projectPath),
                                    releasedIDs: intake.release.map { Set($0.idMap.values) } ?? []),
                                select: selectInspectorMode)
            Divider()
            if content == .notesRail {
                notesRailSlot
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        Group {
                            switch content {
                            case .roundsEditor:
                                if intake.state == .shaping {
                                    ShapingRoundsPanel(service: service, intake: intake, highlight: roundsReveal?.section,
                                                       selection: $roundPick, onPickRound: { showRoundInMain($0) })
                                } else {
                                    roundsEditor
                                }
                            case .roundsRecord: roundsRecord
                            case .seat: seatInspector
                            case .notesRail: EmptyView()
                            case .task: TaskFocusReader(tasks: taskFocus) { taskInspector }
                            case .needs:
                                NeedsInspector(items: needs, probes: service.lastProbe,
                                               planned: needsTasks != nil, resolvable: intake.state == .review || isReleased,
                                               loading: isReleased && liveTasks == nil && reviewTasks != nil,
                                               taskTitle: needTaskTitle, actions: needActions)
                            case .empty(let placeholder):
                                InspectorPlaceholder(title: placeholder.title, message: placeholder.message)
                            }
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                    // A released plan's needs follow the live graph while they are on screen.
                    .task(id: needsWatchKey) { if needsWatchKey != nil { await watchReleasedTasks() } }
                    // After the column (or the mode) has laid out: a scroll asked for before the
                    // section exists goes nowhere. The mark then fades, so it says "this one"
                    // without staying as a second selection.
                    .task(id: roundsReveal) {
                        guard let reveal = roundsReveal else { return }
                        try? await Task.sleep(nanoseconds: 120_000_000)
                        withAnimation(reduceMotion ? nil : .smooth(duration: 0.3)) {
                            proxy.scrollTo(reveal.section.anchor, anchor: .top)
                        }
                        try? await Task.sleep(nanoseconds: 1_600_000_000)
                        guard !Task.isCancelled, roundsReveal == reveal else { return }
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.4)) { roundsReveal = nil }
                    }
                }
            }
        }
        .accessibilityIdentifier("intake-inspector")
    }

    /// The task in focus in the plan area's task views, in full; a link in it moves the focus.
    @ViewBuilder
    private var taskInspector: some View {
        if let set = taskFocus.tasks {
            // Only the review's own tasks carry its ETA; a round's task changes show none.
            let ownTasks = set == reviewTasks
            let history = ownTasks && taskFocus.focus != nil ? estimateHistory() : []
            TimelineView(.periodic(from: .now, by: 60)) { context in
                TaskInspector(set: set, id: taskFocus.focus,
                              diff: taskFocus.focus.flatMap { id in taskFocus.diff?.entries.first { $0.id == id } },
                              previous: taskFocus.previous,
                              // Only the review's own tasks (the takeover's task views say so); the plan
                              // area's task views show a round's, read-only.
                              editing: taskFocus.editable ? editActions : nil,
                              onFieldFocus: { [taskFocus] in taskFocus.fieldFocus($0, $1 != nil, commit: $1) },
                              onSelect: { [taskFocus] in taskFocus.focus = $0 },
                              // The review bar's sheet takes it from here; a single task has no rounds to go back to.
                              onSendBack: taskFocus.editable && DetailLayout.showsPlanToggle(preset: intake.chosenPreset)
                                  ? { [taskFocus] id, note in taskFocus.sendBack = SendBackRequest(chosen: [id], note: note) } : nil,
                              archBody: archBody,
                              blocked: blockedSection,
                              eta: ownTasks ? taskETA(now: context.date, history: history) : nil)
            }
        }
    }

    /// The inspector's Blocked section for a task whose swarm agent waits on a person; nil with no swarm.
    private var blockedSection: BlockedTaskContext? {
        guard let swarm, !blockers.isEmpty else { return nil }
        return BlockedTaskContext(blocker: { [blockers] node in node.isAgentBlocked ? blockers[node.taskID] : nil },
                                  send: { [weak swarm] text, session in SwarmService.sendBlockerReply(text, to: session, via: swarm, missing: "The swarm is gone.") },
                                  open: { [weak swarm] session in swarm?.openSession(session) })
    }

    /// The `fd-arch` blocks for the inspector's Architecture section; nil when the plan has none.
    /// The editor's own text while it shows the plan (unsaved keystrokes included, parsed once per
    /// change of the blocks: `TaskFocusModel.plan(text:)`); else the head plan as last read from
    /// disk (`refreshDerived`), never read per render.
    private var archBody: String? { taskFocus.archBody ?? archDiskBody }

    @ViewBuilder
    private var roundsEditor: some View {
        if let config = editedConfig {
            RoundConfigEditor(preset: selectedPreset, config: Binding(get: { config }, set: { editedConfig = $0 }),
                              available: service.availableModels(project: intake.projectPath),
                              accounts: service.planningAccountMenus(project: intake.projectPath),
                              recheck: .init(isRunning: service.isDetectingAgents) { [service] in _ = service.recheckAgents() },
                              highlight: roundsReveal?.section, selection: $roundPick)
        }
    }

    /// From review on: the config that planned this plan, read-only — so the rounds the plan
    /// went through still have a page saying who ran them.
    @ViewBuilder
    private var roundsRecord: some View {
        if let config = intake.roundConfig {
            VStack(alignment: .leading, spacing: 12) {
                Text("The agents that planned this. Planning is over, so nothing here changes.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                RoundConfigEditor(preset: intake.chosenPreset ?? .featurePlan, config: .constant(config),
                                  available: service.availableModels(project: intake.projectPath),
                                  accounts: service.planningAccountMenus(project: intake.projectPath), readOnly: true, highlight: roundsReveal?.section,
                                  tape: finalTape, selection: $roundPick)
            }
        }
    }

    /// Resolved on each tick rather than held: a seat's row model is re-derived from the service
    /// each second, and the inspector follows it (a fallback starting, a result landing). On its
    /// own `LiveClock`, on the card's whole seconds, and through the card's own reads — the
    /// pending substitution and the row's dwell hold. With `Date()` and the raw files it froze
    /// between seat writes, and could say "Running" beside a row that said the seat had stalled.
    private var seatInspector: some View {
        VStack(alignment: .leading, spacing: 14) {
            // The way back out of the drill-in, named for where it goes: the agent is a detail
            // of the Rounds mode, not a third mode, so the segmented control stays on Rounds.
            Button { selectedSeat = nil } label: {
                Label("Rounds", systemImage: "chevron.backward").labelStyle(.titleAndIcon)
            }
            .buttonStyle(.borderless)
            .help("Back to the round's agents and settings")
            .accessibilityLabel("Back to Rounds")
            .accessibilityIdentifier("inspector-seat-back")
            seatDetail
        }
    }

    @ViewBuilder
    private var seatDetail: some View {
        if let tape, let round = tape.roundInProgress, let selectedSeat {
            let pending = service.pending[intake.id]
            SeatReader(feed: service.seats, id: intake.id) { seats in
                LiveClock(mode: .shaping(tape: tape, pending: pending)) { now in
                    let files = LiveSeats.files(seats, pending: pending)
                    if let seat = LiveSeats.rows(round: round, config: intake.roundConfig, seats: files, now: now)
                        .first(where: { $0.id == selectedSeat }).map(dwell.peek) {
                        SeatInspector(model: seat.model, activity: files.activities[seat.model.id],
                                      runDirectory: service.runDirectory(intake.id, run: seat.model.id))
                    } else {
                        InspectorPlaceholder(title: "No Agent Selected", message: "Click an agent in the round to see its details.")
                    }
                }
            }
        } else if tape?.roundInProgress == nil {
            InspectorPlaceholder(title: "No Round Running", message: "Agents show here while a round is at work.")
        } else {
            InspectorPlaceholder(title: "No Agent Selected", message: "Click an agent in the round to see its details.")
        }
    }

    /// The notes rail, the Notes mode while shaping (`DetailLayout.InspectorContent.notesRail`).
    private var notesRailSlot: some View {
        NotesRail(controller: notes, roundName: { [tape] id in
            tape?.checkpoints.first { $0.id == id }.map(PlanSection.checkpointName)
        })
    }

    // MARK: - Action bar

    /// macOS HIG button placement: the destructive Discard alone on the leading edge, where it
    /// can't be hit in place of the primary; the primary on the trailing edge as the default
    /// button. Every state has a way off the list except `.releasing`, which
    /// `IntakeService.discard` refuses (tasks half-written, no record yet). Before that an
    /// intake stuck at a question, a choice or the review had no exit, and a
    /// `.partiallyReleased` one — which counts as needing attention — kept its project's
    /// orange badge lit forever.
    private var actionBar: some View {
        HStack(spacing: 8) {
            if DetailLayout.closeAction(for: intake.state) != nil {
                Button("Discard", role: .destructive) { confirmingDiscard = true }
                    .accessibilityIdentifier("intake-discard")
            }
            Spacer()
            if let title = DetailLayout.primaryAction(for: intake.state, preset: selectedPreset) {
                primaryButton(title)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    /// The key per `DetailLayout.primaryKey`: ⌘↩ for Send Answers, whose multi-line fields own
    /// Return; none for a partial release's Dismiss, so a stray Return can't hide it.
    @ViewBuilder
    private func primaryButton(_ title: String) -> some View {
        let button = Button(title) { performPrimary() }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("intake-primary-action")
        switch DetailLayout.primaryKey(for: intake.state) {
        case .commandReturn:
            button
                .screenShortcut(title, KeyboardShortcut(.return, modifiers: .command))
                .disabled(!Self.canSendAnswers(openQuestions, structuredAnswers))
        case .defaultAction: button.screenShortcut(title, .defaultAction)
        case .none: button
        }
    }

    /// A refused Send in plain words: the raw value is the phone's wire code, not something to read.
    static func words(_ refusal: IntakeService.AnswerRefusal) -> String {
        switch refusal {
        case .notAwaitingAnswers: "These questions were already answered or replaced. Nothing was sent."
        case .unknownQuestion: "These answers are for questions this round no longer asks. Check them and send again."
        case .incomplete: "Some answers are incomplete. Finish each one, then send again."
        }
    }

    private func performPrimary() {
        switch intake.state {
        case .needsAnswers:
            guard Self.canSendAnswers(openQuestions, structuredAnswers) else { return }
            answerRefusal = service.answer(intake.id, structured: structuredAnswers).map(Self.words)
        case .awaitingChoice, .parked:
            if selectedPreset == .bead { service.choose(intake.id, preset: .bead) } else { startShaping() }
        case .failed, .interrupted: service.retry(intake.id)
        // Release, Discard and Dismiss from review on are the bars' own.
        case .triaging, .shaping, .review, .releasing, .released, .partiallyReleased, .discarded: break
        }
    }

    private var answeredRounds: [Int] { intake.exchanges.indices.filter { intake.exchanges[$0].answers != nil } }

    private static let allPresets: [Preset] = [.bead, .sketch, .featurePlan, .fullPlan]

    private static let cardAnchor = "intake-live-card"

    /// The document scroller's width in the current scroller style — zero-width overlay
    /// scrollers still draw over the content's trailing edge while scrolling.
    private static var scrollerWidth: CGFloat {
        NSScroller.scrollerWidth(for: .regular, scrollerStyle: NSScroller.preferredScrollerStyle)
    }
}

// MARK: - Support

/// One finished phase in the header's summary line.
private struct ProgressItem: Identifiable, Equatable {
    var id: String { label }
    let label: String
    let detail: String
}

private struct DerivedKey: Equatable {
    let state: IntakeState
    let exchanges: Int
    let checkpoints: [Int]
    let triageFinished: Bool
}

/// Where the card's copies of the control bar and the board sit in the document's viewport.
private struct BarFrames: Equatable {
    var bar: CGRect?
    var board: CGRect?
    /// The card's open heatmap, inside `board`.
    var heatmap: CGRect?
}

/// The Tasks tab's header, measured inside its scroller (`IntakeDetailView.takeoverHeader`).
private struct TakeoverHeaderHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct BarGeometryKey: PreferenceKey {
    enum Part { case bar, board }
    static let defaultValue = BarFrames()

    static func reduce(value: inout BarFrames, nextValue: () -> BarFrames) {
        let next = nextValue()
        value.bar = next.bar ?? value.bar
        value.board = next.board ?? value.board
        value.heatmap = next.heatmap ?? value.heatmap
    }
}

/// Counts body evaluations by name, in debug builds only — how a test proves a seat beat
/// redraws the live card and nothing else in the pane. A no-op in release.
@MainActor
enum RenderProbe {
    private(set) static var counts: [String: Int] = [:]

    static func hit(_ name: String) {
        #if DEBUG
        counts[name, default: 0] += 1
        #endif
    }

    static func reset() { counts = [:] }
}

/// Re-reads only intake `id`'s seat files (`SeatFeed`), so a seat beat redraws what is drawn
/// from them and not the pane around it.
private struct SeatReader<Content: View>: View {
    let feed: SeatFeed
    let id: UUID
    /// This intake's channel only: another intake's beats never redraw this reader.
    @ObservedObject private var channel: SeatChannel
    @ViewBuilder let content: (SeatFiles) -> Content

    init(feed: SeatFeed, id: UUID, @ViewBuilder content: @escaping (SeatFiles) -> Content) {
        self.feed = feed
        self.id = id
        self.channel = feed.channel(id)
        self.content = content
    }

    var body: some View { content(feed.files(id)) }
}

/// The intake's title and state, then the phases done so far as one line. Plain values, so it
/// redraws only when one of them changes; the setters are not compared.
///
/// The title is the model's name for the intake (`Intake.title`), else the request's first
/// clause. Everything else is a drill-down: **Request** opens the request as typed, and the
/// Triage item ("1 round of questions") opens the rounds it asked.
private struct DetailHeader: View, Equatable {
    let state: IntakeState
    /// A released intake's progress (`IntakeService.displayStatus`): the eyebrow says Executing,
    /// Blocked or Completed, not that planning was released.
    let status: IntakeDisplayStatus
    /// A released intake needs the human now (`IntakeService.executionAttention`). Compared, so a
    /// deadline that passes with `status` unchanged still redraws the eyebrow.
    let needsYou: Bool
    let title: IntakeTitle
    let intent: String
    /// Files outside the project the human let planning read (`Intake.namedPaths`).
    let namedPaths: [String]
    let summary: [ProgressItem]
    let requestShown: Bool
    /// The Triage item opens the rounds of questions (there are answered ones, and triage is done).
    let clarificationsLinked: Bool
    let clarificationsShown: Bool
    let setRequestShown: (Bool) -> Void
    let setClarificationsShown: (Bool) -> Void

    static func == (a: Self, b: Self) -> Bool {
        a.state == b.state && a.status == b.status && a.needsYou == b.needsYou && a.title == b.title && a.intent == b.intent && a.namedPaths == b.namedPaths
            && a.summary == b.summary
            && a.requestShown == b.requestShown && a.clarificationsLinked == b.clarificationsLinked
            && a.clarificationsShown == b.clarificationsShown
    }

    /// A model's title names the intake without being the request, so the request is always
    /// there to open; a cut title opens it only when the cut left something out.
    private var hasRequest: Bool { !title.isWhole }

    var body: some View {
        let _ = RenderProbe.hit("header")
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title.title)
                    .font(.title3.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("intake-title")
                Text(IntakeStatePill.stateName(status))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(needsYou || state.needsAttention ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(Capsule().fill(.quaternary))
                    .accessibilityLabel("State: \(IntakeStatePill.stateName(status))")
                    .help(status.waitingLine ?? "")
                    .accessibilityIdentifier("intake-state-eyebrow")
            }
            if !namedPaths.isEmpty {
                Text("Planning may read, read-only: " + namedPaths.joined(separator: ", "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("intake-named-paths")
            }
            if hasRequest || !summary.isEmpty {
                WrappingRow(spacing: 18, lineSpacing: 4) {
                    if hasRequest {
                        DrillLink(label: "Request", detail: "", open: requestShown) { setRequestShown(!requestShown) }
                            .accessibilityIdentifier("intake-request")
                    }
                    ForEach(summary) { item in
                        if clarificationsLinked && item.label == ProgressSummary.triageLabel {
                            DrillLink(label: item.label, detail: item.detail, open: clarificationsShown) {
                                setClarificationsShown(!clarificationsShown)
                            }
                            .accessibilityIdentifier("intake-triage-link")
                        } else {
                            HStack(spacing: 5) {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.tertiary)
                                Text(item.label).fontWeight(.semibold)
                                if !item.detail.isEmpty { Text(item.detail).foregroundStyle(.secondary) }
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
                .font(.callout)
                .accessibilityIdentifier("intake-progress-summary")
            }
            if hasRequest && requestShown {
                Text(intent.trimmingCharacters(in: .whitespacesAndNewlines))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(.top, 4)
                    .accessibilityIdentifier("intake-request-text")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One drill-down in the header's line: a chevron that turns when open, the label in the accent
/// colour so it reads as something to click, and its detail.
private struct DrillLink: View {
    let label: String
    let detail: String
    let open: Bool
    let toggle: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            if reduceMotion { toggle() } else { withAnimation(.easeInOut(duration: 0.2)) { toggle() } }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .rotationEffect(.degrees(open ? 90 : 0))
                    .foregroundStyle(.secondary)
                    .frame(width: 10)
                Text(label).fontWeight(.semibold).foregroundStyle(Color.accentColor)
                if !detail.isEmpty { Text(detail).foregroundStyle(Color.accentColor.opacity(0.85)) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(open ? "shown" : "hidden")
        .help(open ? "Hide" : "Show")
    }
}

/// Every answered exchange, in every state that has one, as a collapsed section — so the Q&A
/// that shaped a recommendation, a plan or a review can be read back from there. Equal while
/// the exchanges and which rounds are open are; `setExpanded` is not compared.
private struct ClarificationsSection: View, Equatable {
    let exchanges: [TriageExchange]
    let expanded: Set<Int>
    let setExpanded: (Int, Bool) -> Void

    static func == (a: Self, b: Self) -> Bool { a.exchanges == b.exchanges && a.expanded == b.expanded }

    var body: some View {
        let _ = RenderProbe.hit("clarifications")
        let answered = exchanges.indices.filter { exchanges[$0].answers != nil }
        if !answered.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                GroupedRows(count: answered.count) { n in
                    let index = answered[n]
                    DisclosureGroup(isExpanded: Binding(get: { expanded.contains(index) }, set: { setExpanded(index, $0) })) {
                        round(exchanges[index])
                            .padding(.top, 8)
                    } label: {
                        Text(IntakeDetailView.roundLabel(index: index, exchange: exchanges[index]))
                    }
                }
            }
        }
    }

    private func round(_ exchange: TriageExchange) -> some View {
        let answers = exchange.answers ?? []
        return VStack(alignment: .leading, spacing: 12) {
            ForEach(exchange.questions.indices, id: \.self) { i in
                VStack(alignment: .leading, spacing: 3) {
                    Text(exchange.questions[i])
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(i < answers.count ? answers[i] : "—")
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.leading, 18)
    }
}

/// The plan section of the document: its heading, the notes chip, and `PlanSection`. Equal on
/// what it shows — the tape, the round selected, the focus request, the churn cycle — and never on its closures or the service, so an unrelated publish doesn't rebuild the
/// editor's inputs. The notes controller compares by identity: its changes redraw the views
/// observing it, not this one.
private struct DocumentPlan: View, Equatable {
    let service: IntakeService
    let intakeID: UUID
    /// The intake's project directory — what the plan's relative file links open against.
    let projectPath: String
    let title: String
    let tape: Tape
    let final: Bool
    let selection: Int?
    let select: Binding<Int?>
    let focus: PlanFocus?
    let churn: ChurnLaneInput?
    let noteShown: Bool
    let notes: PlanNotesController?
    /// `IntakeService.threadEditStamp`: an accept queued changes the plan with the tape unchanged.
    let acceptedStamp: Int?
    let taskFocus: TaskFocusModel
    /// The task view an intake with no remembered choice opens in (`TaskViewState.defaultMode`).
    let defaultTaskView: TaskViewMode
    /// From review on, the takeover's tabs (Tasks among them); nil keeps the tab in the plan.
    let tab: Binding<ShapingModel.ViewerMode>?
    /// Task Changes from review on: fill the takeover rather than sit in the page.
    let fills: Bool
    let onOpenNotes: () -> Void

    static func == (a: Self, b: Self) -> Bool {
        a.intakeID == b.intakeID && a.projectPath == b.projectPath && a.title == b.title && a.tape == b.tape && a.final == b.final
            && a.selection == b.selection && a.focus == b.focus && a.churn?.cycle == b.churn?.cycle
            && a.noteShown == b.noteShown && a.notes === b.notes && a.acceptedStamp == b.acceptedStamp
            && a.taskFocus === b.taskFocus && a.defaultTaskView == b.defaultTaskView && a.fills == b.fills
    }

    var body: some View {
        let _ = RenderProbe.hit("plan")
        VStack(alignment: .leading, spacing: 8) {
            // From review on the tabs say what is shown, right under the header as on Tasks.
            if !final {
                HStack(spacing: 8) {
                    Text(title).font(.headline)
                    Spacer(minLength: 0)
                    if let notes { NotesChip(controller: notes, onOpen: onOpenNotes) }
                }
            }
            PlanSection(intakeID: intakeID, tape: tape,
                        loadFile: { [service, intakeID] checkpoint, path in
                            service.checkpointFile(intakeID, checkpoint: checkpoint, path)
                        },
                        onSend: { [service, intakeID] command in service.send(intakeID, command) },
                        selection: select, notes: notes)
                .editHooks(PlanEditHooks(noteShown: noteShown,
                                         onNoteShown: { [service, intakeID] in service.markEditNoteShown(intakeID) },
                                         onConflict: { [service, intakeID] in service.recordEditConflict(intakeID, $0) },
                                         liveTape: { [service, intakeID] in service.tapes[intakeID] },
                                         router: final ? nil : service.editRouter(intakeID),
                                         folds: service.planFolds(intakeID),
                                         scroll: service.planScroll(intakeID),
                                         projectPath: projectPath,
                                         queuedPlan: final ? nil : { [service, intakeID] in service.queuedPlan(intakeID, checkpoint: $0) },
                                         acceptedStamp: acceptedStamp,
                                         typingWon: { [service, intakeID] in service.typingWon(intakeID, checkpoint: $0, plan: $1) },
                                         visuals: service.visualReader(intakeID),
                                         tasks: taskFocus,
                                         taskViewMode: { [service, intakeID, defaultTaskView] in service.taskViewMode(intakeID) ?? defaultTaskView },
                                         onTaskViewMode: { [service, intakeID] in service.setTaskViewMode($0, for: intakeID) }))
                .churnLane(churn)
                .focus(focus)
                .readOnly(final)
                .tab(tab)
                .fills(fills)
        }
        .frame(maxHeight: fills ? .infinity : nil, alignment: .top)
    }
}

/// What the review's graph read re-runs on: the intake, its state (a refused release lands back
/// in review), the human's confirms and edits (drops included, they are in the patch), and Retry.
private struct ReviewKey: Equatable {
    let id: UUID
    let state: IntakeState
    let confirmed: Set<Int>
    let patch: ChangeSetPatch?
    let retry: Int
}

/// What the review's task set is built from (`IntakeDetailView.refreshReviewTasks`).
/// The estimate history as last read, with the snapshot tag it was read at.
private final class EstimateHistoryCache {
    var key: String?
    var rows: [EstimateChange] = []
}

private struct ReviewTasksKey: Equatable {
    let id: UUID
    let amendments: ReviewAmendments
    let drift: [Int: OpDrift]
    /// Released only: the live snapshots, the release's temp-id map, and whether it stopped partway.
    let live: [String: BeadSnapshot]?
    let idMap: [String: String]
    let partial: Bool
    /// Tasks whose swarm agent waits on a person.
    let blocked: Set<String>
}

private struct ReleasedWatchKey: Equatable {
    let id: UUID
    let idMap: [String: String]
}

/// The document's `NSScrollView`, found by `DocumentScrollAnchor` from inside it. A class held
/// in `@State`, so setting it redraws nothing.
final class DocumentScroll {
    weak var view: NSScrollView?
}

/// Sits inside the document and records its enclosing scroll view — the one the pinned block
/// hands wheel events to. Found from inside rather than searched for: the board's tape is a
/// scroll view in the same pane, and a search could land on it.
private struct DocumentScrollAnchor: NSViewRepresentable {
    let scroll: DocumentScroll

    func makeNSView(context: Context) -> AnchorView { AnchorView(scroll: scroll) }
    func updateNSView(_ view: AnchorView, context: Context) {}

    final class AnchorView: NSView {
        let scroll: DocumentScroll
        init(scroll: DocumentScroll) {
            self.scroll = scroll
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let enclosing = enclosingScrollView { scroll.view = enclosing }
        }
    }
}

/// Where a wheel event over the pinned block goes (`WheelToDocument`).
enum WheelRouting {
    /// To the document when it is over the block and not mostly sideways — a sideways one is
    /// the board's tape scrolling along its route. A still event goes too: a trackpad gesture
    /// ends on one, and a scroll view that saw it begin but never end keeps its bounce open.
    static func toDocument(overBlock: Bool, deltaX: CGFloat, deltaY: CGFloat) -> Bool {
        overBlock && abs(deltaY) >= abs(deltaX)
    }
}

/// The pinned block's wheel events, handed to the document's scroll view.
///
/// **Why a monitor, not a `scrollWheel` override.** The block is an overlay beside the document's
/// scroll view, not inside it, and AppKit's hit test over it lands on the pane's hosting view
/// (measured offscreen: every point over the block hit-tested to the `NSHostingView`, never to a
/// view of this block), whose responder chain runs up through its superviews — never down into
/// the scroll view it contains. So no view of the block ever receives the event to forward. A
/// local monitor sees it before the hit test, whichever view it was bound for, and is installed
/// only while the block is on screen.
private struct WheelToDocument: NSViewRepresentable {
    let scroll: DocumentScroll

    func makeNSView(context: Context) -> Forwarder { Forwarder(scroll: scroll) }
    func updateNSView(_ view: Forwarder, context: Context) {}
    static func dismantleNSView(_ view: Forwarder, coordinator: ()) { view.stop() }

    final class Forwarder: NSView {
        let scroll: DocumentScroll
        private var monitor: Any?

        init(scroll: DocumentScroll) {
            self.scroll = scroll
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, let window = self.window, event.window === window, let document = self.scroll.view,
                      WheelRouting.toDocument(overBlock: self.bounds.contains(self.convert(event.locationInWindow, from: nil)),
                                              deltaX: event.scrollingDeltaX, deltaY: event.scrollingDeltaY)
                else { return event }
                document.scrollWheel(with: event)
                return nil
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }
}


/// Observes only the inspector's mode, so a Notes/Rounds switch re-evaluates the column and not
/// the detail pane, `ProjectView` or `RootView` around it (`InspectorModeStore`).
private struct InspectorModeReader<Content: View>: View {
    @ObservedObject var store: InspectorModeStore
    @ObservedObject var tasks: TaskFocusModel
    @ViewBuilder let content: () -> Content

    var body: some View { content() }
}

/// Observes the task focus where the Task inspector reads it. `InspectorModeReader` re-evaluates
/// the column on a focus change, but the ScrollViewReader between the two keeps the content it
/// built while nothing it captured has changed, and the focus lives in the model, not in a
/// captured value: without this the inspector stayed on the first task it showed.
private struct TaskFocusReader<Content: View>: View {
    @ObservedObject var tasks: TaskFocusModel
    @ViewBuilder let content: () -> Content

    var body: some View { content() }
}

/// "4 notes for the next round" beside the plan's heading; opens the rail. Absent with no
/// pending notes (`NotesRailModel.summary`).
private struct NotesChip: View {
    @ObservedObject var controller: PlanNotesController
    let onOpen: () -> Void

    var body: some View {
        if let chip = controller.summary.chip {
            Button(action: onOpen) {
                Text(chip)
                    .font(.system(size: 12))
                    .padding(.horizontal, 9)
                    .frame(height: 22)
                    .notesChipStyle()
            }
            .buttonStyle(.plain)
            .help("Show the notes (⌥⌘I)")
            .accessibilityIdentifier("plan-notes-chip")
        }
    }
}

/// Lays its children out left to right and wraps to a new line when the next one doesn't fit —
/// the header's summary, which at a narrow pane would otherwise truncate the phase it ends on.
private struct WrappingRow: Layout {
    var spacing: CGFloat
    var lineSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        var size = CGSize.zero
        for (i, row) in rows(width: proposal.width ?? .infinity, subviews: subviews).enumerated() {
            var rowWidth: CGFloat = 0
            var rowHeight: CGFloat = 0
            for (j, item) in row.enumerated() {
                rowWidth += item.size.width + (j > 0 ? spacing : 0)
                rowHeight = max(rowHeight, item.size.height)
            }
            size.width = max(size.width, rowWidth)
            size.height += rowHeight + (i > 0 ? lineSpacing : 0)
        }
        return size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            let height = row.map(\.size.height).max() ?? 0
            for item in row {
                item.view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(item.size))
                x += item.size.width + spacing
            }
            y += height + lineSpacing
        }
    }

    private func rows(width: CGFloat, subviews: Subviews) -> [[(view: LayoutSubview, size: CGSize)]] {
        var rows: [[(view: LayoutSubview, size: CGSize)]] = [[]]
        var x: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                rows.append([])
                x = 0
            }
            rows[rows.count - 1].append((view, size))
            x += size.width + spacing
        }
        return rows
    }
}

/// A macOS grouped-form section without `Form`: `Form(.grouped)` is its own scroll view, and
/// nested inside the pane's ScrollView it collapses to no height. Rows sit in one rounded,
/// faintly filled box with inset separators, the way System Settings draws a section.
private struct GroupedRows<Row: View>: View {
    let count: Int
    @ViewBuilder let row: (Int) -> Row

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(0..<count, id: \.self) { i in
                if i > 0 { Divider().padding(.leading, 12) }
                row(i)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(.quinary, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.separator))
    }
}
