import AppKit
import FleetKit
import IntakeKit
import SwiftUI

/// A phone is on this conversation right now.
///
/// **A phone, pulsing rather than blinking.** It began as a plain dot on the argument that the
/// row already carries a status glyph, a conflict marker and an account marker, so a fourth
/// symbol would read as a fourth warning. A dot is also ambiguous in exactly the way this
/// badge must not be — it says "something", where the whole point is to say "your phone". The
/// handset names itself, and the pulse is what keeps it reading as presence rather than as
/// one more state flag.
///
/// The glow is a shadow in the glyph's own colour rather than a blur layer: it stays put under
/// the row's `transition`, where a separately-animated blur would slide at its own rate and
/// arrive after the phone.
private struct PhonePresenceBadge: View {
    /// Driven from `onAppear` rather than a `TimelineView`, so the animation costs nothing
    /// when no phone is attached — which is almost always. A `TimelineView` here would re-run
    /// the whole sidebar row on a display-linked schedule for a badge that is usually absent.
    @State private var pulsing = false

    /// Green, not the accent colour. The accent is whatever the user picked and is already
    /// spoken by selection and by links, so a badge wearing it reads as "selected" at a
    /// glance. Green is the one colour in this sidebar that means *live* — the same thing the
    /// status glyph uses for a running tab — and presence is exactly that claim.
    private static let live = Color.green

    var body: some View {
        Image(systemName: "iphone.gen3")
            // `.caption2` and a semibold weight: at sidebar-row size a phone outline is mostly
            // its bezel, and a lighter stroke reads as a smudge rather than a handset.
            .font(.caption2.weight(.semibold))
            .foregroundStyle(Self.live)
            .shadow(color: Self.live.opacity(pulsing ? 0.9 : 0.25), radius: pulsing ? 4 : 1)
            // A shallower scale range than a dot wants. A glyph with recognisable silhouette
            // has to stay readable AS that glyph through the whole cycle; pulsing it from 0.72
            // turns the phone into a speck at the bottom of every beat.
            .scaleEffect(pulsing ? 1.0 : 0.88)
            .opacity(pulsing ? 1.0 : 0.55)
            .animation(
                // `autoreverses` rather than two keyframes: the ease has to be symmetric or the
                // dot appears to snap at one end of the cycle.
                .easeInOut(duration: 0.9).repeatForever(autoreverses: true),
                value: pulsing
            )
            .onAppear { pulsing = true }
            .accessibilityLabel("A phone is viewing this session")
            .accessibilityIdentifier("session-phone-presence")
            .help("A paired phone has this session open")
    }
}

/// A background task is running under this tab's agent.
///
/// Static, deliberately, where `PhonePresenceBadge` pulses: presence is someone *watching*
/// and wants the eye, whereas this is a fact about the tab that is true for hours at a time.
/// A second pulsing glyph in the same row would turn the sidebar into a christmas tree.
///
/// A closed project does not draw it (`ProjectTally`): it needs nothing from you.
private struct BackgroundWorkBadge: View {
    var body: some View {
        Image(systemName: "terminal.fill")
            .font(.caption2.weight(.semibold))
            // The same green the status glyph used for `.shell` before this became a
            // decoration, so nothing about the sidebar's vocabulary changed — only what the
            // colour is attached to.
            .foregroundStyle(.green)
            .accessibilityHidden(true)   // the row's status label already says it
    }
}

/// One sidebar row. Owns only its transient edit state; the title itself lives in the Store.
private struct SessionRow: View {
    @ObservedObject var store: SessionStore
    let session: Session
    let isConflicted: Bool
    /// Whether this tab's stamped account differs from what its own project resolves to
    /// today — see `SidebarRow.accountMismatched`. A work session left open in a personal
    /// repo shows up here rather than silently running as the wrong login.
    let isAccountMismatched: Bool
    /// This tab's account has a folder signed in as someone other than the login it is pinned
    /// to (`AgentAccount.isMismatched`). Draws the same badge, in its warning form.
    var isLoginMismatched: Bool = false
    /// A phone currently has this conversation open. Presence, not state — see
    /// `FleetService.phoneActiveSessions`.
    var isPhoneActive: Bool = false
    /// A background task is running under this tab's agent. A decoration, not a state — see
    /// `SessionStore.backgroundWorkSessions`.
    var hasBackgroundWork: Bool = false
    /// The swarm annotation when this tab is a swarm agent (L3-S), else nil — non-swarm rows
    /// are unchanged.
    var swarm: SwarmSessionAnnotation? = nil
    /// Leading inset: one level (`SessionSidebar.intakeIndent`) for a session drawn under its
    /// intake's row, so its status glyph sits under the intake's tile.
    var indent: CGFloat = 0

