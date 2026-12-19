import IntakeKit
import SwiftUI

/// Root of the window: a split view pairing the repo-grouped session sidebar with the
/// selected session's terminal (or an empty-state prompt when nothing is selected). The
/// `SessionStore` is owned by `FlightDeckApp` as a `@StateObject`, not by this view.
struct RootView: View {
    @ObservedObject var store: SessionStore
    /// Only the sidebar's project-close confirmation reads this; passed rather than
    /// re-created so it is the same instance the Settings scene edits.
    var preferences: PreferencesStore?
    /// Sessions a paired phone has open; only the sidebar reads it.
    var phoneActiveSessions: Set<UUID> = []

    @StateObject private var overlayModel = ToolOverlayModel()
    @StateObject private var overlayMonitor = ToolOverlayInputMonitorBox()
    /// The products on the stages of guided tabs.
    @StateObject private var stageBrowsers = StageBrowsers()
    @State private var shortcutGroups: [ShortcutGroup]?
    /// Cleared by the answer, which also sets `firstRunAnswered`; the sheet has no other way out.
    @State private var firstRunOpen = true
    /// `@State` and not observed: the sheets follow it themselves, and a turn passing redraws nothing here.
    @State private var sheets = RootSheets()

    /// Which node `DependencyDAGOverlay.onSelectNode` last picked, independent of the
    /// focused tab's own bead — the overlay lets you browse the graph without jumping
    /// tabs (`onSelectNode` vs `onJumpToTab`), so this has to be view state the store
    /// doesn't own. Reset on dismiss so the next open starts centered on the focused
    /// agent's own bead again, not wherever the last session left off.
    @State private var observeDAGSelectedBeadID: String?

