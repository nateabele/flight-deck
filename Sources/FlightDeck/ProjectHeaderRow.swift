import AppKit
import FleetKit
import IntakeKit
import SwiftUI

/// A project's row in the sidebar: disclosure chevron, name, and — when collapsed — what the
/// rows it hides would have said (`ProjectTally`): unread, working, needs you.
///
/// The chevron sits on the leading edge, as it does in the Finder and Xcode navigators,
/// rather than using the hover-revealed trailing "Show"/"Hide" that a system `Section`
/// header draws. It is always visible: collapse state has to be legible at a glance, and
/// with the session rows hidden the chevron is the only thing that says so. The close
/// button is the opposite — destructive, so it stays out of the way until pointed at.
struct ProjectHeaderRow: View {
    @ObservedObject var store: SessionStore
    let repo: Repo
    /// Whether the sidebar's table is first responder — `SessionSidebar`'s `@FocusState` on the
    /// `List`. Half of what decides `isEmphasized`; see there.
    let isSidebarFocused: Bool
    let onClose: () -> Void

    @Environment(\.controlActiveState) private var controlActiveState
    @State private var isHovered = false
    @State private var showingFlywheelConfirmation = false
    @State private var showingFlywheelSetupConfirmation = false
    // Read off the main actor while Flight Control is off — see `probeFlywheelStatus`.
    @State private var probedFlywheelStatus: FlywheelStatus?
    @State private var showingSwarmPopover = false
    /// The project's Needs popover, from the menu's "Needs Waiting…".
    @State private var showingNeedsPopover = false
    @State private var showingTurnOff = false
    @State private var showingRemoval = false
    /// The lines the removal dialog lists, read from disk (AGENTS.md, the hooks) when the user
    /// picks "Remove Flight Control from Repo…" rather than from the dialog's `message:`
    /// closure, which SwiftUI rebuilds on every `body` pass whether or not the dialog is up.
    @State private var plannedRemovalChanges: [String] = []
    /// This project's Flight Control status, absorbing `IntakeService`'s publishes so the
    /// indicator redraws only when the status changes. Attached below, only while Flight
    /// Control is on for the project, so a plain project never builds the service.
    @StateObject private var flightControl = FlightControlSidebarModel()
    @ObservedObject private var hookWarnings = HookWarnings.shared

    /// Whether this row should draw as the selected project. A pure static function rather than
    /// a computed property so `SidebarSelectionTests` can assert it without standing up a
    /// `SessionStore` or rendering SwiftUI — see `SessionSidebar`'s doc comment for why this row
    /// can no longer rely on `List`'s own selection highlight to answer the same question.
    static func isSelected(repoID: UUID, selectedProjectID: UUID?) -> Bool {
        repoID == selectedProjectID
    }

    /// Not when the project's view has an intake selected that has its own row: that row draws
    /// the selection instead (`SessionStore.selectedIntakeRow(in:)`).
    private var isSelected: Bool {
        Self.isSelected(repoID: repo.id, selectedProjectID: store.selectedBookmarkID == nil ? store.selectedProjectID : nil)
            && store.selectedIntakeRow(in: repo) == nil
    }

    /// Whether the selected highlight should draw accent-filled rather than system gray — the
    /// same rule `NSTableView` applies to a natively selected session row (`NSTableRowView
    /// .isEmphasized`): its table must be first responder AND its window key. Window-key alone
    /// is not enough, and is what the SDK's `.selection` style follows: in this app the terminal
    /// holds first responder nearly always, so a selected session row is gray most of the time,
    /// and a header keyed on the window alone drew accent blue beside it. Pure and static for the
    /// same reason as `isSelected`.
    static func isEmphasized(
        isSelected: Bool, sidebarFocused: Bool, controlActiveState: ControlActiveState
    ) -> Bool {
        isSelected && sidebarFocused && controlActiveState == .key
    }

    private var isEmphasized: Bool {
        Self.isEmphasized(
            isSelected: isSelected, sidebarFocused: isSidebarFocused,
            controlActiveState: controlActiveState
        )
    }