    @State private var isEditing = false
    @State private var draft = ""
    @FocusState private var focused: Bool
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 4) {
            // Leading, unlike the project header's, which stays trailing.
            //
            // A reserved column is what makes that work. `SessionStatusIcon` draws *nothing*
            // for a session with no `claude` running, which on the trailing edge was
            // invisible — the row simply ended — but on the leading edge slides that row's
            // title left and leaves the sidebar's left edge ragged as sessions start and stop.
            //
            // The reservation is a `Color.clear` sibling, NOT `.frame(minWidth:)` on the icon,
            // which was measured not to work: an icon whose body is an unfulfilled `if`
            // resolves to no view at all, and a stack drops an empty subview along with its
            // spacing, so the wrapping frame never gets a chance to floor anything. That cost
            // a launching session's title 20pt (16 column + 4 spacing) until its first status
            // arrived. `Color.clear` is a real subview at every status, so the slot and its
            // spacing always exist. `SessionStatusIconLayoutTests` measures both facts.
            //
            // A ZStack rather than a fixed width, so a glyph wider than the column is never
            // clipped. The sub-agent count used to be that case — drawn beside the glyph, it
            // shifted its row's title right — and now lives at the trailing edge instead (see
            // `SubagentCount` below), so every row's title starts at the same x.
            ZStack(alignment: .leading) {
                Color.clear.frame(width: 16, height: 0)
                SessionStatusIcon(
                    status: store.sidebarStatus(for: session.id),
                    unread: store.unreadIdle.contains(session.id),
                    hasBackgroundWork: store.backgroundWorkSessions.contains(session.id),
                    apiError: store.apiErrors[session.id]
                )
            }

            if isEditing {
                TextField("", text: $draft)
                    .textFieldStyle(.plain)
                    .focused($focused)
                    .accessibilityIdentifier("session-title-field")
                    .onSubmit(commit)
                    .onExitCommand {                      // Esc
                        isEditing = false
                        store.renamingSessionID = nil
                    }
                    .onChange(of: focused) { if !$1 { commit() } }
            } else {
                // The title carries no *SwiftUI* tap recognizer of any kind, and that is
                // still the point.
                //
                // Rename used to start from a hand-rolled double-click detector attached here.
                // It had to go: ANY SwiftUI tap recognizer on this text consumes the
                // mouse-down that `List`'s `.onMove` needs to begin a drag, so a row could not
                // be dragged by the one part of it people actually aim at. Measured in the
                // smoke test — with the recognizer present the drag group fails and the
                // control group (dragging blank row space) passes; with it removed both pass.
                // Exclusive and `simultaneousGesture` variants were both tried and both
                // blocked the drag.
                //
                // Double-click-to-rename is back, and nothing about it lives in this row.
                // `SidebarInputMonitor` (see `SidebarInputMonitor.swift`) watches `.leftMouseDown`
                // from outside the view hierarchy entirely and maps the click to a row itself.
                // Putting ANY `NSView` here — even one whose `hitTest(_:)` returns nil — makes
                // this `Text` unhittable, which was measured at 5 of 5 smoke runs; a gesture
                // recognizer on the table view never fires, because the synthetic double-click
                // delivers no mouse-ups. Rename is also reachable from the context menu and
                // from Return.
                if isPhoneActive {
                    PhonePresenceBadge()
                        // Slides out of the leading edge and takes the title with it, rather
                        // than popping and shoving the row sideways in one frame.
                        .transition(
                            .move(edge: .leading)
                                .combined(with: .opacity)
                                .combined(with: .scale(scale: 0.4, anchor: .leading))
                        )
                }
                // Gated on a status existing, not just on the flag: `restore()` seeds
                // `backgroundWorkSessions` before the first registry tick populates
                // `statuses`, and a badge with no status glyph beside it would be claiming
                // something about a tab this app cannot yet vouch for. The badge catches up
                // at the first tick, same as everything else keyed off `statuses`.
                if hasBackgroundWork, store.status(for: session.id) != nil {
                    BackgroundWorkBadge()
                        .transition(.opacity.combined(with: .scale(scale: 0.6)))
                }
                Text(session.title)
                    .accessibilityIdentifier("session-row-title")
                if let swarm {
                    SwarmRowChips(annotation: swarm)
                }
            }
            Spacer()
            if isAccountMismatched || isLoginMismatched {
                // Small and quiet on purpose — this fires for the rare tab, not the common
                // one, and must not compete with the conflict marker below for attention.
                // Hover names both logins; a click pins it and offers the switch.
                SessionAccountBadge(store: store, sessionID: session.id)
            }
            if isConflicted {
                Image(systemName: "person.2.fill")
                    .foregroundStyle(.secondary)
                    .help("Another tab is on this conversation")
                    .accessibilityIdentifier("session-pin-conflict")
            }
            if let cloud = store.sessionClouds[session.id] {
                // A borderless `Button` for the same reason the close button is one: it is the
                // only clickable construct this row tolerates (see the notes above), and as an
                // `NSControl` the sidebar's input monitor leaves its clicks alone. Always
                // present while the session has cloud machines, so unlike the close button it
                // never shifts the title.
                SessionCloudIcon(cloud: cloud)
            }
            // Last before the close button on purpose: flush right at rest, and the button
            // appearing on hover is what slides it left — no offset or hover state of its own.
            // The display tree, not the stored one: only it marks the agent this tab is
            // waiting on as blocked, which is the row the popover exists to show.
            SubagentCount(status: store.status(for: session.id),
                          tree: store.displaySubagentTree(for: session.id))
            // Absent rather than hidden until hover, as it always was — but the reason has
            // changed with the status icon's move. It used to be that inserting the button is
            // what pushed the status icon left, so no manual offset was needed. The icon is on
            // the leading edge now and nothing trails it but the conflict marker, so this is
            // simply a destructive control kept out of the way until pointed at — the same
            // rule `ProjectHeaderRow`'s close button follows.
            if isHovered {
                Button {
                    store.closeSession(session.id)
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("close-session")
            }
        }
        .padding(.leading, indent)
        // HISTORICAL, and kept because it still constrains what may be added here. The
        // conflict below was between the row's hit-testing and the title's own *SwiftUI* tap
        // recognizer; that recognizer is gone from the title now (see the note on the title
        // `Text`) — double-click is detected by `SidebarInputMonitor`, which adds nothing to
        // this row at all, so the specific breakage described below is not reachable through
        // it. What survives is the finding about `.contentShape` on this HStack, and the two
        // rejected alternatives — one of which, the `NSViewRepresentable`, was re-confirmed
        // the hard way on this branch: it makes the title unhittable even when its `hitTest`
        // returns nil.
        //
        // Hover is tracked without putting `.contentShape(Rectangle())` + `.onHover` on the
        // HStack itself. Applied to the HStack, that pair joins SwiftUI's hit-testing for the
        // row and competed with the title's `.onTapGesture`: it intermittently swallowed the
        // second click of a double click, so the rename detector never saw one. Measured at
        // 4 failures in 5 runs of `testDoubleClickRenamesSession` (a test from the
        // hand-rolled-detector era; it no longer exists — double-click is now covered by
        // the AppKit-recognizer tests in `TerminalSmokeTests.swift`), against 9/9 before
        // these two changes met.
        //
        // `.onHover` alone is safe; it was `.contentShape(Rectangle())` that made the
        // HStack a hit-test participant and let it take the click. Dropping the
        // contentShape costs hovering the empty gap between the title and the icon —
        // hover now follows the row's actual content — which is a smaller price than an
        // intermittently broken rename.
        //
        // Two alternatives were measured and rejected. An `NSViewRepresentable` tracking
        // area in `.background()` is worse than either: a real `NSView` takes over the
        // row's hit-test geometry and makes the title unhittable outright (6 of 6 runs
        // failed, "Not hittable: StaticText ... session-row-title"). Putting
        // `.contentShape` + `.onHover` on a transparent SwiftUI layer behind the row fixes
        // the click theft (6 of 6 rename runs passed) but breaks hover itself, since the
        // content in front of it swallows the hover the layer needs to see.
        //
        // Known wart, unchanged: `.onHover` does not fire while a trackpad scroll is in
        // flight, so a row can hold a stale hover state after scrolling.
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        // Nothing here detects the double-click. It arrives as a `renameRequest` from the
        // sidebar-level event monitor below, for the same reason the title carries no tap
        // recognizer: anything added to a row breaks either the drag or the row's
        // hit-testing. See `SidebarInputMonitor.swift`.
        .onChange(of: store.renameRequest) { _, request in
            guard request == session.id else { return }
            // Clear before the `isEditing` check, not after: a request addressed to this
            // row must always be consumed, even when it arrives while the row is already
            // editing and there is nothing left to do. Combining these into one guard (as
            // a "simplification") skips the clear whenever `isEditing` is true, which
            // leaves `renameRequest` stuck non-nil forever — the Return path guards on
            // `renameRequest == nil`, so that permanently and silently kills
            // Return-to-rename for the rest of the session.
            store.renameRequest = nil
            guard !isEditing else { return }
            beginRename()
        }
        // Teardown safety net. `renamingSessionID` is otherwise only ever cleared from inside
        // this row (commit, Esc, focus loss), so a row destroyed MID-EDIT would strand it — and
        // the Return path refuses to fire while it is set, which would silently kill
        // Return-to-rename for the rest of the process. Reachable: ⌘W closes the session from a
        // menu key equivalent without any focus change, and `observeSurfaceClose` closes a
        // session asynchronously when its shell exits. Whether SwiftUI delivers `focused ->
        // false` during teardown is not something worth betting the feature on.
        .onDisappear { if isEditing { store.renamingSessionID = nil } }
        // A context menu is safe where a tap gesture is not: it responds to a right-click and
        // leaves the primary mouse-down — the one `List`'s drag-to-reorder needs — untouched.
        .contextMenu {
            Button("Mark as Unread") { store.markUnread(session.id) }
                .accessibilityIdentifier("session-mark-unread")
            Divider()
            Button("Rename") { beginRename() }
            // Shown only for a tab whose terminal never forked a shell — the only tab it can
            // help. A menu item that is usually a no-op teaches people to ignore it.
            if !store.hasShellProcess(for: session.id) {
                Button("Restart Terminal") { store.respawnSurface(for: session.id) }
            }
            Button("Close Session") { store.closeSession(session.id) }
        }
    }

    /// Swaps the title for the edit field. Reached from the row's context menu, a
    /// double-click, and Return (via `SessionStore.renameRequest`).
    ///
    /// This replaced a hand-rolled double-click detector on the title text. The history is
    /// worth keeping, because it rules out the fixes that look obvious: an exclusive
    /// `onTapGesture(count: 2)` swallows the single click so the row never reaches the
    /// enclosing `List(selection:)` and will not select; pairing count-2 with count-1 leaves
    /// the count-1 recognizer never firing at all; and detecting the second click by hand
    /// worked for rename but blocked `List`'s drag-to-reorder, because ANY *SwiftUI* tap
    /// recognizer here consumes the mouse-down the drag needs. Both the exclusive and the
    /// `simultaneousGesture` forms were measured against the smoke test and both blocked it.
    /// Double-click is back today, but nothing detects it inside this row: `SidebarInputMonitor`
    /// (`SidebarInputMonitor.swift`) observes `.leftMouseDown` from outside the view hierarchy and
    /// maps the click to a row itself, so the row gains neither a gesture nor a subview.
    /// `.onTapGesture(count: 2)` and `.simultaneousGesture` are still wrong here for the same
    /// reason they always were, and an `NSViewRepresentable` is worse — do not "simplify" this
    /// back to any of them.
    ///
    /// Selecting first is deliberate: renaming a row should also make it the active one.
    private func beginRename() {
        #if DEBUG
        store.tagNextSelectionChange("beginRename()")
        #endif
        store.selectedSessionID = session.id
        draft = session.title
        isEditing = true
        focused = true
        // Publish that a field is open so the sidebar's Return handler stands down. See the
        // note on `renamingSessionID` in the store for the bug this fixes.
        store.renamingSessionID = session.id
    }

    /// Empty input reverts: `rename` ignores it and we simply leave edit mode.
    private func commit() {
        guard isEditing else { return }
        isEditing = false
        store.renamingSessionID = nil
        store.rename(session.id, to: draft)
    }
}