    var body: some View {
        let _ = RenderProbe.hit("root")
        NavigationSplitView {
            SessionSidebar(store: store, preferences: preferences,
                           phoneActiveSessions: phoneActiveSessions)
                .navigationSplitViewColumnWidth(min: 200, ideal: 240)
        } detail: {
            if let bookmark = store.selectedBookmarkID, let bookmarks = store.bookmarks {
                BookmarkReader(store: store, service: bookmarks, id: bookmark, close: {
                    store.showBookmark(nil)
                    refocusTerminal()
                })
                .id(bookmark)
            } else if let projectID = store.selectedProjectID,
               let repo = store.repos.first(where: { $0.id == projectID }) {
                // Keyed on the project, so its `@State` (seeded from the service: the draft,
                // the composer's size) is never carried from one project into the next.
                ProjectView(store: store, repo: repo)
                    .id(repo.id)
            } else if let surface = store.selectedSessionID.flatMap({ store.surface(for: $0) }) {
                // Beside the terminal of a guided tab, what its conversation has produced. Nothing for any other.
                StageHost(stages: store.guideStages, tab: store.selectedSessionID,
                          agent: store.selectedSessionID.flatMap(store.session(for:))?.agent.displayName ?? "Claude",
                          fontSize: { preferences?.preferences.terminalFontSize }, usualFontSize: store.defaultFontSize, surface: surface,
                          browsers: stageBrowsers) {
                    VStack(spacing: 0) {
                        TerminalPane(store: store)
                            .frame(minWidth: 400, minHeight: 300)
                            // Both float rather than shrinking the terminal: the grid would otherwise
                            // reflow every time either one appeared. Stacked so the find bar and the
                            // tool cluster never contend for the same corner.
                            .overlay(alignment: .topTrailing) {
                                VStack(alignment: .trailing, spacing: 0) {
                                    SearchOverlay(surface: surface)
                                    if let preferences {
                                        ToolOverlay(
                                            store: store,
                                            preferences: preferences,
                                            model: overlayModel,
                                            monitor: overlayMonitor.monitor,
                                            launcher: ShellToolLauncher.configured(preferences)
                                        )
                                    }
                                }
                            }
                        if store.focusedFlywheelIdentity != nil {
                            ObserveRedraw(service: store.observeService) {
                                if let agent = store.focusedObserveAgent() {
                                    ObserveDrawer(agent: agent,
                                                  collapsed: store.observeDrawerCollapsed,
                                                  onToggleCollapse: { store.toggleObserveDrawer() },
                                                  onJumpToRootCause: { store.jumpToObserveRootCause() },
                                                  onOpenDAG: { store.presentObserveDAG() },
                                                  assignment: store.focusedSwarmAssignment(),
                                                  session: store.selectedSessionID,
                                                  swarmRevision: store.swarmServiceIfBuilt?.revision ?? 0,
                                                  onJumpToSession: { store.selectedSessionID = $0 })
                                }
                            }
                        }
                    }
                }
            } else if let why = store.selectedSessionID.flatMap({ store.notStarted[$0] }) {
                ContentUnavailableView {
                    Label("Agent Not Started", systemImage: "arrow.triangle.branch")
                } description: {
                    Text("This agent did not start: \(why).")
                }
            } else {
                ContentUnavailableView {
                    Label("No Session", systemImage: "terminal")
                } description: {
                    Text("Create a session to get started.")
                } actions: {
                    Button("Add Project") { store.addProjectFromMenu() }
                }
            }
        }
        // Sets the WINDOW's title, not a navigation bar's: on macOS `navigationTitle` on a
        // `Window` scene's root view is what writes the title bar, and it re-applies on every
        // body pass, so switching sessions retitles the window with no AppKit reach-through
        // and nothing to keep in sync. Applied to the `NavigationSplitView` itself rather than
        // to either column, which is the placement SwiftUI resolves to the window.
        .navigationTitle(WindowTitle.text(project: store.currentProjectName))
        // The drawer's "open DAG" button (`presentObserveDAG()`) flips this; `onClose`
        // below clears it. Sourced from `focusedObserveProjection()` rather than a single
        // agent, since the overlay draws the whole project's graph.
        .sheet(.dependencies, in: sheets, isPresented: $store.observeDAGPresented, onDismiss: { observeDAGSelectedBeadID = nil }) {
            if let projection = store.focusedObserveProjection() {
                DependencyDAGOverlay(
                    projection: projection,
                    selectedBeadID: observeDAGSelectedBeadID ?? store.focusedObserveAgent()?.bead?.id,
                    onSelectNode: { observeDAGSelectedBeadID = $0 },
                    onJumpToTab: { store.selectObserveSession(forBeadID: $0) },
                    onClose: { store.observeDAGPresented = false }
                )
                .frame(minWidth: 640, minHeight: 440)
            }
        }
        .sheet(.swarmLaunch, in: sheets, item: $store.swarmLaunchRequest) { request in
            let plan = launchPlan(for: request)
            LaunchSheet(model: LaunchSheetModel(request: request, backend: store.swarmService.backend,
                                                service: store.swarmService, registry: store.routingCapabilities,
                                                onLaunched: { record in
                                                    if case .intake(let intakeID, _) = request.filter {
                                                        store.intakeService.noteSwarmLaunched(intakeID, swarm: record.id)
                                                    }
                                                },
                                                eta: plan?.eta, autoWidth: plan?.autoCap),
                        onClose: { store.swarmLaunchRequest = nil })
        }
        // `/switch-account` in a codex or grok tab (`account.pick`). Its keys go to the sheet; the
        // hook that asked has already answered, and the tab behind it is selected.
        .sheet(.accountPick, in: sheets, item: $store.accountPickRequest, onDismiss: refocusTerminal) { request in
            AccountPickerSheet(store: store, request: request,
                               onClose: { store.accountPickRequest = nil })
        }
        // A tab refused because its account's folder is signed in as someone else: the fixes,
        // in place of the alert every other refusal gets (`SessionStore.reportLaunchFailure`).
        .sheet(.accountGuard, in: sheets, item: $store.accountGuardRequest, onDismiss: refocusTerminal) { request in
            AccountGuardSheet(store: store, request: request, onClose: { store.accountGuardRequest = nil })
        }
        // Help → Report a Problem…, and the sidebar notice's "Review…".
        .modifier(BugReportPresenter(sheets: sheets, desk: store.bugReports, onDismiss: refocusTerminal))
        // The direction brief of a guided project whose agent has no plan approval (`guide.confirmBrief`).
        .modifier(BriefConfirmPresenter(sheets: sheets, queue: store.briefConfirms, onDismiss: refocusTerminal))
        // Asked once, on a true first launch. Answering is the only exit
        // (`interactiveDismissDisabled`), and the answer sets `firstRunAnswered`.
        .sheet(.firstRun, in: sheets, isPresented: firstRunPresented, onDismiss: refocusTerminal) {
            FirstRunSheet { mode in
                if let preferences { FirstRun.answer(mode, in: preferences, for: store) }
                if mode != .developer, let window = SessionWindow.main, let screen = window.screen {
                    window.setFrame(StageArrangement.roomy(window.frame, in: screen.visibleFrame), display: true, animate: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
                }
                firstRunOpen = false
            }
            .onAppear { if let preferences { FirstRun.offered(in: preferences, forced: FlightDeckApp.offersFirstRun()) } }
        }
        // Over the whole window, not the detail column: the scrim has to cover the sidebar too,
        // or a click there would change the selection behind an overlay the user is reading.
        .overlay {
            if let groups = shortcutGroups {
                ShortcutOverlay(groups: groups, dismiss: dismissShortcuts)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .flightDeckToggleShortcuts)) { _ in
            if shortcutGroups == nil { shortcutGroups = ShortcutCatalog.currentGroups() }
            else { dismissShortcuts() }
        }
        // ⌃⌘←/→, ⌘⇧], ⌘W, and ⌘⇧T all change the selection without going through this view at
        // all — they act on `store` directly — so without this the overlay stays open, scrim and
        // all, while the tab underneath it has already switched.
        .onChange(of: store.selectedSessionID) {
            if shortcutGroups != nil { dismissShortcuts() }
        }
        // Same for opening or closing a project view, which swaps the detail column without
        // touching `selectedSessionID` at all.
        .onChange(of: store.selectedProjectID) {
            if shortcutGroups != nil { dismissShortcuts() }
        }
    }

    /// Hands focus back to the terminal: the filter field held it, and without this the next
    /// keystroke after Esc goes nowhere visible instead of to the prompt the user came from.
    /// `Ghostty.moveFocus(to:)`, not a raw `makeFirstResponder`: it retries with backoff when
    /// the surface isn't attached to a window yet, which is the established idiom for handing
    /// focus back from a SwiftUI overlay — see `TerminalSearchBar.dismiss()` and the doc
    /// comment on `moveFocus` in `SurfaceConfiguration.swift`.
    private func dismissShortcuts() {
        shortcutGroups = nil
        refocusTerminal()
    }

    /// What the launch sheet reads of an intake launch: its tasks' ETA at a cap, and their auto cap;
    /// none for every ready task.
    private func launchPlan(for request: SwarmLaunchRequest) -> (eta: (Int) -> ETAResult?, autoCap: () -> Int?)? {
        guard case .intake(let id, let tasks) = request.filter else { return nil }
        return store.launchPlan(id, only: Set(tasks))
    }

    /// `preferences` is not observed here, so `firstRunOpen` is what closes the sheet once
    /// answered; `firstRunAnswered` is what keeps it closed on every later launch.
    private var firstRunPresented: Binding<Bool> {
        Binding(
            get: {
                FirstRun.shouldPresent(
                    open: firstRunOpen, suppressedUnderTest: FirstRun.suppressedUnderTest,
                    launchedWithoutSessions: store.launchedWithoutSessions,
                    pending: preferences?.firstRunPending ?? false,
                    answered: preferences?.firstRunAnswered ?? true,
                    forced: FlightDeckApp.offersFirstRun())
            },
            set: { if !$0 { firstRunOpen = false } }
        )
    }

    /// For the same reason as `dismissShortcuts`: a closed sheet leaves nothing holding the keys.
    private func refocusTerminal() {
        if let id = store.selectedSessionID, let surface = store.surface(for: id) {
            Ghostty.moveFocus(to: surface)
        }
    }
}