    var body: some View {
        let _ = RenderProbe.hit("projectHeader")
        // Once per pass: it walks the project's tabs, and an open row draws none of it.
        let tally = repo.isCollapsed ? store.tally(for: repo, plans: flightControl.status) : ProjectTally()
        HStack(spacing: 4) {
            // Nothing in this row toggles anything, and that is load-bearing: a `Button` — or
            // a tap gesture, or an `NSViewRepresentable`, or a recognizer on the table —
            // consumes the mouse-down that `List`'s `.onMove` needs to begin a drag, so a
            // toggle placed here kills reordering everywhere it reaches. The chevron alone was
            // once small enough to dodge that — measured at 8×11pt, `.imageScale(.small)` — but
            // it took repeated tries to hit, and widening it to cover the name took the whole
            // row's drag with it. (An older note here blamed `.rotationEffect` for making the
            // expanded chevron a worse target. Rotating a rect transposes it, so the area is
            // identical; the glyph was simply small.)
            //
            // The toggle is `SidebarInputMonitor`'s instead. It watches mouse-DOWN passively —
            // observing it and returning it unchanged, which is what leaves the drag intact —
            // and then decides whether that press was a click only once the press is over. It
            // cannot watch the mouse-up: `NSTableView` swallows that one inside its own tracking
            // loop, where no local monitor can see it. That file's doc comment has the
            // measurements. The upshot here is that only a click landing in the chevron's zone
            // (`SidebarClickIntent.chevronZoneWidth`: everything left of the name, measured from the cell)
            // collapses the row; a click anywhere else on it selects the project instead —
            // `SidebarInputMonitor.selectRow`, wired to `store.selectProject`, opens the
            // per-project view — and a drag anywhere on the row still reorders. Finder and the
            // Xcode navigator toggle from the whole label, so that precedent no longer applies:
            // this row now has two things a click can mean, not one, and only geometry (not a
            // view Finder's chevron has and this one doesn't) can tell them apart.
            //
            // This row is also NOT in `List`'s own selection any more (`.selectionDisabled()`
            // below): a real GUI run proved a selectable header lets `NSTableView` claim its own
            // mouse-down for row-selection tracking regardless of chevron zone, which starves the
            // click-vs-drag decision above and silently opens the project view on what should
            // have been a collapse. Since the List will not draw a highlight for a row it never
            // selects, `selectionHighlight` below draws one by hand instead.
            //
            // For VoiceOver this row is not actuatable, and the context menu's Expand/Collapse
            // is the accessible route to collapsing a project.
            //
            // An earlier version of this comment justified that with "the button that used to be
            // here was `.accessibilityHidden(true)`, so it was never actuatable". That described
            // the chevron-only button from BEFORE this branch; the one actually removed here
            // spanned the chevron and the name and carried no hidden flag, so `children:
            // .combine` may well have unioned an activate action from it. Nobody checked with
            // Accessibility Inspector, and the claim is deleted rather than restated: measured
            // against where this branch started, the row had no actuatable control then either,
            // so there is nothing here that regressed — but that is a reading of two diffs, not
            // an observation of VoiceOver.
            Image(systemName: "chevron.right")
                .imageScale(.small)
                .foregroundStyle(isSelected ? .primary : .secondary)
                .rotationEffect(.degrees(repo.isCollapsed ? 0 : 90))
                // Invisible on an empty project, but still occupying its space: collapsing the
                // layout instead would knock every project name out of alignment as sessions
                // come and go.
                //
                // The chevron's ZONE still collapses the row while empty, which the `Button`
                // this replaced did not — it was hit-test-disabled there. Geometry, not this
                // `Image`, is what decides the zone (`SidebarClickIntent.chevronZoneWidth`), so
                // making the glyph invisible does not also disable it. Deliberate: the context
                // menu's Expand/Collapse was never gated on emptiness either, so the row now
                // matches it, and collapsing an empty project does something real — it drops the
                // `.empty` placeholder row, whose whole job is to tell expanded-empty apart from
                // collapsed (see `SidebarRow`). Only the chevron GLYPH has nothing to say,
                // because there is nothing to disclose.
                .opacity(repo.sessions.isEmpty ? 0 : 1)
                // Decorative — the row's own label says "collapsed"/"expanded" in words — and
                // this is the ONLY thing here that may ever be hidden. The row is an
                // `.accessibilityElement(children: .combine)`, and combine needs at least one
                // unhidden descendant to build from: hiding anything that contains the title
                // leaves it with none, and SwiftUI drops the entire element,
                // `.accessibilityIdentifier("project-header")` with it.
                // `testProjectHeadingsReorderByDragging` caught that as "0 project headers
                // found", with an assertion message that blamed the seed flag.
                .accessibilityHidden(true)

            // The list's own row font, the same size a session title gets — only the weight
            // is set, so the header still reads as the heading of the rows under it. A fixed
            // `.subheadline` here drew the header a size smaller than every session row, and
            // would have stayed that size under System Settings' "Sidebar icon size", which
            // rescales the inherited font.
            Text(repo.displayName)
                .fontWeight(.semibold)
                .foregroundStyle(isSelected || tally.needsYou > 0 ? .primary : .secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            // 4, not a reserved grab strip: the whole row is drag surface again now that
            // nothing in it takes the mouse-down.
            Spacer(minLength: 4)

            if let hookWarning {
                Image(systemName: "exclamationmark.triangle.fill")
                    .imageScale(.small)
                    .foregroundStyle(.orange)
                    .help(hookWarning)
            }

            if repo.isCollapsed {
                ProjectTallyView(tally: tally, help: tallyHelp(tally)) {
                    if !store.openWaitingSession(in: repo) { flightControl.open(in: store, repoID: repo.id) }
                }
            } else {
                // Open, the rows below say the rest. Only a swarm that stopped on something you must
                // clear is worth a line here; its progress is in "Swarm Details…".
                if let banner = swarmSummary?.banner { SwarmHeaderChip(banner: banner) }
                // Flight Control, at the far end from where a session's status sits. Before the
                // hover-only close button, as the sub-agent count is, so it rests flush right.
                FlightControlSidebarIndicator(status: flightControl.status)
                    .equatable()
                    .onTapGesture { flightControl.open(in: store, repoID: repo.id) }
            }

            if isHovered {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .help("Close Project")
                .accessibilityLabel("Close Project")
                .accessibilityIdentifier("close-project")
            }
        }
        // A native selected `List` row sets this for its content automatically; a hand-drawn
        // selection has to do it itself. Without it, `.secondary`/`.primary` render as if still
        // sitting on the plain sidebar background — which is how the session count, the status
        // icon, and the chevron/title above went unreadable against the accent fill below, and
        // why a hard-coded `.white` (this row's very first attempt) went unreadable the *other*
        // direction on the gray fill. `backgroundProminence` is what every hierarchical
        // `ShapeStyle` reads to pick a legible color for what is behind it. `.increased` only
        // while emphasized, because that is exactly when a native row sets it — measured on a
        // replica list: a selected row reports `.standard` on the gray fill and `.increased` on
        // the accent one. Raising it on gray too lightened the text against a light fill.
        .environment(\.backgroundProminence, isEmphasized ? .increased : .standard)
        // Hand-drawn selection, now that the row is `.selectionDisabled()` and `List` will not
        // draw one of its own — see `isSelected`'s doc comment. A row background rather than a
        // `.background` on this stack: the stack only spans the content, so a fill there hugged
        // the title — short, over-inset, and visibly not the pill a selected session row gets.
        // The row background spans the whole table row, as native selection does.
        .listRowBackground(selectionHighlight)
        // `.contentShape` stays — it is what makes hover cover the whole row rather than just
        // the drawn content. It is safe on its own; it was the `.onTapGesture` it used to sit
        // beside that killed the drag, not the hit-test shape.
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        // The chevron turns with the rows it discloses, not ahead of them.
        .animation(SessionSidebar.disclosure, value: repo.isCollapsed)
        // `.contextMenu`'s content closure is NOT menu-open-only — measured (a build counter
        // inside the closure incremented on every `@Published` re-render, 11 builds for 1
        // mount + 10 state changes with the menu never opened) — so `flywheelStatus`'s on-demand
        // probe has to be memoized here rather than left to run on every render. It runs again
        // when Flight Control goes off, because turning it on installed hooks.
        .task(id: isFlywheelEnabled) { await probeFlywheelStatus() }
        .onAppear { attachFlightControl() }
        .onChange(of: isFlywheelEnabled) { attachFlightControl() }
        .contextMenu {
            Button("New Session") { store.newClaudeTab(in: repo.url) }
            Button(repo.isCollapsed ? "Expand" : "Collapse") { toggle() }
            Divider()
            // A project is a folder, and its path is otherwise only visible in Settings. Both
            // items act on the standardized URL, the same spelling everything else compares.
            Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([repo.url.standardizedFileURL])
            }
            Button("Copy Path") {
                let pasteboard = NSPasteboard.general
                // A pasteboard write without a clear first appends to whatever is already
                // there under other types, which pastes as the previous contents in some apps.
                pasteboard.clearContents()
                pasteboard.setString(repo.url.standardizedFileURL.path, forType: .string)
            }
            Divider()
            Button("Close Project", role: .destructive, action: onClose)
            Divider()
            // Present for every not-yet-enabled project, not only one the probe detected at
            // add-time, so a plain repo with no cached suggestion still gets offered a path in.
            // Title and action fork on detection — a project already carrying `.beads` only
            // needs `enableFlywheel`'s guard+hook install, while a plain repo needs
            // `setupFlywheel` to bootstrap that first. An
            // already-enabled project shows a disabled label instead of a redundant action.
            // Placed directly above "Configure…" by request.
            if isFlywheelEnabled {
                Button("Flight Control coordination enabled") {}
                    .disabled(true)
                Button("Run Ready Tasks…") {
                    store.requestSwarmLaunch(project: repo.url.standardizedFileURL.path, filter: .allReady,
                                             title: repo.displayName)
                }
                if let header = projectSwarmHeader {
                    let service = store.swarmService
                    let project = repo.url.standardizedFileURL.path
                    // One live swarm: the plain labels, acting on its id. Several: every swarm in the project.
                    let only = header.isSeveral ? nil : header.headers[0].record.id
                    let label = header.isSeveral ? " All Swarms" : " Swarm"
                    Button("Swarm Details…") { showingSwarmPopover = true }
                    if header.summary.needsSegment != nil {
                        Button("Needs Waiting…") { showingNeedsPopover = true }
                    }
                    if header.canPause {
                        Button("Pause" + label) { if let only { service.pause(swarm: only) } else { service.pause(project: project) } }
                    }
                    if header.canResume {
                        Button("Resume" + label) { if let only { service.resume(swarm: only) } else { service.resume(project: project) } }
                    }
                    if header.canDrain {
                        Button("Drain" + label) { if let only { service.drain(swarm: only) } else { service.drain(project: project) } }
                    }
                    Button("Stop" + label) { if let only { service.stop(swarm: only) } else { service.stop(project: project) } }
                }
                Button("Turn Off Flight Control…") { showingTurnOff = true }
            } else if flywheelStatus.isFlywheelProject {
                Button("Enable Flight Control…") { showingFlywheelConfirmation = true }
                removeFromRepoItem
            } else {
                Button("Set Up Flight Control…") {
                    Task {
                        await probeFlywheelStatus(evenWithoutTasks: true)
                        showingFlywheelSetupConfirmation = true
                    }
                }
            }
            // Ellipsis because it opens a window, matching "Configure Tools…". Last rather
            // than above Close Project by request.
            Button("Configure…") {
                PreferencesOpener.open(
                    store.preferences,
                    tab: .projects,
                    project: repo.url.standardizedFileURL.path
                )
            }
            .accessibilityIdentifier("project-configure")
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel(tally))
        .accessibilityIdentifier("project-header")
        // The two confirmation dialogs themselves live in `FlywheelEnableDialogs`, shared
        // with `ProjectView`'s empty state so the header menu and that button's "Enable
        // Flight Control…" run the literal same flow.
        .flywheelEnableConfirmations(
            repo: repo, store: store, status: flywheelStatus,
            showingEnableConfirmation: $showingFlywheelConfirmation,
            showingSetupConfirmation: $showingFlywheelSetupConfirmation
        )
        .popover(isPresented: $showingSwarmPopover, arrowEdge: .trailing) {
            if let service = store.swarmServiceIfBuilt, let header = projectSwarmHeader {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(header.headers, id: \.record.id) { entry in
                        VStack(alignment: .leading, spacing: 4) {
                            if header.isSeveral {
                                Text(swarmTitle(entry.record)).font(.subheadline.weight(.semibold))
                                    .padding(.horizontal, 12).padding(.top, 8)
                            }
                            SwarmPopover(record: entry.record,
                                         pools: { ledger, now in service.meterPools(swarm: entry.record.id, ledger: ledger, now: now) },
                                         summary: entry.header,
                                         eta: swarmETA(entry.record),
                                         onPause: { service.pause(swarm: entry.record.id) },
                                         onResume: { service.resume(swarm: entry.record.id) })
                        }
                    }
                }
            }
        }
        .popover(isPresented: $showingNeedsPopover, arrowEdge: .trailing) {
            if let service = store.swarmServiceIfBuilt {
                ProjectNeedsPopover(swarm: service, service: store.intakeService,
                                    project: repo.url.standardizedFileURL.path)
            }
        }
        .confirmationDialog("Turn off Flight Control for \(repo.displayName)?", isPresented: $showingTurnOff) {
            Button("Turn Off") { Task { await store.turnOffFlightControl(project: repo.url.standardizedFileURL.path) } }
        } message: {
            Text("The swarm drains and stops, tasks it claimed go back to open, agents' file locks are released, and Flight Deck stops watching. Hooks, AGENTS.md and the task data stay as they are.")
        }
        .confirmationDialog("Remove Flight Control from \(repo.displayName)?", isPresented: $showingRemoval) {
            Button("Remove", role: .destructive) {
                Task {
                    await store.removeFlightControl(from: repo.url.standardizedFileURL, confirmed: plannedRemovalChanges)
                    await probeFlywheelStatus()
                }
            }
        } message: {
            Text(plannedRemovalChanges.joined(separator: "\n"))
        }
    }

    /// Offered only while Flight Control is off and something of it is still in the repo.
    @ViewBuilder private var removeFromRepoItem: some View {
        if flywheelStatus.removable {
            Button("Remove Flight Control from Repo…") {
                Task {
                    plannedRemovalChanges = await store.flightControlRemoval.plannedChanges(repo: repo.url.standardizedFileURL)
                    showingRemoval = true
                }
            }
        }
    }

    /// The native sidebar selection pill, reproduced. Every number was measured, not chosen:
    /// rendered beside a natively selected row of a `.sidebar` `List`, pixel-diffed, and kept at
    /// the value that diffed least (radii 5–12, continuous and circular, were tried) — the full
    /// row height, inset 10pt from each side of the table, an 8pt continuous corner. The colors
    /// are the two AppKit draws with, which matched the native fill exactly in light and dark.
    /// An unselected row draws nothing, so its row background stays the list's own.
    @ViewBuilder private var selectionHighlight: some View {
        if isSelected {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: isEmphasized
                    ? .selectedContentBackgroundColor
                    : .unemphasizedSelectedContentBackgroundColor))
                .padding(.horizontal, 10)
        }
    }

    private func toggle() {
        SessionSidebar.toggleProject(repo.id, in: store)
    }

    private var projectSwarmHeader: ProjectSwarmHeader? {
        store.swarmServiceIfBuilt?.projectHeader(project: repo.url.standardizedFileURL.path,
                                                 eta: { store.etaCoordinator.snapshots[$0] })
    }

    private var swarmSummary: SwarmHeaderSummary? { projectSwarmHeader?.summary }

    /// Everything the closed row left out, on hover: the counts in words, which plans, the swarm's
    /// progress, and the tab count and background commands that used to sit on the row.
    private func tallyHelp(_ tally: ProjectTally) -> String {
        var lines = tally.words
        if flightControl.status.kind != .idle { lines.append(flightControl.status.help) }
        lines.append(contentsOf: Self.swarmAccessibilityParts(swarmSummary))
        lines.append(repo.sessions.count == 1 ? "1 session" : "\(repo.sessions.count) sessions")
        if store.projectHasBackgroundWork(forProjectAt: repo.id) { lines.append("Background command running") }
        return lines.joined(separator: "\n")
    }

    /// The popover's heading for a swarm: its intake's title, or "Ready tasks" for the project's own.
    private func swarmTitle(_ record: SwarmRecord) -> String {
        guard let id = record.intake, let intake = store.intakeService.intake(id) else { return "Ready tasks" }
        return intake.title ?? IntakeTitle(intake: intake).title
    }

    /// The ETA of the intake the swarm runs for; nil for any other swarm.
    private func swarmETA(_ record: SwarmRecord) -> ETASnapshot? {
        guard case .intake(let id, _) = record.filter else { return nil }
        return store.etaCoordinator.snapshots[id]
    }

    /// The summary and banner as VoiceOver words — the only route, since this row is one
    /// combined accessibility element.
    static func swarmAccessibilityParts(_ summary: SwarmHeaderSummary?) -> [String] {
        guard let summary else { return [] }
        return [summary.text] + (summary.banner.map { [$0] } ?? [])
    }

    /// What is wrong with the project's git hooks, while Flight Control is on.
    static func hookWarning(_ sentences: [String: String], for project: URL, isOn: Bool) -> String? {
        isOn ? sentences[project.standardizedFileURL.path] : nil
    }
    private var hookWarning: String? { Self.hookWarning(hookWarnings.sentences, for: repo.url, isOn: isFlywheelEnabled) }

    private var isFlywheelEnabled: Bool {
        FlywheelEnablement.isEnabled(store.preferences?.projectSettings(repo.url.path))
    }

    /// This row's own probe (`probeFlywheelStatus`), and until that lands the store's suggestion,
    /// which knows whether the project has tasks but not what hooks it has.
    ///
    /// Never probes inline, not even as a last resort: this is read from `.contextMenu`'s content
    /// closure, which SwiftUI rebuilds on every `body` evaluation, menu open or not.
    private var flywheelStatus: FlywheelStatus {
        probedFlywheelStatus ?? store.flywheelSuggestion(for: repo.url) ?? FlywheelStatus(
            hasBeads: false, guardInstalled: false, beadsSyncHooksInstalled: false
        )
    }

    /// Reads the project's hooks, off the main actor. Only while Flight Control is off, when the menu
    /// shows what they are: reading them runs git several times.
    private func probeFlywheelStatus(evenWithoutTasks: Bool = false) async {
        guard !isFlywheelEnabled else { return }
        let status = await FlywheelProjectProbe.status(of: repo.url, evenWithoutTasks: evenWithoutTasks)
        if !Task.isCancelled { probedFlywheelStatus = status }
    }

    /// Follows the project's plans while Flight Control is on, and goes quiet when it is off.
    /// The standardized path, the spelling `IntakeService` keys a project's plans by.
    private func attachFlightControl() {
        let path = repo.url.standardizedFileURL.path
        flightControl.attach(service: isFlywheelEnabled ? store.intakeService : nil, path: path)
    }

    /// The tally reaches VoiceOver as words here; on screen it is numerals and unnamed symbols.
    private func accessibilityLabel(_ tally: ProjectTally) -> String {
        var parts = [repo.displayName]
        parts.append(repo.sessions.count == 1 ? "1 session" : "\(repo.sessions.count) sessions")
        parts.append(repo.isCollapsed ? "collapsed" : "expanded")
        if repo.isCollapsed {
            parts.append(contentsOf: tally.words)
            // Not in the tally, which is only what may need you: said here and on hover.
            if store.projectHasBackgroundWork(forProjectAt: repo.id) {
                parts.append("background command running")
            }
        }
        // The indicator is inside this combined element, whose explicit label replaces its
        // children's, so its words are added here.
        if flightControl.status.kind != .idle { parts.append(flightControl.status.accessibilityLabel) }
        parts.append(contentsOf: Self.swarmAccessibilityParts(swarmSummary))
        if let hookWarning { parts.append(hookWarning) }
        return parts.joined(separator: ", ")
    }
}