/// Renders the project→session tree and issues create/switch/close intents to the
/// Store. Rendering only: it holds no session state of its own.
struct SessionSidebar: View {
    @ObservedObject var store: SessionStore
    var preferences: PreferencesStore?
    /// Sessions a paired phone currently has open. Passed in rather than read from a service
    /// here: this view renders and holds no state of its own, and the fleet is not its
    /// dependency — `RootView` already owns both.
    var phoneActiveSessions: Set<UUID> = []
    /// Injectable so a future test can drive the close flow without a panel; production
    /// always gets the real alert.
    var confirmer: ProjectCloseConfirming = NSAlertProjectCloseConfirmer()

    /// Owns the sidebar's input monitor. `@StateObject` rather than a fresh instance per
    /// render: the monitor holds `NSEvent` tokens that must be installed once and removed once,
    /// and a value recreated on every body evaluation would leak monitors.
    ///
    /// The monitor works from the real first responder, not `isListFocused` below: Return must
    /// act the instant the table holds focus, inside the same key event.
    @State private var input = SidebarInputMonitor()

    /// Whether the sidebar's table is first responder, for `ProjectHeaderRow`'s hand-drawn
    /// selection only — it decides accent versus gray the way `NSTableView` decides it for a
    /// natively selected session row. Usually false: the terminal `SurfaceView` holds first
    /// responder and neither a click nor Tab moves it. It does become true when
    /// `SidebarInputMonitor` makes the table first responder (a click on the selected row) —
    /// measured on a replica list, where `.focused` on the `List` tracked `makeFirstResponder`
    /// onto its table and back off it. An older note here called it dead because it "never
    /// reported true"; that predates the monitor giving the table focus at all.
    @FocusState private var isListFocused: Bool

    /// Drives both the label and which shortcut the button claims.
    private var isEmpty: Bool { store.repos.isEmpty }

    /// Tracks held modifiers so the button below can relabel itself live while ⌘⇧ is being
    /// pressed on the way to ⌘⇧N — see `NewSessionAffordance.resolve`.
    @StateObject private var modifiers = ModifierWatcher()

    /// This project's agent order — its default agent promoted to the front, per
    /// `PreferencesStore.agentOrder(forProject:)` — which is what makes ⌘N always the agent
    /// this project uses rather than a global default. Falls back to the plain
    /// claude-then-codex default when there is no preferences store (some previews and tests
    /// construct the sidebar without one) or no project to resolve against yet.
    private var agentsForCurrentProject: [AgentSettings] {
        guard let preferences else { return Preferences.defaultAgents }
        guard let project = store.currentProjectPath else { return preferences.preferences.agents }
        return preferences.agentOrder(forProject: project)
    }

    /// The slot the New Session button currently claims.
    private var affordance: NewSessionAffordance.Slot? {
        NewSessionAffordance.resolve(modifiers.flags, in: agentsForCurrentProject)
    }

    /// The motion a disclosure row's own content (the chevron, the count) changes with, in step
    /// with the rows `SidebarRowSlide` moves. Nil, so an instant change, under Reduce Motion.
    static var disclosure: Animation? {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? nil : .easeInOut(duration: SidebarRowSlide.duration)
    }

    /// Opens or closes a project from its row: the chevron and the context menu both land here.
    static func toggleProject(_ id: Repo.ID, in store: SessionStore, table: NSTableView? = nil) {
        guard let repo = store.repos.first(where: { $0.id == id }) else { return }
        slide(below: .project(id), in: store, table: table) {
            store.setCollapsed(!repo.isCollapsed, forProjectAt: id)
        }
    }

    /// `toggleProject`, for an intake's group.
    static func toggleIntake(_ id: UUID, project: Repo.ID, in store: SessionStore, table: NSTableView? = nil) {
        slide(below: .intake(id, project: project), in: store, table: table) { store.toggleIntakeCollapsed(id) }
    }

    /// Makes `change`, which opens or closes `header`, and slides the rows it adds or removes.
    /// `table` is the sidebar's own unless a test passes one. With no table showing these rows, or
    /// under Reduce Motion, the change is simply made.
    private static func slide(below header: SidebarRow?, in store: SessionStore, table: NSTableView? = nil,
                              change: () -> Void) {
        let rows = store.sidebarRows
        // An intake with sessions in two projects has two rows, and both groups change at once.
        let matches = rows.indices.filter { rows[$0].id == header?.id }
        guard matches.count == 1, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let table = table ?? SidebarInputMonitor.sidebarTable, table.numberOfRows == rows.count
        else { return change() }
        SidebarRowSlide.run(in: table, header: matches[0], change: change)
    }

    /// One level in: the width of the status column and its spacing, so a grouped session's
    /// status glyph sits under its intake's tile.
    static let intakeIndent: CGFloat = 20

    var body: some View {
        let conflicted = store.conflictedSessionIDs
        let rows = store.sidebarRows
        let groups: [Repo.ID: [IntakeSessionGrouping.Group]] = Dictionary(
            uniqueKeysWithValues: store.repos.map { ($0.id, store.intakeGroups(for: $0)) })
        let grouped = Set(groups.values.joined().flatMap(\.sessions))
        let mismatched = store.accountMismatchedSessionIDs
        let loginMismatched = store.loginMismatchedSessionIDs
        // The `List`'s one `UUID?` selection routes to either a project or a session — see
        // `SidebarSelection` — but only `SessionRow`'s `.tag(session.id)` reaches it natively.
        // `ProjectHeaderRow` was tagged the same way through Task 2's first pass, and a real
        // GUI run (`testProjectHeadingsReorderByDragging`) caught what that breaks: once a
        // header is selectable, `NSTableView` claims its mouse-down for the table's own
        // selection tracking regardless of which zone (chevron or not) it landed in, so by the
        // time `SidebarInputMonitor`'s post-press click-vs-drag decision runs, the button reads
        // as still held and it declines to fire either `toggleRow` or `selectRow` — a chevron
        // click silently opened the project view instead of collapsing the row. Headers are
        // `.selectionDisabled()` below for that reason; `store.selectProject` is reached solely
        // through the monitor's `selectRow` now, and `ProjectHeaderRow` draws its own selection
        // highlight since the List no longer will (a row background measured to match the native
        // pill — see `ProjectHeaderRow.selectionHighlight`).
        //
        // The inner `#if DEBUG` tag call is TEMPORARY DIAGNOSTIC INSTRUMENTATION from the
        // double-click session-swap investigation (`.superpowers/sdd/quiet-foraging-babbage/
        // task-2-brief.md`), unrelated to the routing above — see the removal checklist on
        // `SessionStore.swift`'s `selectedSessionID` `didSet` comment, which also covers
        // `beginRename()`'s `tagNextSelectionChange` call just above in this file.
        let selectionBinding = Binding<UUID?>(
            // No row is selected under an open document, so clicking the session it covers is a
            // selection change, which is what closes the document.
            get: { store.selectedBookmarkID == nil ? store.selectedProjectID ?? store.selectedSessionID : nil },
            set: { newValue in
                #if DEBUG
                store.tagNextSelectionChange("List(selection:) binding")
                #endif
                switch SidebarSelection.route(
                    newValue, projectIDs: Set(store.repos.map(\.id)),
                    currentProject: store.selectedProjectID
                ) {
                case .project(let id): store.selectProject(id)
                case .session(let id): store.selectedSessionID = id
                // See `SidebarSelection.Route.ignore`'s doc comment: this is `List` echoing the
                // `nil` deselection that selecting a project (below) itself produces, not a
                // choice the user made. Doing nothing here is what leaves the project selected.
                case .ignore: break
                }
            }
        )
        return List(selection: selectionBinding) {
            // One flat ForEach rather than a Section per project: `.onMove` is not supported
            // on a ForEach that yields Sections, and this is what lets one gesture reorder
            // both projects and sessions. See `SidebarRow`.
            ForEach(rows) { row in
                switch row {
                case .project(let projectID):
                    if let repo = store.repos.first(where: { $0.id == projectID }) {
                        ProjectHeaderRow(store: store, repo: repo, isSidebarFocused: isListFocused) {
                            close(projectAt: projectID)
                        }
                        // See the `selectionBinding` comment above: a header must not be
                        // selectable, or its own mouse-down starves the click-vs-drag decision
                        // that makes the chevron collapse it. `ProjectHeaderRow` draws its own
                        // selected look — a row background matched to the native one — instead.
                        .selectionDisabled()
                    }

                case .session(let sessionID, _):
                    // By id alone: see `SidebarRow.session(_:in:)`.
                    if let session = SidebarRow.session(sessionID, in: store.repos) {
                        SessionRow(
                            store: store,
                            session: session,
                            isConflicted: conflicted.contains(session.id),
                            isAccountMismatched: mismatched.contains(session.id),
                            isLoginMismatched: loginMismatched.contains(session.id),
                            isPhoneActive: phoneActiveSessions.contains(session.id),
                            hasBackgroundWork: store.backgroundWorkSessions.contains(session.id),
                            swarm: store.swarmServiceIfBuilt?.annotation(for: session.id),
                            indent: grouped.contains(session.id) ? Self.intakeIndent : 0
                        )
                        .tag(session.id)
                        // Animated HERE, on the container, not inside the badge: the badge is
                        // created and destroyed by the `if`, so it cannot animate its own
                        // arrival — only something that outlives the change can.
                        .animation(.spring(response: 0.35, dampingFraction: 0.75),
                                   value: phoneActiveSessions.contains(session.id))
                        .animation(.spring(response: 0.35, dampingFraction: 0.75),
                                   value: store.backgroundWorkSessions.contains(session.id))
                    }

                case .intake(let intake, let projectID):
                    if let repo = store.repos.first(where: { $0.id == projectID }) {
                        IntakeGroupRow(
                            store: store, intake: intake, repo: repo,
                            sessions: groups[projectID]?.first { $0.intake == intake }?.sessions ?? [],
                            isSidebarFocused: isListFocused
                        )
                        // Like a project header: not selectable (its own mouse-down would starve
                        // the monitor's click-vs-drag decision) and, here, not movable either —
                        // where an intake's row sits is decided by its swarm.
                        .selectionDisabled()
                        .moveDisabled(true)
                    }

                case .empty:
                    Text("No sessions")
                        .font(.subheadline)
                        .foregroundStyle(.tertiary)
                        .selectionDisabled()
                }
            }
            .onMove { store.moveSidebarRows(fromOffsets: $0, toOffset: $1) }
        }
        // Lets `SidebarInputMonitor.isSidebarTable` tell this table apart from `ProjectView`'s
        // Intakes `List` — see that function's doc comment for why the two cannot be told apart
        // by `NSSplitView` subview order alone. Behind the list's own content, never inside a row.
        .background(SidebarTableMarker())
        // Read-only: nothing ever assigns `isListFocused`, so this cannot move focus — assigning
        // it would pull first responder off the terminal. See its doc comment.
        .focused($isListFocused)
        // Double-click-to-rename. The monitor reports a table row index; `sidebarRows` is the
        // same flat array the `ForEach` above renders, so the index maps straight back to a
        // row. Bounds-checked because the index comes from AppKit, not from us, and a
        // non-session row (a project header, or the empty placeholder) is simply ignored.
        // Double-click renames the row under the pointer; Return renames the selected row
        // once the sidebar holds focus. Both live in `SidebarInputMonitor` because neither can
        // be expressed here — see `SidebarInputMonitor.swift` for the four mechanisms measured and
        // the three that failed.
        //
        // The `renameSelected` guard is why a selected-but-invisible session cannot strand a
        // request: collapsing a session's project (`SessionStore.setCollapsed`) does not clear
        // its selection, only hides its row, so the session named by `renamableSessionID` can
        // still be one `cycleSelection` (⌘⇧[/⌘⇧]) no longer even visits — it stops on the
        // collapsed project's own header row instead. Returning false there also leaves the
        // key unconsumed, so Return still reaches whatever else wants it.
        .sidebarInputMonitor(
            input,
            renameRow: { index in
                guard index >= 0, index < store.sidebarRows.count else { return }
                guard case .session(let id, _) = store.sidebarRows[index] else { return }
                // The same one-shot channel the Return path uses, so all three rename entry
                // points converge on `SessionRow`'s single consumer.
                store.renameRequest = id
            },
            renameSelected: {
                // `renamableSessionID` is nil behind a project view, so Return there falls
                // through rather than renaming the hidden session's row.
                guard let selected = store.renamableSessionID,
                      store.renameRequest == nil,
                      // A rename field being open is the case first-responder checks cannot
                      // fully cover; without this the Return that COMMITS a rename would be
                      // eaten here instead.
                      store.renamingSessionID == nil,
                      store.sidebarRows.contains(where: { row in
                          if case .session(let id, _) = row { return id == selected }
                          return false
                      })
                else { return false }
                store.renameRequest = selected
                return true
            },
            // Click-to-collapse. The monitor reports every row it saw a click on, project header
            // or not, so the `case .project` guard is load-bearing rather than defensive:
            // `SidebarRow.projectID` is total across all three cases, and without the guard a
            // click on a *session* row would collapse its parent out from under itself.
            toggleRow: { index in
                let rows = store.sidebarRows
                guard index >= 0, index < rows.count else { return }
                switch rows[index] {
                case .project(let id):
                    Self.toggleProject(id, in: store)
                case .intake(let id, let project):
                    Self.toggleIntake(id, project: project, in: store)
                case .session, .empty:
                    return
                }
            },
            // The ONLY way a project header gets selected — headers are `.selectionDisabled()`
            // above, so `List`'s own selection binding never sees one. `toggleRow`'s guard above
            // and this one both drop anything that is not `case .project`, since a click on a
            // session row is handled by `List`'s own selection binding instead.
            selectRow: { index in
                let rows = store.sidebarRows
                guard index >= 0, index < rows.count else { return false }
                switch rows[index] {
                case .project(let id):
                    store.selectProject(id)
                    return true
                // The intake's title opens it in its project's view, the way the project header's
                // Flight Control indicator does.
                case .intake(let id, let project):
                    store.openIntake(id, inProject: project)
                    return true
                case .session, .empty:
                    return false
                }
            },
            // ← / → on the highlighted project header. `false` (no project selected) leaves the
            // arrow for the table and the terminal.
            // A selected session in an intake's group: ← and → close and open the group.
            setSelectedProjectCollapsed: { collapse in
                var handled = false
                Self.slide(below: store.selectedDisclosureRow, in: store) {
                    handled = store.setSelectedProjectCollapsed(collapse) || store.setSelectedIntakeCollapsed(collapse)
                }
                return handled
            },
            // How the monitor proves the row it decides about is the row that was pressed. A
            // session closing in another project removes a row, and every index below it shifts;
            // `SidebarRow.identityString` does not move.
            rowIdentity: { index in
                guard index >= 0, index < store.sidebarRows.count else { return nil }
                return store.sidebarRows[index].identityString
            }
        )
        .dropDestination(for: URL.self) { urls, _ in
            store.acceptDroppedURLs(urls) != nil
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 6) {
                if let bookmarks = store.bookmarks {
                    BookmarksSidebarButton(store: store, service: bookmarks)
                }
                // A split button when there's a menu to offer: the full-width label runs the
                // default action, and the chevron sits INSIDE the same pill behind a divider,
                // so it reads as one control rather than the stray floating glyph the older
                // two-control pairing drew. Absent while empty, since "Add Project" has no
                // agent or account to choose between, and absent with no project to resolve
                // against yet.
                //
                // Deliberately NOT `.menuStyle(.button)`. That bridges to an AppKit segmented
                // control which sizes itself to its label's intrinsic content and then centres
                // itself in whatever frame it is given — measured at 180.5pt, x=30, inside a
                // 224pt sidebar, and unmoved by `.frame(maxWidth:)`, `.frame(width:)`,
                // `.fixedSize`, `Spacer(minLength:)`, `.buttonStyle(...)` or `.controlSize(...)`.
                // Only longer label *text* grows it. It also flattens the composite label, so
                // the trailing shortcut hint never drew at all. A plain `Button` fills the
                // sidebar and renders the whole label.
                //
                // Neither branch carries a `.keyboardShortcut`. The File menu owns every one of
                // these chords (`NewSessionMenuController`); a view-level copy here was
                // both redundant and unreachable while the terminal has focus, because
                // `MenuKeyEquivalents.perform` only re-offers Ghostty-swallowed keys to
                // `NSApp.mainMenu`. Worse, SwiftUI propagates a shortcut set on a `Menu` to
                // every `Button` in its content, which is what stamped ⌘N onto every row of
                // the dropdown — including account leaves that were never bound to anything.
                if !isEmpty, let preferences, let project = store.currentProjectPath {
                    Button {
                        let agent = affordance?.agent ?? Preferences.defaultAgents[0].id
                        Task { await store.createFromMenu(agent: agent) }
                    } label: {
                        // Inset so the label's trailing shortcut hint clears the chevron
                        // overlaid on top of it.
                        newSessionLabel(trailingInset: Self.chevronWidth)
                    }
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("new-session")
                    .overlay(alignment: .trailing) {
                        HStack(spacing: 0) {
                            Divider().frame(height: 14)
                            Menu {
                                newSessionMenuEntries(preferences: preferences, project: project)
                            } label: {
                                EmptyView()
                            }
                            .menuStyle(.borderlessButton)
                            .frame(width: Self.chevronWidth - 2)
                            .accessibilityIdentifier("new-session-menu")
                        }
                        .padding(.trailing, 3)
                    }
                } else {
                    Button {
                        let agent = affordance?.agent ?? Preferences.defaultAgents[0].id
                        Task { await store.createFromMenu(agent: agent) }
                    } label: {
                        newSessionLabel(trailingInset: 0)
                    }
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("new-session")
                }
            }
            .padding(8)
            .modifier(BugReportNoticeSlot(desk: store.bugReports))
            // Opaque, deliberately not a material. Sidebar rows scroll UNDERNEATH this inset,
            // and `.regularMaterial` (what the floating overlays elsewhere use) blurs sibling
            // content rather than hiding it — session titles read straight through the
            // button's own translucent `.bordered` chrome. `windowBackgroundColor` is the
            // standard opaque chrome colour and tracks light/dark on its own, so the strip
            // stays a solid floor under the control in both appearances.
            .background(Color(nsColor: .windowBackgroundColor))
            // Reads as a bar rather than a button floating on a blank patch, and gives the
            // scrolled content a hard edge to disappear behind.
            .overlay(alignment: .top) { Divider() }
            .onAppear { modifiers.start() }
            .onDisappear { modifiers.stop() }
        }
    }

    /// Width reserved at the button's trailing edge for the chevron overlay, so the label's
    /// shortcut hint never slides underneath it.
    private static let chevronWidth: CGFloat = 20

    /// Shared label for both the split-button and plain-button forms of the new-session
    /// control: the dynamic affordance text plus the shortcut hint. Kept flush against
    /// `body` so it's obviously not intended for reuse outside it. `trailingInset` is the
    /// room the chevron needs; the plain-button branch has no chevron and passes 0.
    private func newSessionLabel(trailingInset: CGFloat) -> some View {
        HStack {
            // The agent name is dynamic — "New Claude Session" by default, changing
            // live to "New Codex Session" the instant ⇧ is held on the way to ⌘⇧N.
            // See `NewSessionAffordance.resolve`.
            Label(isEmpty ? "Add Project" : (affordance?.label ?? "New Session"),
                  systemImage: "plus")
            Spacer()
            // Apple's HIG puts shortcuts on menu items, not buttons. Shown here
            // deliberately so the binding is discoverable without opening the menu;
            // the File menu carries the same shortcuts, one item per agent slot.
            Text(isEmpty ? "⇧⌘A" : (affordance?.shortcutDisplay ?? "⌘N"))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity)
        .padding(.trailing, trailingInset)
    }

    /// Renders `NewSessionAffordance.menu(agents:preferences:resolved:)` as SwiftUI menu content:
    /// one row per agent, nested only when it has more than one account — the pure function
    /// decides the shape, this only decides how a row looks.
    @ViewBuilder
    private func newSessionMenuEntries(preferences: PreferencesStore, project: String) -> some View {
        let agents = preferences.agentOrder(forProject: project)
        let entries = NewSessionAffordance.menu(
            agents: agents, preferences: preferences.preferences,
            resolved: preferences.resolvedAccounts(for: agents, project: project),
            pools: preferences.assignedPoolLabels(for: agents, project: project)
        )
        // Same chord placement the File menu renders, from the same rule: the File menu
        // (`NewSessionMenuModel`) and this dropdown both read `NewSessionAffordance.chords`, so the two can't drift
        // into disagreeing about what ⌘N does.
        let chords = NewSessionAffordance.chords(for: entries, agents: agents)
        ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
            switch entry {
            case .agent(let agent, let account, let isResolved):
                newSessionMenuRow(agent: agent, account: account, isResolved: isResolved,
                                  flat: true, modifiers: chords[.account(account)])
            case .pool(let agent, let label):
                newSessionMenuRow(agent: agent, pool: label, flat: true, modifiers: chords[.pool(agent)])
            case .builtIn(let agent):
                // A flat no-account row is the flat pool row's twin: "New <Agent> Session",
                // launched with no account named, so it runs in the agent's built-in home.
                newSessionMenuRow(agent: agent, pool: agent.displayName, flat: true,
                                  modifiers: chords[.builtIn(agent)])
            case .submenu(let agent, let rows):
                Menu("New \(agent.displayName) Session") {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        switch row {
                        case .agent(let agent, let account, let isResolved):
                            newSessionMenuRow(agent: agent, account: account, isResolved: isResolved,
                                              flat: false, modifiers: chords[.account(account)])
                        case .pool(let agent, let label):
                            newSessionMenuRow(agent: agent, pool: label, flat: false, modifiers: chords[.pool(agent)])
                        case .builtIn, .submenu:
                            EmptyView()
                        }
                    }
                }
            }
        }
    }

    /// One clickable row: "New <Agent> Session" for the common flat case (unchanged from
    /// before nested accounts existed), or the account's own name once nested beneath its
    /// agent.
    ///
    /// The checkmark marks `isResolved` — whichever account ⌘N would actually use — but only
    /// inside a submenu. A flat row is an agent's *only* account, so a tick there marks a
    /// choice that was never offered and reads as if the row were toggled on. This also puts
    /// the sidebar back in step with the File menu, whose `flatAgentRow` never drew one.
    ///
    /// `modifiers` is nil on every row that carries no chord — a leaf that is not its agent's
    /// shortcut leaf, or any agent past the third — so the shortcut is stated once per agent
    /// instead of being inherited by every row, which is what the enclosing `Menu` used to do.
    @ViewBuilder
    private func newSessionMenuRow(
        agent: AgentID, account: UUID, isResolved: Bool, flat: Bool,
        modifiers: NSEvent.ModifierFlags?
    ) -> some View {
        let name = flat ? "New \(agent.displayName) Session"
                         : (preferences?.account(id: account)?.displayName ?? agent.displayName)
        let row = Button {
            Task { await store.createFromMenu(agent: agent, account: account) }
        } label: {
            if isResolved && !flat { Label(name, systemImage: "checkmark") } else { Text(name) }
        }
        if let modifiers {
            row.keyboardShortcut("n", modifiers: NewSessionAffordance.eventModifiers(modifiers))
        } else {
            row
        }
    }

    /// The pool row: launches with no account named, so the project's pool leases the member
    /// with headroom. Always what ⌘N does, so it is ticked whenever it is nested.
    @ViewBuilder
    private func newSessionMenuRow(
        agent: AgentID, pool label: String, flat: Bool, modifiers: NSEvent.ModifierFlags?
    ) -> some View {
        let name = flat ? "New \(agent.displayName) Session" : label
        let row = Button {
            Task { await store.createFromMenu(agent: agent, account: nil) }
        } label: {
            if flat { Text(name) } else { Label(name, systemImage: "checkmark") }
        }
        if let modifiers {
            row.keyboardShortcut("n", modifiers: NewSessionAffordance.eventModifiers(modifiers))
        } else {
            row
        }
    }

    private func close(projectAt id: Repo.ID) {
        let coordinator = ProjectCloseCoordinator(
            store: store, preferences: preferences, confirmer: confirmer
        )
        Task { await coordinator.requestClose(projectAt: id) }
    }
}
