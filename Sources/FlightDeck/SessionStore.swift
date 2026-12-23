// Sources/FlightDeck/SessionStore.swift
import AppKit
import Combine
import FleetKit
import GuideKit
import IntakeKit
import Foundation
import OSLog
import SwiftUI

/// One session's status edge across a single registry tick.
///
/// Three things act on these edges — the unread mark, notifications, and the auto-resume
/// prompt — and each used to re-walk the before/after maps itself. Computing the edges once
/// and handing them out means "what changed" has a single definition. A proper state machine
/// over `SessionActivity` is the next step and is recorded in docs/FOLLOWUPS.md; this is the
/// seam it would slot into.
struct StatusTransition: Equatable {
    let id: UUID
    let old: SessionStatus?
    let new: SessionStatus?
}

/// Single source of truth for repos, sessions, selection, and live surfaces.
/// The sidebar and terminal pane render this and nothing else; only this type
/// creates or frees surfaces.
@MainActor
final class SessionStore: ObservableObject {
    @Published private(set) var repos: [Repo] = [] {
        // See `accountMismatchedSessionIDs`: every session field it reads lives in here.
        didSet {
            accountMismatchCache = nil
            publishPhoneReadFacts()
        }
    }

    /// Live activity per session, merged from two sources: the status registry supplies
    /// `activity`/`waitingFor`, the transcript watchers supply `subagentCount`.
    /// A session with no entry is absent from the map — that renders no icon, which is
    /// deliberately distinct from `.idle`.
    @Published private(set) var statuses: [UUID: SessionStatus] = [:]
    /// Tabs with a background task running under their agent.
    ///
    /// A **decoration**, orthogonal to `statuses` — the same shape and lifetime as
    /// `FleetService.phoneActiveSessions`, and for the same reason: it is a fact *about* a
    /// tab, not a state the tab is in. Kept beside `statuses` rather than inside
    /// `SessionStatus` so that no consumer has to switch on it, and so the activity enum
    /// stays a total ordering of one axis.
    ///
    /// Latched. Upstream reports this only while idle (see `ClaudeStatusFile.Entry
    /// .reportsBackgroundWork`), so a `busy` tick carries the last known value forward and
    /// only a plain `idle` — or a vanished agent — clears it.
    @Published private(set) var backgroundWorkSessions: Set<UUID> = []

    /// Sessions whose last turn died on an API error, keyed by tab. Orthogonal to `statuses`,
    /// like `backgroundWorkSessions`: a tab in here reports `activity: .idle`, because that is
    /// what `claude` writes to its status file once the turn dies. Telling those two idles apart
    /// is the whole point of the badge.
    @Published private(set) var apiErrors: [UUID: SessionAPIError] = [:]

    /// Each session's cloud machines and budget as last RECORDED on the fleet wire; a session
    /// with no machine has no key. `FleetProjection` reads this (the drift-oracle rule
    /// `intakeSummaries` explains), and the sidebar's cloud icon reads it too. Written ONLY by
    /// `recordSessionClouds`, in the same call that records the events.
    @Published private(set) var sessionClouds: [UUID: WireSessionCloud] = [:]

    /// Intakes whose sidebar group is collapsed (`SessionStore+IntakeGroups`). This Mac's own UI
    /// state: the phone keeps its own and neither sends it. Default open, so only closed ones are
    /// stored, under `Self.collapsedIntakesKey` in `intakeCollapseDefaults`.
    @Published private(set) var collapsedIntakes: Set<UUID> = SessionStore.loadCollapsedIntakes()
    /// Where `collapsedIntakes` is saved. Nil saves nothing, which is what a test that toggles
    /// intakes sets so it never writes the user's own preferences.
    var intakeCollapseDefaults: UserDefaults? = .standard
    /// Test seams for rendering the sidebar without a swarm or an intake on disk
    /// (`IntakeGroupSidebarRenderTests`). Production never sets them.
    var intakeGroupsOverride: ((Repo) -> [IntakeSessionGrouping.Group])?
    var intakeSummaryOverrides: [UUID: WireIntakeSummary] = [:]
    /// The Intakes list's selection per project, in place of `IntakeService.selectedIntake` (which
    /// writes the user's defaults).
    var intakeListSelectionOverrides: [Repo.ID: UUID]?

    /// When each tab last changed activity. Beside `statuses`, not inside `SessionStatus`: that
    /// type is compared for equality in `commitStatuses`' change diff and across the suite, and a
    /// timestamp in it would make every tick a change. Plain, not `@Published` — every write
    /// coincides with a `statuses` change, which already republishes.
    private var lastActiveAtByID: [UUID: Date] = [:]

    /// Which dialog each blocked tab is on, by the blocked call's `tool_use_id`. Absent for
    /// every tab this Mac cannot name a dialog for, which is nearly all of them.
    ///
    /// **The third axis of `commitStatuses`, and the reason it exists.** `activity` was the
    /// only thing a client was ever told about a dialog, so one prompt superseded by another
    /// while the session stayed `waiting` moved nothing on the wire and a phone went on
    /// drawing — and offering buttons for — a dialog this Mac had already left. This is
    /// projected into `WireSession.openPromptCall`, so a change of dialog is itself a change
    /// a client can see.
    ///
    /// Not `@Published`: nothing on the desktop renders it. The sidebar shows *that* a tab is
    /// waiting, which `statuses` already says, and publishing a value that moves on a tick
    /// nothing else moved on would invalidate the whole sidebar for no visible difference.
    ///
    /// Rebuilt wholesale by every commit, like `statuses`, so an entry cannot outlive the tab
    /// it names or the dialog it describes.
    private(set) var openPromptCalls: [UUID: String] = [:]

    /// This tick's refusal code for every `waiting` tab `derivedOpenPromptCalls` asked and could
    /// not name — `"prompt_changed"` only; see that method. Not published and not part of
    /// `SessionStatus`: it is a same-tick handoff to `checkStuckPrompts`, which runs moments
    /// later inside `applyRegistry`, not state anything renders.
    ///
    /// Rebuilt wholesale by every `commitStatuses`, like `openPromptCalls` beside it.
    private(set) var openPromptFailureCodes: [UUID: String] = [:]

    /// How this store learns which dialog a tab is blocked on — the call id when one is
    /// nameable, or the derivation's own refusal code when it is not.
    ///
    /// A closure rather than a call into `PromptService`, for two reasons. That service holds
    /// *this* store, so naming it here would be a cycle; and the derivation it runs is
    /// transcript grammar (`OpenPrompt.find` over a tail) that this file has no business
    /// learning a second copy of. `FleetService` installs the real one over the same
    /// `PromptService` an inbound answer is judged against, so what is pushed and what a tap
    /// is refused against are one object reading one transcript.
    ///
    /// **One closure, not two.** This used to be `openPromptCallReader` (the call id) and
    /// `openPromptProbe` (the refusal code) side by side, each running `PromptService`'s own
    /// `pushedOpenPrompt` independently — so every `waiting` tab paid for two transcript-tail
    /// reads a tick, one from `derivedOpenPromptCalls` and a second from `checkStuckPrompts`,
    /// which that method's own former comment named as debt. Both facts come from the same
    /// `Result`, so one closure call now answers both, and `derivedOpenPromptCalls` is the only
    /// place that calls it on a schedule; `probeVerdict` (`dispatchAbort`'s on-demand path) is
    /// the other caller, and an Escape keystroke is not a schedule.
    ///
    /// The outer optional is nil for a store built with no fleet attached at all — every test
    /// that never opens a socket — which `derivedOpenPromptCalls` and `probeVerdict` both read
    /// as "nothing to report" rather than "always stuck". The closure itself returns nil only
    /// when installed but momentarily unable to answer (`PromptService` deallocated under a
    /// weak capture), read the same way.
    ///
    /// **Nil also means "not known yet"** since the probe stopped blocking the main actor: when
    /// the first transcript window misses and a wider read is needed, that read runs off the
    /// main actor, this returns nil for the tick, and `PromptService.onPolledSettled` calls
    /// `recommitStatuses` when it lands. Read the same way as above — no dialog this tick.
    var openPromptProbe: ((UUID) -> Result<String, TimelineErrorCode>?)?

    /// The same question asked by a tap rather than a tick, for `probeVerdict` — which gates a
    /// blind Escape, so it must get a settled answer, never `openPromptProbe`'s "not known
    /// yet". Answers inline (from the same stamp-keyed cache when the transcript is unchanged).
    /// Nil falls back to `openPromptProbe`, which is what a test that installs only that gets.
    var openPromptProbeInline: ((UUID) -> Result<String, TimelineErrorCode>?)?

    /// Which subagent's file holds the call `openPromptCalls` names for a tab, or absent when
    /// it is the tab's own. Asked straight after `openPromptProbe` succeeds, so the two answer
    /// about the same derivation. Without it the phone would page the PARENT's feed for a call
    /// that lives in a subagent's file and never find the card's tool call.
    var openPromptAgentProbe: ((UUID) -> String?)?

    /// This tick's owning subagent for each tab in `openPromptCalls` that a subagent owns.
    /// Rebuilt wholesale by every `commitStatuses`, like `openPromptCalls` beside it.
    private(set) var openPromptAgents: [UUID: String] = [:]

    /// The dialog `openPromptCalls` names, in words, for a tab whose agent's transcript cannot
    /// carry it (`AgentOpenPromptReader.transcriptCarriesOpenPrompt`) — what goes on the wire as
    /// `WireSession.openPrompt`. Asked straight after `openPromptProbe` succeeds, like
    /// `openPromptAgentProbe`, so the id and the words answer about the same derivation. Nil
    /// for a store with no fleet attached, read as "nothing to send".
    var openPromptOfferProbe: ((UUID) -> OpenPrompt?)?

    /// This tick's offered dialog for each tab `openPromptOfferProbe` answered for. Rebuilt
    /// wholesale by every `commitStatuses`, like `openPromptCalls` beside it — which is what
    /// retires a superseded dialog's words on the same tick that retires its id.
    private(set) var openPromptOffers: [UUID: OpenPrompt] = [:]

    /// Session ids in most-recently-active order (index 0 == current selection).
    /// Consulted by `closeSession` so closing the active tab returns to the tab you
    /// were on before it rather than the top of the sidebar. Not persisted: after a
    /// relaunch there is no meaningful "before", and the adjacent fallback covers the
    /// first close.
    private var activationOrder: [UUID] = []

    // TEMPORARY DIAGNOSTIC INSTRUMENTATION — double-click session-swap investigation
    // (`.superpowers/sdd/quiet-foraging-babbage/task-2-brief.md`). `didSet` alone has no
    // caller context, so `selectionChangeReason` is set immediately before each assignment
    // to tag *why* the value is about to change, then logged and reset to "unknown" inside
    // `didSet`.
    //
    // Removal checklist, once the real fix lands (all line references as of this comment —
    // re-check before deleting, since later fix rounds shift them):
    //   In this file (`SessionStore.swift`):
    //     - This comment block and the `#if DEBUG` block right below it: `selectionDebugLogger`,
    //       `selectionChangeReason`, and `tagNextSelectionChange(_:)`.
    //     - The `#if DEBUG` logging block inside `selectedSessionID`'s `didSet` (the
    //       `Self.selectionDebugLogger.debug(...)` call and the `selectionChangeReason =
    //       "unknown"` reset right after it).
    //     - `surface.debugSessionID = id` in `makeAttachSurface(id:...)` and its local comment,
    //       and `surface.debugSessionID = session.id` in `insertSession` and its local comment —
    //       the two places `SessionStore.surfaces` is populated.
    //     - Every `selectionChangeReason = "..."` tag-site: `select(_:selecting:)`, `restore()`,
    //       `selectSession(_:)`, `cycleSelection(forward:)`, `closeSession`'s selected-session
    //       fallback, `reopenLastClosed(project:)`, and `traverseHistory`.
    //   In `SessionSidebar.swift`:
    //     - `beginRename()`'s `store.tagNextSelectionChange("beginRename()")` call.
    //     - `SessionSidebar.body`'s custom `selectionBinding` now also routes project vs.
    //       session selection (see `SidebarSelection`), so it stays — only the inner
    //       `#if DEBUG store.tagNextSelectionChange(...) #endif` line comes out.
    //   In `GhosttyEmbed/SurfaceView_AppKit.swift`:
    //     - `SurfaceView`'s `#if DEBUG` block: `mouseDebugLogger`, `wallClockTimestamp(for:)`,
    //       and `debugSessionID`.
    //     - All four `localEventLeftMouseDown` log calls (branches
    //       `already-first-responder-passthrough`, `swallowed-for-focus-transfer`,
    //       `window-not-key-passthrough`, and `hit-test-miss` — the last one added in the final
    //       review's Fix 3, alongside `clickCount` on the other three).
    //   In `TerminalPane.swift` (added in the final review's Fix 2):
    //     - `reparentDebugLogger`, the `outgoingSessionID` capture ahead of the detach loop, and
    //       the reparent log call in `updateNSView`.
    //   In `GhosttyEmbed/SurfaceConfiguration.swift` (added in the final review's Fix 2):
    //     - `moveFocusDebugLogger` and the log call inside `Ghostty.moveFocus`'s deferred work
    //       item, right before `window.makeFirstResponder(to)`.
    #if DEBUG
    /// Read with:
    /// `log show --predicate 'subsystem == "dev.flightdeck.FlightDeck" AND category == "selection-debug"' --last 30m`
    private static let selectionDebugLogger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.flightdeck.FlightDeck",
        category: "selection-debug"
    )

    private var selectionChangeReason: String = "unknown"

    /// The one way a caller outside this file (`SessionSidebar`) can tag an assignment it is
    /// about to make directly to `selectedSessionID`, since `selectionChangeReason` itself is
    /// private. Diagnostic-only — see the block comment above.
    func tagNextSelectionChange(_ reason: String) {
        selectionChangeReason = reason
    }
    #endif

    /// `didSet` persists every change, including one made through `SessionSidebar`'s
    /// `List(selection:)` binding — the only way selection actually changes in
    /// production, since that binding writes here directly rather than through
    /// `selectSession(_:)`. `persist()` never re-assigns `selectedSessionID`, so this
    /// cannot recurse.
    @Published var selectedSessionID: UUID? {
        didSet {
            // `List(selection:)` can write nil on a deselect between two real clicks
            // (X -> nil -> Y): `oldValue` is nil by the time Y lands, so using it alone as
            // `from` would record nothing and Back from Y would skip X entirely.
            // `lastSelectedSession` remembers the most recent non-nil selection across that
            // gap; it is updated below unconditionally, not just when this change is actually
            // recorded, because it tracks "what was last shown", a fact that is true whether
            // or not the current change happens to be suppressed.
            //
            // `from` is computed before the project-clearing line below, on purpose: what the
            // detail column showed a moment ago is what belongs in history, and if a project
            // view was up, that was the project, not whatever session sat underneath it.
            noteSelectionChange(
                from: displayedTarget(session: oldValue ?? lastSelectedSession),
                to: selectedSessionID.map { SelectionTarget.session(id: $0) }
            )
            if let selectedSessionID {
                lastSelectedSession = selectedSessionID
            }
            // A session and a project are mutually exclusive detail-column contents: selecting
            // one implicitly deselects the other. `didSet` fires on every assignment (see the
            // comment above), so a session reselected onto itself still clears a stray project
            // selection rather than leaving `RootView` showing both a project and a session.
            if selectedSessionID != nil { selectedProjectID = nil }
            selectedBookmarkID = nil
            #if DEBUG
            Self.selectionDebugLogger.debug(
                "selectedSessionID old=\(oldValue?.uuidString ?? "nil", privacy: .public) new=\(self.selectedSessionID?.uuidString ?? "nil", privacy: .public) reason=\(self.selectionChangeReason, privacy: .public) t=\(Date().timeIntervalSince1970, privacy: .public)"
            )
            selectionChangeReason = "unknown"
            #endif
            if let id = selectedSessionID {
                activationOrder.removeAll { $0 == id }
                activationOrder.insert(id, at: 0)
            }
            if let id = selectedSessionID, let at = locate(id) {
                lastActiveProjectURL = URL(
                    fileURLWithPath: repos[at.repo].sessions[at.session].workingDirectory,
                    isDirectory: true
                )
            }
            // Activating a tab is what marks it read. Deliberately not gated on
            // `appIsActive()`: selecting a row is an explicit act, so it counts as looking
            // at it even if the window is not frontmost at that instant.
            if let id = selectedSessionID { setUnread(id, false) }
            // Activating a tab is also when a stale one is sent `/reload-plugins`.
            pluginReload.activated()
            // Safety net against a stranded `renameRequest`: `SessionSidebar`'s Return
            // handler only sets it for a session with a rendered row, but the selection
            // it was issued for can still move out from under it afterward — collapsing
            // the project that owns the selected session, or simply the user clicking a
            // different row before the request is consumed. Any selection change,
            // including one that reassigns the same id, clears the request, so it can
            // never outlive the selection state it was issued for. Swift fires `didSet`
            // on every assignment, not only on a change, which is exactly the guarantee
            // this leans on.
            renameRequest = nil
            persist()
        }
    }

    /// The project whose per-project view fills the detail column, or nil when a session's
    /// terminal does. Deliberately NOT persisted: relaunch lands on the last session, which is
    /// what every existing restore path expects.
    @Published private(set) var selectedProjectID: UUID?

    /// The bookmarked document covering the detail column, or nil. It covers whatever was there,
    /// session or project, and leaves it selected: closing the document goes back to it.
    @Published private(set) var selectedBookmarkID: UUID?
    /// The file the bookmark reader is showing, which the format picker can change. Set by the
    /// reader; read by `ToolRunner` so ⌘O opens the document. Not published: nothing draws it.
    var shownDocument: URL?

    func showBookmark(_ id: UUID?) {
        selectedBookmarkID = id
        // Back on screen, so seen: `deselectProject`'s rule.
        if id == nil, selectedProjectID == nil, let session = selectedSessionID { setUnread(session, false) }
    }

    /// What the conversation is called: its open tab's title, else the name search knows it by.
    func title(ofConversation id: String) -> String? {
        if let uuid = UUID(uuidString: id),
           let session = repos.lazy.flatMap(\.sessions).first(where: { $0.pinnedConversationID == uuid }) { return session.title }
        return nil
    }

    /// What a bookmark added from tab `id` records as its source; nil for no tab, or one that has gone.
    func bookmarkSource(tab id: UUID?) -> BookmarkSource? {
        guard let id, let session = repos.lazy.flatMap(\.sessions).first(where: { $0.id == id }) else { return nil }
        return BookmarkSource(conversationID: session.pinnedConversationID.uuidString, title: session.title)
    }

    /// The bookmarks list and what it reads. nil in a test or before launch finishes.
    var bookmarks: BookmarkService?

    /// The list last recorded on the fleet wire: `FleetProjection` reads this, the
    /// `intakeSummaries` rule.
    private(set) var bookmarkRows: [WireBookmark]?

    func recordBookmarks(_ rows: [WireBookmark]) {
        guard rows != bookmarkRows else { return }
        bookmarkRows = rows
        if let open = selectedBookmarkID, !rows.contains(where: { $0.id == open }) { showBookmark(nil) }
        emit(.bookmarksChanged(rows))
    }

    func selectProject(_ id: UUID) {
        let from = displayedTarget(session: selectedSessionID)
        selectedBookmarkID = nil
        selectedProjectID = id
        noteSelectionChange(from: from, to: displayedTarget(session: selectedSessionID))
        // Project selection is not persisted, but the history is — and nothing else here
        // persists, so without this a relaunch would lose the entry just recorded.
        persist()
    }

    /// The session ⌘R and Return-to-rename act on: the selected one, but only while its
    /// terminal is what the detail column shows. Behind a project view it is still selected
    /// (it is what `deselectProject` falls back to) yet hidden, and renaming a row the user is
    /// not looking at — from a key pressed while looking at something else — is a surprise.
    var renamableSessionID: UUID? { selectedProjectID == nil && selectedBookmarkID == nil ? selectedSessionID : nil }

    /// The project whose view fills the detail column, or nil when a terminal does. ⌘N and
    /// the New Session rows open their tab here: following the session hidden behind the view
    /// opened it in another project and swapped the screen away from the one being looked at.
    var viewedProjectURL: URL? {
        guard let pid = selectedProjectID else { return nil }
        return repos.first { $0.id == pid }?.url
    }

    /// Closes the project view and returns the detail column to whatever session was selected
    /// underneath it — `selectedSessionID` is left alone, not cleared, so the terminal that was
    /// selected before the project view opened is still what the detail column falls back to.
    ///
    /// Nothing in the sidebar calls this: headers are `.selectionDisabled()`, so a project row
    /// can no longer be ⌘-clicked to produce this the way an earlier version of this comment
    /// described (`SidebarSelection.Route` no longer has the case that routed here — see its
    /// `.ignore` case for why a `nil` write while a project is selected is now a no-op instead).
    /// ⌘W reaches it, through `closeSelectedSession`, and anything that later gives
    /// `ProjectView` its own way to close — a back button, Escape — should too, rather than
    /// duplicating the unread-mark handling below.
    ///
    /// Because `selectedSessionID` itself never changes here, its `didSet` — the thing that
    /// normally clears a mark on "looking at it" — never runs. Without the explicit
    /// `setUnread` below, a mark that session acquired while hidden behind the project view
    /// (see `applyReadState`'s `isViewed`) would stay lit on a terminal now back on screen.
    /// Mirrors the `didSet`'s own clear exactly — same helper, same lack of an `appIsActive()`
    /// gate — so returning to a session reads as "viewed" the same way selecting it fresh does.
    func deselectProject() {
        let from = displayedTarget(session: selectedSessionID)
        selectedProjectID = nil
        noteSelectionChange(from: from, to: selectedSessionID.map { SelectionTarget.session(id: $0) })
        if let id = selectedSessionID { setUnread(id, false) }
        persist()
    }

    /// See `SelectionHistory`. Recorded from `selectedSessionID`'s `didSet` — the one funnel
    /// every selection change passes through, the sidebar's `List(selection:)` binding
    /// included, which is why recording in `selectSession(_:)` would miss every click.
    private(set) var selectionHistory = SelectionHistory()

    /// The last non-nil value `selectedSessionID` held, kept across an intervening nil write —
    /// see the comment in `selectedSessionID`'s `didSet` for why a deselect would otherwise
    /// erase the "from" side of the next real transition.
    private var lastSelectedSession: UUID?

    /// Set while `goBack`/`goForward` or `restore` assign the selection: a traversal is not a
    /// new place to record, and restoring last run's selection is not a navigation either. A
    /// session created, reopened, or resumed through `select(_:selecting:)` is NOT suppressed —
    /// the user sees that selection happen, so it belongs in history like any other.
    private var isSuppressingHistory = false

    private func noteSelectionChange(from: SelectionTarget?, to: SelectionTarget?) {
        guard !isSuppressingHistory else { return }
        selectionHistory.record(from: from, to: to)
    }

    /// What the detail column shows: the project view when one is up, else the session. The
    /// history records what the user saw, so a session hidden behind a project view is not a
    /// place they were.
    private func displayedTarget(session: UUID?) -> SelectionTarget? {
        if let pid = selectedProjectID, let repo = repos.first(where: { $0.id == pid }) {
            return .project(path: repo.url.standardizedFileURL.path)
        }
        return session.map { SelectionTarget.session(id: $0) }
    }

    /// Sessions that finished while the user was not looking at them, rendered as the unread
    /// dot in the sidebar. See `SessionReadPolicy`.
    ///
    /// Held here rather than on `SessionStatus` for the same reason as `subagentCounts`:
    /// `applyRegistry` rebuilds every `SessionStatus` wholesale from the registry, so a field
    /// on that type would be clobbered on the next poll. This is view state about the user,
    /// not state `claude` reports.
    ///
    /// Persisted, as of the auto-resume work: what finished while you were away is exactly
    /// what you want to find when you come back, and quitting for the day is the longest
    /// "away" there is. Written by `persist()`, seeded by `restore()`.
    @Published private(set) var unreadIdle: Set<UUID> = []

    /// One-shot request channel for the keyboard rename path: the sidebar's `List` sets this
    /// on Return (it has the selection but no way to reach a specific row's private `@State`),
    /// the matching `SessionRow` observes it via `.onChange`, starts editing, and clears it
    /// back to `nil`. Double-click and the context menu skip this entirely — they already hold
    /// the row and call `beginRename()` directly.
    ///
    /// Transient signal, not durable state: never persisted, and deliberately absent from
    /// `SessionSnapshot`, so it does not appear in what `persist()` writes or `restore()` reads.
    @Published var renameRequest: UUID?

    /// The session whose rename field is currently open, or nil.
    ///
    /// Exists to stop the sidebar's Return-to-rename handler from eating the Return that
    /// COMMITS a rename. Measured: without it, typing a new name and pressing Return left the
    /// title unchanged, because the sidebar's Return handler claimed the key before the field's
    /// `onSubmit` ever saw it, and the smoke test's context-menu rename failed.
    ///
    /// The first-responder check in `SidebarInputMonitor` covers most of this on its own (an
    /// open field editor is not an `NSTableView`), but this flag is what makes the intent
    /// explicit and survives a focus state that has not settled yet. `SessionRow` clears it on
    /// commit, on Esc, on focus loss, and on teardown — all four matter, because a stranded
    /// value disables Return-to-rename for the rest of the process.
    ///
    /// Transient, like `renameRequest`: never persisted, never in the snapshot.
    @Published var renamingSessionID: UUID?

    /// Drives `RootView`'s `DependencyDAGOverlay` sheet — set by `presentObserveDAG()`
    /// (the drawer's "open DAG" button), cleared by the overlay's own `onClose`. Transient
    /// like `renameRequest`/`renamingSessionID` above: never persisted, never in the
    /// snapshot — an Observe overlay left open across a relaunch would have nothing to
    /// resolve `focusedObserveProjection()` against until the fleet reconnects anyway.
    @Published var observeDAGPresented = false

    /// True when this launch found nothing to restore and was not a reset run: when the first-run
    /// question is first asked (`FirstRun.shouldOffer`). An upgrading user has a `sessions.json`,
    /// so it is false for them.
    private(set) var launchedWithoutSessions = false

    /// The launch sheet `RootView` presents. Set from the project header's "Run Ready Tasks…"
    /// and a released intake's "Run Tasks…".
    @Published var swarmLaunchRequest: SwarmLaunchRequest?

    func requestSwarmLaunch(project: String, filter: SwarmFilter, title: String) {
        swarmLaunchRequest = SwarmLaunchRequest(project: project, filter: filter, title: title)
    }

    /// The account picker `RootView` presents over a tab: set by `requestAccountPick` (`account.pick`,
    /// what `/switch-account` does in a codex or grok tab), cleared by the sheet itself. Transient
    /// like `swarmLaunchRequest`: a picker left open across a relaunch has no tab to move.
    @Published var accountPickRequest: AccountPickRequest?

    /// The bug reports agents drafted, and the sheet a person sends one from. A `let` beside the
    /// requests above, not `@Published`: its own views observe it. Connected to a file and a
    /// server by the app only (`FlightDeckApp.makeStore`).
    let bugReports = BugReportDesk()

    /// The sheet that says an account's folder is signed in as someone else and offers the
    /// fixes (`AccountGuardRequest`). Set when a launch or a resume is refused for that reason,
    /// cleared by the sheet. Transient, like the two above.
    @Published var accountGuardRequest: AccountGuardRequest?

    /// The direction briefs waiting for the person to confirm (`guide.confirmBrief`). `RootView`
    /// presents them.
    private(set) lazy var briefConfirms: BriefConfirmQueue = {
        let queue = BriefConfirmQueue(
            isIdle: { [weak self] in self?.status(for: $0)?.activity == .idle },
            tell: { [weak self] in self?.tellBriefAnswer($0, to: $1) })
        queue.isOnStage = { [weak self] in self?.isOnStage($0, askers: $1) ?? false }
        queue.onChange = { [weak self] in
            self?.noteBriefCards()
            // A plan that is not whole is offered for approval because an agent asks.
            self?.guideStages.refresh()
        }
        return queue
    }()

    /// The stages beside the terminals of guided tabs (`GuideStage`). Empty for a person who writes code.
    let guideStages = GuideStages()

    /// The tabs whose agent waits for a brief card, and the card. Written by `noteBriefCards` alone.
    @Published var briefCards: [UUID: UUID] = [:]

    /// Reads and saves an agent's login so a mismatch can be undone (`AccountCredentialVault`).
    /// nil by default and set only by the app: a store built by a test never touches a real
    /// keychain or a real home's login files, whatever else it exercises.
    var accountVault: AccountCredentialVault?

    /// Runs credential work (a keychain tool exec per account) off the main thread. A test
    /// replaces it with `{ $0() }` to run the work inline and assert on the result.
    var credentialWork: (@escaping @Sendable () -> Void) -> Void = { work in
        AccountCredentialVault.queue.async(execute: work)
    }

    /// When each account's saved login was last checked against its files, so the Accounts
    /// pane's two-second timer costs one `security` exec per account every half minute rather
    /// than every tick. A launch, a resume and a finished turn bypass it.
    var accountSnapshotChecked: [UUID: Date] = [:]

    /// Polls an account's folder for the login the user was just sent to make, until it reads as
    /// the pinned one (`signBackIn`). One per account.
    var accountLoginWatchers: [UUID: Task<Void, Never>] = [:]

    /// Weak: `GhosttyApp.shared` is a process-wide static that owns itself for the life of
    /// the process (see `GhosttyApp.shared`'s doc comment); the store must not co-own it.
    private weak var provider: SurfaceProvider?

    /// Live surfaces retained here (not by the SwiftUI view tree) so switching
    /// sessions re-parents rather than recreates. Dropping an entry frees it.
    private var surfaces: [UUID: Ghostty.SurfaceView] = [:]

    /// Which OS process each tab owns, for teardown. See `SurfaceProcessRegistry`.
    let processRegistry = SurfaceProcessRegistry()

    /// The process table the orphan sweep reads. Settable so tests can script it.
    var processInspector: ProcessInspecting = ProcessTree()

    /// Injected for the reason `processInspector` is — see `DisplayInspecting`. Defaults to
    /// `AlwaysDrawableDisplay()`, NOT the real `DisplayState()` (see that type's doc comment
    /// for why the default is inverted from `processInspector`'s). `convenience init(ghostty:...)`
    /// below assigns the real probe immediately after `self.init(provider:...)`, before
    /// `seedInitialSession()` can run; that injection is what makes `canCreateTerminal` mean
    /// anything outside tests — removing it silently disables the guard.
    var display: DisplayInspecting = AlwaysDrawableDisplay()

    /// How a sleeping display is brought back before a terminal is created. Injected on the
    /// same seam and for the same reason as `display`, but defaulting to the **inert**
    /// `NeverWakingDisplay()`: a real waker in a test would physically wake the developer's
    /// screen. `convenience init(ghostty:...)` assigns the real one.
    var displayWaker: DisplayWaking = NeverWakingDisplay()

    /// Every project directory ever added, for cloud-session teleporting. Nil by default so
    /// tests never write the real app-support directory; the production convenience init
    /// points it beside the session snapshot, and only when that snapshot is a file.
    var knownProjects: KnownProjects?

    /// When the last wake attempt failed, so a display that cannot wake is not re-attempted on
    /// every tap. **Only ever consulted when `canCreateTerminal` is already false**, so a
    /// display that comes back is never suppressed by it — it short-circuits first.
    private var lastFailedWake: Date?
    /// Long enough that a burst of taps costs one timeout, short enough that plugging a display
    /// in is noticed almost immediately. Only matters while creation is failing anyway.
    static let wakeRetryCooldown: TimeInterval = 10

    /// This run's own identity, stamped into every snapshot as `owner`. Computed once: it
    /// cannot change for the life of the process, and `persist()` runs on every mutation —
    /// every tab switch, every rename, every registry tick.
    ///
    /// **It must read the real process table, never `processInspector`.** That property is a
    /// test seam, and `owner` is the interlock the launch sweep gates on: a snapshot whose
    /// `owner` is reported alive is left entirely alone. Routing this through the seam would
    /// let a test (or a future refactor tidying "duplicate" inspector use) stamp a fabricated
    /// owner into a real `sessions.json`, and the next launch would then either decline to
    /// sweep real orphans or — worse, if the fake identity is one that happens to be dead —
    /// sweep somebody else's live children. The one value in this file that must come from
    /// the operating system and nowhere else.
    private static let selfIdentity: ProcessIdentity? = ProcessTree().identity(of: getpid())

    /// The most recently constructed store.
    ///
    /// A fallback for `AppDelegate`, which normally learns about the store through
    /// `.flightDeckStoreReady`. That notification only reaches the delegate because
    /// `FlightDeckApp` happens to build the store inside a SwiftUI `@autoclosure`, deferred for
    /// an entirely unrelated reason (`NSApp` does not exist during `App.init`). Constructing it
    /// eagerly instead — a plausible "cleanup" — would post the notification before the
    /// delegate's observer exists, turning `applicationShouldTerminate` into an immediate
    /// `.terminateNow` that reaps nothing at all, silently, with no test failing. Weak so the
    /// store's lifetime is still owned by the `@StateObject` that holds it.
    static weak var current: SessionStore?

    /// Off-main-actor process teardown. See `SessionReaper`.
    private let reaper: SessionReaper
    var reapReporter: ReapReporting? = LoggingReapReporter()

    /// Surfaces whose tab is gone but whose process is still being killed.
    ///
    /// Holding the view here is what orders the teardown correctly: releasing it runs
    /// `ghostty_surface_free`, which joins libghostty's IO thread and spins in its own
    /// `killpg` loop *on the main actor*. Reaping first means that loop finds a dead child
    /// and returns at once instead of blocking the UI.
    private var parkedSurfaces: [UUID: Ghostty.SurfaceView] = [:]

    /// What one tab is currently observing, and through which agent-as-account.
    ///
    /// The instance is carried here rather than looked up from `repos` on demand because
    /// `closeSession` removes the session before it detaches, so by then there is nothing
    /// left to ask. The account half matters as much as the agent half: the runtime holding
    /// this attachment is one account's, and `detach` on another account's would silently
    /// leave the watcher running.
    private struct TabAttachment {
        let instance: AgentInstance
        let binding: AgentBinding
        let token: AttachmentToken
    }

    /// One agent attachment per tab, torn down with the tab. Replaces the per-session
    /// `TranscriptWatcher` this used to hold: the watcher now lives inside `ClaudeRuntime`,
    /// and what the store keeps here is keyed by tab only. Nothing scans this table to
    /// decide which tabs an event belongs to — that routing is decided entirely by the
    /// `AttachmentToken` the runtime hands back from `attach`, which names the tab directly.
    private var attachments: [UUID: TabAttachment] = [:] {
        didSet { publishPhoneReadFacts() }
    }

    /// The agent integrations, one per `AgentInstance` — an agent *as an account*, not per
    /// agent. Two logins are two adapters: what binds a process to a login is a home
    /// directory, so one adapter answering for both would have to be told which on every
    /// call, and would be exactly one forgotten argument away from running a tab as the
    /// wrong user.
    ///
    /// Built on first request rather than from a `lazy` literal, so a store that never
    /// creates a tab still builds nothing and no account is assumed at construction time.
    /// Options are chosen alongside the adapter in `options(for:)`, which is what makes
    /// `ClaudeAdapter`'s "a codex payload here is a programming error" true by construction
    /// rather than by convention.
    private var adapters: [AgentInstance: any AgentAdapter] = [:] {
        didSet { republishPhoneReadFacts() }
    }

    /// The observation half, also one per instance: both agents multiplex a single per-account
    /// source across every tab *of one account*, so a runtime per tab would re-scan claude's
    /// registry once per tab, while a runtime per agent would have one attachment table
    /// standing for two homes. See `AgentRuntime`.
    private var runtimes: [AgentInstance: any AgentRuntime] = [:]

    /// Reports live conversation text to ⌘K search as it streams in, so a session need not
    /// wait for the next backfill to become searchable. Set by `AppDelegate` once the index
    /// exists — nil in every test and for the very start of a real launch, so a `ClaudeRuntime`
    /// built before then, or in any test, carries no dependency on search at all.
    var searchIndex: SearchIndex?

    /// The settings payload that goes with an agent, chosen from the same `AgentID` the
    /// adapter is. Pairing them here — rather than letting a call site pass whichever it
    /// happens to hold — is what makes handing `ClaudeAdapter` a `.codex` payload (which it
    /// degrades from rather than traps on) unreachable by construction.
    ///
    /// `project` is a path, not a session: preferences are resolved from the project a tab is
    /// *filed under*, which is not where `claude` is necessarily writing. See `restore`.
    ///
    /// One resolution path for both agents: `PreferencesStore.resolvedOptions(for:project:)`
    /// merges the project's per-agent override over the global row, claude and codex alike.
    /// This used to hand codex a hardcoded `CodexThreadOptions()`, which made every control in
    /// the Codex pane inert — a user who chose the `read-only` sandbox silently got codex's
    /// default.
    private func options(for agent: AgentID, project: String) -> AgentOptions {
        let options: AgentOptions
        options = preferences?.resolvedOptions(for: agent, project: project) ?? AgentOptions.empty(for: agent)
        let guided = preferences?.isGuided(project: project) ?? false
        // Here, so both of codex's routes carry it: `thread/start`/`thread/resume` params on the
        // shared daemon, and the flags typed at a TUI that runs its own app-server.
        if case .codex(let codex) = options { return .codex(GuideLaunch.codexOptions(codex, guided: guided)) }
        // The bundled plugin rides in as an ordinary `--plugin-dir` entry so it serialises,
        // quotes and round-trips exactly like a user's own. Done here rather than in
        // `ClaudeAdapter` so `launchCommand`/`resumeCommand` stay byte-identical
        // pass-throughs to `ClaudeSession` — a property `ClaudeAdapterTests` pins. A no-op
        // for `.codex`, and for `.claude` under `scripts/test-unit.sh`, where `Bundle.main`
        // is the `xctest` tool rather than the app — see `ClaudePluginLocationTests` for the
        // composition exercised against a bundle that does carry the plugin.
        //
        // The status line's layout settings are the user's for the account a new tab here would
        // run as. A restored tab on another account can differ in padding only: its command is
        // resolved against its own account in `launchEnvironment`.
        guard agent == .claude else { return options }
        let account = preferences?.account(for: .claude, project: project)
        let applied = ClaudePluginLocation.applying(
            to: options, bundle: .main,
            userStatusLine: claudeUserStatusLine(project: project, account: account),
            theme: claudeTheme(project: project, account: account),
            projectDirectory: URL(fileURLWithPath: project, isDirectory: true))
        // The guide pack and its permission profile are added here for the same reason as the
        // bundled plugin above. The pack is materialized only for a guided project, so every
        // other tab's status poll does no extra disk work; `applying` above already re-checks
        // its own copy on each call, and `materialize` rewrites nothing that is unchanged.
        return GuideLaunch.claudeOptions(applied, guided: guided,
                                         guidePack: guided ? GuidePluginLocation.current(bundle: .main) : nil)
    }

    /// The theme a claude tab here runs under, so its colours follow the terminal's light/dark
    /// palette (see `ClaudeStatusLine.theme`). Like the status line, from the user's flags.
    private func claudeTheme(project: String, account: AgentAccount?) -> String? {
        var flags = FlagSet()
        if case .claude(let f)? = preferences?.resolvedOptions(for: .claude, project: project) { flags = f }
        return ClaudeStatusLine.theme(flags: flags, configHome: account?.home ?? AgentID.claude.builtInHome,
                                      projectDirectory: URL(fileURLWithPath: project, isDirectory: true))
    }

    /// The status line a claude tab would show without Flight Deck: the command our wrapper must
    /// keep running. Resolved from the user's flags, not the launch options, because those
    /// already carry our own `--settings`.
    private func claudeUserStatusLine(project: String, account: AgentAccount?) -> ClaudeStatusLine.User? {
        var flags = FlagSet()
        if case .claude(let f)? = preferences?.resolvedOptions(for: .claude, project: project) { flags = f }
        return ClaudeStatusLine.user(flags: flags, configHome: account?.home ?? AgentID.claude.builtInHome,
                                     projectDirectory: URL(fileURLWithPath: project, isDirectory: true))
    }

    /// The options a tab launches with: the project's resolved preferences, with a swarm task's
    /// overrides laid on top by the agent's own routing capability. Overrides the agent cannot
    /// apply refuse the launch — a task routed to a model must never quietly run on another.
    /// A tab's options for a relaunch: its project's settings, with the overrides it was
    /// started on laid back over them (`Session.launchOverrides`). An override the agent no
    /// longer takes falls back to the project's settings rather than refusing the relaunch.
    func options(for session: Session, project: String) -> AgentOptions {
        let base = options(for: session.agent, project: project)
        guard let overrides = session.launchOverrides,
              let capabilities = routingCapabilities.capabilities(for: session.agent),
              case .supported(let applied) = capabilities.applying(overrides, to: base)
        else { return base }
        return applied
    }

    /// The overrides worth keeping on a tab: nil for none at all.
    static func kept(_ overrides: LaunchOverrides?) -> LaunchOverrides? {
        guard let overrides, !overrides.isEmpty else { return nil }
        return overrides
    }

    func launchOptions(for agent: AgentID, project: String, overrides: LaunchOverrides?) -> Result<AgentOptions, AgentLaunchError> {
        let base = options(for: agent, project: project)
        guard let overrides, !overrides.isEmpty else { return .success(base) }
        guard let capabilities = routingCapabilities.capabilities(for: agent) else {
            return .failure(.agentFailed(agent: agent.displayName, why: "it has no routing capabilities"))
        }
        switch capabilities.applying(overrides, to: base) {
        case .supported(let applied): return .success(applied)
        case .unsupported(let reason): return .failure(.agentFailed(agent: agent.displayName, why: reason))
        }
    }

    /// Codex's half of the two dictionaries above, held together rather than as four fields
    /// because the four are inseparable: the adapter and the runtime are only usable through
    /// the one `CodexRPC` that speaks to the one app-server process they share.
    ///
    /// A class so the transport's termination hook can be wired to the client it belongs to
    /// while both are being constructed. `@MainActor` explicitly: a nested type does not
    /// inherit its enclosing type's isolation, and every piece it holds is main-actor bound.
    @MainActor
    private final class CodexStack {
        let transport: CodexProcessTransport
        let rpc: CodexRPC
        var adapter: CodexAdapter
        let runtime: CodexRuntime
        let dialogs: CodexNativeDialogs

        /// `home` and `indexURL` are two views of one account and must agree: the app-server
        /// spawned in that home is the process that *writes* the index the runtime tails, so
        /// a stack whose two halves named different homes would watch a file nothing writes.
        init(
            clock: WatchClock?, home: URL, indexURL: URL,
            searchIndex: @escaping () -> SearchIndex?,
            projectPath: @escaping (UUID) -> String?,
            workingDirectory: @escaping (UUID) -> String?
        ) {
            transport = CodexProcessTransport(home: home)
            rpc = CodexRPC(transport: transport)
            dialogs = CodexNativeDialogs(rpc: rpc)
            dialogs.parentLookup = { [weak rpc] thread in
                guard let rpc, let result = try? await rpc.request("thread/read", ["threadId": thread.uuidString.lowercased()], timeoutSeconds: 3),
                      let info = result["thread"] as? [String: Any], let parent = info["parentThreadId"] as? String else { return nil }
                return UUID(uuidString: parent)
            }
            dialogs.fileChangeLookup = { [weak rpc] thread, item in
                guard let rpc, let result = try? await rpc.request("thread/read", ["threadId": thread.uuidString.lowercased(), "includeTurns": true], timeoutSeconds: 3),
                      let info = result["thread"] as? [String: Any], let turns = info["turns"] as? [[String: Any]] else { return nil }
                return turns.reversed().flatMap { $0["items"] as? [[String: Any]] ?? [] }
                    .first { $0["id"] as? String == item }?["changes"]
            }
            adapter = CodexAdapter(rpc: rpc, nativeDialogs: dialogs)
            runtime = CodexRuntime(
                clock: clock, indexURL: indexURL, searchIndex: searchIndex,
                projectPath: projectPath, workingDirectory: workingDirectory
            )
            dialogs.onChange = { [weak runtime] thread, activity in
                runtime?.receiveNativeStatus(thread: thread, activity: activity)
            }
            rpc.onServerRequest = { [weak dialogs] id, method, params in
                dialogs?.receive(id: id, method: method, params: params)
            }
            // The hook `CodexProcessTransport` exposes exists for exactly this. Without it a
            // mid-session app-server crash leaves every in-flight request suspended forever —
            // a tab waiting on a dead process is indistinguishable from a hung agent, which is
            // the failure mode `CodexRPC` documents as the worst it can have. Weak so the
            // transport's callback does not retain the client that already owns it.
            transport.onTerminate = { [weak rpc] in rpc?.transportClosed() }
        }
    }

    /// Codex's stacks, one per account, each built on first use and dropped with that
    /// account's last codex tab.
    ///
    /// Empty until something actually needs codex: a user who never opens a codex tab must
    /// never have `codex app-server` spawned behind their back, so neither an entry here nor
    /// the process it eventually holds is created at launch. Building one spawns nothing
    /// either — `startCodex()` is the only thing that runs a process, and only
    /// `createSession` and `resumeRestoredCodex` reach it.
    ///
    /// One per account rather than one outright, because a `CODEX_HOME` is chosen when the
    /// process is spawned: a single app-server can only ever answer for a single login. The
    /// key is `AgentInstance.account`, nil included — see there for why a nil key and an id
    /// key can never both stand for the same home, which is what keeps two app-servers off
    /// one `session_index.jsonl`.
    private var codexStacks: [UUID?: CodexStack] = [:]

    /// Serialises spawn + handshake so N tabs created at once produce one app-server per
    /// account — and so a second account's first tab does not queue behind the first
    /// account's `initialize`.
    ///
    /// A `Task` rather than a `Bool` because the handshake is `async`: a second creation
    /// racing the first has to *wait* for the same `initialize` to be answered, not proceed
    /// against a process that has not spoken yet.
    private var codexHandshake: [UUID?: Task<Void, Error>] = [:]
    private var codexReconnect: [UUID?: Task<Void, Never>] = [:]

    /// Every codex app-server notification, with the account its server answers for. Flight
    /// Control's usage meter reads `account/rateLimits/updated` here (L3-U); with no listener
    /// they are dropped, as they always were.
    var onCodexNotification: (@MainActor (UUID?, String, [String: Any]) -> Void)?

    /// Test seam. Proves the app-server's lifetime — lazy on first codex use, gone with the
    /// last codex tab or with its process — without spawning a process to observe it.
    var hasCodexStackForTesting: Bool { !codexStacks.isEmpty }

    /// Test seam. The per-account half of the above: "one home, one app-server" is a count,
    /// not a boolean, and only a count can catch a second stack on a home that already had
    /// one.
    var codexStackCountForTesting: Int { codexStacks.count }

    /// Test seams for the same fact about the other two registries. Sizes rather than
    /// identities because `ClaudeAdapter` is a struct: there is nothing to compare two
    /// adapters by, so how many were built is the only thing observable from outside.
    var adapterCountForTesting: Int { adapters.count }
    var runtimeCountForTesting: Int { runtimes.count }

    /// Test seam. Counts how many times a path asked for a *started* app-server, which is
    /// the thing a restored codex tab was missing and the thing no committed test may let
    /// actually happen. `hasCodexStackForTesting` cannot stand in for it: building the stack
    /// spawns nothing, and `restore` built one long before it started one.
    private(set) var codexServerRequestsForTesting = 0

    /// Test seam. The restore path's codex work is asynchronous by necessity — it starts an
    /// app-server and asks it whether a thread still exists — but `restore` itself must stay
    /// synchronous for `SessionStore.init`. Exposing the task is what lets a test await that
    /// work instead of polling for it. `reopenLastClosed` reuses it for the same reason.
    private(set) var codexRestoreTask: Task<Void, Never>?

    /// Why a tab has no terminal, for a lane's tab that Flight Deck will not start (`readyInLane`).
    /// Its pane shows this. Forgotten with the tab, or once the tab starts.
    @Published private(set) var notStarted: [UUID: String] = [:]

    /// Test seam: whether a lane's worktree is still on disk.
    var laneWorktreeExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }

    /// The lane that this conversation, or else this folder, belongs to. A conversation opened from search
    /// has no record of its lane, and this gives it back (`SwarmService.lane`). Nil until there are swarms.
    var liveLane: (_ conversation: UUID, _ folder: String) -> LaneRef? = { _, _ in nil }

    /// What ⌘⇧T walks back through. Not `@Published` and never persisted: nothing renders it,
    /// and a relaunch already restores the deck you left — a stack that survived one would
    /// offer to reopen tabs from a run you have since replaced. See `ClosedSessionHistory`.
    private var closedSessions = ClosedSessionHistory()

    /// Test seam. Drives the exact path a crashed `codex app-server` takes, which can
    /// otherwise only be produced by killing a real process the committed suite may not spawn.
    /// Takes the account explicitly rather than terminating whatever is running: a test that
    /// means to crash one login's app-server must not silently crash the other's.
    func simulateCodexTerminationForTesting(account: UUID?) {
        codexStacks[account]?.transport.simulateProcessTerminationForTesting()
    }

    /// Test seam. The home this account's app-server *would* be spawned in — the one fact
    /// about the spawn that has to be checkable without spawning, since a process launched in
    /// the wrong home is indistinguishable from a working one until its renames never arrive.
    func codexTransportHomeForTesting(account: UUID?) -> URL? {
        codexStacks[account]?.transport.home
    }

    /// Builds this account's stack on first ask and memoizes it. Starts no process; see
    /// `startCodex`.
    private func makeCodexStackIfNeeded(account: UUID?) -> CodexStack {
        if let existing = codexStacks[account] { return existing }
        // This account's index, not the app's: the stack's name watcher tails the file that
        // this login's `CODEX_HOME` indexes, which is the only place its renames appear. The
        // home goes with it, because the app-server this stack spawns has to be the process
        // writing that file — see `CodexStack.init`.
        // `searchIndex`, `projectPath` and `workingDirectory` mirror the closures
        // `runtime(for:)` builds for `ClaudeRuntime` below — re-read live rather than
        // resolved once, for the same reason: a stack built before `AppDelegate` wires up
        // search still gets live indexing the moment it is, and a tab moved to another
        // project or followed into a worktree keeps crediting where it actually is now.
        let stack = CodexStack(
            clock: clock,
            home: home(ofAccount: account, agent: .codex),
            indexURL: codexIndexURL(for: account),
            searchIndex: { [weak self] in self?.searchIndex },
            projectPath: { [weak self] conversationID in
                self?.repos.flatMap(\.sessions)
                    .first { $0.pinnedConversationID == conversationID }?.workingDirectory
            },
            workingDirectory: { [weak self] conversationID in
                self?.repos.flatMap(\.sessions)
                    .first { $0.pinnedConversationID == conversationID }?.transcriptDirectory
            }
        )
        // Picked up at construction, not left to `controlSocket`'s own `didSet`: that observer
        // only fires on a value already set by the time this stack is built. Without this line,
        // a stack built AFTER `FlightDeckApp` already set `controlSocket` (the common case — the
        // app wires its socket up before a user opens any codex tab) would carry a `nil` adapter
        // forever, since nothing would ever assign to `controlSocket` again to trigger `didSet`.
        stack.adapter.controlSocket = controlSocket
        stack.adapter.configDirectory = home(ofAccount: account, agent: .codex)
        // Read the active screen without injector(for:), which would wake sleeping tabs.
        stack.runtime.readViewport = { [weak self] tab in
            guard let self, self.moving[tab] == nil else { return nil }
            return (self.injectorOverride ?? self.surfaces[tab])?.readViewport()
        }
        // Composed on top of the stack's own hook rather than replacing it: failing every
        // in-flight request is the stack's job, forgetting the stack is the store's, and both
        // have to happen for the same event.
        //
        // Forgetting is what keeps a crash from wedging codex for the rest of the run.
        // `transportClosed()` resumes what is pending at that moment and latches nothing, so
        // a `codexStacks`/`codexHandshake` entry left standing means the next creation on
        // that account returns the already-succeeded handshake without re-probing, writes
        // `thread/start` into a dead pipe (`send` swallows the failure), and suspends on a
        // continuation nothing will ever resume — the same hang one session later, with no
        // alert and no failed `Result`.
        let failInFlightRequests = stack.transport.onTerminate
        stack.transport.onTerminate = { [weak self, weak stack] in
            failInFlightRequests?()
            stack?.dialogs.disconnected()
            // Identity-checked, and against this account's entry only: a late termination
            // from a *replaced* stack must not tear down the live one that succeeded it, and
            // one login's crash must not forget another login's healthy server.
            guard let self, let stack, self.codexStacks[account] === stack else { return }
            let reconnect = !stack.transport.wasStopped && stack.transport.sharedSocketPath != nil
            let tabs = self.repos.flatMap(\.sessions).filter { self.instance(for: $0) == AgentInstance(agent: .codex, account: account) }
            for tab in tabs {
                if let attachment = self.attachments.removeValue(forKey: tab.id) {
                    stack.runtime.detach(attachment.token)
                }
            }
            self.codexStacks[account] = nil
            self.codexHandshake[account] = nil
            if reconnect, !tabs.isEmpty { self.reconnectCodex(account: account) }
        }
        stack.rpc.onNotification = { [weak self] method, params in
            self?.codexStacks[account]?.dialogs.notify(method, params: params)
            self?.codexStacks[account]?.runtime.receiveNativeNotification(method, params: params)
            self?.onCodexNotification?(account, method, params)
        }
        codexStacks[account] = stack
        return stack
    }

    private func codexDialogs(for session: Session) -> CodexNativeDialogs? {
        let identity = instance(for: session)
        let adapter = adapters[identity] as? CodexAdapter ?? codexStacks[identity.account]?.adapter
        return adapter?.nativeDialogs
    }

    /// See `CodexNativeDialogs.isQuestion`.
    func codexAsksQuestion(_ call: String, in tab: UUID) -> Bool {
        guard let session = session(for: tab), session.agent == .codex else { return false }
        return codexDialogs(for: session)?.isQuestion(call) ?? false
    }

    func codexOpenPrompt(for tab: UUID) -> OpenPrompt? {
        guard let session = session(for: tab), session.agent == .codex else { return nil }
        if let open = codexDialogs(for: session)?.openPrompt(for: session.pinnedConversationID) {
            return open
        }
        guard moving[tab] == nil, let viewport = (injectorOverride ?? surfaces[tab])?.readViewport() else { return nil }
        return CodexScreenPrompt.read(viewport)
    }

    /// Rejoin the existing daemon after an observer disconnect. No terminal is restarted
    /// and no conversation is recreated; Codex replays pending requests on thread/resume.
    private func reconnectCodex(account: UUID?) {
        guard codexReconnect[account] == nil else { return }
        codexReconnect[account] = Task { [weak self] in
            defer { self?.codexReconnect[account] = nil }
            var delay: UInt64 = 1
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: delay * 1_000_000_000) }
                catch { return }
                guard let self else { return }
                let tabs = self.repos.flatMap(\.sessions).filter { self.instance(for: $0) == AgentInstance(agent: .codex, account: account) }
                guard !tabs.isEmpty else { return }
                do {
                    try await self.startCodex(account: account)
                    for tab in tabs where self.session(for: tab.id) != nil { self.startWatching(tabID: tab.id) }
                    return
                } catch {
                    delay = min(delay * 2, 15)
                }
            }
        }
    }

    /// This account's codex rate limits, asked of the app-server Flight Deck already runs for it
    /// (L3-U). Nil when none is running: a meter must never spawn `codex app-server` — the stack
    /// exists only while the account has a codex tab, which is exactly when its meter matters.
    func codexRateLimitsRead(account: UUID?) async throws -> [String: Any]? {
        guard let stack = codexStacks[account], let handshake = codexHandshake[account] else { return nil }
        try await handshake.value
        return try await stack.rpc.request("account/rateLimits/read", [:])
    }

    /// Stops one account's app-server once that account's last codex tab is gone.
    ///
    /// Safe to do, and not merely tidy: `thread/start` + `thread/name/set` committed every
    /// thread to codex's own storage, which is exactly what makes `codex resume <id>` work
    /// across processes — so nothing is lost, and the next codex session spawns a fresh
    /// server. Keeping it alive instead would leave a process running for the rest of the
    /// run on the strength of a tab the user closed. True under the `legacy` history
    /// contract `CodexAdapter.historyMode` pins — see `prepare`'s doc comment for what
    /// changes under `paginated`.
    ///
    /// Narrowed from "no codex tabs remain anywhere" to "no tabs remain on *this* account":
    /// the wider predicate would keep one login's app-server alive for the whole run because
    /// a different login still had a tab open, which is precisely the leak this exists to
    /// prevent. Only the closing tab's own account is examined, because it is the only one
    /// whose tab count can have just dropped.
    private func stopCodexIfUnused(account: UUID?) {
        guard let stack = codexStacks[account] else { return }
        // A codex creation that has not inserted its tab yet is invisible to the check
        // below, and killing the app-server out from under it between `thread/start` and
        // `thread/name/set` EVAPORATES the thread — naming is what commits it, under the
        // `legacy` history contract `CodexAdapter.historyMode` pins. So a tab closed
        // mid-creation defers the teardown rather than skipping it: `createSession`
        // re-runs this on its way out. Per account, like everything else here: a creation on
        // one login must not pin another login's server open.
        guard codexCreationsInFlight[account, default: 0] == 0 else { return }
        let live = AgentInstance(agent: .codex, account: account)
        guard !repos.flatMap(\.sessions).contains(where: { instance(for: $0) == live }) else { return }
        stopCodex(account: account, expected: stack)
    }

    /// The one thing that notices a codex tab has wandered onto another thread.
    ///
    /// **One, not one per account.** A pass groups by directory and resolves its adapter per
    /// group, so a single subscriber already covers every login. It is also not on
    /// `CodexStack`: `adapter(for:)` answers codex from `adapters[instance]` first and only
    /// builds a stack on a miss — deliberately, so `overrideAdapter` keeps winning — which
    /// means no store-level codex test in this repo ever builds a `CodexStack`, and a
    /// stack-owned reconciler would never exist to be tested.
    private var codexPinReconciler: CodexPinReconciler?

    /// Starts the reconciler the first time a codex tab needs one.
    ///
    /// Hung off `preparedAdapter` rather than `makeCodexStackIfNeeded` for two reasons.
    /// `preparedAdapter` is on both codex paths — `createSession` and `resumeRestoredCodex`
    /// take it and nothing else does — and, unlike the stack builder, it is still reached when
    /// a caller has installed its own adapter, which is every store-level codex test and the
    /// only way this is observable without spawning `codex`.
    private func startCodexPinReconcilerIfNeeded() {
        guard codexPinReconciler == nil else { return }
        let reconciler = CodexPinReconciler(clock: clock) { [weak self] in
            await self?.reconcileCodexPins()
        }
        codexPinReconciler = reconciler
        reconciler.start()
    }

    /// Drops it once no codex tab anywhere justifies it.
    ///
    /// `stopCodexIfUnused`'s predicate, widened from one account to all of them: the app-server
    /// it tears down is per-login, this subscriber is not, so narrowing it the same way would
    /// leave the clock ticking a reconciler for a login whose last tab closed. Called from the
    /// same two sites, including `createSession`'s `defer`, so a creation that failed before
    /// inserting its tab does not leave a subscriber behind for the rest of the run.
    private func stopCodexPinReconcilerIfUnused() {
        guard let reconciler = codexPinReconciler else { return }
        guard !repos.flatMap(\.sessions).contains(where: { $0.agent == .codex }) else { return }
        reconciler.stop()
        codexPinReconciler = nil
    }

    /// Test seam. Whether a reconciler is currently subscribed — the lifecycle's only
    /// observable fact, since the object itself stays private.
    var hasCodexPinReconcilerForTesting: Bool { codexPinReconciler != nil }

    /// How many codex creations are between "asked for an app-server" and "tab inserted",
    /// per account.
    ///
    /// A counter and not a `Bool`: two tabs can be created at once, and the second finishing
    /// must not clear a guard the first still needs.
    private var codexCreationsInFlight: [UUID?: Int] = [:]

    /// OpenCode's half of the adapter/runtime registries: the account's `opencode serve`, and
    /// the adapter and runtime that both speak to it. Held together for `CodexStack`'s reason —
    /// neither is usable without the server the other also points at.
    @MainActor
    private final class OpenCodeStack {
        let server: OpenCodeServing
        let adapter: OpenCodeAdapter
        let runtime: OpenCodeRuntime

        init(
            server: OpenCodeServing,
            searchIndex: @escaping () -> SearchIndex?,
            projectPath: @escaping (UUID) -> String?,
            workingDirectory: @escaping (UUID) -> String?
        ) {
            self.server = server
            adapter = OpenCodeAdapter(server: server)
            runtime = OpenCodeRuntime(
                server: server, searchIndex: searchIndex,
                projectPath: projectPath, workingDirectory: workingDirectory
            )
        }
    }

    /// One per account, built on first use, like `codexStacks` — and building one starts
    /// nothing: `startOpenCode` is the only thing that adopts or spawns a server.
    private var openCodeStacks: [UUID?: OpenCodeStack] = [:]

    /// The start in flight per account, so N tabs created at once wait on one spawn. Cleared
    /// when it finishes, success or not, because `OpenCodeServer.start` re-checks health and is
    /// cheap to repeat, and a server that died between two creations must be noticed by the
    /// second one rather than answered from a stale success.
    private var openCodeStarts: [UUID?: Task<Void, Error>] = [:]

    /// `codexCreationsInFlight`'s twin: a creation between "asked for a server" and "tab
    /// inserted" must not have that server stopped under it by a concurrent close.
    /// The projects rather than a count, because the server's skills depend on whether one is guided.
    private var openCodeCreationsInFlight: [UUID?: [String]] = [:]

    /// Test seam: what serves an account's home. The committed suite installs a fake, so no
    /// test ever spawns `opencode`.
    var openCodeServerFactory: (URL) -> OpenCodeServing = { OpenCodeServer(home: $0) }

    var openCodeStackCountForTesting: Int { openCodeStacks.count }

    private func makeOpenCodeStackIfNeeded(account: UUID?) -> OpenCodeStack {
        if let existing = openCodeStacks[account] { return existing }
        // Live closures for the same reason `makeCodexStackIfNeeded` gives.
        let stack = OpenCodeStack(
            server: openCodeServerFactory(home(ofAccount: account, agent: .opencode)),
            searchIndex: { [weak self] in self?.searchIndex },
            projectPath: { [weak self] conversationID in
                self?.repos.flatMap(\.sessions)
                    .first { $0.pinnedConversationID == conversationID }?.workingDirectory
            },
            workingDirectory: { [weak self] conversationID in
                self?.repos.flatMap(\.sessions)
                    .first { $0.pinnedConversationID == conversationID }?.transcriptDirectory
            }
        )
        stack.server.guidePack = { [weak self] in
            guard let self, self.hasGuidedOpenCodeTab(account: account) else { return nil }
            return self.guidePack()
        }
        openCodeStacks[account] = stack
        return stack
    }

    /// Whether a guided project has an OpenCode tab on this account, or is having one made.
    private func hasGuidedOpenCodeTab(account: UUID?) -> Bool {
        let live = AgentInstance(agent: .opencode, account: account)
        let projects = repos.flatMap(\.sessions).filter { instance(for: $0) == live }.map(\.workingDirectory)
            + openCodeCreationsInFlight[account, default: []]
        return projects.contains { preferences?.isGuided(project: $0) ?? false }
    }

    private func startOpenCode(account: UUID?) async throws {
        if let running = openCodeStarts[account] { return try await running.value }
        let stack = makeOpenCodeStackIfNeeded(account: account)
        let task = Task { @MainActor in try await stack.server.start() }
        openCodeStarts[account] = task
        defer { openCodeStarts[account] = nil }
        try await task.value
    }

    /// Stops one account's server once its last OpenCode tab is gone. Nothing is lost by it —
    /// every session is in the account's database — and a server left running would hold a
    /// port and a model connection for tabs that no longer exist. Quitting Flight Deck does NOT
    /// come through here: see `OpenCodeServer` for why the server outlives the app.
    private func stopOpenCodeIfUnused(account: UUID?) {
        guard let stack = openCodeStacks[account] else { return }
        guard openCodeCreationsInFlight[account, default: []].isEmpty else { return }
        let live = AgentInstance(agent: .opencode, account: account)
        guard !repos.flatMap(\.sessions).contains(where: { instance(for: $0) == live }) else { return }
        stack.server.stop()
        openCodeStacks[account] = nil
    }

    /// Every codex thread this run has seen a tab pinned to, whether or not a tab still holds
    /// it. `reconcileCodexPins` treats all of them as untakeable.
    ///
    /// **Why it is not enough to exclude the threads live tabs pin right now.** That set —
    /// `taken` — loses a thread the moment its tab closes. Two codex tabs in one directory,
    /// T1 on thread A and T2 on the newer B: while both are live the two-tab guard skips the
    /// group, but closing T2 drops B out of `taken`, and the next pass re-pins T1 to B while
    /// T1's terminal is still driving A. That state is stable (B is now both the pin and the
    /// newest entry) and survives a relaunch, where `resumeRestoredCodex` types
    /// `codex resume B` into T1 and orphans A outright. Remembering B closes it.
    ///
    /// **What it costs, deliberately.** A hand-typed
    /// `codex resume <a thread some Flight Deck tab once held>` is now refused rather than
    /// followed — a case `vscode` in `CodexAdapter.threads`' `sourceKinds` was kept for. Taken
    /// knowingly, because the two failure directions are not symmetric: a false refusal leaves
    /// a stale timeline, which is recoverable and no worse than the behaviour before any of
    /// this existed, while a false follow orphans a live conversation and mis-resumes the tab
    /// on the next launch.
    ///
    /// **Persisted** (`SessionSnapshot.codexThreadsEverPinned`), and reloaded before the
    /// restore's own pin pass. It used to be process-lifetime only, which let the scenario
    /// above recur once after every relaunch: on 2026-11-01 it did, to the Visual Companion tab.
    private var codexThreadsEverPinned: Set<UUID> = []

    /// Tears down the stack the caller meant, whatever the reason. `stop()` funnels into the
    /// transport's termination hook, so every request still in flight fails rather than
    /// hanging its caller — the same guarantee a crash gets, and by the same route: that hook
    /// is also what nils the two fields below. They are cleared again here rather than left
    /// to it, because `stop()` on a transport whose process never ran is a no-op the hook may
    /// have already consumed.
    ///
    /// `expected` is the same identity check the crash hook has had all along, and for the
    /// same reason: a failure path that started before the current stack existed must not
    /// stop the one a concurrent creation just built. `stopCodex()` had no such guard, so a
    /// stale `startCodex` failure could tear down a healthy successor.
    private func stopCodex(account: UUID?, expected: CodexStack?) {
        guard let expected, codexStacks[account] === expected else { return }
        expected.transport.stop()
        codexStacks[account] = nil
        codexHandshake[account] = nil
    }

    /// The registry key a tab runs under: its agent, as the account it is signed in with.
    ///
    /// One place, so that no call site invents its own normalisation. `Session.accountID` is
    /// *storage* — nil there means the agent's built-in home, not "no account" — and
    /// `PreferencesStore.resolvedAccountID(for:in:)` is what turns it into the identity every
    /// registry is keyed by. Two call sites disagreeing about that is exactly how one home
    /// ends up with two `CodexStack`s on one `session_index.jsonl`.
    ///
    /// The account comes back nil whenever preferences hold no **isBuiltIn** account for the
    /// agent to name — a store with no `PreferencesStore` at all, and equally one whose
    /// built-in account has been relocated away or was migrated against a root that is not
    /// `$HOME`. Either way there is no id-keyed instance for that home either, so the nil key
    /// serves it alone; see `AgentInstance` for why that can never coexist with an id key for
    /// the same home.
    private func instance(for session: Session) -> AgentInstance {
        AgentInstance(
            agent: session.agent,
            account: preferences?.resolvedAccountID(for: session.agent, in: session.accountID)
        )
    }

    /// The login a tab already runs as, as an account rather than a key — what a *launch*
    /// needs, since the shell is bound to a home by path, not by id. Follows `instance(for:)`
    /// exactly, so the account a tab is observed under and the account it is launched under
    /// can never be two different things.
    ///
    /// nil for a tab with no account to name AND for a tab whose stored account has been
    /// deleted, because `resolvedAccountID` collapses both to nil. Those two are not the same
    /// thing and must never be treated as one — `accountIsMissing(for:)` is what tells them
    /// apart, and every caller that could *launch* something asks it first.
    private func account(for session: Session) -> AgentAccount? {
        guard let preferences,
              let id = preferences.resolvedAccountID(for: session.agent, in: session.accountID)
        else { return nil }
        return preferences.account(id: id)
    }

    /// Whether this tab names a login that no longer exists.
    ///
    /// The restore-time twin of `launchAccount`'s `.accountMissing` branch, and it exists
    /// because removing an account does not rewrite the tabs that ran as it: `markAccountRemoved`
    /// tombstones the record and clears every *project assignment* naming the id, but
    /// `Session.accountID` is history — it records where this tab's conversation was actually
    /// written, and rewriting it would be a lie. A tombstone still resolves by id, which is the
    /// point of it, so a restored tab only names an id nothing resolves once that tombstone has
    /// been purged at launch, or the id never existed at all — and the only safe reading of
    /// that is BROKEN. Relaunching it in the built-in home would resume a conversation
    /// that lives in the deleted account's directory, find nothing there, and quietly start a
    /// fresh one — the silent wrong-login failure this whole feature exists to remove.
    ///
    /// Only the *dangling id* counts, deliberately: unlike creation, this does not also check
    /// that the home still exists on disk. A launch happens when the user asks for it and can
    /// be refused with a fix; a restore happens at every startup, and an account homed on a
    /// network volume that has not mounted yet is not a deleted account. `restore` already
    /// declines to prune projects for the same reason (see its doc comment).
    ///
    /// False whenever there is no `PreferencesStore` to check against: a store built by a test
    /// or a fixture has no accounts and nothing to contradict.
    private func accountIsMissing(for session: Session) -> Bool {
        guard let preferences, let stored = session.accountID else { return false }
        return preferences.account(id: stored) == nil
    }

    /// The login a *new* tab for `agent` in `project` would run as, or why it cannot run.
    ///
    /// The one resolution both creation paths share, and the only place the distinction that
    /// matters is drawn: "no account" and "a named account that is gone" are very different
    /// situations, and conflating them is precisely the silent wrong-login bug.
    ///
    /// - success with a nil `account` — there is no account to name. A store with no `PreferencesStore`, or
    ///   preferences holding no account for this agent at all. The tab launches with no
    ///   variable set, which is the agent's built-in home and exactly what it did before
    ///   accounts existed.
    /// - `.failure(.accountMissing)` — this project *names* a login, and that id no longer
    ///   resolves. Never a fallback to the top of the list: resuming under another login finds
    ///   none of this tab's conversations and quietly starts a fresh one, with no error
    ///   anywhere. A tab that cannot launch as itself must not launch at all.
    /// - `.failure(.accountHomeMissing)` — the login resolves but its directory is gone. Also
    ///   refused, for a sharper reason: pointing an agent at a missing config home does not
    ///   fail, it *creates* the directory and starts a logged-out session in it.
    ///
    /// The home check exempts the built-in home deliberately. `~/.claude` and `~/.codex` are
    /// derived, not stored — there is nothing to relocate — and a user who has installed an
    /// agent but never run it legitimately has no such directory yet; refusing there would
    /// mean the app could not create the very first tab that creates the home.
    ///
    /// `choosing` is the New Session dropdown's escape hatch (Task 14): a caller that already
    /// knows exactly which account it wants — because the user clicked it — names it directly
    /// and skips the project's assignment (and any pool lease) entirely. It still runs through
    /// the same home check below, because a dropdown built moments ago can still be one relocate
    /// or one deletion stale by the time it is clicked.
    ///
    /// A POOL assignment leases here (unify brief R8): `AccountResolver` takes a `CapacityLedger`
    /// lease on the pool's first member under soft and returns it on the resolution. The caller
    /// owns it from then on — `fileLease(_:for:)` once the tab is in `repos` (released when the
    /// agent process exits, by `reconcileTabLeases`, or by `closeSession`), or `accountResolver.release(_:)` on any path that fails before that. A
    /// refusal from here has already given its lease back.
    private func launchAccount(
        for agent: AgentID, project: String, choosing explicit: UUID? = nil
    ) -> Result<AccountResolution, AgentLaunchError> {
        guard let preferences, let resolver = accountResolver else {
            return .success(AccountResolution(agent: agent, account: nil, source: .unassigned))
        }
        // Re-read this agent's logins BEFORE resolving: a `/login` as somebody else inside a
        // folder may have landed since the last tick, and the answer below must not be a pool
        // lease or a tab on the strength of a pin nobody has checked since. Also what lets a
        // folder fixed outside Flight Deck launch at once instead of waiting for the next tick.
        reconcileAccountIdentities(Set(preferences.preferences.accounts(for: agent).map(\.id)))
        let resolution: AccountResolution
        if let explicit {
            guard let named = preferences.account(id: explicit) else {
                return .failure(.accountMissing(agent.displayName))
            }
            // The one path that skips the resolver's own check: the dropdown named it.
            if named.isMismatched { return .failure(.accountMismatched(named)) }
            resolution = AccountResolution(agent: agent, account: named, source: .assigned)
        } else {
            // A tombstoned assignment counts as missing, and so does a pool with no live member
            // or one that is gone: launching in the built-in home instead is the silent
            // wrong-login substitution this whole method exists to refuse. (`markAccountRemoved`
            // and `removePool` clear such assignments, so this is defence in depth.) The resolver
            // draws the same line `account(for:project:)` does, in one place.
            switch resolver.resolve(agent: agent, project: project) {
            case .success(let resolved): resolution = resolved
            case .failure(let error): return .failure(error.launchError)
            }
        }
        guard let account = resolution.account else { return .success(resolution) }
        guard account.isBuiltIn || FileManager.default.fileExists(atPath: account.home.path) else {
            resolver.release(resolution)
            return .failure(.accountHomeMissing(account.displayName))
        }
        return .success(resolution)
    }

    /// Hands a new tab's pool lease to the resolver under the tab's id, so `reconcileTabLeases`
    /// (agent exit) or `closeSession` gives it back, and tells the user when the pool had no account under its hard limit — the tab
    /// still starts (on the member with the most headroom), but a banner says it may stop.
    /// Called only once the tab is in `repos`; a creation that fails before that releases
    /// instead.
    private func fileLease(_ resolution: AccountResolution, for session: Session) {
        accountResolver?.hold(resolution, for: session.id)
        if let notice = resolution.notice {
            notifier?.notify(sessionID: session.id, title: notice.title, subtitle: session.title, body: notice.body)
        }
    }

    // MARK: - Tab leases follow the agent process

    /// Test seam: when set, answers "is `session`'s agent running" for one tab and replaces the
    /// production probe (`leaseProbe`) wholesale. A SIGSTOP'd (asleep) agent is still a process,
    /// so the real probe reads it running — which is why `reconcileTabLeases` asks the sleep
    /// controller first.
    var agentProcessRunning: ((Session, _ surfacePID: pid_t?) -> Bool)?

    /// argv[0] by process, kept across sweeps so a settled tab costs no `KERN_PROCARGS2`.
    private let agentArgvCache = ArgvZeroCache()

    /// The production probe: whether each target's agent process is running, a process started
    /// as the agent's binary under the tab's fd-abduco daemon or its surface's shell
    /// (`AgentProcessProbe`).
    ///
    /// **Runs on `processProbeQueue`, so it touches nothing on the store.** The surface's pid
    /// (and the claude pid the store follows) are read on main and handed in; the daemon's
    /// comes from its pidfile. With 65 tabs open the per-tab walks were up to 38% of a 5s
    /// main-thread sample (2026-10-14) and, moved off main, ~2.7% of a core on the probe
    /// queue (2026-10-26), so one sweep is one process-table snapshot (`ProcessSnapshot`) shared
    /// by every tab, argv[0] is cached (`ArgvZeroCache`), and a tab whose claude pid is known
    /// is confirmed by a lookup instead of a walk. Reads only — nothing signals off this
    /// snapshot — which is what makes a few-seconds-old view safe here.
    private func leaseProbe() -> ([LeaseProbeTarget]) -> [UUID: Bool] {
        let scripted = agentProcessRunning
        let daemonControl = self.daemonControl, inspector = processInspector, cache = agentArgvCache
        return { targets in
            if let scripted { return Self.probe(targets) { scripted($0.session, $0.surfacePID) } }
            let snapshot = inspector.snapshot()
            let probe = AgentProcessProbe(
                inspector: snapshot,
                argv0: { pid in cache.argv0(of: pid, in: snapshot, read: ProcessArguments.argv0(of:)) })
            defer { cache.prune(keeping: snapshot) }
            return Self.probe(targets) { target in
                let roots = [daemonControl.daemonPID(target.session.id), target.surfacePID].compactMap { $0 }
                guard !roots.isEmpty else { return false }
                return probe.isRunning(target.session.agent, under: roots, knownPID: target.claudePID)
            }
        }
    }

    typealias LeaseProbeTarget = (session: Session, surfacePID: pid_t?, claudePID: pid_t?)

    /// Where the lease sweep's process probes run. Serial and `.utility`: one sweep at a time,
    /// and nothing waits on its answer.
    nonisolated static let processProbeQueue = DispatchQueue(
        label: "dev.flightdeck.process-probe", qos: .utility
    )

    /// How often `maintenanceTick` reconciles tab leases. Each pass walks the process tree of
    /// every tab that holds a lease or sits in a pool-assigned project, so it is spaced well
    /// apart from the 500 ms tick; a lease that is a few seconds late moves nothing a user sees.
    static let tabLeaseSweepInterval: TimeInterval = 5
    /// How long a leased tab's agent must be gone before its lease is given back. Covers the
    /// boot of a new tab — its lease is taken in `launchAccount`, before the shell has typed the
    /// agent's command — so a fresh tab does not drop and re-take its lease on every launch.
    static let tabLeaseReleaseGrace: TimeInterval = 30
    private var tabLeaseAgentGoneSince: [UUID: Date] = [:]
    private var lastTabLeaseSweep: Date?
    /// A sweep's probes are running on `processProbeQueue`. The next due sweep waits for them
    /// rather than queueing a second walk behind the first.
    private var tabLeaseSweepInFlight = false

    /// The scheduled sweep: probes on `processProbeQueue`, results applied back on main.
    private func reconcileTabLeasesIfDue() {
        let t = now()
        if let last = lastTabLeaseSweep, t.timeIntervalSince(last) < Self.tabLeaseSweepInterval { return }
        guard !tabLeaseSweepInFlight, let targets = tabLeaseProbeTargets() else { return }
        lastTabLeaseSweep = t
        guard !targets.isEmpty else { return reconcileTabLeases(running: [:]) }
        tabLeaseSweepInFlight = true
        let probe = leaseProbe()
        Self.processProbeQueue.async { [weak self] in
            let running = probe(targets)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.tabLeaseSweepInFlight = false
                    self.reconcileTabLeases(running: running)
                }
            }
        }
    }

    /// One sweep, synchronously, probes and all. The form tests drive; production goes through
    /// `reconcileTabLeasesIfDue`.
    func reconcileTabLeases() {
        guard let targets = tabLeaseProbeTargets() else { return }
        reconcileTabLeases(running: leaseProbe()(targets))
    }

    private nonisolated static func probe(
        _ targets: [LeaseProbeTarget], with probe: (LeaseProbeTarget) -> Bool
    ) -> [UUID: Bool] {
        Dictionary(targets.map { ($0.session.id, probe($0)) },
                   uniquingKeysWith: { first, _ in first })
    }

    /// The tabs whose agent the sweep must look for, each with its surface's shell pid and, for
    /// an agent with a status registry, the claude pid the store follows — read here because
    /// `processRegistry` and `anchors` live on main. Nil when leases are not wired at all.
    private func tabLeaseProbeTargets() -> [LeaseProbeTarget]? {
        guard let preferences, let resolver = accountResolver else { return nil }
        return repos.lazy.flatMap(\.sessions).compactMap { session in
            guard self.needsTabLeaseProbe(session, preferences: preferences, resolver: resolver)
            else { return nil }
            return (session, self.processRegistry.process(for: session.id)?.identity.pid,
                    session.agent.hasStatusRegistry ? self.claudePID(of: session.id) : nil)
        }
    }

    /// The probe half of `reconcileTabLeases(running:)`'s rules, asked twice: once to pick what
    /// to probe, and again when the answers land.
    private func needsTabLeaseProbe(
        _ session: Session, preferences: PreferencesStore, resolver: AccountResolver
    ) -> Bool {
        if sleepController.asleep.contains(session.id) || moving[session.id] != nil { return false }
        if !resolver.leases(heldBy: session.id).isEmpty { return true }
        if case .pool? = preferences.effectiveAssignment(for: session.agent, project: session.workingDirectory) { return true }
        return false
    }

    /// Makes each tab's pool lease follow its AGENT process, not the tab (unify round 2, item 9):
    /// - agent running, no lease, its project assigns a pool that lists the tab's account →
    ///   re-take the lease on THAT account (`AccountResolver.reacquire`). This is how a tab
    ///   restored after a relaunch leases again (item 8): the ledger is in memory and starts
    ///   empty, and a restored tab never passes through `launchAccount`. Never a different
    ///   account — the running agent's conversation lives in its own account's home.
    /// - lease held, agent gone for `tabLeaseReleaseGrace` → release. An idle tab whose agent
    ///   exited no longer counts against its pool; re-running the agent re-takes it.
    ///
    /// Before this, a lease lasted as long as the tab and restored tabs took none, so
    /// `activeLeases` over-counted exited agents and under-counted every relaunch.
    ///
    /// **A frozen agent holds no lease** (the maintainer's ruling, replacing round 2's "a sleeping agent
    /// keeps its lease"). Smart sleep SIGSTOPs it, so it bills nothing, and counting it starved
    /// the pool for as long as it slept. `agentFroze` gives the lease back at the freeze and
    /// this sweep never re-takes one for a tab the sleep controller holds — the process probe
    /// would otherwise see the stopped process and re-lease it on the next pass. The thaw
    /// re-leases (`thawInPlace`) or moves the conversation (`rollOver`).
    ///
    /// `running` holds the probe answers, taken off main. They are applied against the store as
    /// it is NOW, not as it was when the probes started: a tab frozen, closed or re-leased in
    /// between is judged on its current state, and a tab with no answer (opened since, or newly
    /// pooled) is left alone until the next sweep.
    private func reconcileTabLeases(running: [UUID: Bool]) {
        guard let preferences, let resolver = accountResolver else { return }
        let t = now()
        var present: Set<UUID> = []
        for session in repos.flatMap(\.sessions) {
            present.insert(session.id)
            let holds = !resolver.leases(heldBy: session.id).isEmpty
            if sleepController.asleep.contains(session.id) || moving[session.id] != nil {
                tabLeaseAgentGoneSince[session.id] = nil
                if holds { resolver.release(holder: session.id) }
                continue
            }
            var pooled = false
            if case .pool? = preferences.effectiveAssignment(for: session.agent, project: session.workingDirectory) { pooled = true }
            // A tab in an unpooled project that holds nothing has nothing to reconcile, and
            // costs no process walk.
            guard holds || pooled else { tabLeaseAgentGoneSince[session.id] = nil; continue }
            guard let isRunning = running[session.id] else { continue }
            if isRunning {
                tabLeaseAgentGoneSince[session.id] = nil
                if !holds, !accountIsMissing(for: session), let account = account(for: session) {
                    resolver.reacquire(agent: session.agent, project: session.workingDirectory,
                                       account: account, for: session.id)
                }
            } else if holds {
                let since = tabLeaseAgentGoneSince[session.id] ?? t
                tabLeaseAgentGoneSince[session.id] = since
                if t.timeIntervalSince(since) >= Self.tabLeaseReleaseGrace {
                    resolver.release(holder: session.id)
                    tabLeaseAgentGoneSince[session.id] = nil
                }
            }
        }
        tabLeaseAgentGoneSince = tabLeaseAgentGoneSince.filter { present.contains($0.key) }
    }

    // MARK: - Smart sleep moves the lease, and a spent account moves the conversation

    /// What a frozen agent's composer held when it froze, for a thaw that restarts it on another
    /// account (`rollOver`): the kill ring every `submit` relies on dies with the old process,
    /// so the draft has to be read as text while a screen still exists to read it.
    struct FrozenComposer: Equatable {
        /// Frozen at its idle composer, as opposed to inside a dialog: smart sleep freezes
        /// `.waiting` agents too (`SleepPolicy` refuses only `.busy`), and those are mid-turn.
        var idle: Bool
        /// `""` for an empty box, nil when the composer could not be read.
        var draft: String?
    }

    private(set) var frozenComposers: [UUID: FrozenComposer] = [:]
    /// Tabs whose conversation is moving right now, to another account (a thaw's rollover,
    /// `/switch-account`) or another project (`flightdeck move`), and which: a `WireSessionMove`
    /// value. The tab cannot take a message while it moves, and a paired phone is told so
    /// (`WireSession.moving`); every change is emitted here, so no call site can forget it.
    private(set) var moving: [UUID: String] = [:] {
        didSet {
            guard moving != oldValue else { return }
            let ids = Set(moving.keys).union(oldValue.keys).sorted { $0.uuidString < $1.uuidString }
            emit(ids.compactMap { id in
                moving[id] == oldValue[id] ? nil : .sessionMovingChanged(id: id, moving: moving[id])
            })
        }
    }
    /// The tabs in `moving`, whatever they are moving to.
    var rollingOver: Set<UUID> { Set(moving.keys) }
    /// Drafts read off a frozen agent, waiting for the resumed agent's composer
    /// (`flushPendingDrafts`). Expire after `draftRestoreWindow`.
    private(set) var pendingDrafts: [UUID: DeferredPrompt] = [:]
    /// How long a carried draft waits for the resumed agent's composer. A resume that has not
    /// drawn one in two minutes is stuck on something else (a trust prompt, a sign-in), and
    /// pasting into whatever finally appears is a guess.
    static let draftRestoreWindow: TimeInterval = 120

    /// Whether hand-offs need confirmation (`HandoffSettings.confirm`), read on every thaw.
    /// Settable so tests can turn it on: production reads Settings, where it is false until a
    /// confirm surface exists (`CapacityPreferences.confirmSurfaceExists`).
    lazy var handoffsNeedConfirmation: () -> Bool = { [weak self] in
        self?.preferences?.capacity.handoffSettings.confirm ?? false
    }

    /// The sleep controller's freeze hook, run before the surface is torn down: gives the tab's
    /// pool lease back (a frozen agent bills nothing) and records its composer for a thaw that
    /// may have to restart it elsewhere.
    func agentFroze(_ id: UUID) {
        accountResolver?.release(holder: id)
        tabLeaseAgentGoneSince[id] = nil
        let idle = statuses[id]?.activity == .idle
        let reader = injectorOverride ?? surfaces[id]
        let draft = reader.flatMap { session(for: id)?.agent.textChannel?.draft($0) }
        frozenComposers[id] = FrozenComposer(idle: idle, draft: draft)
    }

    /// The thaw decision for one frozen tab. Everything that can only be known here — whether
    /// the tab could move at all — becomes the `blocked` argument; the pool rules are the
    /// resolver's (`AccountResolver.thawPlan`).
    private func thawPlan(for session: Session, frozen: FrozenComposer?) -> ThawPlan {
        guard let resolver = accountResolver, !accountIsMissing(for: session),
              let account = account(for: session)
        else { return .inPlace(nil) }
        // A swarm agent's account is the hand-off driver's to move (L3-U): it reassigns the
        // task to a fresh agent and retires this one. Rolling the tab too would race it.
        if swarmServiceIfBuilt?.agentRecord(session.id) != nil { return .inPlace(nil) }
        let blocked: ThawBlocker?
        if session.agent.conversationTransfer == nil { blocked = .cannotTransfer }
        else if frozen?.idle != true { blocked = .midTurn }
        else if frozen?.draft == nil { blocked = .unreadableDraft }
        else if handoffsNeedConfirmation() { blocked = .needsConfirmation }
        else { blocked = nil }
        return resolver.thawPlan(agent: session.agent, project: session.workingDirectory,
                                 account: account, blocked: blocked)
    }

    /// Wakes a frozen agent where it is and re-leases the account it runs as — `reacquire`, so
    /// the lease names THAT account even past soft or the pool's concurrency cap: the
    /// conversation lives in its home, and a running agent counts against its pool whatever
    /// the pool would rather.
    private func thawInPlace(_ id: UUID, notice: ThawNotice?) {
        sleepController.wake(id)
        guard let session = session(for: id) else { return }
        if !accountIsMissing(for: session), let account = account(for: session) {
            accountResolver?.reacquire(agent: session.agent, project: session.workingDirectory,
                                       account: account, for: id)
        }
        if let notice { notify(notice, session: session) }
    }

    private func notify(_ notice: ThawNotice, session: Session) {
        let title: String, body: String
        switch notice {
        case .noHeadroom(let pool, let account):
            title = "Every account in “\(pool)” is over its limit"
            body = "This tab resumed on “\(account)” anyway. It may stop until a limit resets."
        case .stayed(let blocker, let account):
            title = "“\(account)” is over its limit"
            switch blocker {
            case .midTurn:
                body = "This tab was asleep in the middle of a turn, so it resumed on “\(account)” rather than move to another account."
            case .unreadableDraft:
                body = "Flight Deck could not read this tab’s unsent text, so it resumed on “\(account)” rather than risk losing it."
            case .cannotTransfer:
                body = "\(session.agent.displayName) cannot carry a conversation to another account, so this tab resumed on “\(account)”."
            case .needsConfirmation:
                body = "Hand-offs need confirmation, so this tab resumed on “\(account)” instead of moving."
            }
        }
        notifier?.notify(sessionID: session.id, title: title, subtitle: session.title, body: body)
    }

    /// Why a tab's conversation is being carried to another account, which decides how the old
    /// agent is retired and what the user is told.
    private enum RolloverOrigin {
        /// A smart-sleep thaw found the account spent. The old agent is frozen (its surface
        /// already gone) and the sleep controller still tracks it.
        case thaw
        /// The user asked (`/switch-account`). The old agent is live and idle, its surface up.
        case requested
    }

    /// Carries an idle tab's conversation from its current account to `account` and resumes
    /// it there, in the same tab, under the same conversation id — the L3-U hand-off's account
    /// move done for a manual tab. Not `HandoffDriver` itself: that hands a swarm TASK to a new
    /// agent with a prompt pointing at the old transcript, a fresh conversation, and a manual
    /// tab has no task and must keep its conversation whole.
    ///
    /// Ordered so nothing is lost on any failure: a copy is staged while the old agent still
    /// exists (a failed copy leaves it where it is, on its own account, with a notice); only
    /// then is the old agent killed. Once it is gone, the move is finished
    /// (`AgentConversationTransfer.retireSource`): the source replaces the staged copy, carrying
    /// anything written after the copy, and leaves the old home, so one copy remains. The move
    /// is logged in the search index. Then the tab is restamped and the agent resumed under the
    /// new home.
    /// The draft read before the old agent goes is pasted back once the new composer is up
    /// (`pendingDrafts`). `continuation` is queued for the resumed agent when the last turn did not
    /// finish: the user asked for the work to carry on, not to sit at an empty composer.
    private func rollOver(_ id: UUID, to account: AgentAccount, resolution: AccountResolution, draft: String,
                          origin: RolloverOrigin = .thaw, continuation: String? = nil) async {
        defer { moving[id] = nil }
        // A failed move leaves the old agent running: a thawed one is woken where it sat, a
        // live one was never stopped.
        func stayPut() { if origin == .thaw { thawInPlace(id, notice: nil) } }
        guard let old = session(for: id), let transfer = old.agent.conversationTransfer,
              let from = self.account(for: old)
        else {
            accountResolver?.release(resolution)
            return stayPut()
        }
        var draft = draft, continuation = continuation
        var copied: Session?
        for attempt in 1...Self.accountSwitchCopyAttempts {
            let settledBeforeCopy = agentSettled(id)
            do {
                copied = try await transfer.transfer(old, from: from.home, to: account.home)
            } catch {
                accountResolver?.release(resolution)
                stayPut()
                switch origin {
                case .thaw:
                    notifier?.notify(sessionID: id, title: "“\(from.displayName)” is over its limit", subtitle: old.title,
                                     body: "Moving this conversation to “\(account.displayName)” failed (\(error)), so it resumed on “\(from.displayName)”.")
                case .requested:
                    notifier?.notify(sessionID: id, title: "Could not move to “\(account.displayName)”", subtitle: old.title,
                                     body: "Moving this conversation failed (\(error)), so it stays on “\(from.displayName)”.")
                }
                return
            }
            // A turn started while the copy ran (the user typed at the Mac): the copy is already
            // stale. A requested move is never abandoned for it — the turn is wound down and the
            // copy made again, and past the last attempt the move goes ahead regardless, with
            // the resumed agent told to carry on. Only a live agent can have started one, and
            // only a turn that STARTED during the copy is chased: one `windDown` already gave up
            // on would only cost another wind-down limit for the same result.
            guard origin == .requested, settledBeforeCopy, !agentSettled(id),
                  attempt < Self.accountSwitchCopyAttempts else { break }
            let wound = await windDown(id)
            continuation = Self.accountSwitchContinuePrompt
            if let read = wound.draft { draft = read }
        }
        guard let moved = copied else { accountResolver?.release(resolution); return }
        // Closed while the copy ran: nothing to resume, and the lease is nobody's. The staged
        // copy stays in the new home beside the source: the one way a rollover still leaves two
        // copies. Search shows one of them (`SearchIndex.currentTranscript`), and resuming it
        // moves it.
        guard locate(id) != nil else {
            accountResolver?.release(resolution)
            if origin == .thaw { sleepController.forget(id) }
            return
        }

        // Retire the old agent. A frozen one lost its surface at the freeze, and `terminate`
        // SIGCONTs the stopped group before SIGTERM, so it dies rather than sitting stopped
        // forever; a live one still has its surface, which `tearDownSurface` drops. Whatever
        // lease it held goes with it: the new account's is taken below.
        if origin == .thaw { sleepController.forget(id) }
        accountResolver?.release(holder: id)
        tearDownSurface(for: id)
        daemonControl.terminate(id)
        stopWatching(id)

        // `terminate` waited for the daemon to exit, so nothing writes the source now.
        do {
            let files = try await transfer.retireSource(old, from: from.home, to: account.home)
            recordTranscriptMove(conversationID: old.pinnedConversationID.uuidString, agent: old.agent,
                                 from: from.home, to: account.home, files: files,
                                 reason: origin == .thaw ? "rollover" : "switch-account")
        } catch {
            // The staged copy is complete up to the copy, and it is what resumes. The source
            // could not be removed, so a duplicate stays in the old home; search shows only the
            // newer copy (`SearchIndex.currentTranscript`).
            notifier?.notify(sessionID: id, title: "A copy stayed on “\(from.displayName)”", subtitle: old.title,
                             body: "This conversation resumed on “\(account.displayName)”, but its old copy could not be removed (\(error)).")
        }
        // Re-found: the tab may have moved or closed while the move finished.
        guard let at = locate(id) else {
            accountResolver?.release(resolution)
            return
        }

        var updated = repos[at.repo].sessions[at.session]
        updated.accountID = account.id
        updated.transcriptPath = moved.transcriptPath
        // Before the command is built. A refusal comes again from `makeAttachSurface`, which shows it.
        updated = readyInLane(updated, directoryExists: laneWorktreeExists).session
        repos[at.repo].sessions[at.session] = updated
        dropRetiredStatus(id)
        // The anchor named the retired process. Kept, it is followed for as long as that pid's
        // row survives — and if the kill above missed, that is forever: the tab read the old
        // agent's status, never `waiting`, and the new agent's questions never reached a phone.
        // Dropped, the next tick matches by conversation and the newest process wins.
        anchors.removeValue(forKey: id)
        resetComposerReadiness(for: id, conversation: updated.pinnedConversationID)
        // After the restamp: each asks whether any tab is still on the OLD account, keyed the
        // way the stacks are (`instance(for:)`, which can collapse a built-in account to nil).
        let oldKey = instance(for: old).account
        stopCodexIfUnused(account: oldKey)
        stopOpenCodeIfUnused(account: oldKey)
        stopStatusWatchingIfUnused(account: oldKey)
        persist()

        let options = options(for: updated, project: updated.workingDirectory)
        let command: String
        if updated.agent.negotiatesIdentity {
            // codex and OpenCode: the new account's server is started and the conversation
            // settled against it BEFORE the shell exists, so the resume command is the cold
            // create's own typed text. `resumeRestoredCodex` types after the fact, and only into
            // a tab whose daemon is not live — which a just-created one already is.
            let instance = instance(for: updated)
            let prepared = try? await preparedAdapter(for: instance)
            if let prepared { await settleGuideSkills(for: [updated], using: prepared) }
            let adapter = guiding(prepared ?? self.adapter(for: instance), for: updated)
            var binding = adapter.binding(for: updated)
            if prepared != nil, let settled = try? await adapter.rebind(for: updated, options: options) {
                binding = settled
            }
            if binding.conversationID != updated.pinnedConversationID { repinCodex(id, to: binding) }
            guard let current = session(for: id) else { accountResolver?.release(resolution); return }
            if let codex = adapter as? CodexAdapter {
                command = codex.coldCreateCommand(binding, current, options)
            } else {
                command = adapter.resumeCommand(binding, current, options)
            }
        } else {
            // The new account's home may never have held them.
            await copyGuideSkills(for: updated)?.value
            let adapter = adapter(for: instance(for: updated))
            command = adapter.resumeCommand(adapter.binding(for: updated), updated, options)
        }
        // Closed while the server settled: the lease is nobody's.
        guard locate(id) != nil else { accountResolver?.release(resolution); return }
        makeAttachSurface(id: id, typed: command)
        // Same order and reason as `insertSession`: sized before anything prints.
        report(terminalSize, to: id)
        provider?.tick()
        startWatching(tabID: id)

        if resolution.lease != nil {
            accountResolver?.hold(resolution, for: id)
        } else {
            accountResolver?.reacquire(agent: updated.agent, project: updated.workingDirectory, account: account, for: id)
        }
        if !draft.isEmpty {
            pendingDrafts[id] = DeferredPrompt(text: draft, deadline: now().addingTimeInterval(Self.draftRestoreWindow))
        }
        // Typed by `flushPendingPrompts` once the resumed composer is up, and dropped there if
        // the resumed agent picks its turn back up on its own (`cancelSupersededPrompts`).
        if let continuation {
            pendingPrompts[id] = DeferredPrompt(text: continuation,
                                                deadline: now().addingTimeInterval(Self.resumePromptWindow))
        }
        switch origin {
        case .thaw:
            notifier?.notify(sessionID: id, title: "“\(from.displayName)” is over its limit", subtitle: updated.title,
                             body: "This conversation moved to “\(account.displayName)” and resumed there.")
        case .requested:
            notifier?.notify(sessionID: id, title: "Moved to “\(account.displayName)”", subtitle: updated.title,
                             body: "You asked to move this conversation from “\(from.displayName)” to “\(account.displayName)”. It resumed there.")
        }
        objectWillChange.send()
    }

    // MARK: - /switch-account

    /// How long the move waits after the request that asked for it is answered. The asking
    /// process is the one the move retires, so its reply has to reach it first; the CLI's exit
    /// and the mod's `command.run` result are a few milliseconds behind the socket reply.
    var accountSwitchDelay: Duration = .milliseconds(800)

    /// Where a tab's context-window fill comes from: the usage files its status line writes.
    var contextUsage: @MainActor (UUID) -> WireContextUsage? = { UsageService.shared.context(for: $0) }

    /// What `/switch-account` offers this tab (and the phone's session sheet shows), or nil for
    /// a tab that does not exist.
    func accountChoices(for id: UUID) -> WireAccountChoices? {
        guard let session = session(for: id), let resolver = accountResolver else { return nil }
        var choices = resolver.choices(agent: session.agent, project: session.workingDirectory,
                                       current: accountIsMissing(for: session) ? nil : account(for: session))
        choices.context = contextUsage(id)
        return choices
    }

    /// `accountChoices`, with the context of a tab whose agent has no status line read from
    /// that agent's own files (`AgentContextReader`). Async: the file and database reads run
    /// off the main actor, and OpenCode's window is a question to its server.
    func accountChoicesWithContext(for id: UUID) async -> WireAccountChoices? {
        guard var choices = accountChoices(for: id) else { return nil }
        if choices.context == nil { choices.context = await agentContext(for: id) }
        choices.settings = await agentSettings(for: id)
        return choices
    }

    /// The tab's live model, effort and mode, for the phone's session sheet: what the agent runs
    /// now, which `/model` or Shift+Tab may have changed since launch. Read only, from what each
    /// agent already writes or draws (`AgentSettingsParsers.swift` says which source, per agent,
    /// and how fast it follows a change). The screen is read without waking a sleeping tab, so a
    /// sleeping tab answers from its files alone.
    func agentSettings(for id: UUID) async -> WireAgentSettings? {
        guard let session = session(for: id) else { return nil }
        let viewport = moving[id] != nil ? nil : (injectorOverride ?? surfaces[id])?.readViewport()
        let recorded = session.transcriptPath.map { URL(fileURLWithPath: $0) }
        let reading: AgentSettingsReading?
        switch session.agent {
        case .claude:
            let directory = ClaudePluginLocation.usageDirectory
            let stems = [id.uuidString, session.pinnedConversationID.uuidString]
            let transcript = recorded ?? adapter(for: instance(for: session)).binding(for: session).transcriptURL
            let mode = viewport.flatMap(ClaudeSettingsParser.screenMode)
            reading = await Task.detached(priority: .utility) {
                let file = stems.lazy.compactMap { stem in
                    (try? Data(contentsOf: directory.appendingPathComponent(ClaudeSettingsParser.statusFileName(stem))))
                        .flatMap(ClaudeSettingsParser.statusFile)
                }.first
                return ClaudeSettingsParser.reading(statusFile: file, screenMode: mode,
                                                    transcriptTail: transcript.flatMap(CodexRolloutFile.tail))
            }.value
        case .codex:
            guard let rollout = recorded else { return nil }
            reading = await Task.detached(priority: .utility) {
                CodexRolloutFile.tail(rollout).flatMap(CodexSettingsParser.reading(rolloutTail:))
            }.value
        case .grok:
            guard let transcript = recorded ?? adapter(for: instance(for: session)).binding(for: session).transcriptURL
            else { return nil }
            let mode = viewport.flatMap(GrokSettingsParser.screenMode)
            reading = await Task.detached(priority: .utility) {
                let sibling = { GrokSessionFiles.sibling($0, of: transcript) }
                let fileMode = mode != nil ? nil : GrokSettingsParser.fileMode(
                    planMode: try? Data(contentsOf: sibling(GrokSettingsParser.planModeName)),
                    eventsTail: CodexRolloutFile.tail(sibling(GrokSettingsParser.eventsName)))
                return GrokSettingsParser.reading(summary: try? Data(contentsOf: sibling(GrokSettingsParser.summaryName)),
                                                  screenMode: mode, fileMode: fileMode)
            }.value
        case .gemini:
            let transcript = recorded ?? geminiPaths.transcript(session.pinnedConversationID)
            reading = await Task.detached(priority: .utility) {
                GeminiSettingsParser.reading(viewport: viewport, transcriptTail: CodexRolloutFile.tail(transcript))
            }.value
        case .opencode:
            var body: Data?
            if viewport.flatMap(OpenCodeSettingsParser.screen) == nil,
               let sessionID = OpenCodeIdentity.sessionID(fromTranscript: recorded),
               let client = try? openCodeStacks[instance(for: session).account]?.adapter.client(),
               let (status, data) = try? await client.http.send(OpenCodeRequest(
                   method: "GET", path: "/session/\(sessionID)", query: ["directory": session.transcriptDirectory])),
               (200..<300).contains(status) {
                body = data
            }
            reading = OpenCodeSettingsParser.reading(viewport: viewport, session: body)
        }
        guard let reading else { return nil }
        return WireAgentSettings(
            rows: reading.rows.map { WireAgentSettingRow(key: $0.key, title: $0.title, value: $0.value, label: $0.label) },
            readAt: reading.readAt)
    }

    /// The context fill of a codex, grok, gemini or opencode tab, or nil (claude's comes from
    /// `contextUsage`).
    func agentContext(for id: UUID) async -> WireContextUsage? {
        guard let session = session(for: id) else { return nil }
        let recorded = session.transcriptPath.map { URL(fileURLWithPath: $0) }
        switch session.agent {
        case .claude:
            return nil
        case .codex:
            guard let rollout = recorded else { return nil }
            return await Task.detached(priority: .utility) {
                CodexRolloutFile.tail(rollout).flatMap(AgentContextReader.codex(rolloutTail:))
            }.value
        case .grok:
            guard let transcript = recorded ?? adapter(for: instance(for: session)).binding(for: session).transcriptURL
            else { return nil }
            let signals = GrokSessionFiles.sibling(AgentContextReader.grokSignalsName, of: transcript)
            return await Task.detached(priority: .utility) {
                guard let data = try? Data(contentsOf: signals) else { return nil }
                return AgentContextReader.grok(signals: data, readAt: AgentContextReader.modified(signals) ?? Date())
            }.value
        case .gemini:
            let transcript = recorded ?? geminiPaths.transcript(session.pinnedConversationID)
            let store = GeminiPaths.conversation(ofTranscript: transcript).map { $0.paths.stepStore($0.id) }
                ?? geminiPaths.stepStore(session.pinnedConversationID)
            return await Task.detached(priority: .utility) { AgentContextReader.gemini(store: store) }.value
        case .opencode:
            guard let sessionID = OpenCodeIdentity.sessionID(fromTranscript: recorded) else { return nil }
            let account = instance(for: session).account
            let stack = openCodeStacks[account]
            guard let database = stack?.server.databaseURL
                    ?? OpenCodeMirror.databaseURL(home: home(ofAccount: account, agent: .opencode))
            else { return nil }
            guard let tokens = await Task.detached(priority: .utility, operation: {
                AgentContextReader.openCodeTokens(database: database, session: sessionID)
            }).value,
                let client = try? stack?.adapter.client(),
                let (status, body) = try? await client.http.send(OpenCodeRequest(
                    method: "GET", path: "/config/providers", query: ["directory": session.transcriptDirectory])),
                (200..<300).contains(status),
                let window = AgentContextReader.openCodeWindow(
                    providers: body, providerID: tokens.providerID, modelID: tokens.modelID)
            else { return nil }
            return AgentContextReader.openCode(tokens, window: window)
        }
    }

    /// The refusals shared by every tab that cannot move right now, or nil when it can. The
    /// sidebar's account popover asks it before offering a switch (`accountSwitchRefusal(for id:)`).
    func accountSwitchRefusal(for session: Session) -> String? {
        let id = session.id
        if session.agent.conversationTransfer == nil {
            return "\(session.agent.displayName) cannot carry a conversation to another account."
        }
        // A swarm agent's account is the hand-off driver's to move (L3-U), as at a thaw.
        if swarmServiceIfBuilt?.agentRecord(id) != nil {
            return "This tab is a swarm agent. Its swarm leases its account and hands the task to a fresh agent when that account runs low, so it cannot be moved by hand."
        }
        if sleepController.asleep.contains(id) {
            return "This tab is asleep. Open it, then try again."
        }
        if moving[id] != nil { return "This conversation is already moving to another account." }
        if accountIsMissing(for: session) || account(for: session) == nil {
            return "This tab has no account on file to move it from."
        }
        // No mid-turn refusal: a busy tab is wound down first (`windDown`). The typed form,
        // `/switch-account <target>`, always arrived "mid-turn" — the slash command's own run
        // is what the agent was busy with — and a background subagent lifts an idle tab's
        // `activity` to busy, so the picker was refused at an idle composer too.
        return nil
    }

    /// Handles `account.switch`: resolves `target`, answers, and only then schedules the move.
    /// The answer is returned synchronously and the move starts `accountSwitchDelay` later,
    /// because the claude process that asked is the one the move kills. Nothing here ever kills
    /// anything on a refusal.
    func requestAccountSwitch(_ id: UUID, target: String) -> WireAccountSwitchResult {
        guard let session = session(for: id), let resolver = accountResolver else {
            return WireAccountSwitchResult(ok: false, message: "No such tab.")
        }
        dismissGrokBlockedPromptCard(id)
        if let refusal = accountSwitchRefusal(for: session) { return WireAccountSwitchResult(ok: false, message: refusal) }
        let current = account(for: session)
        switch resolver.switchDecision(agent: session.agent, project: session.workingDirectory,
                                       current: current, target: target) {
        case .refuse(let message):
            return WireAccountSwitchResult(ok: false, message: message)
        case .stay(let account):
            return WireAccountSwitchResult(ok: true, message: "Already on “\(account.displayName)”.")
        case .move(let account, let note):
            moving[id] = WireSessionMove.account
            // Read now as well as after the wind-down: the command that asked can itself read as
            // progress in the transcript and clear the failure before the move starts.
            let lastTurnFailed = apiErrors[id] != nil
            // Not inline: the reply must be on its way first.
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: self?.accountSwitchDelay ?? .zero)
                await self?.beginRequestedMove(id, to: account, lastTurnFailed: lastTurnFailed)
            }
            let message = "Moving this conversation to “\(account.displayName)”. Anything still running stops first and picks up again there."
            return WireAccountSwitchResult(ok: true, message: note.map { "\($0) \(message)" } ?? message,
                                           to: account.displayName)
        }
    }

    /// Why tab `id` cannot move right now, in the words `account.switch` answers with, or nil when
    /// it can. What the picker shows in place of its rows if the tab changed after it opened.
    func accountMoveRefusal(for id: UUID) -> String? {
        guard let session = session(for: id) else { return "This tab is gone." }
        return accountSwitchRefusal(for: session)
    }

    /// Handles `account.pick`: selects the tab and presents the account picker over it, and answers
    /// at once. A tab that cannot move is refused here, in the words the picker would show, so the
    /// hook that asked can say it in the agent's own screen and no empty picker opens.
    func requestAccountPick(_ id: UUID) -> WireAccountSwitchResult {
        guard let session = session(for: id), accountResolver != nil else {
            return WireAccountSwitchResult(ok: false, message: "No such tab.")
        }
        dismissGrokBlockedPromptCard(id)
        if let refusal = accountSwitchRefusal(for: session) { return WireAccountSwitchResult(ok: false, message: refusal) }
        selectSession(id)
        accountPickRequest = AccountPickRequest(session: id)
        return WireAccountSwitchResult(ok: true, message: "Choose an account in Flight Deck.")
    }

    /// How often, and how many times, to look for the card grok draws under a prompt a hook
    /// blocked. About three seconds: it appears the moment the hook returns, which is before the
    /// reply that started this look has been read.
    var grokBlockedCardPoll: Duration = .milliseconds(150)
    static let grokBlockedCardAttempts = 20

    /// Clears the card grok draws under a prompt its `UserPromptSubmit` hook blocked: the prompt
    /// as typed over `1 Edit`, `2 Resend`, `3 Discard`. Left up, it sits over the composer (and,
    /// answered wrongly, resends `/switch-account` to the hook); `3` discards it. Only ever a
    /// no-op on any other screen: the digit goes out only while the card is on screen, and the
    /// Return only if the card is STILL there after it, because a digit that already discarded
    /// the card would otherwise send that Return into the composer, submitting a draft.
    ///
    /// Keys go straight to the surface and read no focus, so the picker sheet that is up over
    /// the window at the same time is not disturbed. A tab that is not grok does nothing.
    func dismissGrokBlockedPromptCard(_ id: UUID) {
        guard session(for: id)?.agent == .grok else { return }
        Task { @MainActor [weak self] in
            for _ in 0..<Self.grokBlockedCardAttempts {
                guard let self else { return }
                let injector = self.injectorOverride ?? self.surfaces[id]
                if let injector, let key = injector.readViewport().flatMap(GrokScreen.hookBlockedCardDiscardKey) {
                    injector.sendCharacterKey(key)
                    try? await Task.sleep(for: self.grokBlockedCardPoll)
                    if let injector = self.injectorOverride ?? self.surfaces[id],
                       injector.readViewport().flatMap(GrokScreen.hookBlockedCardDiscardKey) != nil {
                        injector.sendReturn()
                    }
                    return
                }
                try? await Task.sleep(for: self.grokBlockedCardPoll)
            }
        }
    }

    /// How long a requested move lets a turn end on its own before interrupting it. Covers the
    /// typed `/switch-account <target>`, whose own command run is the "turn" in flight when the
    /// request lands and ends as soon as the reply does; interrupting that would cut nothing
    /// short and cost the composer an Escape.
    var accountSwitchGrace: Duration = .seconds(3)
    /// How long a requested move keeps interrupting a turn that will not end before it moves
    /// anyway. The move is never abandoned: the agent it retires is killed either way, and the
    /// resumed one is told to carry on.
    var accountSwitchWindDownLimit: Duration = .seconds(30)
    /// Between interrupt keys while winding down. A turn can outlive one Escape — a denied
    /// permission dialog hands the turn back to the model, which may start another call.
    static let accountSwitchInterruptInterval: Duration = .seconds(5)
    static let accountSwitchPoll: Duration = .milliseconds(100)
    /// Copies of the conversation a requested move makes before it stops chasing a turn the
    /// user starts during the copy.
    static let accountSwitchCopyAttempts = 3
    /// Typed into a moved conversation whose work the move cut short.
    static let accountSwitchContinuePrompt =
        "Keep going. Flight Deck just moved this conversation to another account, which interrupted your last turn "
        + "and stopped any background tasks or subagents it had running. Restart anything that is still needed."

    /// Typed into a moved conversation whose last turn had already died on an API error: a spent
    /// or refused account, usually, which is why the user moved it.
    static let accountSwitchRetryPrompt =
        "Keep going. Your last turn stopped on an API error, and Flight Deck has moved this conversation to another account."

    /// Whether the agent itself has nothing in flight a move would cut short: idle at its
    /// composer, or "waiting" on nothing a person can answer (`answerless` — claude's status
    /// while only a background subagent runs). Read from `agentActivity`, never `activity`,
    /// which a running subagent lifts to busy over an idle composer. No status at all is no
    /// agent to interrupt.
    private func agentSettled(_ id: UUID) -> Bool {
        guard let status = statuses[id] else { return true }
        return status.agentActivity == .idle || (status.agentActivity == .waiting && status.answerless)
    }

    /// Work the move will stop even with the agent settled: background subagents and shells
    /// die with the process it retires.
    private func hasBackgroundWork(_ id: UUID) -> Bool {
        (statuses[id]?.subagentCount ?? 0) > 0 || backgroundWorkSessions.contains(id)
    }

    /// What winding a tab down found.
    private struct WindDown {
        /// Something was running that the move stops, so the resumed agent should carry on.
        var cutShort: Bool
        /// The composer's text, or nil when it could not be read.
        var draft: String?
    }

    /// Brings a live tab to rest for a requested move, as fast as it will go: waits out
    /// `accountSwitchGrace` for the turn to end by itself, then sends the agent's interrupt key
    /// every `accountSwitchInterruptInterval` until it settles or `accountSwitchWindDownLimit`
    /// passes. Keys go straight to the surface: `injector(for:)` answers nil mid-rollover.
    ///
    /// The draft is read before the first interrupt as well as after, because a turn's queued
    /// messages and the composer can change under the key; the later read wins when it holds
    /// text. Unreadable at rest is retried for the grace period (a screen mid-redraw).
    private func windDown(_ id: UUID) async -> WindDown {
        let clock = ContinuousClock()
        let reader = { [weak self] () -> TextInjecting? in self.flatMap { $0.injectorOverride ?? $0.surfaces[id] } }
        let channel = session(for: id)?.agent.textChannel
        func read() -> String? { reader().flatMap { channel?.draft($0) } }
        var cutShort = hasBackgroundWork(id)

        let graceEnd = clock.now + accountSwitchGrace
        while !agentSettled(id), clock.now < graceEnd { try? await Task.sleep(for: Self.accountSwitchPoll) }

        var early: String?
        if !agentSettled(id) {
            cutShort = true
            early = read()
            // At least one key, whatever the limit: a turn that is still running gets stopped,
            // not merely outwaited.
            let limit = clock.now + accountSwitchWindDownLimit
            var nextKey = clock.now
            repeat {
                if clock.now >= nextKey, let injector = reader() {
                    sendInterruptKey(id, to: injector)
                    nextKey = clock.now + Self.accountSwitchInterruptInterval
                }
                try? await Task.sleep(for: Self.accountSwitchPoll)
            } while !agentSettled(id) && clock.now < limit
        }
        cutShort = cutShort || hasBackgroundWork(id)

        var late = read()
        let retryEnd = clock.now + accountSwitchGrace
        while late == nil, clock.now < retryEnd {
            try? await Task.sleep(for: Self.accountSwitchPoll)
            late = read()
        }
        let draft = (late?.isEmpty == false) ? late : (early ?? late)
        return WindDown(cutShort: cutShort, draft: draft)
    }

    /// The second half of `requestAccountSwitch`, once the asking process has its answer:
    /// winds the tab down, reads its composer while the agent can still be read, and rolls over.
    /// Never abandons the move: a turn that will not end is killed with its agent, and the
    /// resumed agent is told to carry on.
    ///
    /// A tab at rest is not always a tab that finished. A turn that died on an API error leaves
    /// the agent idle with nothing for `windDown` to cut short, and a spent or refused account is
    /// the usual reason to switch, so that tab is told to carry on too (`lastTurnFailed`, as of
    /// the request). A turn that finished is left alone.
    private func beginRequestedMove(_ id: UUID, to account: AgentAccount, lastTurnFailed: Bool) async {
        guard session(for: id) != nil else { moving[id] = nil; return }
        let wound = await windDown(id)
        guard let session = session(for: id) else { moving[id] = nil; return }
        // Before anything is stopped: the move ends by building a new terminal, and one built
        // with the display asleep is inert, so the old agent would be gone and nothing would
        // replace it. See `wakeIfAsleep`, where a thaw's rollover is guarded the same way.
        guard await awaitTerminalCreatable() else {
            moving[id] = nil
            notifier?.notify(sessionID: id, title: "Could not move to “\(account.displayName)”", subtitle: session.title,
                             body: Self.displayAsleepMoveBody)
            return
        }
        if wound.draft == nil {
            notifier?.notify(sessionID: id, title: "Unsent text not carried to “\(account.displayName)”", subtitle: session.title,
                             body: "Flight Deck could not read this tab’s composer before moving it, so any text you had not sent stayed behind.")
        }
        // No lease on the resolution: the tail of `rollOver` takes it with `reacquire`, which
        // leases only when the project's assigned hosted pool lists the new account.
        let resolution = AccountResolution(agent: session.agent, account: account, source: .assigned)
        let continuation: String? = wound.cutShort ? Self.accountSwitchContinuePrompt
            : lastTurnFailed || apiErrors[id] != nil ? Self.accountSwitchRetryPrompt : nil
        await rollOver(id, to: account, resolution: resolution, draft: wound.draft ?? "", origin: .requested,
                       continuation: continuation)
    }

    /// Why a requested move (`flightdeck move`, `/switch-account`) did nothing.
    static let displayAsleepMoveBody =
        "This Mac's display is asleep and would not wake, so Flight Deck could not start the moved agent. "
        + "Nothing was moved and the agent is still running here. Try again."

    // MARK: - flightdeck move

    /// Typed into a moved conversation whose work the move cut short.
    static let projectMoveContinuePrompt =
        "Keep going. Flight Deck just moved this conversation to another project, which interrupted your last turn "
        + "and stopped any background tasks or subagents it had running. Your working directory changed. "
        + "Restart anything that is still needed."

    /// Moves tab `id`'s conversation into the project at `projectPath` (`flightdeck move`): the
    /// tab is filed under that project AND its agent runs there.
    ///
    /// **Why filing alone is not enough.** A sidebar drag (`moveSession`) only refiles the tab;
    /// `claude` keeps running in the old directory and writing the transcript there, because
    /// `claude --resume` finds a conversation only under the project directory its cwd encodes.
    /// So the conversation still belongs to the old project: a relaunch resumes it there, and
    /// search lists it there. This moves the transcript into the new project's directory and
    /// resumes `claude` in the new project, in the same tab, the way `/switch-account` moves one
    /// between account homes.
    ///
    /// Answered before the move starts, like `requestAccountSwitch`: the agent that asked may be
    /// the one the move retires.
    func requestProjectMove(_ id: UUID, toProjectAt projectPath: String,
                            directoryExists: (String) -> Bool = { path in
                                var isDirectory: ObjCBool = false
                                return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
                                    && isDirectory.boolValue
                            }) -> WireProjectMoveResult {
        guard let session = session(for: id) else {
            return WireProjectMoveResult(ok: false, message: "No such tab.")
        }
        let target = URL(fileURLWithPath: projectPath, isDirectory: true).standardizedFileURL
        guard directoryExists(target.path) else {
            return WireProjectMoveResult(ok: false, message: "\(target.path) is not a directory.")
        }
        // The project's own recorded path when it is open, as `moveSession` files it.
        let project = indexOfRepo(for: target).map { repos[$0].url } ?? target
        if let refusal = projectMoveRefusal(for: session) {
            return WireProjectMoveResult(ok: false, message: refusal)
        }
        let name = project.lastPathComponent
        if Self.comparablePath(session.workingDirectory) == Self.comparablePath(project.path),
           Self.comparablePath(session.transcriptDirectory) == Self.comparablePath(project.path) {
            return WireProjectMoveResult(ok: true, message: "Already in “\(name)”.")
        }
        moving[id] = WireSessionMove.project
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: self?.accountSwitchDelay ?? .zero)
            await self?.beginProjectMove(id, to: project)
        }
        return WireProjectMoveResult(
            ok: true,
            message: "Moving this conversation to “\(name)”. Anything still running stops first and picks up again there.",
            to: project.path)
    }

    private func projectMoveRefusal(for session: Session) -> String? {
        let id = session.id
        // Claude only, for now: its transcript is the one keyed by the agent's cwd. The others
        // keep conversations by id, but none has been probed resuming from another directory.
        guard session.agent == .claude else {
            return "Only claude conversations can move to another project so far."
        }
        if session.cloudSessionID != nil {
            return "This tab is a cloud session's local copy; it stays in its teleport worktree."
        }
        if swarmServiceIfBuilt?.agentRecord(id) != nil {
            return "This tab is a swarm agent; its project is the swarm's."
        }
        if session.lane != nil { return "This tab works on a branch of its project, so it stays there." }
        if sleepController.asleep.contains(id) { return "This tab is asleep. Open it, then try again." }
        if moving[id] != nil { return "This conversation is already being moved." }
        if accountIsMissing(for: session) { return "This tab's account is missing, so its transcript cannot be found." }
        return nil
    }

    /// The move itself: wind the agent down, stop it, move its transcript, file the tab under
    /// `project`, and resume it there. A transcript that cannot be moved leaves the agent
    /// resuming where it was, filed where it was.
    private func beginProjectMove(_ id: UUID, to project: URL) async {
        defer { moving[id] = nil }
        guard session(for: id) != nil else { return }
        let wound = await windDown(id)
        guard let old = session(for: id) else { return }
        // Before the agent is stopped, for `beginRequestedMove`'s reason. Seen live on
        // 2026-11-07: a move made a minute after the display slept again retired the agent and
        // left the tab with an inert terminal and no claude behind it.
        guard await awaitTerminalCreatable() else {
            notifier?.notify(sessionID: id, title: "Could not move to “\(project.lastPathComponent)”", subtitle: old.title,
                             body: Self.displayAsleepMoveBody)
            return
        }

        // `claude` encodes `process.cwd()`, which has symlinks resolved, into the transcript's
        // directory name. The tab's project keeps the path as the user named it.
        let cwd = project.resolvingSymlinksInPath().path
        let root = transcriptsRoot(forAccount: old.accountID)
        let name = "\(old.pinnedConversationID.uuidString.lowercased()).jsonl"
        let source = [old.transcriptPath.map { URL(fileURLWithPath: $0) },
                      expectedTranscriptURL(for: old, cwd: old.transcriptDirectory)]
            .compactMap { $0 }.first(where: TransferFiles.exists)
            ?? ClaudeConversationTransfer.find(name, under: root)
        let destination = ClaudeSession.transcriptURL(
            sessionID: old.pinnedConversationID, workingDirectory: cwd, projectsRoot: root)

        // Retire the agent first, so nothing writes the source while it moves.
        tearDownSurface(for: id)
        daemonControl.terminate(id)
        stopWatching(id)

        var moved = true
        if let source, source.standardizedFileURL != destination.standardizedFileURL {
            do {
                try TransferFiles.relocate(source, to: destination)
                let sidecar = ClaudeConversationTransfer.sidecar(of: source, old)
                if TransferFiles.exists(sidecar) {
                    try TransferFiles.relocate(sidecar, to: ClaudeConversationTransfer.sidecar(of: destination, old))
                }
                let home = root.deletingLastPathComponent()
                recordTranscriptMove(conversationID: old.pinnedConversationID.uuidString, agent: old.agent,
                                     from: home, to: home,
                                     files: [MovedTranscript(from: source.path, to: destination.path)],
                                     reason: "move-project")
            } catch {
                moved = false
                notifier?.notify(sessionID: id, title: "Could not move to “\(project.lastPathComponent)”", subtitle: old.title,
                                 body: "Moving this conversation's transcript failed (\(error.localizedDescription)), so it resumed where it was.")
            }
        }

        // Re-found: the tab may have closed while it wound down.
        guard let at = locate(id) else { return }
        if moved {
            var updated = repos[at.repo].sessions[at.session]
            updated.transcriptDirectory = cwd
            if updated.transcriptPath != nil || source != nil { updated.transcriptPath = destination.path }
            repos[at.repo].sessions[at.session] = updated
            moveSession(id, toProjectAt: project)
        }
        dropRetiredStatus(id)
        // The anchor named the retired process; see `rollOver`.
        anchors.removeValue(forKey: id)
        guard let current = session(for: id) else { return }
        resetComposerReadiness(for: id, conversation: current.pinnedConversationID)
        persist()

        let adapter = adapter(for: instance(for: current))
        let command = adapter.resumeCommand(adapter.binding(for: current), current,
                                            options(for: current, project: current.workingDirectory))
        makeAttachSurface(id: id, typed: command)
        report(terminalSize, to: id)
        provider?.tick()
        startWatching(tabID: id)

        if let draft = wound.draft, !draft.isEmpty {
            pendingDrafts[id] = DeferredPrompt(text: draft, deadline: now().addingTimeInterval(Self.draftRestoreWindow))
        }
        if wound.cutShort {
            pendingPrompts[id] = DeferredPrompt(text: Self.projectMoveContinuePrompt,
                                                deadline: now().addingTimeInterval(Self.resumePromptWindow))
        }
        if wound.draft == nil {
            notifier?.notify(sessionID: id, title: "Unsent text not carried to “\(project.lastPathComponent)”", subtitle: current.title,
                             body: "Flight Deck could not read this tab’s composer before moving it, so any text you had not sent stayed behind.")
        }
        objectWillChange.send()
    }

    /// Pastes each carried draft into its resumed agent's composer, once that composer is on
    /// screen. Pasted, never submitted (`sendText` is a bracketed paste; no Return). A box that
    /// already holds text means the user typed before the restore got there: theirs wins, and
    /// the carried draft is dropped rather than spliced into it.
    private func flushPendingDrafts() {
        let t = now()
        for (id, pending) in pendingDrafts {
            guard t < pending.deadline else { pendingDrafts[id] = nil; continue }
            // A continuation is typed first (`accountSwitchContinuePrompt`): pasted ahead of it,
            // the draft would be submitted along with it.
            guard pendingPrompts[id] == nil else { continue }
            guard let gate = injectionGate(id), let current = gate.channel.draft(gate.injector) else { continue }
            pendingDrafts[id] = nil
            if current.isEmpty { gate.injector.sendText(pending.text) }
        }
    }

    /// Claude's adapter with this store's wiring on it.
    ///
    /// A builder rather than a stored literal now that there is one per account, but the
    /// wiring is the point: a bare `ClaudeAdapter()` carries neither this account's
    /// transcripts root — a test would then derive transcript paths under the developer's real
    /// `~/.claude/projects`, and a second login would read the first login's transcripts.
    ///
    /// The account is captured as an id and resolved on every derivation, not baked into a
    /// URL here: `projectsRoot` is a closure precisely so a home that moves (a relocated
    /// account, a fixture root assigned after construction) is picked up rather than frozen
    /// at the moment the adapter happened to be built.
    private func makeClaudeAdapter(account: UUID?) -> ClaudeAdapter {
        ClaudeAdapter(
            projectsRoot: { [weak self] in
                guard let self else { return ClaudeSession.defaultProjectsRoot }
                return self.transcriptsRoot(forAccount: account)
            }
        )
    }

    /// The adapter for one agent-as-account, memoized on a miss.
    ///
    /// An agent this store has no case for degrades to claude's adapter, wiring and all —
    /// `restore` rebuilds whatever `agent` a snapshot names, so an unregistered agent is a
    /// *data* possibility rather than only a future-code one, and a hand-edited
    /// `sessions.json` must not become a launch crash.
    ///
    /// Codex is answered from its account's stack rather than from `adapters`, so that an
    /// override installed through `overrideAdapter` keeps winning and the stack stays
    /// droppable in one place. `adapters` therefore holds only the claude entries built here
    /// and whatever a caller injected.
    func adapter(for instance: AgentInstance) -> any AgentAdapter {
        if let existing = adapters[instance] { return existing }
        let adapter: any AgentAdapter
        switch instance.agent {
        case .codex:
            return makeCodexStackIfNeeded(account: instance.account).adapter
        case .claude:
            adapter = makeClaudeAdapter(account: instance.account)
        case .grok:
            // The home is resolved per derivation, like claude's projects root, so a fixture
            // root or a relocated account is picked up rather than frozen here.
            adapter = GrokAdapter(home: { [weak self] in
                self?.home(ofAccount: instance.account, agent: .grok) ?? AgentID.grok.builtInHome
            }, orientation: AgentOrientation.text(root: AgentOrientation.root()),
               orientationFile: AgentOrientation.file(root: AgentOrientation.root()),
               guideFile: { [weak self] session in
                guard let self, self.preferences?.isGuided(project: session.workingDirectory) ?? false else { return nil }
                return GuideLaunch.orientationFile(guidePack: self.guidePack(), worker: session.isSwarmWorker)
            }, guideNote: { [weak self] session in
                guard let self, self.preferences?.isGuided(project: session.workingDirectory) ?? false,
                      !session.isSwarmWorker else { return nil }
                return self.guidePack().map(GuideLaunch.skillFolder)
            })
        case .gemini:
            adapter = GeminiAdapter(paths: geminiPaths)
        case .opencode:
            // From the account's stack, like codex, and for codex's reason: the adapter is
            // useless without the server the runtime also watches.
            return makeOpenCodeStackIfNeeded(account: instance.account).adapter
        }
        adapters[instance] = adapter
        return adapter
    }

    func adapter(for agent: AgentID, account: UUID?) -> any AgentAdapter {
        adapter(for: AgentInstance(agent: agent, account: account))
    }

    /// Memoized on a miss, never freshly built per call.
    ///
    /// A runtime is stateful — it holds the attachment `detach` has to find — so answering
    /// two calls for one key with two instances starts a `TranscriptWatcher` nothing can ever
    /// stop and makes `detach` a no-op on an empty object. Adding the account to the key does
    /// not soften that: it splits the keyspace, it does not license a second answer within
    /// one key. The miss is reachable without a line of new code, for the reason
    /// `adapter(for:)` above gives, and degrading to a claude runtime keeps a mislabelled tab
    /// working.
    ///
    /// Codex gets its own real runtime, not that degraded fallback: a `ClaudeRuntime` here
    /// would sit on a codex tab tailing a transcript nothing writes, and the notifications the
    /// app-server does send would reach nobody.
    func runtime(for instance: AgentInstance) -> any AgentRuntime {
        if let existing = runtimes[instance] { return existing }
        switch instance.agent {
        case .codex:
            return makeCodexStackIfNeeded(account: instance.account).runtime
        case .opencode:
            return makeOpenCodeStackIfNeeded(account: instance.account).runtime
        case .grok:
            // grok's per-session files, tailed on the shared clock; see `GrokRuntime`. The
            // search closures are `ClaudeRuntime`'s below, for the same reasons.
            let runtime = GrokRuntime(clock: clock, searchIndex: { [weak self] in self?.searchIndex },
                projectPath: { [weak self] conversationID in
                    self?.repos.flatMap(\.sessions)
                        .first { $0.pinnedConversationID == conversationID }?.workingDirectory
                },
                workingDirectory: { [weak self] conversationID in
                    self?.repos.flatMap(\.sessions)
                        .first { $0.pinnedConversationID == conversationID }?.transcriptDirectory
                },
                // The tab's daemon and shell: the grok under them is the one whose registry row
                // says which session the tab is on (`GrokSessionFiles.successor`).
                roots: { [weak self] conversationID in
                    guard let self,
                          let tab = self.repos.lazy.flatMap(\.sessions)
                              .first(where: { $0.pinnedConversationID == conversationID })?.id
                    else { return [] }
                    return [self.daemonControl.daemonPID(tab), self.processRegistry.process(for: tab)?.identity.pid]
                        .compactMap { $0 }
                })
            runtimes[instance] = runtime
            return runtime
        case .gemini:
            // agy's identity, liveness and status are read off its own files, scoped to the
            // processes THIS tab owns: its fd-abduco daemon (a detached session is not a
            // descendant of its surface) and its surface's shell. See `GeminiRuntime`.
            // Its ⌘K closures are keyed by tab, not conversation: see `GeminiRuntime.projectPath`.
            let runtime = GeminiRuntime(clock: clock, paths: geminiPaths, roots: { [weak self] tab in
                guard let self else { return [] }
                return [self.daemonControl.daemonPID(tab), self.processRegistry.process(for: tab)?.identity.pid]
                    .compactMap { $0 }
            }, searchIndex: { [weak self] in self?.searchIndex },
            projectPath: { [weak self] tab in
                self?.repos.flatMap(\.sessions).first { $0.id == tab }?.workingDirectory
            },
            workingDirectory: { [weak self] tab in
                self?.repos.flatMap(\.sessions).first { $0.id == tab }?.transcriptDirectory
            })
            runtimes[instance] = runtime
            return runtime
        case .claude:
            break
        }
        // `searchIndex`, `projectPath` and `workingDirectory` are closures, re-read on every
        // message batch rather than resolved once here — see `ClaudeRuntime.init` — so a
        // runtime built before `AppDelegate` wires up search (or in any test, where it is
        // never wired up at all) still gets live indexing the moment it is. Both lookups key
        // off the pinned conversation id rather than closing over one path, because a tab can
        // be moved to another project, or followed into a worktree, while its watcher is
        // still running — a stale closure would keep crediting where the tab used to be.
        let runtime = ClaudeRuntime(clock: clock, searchIndex: { [weak self] in self?.searchIndex },
            projectPath: { [weak self] conversationID in
                self?.repos.flatMap(\.sessions)
                    .first { $0.pinnedConversationID == conversationID }?.workingDirectory
            },
            workingDirectory: { [weak self] conversationID in
                self?.repos.flatMap(\.sessions)
                    .first { $0.pinnedConversationID == conversationID }?.transcriptDirectory
            },
            // Both resolve conversation -> tab live, for the same reason as the two above. The
            // process start bounds which `subagents/` files are this run's agents: a resumed
            // conversation's folder still holds every agent of its earlier runs.
            // `lazy`, unlike the lookups above: every `SubagentWatcher` asks this on every
            // clock beat, so an eager `flatMap` copied every session once per open session
            // per beat — 9% of the main thread in a 2026-10-14 sample with 65 sessions open.
            agentStartedAt: { [weak self] conversationID in
                guard let self,
                      let tab = self.repos.lazy.flatMap(\.sessions)
                          .first(where: { $0.pinnedConversationID == conversationID })?.id
                else { return nil }
                return self.agentStartDate(of: tab)
            },
            lastPromptSubmit: { [weak self] conversationID in
                self?.lastPromptSubmits[conversationID]
            })
        runtimes[instance] = runtime
        return runtime
    }

    func runtime(for agent: AgentID, account: UUID?) -> any AgentRuntime {
        runtime(for: AgentInstance(agent: agent, account: account))
    }

    /// Test seams, in the style of `injectorOverride`. Both are needed: runtime tests fake
    /// the event source, adapter tests fake identity negotiation and command construction.
    ///
    /// Scoped to one account, because that is what production looks up: an override installed
    /// against the wrong one is not found, silently, and for codex "not found" means building
    /// a real stack and eventually spawning a real `codex app-server`. A store built without
    /// preferences resolves every tab to `nil`, which is the account those tests name.
    func overrideRuntime(_ runtime: any AgentRuntime, for agent: AgentID, account: UUID?) {
        runtimes[AgentInstance(agent: agent, account: account)] = runtime
    }

    func overrideAdapter(_ adapter: any AgentAdapter, for agent: AgentID, account: UUID?) {
        adapters[AgentInstance(agent: agent, account: account)] = adapter
    }

    /// The one timer behind every watcher above, plus `statusWatchers`. Created lazily so a
    /// store built by a test that never starts watching never schedules anything; see
    /// `WatchClock` for why the app polls from a single coalesced source.
    ///
    /// It reads the store's `appIsActive` seam rather than `NSApplication` directly, so a
    /// test that needs the foreground (500 ms) cadence gets it from the same switch that
    /// already governs notification delivery. The closure re-reads the seam on every
    /// activation change, so assigning `appIsActive` after construction still takes effect.
    private lazy var clock = WatchClock(appIsActive: { [weak self] in
        self?.appIsActive() ?? false
    })

    /// The three observation seams, all nil by default, all meaning "derive it from the
    /// account". Injectable so a test or a fixture can point at a temp directory.
    ///
    /// Overrides rather than values, and consulted by the three accessors below rather than
    /// read directly, because of what an override has to guarantee: it must win for EVERY
    /// account. `SessionFixture` exists to keep a screenshot run out of the developer's real
    /// `~/.claude`, and an override that retargeted only the login the fixture happened to
    /// know about would let a second account's watcher — or worse, a second account's
    /// `claude` — reach the live registry anyway. One nil check per root, in one place, is
    /// what makes that property checkable; see `AccountObservationRootTests`.
    var transcriptsRootOverride: URL? {
        didSet { republishPhoneReadFacts() }
    }
    var statusRootOverride: URL?
    var codexIndexURLOverride: URL?
    /// agy's root (`~/.gemini/antigravity-cli`), the same kind of seam: a fixture run points it
    /// at a temporary directory so no gemini tab ever reads or resumes against the real one.
    /// Read when a gemini adapter or runtime is first built, so set it before any gemini tab.
    var geminiPaths: GeminiPaths = .default {
        didSet { republishPhoneReadFacts() }
    }
    /// The hook-event log's directory, the same override shape as the three above but for a
    /// root that is not per-account: `HookEventWatcher` tails one file for the whole app, so
    /// there is one override rather than one keyed by account. Nil means the real
    /// `ClaudePluginLocation.eventDirectory` — a test that never sets this and calls
    /// `startStatusWatching()` would otherwise tail the developer's live hook log.
    var hookEventDirectoryOverride: URL?

    /// Where this account's claude transcripts live.
    func transcriptsRoot(for account: AgentAccount) -> URL { transcriptsRoot(forHome: account.home) }

    /// Where this account's claude status registry lives.
    func statusRoot(for account: AgentAccount) -> URL { statusRoot(forHome: account.home) }

    /// The index this account's codex stack tails. Keyed by account id rather than by
    /// `AgentAccount`, because that is what every codex registry here is keyed by.
    func codexIndexURL(for account: UUID?) -> URL {
        codexIndexURLOverride
            ?? CodexNameWatcher.indexURL(forHome: home(ofAccount: account, agent: .codex))
    }

    /// The same two roots keyed the way every registry here is — by account id, nil meaning
    /// the one home a store with no accounts configured serves. This is the form the adapter
    /// and the registry watchers use, since an id is what an `AgentInstance` carries; the
    /// `AgentAccount` overloads above are for callers holding the account itself.
    func transcriptsRoot(forAccount account: UUID?) -> URL {
        transcriptsRoot(forHome: home(ofAccount: account, agent: .claude))
    }

    func statusRoot(forAccount account: UUID?) -> URL {
        statusRoot(forHome: home(ofAccount: account, agent: .claude))
    }

    private func transcriptsRoot(forHome home: URL) -> URL {
        transcriptsRootOverride ?? home.appendingPathComponent("projects", isDirectory: true)
    }

    private func statusRoot(forHome home: URL) -> URL {
        statusRootOverride ?? home.appendingPathComponent("sessions", isDirectory: true)
    }

    /// Where the single hook-event log lives. Not keyed by account, unlike the two roots
    /// above — see `hookEventDirectoryOverride`.
    private var hookEventDirectory: URL {
        hookEventDirectoryOverride ?? ClaudePluginLocation.eventDirectory
    }

    /// The home an instance key stands for, resolved on every use rather than cached.
    ///
    /// Nil answers the agent's built-in home, which is exactly what a nil key means: a store
    /// with no `PreferencesStore` has no account to name and one home to serve (see
    /// `AgentInstance`).
    ///
    /// A key naming an account preferences no longer holds falls there too, and that answer
    /// is a fallback of last resort rather than a policy: no tab reaches it, because both
    /// paths that could launch one refuse first — `launchAccount` at creation, and
    /// `accountIsMissing(for:)` at restore, which also declines to start the watcher that
    /// would ask this question. What is left is a registry keyed before the user deleted its
    /// account mid-run, where answering with a path is preferable to trapping while a watcher
    /// asks where to look.
    private func home(ofAccount account: UUID?, agent: AgentID) -> URL {
        account.flatMap { preferences?.account(id: $0)?.home } ?? agent.builtInHome
    }

    /// Liveness predicate for registry entries. Nil means the real one — a status file is
    /// believed only while its process is running. `SessionFixture` overrides it, because a
    /// posed deck's status files name pids that were never spawned; without this the watcher
    /// discards every row and the sidebar reports nothing.
    var statusIsAlive: ((pid_t) -> Bool)?

    /// Sub-agent counts kept separately so one arriving before the registry has been
    /// read is not lost, and so a registry refresh never clobbers it.
    private var subagentCounts: [UUID: Int] = [:]

    /// Each tab's background-agent tree, rebuilt from `subagents/` files by `ClaudeRuntime`.
    /// Cleared at close, repin and retarget, so a tab never shows the previous conversation's
    /// agents — but, unlike `subagentCounts`, NOT when the registry loses the tab's row (see
    /// `commitStatuses`): the watcher would never republish a blocked agent's unchanged tree.
    ///
    /// `@Published` so an open popover follows a node appearing or finishing: no other
    /// published field moves when only the tree does.
    @Published private(set) var subagentTrees: [UUID: SubagentTree] = [:]

    /// When the user last submitted a prompt, by conversation id. Filled by the prompt-submit
    /// hook (a later task); until then empty, and the tree falls back to the process start.
    var lastPromptSubmits: [UUID: Date] = [:]

    /// The agent and call behind the permission dialog a conversation is showing, by
    /// conversation id. Raised by the record-only `PermissionRequest` hook; Esc fires no hook,
    /// so the hook log alone can leave it outliving a dismissed or approved dialog —
    /// `commitStatuses` also retires it when the tab's wait ends (`retireEndedDialogs`).
    private(set) var pendingDialogs: [UUID: PendingDialog] = [:]

    func pendingDialog(forConversation id: UUID) -> PendingDialog? { pendingDialogs[id] }

    func pendingDialog(for tab: UUID) -> PendingDialog? {
        guard let at = locate(tab) else { return nil }
        return pendingDialogs[repos[at.repo].sessions[at.session].pinnedConversationID]
    }

    func subagentTree(for tab: UUID) -> SubagentTree { subagentTrees[tab] ?? .empty }

    /// The tree as the Mac shows it: the node that owns the tab's open dialog marked
    /// `.blocked`, by the same rule `FleetProjection.wire` applies for the phone. The stored
    /// tree is rebuilt from files and never says "blocked" — that comes from the transcript
    /// call `openPromptAgents` ties to it — so a popover reading the raw tree could never
    /// show the one agent that is waiting on you.
    func displaySubagentTree(for tab: UUID) -> SubagentTree {
        let tree = subagentTree(for: tab)
        guard let agent = openPromptAgents[tab], let call = openPromptCalls[tab] else { return tree }
        return tree.marking(blocked: agent, call: call)
    }

    /// One registry watcher per account with a live claude tab, keyed like every other
    /// registry here.
    ///
    /// Per account because the registry is a directory inside `CLAUDE_CONFIG_DIR`: a second
    /// login writes its status files somewhere the first login's watcher never looks, so a
    /// single watcher leaves those tabs with no glyph at all — silently, since an unwatched
    /// registry is indistinguishable from an idle one.
    private var statusWatchers: [UUID?: SessionStatusWatcher] = [:]

    /// One instance for the whole app, unlike `statusWatchers` above: the hook-event log is a
    /// single shared file, not a directory per account, so there is nothing to key this by.
    /// Built once, from `startStatusWatching()`, and held here only so a later sweep can see
    /// it already exists rather than registering a second tail on the shared `WatchClock`.
    private var hookEventWatcher: HookEventWatcher?

    /// Hook-derived composer readiness per tab. In memory only: a persisted value could
    /// outlive the process that could correct it and leave a tab refusing injection forever.
    private var composerReadinessByTab: [UUID: ComposerReadiness] = [:]

    /// The last scan from each account's registry, merged before it reaches `applyRegistry`.
    ///
    /// Merged, not applied one watcher at a time, because `applyRegistry` rebuilds `statuses`
    /// for EVERY claude tab out of the rows it is handed: a second account's tick carries only
    /// its own pids, so the first account's tabs would find no row and be reported as exited —
    /// a fabricated `busy → gone` edge per tab per tick, with the unread marks and withdrawn
    /// banners that edge produces. Pids are machine-wide, so the union is itself a well-formed
    /// registry, once files left under a since-recycled pid are dropped (`SessionStatusWatcher`).
    private var registryRows: [UUID?: [pid_t: ClaudeStatusFile.Entry]] = [:]

    /// Set when any account's watcher has reported since the merged pass last ran; cleared by
    /// `applyPendingRegistry`. See `recordRegistry`.
    private var registryApplyPending = false

    /// How many times the full registry pass has run. Test seam: lets a test prove N watchers
    /// reporting in one beat cost one pass, which no observable state distinguishes from N.
    private(set) var registryApplyCountForTesting = 0

    /// Whether registry polling has been switched on at all. Only the production convenience
    /// init calls `startStatusWatching()`, and watchers are now also built on the tab path —
    /// so without this flag a store built by a test would start scanning the developer's real
    /// `~/.claude/sessions` the moment it made a claude tab.
    private var isStatusWatchingEnabled = false

    /// Test seam. Which accounts are currently scanning a registry — a missing key is a login
    /// whose tabs have no glyphs.
    var statusWatcherAccountsForTesting: Set<UUID?> { Set(statusWatchers.keys) }

    /// Test seam. The watcher object itself, so a test can assert the *same* one survived.
    ///
    /// Keys cannot see the hazard this exists for: rebuilding a watcher for an account that
    /// already had one overwrites the entry, leaving the map exactly the size it was, while
    /// the replaced object's registration on the shared `WatchClock` — keyed by
    /// `ObjectIdentifier`, so a new object never replaces it — polls alongside the new one.
    /// Only identity can fail that assertion.
    func statusWatcherForTesting(account: UUID?) -> AnyObject? { statusWatchers[account] }

    /// Test seam mirroring `statusWatcherForTesting`, for the one app-wide `HookEventWatcher`:
    /// identity, not just non-nilness, is what proves a second `startHookEventWatching()` sweep
    /// left the existing watcher (and its `WatchClock` registration) alone rather than replacing
    /// it — the exact hazard `statusWatcherForTesting`'s doc comment describes, narrowed to one
    /// instance instead of a keyed map.
    var hookEventWatcherForTesting: AnyObject? { hookEventWatcher }

    /// Set the instant `reapAllForQuit` begins, before its first `await`. Nothing stops
    /// a `statusWatchers` poll or the `WatchClock` timer while that reap is in flight — there
    /// is no `applicationWillTerminate` — so a tick can land mid-reap and see every tracked
    /// `claude` already gone. Every session's transition would then read `old != nil, new ==
    /// nil`, and the `persist()` at the end of `applyRegistry` would write `activity: nil`
    /// for every tab — erasing exactly the state the next launch's auto-resume needs to read
    /// back. `applyRegistry` returns immediately once this is set, so the state on disk is
    /// whatever the last real tick before quit left there.
    private var isTerminating = false

    /// Which process each tab is following, keyed by tab id. Established the first time a
    /// registry row carries the tab's conversation, and thereafter the only thing consulted
    /// — see `ConversationPin.resolve`.
    private var anchors: [UUID: ConversationPin.Anchor] = [:]

    private var sessionCounter = 0

    /// The project of the most recently activated tab, used as ⌘N's target when there is
    /// no selection. Deliberately not cleared when the selection goes nil or when the
    /// project empties — surviving the tab leaving is the entire point.
    private(set) var lastActiveProjectURL: URL?

    private let persistence: SessionPersisting?

    /// Read at session-creation time only. Preferences configure *new* sessions; a
    /// running `claude` is never reconfigured, because its command line is already spent.
    /// Not `private`: `AppDelegate` reads this to wire the Tools menu to the same store.
    let preferences: PreferencesStore?

    /// See the assignment in `init` for why this exists: forwards `preferences`'
    /// `objectWillChange` into this store's own, so a view that only observes `store` (e.g.
    /// `ProjectView`) still redraws when a project's `flywheelEnabled` flag flips.
    private var preferencesChangeForward: AnyCancellable?
    private var guidedChangeForward: AnyCancellable?
    private var phoneReadAccountsForward: AnyCancellable?

    /// `timelineSource(of:)` and `fileBases(of:)` for every tab, for readers off main. See
    /// `PhoneReadFacts` for why it cannot lag.
    let phoneReadFacts = PhoneReadFacts()

    /// What the copy was last built from. Most writes to `repos` change none of it (a title, a
    /// new row order), and rebuilding every tab's path on each would be main-thread work for
    /// nothing.
    private var phoneReadInputs: [PhoneReadInput]?

    private struct PhoneReadInput: Equatable {
        let id: UUID
        let agent: AgentID
        let account: UUID?
        let conversation: UUID
        let transcriptDirectory: String
        let workingDirectory: String
        let transcriptPath: String?
        let attached: URL?
    }

    /// Resolves a project's account assignment and owns the pool leases new tabs take (unify
    /// brief R8). Planning runs use this same instance, so tabs and seats share one lease book.
    /// Leases are held under the tab's session id from the moment the tab is filed and given
    /// back in `closeSession`. nil without preferences: such a store has no accounts to lease.
    ///
    /// Built on `UsageService.shared.ledger` — the ledger every meter feeds — so a lease sees the
    /// same headroom the Flight Control popover shows. Until `UsageService.attach` configures it
    /// (and in tests), the ledger knows no pools and every pool launch is `.untracked`: its first
    /// member, which is exactly what a pool did before leasing existed.
    lazy var accountResolver: AccountResolver? = preferences.map {
        AccountResolver(preferences: $0, ledger: UsageService.shared.ledger)
    }

    /// The local control socket every launched tab is pointed at, or nil when the control
    /// socket is off. `FlightDeckApp` sets this (with `controlSecret`) when
    /// `ControlEnvironment.isEnabled()`; left nil under a UITest reset so a GUI test's tabs
    /// never learn a live socket. Read at launch time only, like `preferences`.
    ///
    /// `didSet` pushes a late-arriving value onto every codex stack that already exists —
    /// the other order from `makeCodexStackIfNeeded`'s own assignment (a stack built AFTER
    /// this is set). Without both, whichever order happens to occur leaves that order's
    /// stacks with a `nil` adapter forever: this property changes at most once in practice
    /// (`FlightDeckApp` sets it once, at launch), so there is no second chance later.
    var controlSocket: URL? {
        didSet {
            for stack in codexStacks.values {
                stack.adapter.controlSocket = controlSocket
            }
        }
    }
    /// The key each tab's `FLIGHT_DECK_CALLER` token is minted under — `FleetService`'s own
    /// `controlSecret`, which `FlightDeckApp` copies here so the token a tab carries is one the
    /// server that judges it can verify. Only consulted when `controlSocket` is also set.
    var controlSecret: Data?

    /// Route shims for every launched tab, and the tab-close notice (`DelegationBootstrap`).
    /// Nil under a UITest reset and in tests that are not about delegation, where tabs launch
    /// exactly as before. Read at launch time, so it must be set before `restore()` — the
    /// convenience initializer takes it for that reason.
    var delegationHooks: DelegationSessionHooks?
    /// The person's home folder, which no product may live in directly (`guideFirstTab`). A seam, so a
    /// test never makes a folder in the real one.
    var homeFolder = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    /// Test seam: the `fd-guide` a guided tab is given. Under `xctest` the main bundle is not the
    /// app. Asked at each launch, so a tab opened after an app update gets that build's own.
    var guideBinary: () -> URL? = { GuideLaunch.bundledBinary() }
    /// Test seam: the guide pack a guided tab's orientation and OpenCode's guide skills are read from.
    /// The materialized copy, because an OpenCode server given its path outlives an app swap.
    var guidePack: () -> URL? = { GuidePluginLocation.current(bundle: .main) }
    /// Test seam: the guide hooks of a codex thread given those guided variables. A Debug build, which
    /// is what the tests run in, has none.
    var codexGuideHooks: ([String: String]) -> CodexGuideHooks? = { CodexGuideHooks.resolve(environment: $0) }
    /// Where guided mode switched off is noted for the hooks of tabs already open. Nil in a store
    /// with no state directory of its own, whose tabs stay as they were launched.
    var guideOff: GuideOffMarker?
    /// Test seam: copies the guide skills into a codex home. A test must never write to the real one.
    var installCodexGuideSkills: (URL) async -> Void = {
        await CodexBundledSkill.installOffMainActor(skills: CodexBundledSkill.guideSet, codexHome: $0)
    }
    /// Test seam: whether a codex home holds a guide skill. A test must not depend on the real one.
    var codexHomeHoldsGuideSkills: (URL) async -> Bool = {
        await CodexBundledSkill.anyInstalledOffMainActor(CodexBundledSkill.guideSet, codexHome: $0)
    }
    /// The codex accounts known to hold the guide skills (`settleGuideSkills`). Remembered, so
    /// `guiding` needs no disk: a restore calls it between reading a tab's pin and typing it.
    private var codexAccountsHoldingGuideSkills: Set<AgentInstance> = []
    /// Its twin for the agents whose skills are files in their home (`copyGuideSkills`). Answers
    /// whether the copy worked.
    var installHomeGuideSkills: @Sendable (AgentID, URL) async -> Bool = {
        await AgentOrientation.installGuideSkills(agent: $0, home: $1)
    }
    /// The guide-skill copy under way or done for each grok or agy account this run. A failed one is
    /// dropped, so the next guided tab tries again.
    private var guideSkillCopies: [AgentInstance: Task<Void, Never>] = [:]
    /// Cloud machines, which a closing tab takes with it. Set once the app has built them.
    var infraHooks: InfraSessionHooks?

    /// Injected before restore; nil in ordinary unit stores and reset launches.
    var canvasSkills: CanvasSkillLifecycle?

    /// Claude tabs whose agent was already running in its daemon when this run restored them
    /// (`restore`'s `isLive`). Only these can hold a plugin older than this bundle's, since a
    /// tab this run launches loads the current one itself. See `armPluginReload`.
    private var adoptedClaudeTabs: Set<UUID> = []
    /// Which adopted tabs still need `/reload-plugins` (C7 probe P1). Empty until
    /// `armPluginReload` runs, so a store nobody arms never types it.
    private var pluginReload = PluginReload(adopted: [], pluginChanged: false)
    /// Where `pluginReload.stale` is kept between runs. Nil in a store nobody armed.
    private var savePluginReloadStale: ((Set<UUID>) -> Void)?

    /// The path calculator for `fd-abduco` sockets/pidfiles/binary — see its doc comment.
    /// Injected (default `SessionDaemon()`) so tests can point it at a temp directory with a
    /// fake executable, matching `daemonControl` below.
    private let daemon: SessionDaemon

    /// Whether each session's daemon is already live, and how to tear it down. `nil` by default
    /// and resolved in `init` to `PosixDaemonControl(daemon: daemon)` — derived from the actual
    /// `daemon` this store was given, not from a second independent default, so a caller that
    /// overrides `daemon` alone still gets a control that probes the same socket paths. A
    /// caller that passes its own `daemonControl` (every fake-daemon test) still gets exactly
    /// that instance.
    let daemonControl: DaemonControlling

    /// Every agent name given out this run, and every one the last run saved: a name is never
    /// reused, even once its tab has closed. See `flywheelIdentity(forNewTabIn:)`.
    private var agentNamesThisRun: Set<String> = []

    /// Runs the one-time per-repo flywheel setup (guard + beads-sync hook) that
    /// `enableFlywheel(for:)` performs before flipping `ProjectSettings.flywheelEnabled`.
    /// Injected the same defaulted way `daemon` above is, so a test can hand it
    /// `FlywheelSetup(runner: <fake>)`.
    private let flywheelSetup: FlywheelSetup
    private let hookTurns = HookTurns()

    /// The `br` reader `observeService` shells out through. Injected the same defaulted
    /// way `flywheelSetup` above is, so a `SessionStore`-level test can
    /// hand it `FlywheelReadCommands(runner: <fake>)` and assert on argv without spawning real
    /// `br` — see `ObserveServiceWiringTests`.
    private let flywheelObserveReads: FlywheelReadCommands

    /// Detection results from `FlywheelProjectProbe`, cached at the moment a project is first
    /// added (`insertSession`'s new-repo branch) and consulted by `flywheelSuggestion(for:)` to
    /// drive the opt-in menu item — never recomputed on the spawn hot path. Keyed by the same
    /// standardized path `PreferencesStore.key(_:)`/`flywheelIdentity(forNewTabIn:)` use, so a
    /// lookup by `repo.url` always agrees with how the entry was stored.
    private var flywheelSuggestions: [String: FlywheelStatus] = [:]

    /// Owns the Observe (Level 1, read-only) watchers/projections for every
    /// flywheel-enabled project. Lazily built — same reasoning as `sleepController`
    /// below — so a fleet with nothing Observe-enabled never spins up a single watcher;
    /// `startObserving(project:)` is the only thing that populates it. Registered on the
    /// same shared `clock` every other poller in this store uses, so its watchers tick
    /// alongside them rather than running their own timer.
    ///
    /// `onProjectionsChanged` reads `flywheelNotifier` through `self` at CALL time, not
    /// at construction time: `FlightDeckApp` assigns `flywheelNotifier` right after
    /// building this store, which is after this lazy var's first access could plausibly
    /// have already happened (the startup replay in the convenience init below runs
    /// before that assignment) — a closure that captured `flywheelNotifier`'s value up
    /// front would silently miss every notification for the rest of the run.
    private(set) lazy var observeService: FlywheelObserveService = {
        let service = FlywheelObserveService(reads: flywheelObserveReads, clock: clock, now: { [weak self] in self?.now() ?? Date() })
        service.onProjectionsChanged = { [weak self] projections in
            _ = self?.noteObserveWaits(projections)
            self?.flywheelNotifier?.evaluate(projectsByKey: projections)
            // Completion detection (spec §4): the swarm reads the same polls Observe does.
            self?.swarmServiceStorage?.projectionsChanged(projections)
        }
        // Only a wait, or the end of one, is the notifier's business; a lock nobody waits for is not.
        service.onLocalLanesChanged = { [weak self] projections in
            guard let self, self.noteObserveWaits(projections) else { return }
            self.flywheelNotifier?.evaluate(projectsByKey: projections)
        }
        service.localLanes = { [weak self] in self?.observeLanes(project: $0) ?? LocalLanes() }
        service.wantsLocalLanes = { [weak self] key in
            guard let self else { return false }
            if self.selectedProjectID == nil, let shown = self.focusedFlywheelIdentity?.project,
               FlywheelObserveService.key(shown) == key { return true }
            return self.lockServiceBuilt && self.lockService.hasWaiters(project: key)
        }
        service.enrich = { [weak self] key, snapshot in
            guard let self, let swarm = self.swarmServiceStorage else { return snapshot }
            // A busy agent is active now, whatever its last transition said: a long turn makes
            // no transitions, and must not read as stalled. `lastActiveAt` stands in for the
            // events lane, which is still empty.
            var activity: [String: Date] = [:]
            for (session, name) in self.flywheelAgents(inProject: key) {
                activity[name] = self.isAgentIdle(session) ? (self.lastActiveAt(for: session) ?? .distantPast) : self.now()
            }
            return ObserveEnrichment.enrich(snapshot, contests: swarm.contests(project: key), activity: activity,
                                            blocked: swarm.declaredBlocked(project: key))
        }
        return service
    }()

    /// What Observe shows that only this app knows: a row for every tab with a Flight Control name, the
    /// user's own included, and every file lock.
    private func observeLanes(project key: String) -> LocalLanes {
        var named: Set<String> = []
        // Not built for this alone, unless locks were saved: a Mac with no swarm has none to show.
        let saved = resolvedSwarmsRoot.appendingPathComponent("locks").path
        let locks = lockServiceBuilt || FileManager.default.fileExists(atPath: saved) ? lockService : nil
        return LocalLanes(
            agents: flywheelAgents(inProject: key).filter { named.insert($0.agentName).inserted }.map { .init(name: $0.agentName) },
            reservations: (locks?.held(project: key) ?? []).map {
                .init(file: $0.pattern, holder: $0.holder, since: $0.since ?? .distantPast, waiters: $0.waiters)
            })
    }

    /// Project key → the files agents wait for, as Observe last showed them.
    private var observeWaits: [String: [FlywheelProjection.Reservation]] = [:]

    /// Whether anyone waits, or did until now. When that changed, the rows' Contested and the phone's
    /// change with it, and neither follows Observe by itself.
    private func noteObserveWaits(_ projections: [String: FlywheelProjection]) -> Bool {
        let before = observeWaits
        observeWaits = projections.mapValues { $0.reservations.filter { !$0.waiters.isEmpty } }.filter { !$0.value.isEmpty }
        if observeWaits != before {
            objectWillChange.send()
            scheduleSwarmRefresh()
        }
        return !(observeWaits.isEmpty && before.isEmpty)
    }

    /// Where intakes live, as handed to `init` — nil for every store but the app's own.
    /// `FlightDeckApp.makeStore` is the one caller that names `<state dir>/intakes`; hundreds
    /// of tests build a bare store, and anything that reads `intakeService` builds it, whose launch recovery REWRITES any `.triaging`/`.releasing` intake it finds to
    /// `.interrupted`. Defaulting to the real directory let a unit test do that to the
    /// developer's live intakes.
    private let intakesRoot: URL?

    /// `intakesRoot`, or — when none was given — a per-store scratch path that nothing has
    /// written to, so the service starts empty and reads nothing real.
    lazy var resolvedIntakesRoot: URL = intakesRoot
        ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("FlightDeck-intakes-\(UUID().uuidString)", isDirectory: true)

    /// L3-R routing: rules, kinds, the compiler and the router. Attached by
    /// `FlightDeckApp.makeStore` right after this store is built; nil in every store a test builds
    /// directly, whose releases then write tasks with no execution block, as before Level 3.
    var flightControlRouting: RoutingService?

    /// The `br` executable every flywheel command runs. `system` except under the Debug fixture
    /// backend.
    let flywheelTools: FlywheelToolPaths

    /// Where `swarms.json` lives, as handed to `init` — nil for every store but the app's own,
    /// for the reason `intakesRoot` gives: a test must never restore the developer's swarms.
    private let swarmsRoot: URL?

    lazy var resolvedSwarmsRoot: URL = swarmsRoot
        ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("FlightDeck-swarms-\(UUID().uuidString)", isDirectory: true)

    /// Every swarm log as decoded, shared by the ETA coordinator, calibration and a stopped swarm's
    /// actuals, so an unchanged log is decoded once.
    private(set) lazy var swarmLogCache = SwarmLogCache(store: SwarmStore(root: resolvedSwarmsRoot))

    private var swarmServiceStorage: SwarmService?
    private var swarmChangeForward: AnyCancellable?
    private var etaChangeForward: AnyCancellable?

    /// The routing/capacity conformers (L3-R/L3-U), set by the integration branch or the Debug
    /// fixture backend. Forwarded to the service whenever it changes.
    var swarmDependencies: SwarmDependencies? {
        didSet { swarmServiceStorage?.dependencies = swarmDependencies }
    }

    /// Built on first use. Its changes are forwarded as this store's, because the sidebar and
    /// header observe only the store.
    var swarmService: SwarmService {
        if let built = swarmServiceStorage { return built }
        let spawner = StoreSwarmSpawner.live(store: self)
        let service = SwarmService(
            store: SwarmStore(root: resolvedSwarmsRoot),
            backend: BrSwarmBackend(tools: flywheelTools),
            launcher: spawner, spawner: spawner, host: self, registry: routingCapabilities, clock: clock)
        useSwarmService(service)
        return service
    }

    var swarmServiceIfBuilt: SwarmService? { swarmServiceStorage }

    /// The starter every wire-driven launch uses (`swarm.start`, `swarm.options`, the reconciler's
    /// launches): the launch sheet without a window, auto sized by the intake's task set.
    func swarmWireStarter() -> SwarmWireStarter {
        SwarmWireStarter(
            service: swarmService,
            intake: { [weak self] in self?.intakeService.intake($0) },
            onLaunched: { [weak self] intake, record in self?.intakeService.noteSwarmLaunched(intake, swarm: record.id) },
            waveWidth: { [weak self] intake, tasks in self?.launchPlan(intake, only: tasks).autoCap() })
    }

    /// An intake's released tasks `only`, as the launch sheet reads them: simulated at a cap, and
    /// their auto cap, off the live task set the ETA coordinator holds or else the released plan.
    func launchPlan(_ intake: UUID, only: Set<String>) -> (eta: (Int) -> ETAResult?, autoCap: () -> Int?) {
        intakeService.launchPlan(intake, only: only, known: { [weak self] in self?.etaCoordinator.snapshots[intake]?.set })
    }

    /// The app-owned swarm supervisor: every released intake with ready work gets a swarm, live
    /// ones follow what their intake owns, parked ones wake (`SwarmReconciler`). Built and started
    /// by `startSwarmReconciler()`; until then events reach nothing. Its timers live in
    /// `reconciler.json` beside `swarms.json`.
    private(set) lazy var swarmReconciler: SwarmReconciler = {
        // The launches' starter, built on the first launch (which builds the swarm service too).
        var starter: SwarmWireStarter?
        let reconciler = SwarmReconciler(
            inputs: .init(
                intakes: { [weak self] in self?.intakeService.reconcileIntakes() ?? [] },
                graph: { [weak self] project in self?.intakeService.projectGraph(project) },
                service: { [weak self] in self?.swarmService },
                launch: { [weak self] intake, members in
                    guard let self else { return "not_ready" }
                    let start = starter ?? self.swarmWireStarter()
                    starter = start
                    // Asked again right before the swarm starts: Turn Off may have run since the pass planned it.
                    return await start.start(project: intake.project, token: UUID(), intake: intake.id, cap: nil,
                                             poolCaps: nil, requireReady: false, members: members,
                                             mayLaunch: { [weak self] in
                                                 self?.preferences?.projectSettings(intake.project).flywheelEnabled == true
                                             })
                },
                waveWidth: { [weak self] intake, tasks in self?.launchPlan(intake, only: tasks).autoCap() },
                backfill: { [weak self] project, graph in
                    guard let self else { return }
                    let service = self.intakeService
                    let mine = service.intakes.filter {
                        IntakeService.projectKey($0.projectPath) == IntakeService.projectKey(project) && $0.release != nil
                    }
                    _ = await IntakeStampWriter(runner: service.processRunner, brPath: service.brPath)
                        .backfill(mine, graph: graph, project: project)
                },
                serviceIfBuilt: { [weak self] in self?.swarmServiceIfBuilt }),
            store: ReconcilerStateStore(root: resolvedSwarmsRoot), clock: clock, now: { [weak self] in self?.now() ?? Date() })
        return reconciler
    }()
    private var swarmReconcilerStarted = false
    /// The reconciler once `startSwarmReconciler()` has run (`swarm.why` reads its plans); nil
    /// before, so a read never builds one, which would start it ticking on the store's clock.
    var swarmReconcilerIfStarted: SwarmReconciler? { swarmReconcilerStarted ? swarmReconciler : nil }

    /// Starts the reconciler: its first pass now, then every 20 s and on events. Called once by
    /// `FlightDeckApp` after Flight Control is installed; a store a test builds never starts one.
    func startSwarmReconciler() {
        guard !swarmReconcilerStarted else { return }
        swarmReconcilerStarted = true
        let reconciler = swarmReconciler
        Task { await reconciler.pass() }
    }

    /// An event the reconciler passes on (coalesced); nothing before it is started.
    private func triggerSwarmReconciler() {
        guard swarmReconcilerStarted else { return }
        swarmReconciler.trigger()
    }

    /// The real Level 3 graph (`FlightControlComposition.install`). Held here, strongly, because
    /// the swarm points at the hand-off driver weakly (`handoffDecisions`) and the store is what
    /// lives as long as the swarm does: a driver held only by the service would be gone the
    /// moment install returned. Nil in every store a test builds unless the test installs it.
    var flightControlGraph: FlightControlGraph?

    /// Installs a service — the lazy builder, tests, and the Debug fixture backend. The one place
    /// a service is wired to this store.
    func useSwarmService(_ service: SwarmService) {
        swarmServiceStorage = service
        if service.dependencies == nil { service.dependencies = swarmDependencies }
        service.reservationsLookup = { [weak self] key in
            // Another instance's locks are "unknown", not "none" (see `SwarmService.reservationsLookup`).
            guard let locks = self?.lockService, locks.isReady else { return nil }
            return locks.held(project: key)
        }
        service.onChange = { [weak self] in
            self?.noteLiveSwarms()
            self?.scheduleSwarmRefresh()
            self?.syncETAs()
            self?.triggerSwarmReconciler()
        }
        service.sendText = { [weak self] text, session in
            guard let self else { return "Flight Deck is shutting down." }
            return Self.blockerReplyError(self.submitPrompt(text, token: UUID(), to: session))
        }
        service.openSession = { [weak self] session in self?.selectSession(session) }
        service.openLaneSettings = { [weak self] in
            guard let self else { return nil }
            if let why = laneSettingsRefusal($0) { return why }
            // As the sidebar spells it: the settings pick a project by that.
            PreferencesOpener.openLaneSettings(preferences, project: openRepo(atLanes: $0)?.url.path ?? $0)
            return nil
        }
        service.transcriptURL = { [weak self] session in
            guard let name = self?.session(for: session)?.flywheelIdentity?.agentName,
                  case .path(let path)? = UsageService.shared.transcriptPointer(for: SessionRef(id: session, agentName: name))?.locator
            else { return nil }
            return URL(fileURLWithPath: path)
        }
        service.turnEvidence = { [weak self, weak service] session, since in
            self?.turnEvidence(for: session, transcript: service?.transcriptURL(session), since: since) ?? .unknown
        }
        if service.laneKeeper == nil { service.laneKeeper = laneKeeper }
        if service.ownWorktrees == nil { service.ownWorktrees = ownWorktrees }
        if service.laneCode == nil {
            service.laneCode = LaneCode(visibility: laneVisibility, swarms: { [weak service] in service?.records(forProject: $0) ?? [] })
        }
        service.laneCode?.onLate = { [weak self] in self?.triggerSwarmReconciler() }
        service.intakeTitle = { [weak self] in self?.intakeService.intake($0).map { $0.title ?? $0.intent } }
        service.isEnabled = { [weak self] in self?.preferences?.projectSettings($0).flywheelEnabled == true }
        service.isClosed = { [weak self] task, project in
            self?.intakeService.projectGraph(project)?.beads[task].map { IntakeDisplayStatus.isClosed($0.status) } ?? false
        }
        service.onWorktreeReady = { [weak self] project, worktree in self?.lockService.prepare(project: project, root: worktree) }
        liveLane = { [weak service] in service?.lane(conversation: $0, folder: $1) }
        // The hand-off spawn claims through the same backend the swarm does. Captured by value:
        // the service owns the spawner, so capturing the service here would be a retain cycle.
        if let spawner = service.spawner as? StoreSwarmSpawner, spawner.claim == nil {
            let backend = service.backend
            spawner.claim = { task, name in await backend.claim(task.id, actor: name, project: task.project) }
        }
        swarmChangeForward = service.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
            // On the next turn: `objectWillChange` fires before the change lands.
            DispatchQueue.main.async { self?.stampSessionIntakes() }
        }
        // Tabs from before session stamps (or from a swarm whose record was replaced) learn their
        // intake from the swarm records and logs, once.
        DispatchQueue.main.async { [weak self] in self?.backfillSessionIntakes() }
        // The service is lazy and usually built after the graph is installed (first launch,
        // restore, or the sidebar), so the hand-off half of the graph attaches here.
        flightControlGraph?.attach(swarm: service)
        // A restored swarm announces no change, so its ETAs start here.
        syncETAs()
        // The header chip shows the ETA: it redraws when a snapshot moves (an event, never a tick).
        // The phone's swarm card shows it too, so the swarm summaries refresh with it.
        etaChangeForward = etaCoordinator.$snapshots.dropFirst().sink { [weak self] _ in
            self?.objectWillChange.send()
            self?.scheduleSwarmRefresh()
        }
    }

    /// The git of lanes and landings, and the commits at which tasks were closed (`closes/` beside
    /// `swarms.json`, made with a project's first branch lane).
    let landingGit = LandingGit()
    private(set) lazy var laneVisibility = LaneVisibility(root: resolvedSwarmsRoot, git: landingGit, now: { [weak self] in self?.now() ?? Date() })

    /// Makes and removes the worktrees of branch lanes. Their setup commands run apart from the landings'
    /// tests, whose runs are kept by other rules.
    private lazy var laneKeeper = LaneKeeper(
        worktrees: LaneWorktree(), git: landingGit,
        settings: { [weak self] project in self?.laneReadiness(project) ?? .notSetUp },
        setup: .live(gates: GateRunner(root: resolvedSwarmsRoot.appendingPathComponent("lane-setup", isDirectory: true), limit: 3_600),
                     environment: { GateRunner.environment(base: await LandingGit.loginEnvironment(), shims: nil) }),
        laneStarted: { [weak self] in self?.laneVisibility.laneStarted(project: $0) },
        isStopped: { [weak self] in self?.preferences?.projectSettings($0).hasStoppedLanes == true },
        hasOwnWorktrees: { [weak self] in self?.ownWorktrees.holdsBack($0, self?.preferences?.projectSettings($0)) == true },
        choseBranches: { [weak self] in self?.preferences?.projectSettings($0).lanesBesideWorktrees == true },
        newSettings: { [weak self] in self?.laneReadiness($0, forNewBranch: true) ?? .notSetUp })

    /// Which projects' agents use worktrees of their own: their new intakes share main.
    private(set) lazy var ownWorktrees = OwnWorktreesWatch(now: { [weak self] in self?.now() ?? Date() })

    /// Why a project's parallel intakes cannot be set up.
    func laneSettingsRefusal(_ project: String) -> String? {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: project, isDirectory: &isFolder), isFolder.boolValue else { return "The project's folder is gone" }
        return openRepo(atLanes: project) == nil ? "The project is not open. Open it, then set it up" : nil
    }

    private func openRepo(atLanes project: String) -> Repo? {
        let key = SwarmService.key(project)
        return repos.first { SwarmService.key($0.url.path) == key }
    }

    /// Whether the project may have branch lanes, and with which settings. Read each time: `lanes.json` is in
    /// the repository, so a pull can change it.
    ///
    /// While the project keeps a lane, whose landing runs the commands, an approval for the lanes that exist is
    /// enough (`ProjectSettings.laneCommandsFinishing`). It is none `forNewBranch`.
    func laneReadiness(_ project: String, forNewBranch: Bool = false) -> LaneReadiness {
        let settings = preferences?.projectSettings(project)
        let file = LaneSettingsStore().load(project: URL(fileURLWithPath: project, isDirectory: true))
        let readiness = LaneReadiness.of(file, approved: settings?.laneCommandsApproved)
        guard !forNewBranch, case .needsApproval = readiness, let finishing = settings?.laneCommandsFinishing,
              swarmServiceStorage?.keepsLane(project: project) == true else { return readiness }
        return LaneReadiness.of(file, approved: finishing)
    }

    /// Flight Control's live ETAs and wave trigger (spec §8.1), synced from the swarm's changes.
    /// Every closure resolves through `self` at call time, and the coordinator asks only about
    /// intake swarms, so a Mac that never runs one never builds `intakeService` for it.
    private(set) lazy var etaCoordinator: ETACoordinator = {
        // The triage graph a released intake's tasks were written against, read once per intake.
        // A read that found none is not kept: the next ask reads again.
        var graphs: [UUID: GraphSnapshot] = [:]
        let triageGraph: (UUID) -> GraphSnapshot? = { [weak self] id in
            if let cached = graphs[id] { return cached }
            let graph = self?.intakeService.triageGraph(id)
            graphs[id] = graph
            return graph
        }
        return ETACoordinator(deps: ETACoordinator.Deps(
            intake: { [weak self] id in self?.intakeService.intake(id) },
            taskSet: { [weak self] id, live in self?.intakeService.releasedTaskSet(id, graph: triageGraph(id), live: live) },
            watchIDs: { [weak self] id in self?.intakeService.releasedWatchIDs(id, graph: triageGraph(id)) ?? [] },
            watcher: { [weak self] project, ids in self?.intakeService.releasedTaskWatcher(project: project, ids: ids) },
            logs: { [weak self] ids in self?.swarmLogCache.logs(ids) ?? [] },
            reestimate: { [weak self] request, onStart, isOpen in
                guard let self, let service = self.swarmServiceStorage else { return .deferred("no swarm") }
                // The run's log lines go to the intake's current swarm.
                let swarms = service.store
                return await self.intakeService.reestimate(request.intake, wave: request.wave, label: request.label,
                                                           set: request.set, actuals: request.actuals, now: self.now(),
                                                           backend: service.backend, onStart: onStart, isOpen: isOpen,
                                                           log: { swarms.append($0, swarm: request.swarm) })
            },
            markReestimated: { [weak self] id, waves in self?.intakeService.markReestimated(id, waves: waves) },
            noteApplied: { [weak self] id, label in self?.intakeService.noteReestimateApplied(id, wave: label) },
            etaScale: { [weak self] id, _ in self?.intakeService.estimateScale(id) ?? .identity },
            now: { [weak self] in self?.now() ?? Date() }))
    }()

    private func syncETAs() {
        guard let service = swarmServiceStorage else { return }
        // Before the ETAs: a swarm that ran an intake's tasks without being told is that intake's now.
        intakeService.linkSwarms(service.allRecords.map(\.id))
        etaCoordinator.sync(records: service.allRecords)
    }

    /// What a blocked task card says when its reply did not go; nil when it went or was queued.
    static func blockerReplyError(_ dispatch: PromptDispatch) -> String? {
        switch dispatch {
        case .sent, .queued, .duplicate: nil
        case .rejected(.empty): "There is nothing to send."
        case .rejected(.tooLong): "The reply is longer than \(PromptText.maxCharacters) characters. Shorten it."
        case .rejected(.controlCharacters): "The reply has control characters in it."
        case .unknownSession: "The agent's tab is closed."
        case .unsupportedAgent: "Flight Deck can't type into this agent's tab."
        case .notRunning: "The agent's tab isn't running. Open it, then send again."
        }
    }

    /// A swarm on disk goes on at launch, so the service is built
    /// now when there is something to restore — and not otherwise, so a Mac that never ran a
    /// swarm never builds one.
    func restoreSwarmsIfPresent() {
        func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: resolvedSwarmsRoot.appendingPathComponent(path).path) }
        let hasSwarms = exists("swarms.json")
        // Its agents went on editing while the app was down: their next edits must find the locks ready.
        if hasSwarms {
            for record in swarmService.allRecords where record.state != .stopped {
                lockService.prepare(project: record.project, root: record.hasWorktree ? record.checkout : nil)
            }
        }
        // What a crash left is put right, swarms or not.
        if hasSwarms || exists("locks/" + LiveCheckouts.fileName) { lockService.liveProjects = liveSwarmProjects }
    }

    /// Tab → the branch lane it works in, as the swarms were saved. Only of lanes that were not removed.
    private func savedLanes() -> [UUID: LaneRef] {
        guard FileManager.default.fileExists(atPath: resolvedSwarmsRoot.appendingPathComponent("swarms.json").path) else { return [:] }
        var lanes: [UUID: LaneRef] = [:]
        var records = SwarmStore(root: resolvedSwarmsRoot).load()
        SwarmService.numberLanes(&records)
        for record in records where record.isLaneMade {
            for agent in record.agents { lanes[agent.session] = record.laneRef }
        }
        return lanes
    }

    /// Where an agent of a live swarm holds a task.
    private var liveSwarmProjects: Set<String> {
        let live = (swarmServiceIfBuilt?.allRecords ?? []).filter { $0.state != .stopped && $0.agents.contains { $0.task != nil } }
        return Set(live.map(\.project))
    }

    /// Keeps the commit check told where it may refuse while the app is away (`LiveCheckouts`).
    private func noteLiveSwarms() {
        let live = liveSwarmProjects
        guard lockServiceBuilt || !live.isEmpty else { return }
        if !lockServiceBuilt || lockService.liveProjects != live { lockService.liveProjects = live }
    }

    /// Flight Control's file locks, kept beside `swarms.json`. Built by the first thing that asks:
    /// a swarm on disk at launch, a swarm's new tab, a `flightdeck lock` request.
    private(set) lazy var lockService: LockService = {
        lockServiceBuilt = true
        return LockService(
            inputs: .init(
                managed: { [weak self] in self?.lockClaim($0) ?? self?.swarmServiceIfBuilt?.formerAgent($0) },
                tab: { [weak self] in self?.lockTab($0) },
                working: { [weak self] in self?.isAgentWorking($0) ?? false },
                isEnabled: { [weak self] in self?.preferences?.projectSettings($0).flywheelEnabled == true },
                lanes: { [weak self] in self?.swarmServiceIfBuilt?.lanes(project: $0) ?? [] },
                // No swarm service, nothing to ask: not known, so the lock stays.
                taskClosed: { [weak self] task, project in
                    await self?.swarmServiceIfBuilt?.backend.status(task, project: URL(fileURLWithPath: project, isDirectory: true))
                        .map { $0.status == "closed" }
                },
                // The agent's row shows Contested.
                denied: { [weak self] session, block in self?.swarmServiceIfBuilt?.recordSignals([.guardBlock(block)], session: session) },
                isLanding: { [weak self] in self?.flightControlGraph?.landings?.service.usesStack($0) ?? false },
                halfLanding: { [weak self] in self?.flightControlGraph?.landings?.service.halfLanding($0) ?? [] }),
            store: LockStore(root: resolvedSwarmsRoot), git: CheckoutGit(), clock: clock,
            now: { [weak self] in self?.now() ?? Date() })
    }()
    private var lockServiceBuilt = false
    private func saveLocks() { if lockServiceBuilt { lockService.saveNow() } }

    /// A tab that holds a swarm's task: the only kind that takes edit locks. A live swarm's agent that has
    /// none can be refused too (`formerAgent`).
    private func lockClaim(_ id: UUID) -> LockService.Managed? {
        guard let (record, agent) = swarmServiceIfBuilt?.agentRecord(id), record.state != .stopped, let task = agent.task else { return nil }
        return .init(holder: LockHolder(session: id, agentName: agent.agentName, task: task, lane: record.lockLane),
                     project: record.project, root: record.checkout)
    }

    private func lockTab(_ id: UUID) -> (name: String, project: String)? {
        guard let at = locate(id) else { return nil }
        let session = repos[at.repo].sessions[at.session]
        return (session.flywheelIdentity?.agentName ?? session.title, session.flywheelIdentity?.project ?? repos[at.repo].url.path)
    }

    /// Whether each swarm agent's process has ended, for its lease (`SwarmHost.agentProcessEnded`).
    private(set) lazy var agentProcessWatch = AgentProcessWatch(
        sources: .live(daemon: daemon, control: daemonControl, inspector: processInspector, cache: agentArgvCache),
        tab: { [weak self] id in
            guard let self, let session = self.session(for: id), !self.sleepController.asleep.contains(id),
                  self.moving[id] == nil else { return nil }
            return .init(agent: session.agent, adopted: self.attachedToLiveDaemon[id] == true)
        },
        now: { [weak self] in self?.now() ?? Date() })

    /// Tells a tab something from Flight Deck itself (`PeerMessagingService.notify`), and says
    /// whether the agent has it. Set by `FleetService` when it makes the peer service; nil before
    /// then, and in a build with no peer helper.
    var appNotice: ((UUID, String) async -> Bool)?

    /// Owns every project's intakes (triage, review, release). Lazy for the same reason as
    /// `observeService`, and one more: its init reads and writes its root, so a host that
    /// never touches intakes never creates that directory. The root is `resolvedIntakesRoot`.
    ///
    /// Both closures resolve through `self` at call time, and against the SAME
    /// `session(project:agentName:)` lookup the flywheel notifier routes with, so "has a
    /// session" (delivery planning) and "inject into it" can never disagree about a holder.
    ///
    /// The service's changes are forwarded as this store's: `ProjectHeaderRow`
    /// reads the service THROUGH the store and observes only the store, so
    /// without the forward an intake that stopped needing the human left its project's
    /// orange badge lit until something unrelated republished the store.
    ///
    /// Planning rounds tick on the same shared `clock` as every other poller, and run under a
    /// real `IntakeRunnerController` sharing this store's `daemon`/`daemonControl` — so a
    /// runner's socket lives in the directory `SessionDaemon` already manages, and a fake-daemon
    /// test's control is the one the runner is probed through too.
    private(set) lazy var intakeService: IntakeService = {
        let root = resolvedIntakesRoot
        // One resolver for the runner's starts and triage's turns, leasing from the ledger every
        // Level 3 lease uses (unify brief R9). No preferences (a bare test store): no resolver,
        // and planning runs on built-in homes.
        // The resolver tabs use, so a planning seat and a tab in one project bill alike and a
        // pool's leases sit in one ledger.
        let accounts: AccountResolving? = accountResolver
        let runner = IntakeRunnerController(daemon: daemon, control: daemonControl,
                                            spawner: FdAbducoRunnerSpawner(), intakesRoot: root, accounts: accounts,
                                            runnerSecret: controlSecret)
        // The intake's ask threads (spec §5): the same detached mechanism and the same runner
        // token, on its own `threads-<uuid>.sock`. It resolves no accounts (`RunnerKind`).
        var threadRunner: IntakeRunnerController? = IntakeRunnerController(daemon: daemon, control: daemonControl,
                                                  spawner: FdAbducoRunnerSpawner(), intakesRoot: root,
                                                  runnerSecret: controlSecret, kind: .threads)
        #if DEBUG
        // The ask-thread UI fixture: a turn would run a real agent on the UI-test Mac.
        if PlanningUIFixture.active?.intakesRoot.standardizedFileURL == root.standardizedFileURL,
           PlanningUIFixture.active?.startsThreadRunner == false { threadRunner = nil }
        #endif
        let service = IntakeService(
            store: IntakeStore(root: root),
            clock: clock,
            runner: runner,
            threadRunner: threadRunner,
            inject: { [weak self] project, agent, text, token in
                guard let self, let session = self.session(project: project, agentName: agent) else { return false }
                return await self.typeAppPrompt(text, token: token, to: session.id)
            },
            hasSession: { [weak self] project, agent in
                self?.session(project: project, agentName: agent) != nil
            })
        service.notice = { [weak self] project, agent, text in
            guard let self, let appNotice = self.appNotice,
                  let session = self.session(project: project, agentName: agent) else { return false }
            return await appNotice(session.id, text)
        }
        service.releaseTaskLocks = { [weak self] project, task in
            self?.lockService.releaseAll(task: task, project: project, reason: "task \(task) was taken back")
        }
        // Resolved at each release, not captured now: this service is built lazily — often
        // before `FlightDeckApp` attaches routing — and must still see it.
        service.encodeRouting = { [weak self] in self?.flightControlRouting }
        // Released tasks get agents at once: the reconciler passes now and gives the intake a swarm.
        service.onReleased = { [weak self] _ in self?.triggerSwarmReconciler() }
        service.onExecutionChanged = { [weak self] in self?.triggerSwarmReconciler() }
        service.isFlightControlOn = { [weak self] path in self?.preferences?.projectSettings(path).flywheelEnabled == true }
        // The phone's live released tasks read the swarm's blocks and answer them (`phoneBlockerReply`).
        // Resolved at each call, like `encodeRouting`: the swarm is lazy too, and wiring these from
        // `useSwarmService` instead would build this service on every Mac that runs a swarm.
        service.phoneBlockers = { [weak self] project in self?.swarmServiceIfBuilt?.blockers(project: project) ?? [:] }
        service.etaSnapshot = { [weak self] id in self?.etaCoordinator.snapshots[id] }
        // Each intake reads its own swarm, as the reconciler's last pass saw it, and the project's
        // unmet needs; nothing before the reconciler starts or while no swarm service is built.
        service.swarmView = { [weak self] id in self?.swarmReconcilerIfStarted?.view(intake: id) }
        service.landing = { [weak self] in self?.swarmServiceIfBuilt?.landing(project: $0, intake: $1) }
        service.needTasks = { [weak self] project in
            (self?.swarmServiceIfBuilt?.needBlockers(forProject: project).values).map { Set($0.joined()) } ?? []
        }
        service.laneProjects = { [weak self] in self?.swarmServiceIfBuilt?.laneProjects ?? [] }
        service.phoneSendBlockerReply = { [weak self] text, session in
            SwarmService.sendBlockerReply(text, to: session, via: self?.swarmServiceIfBuilt, missing: "No swarm is running on this Mac.")
        }
        service.accountResolver = accounts
        // Each swarm's log lives in the swarm store, decoded again only once its file moves.
        service.swarmLogs = { [weak self] ids in self?.swarmLogCache.logs(ids) ?? [] }
        service.cachedSwarmActuals = { [weak self] ids in self?.swarmLogCache.actuals(ids) ?? TaskActuals() }
        // Each intake's title is written by a model (`IntakeService.titleHeadless`); only the app
        // names a state directory, so a store a test builds spawns no agent for it.
        if intakesRoot != nil { service.titleHeadless = SystemHeadlessRunner() }
        // The model menus' lists, read from each CLI and kept in the state directory. Only the app
        // names a state directory, so a store a test builds spawns no CLI to list models.
        if intakesRoot != nil, let preferences {
            let lists = ModelListStore.forIntakes(root: root)
            service.modelRefresher = ModelListRefresher(store: lists)
            // The app's own turns on a seat's choice (re-estimates) resolve Auto from the same lists.
            AutoModel.use(lists)
            service.modelListTargets = { [weak preferences] in preferences.map(ModelListTargets.init) ?? ModelListTargets() }
            service.loadCachedModelLists()
        }
        // A need's probe runs under each account that could be leased for the tasks it blocks.
        if let preferences {
            service.needProbeSetup = { [weak preferences] in
                guard let preferences else { return NeedProbeSetup() }
                return NeedProbeSetup(pools: preferences.effectivePools, accounts: preferences.preferences.accounts,
                                      environment: { preferences.sessionEnvironment(for: $0) })
            }
        }
        // Every member of a planning pool over its hard limit: the same banner a tab posts
        // (`fileLease`), keyed by the intake so a second start replaces rather than stacks it.
        let postNotice: (UUID, String, AccountNotice) -> Void = { [weak self] id, project, notice in
            self?.notifier?.notify(sessionID: id, title: notice.title,
                                   subtitle: "Planning · \(URL(fileURLWithPath: project).lastPathComponent)",
                                   body: notice.body)
        }
        runner.onAccountNotice = postNotice
        service.onAccountNotice = postNotice
        intakeChangeForward = service.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        // Straight to the summary refresh, never through `objectWillChange`: a seat settling
        // must not redraw every view of the store (see `SeatFeed`), only reach the phone.
        service.seats.onSettled = { [weak self] in self?.intakeSeatsSettled() }
        return service
    }()
    private var intakeChangeForward: AnyCancellable?

    /// The capability index (Flight Control L3-I), built and scheduled by `FlightDeckApp.makeStore`
    /// right after this store. Nil in every store a test builds, so no test can start a refresh
    /// that spends tokens.
    var capabilityIndexService: CapabilityIndexService?

    /// The shared poll clock, for services built after the store (the capability index's weekly
    /// check). A second `WatchClock` would be a second wakeup source — the thing it exists to avoid.
    var watchClock: WatchClock { clock }

    /// Built by `FlightDeckApp` immediately after this store, wrapping the SAME
    /// `Notifying` instance `notifier` (below) wraps for ordinary session notifications
    /// — see that factory's comment for why no second `Notifying` is constructed. `nil`
    /// until then, and nil forever in a `SessionStore` built directly by a test.
    var flywheelNotifier: FlywheelNotifier?

    /// Every agent's Level 3 capabilities, keyed by harness. Lazily the standard set; settable so
    /// a test can register a fake harness and the integration branch can swap in real conformers.
    lazy var routingCapabilities: RoutingCapabilityRegistry = {
        let registry = RoutingCapabilityRegistry.standard()
        registry.attachCommandSink(self)
        return registry
    }()

    /// Guards the lazy notification-authorization request `startObserving(project:)`
    /// makes: the underlying `Notifying.requestAuthorization()` should fire once, the
    /// first time ANY project turns Observe on, not unconditionally at launch — a user
    /// who has never opted into flywheel for any project should never see the system
    /// permission prompt just for launching the app.
    ///
    /// This is one of three overlapping auth-request gates in the flywheel path — the
    /// others are `FlywheelNotifier`'s own `didRequestAuthorization` (guards the
    /// notifier's `evaluate` entry point) and the enable flow itself. That's intentional
    /// belt-and-suspenders, not redundancy to clean up: each gate guards a different
    /// entry point into the same underlying request, and `UNUserNotificationCenter`
    /// authorization is idempotent, so a double-request across gates is harmless.
    private var hasRequestedFlywheelAuth = false

    /// Owns the idle-session sleep/wake bookkeeping. Constructed lazily so its closures can
    /// capture `self` after `init` has finished assigning every property they read
    /// (`daemonControl`, `processInspector`, `statuses`, …).
    ///
    /// Registered on `clock` from the production convenience init, alongside `wakeIfAsleep(_:)`
    /// — the seam `injector(for:)` and `TerminalPane.updateNSView` both call before touching a
    /// session's surface — so a build that can put a session to sleep always has a way to wake
    /// it back up.
    private(set) lazy var sleepController = SessionSleepController(
        // Read once, here at construction — a threshold changed in Preferences applies on the
        // next launch, not live. `sleepEnabled` below is the live half of this preference.
        policy: SleepPolicy(idleThreshold: TimeInterval(preferences?.sleepIdleThresholdSeconds ?? 600)),
        daemonControl: daemonControl,
        inspector: processInspector,
        resolver: PosixAgentGroupResolver(),
        inputs: SleepInputs(
            candidates: { [weak self] in self?.repos.flatMap(\.sessions).map(\.id) ?? [] },
            activity: { [weak self] in self?.statuses[$0]?.activity },
            selectedID: { [weak self] in self?.selectedSessionID },
            reportsBackgroundWork: { [weak self] in self?.backgroundWorkSessions.contains($0) ?? false },
            // Not through `self`: this runs on `probeQueue`, off main.
            daemonPID: { [daemonControl = self.daemonControl] in daemonControl.daemonPID($0) }
        ),
        tearDownSurface: { [weak self] in self?.tearDownSurface(for: $0) },
        // Mirrors `respawnSurface`'s post-attach size report: `makeAttachSurface` forks a
        // fresh attach-client surface here too, so without this it would start on libghostty's
        // 800x600 placeholder just like an unreported respawn would. This matters most for a
        // session woken while NOT the selected tab (e.g. a background/programmatic injection);
        // the selected-tab wake path (`TerminalPane.updateNSView`) also reports its own size via
        // `activateTerminalSize` right after `wakeIfAsleep`, but `report(_:to:)` dedupes a
        // repeat of an unchanged size for free, so the two routes never fight.
        rebuildSurface: { [weak self] id in
            guard let self, self.makeAttachSurface(id: id) != nil else { return }
            self.report(self.terminalSize, to: id)
            self.provider?.tick()
        },
        // Before the surface goes: the composer is read off it, and the lease given back.
        onFreeze: { [weak self] in self?.agentFroze($0) },
        // Read every tick, unlike the threshold above: flipping the Off switch in Preferences
        // must take effect immediately, not on the next launch.
        sleepEnabled: { [weak self] in self?.preferences?.idleSleepEnabled ?? true },
        // The pidfile read and process-tree walk at most every 5s rather than every 500ms
        // tick — see `SessionSleepController.evaluationInterval`.
        evaluationInterval: 5,
        probeQueue: sleepProbeQueue,
        now: { Date() }
    )

    /// Where `sleepController` runs its pidfile reads and process walks — see
    /// `SessionSleepController.probeQueue`. Settable so a test can freeze a tab within one
    /// `tick()`; read once, when the controller is built.
    var sleepProbeQueue: DispatchQueue? = SessionStore.processProbeQueue

    /// Test seam. Production sets this from the convenience init.
    var notifier: Notifying?

    /// Where plan gates come from. Nil by default, like `notifier` and `replicator`: most
    /// tests build a store with no phone-facing services attached. Assigned once by
    /// `FleetService.init`, then driven by `applyRegistry`'s existing tick — see
    /// `pollPlanGates()`. Not `private`: `FleetService` reads it to thread the same instance
    /// into every `FleetProjection` call site, so the oracle snapshot and the event-fold
    /// mirror never disagree about a gate.
    var planGates: PlanGateService?

    /// Guided mode's own gate, which needs no hook in the agent. Nil by default, like `planGates`,
    /// and assigned once by `FleetService.init`: its seams need the two services that read a tab's
    /// transcript.
    var guideGate: GuideGate?

    /// What each session's gate looked like last time `pollPlanGates()` ran, so
    /// `deliverPlanGateNotifications` can tell a re-poll of the same gate from a closed one or
    /// a revised one — the same job `statuses` does for `commitStatuses`, but plan gates never
    /// touch `statuses` (that is the defect this feature exists to fix), so they need their
    /// own remembered "before."
    private var previousPlanGates: [UUID: WirePlanGate] = [:]

    /// Where fleet changes are reported for replication to paired devices. Optional and nil
    /// by default, exactly like `notifier`: nearly every test builds a store with no client
    /// attached and must not be made to care.
    ///
    /// **If you add a mutation to `repos`, `statuses` or `unreadIdle`, it must `emit` its
    /// event.** Forgetting leaves every connected phone silently wrong until it reconnects —
    /// nothing crashes and no existing test fails. `FleetReplicator`'s DEBUG drift check is
    /// what turns that omission into a failure; see
    /// docs/superpowers/specs/2026-08-18-fleet-state-encapsulation-design.md for the
    /// structural fix that will eventually make it unwriteable.
    var replicator: (any FleetRecording)?

    private func emit(_ events: [FleetEvent]) {
        guard let replicator, !events.isEmpty else { return }
        replicator.record(events)
    }

    private func emit(_ events: FleetEvent...) { emit(events) }

    /// The swarm summaries last RECORDED on the fleet wire, per project — the `intakeSummaries`
    /// rule: `FleetProjection` reads this cache, never the service, so a swarm change that reached
    /// the projection without an event cannot exist. Each project's live swarms, oldest first.
    private(set) var swarmSummaries: [Repo.ID: [WireSwarm]] = [:]
    /// The project line (`SwarmAnnotations.projectSummary`) last recorded with each list: the summary
    /// `SwarmWireProjection.legacy` puts on an older phone's `project.swarm`.
    private(set) var swarmProjectSummaries: [Repo.ID: String] = [:]
    private var swarmSummariesStarted = false
    private var swarmRefreshScheduled = false

    /// An older phone's `project.swarm`, as recorded: the list summed under its recorded line.
    func legacySwarm(_ repo: Repo.ID) -> WireSwarm? {
        SwarmWireProjection.legacy(swarmSummaries[repo] ?? [], summary: swarmProjectSummaries[repo] ?? "")
    }

    func refreshSwarmSummaries() {
        var next: [Repo.ID: [WireSwarm]] = [:]
        var lines: [Repo.ID: String] = [:]
        for repo in repos {
            guard let service = swarmServiceStorage else { next[repo.id] = []; continue }
            var wired: [WireSwarm] = []
            var headers: [(record: SwarmRecord, header: SwarmHeaderSummary)] = []
            for record in service.liveRecords(forProject: repo.url.path) {
                guard let wire = SwarmWireProjection.wire(record, service: service, eta: { self.etaCoordinator.snapshots[$0] }),
                      let header = service.summary(swarm: record.id) else { continue }
                wired.append(wire)
                headers.append((record, header))
            }
            next[repo.id] = wired
            lines[repo.id] = SwarmAnnotations.projectSummary(headers)
        }
        var legacy: [Repo.ID: WireSwarm?] = [:]
        for (id, list) in next { legacy[id] = SwarmWireProjection.legacy(list, summary: lines[id] ?? "") }
        var events = SwarmWireProjection.changes(from: swarmSummaries, to: next, legacy: legacy)
        // Several swarms whose caps moved and nothing else: the list is unchanged, but the summed
        // line an older phone shows is not.
        for id in next.keys.sorted(by: { $0.uuidString < $1.uuidString }) where next[id] == (swarmSummaries[id] ?? []) {
            let after = legacy[id] ?? nil
            if after != legacySwarm(id) { events.append(.projectSwarm(project: id, swarm: after)) }
        }
        swarmSummaries = next
        swarmProjectSummaries = lines
        emit(events)
    }

    /// Called by `FleetService` after it installs the replicator, beside `startIntakeSummaries`.
    func startSwarmSummaries() {
        swarmSummariesStarted = true
        refreshSwarmSummaries()
    }

    /// Coalesces a burst of swarm changes into one refresh on the next main-queue turn.
    private func scheduleSwarmRefresh() {
        guard swarmSummariesStarted, !swarmRefreshScheduled else { return }
        swarmRefreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.swarmRefreshScheduled = false
            self?.refreshSwarmSummaries()
        }
    }

    /// The Flight Control summaries last RECORDED on the fleet wire, per project — nil when
    /// Flight Control is off there, and an absent key means the same. `FleetProjection` reads
    /// this, never `IntakeService` directly: the projection is the replicator's drift oracle,
    /// and an intake change (or the Flight Control toggle, which lives in preferences) that
    /// reached it without an event would trip the drift assertion. Written ONLY by
    /// `refreshIntakeSummaries()`, in the same call that records the event, so the two cannot
    /// disagree. Plain, not `@Published`: recording must not re-trigger the refresh that caused it.
    private(set) var intakeSummaries: [Repo.ID: [WireIntakeSummary]?] = [:]
    private var intakeRefreshScheduled = false
    private var intakeRefreshForward: AnyCancellable?

    /// Replaces every session's cloud summary with `next` (a session absent from it has none)
    /// and records one `sessionCloudChanged` per session whose summary differs at all. The
    /// caller (`SessionCloudMonitor`) decides when a summary is worth re-sending; this only
    /// keeps the cache and the wire in step. Sessions this store does not hold are dropped:
    /// an event for an unknown tab would fold into nothing on the mirror.
    func recordSessionClouds(_ next: [UUID: WireSessionCloud]) {
        let known = Set(repos.flatMap { $0.sessions.map(\.id) })
        let filtered = next.filter { known.contains($0.key) }
        guard filtered != sessionClouds else { return }
        let ids = Set(filtered.keys).union(sessionClouds.keys).sorted { $0.uuidString < $1.uuidString }
        let events: [FleetEvent] = ids.compactMap { id in
            filtered[id] == sessionClouds[id] ? nil : .sessionCloudChanged(id: id, cloud: filtered[id])
        }
        sessionClouds = filtered
        emit(events)
    }

    /// Recomputes every project's summaries and records the difference. A project with Flight
    /// Control off never touches `intakeService`, so a Mac that never enabled it never builds
    /// the service here.
    func refreshIntakeSummaries() {
        var next: [Repo.ID: [WireIntakeSummary]?] = [:]
        for repo in repos {
            guard preferences?.projectSettings(repo.url.path).flywheelEnabled == true else {
                next[repo.id] = .some(nil); continue
            }
            let intakes = intakeService.intakes(forProject: repo.url.path)
            // The tabs each intake's stamp groups under it, so the phone groups what the sidebar does.
            var stamped: [UUID: [UUID]] = [:]
            for session in repo.sessions { if let intake = session.intake { stamped[intake, default: []].append(session.id) } }
            next[repo.id] = IntakeSummaryProjection.summaries(for: intakes, service: intakeService).map {
                var summary = $0
                summary.sessions = stamped[$0.id]
                return summary
            }
        }
        let events = IntakeSummaryProjection.changes(from: intakeSummaries, to: next)
        intakeSummaries = next
        emit(events)
    }

    /// Called once by `FleetService` after it installs the replicator. Coalesces every store
    /// change (the store already forwards `IntakeService` and preferences into
    /// `objectWillChange`) into one refresh on the NEXT main-queue turn — `objectWillChange`
    /// fires before the change lands.
    ///
    /// Seat files (`run.json`/`result.json`) arrive through `intakeSeatsSettled`, wired where
    /// `intakeService` is built rather than here: this first refresh only builds the service
    /// when some project has Flight Control on, and wiring it here would force every store to.
    func startIntakeSummaries() {
        refreshIntakeSummaries()
        intakeRefreshForward = objectWillChange.sink { [weak self] _ in self?.scheduleIntakeRefresh() }
    }

    /// A seat started or finished (`SeatFeed.onSettled`). Only once `startIntakeSummaries` has
    /// run — before that nothing is on the wire to keep current.
    private func intakeSeatsSettled() {
        guard intakeRefreshForward != nil else { return }
        scheduleIntakeRefresh()
    }

    private func scheduleIntakeRefresh() {
        guard !intakeRefreshScheduled else { return }
        intakeRefreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.intakeRefreshScheduled = false
            self.refreshIntakeSummaries()
        }
    }

    /// The only writer of `unreadIdle`.
    ///
    /// Not style. There were seven `insert`/`remove` sites — a selection `didSet`, restore,
    /// `markUnread`, `closeSession`, `applyReadState`, app activation, and a test seam — and
    /// each one having to remember an event is the omission this whole mechanism is trying
    /// to make impossible. Returning early on an unchanged flag also keeps a client from
    /// receiving an event per poll for a session that has been unread for an hour.
    @discardableResult
    private func setUnread(_ id: UUID, _ isUnread: Bool) -> Bool {
        let changed = isUnread
            ? unreadIdle.insert(id).inserted
            : unreadIdle.remove(id) != nil
        guard changed else { return false }
        emit(.unreadChanged(id: id, isUnread: isUnread))
        return true
    }

    /// The only writer of `apiErrors`, for `setUnread`'s reasons: the mutation and its event must
    /// not be separable, or a connected phone goes silently wrong until it reconnects. The
    /// unchanged guard also keeps a client from receiving an event per poll for a dead session.
    @discardableResult
    private func setAPIError(_ id: UUID, _ error: SessionAPIError?) -> Bool {
        guard apiErrors[id] != error else { return false }
        apiErrors[id] = error
        emit(.apiErrorChanged(id: id, error: error))
        return true
    }

    /// The wire form of a session as it stands right now.
    private func wire(_ session: Session) -> WireSession {
        FleetProjection.project(
            session, status: statuses[session.id], unread: unreadIdle,
            hasBackgroundWork: backgroundWorkSessions.contains(session.id),
            openPromptCall: openPromptCalls[session.id],
            apiError: apiErrors[session.id],
            planGates: planGates,
            subagents: FleetProjection.subagentModel(
                of: session, trees: subagentTrees, status: statuses[session.id]),
            openPromptAgent: openPromptAgents[session.id],
            openPrompt: openPromptOffers[session.id],
            moving: moving[session.id]
        )
    }

    /// How a refused session creation reaches the user. Defaulted rather than injected
    /// because every caller wants the same alert, and overridable so no test ever puts a
    /// panel on screen. See `AgentLaunchFailureReporting`.
    var launchFailureReporter: AgentLaunchFailureReporting = NSAlertAgentLaunchFailureReporter()

    /// Whether a terminal can be created *right now*. A precondition, deliberately: creating
    /// and then discovering the failure is what produced tabs that looked real on the sidebar
    /// and on the phone while being permanently inert.
    ///
    /// **Gated on having a provider, and that is load-bearing, not a convenience.** The
    /// drawable is a requirement of *libghostty*, which is only involved when a provider
    /// exists. Nearly every fixture in the suite builds a store with `provider: nil`, and those
    /// fixtures create sessions and assert on them; without this clause a suite run that
    /// happened to start while the display was asleep would refuse every one of them and fail
    /// wholesale — the same shape of self-inflicted breakage that the `Session?` return type
    /// caused in the superseded plan, arriving by a different route.
    var canCreateTerminal: Bool { provider == nil || display.isDrawable }

    /// Whether the wake should be attempted, for callers where it would be wrong.
    enum DisplayWakePolicy { case wakeIfNeeded, never }

    /// How long to block waiting for a woken display. 1.5s is more than four times the
    /// slowest wake measured on this hardware (0.342s); past that the display is not coming
    /// (clamshell, none attached) and blocking the main actor further buys nothing.
    static let wakeTimeout: TimeInterval = 1.5

    /// `canCreateTerminal`, but allowed to *make* it true.
    ///
    /// The four creation paths call this instead of reading `canCreateTerminal` directly, and
    /// so does `restore()` — once, before it rebuilds the deck, ignoring the answer because it
    /// restores every tab either way — so the wake happens in exactly one place. `canCreateTerminal` itself stays a pure query —
    /// it is read in contexts that must not light up a screen, and a property getter with a
    /// 350ms side effect would be a trap.
    ///
    /// **Blocking is deliberate.** Three of the four callers are synchronous and widely used;
    /// `newSession(in:)`'s own comment records that changing its shape broke 340 tests. The
    /// block only ever happens where the code currently fails outright, and only while the
    /// display is asleep — which is to say, while nobody is looking at this Mac.
    func ensureTerminalCreatable(_ policy: DisplayWakePolicy = .wakeIfNeeded) -> Bool {
        if canCreateTerminal { lastFailedWake = nil; return true }
        // Reaching here means `provider != nil` (see `canCreateTerminal`), so the waker is
        // only ever consulted on a path that genuinely needs libghostty.
        guard policy == .wakeIfNeeded else { return false }
        if let last = lastFailedWake, now().timeIntervalSince(last) < Self.wakeRetryCooldown {
            return false
        }
        let woken = displayWaker.wakeAndWaitForDrawable(timeout: Self.wakeTimeout)
        lastFailedWake = woken ? nil : now()
        return woken
    }

    /// `ensureTerminalCreatable`, for a caller that can afford to await instead of blocking.
    /// Every caller that can await should: see `DisplayWaker` for why blocking fails. Behaviour is identical in every other
    /// respect, including the `provider == nil` short-circuit inherited from `canCreateTerminal`.
    func awaitTerminalCreatable(_ policy: DisplayWakePolicy = .wakeIfNeeded) async -> Bool {
        if canCreateTerminal { lastFailedWake = nil; return true }
        guard policy == .wakeIfNeeded else { return false }
        if let last = lastFailedWake, now().timeIntervalSince(last) < Self.wakeRetryCooldown {
            return false
        }
        let woken = await displayWaker.wakeAndWaitForDrawable(timeout: Self.wakeTimeout)
        lastFailedWake = woken ? nil : now()
        return woken
    }

    /// Whether this tab's terminal actually forked a shell.
    ///
    /// **Not `surfaces[id] != nil`.** `makeSurfaceView` returns a non-optional and its init is
    /// non-failable, so a surface always exists — including for a tab that is inert because the
    /// display was asleep when it was born. The registry is what knows a child was forked, and
    /// it discriminates every observed case correctly.
    func hasShellProcess(for id: UUID) -> Bool { processRegistry.process(for: id) != nil }

    /// The outcome of trying to give an existing tab a working terminal. Distinguished rather
    /// than boolean because each sends the reader somewhere different, and plan 2 maps them
    /// onto HTTP statuses.
    enum RespawnOutcome: Equatable {
        case respawned, alreadyRunning, displayAsleep, unknownSession, failed
    }

    /// Builds (or rebuilds) an attached `SurfaceView` for an existing session: resolves the
    /// adapter/shell, asks `LaunchPlan` whether to attach the live daemon or cold-create, and
    /// records the result. Used both by `respawnSurface` (an inert tab getting its first real
    /// terminal) and by the sleep controller's wake path — a SIGSTOP'd agent's daemon is still
    /// `daemonControl.isLive`, so `LaunchPlan.decide` returns `.attach` and the daemon's ring
    /// replay restores the screen. On success this also sets `surfaces[id]`.
    ///
    /// `typed` replaces the adapter's launch command for a cold create: a smart-sleep rollover
    /// (`rollOver`) relaunches an EXISTING conversation, which is the resume command, not the
    /// launch command (claude's names a NEW session id, and would fail on one that exists).
    @discardableResult
    func makeAttachSurface(id: UUID, typed override: String? = nil) -> Ghostty.SurfaceView? {
        guard let at = locate(id) else { return nil }
        let live = daemonControl.isLive(id)
        // Every way to start a lane's agent again that is not a restore or a reopen: an account
        // switch, a wake that finds no daemon, Restart Terminal.
        if !live, repos[at.repo].sessions[at.session].lane != nil {
            let ready = readyInLane(repos[at.repo].sessions[at.session], directoryExists: laneWorktreeExists)
            if let why = ready.refusal {
                notStarted[id] = why
                return nil
            }
            if repos[at.repo].sessions[at.session] != ready.session { repos[at.repo].sessions[at.session] = ready.session }
        }
        if notStarted[id] != nil { notStarted[id] = nil }
        let session = repos[at.repo].sessions[at.session]

        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = session.transcriptDirectory
        // `nil` when unset: `withCValue` already maps that to `0`, meaning "inherit
        // libghostty's configured default" — the same thing a never-touched size means.
        config.fontSize = preferences?.preferences.terminalFontSize
        // Adapter and options resolved exactly as `newSession(in:)` does: `launchCommand` takes
        // a NON-optional `AgentOptions`, and the adapter comes from the tab's instance, not
        // from `AgentID`.
        let adapter = adapter(for: instance(for: session))
        let options = options(for: session, project: session.workingDirectory)
        let shell = preferences?.resolvedShell() ?? ShellResolver.resolve()
        // A teleport tab with no transcript yet must teleport again: the launch command would
        // start an empty conversation under its pinned id, and the queued `/rename` would then
        // materialise that instead of the cloud session. See `teleportRelaunchCommand`.
        let teleport = override == nil && !live ? teleportRelaunchCommand(for: session) : nil
        let typedText = override ?? teleport
            ?? adapter.launchCommand(adapter.binding(for: session), session, options)
        do {
            try daemon.ensureDirectory()
            attachedToLiveDaemon[session.id] = live
            let plan = try LaunchPlan.decide(
                sessionID: session.id, isLive: live, shell: shell,
                resumeOrLaunch: typedText, daemon: daemon
            )
            config.command = plan.command
            config.initialInput = plan.typed
        } catch {
            // Graceful degradation: fd-abduco not resolvable (e.g. no app bundle in the
            // unit-test host). Fall back to today's non-detached behavior so nothing breaks.
            config.command = shell
            config.initialInput = typedText
        }
        let orphaned = accountIsMissing(for: session)
        config.environmentVariables = launchEnvironment(
            for: session, adapter: adapter, orphaned: orphaned
        )
        if !live { copyGuideSkills(for: session) }

        // Queued whether or not the surface comes up: it only ever types into a live composer,
        // and otherwise expires unsent.
        if teleport != nil { queueTeleportRename(id) }
        surfaceBuiltAt[id] = now()
        guard let surface = processRegistry.record(for: id, around: { provider?.makeSurface(config) })
        else { return nil }
        surfaces[id] = surface
        // TEMPORARY DIAGNOSTIC INSTRUMENTATION — see `selectedSessionID`'s `didSet` above.
        // `SurfaceView.id` is the view's own identity, not the session it displays, so this is
        // the only way to join `SurfaceView`'s mouse-down logging back to a session.
        #if DEBUG
        surface.debugSessionID = id
        #endif
        return surface
    }

    /// **Everything a tab's shell is launched with, in one expression both surface-config
    /// sites call.**
    ///
    /// Two sources, and they answer different questions. `PreferencesStore.sessionEnvironment`
    /// owns what the *user* configured plus the account binding and the tab's flywheel
    /// identity, and deliberately knows
    /// nothing about adapters. `AgentAdapter.launchEnvironment` owns what the *agent* needs of
    /// its host — today, where claude's hook plugin reports its composer lifecycle.
    ///
    /// **The adapter's half is applied last, and not keyed on having an account.** It first
    /// shipped set only on `ClaudeAdapter.environment(for:)`, whose sole production consumer
    /// is `ToolRunner`'s Tools-menu path — so `FLIGHT_DECK_EVENT_DIR` reached no launched
    /// session, `record.sh` exited on its first line, `events.ndjson` was never created, and
    /// every claude tab stayed `.unknown` for the life of the process while the legacy screen
    /// grammar quietly carried the whole gate. A tab whose login was deleted gets no account
    /// variable at all (see `orphaned` at both call sites) and must still report, which is why
    /// this is merged outside the account branch rather than inside `sessionEnvironment`.
    ///
    /// Applied last for the same reason the account is: a variable typed into the Shell pane
    /// must not be able to repoint a tab's hook log at a directory nothing tails.
    ///
    /// Internal rather than `private` only so `ControlLaunchEnvironmentTests` can read what a
    /// tab would be launched with, without forking a shell to find out.
    func launchEnvironment(
        for session: Session, adapter: AgentAdapter, orphaned: Bool
    ) -> [String: String] {
        var environment =
            preferences?.sessionEnvironment(
                for: orphaned ? nil : account(for: session), flywheel: session.flywheelIdentity
            ) ?? [:]
        for (key, value) in adapter.launchEnvironment { environment[key] = value }
        // The user's own status line, for the wrapper `options(for:project:)` installs to run
        // (`ClaudeStatusLine`). Here rather than in the options because this is where the tab's
        // real account is known, and the account's settings.json is where a status line usually
        // lives. Set or removed, never left as typed in the Shell pane: a stale value there would
        // draw someone else's status line.
        if session.agent == .claude {
            environment[ClaudeStatusLine.userCommandVariable] = claudeUserStatusLine(
                project: session.workingDirectory, account: orphaned ? nil : account(for: session))?.command
            // Decided from the transcript at every launch rather than passed along by the move:
            // claude never rewrites the owner, so a moved conversation meets the dialog again at
            // each later resume — a relaunch, a wake, a reopened tab.
            if !orphaned, claudeConversationWasMoved(session) {
                environment[ClaudeSessionOwner.dialogSwitch] = "1"
            }
        }
        // Set or removed, for the same reason: where it is set, a commit waits for Flight Deck.
        environment["FLIGHT_DECK_SWARM"] = session.swarmAgent ? "1" : nil
        environment["FLIGHT_DECK_LANE_INDEX"] = session.lane.map { String($0.index) }
        // A lane's worktree has no task store. Left to look for one, `br` takes the first `.beads` in a
        // folder above it before the main checkout's. Only a store that is there: `br` makes a new one
        // in the main checkout by itself. Any other tab keeps what the user typed in the Shell pane.
        let taskStore = session.workingDirectory + "/.beads/beads.db"
        // The same for the Integrator, whose folder has a copy of main's files.
        if session.lane != nil || Self.isInLandingFolder(session), FileManager.default.fileExists(atPath: taskStore) {
            environment["BEADS_DB"] = taskStore
        }
        // Last, like the adapter's half and for the same reason: a variable typed into the Shell
        // pane must not repoint a tab at another app instance's socket or claim another tab.
        if let controlSocket, let controlSecret {
            for (key, value) in ControlEnvironment.variables(
                for: session.id, socket: controlSocket, secret: controlSecret) { environment[key] = value }
        }
        // After the Shell pane for the same reason: a role typed there must not switch off the
        // gates of a guided tab. Adds nothing to a tab whose project is not guided.
        let guided = preferences?.isGuided(project: session.workingDirectory) ?? false
        for (key, value) in guideEnvironment(for: session) { environment[key] = value }
        if session.agent == .claude {
            let renderer = GuideLaunch.claudeRenderer(for: preferences?.guideMode ?? .developer)
            for (key, value) in renderer { environment[key] = value }
            if hasGuideStage(session) { for (key, value) in GuideLaunch.withoutSuggestions { environment[key] = value } }
        }
        // After the Shell pane, so the shim directory goes in front of whatever `PATH` the
        // user configured there rather than being replaced by it. This also (re)builds the
        // tab's shim directory, the one side effect this function has: every surface a tab
        // gets passes through here, a reattach included, so it is the one place that sees
        // every tab that could type a routed command.
        if let delegationHooks {
            environment = delegationHooks.launchEnvironment(
                environment, session: session.id,
                projectRoot: URL(fileURLWithPath: session.workingDirectory, isDirectory: true),
                extraTools: GuideLaunch.tools(guided: guided, guideBinary: guided ? guideBinary() : nil))
        }
        return environment
    }

    /// The guided variables for this tab, or none when its project is not guided.
    private func guideEnvironment(for session: Session) -> [String: String] {
        guard preferences?.isGuided(project: session.workingDirectory) ?? false else { return [:] }
        // A project guided again while it had no tab open is not seen by `noteGuidedChange`.
        guideOff?.clear(for: session.workingDirectory)
        return GuideLaunch.environment(
            guided: true, explainMore: preferences?.explainsMore(project: session.workingDirectory) ?? false,
            worker: session.isSwarmWorker, guideBinary: guideBinary(), root: session.workingDirectory,
            offMarker: guideOff?.file(for: session.workingDirectory))
    }

    /// Tells the hooks of the tabs already open that their project is no longer guided, or is again.
    /// They know only what they were launched with, so until this a person who switched guided mode
    /// off had their agents refused questions until every tab was reopened.
    ///
    /// Only for a project whose answer changed, so a developer's preferences never touch the disk.
    private func noteGuidedChange(to new: Preferences) {
        guard let guideOff, let old = preferences?.preferences,
              old.guide != new.guide || old.projectSettings != new.projectSettings else { return }
        for project in repos.map(\.url.path) {
            switch (PreferencesStore.isGuided(project: project, in: old), PreferencesStore.isGuided(project: project, in: new)) {
            case (true, false):
                do { try guideOff.write(for: project) } catch {
                    NSLog("[SessionStore] could not note that \(project) is no longer guided: \(error)")
                }
            case (false, true): guideOff.clear(for: project)
            default: break
            }
        }
    }

    /// Whether `session`'s conversation was started under another of the user's claude logins.
    /// See `ClaudeSessionOwner`.
    private func claudeConversationWasMoved(_ session: Session) -> Bool {
        guard let preferences, let account = account(for: session),
              let transcript = adapter(for: instance(for: session)).binding(for: session).transcriptURL
        else { return false }
        return ClaudeSessionOwner.isMoved(
            ClaudeSessionOwner.ofTranscript(transcript), into: account.home,
            among: preferences.preferences.accounts(for: .claude).map(\.home))
    }

    /// Replaces an inert terminal with a working one.
    ///
    /// *Replaces*, not fills: the broken tab already holds a `SurfaceView`: it just has no
    /// drawable behind it and never forked a child. Discarding it is safe precisely because
    /// there is no child process to orphan.
    @discardableResult
    func respawnSurface(for id: UUID) -> RespawnOutcome {
        guard let at = locate(id) else { return .unknownSession }
        let session = repos[at.repo].sessions[at.session]
        // Ordered before the display check deliberately: "it is already working" is true and
        // more useful regardless of what the display is doing.
        guard !hasShellProcess(for: id) else { return .alreadyRunning }
        guard ensureTerminalCreatable() else {
            launchFailureReporter.report(.terminalUnavailable(displayAsleep: true))
            return .displayAsleep
        }

        // Drop the inert view and its (absent) registry record before rebuilding, so the new
        // fork is contested by exactly one claimant.
        surfaces[id] = nil
        _ = processRegistry.forget(id)

        // A teleport tab whose worktree could not be brought back at restore: try again. The
        // rebuild builds the terminal itself, and reports its own failure.
        if teleportWorktreeIsLost(session, directoryExists: teleportWorktreeExists) {
            rebuildLostTeleportWorktree(id)
            return .respawned
        }

        // A lane's tab may never have started, or its agent may have been anywhere: a reopen's rules,
        // and its settling of a codex thread. `makeAttachSurface` alone types a launch.
        if session.lane != nil, !daemonControl.isLive(id) {
            let settles = resumeExisting(session, inProjectAt: repos[at.repo].url.path, at: nil,
                                         directoryExists: laneWorktreeExists, inPlace: true)
            settleReopen(settles ? [id] : [])
            guard surfaces[id] != nil else {
                if notStarted[id] == nil { launchFailureReporter.report(.terminalUnavailable(displayAsleep: false)) }
                return .failed
            }
            return .respawned
        }

        guard makeAttachSurface(id: id) != nil else {
            launchFailureReporter.report(.terminalUnavailable(displayAsleep: false))
            return .failed
        }
        // A fresh shell, so a fresh agent that loads the current plugin itself.
        updatePluginReload { $0.forget(id) }
        // Same ordering and reason as `insertSession`: before anything is typed, so the child
        // is not left talking to libghostty's placeholder 800x600 grid.
        report(terminalSize, to: id)
        provider?.tick()
        // Recomputed rather than threaded back from `makeAttachSurface` above: cheap, and
        // `makeAttachSurface(id:) -> SurfaceView?` has no room to also return it.
        if !accountIsMissing(for: session) { startWatching(tabID: id) }
        return .respawned
    }

    /// What `notStarted` says of a lane's tab.
    static let laneGone = "its worktree is gone"
    static let laneTranscriptStuck = "its conversation could not be moved to its worktree"

    private static func laneError(_ branch: String, _ why: String) -> AgentLaunchError {
        .flightControl(what: "Could not start an agent.", why: "It works on the branch \(branch), and \(why).")
    }

    /// Where a lane tab's agent starts: the folder it was last in, if that is in the lane's worktree,
    /// and the worktree otherwise. The tab follows its agent's `cd` (`retarget`), so that folder can
    /// be anywhere, the main checkout included.
    private func laneStart(_ session: Session, in lane: LaneRef, directoryExists: (String) -> Bool) -> String {
        let last = Self.comparablePath(session.transcriptDirectory), worktree = Self.comparablePath(lane.worktree)
        let isInside = last == worktree || last.hasPrefix(worktree + "/")
        return isInside && directoryExists(session.transcriptDirectory) ? session.transcriptDirectory : lane.worktree
    }

    /// A lane's tab, ready for its agent to start again, or why it must not. Any other tab as it is.
    /// Only for an agent that does not run.
    ///
    /// Without its worktree it starts nowhere: in the main checkout, the only other folder it has, it
    /// would edit and commit among the agents of main.
    ///
    /// claude files a conversation by the folder it runs in, and where it finds none, the resume
    /// command's second half starts an empty one under the same id. So a transcript filed under any
    /// other folder goes along, as in `beginProjectMove`, and the tab does not start when it cannot. A
    /// claude of 2.1.347 finds it anyway (measured), but the tab's own watcher does not. A transcript
    /// that is in the right place is never replaced: that claude leaves it there when its agent
    /// changes folder.
    ///
    /// `movesTranscript` is false while the tab's last agent may still write. A tab that will not be
    /// resumed, its login gone or changed, gets its folder and no more.
    private func readyInLane(
        _ session: Session, directoryExists: (String) -> Bool, movesTranscript: Bool = true
    ) -> (session: Session, refusal: String?) {
        guard let lane = session.lane else { return (session, nil) }
        guard directoryExists(lane.worktree) else { return (session, Self.laneGone) }
        var ready = session
        ready.transcriptDirectory = laneStart(session, in: lane, directoryExists: directoryExists)
        guard movesTranscript, session.agent == .claude, !accountIsMissing(for: session), !accountIsMismatched(for: session)
        else { return (ready, nil) }
        let root = transcriptsRoot(forAccount: session.accountID)
        let target = expectedTranscriptURL(for: ready, cwd: ready.transcriptDirectory)
        guard !TransferFiles.exists(target),
              let source = [session.transcriptPath.map { URL(fileURLWithPath: $0) },
                            expectedTranscriptURL(for: session, cwd: session.transcriptDirectory)]
                  .compactMap({ $0 }).first(where: TransferFiles.exists)
                  ?? ClaudeConversationTransfer.find(target.lastPathComponent, under: root)
        else { return (ready, nil) }
        do {
            try TransferFiles.relocate(source, to: target)
            let sidecar = ClaudeConversationTransfer.sidecar(of: source, session)
            if TransferFiles.exists(sidecar) {
                try TransferFiles.relocate(sidecar, to: ClaudeConversationTransfer.sidecar(of: target, session))
            }
        } catch {
            Self.surfaceLogger.error("tab \(session.id.uuidString, privacy: .public): its transcript did not move to its lane: \(error.localizedDescription, privacy: .public)")
            return (session, Self.laneTranscriptStuck)
        }
        if ready.transcriptPath != nil { ready.transcriptPath = target.path }
        let home = root.deletingLastPathComponent()
        recordTranscriptMove(conversationID: session.pinnedConversationID.uuidString, agent: session.agent, from: home, to: home,
                             files: [MovedTranscript(from: source.path, to: target.path)], reason: "lane")
        return (ready, nil)
    }

    /// Drops the attach-client surface for a session without touching its daemon — the sleep
    /// controller's teardown side. The daemon keeps the (frozen) agent alive; this only frees
    /// the ghostty renderer/buffers on Flight Deck's side, so the SIGSTOP'd agent can be
    /// re-attached later by `makeAttachSurface`.
    ///
    /// MUST NOT call `daemonControl.terminate` and MUST NOT go anywhere near quit, reap, or
    /// `sweepOrphans` — a stopped agent's daemon has to survive this, that is the entire point
    /// of detach persistence.
    @MainActor
    func tearDownSurface(for id: UUID) {
        surfaces[id] = nil            // release the SurfaceView → client disconnects from daemon
        _ = processRegistry.forget(id)
    }

    /// Wake a session if the sleep controller has it frozen — the one seam both the
    /// selection path (`TerminalPane`) and the injection path (`injector(for:)`) call before
    /// touching a session's surface. Idempotent and safe on any id, including one the sleep
    /// controller never heard of: `SessionSleepController.wake` itself no-ops unless `id` is
    /// in `asleep`.
    ///
    /// A session deleted while asleep can still reach here — nothing removes an id from
    /// `asleep` on close — and `wake(_:)`'s `rebuildSurface` closure calls `makeAttachSurface`,
    /// which returns nil for a session `locate` can no longer find. That is an acceptable
    /// no-op: a gone session has no surface to rebuild, and nothing here crashes on it.
    ///
    /// **A thaw re-decides the tab's account** (round 2, sleep-lease-rollover): the freeze gave
    /// the pool lease back, so waking either re-leases the same account or — when that account
    /// is spent — carries the conversation to another one (`thawPlan`, `rollOver`). A rollover
    /// runs asynchronously; until it lands the tab has no surface and `injector(for:)` answers
    /// nil, so nothing is typed into the agent being replaced.
    @MainActor
    func wakeIfAsleep(_ id: UUID) {
        guard sleepController.asleep.contains(id), moving[id] == nil else { return }
        guard let session = session(for: id) else { return sleepController.wake(id) }
        // Both arms below build a terminal, and one built with the display asleep is inert
        // (`DisplayState`): a phone prompt that thawed a frozen tab overnight got a surface with
        // no attach client behind it, and every typing attempt failed against it until the tab
        // was closed (2026-10-14). Staying frozen is the deferral: `injector(for:)` answers nil,
        // the prompt stays queued, and the next tick asks again.
        guard ensureTerminalCreatable() else { return }
        let frozen = frozenComposers.removeValue(forKey: id)
        switch thawPlan(for: session, frozen: frozen) {
        case .inPlace(let notice):
            thawInPlace(id, notice: notice)
        case .rollOver(let account, let resolution):
            moving[id] = WireSessionMove.account
            // Never inline: this is reached from `TerminalPane.updateNSView`, where mutating
            // the store would publish during a view update.
            Task { @MainActor [weak self] in
                await self?.rollOver(id, to: account, resolution: resolution, draft: frozen?.draft ?? "")
            }
        }
    }

    /// Test seam for frontmost-ness; production reads `NSApplication`.
    var appIsActive: () -> Bool = { NSApplication.shared.isActive }

    private var activationObserver: NSObjectProtocol?
    private var closeObserver: NSObjectProtocol?
    private var appActivationObserver: NSObjectProtocol?

    /// Renames typed into the sidebar but not yet typed at the agent's pty, one per tab.
    ///
    /// No longer claude-only. Codex joins this queue too — `rename`'s `.codex` arm seeds it
    /// alongside the `thread/name/set` it already sends, because the wire call renames the
    /// thread's metadata and the attached `codex resume` TUI never learns. Which agent a
    /// given entry belongs to is not recorded here and does not need to be:
    /// `flushPendingRename` re-derives it from the tab, and both agents type `/rename` — the
    /// difference is only whether a modal follows.
    ///
    /// See `flushPendingRename` for why an injection waits.
    private var pendingRenames: [UUID: String] = [:]

    /// Read-only view of the rename queue, so `AccountSignInTests` can assert that signing in
    /// puts nothing in it. Sign-in used to queue `/login` *as a rename*, and the only way to
    /// pin that regression is to look at this from outside.
    var pendingRenamesForTesting: [UUID: String] { pendingRenames }

    /// One queued injection per tab: what to type, and when it stops being worth typing.
    ///
    /// Carries its text rather than assuming one, because two callers now share this queue —
    /// `restore` queues "Keep going" for a resumed session, and `openSignInSession` queues an
    /// agent's `LoginInvocation.inject` (`/login`). Before it carried text, sign-in had
    /// nowhere correct to go and was routed through the *rename* channel instead, which typed
    /// `/rename /login` at the tab.
    struct DeferredPrompt: Equatable {
        let text: String
        let deadline: Date
        /// The `/rename` that writes a teleported session's local transcript. Survives the
        /// busy/waiting transitions that cancel every other entry (`cancelSupersededPrompts`):
        /// the teleport itself reports busy while it loads, and dropping this would leave the
        /// tab with no transcript at all.
        var materialisesTeleport = false
    }

    /// Internal rather than private so tests can observe the queue without scripting a whole
    /// surface; nothing outside this type writes it.
    private(set) var pendingPrompts: [UUID: DeferredPrompt] = [:]

    /// Tabs with a `sendKillLine()` already out and a settle still pending. Guarding here,
    /// inside `inject` itself, rather than in each caller is load-bearing: `rename()` calls
    /// `flushPendingRename` straight off the user's keystroke with no interval to race
    /// against, unlike the registry tick's ~500ms poll against a 120ms settle. Without this a
    /// rename landing inside a prompt's settle window sends a second Ctrl+U into a viewport
    /// the first settle is still comparing against, and the prompt's settle then lands into a
    /// session the rename just made busy — exactly what the idle gate above exists to
    /// prevent, because it was evaluated before that second send, not after.
    private var injecting: Set<UUID> = []

    /// Test seam, in the style of `appIsActive` and `injectionSettle`. Production reads the
    /// wall clock.
    var now: () -> Date = { Date() }

    /// Test seam. Production pauses between killing the input line and reading the screen
    /// back, because Claude Code repaints asynchronously; tests run the continuation inline.
    var injectionSettle: (@escaping () -> Void) -> Void = { work in
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    /// The terminal pane's content size in points — the single source of truth for how big
    /// every surface's grid should be.
    ///
    /// It exists because there is nowhere else to ask. `restore()` runs inside
    /// `SessionStore.init`, which is a `@StateObject` initializer, so every session's shell is
    /// forked before SwiftUI has built the scene body: at spawn time there is no window to
    /// measure. Seeded from the snapshot, updated by `TerminalHostView`, and handed to each
    /// surface the moment it is created.
    private(set) var terminalSize: CGSize = SessionStore.defaultTerminalSize

    /// What to use on a first-ever launch, when no snapshot has a size to offer.
    ///
    /// Derived from the geometry `RootWindow` declares — `.defaultSize(width: 1000, height:
    /// 700)` less the sidebar's 240pt ideal and the title bar. An estimate, and deliberately
    /// so: it is only ever wrong for one launch, after which a real layout has been recorded.
    static let defaultTerminalSize = CGSize(width: 760, height: 672)

    /// What a persisted dimension has to fall inside for `restore()` to believe it, rather than
    /// falling back to `defaultTerminalSize`.
    ///
    /// `sessions.json` is deliberately kept human-readable, which is another way of saying
    /// humans edit it. A zero, negative, or NaN value there would be permanent and silent: every
    /// `report(_:to:)` would fail its own positive-size guard, so every surface in every future
    /// launch would sit at libghostty's 800x600 placeholder — the exact bug this feature exists
    /// to fix — and nothing downstream re-validates the seed. The upper bound is not decoration
    /// either: `sizeDidChange` ends at `UInt32(scaledSize.width)`, which *traps* rather than
    /// saturates once the scaled value passes `UInt32.max`.
    ///
    /// Membership is tested rather than the failures being tested for, and that is load-bearing:
    /// NaN compares false against every operator, so `contains` rejects it, while the negated
    /// form (`width <= 0 || width > max`) would wave it straight through.
    private static let plausibleTerminalDimension: ClosedRange<Double> = 1...100_000

    /// Test seam. Production leaves this nil and sizing goes to the live surface — the same
    /// arrangement as `injectorOverride`, and for the same reason: `SurfaceProvider` stubs
    /// return nil surfaces, so there would otherwise be nothing to assert against.
    var sizeReporterOverride: ((UUID, CGSize) -> Void)?

    /// The one place a size reaches a surface.
    ///
    /// A zero-sized report is a normal transient state (a container added early, or to a
    /// hierarchy that is not on screen yet); upstream Ghostty guards the same call the same
    /// way in `SurfaceScrollView.synchronizeCoreSurface`.
    private func report(_ size: CGSize, to id: UUID) {
        guard size.width > 0, size.height > 0 else { return }
        if let sizeReporterOverride {
            sizeReporterOverride(id, size)
            return
        }
        surfaces[id]?.sizeDidChange(size)
    }

    /// Applies a new global terminal font size to every live surface.
    func applyTerminalFontSize(_ points: Float) {
        let action = TerminalFontSize.action(points: points)
        for surface in surfaces.values { surface.performBindingAction(action) }
    }

    /// Test seam. Production waits for a drag to settle before touching background surfaces;
    /// tests capture the continuation and run it when they choose. Mirrors `injectionSettle`.
    var resizeSettle: (@escaping () -> Void) -> Void = { work in
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    /// Bumped on every accepted resize so a superseded settle can identify itself and bow out.
    /// A counter rather than a cancellable `DispatchWorkItem` because it keeps working
    /// unchanged when a test substitutes a `resizeSettle` that runs inline.
    private var resizeGeneration = 0

    /// The terminal pane was laid out at a new size.
    ///
    /// The selected surface is told straight away — it is the one being watched, and its
    /// reflow is the one the user is waiting to see. Every other live surface is told once,
    /// after the drag settles. Telling them all per frame would cost one
    /// `ghostty_surface_set_size` — a grid *and* scrollback reflow — per surface per frame,
    /// and `setSurfaceSize`'s deduplication cannot help, because no two frames of a drag carry
    /// the same size.
    func terminalSizeDidChange(_ size: CGSize) {
        guard size.width > 0, size.height > 0, size != terminalSize else { return }
        terminalSize = size
        if let selectedSessionID { report(size, to: selectedSessionID) }

        resizeGeneration &+= 1
        let generation = resizeGeneration
        resizeSettle { [weak self] in
            guard let self, self.resizeGeneration == generation else { return }
            // Every live session, not "every surface except the selected one": selection can
            // change between the resize and the settle, and `setSurfaceSize` already discards
            // a repeat of an unchanged pixel size, so the redundant call costs nothing.
            //
            // Walks `repos`, not `surfaces.keys`: a session whose surface has not been created
            // yet (or was never given one, as in tests) still belongs on the size, and
            // `report(_:to:)` is a safe no-op for it either way.
            for id in self.repos.flatMap(\.sessions).map(\.id) {
                self.report(self.terminalSize, to: id)
            }
            // Persisted here rather than left to the next mutation, because "launch, resize the
            // window, quit" contains no mutation — and once per drag gesture is cheap.
            self.persist()
        }
    }

    /// A tab was selected, so its surface may be carrying a grid from whenever it was last on
    /// screen — or, for a tab restored and never opened, from its creation.
    ///
    /// Deliberately not routed through `terminalSizeDidChange`: that method dedupes against
    /// the stored size, and here the stored size is exactly what has *not* changed.
    func activateTerminalSize(for id: UUID) {
        report(terminalSize, to: id)
    }

    init(
        provider: SurfaceProvider?,
        persistence: SessionPersisting? = nil,
        preferences: PreferencesStore? = nil,
        reaper: SessionReaper = SessionReaper(
            inspector: ProcessTree(), signals: PosixSignals(), sleeper: RealSleeper()
        ),
        daemon: SessionDaemon = SessionDaemon(),
        daemonControl: DaemonControlling? = nil,
        flywheelSetup: FlywheelSetup = FlywheelSetup(),
        flywheelObserveReads: FlywheelReadCommands = FlywheelReadCommands(),
        intakesRoot: URL? = nil,
        flywheelTools: FlywheelToolPaths = .system,
        swarmsRoot: URL? = nil
    ) {
        self.intakesRoot = intakesRoot
        self.flywheelTools = flywheelTools
        self.swarmsRoot = swarmsRoot
        self.provider = provider
        self.persistence = persistence
        self.preferences = preferences
        self.reaper = reaper
        self.daemon = daemon
        self.daemonControl = daemonControl ?? PosixDaemonControl(daemon: daemon)
        self.flywheelSetup = flywheelSetup
        self.flywheelObserveReads = flywheelObserveReads
        // `PreferencesStore` publishes independently of this store, but `ProjectView` only
        // observes `store` — without forwarding, flipping `flywheelEnabled` (enableFlywheel/
        // setupFlywheel) would leave that project's empty state on screen until some
        // unrelated store mutation happened to republish it. Same shape as
        // `intakeChangeForward`, for the same reason. After every stored property above:
        // `[weak self]` still needs `self` fully initialized before it can be captured.
        preferencesChangeForward = preferences?.objectWillChange.sink { [weak self] _ in
            // `willSet` timing is fine: this only drops the memo, and the next read (a later
            // render, after the change has landed) recomputes.
            self?.accountMismatchCache = nil
            self?.objectWillChange.send()
            // Guided mode may have been switched off under a brief that waits, on a card or on a stage. After
            // the change has landed.
            if self?.briefConfirms.waiting.isEmpty == false {
                Task { @MainActor [weak self] in self?.withdrawOrphanedBriefs() }
            }
        }
        // `willSet` timing again: the value handed over is the new one, the store's still the old.
        guidedChangeForward = preferences?.$preferences.sink { [weak self] in self?.noteGuidedChange(to: $0) }
        // An account's home is part of a transcript's path, and is not in `repos`. `willSet`
        // timing: the store still reads the old accounts here, so the copy is emptied (every
        // phone read asks the main actor) and rebuilt once the change has landed.
        phoneReadAccountsForward = preferences?.$preferences.sink { [weak self] new in
            guard let self, self.preferences?.preferences.accounts != new.accounts else { return }
            self.phoneReadInputs = nil
            self.phoneReadFacts.replace([:])
            Task { @MainActor [weak self] in self?.republishPhoneReadFacts() }
        }
        // Shell records land asynchronously, up to half a second after the tab they belong to
        // (see `SurfaceProcessRegistry`), so the `persist()` that `newSession`/`restore` already
        // ran is too early to contain them. Without this the snapshot names no shell for any
        // tab until some unrelated mutation happens to save again — and a crash before that
        // leaves the next launch's orphan sweep nothing to find.
        processRegistry.onChange = { [weak self] in self?.persist() }
        observeActivationRequests()
        observeSurfaceClose()
        observeAppActivation()
        // Two independent ways for `AppDelegate` to find the store it does not own, because
        // quit reaping silently does nothing if it finds neither — see `.flightDeckStoreReady`
        // and `SessionStore.current`.
        Self.current = self
        NotificationCenter.default.post(name: .flightDeckStoreReady, object: self)
    }

    deinit {
        if let activationObserver {
            NotificationCenter.default.removeObserver(activationObserver)
        }
        if let closeObserver {
            NotificationCenter.default.removeObserver(closeObserver)
        }
        if let appActivationObserver {
            NotificationCenter.default.removeObserver(appActivationObserver)
        }
    }

    /// `resetState` comes from the `-FlightDeckResetState YES` launch argument. The UITest
    /// bundle launches the app once per test case, so a session persisted by an earlier case
    /// would otherwise survive into a later one and make tests order-dependent. This argument
    /// is the *only* thing keeping the UI tests hermetic with respect to session state —
    /// `smoke.sh` deliberately no longer deletes stored state to achieve it, because doing so
    /// destroyed the user's real sessions on every run.
    /// `notifier` is assigned before `startStatusWatching()` runs, deliberately: the
    /// watcher's first drain is what can reach `deliverNotifications`, and that must never
    /// see a nil notifier land on a live `waiting` session at launch. It happens to be
    /// safe today even when the caller assigns `notifier` after construction (as
    /// `FlightDeckApp.makeStore()` used to) — `startStatusWatching()`'s first fire is an
    /// async main-queue hop that lands after this initializer returns — but that safety
    /// is incidental to the timer's current implementation, not guaranteed by this
    /// method's contract. Taking `notifier` as a parameter here removes the dependency on
    /// that timing.
    ///
    /// `preferences` is a parameter for a stricter reason: `restore()` below resolves each
    /// restored session's flags as it rebuilds it, so the store must already be readable by
    /// the time this initializer runs — assigning it afterwards would launch every restored
    /// session unconfigured.
    ///
    /// `persistence` is deliberately **not** defaulted: every caller has to say where state
    /// goes. This initializer seeds *and persists*, and `resetState` only suppresses the
    /// restore — so a caller that quietly got the real `FileSessionPersistence` would
    /// overwrite the developer's own `sessions.json` with a test seed. Passing `nil` means
    /// read nothing and write nothing, which is what a reset/UITest run wants.
    convenience init(
        ghostty: GhosttyApp?,
        resetState: Bool = false,
        preferences: PreferencesStore? = nil,
        notifier: Notifying? = nil,
        reapReporter: ReapReporting? = nil,
        persistence: SessionPersisting?,
        statusRoot: URL? = nil,
        transcriptsRoot: URL? = nil,
        statusIsAlive: ((pid_t) -> Bool)? = nil,
        daemon: SessionDaemon = SessionDaemon(),
        intakesRoot: URL? = nil,
        delegationHooks: DelegationSessionHooks? = nil,
        canvasSkills: CanvasSkillLifecycle? = nil,
        flywheelTools: FlywheelToolPaths = .system,
        swarmsRoot: URL? = nil,
        controlSocket: URL? = nil,
        controlSecret: Data? = nil
    ) {
        self.init(
            provider: ghostty,
            persistence: persistence,
            preferences: preferences,
            daemon: daemon,
            flywheelSetup: FlywheelSetup(tools: flywheelTools),
            flywheelObserveReads: FlywheelReadCommands(tools: flywheelTools),
            intakesRoot: intakesRoot,
            flywheelTools: flywheelTools,
            swarmsRoot: swarmsRoot
        )
        // Load-bearing: `display` defaults to the always-permissive `AlwaysDrawableDisplay()`
        // so tests that construct a `SessionStore` don't have to stub it (see that type's doc
        // comment). This line is what makes `canCreateTerminal` real outside tests, and it
        // must run before `seedInitialSession()` below — that call creates a tab through this
        // same store, so assigning the real probe any later (e.g. after this initializer
        // returns, as `FlightDeckApp` used to) would let a cold launch seed an inert tab
        // while the display is asleep, reintroducing the original bug. Removing this line
        // silently disables the guard for every session this store ever creates.
        display = DisplayState()
        if let file = persistence as? FileSessionPersistence {
            knownProjects = KnownProjects(directory: file.directory)
            guideOff = GuideOffMarker(folder: file.directory.appendingPathComponent("guide-off", isDirectory: true))
        }
        // Before anything below can launch a tab, for the same reason as `display`: every
        // restored tab whose terminal is gone is relaunched inside this initializer, and a tab
        // launched before these are set carries no `FLIGHT_DECK_CALLER`. Assigned afterwards (as
        // `FlightDeckApp` used to), 49 tabs relaunched at 13:08 and 13:42 on 2026-10-26 came up
        // with no identity, and every `flightdeck` call from them was anonymous.
        self.controlSocket = controlSocket
        self.controlSecret = controlSecret
        // Beside `display` and load-bearing in the same way: the default waker is inert, so
        // without this line every sleeping display is a refusal again and no test notices.
        // `DisplayWakerTests` covers the waker; `testTheRealWakerIsWiredIn` covers this line.
        // Built around the probe just assigned on principle, not because a different one
        // could disagree — `DisplayState` is a stateless struct that reads only CoreGraphics,
        // so any instance of it answers identically to any other.
        displayWaker = DisplayWaker(display: display)
        self.notifier = notifier
        // Both assigned before `startStatusWatching()` below, which reads them when it builds
        // each account's watcher — setting either afterwards would leave those watchers
        // pointed at the real registry for the life of the run. Nil for every caller except a
        // fixture launch, and an override rather than a value, so a fixture retargets every
        // account rather than whichever one it knew to name.
        if let statusRoot { statusRootOverride = statusRoot }
        // Before `restore()`, which attaches a transcript watcher per restored session.
        if let transcriptsRoot { transcriptsRootOverride = transcriptsRoot }
        // Before `restore()` too: it launches every restored tab, and a tab launched without
        // its shim directory on `PATH` never routes a command for the life of its shell.
        self.delegationHooks = delegationHooks
        self.canvasSkills = canvasSkills
        self.statusIsAlive = statusIsAlive
        // Before the sweep below, which reports through it.
        if let reapReporter { self.reapReporter = reapReporter }
        // Captured BEFORE `restore()`, which persists at the end and would otherwise replace
        // the previous run's records with this one's. The sweep itself is async and may land
        // well after that write; it works from this snapshot, not from disk.
        let previousRun = persistence?.load()
        let restored = !resetState && restore()
        // Only a true first launch asks "Do you write code?": nothing on disk to restore, and
        // not a reset run (UITests), whose window a modal sheet would block.
        launchedWithoutSessions = !resetState && !restored
        if !restored {
            if let override = SessionStore.seedDirectoryOverride {
                seedInitialSession(homeURL: override)
            } else {
                seedInitialSession()
            }
        }
        // Startup replay: a project already flywheel-enabled from a prior run (persisted
        // in `ProjectSettings`) gets its Observe watcher back immediately rather than
        // waiting for the next manual "Enable"/"Setup" click. After `restore()`/seeding
        // above, so `repos` already holds every restored project.
        for repo in repos where preferences?.projectSettings(repo.url.path).flywheelEnabled == true {
            startObserving(project: repo.url.path)
        }
        startStatusWatching()
        // Same idiom `SessionStatusWatcher`/`TranscriptWatcher` use to register themselves,
        // and the same lifecycle point as `startStatusWatching()` above. This IS reachable
        // from a test: `DisplayWakeTests.swift:170,180`, `DisplayDrawableGuardTests.swift:70`
        // and `SessionPersistenceTests.swift:241` all construct a store through this
        // initializer directly, so both registrations below arm for them too — verified by
        // `rg -n "SessionStore\(ghostty" Tests/`, not assumed from this comment's old claim
        // that only `FlightDeckApp` gets here (it also lives at `FlightDeckApp.swift:207`).
        // That is harmless for `maintenanceTick`: none of those four tests call `rename`,
        // `submitPrompt`, or anything else that populates `pendingRenames`/`pendingPrompts`/
        // `promptQueue`, so a tick firing there flushes only empty dictionaries. Whether it is
        // equally harmless for `sleepController.tick()` specifically was not re-verified here —
        // that registration's own behavior is unchanged by this comment fix. `add` replaces
        // rather than duplicates a registration for the same owner, and `sleepController`
        // itself is the weak owner — held alive by this store's `lazy var` for the run, and
        // `WatchClock` holds every owner weakly (`Subscriber.owner`), so a store or controller
        // deallocated between tests takes its entry with it rather than leaking a stale tick.
        clock.add(sleepController) { [weak self] in self?.sleepController.tick() }
        // The agent-independent half of the tick. `sleepController` registers the same way
        // one line up, including its reachability from those same four tests; see
        // `maintenanceTick` for why the registry scan cannot be the only driver. Both
        // `SessionStore` and `WatchClock` are `@MainActor`, so a tick landing here from the
        // clock and one landing via `applyRegistry`'s `defer` are sequential main-queue calls,
        // never a race — see `maintenanceTick`'s doc comment for why running twice is safe
        // anyway.
        clock.add(self) { [weak self] in self?.maintenanceTick() }
        restoreSwarmsIfPresent()
        if let previousRun {
            Task { [weak self] in await self?.sweepOrphans(from: previousRun) }
        }
    }

    /// Test-only: `-FlightDeckSeedProjectDir <path>` makes the initial seeded session open in
    /// `<path>` instead of `$HOME`, so a UI test can place a session in a directory codex has
    /// not trusted — its directory-trust prompt only appears for an untrusted dir, and `$HOME`
    /// is trusted on the developer's machine. Honoured ONLY when `-FlightDeckStateDir` is also
    /// isolating persistence, so it can never seed the developer's real `sessions.json`. Read at
    /// seed time (first launch against an empty state dir); a relaunch restores instead of
    /// re-seeding, so passing the flag only on the first launch is what a reattach test wants.
    static var seedDirectoryOverride: URL? {
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: "FlightDeckStateDir")?.isEmpty == false,
              let path = defaults.string(forKey: "FlightDeckSeedProjectDir"), !path.isEmpty
        else { return nil }
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
    }

    func seedInitialSession(
        homeURL: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    ) {
        guard repos.isEmpty else { return }
        // `.never`: this runs inline inside `SessionStore.init`, so waking here would light
        // the screen up on every unattended relaunch and block app startup while it waited.
        // Seeding is the app starting, not someone asking for a terminal.
        newSession(in: homeURL, waking: .never)
    }

    /// Claude's creation path, synchronous.
    ///
    /// Stays synchronous deliberately: `seedInitialSession` runs inline inside
    /// `SessionStore.init`, so an `await` here would mean the first tab appearing after the
    /// initializer returns. It reaches `binding(for:)` legally because claude *mints* its own
    /// conversation id — the session already holds the identity, and there is nothing to
    /// negotiate. An agent whose identity comes back from a server cannot be created here at
    /// all: this takes no agent, `Session` defaults to `.claude`, and codex goes through
    /// `createSession(agent:in:)`.
    ///
    /// No longer *infallible*, and the shape of that is a deliberate compromise. A project
    /// whose claude account no longer resolves cannot have a tab (see `launchAccount`), but
    /// this method is `-> Session` at some 140 call sites that treat it as total, and widening
    /// it to `Session?` would say nothing those call sites act on. So the refusal takes the
    /// channel `createSession` already uses — `launchFailureReporter`, which is what the user
    /// actually sees — and the returned value is the draft that was never filed: nothing is in
    /// `repos`, no surface exists, and no project was created to hold one. A caller that needs
    /// to *know* uses `createSession(agent:in:)`, which returns a `Result`; every caller here
    /// either discards the value or hands it to something that looks it up and finds nothing.
    ///
    /// `account`, when given, names the login directly — the New Session dropdown's chosen
    /// account (Task 14) rather than whatever `launchAccount` would otherwise resolve from
    /// project settings. Every other caller leaves it nil and gets the resolved default,
    /// unchanged.
    ///
    /// - Parameter selecting: whether this creation may move the Mac's selected tab. Defaults
    ///   to true, preserving every existing desk caller's behaviour; `createSession` threads a
    ///   client's `false` through this same parameter for its claude branch. See
    ///   `select(_:selecting:)`.
    /// - Parameter transcriptDirectory: where the agent runs when that is not the project, a
    ///   worktree made for this tab. The tab stays filed under `url`; see `Session.transcriptDirectory`.
    /// - Parameter lane: the lane this tab works in. Its worktree is then where the agent runs.
    /// - Parameter flywheelIdentity: the agent name this tab runs under, or nil for every
    ///   non-flywheel caller (the default, and ~140 existing call sites). `createSession`'s claude
    ///   branch is the only caller that ever passes non-nil: see `flywheelIdentity(forNewTabIn:)`.
    @discardableResult
    func newSession(
        in url: URL, at index: Int? = nil, account explicit: UUID? = nil,
        waking: DisplayWakePolicy = .wakeIfNeeded, selecting: Bool = true,
        flywheelIdentity: FlywheelIdentity? = nil, overrides: LaunchOverrides? = nil,
        agent: AgentID = .claude, resolved: AccountResolution? = nil, transcriptDirectory: String? = nil,
        swarmAgent: Bool = false, lane: LaneRef? = nil
    ) -> Session {
        let url = recordedProject(url)
        guard ensureTerminalCreatable(waking) else {
            launchFailureReporter.report(.terminalUnavailable(displayAsleep: true))
            // A lease `createSession` took for this tab goes back: no tab will hold it.
            if let resolved { accountResolver?.release(resolved) }
            // Un-inserted, exactly as the `launchAccount` failure path below does. The return
            // type stays non-optional on purpose: making it `Session?` broke 340 tests, because
            // nearly every fixture in the suite builds a store with a nil-returning provider.
            return Session(title: "", workingDirectory: url.path)
        }
        // Resolved before the title is minted, so a refusal does not burn a session number.
        // `resolved` is `createSession`'s own resolution, passed down so a pool is leased ONCE
        // per tab: resolving again here would take a second lease that nothing ever holds.
        // `agent`, not `.claude`: every agent that mints or learns its own conversation id
        // (`negotiatesIdentity == false` — grok and gemini) lands here from `createSession`, and a
        // hard-coded claude here opened a CLAUDE tab under the other agent's name.
        let resolution: AccountResolution
        if let resolved {
            resolution = resolved
        } else {
            switch launchAccount(for: agent, project: url.path, choosing: explicit) {
            case .success(let r): resolution = r
            case .failure(let error):
                reportLaunchFailure(error, project: url.path)
                return Session(title: "", workingDirectory: url.path)
            }
        }
        let account = resolution.account
        // Stamped at birth, not left nil to be re-resolved later. nil would mean "the built-in
        // home" forever — correct only by accident today, and wrong the moment the user adds a
        // second login or reassigns this project's default, which would silently move every
        // existing tab's conversation to a home it was never written in.
        var session = Session(
            title: nextSessionTitle(), workingDirectory: url.path, transcriptDirectory: lane?.worktree ?? transcriptDirectory,
            agent: agent, accountID: account?.id, flywheelIdentity: flywheelIdentity
        )
        session.launchOverrides = Self.kept(overrides)
        session.swarmAgent = swarmAgent
        session.lane = lane
        let adapter = adapter(for: instance(for: session))
        // `createSession` has already refused an override this agent cannot apply, so a failure
        // here is unreachable from it; the plain preferences are the right answer for any other
        // caller that passed overrides directly.
        let options = (try? launchOptions(for: session.agent, project: url.path, overrides: overrides).get())
            ?? options(for: session.agent, project: url.path)
        let opens = opensNewProject(session)
        if opens { nameOpening(&session) }
        var command = adapter.launchCommand(adapter.binding(for: session), session, options)
        if opens, agent == .claude { command = ClaudeSession.opening(command, with: GuideLaunch.openingCommand) }
        let filed = addSession(session, in: url, initialInput: command, at: index, selecting: selecting)
        if opens, agent != .claude { queueOpening(for: filed.id) }
        fileLease(resolution, for: filed)
        return filed
    }

    /// Creates a tab for any agent, negotiating conversation identity first for the agents
    /// that need it, and refusing to create one at all when that negotiation fails.
    ///
    /// `async` and fallible for exactly one agent. Codex assigns thread ids itself and does
    /// not persist a thread until it has also been named, so identity here is a round trip
    /// that can fail — and a tab bound to a thread that was never committed looks fine until
    /// its terminal reports `No saved session found with ID …`. Claude cannot fail and must
    /// not be made to await: it keeps `newSession`'s synchronous path untouched.
    ///
    /// Both reports the failure and returns it: the alert is what the user sees (a failed
    /// creation leaves no tab on which to notice anything), and the `Result` is what a caller
    /// that wants to react — a test, a menu action selecting the new tab — reads.
    ///
    /// `account`, when given, bypasses `launchAccount`'s project-settings resolution the same
    /// way `newSession`'s does — the New Session dropdown's chosen account, not the default.
    ///
    /// - Parameter selecting: whether this creation may move the Mac's selected tab. Defaults
    ///   to true, matching every menu/dropdown caller. `FleetService` passes `false` for a
    ///   phone `+` tap on an agent/account row — a client's creation must not move the desk's
    ///   selection off whatever is on screen. Threaded to both the claude branch (which
    ///   delegates to `newSession(in:)`) and the codex branch's own `addSession` call below.
    @discardableResult
    func createSession(
        agent: AgentID, in directory: String, at index: Int? = nil, account explicit: UUID? = nil,
        selecting: Bool = true, overrides: LaunchOverrides? = nil, transcriptDirectory: String? = nil,
        swarmAgent: Bool = false, lane: LaneRef? = nil
    ) async -> Result<UUID, AgentLaunchError> {
        let directory = recordedProject(URL(fileURLWithPath: directory, isDirectory: true)).path
        // Before anything else, covering both branches below: the codex branch calls
        // `addSession` directly rather than routing through `newSession(in:)`, so it does not
        // get that guard for free, and a codex tab created with the display asleep would
        // otherwise be born just as inert as the bug this exists to fix. Reported through
        // `launchFailureReporter` exactly as the neighbouring `launchAccount` failure branch
        // does, just below. Awaited, never the blocking twin: see `DisplayWaker`.
        guard await awaitTerminalCreatable() else {
            let error = AgentLaunchError.terminalUnavailable(displayAsleep: true)
            launchFailureReporter.report(error)
            return .failure(error)
        }
        let url = URL(fileURLWithPath: directory, isDirectory: true)
        if let lane, !laneWorktreeExists(lane.worktree) {
            let error = Self.laneError(lane.branch, Self.laneGone)
            launchFailureReporter.report(error)
            return .failure(error)
        }
        // FIRST, before a draft exists and before anything codex-shaped is touched. A login
        // that cannot launch must not mint a title, must not spawn an app-server to negotiate
        // against, and must not leave a `codexCreationsInFlight` count behind — and the user
        // has to be told which choice is broken rather than watching a tab appear as somebody
        // else. Claude's path is checked here too, by falling through this switch before it
        // delegates: `newSession` reports the same refusal, but only this shape can return it.
        let resolution: AccountResolution
        switch launchAccount(for: agent, project: directory, choosing: explicit) {
        case .success(let resolved): resolution = resolved
        case .failure(let error):
            reportLaunchFailure(error, project: directory)
            return .failure(error)
        }
        let account = resolution.account
        // A pool lease taken above belongs to the tab this call files. Every path out that files
        // no tab gives it back here; the two that do file one hand it to `fileLease` (the claude
        // branch through `newSession`) and set `leaseHandedOff`.
        var leaseHandedOff = false
        defer { if !leaseHandedOff { accountResolver?.release(resolution) } }
        // Checked before anything is created on either branch, so an override the agent cannot
        // apply refuses the tab rather than launching it on the project's defaults.
        let launchOptions: AgentOptions
        switch self.launchOptions(for: agent, project: directory, overrides: overrides) {
        case .success(let resolved): launchOptions = resolved
        case .failure(let error):
            launchFailureReporter.report(error)
            return .failure(error)
        }
        // An agent that mints its own conversation id has nothing to negotiate, so it takes
        // the synchronous path and never touches anything this method builds below.
        guard agent.negotiatesIdentity else {
            // `prepare` is never called on this path, so an agent whose skills and orientation
            // are files in its home gets them here, before its tab launches. Bounded, never fails.
            await AgentOrientation.installForLaunch(
                agent: agent, home: resolution.account?.home ?? agent.builtInHome)
            await copyGuideSkills(for: Session(
                title: "", workingDirectory: directory, agent: agent, accountID: resolution.account?.id))?.value
            // The installs above are awaited, and the display can sleep while they run. Woken
            // here, awaited, because `newSession` can only wake it by blocking this actor, and
            // a blocked actor does not see the wake (`DisplayWaker`). A wake that fails is
            // `newSession`'s to report.
            _ = await awaitTerminalCreatable()
            // `newSession` now owns the lease: it files it with the tab, or releases it if the
            // terminal cannot be created after all.
            leaseHandedOff = true
            let created = newSession(
                in: url, at: index, account: explicit, selecting: selecting,
                flywheelIdentity: flywheelIdentity(forNewTabIn: directory), overrides: overrides,
                agent: agent, resolved: resolution,
                transcriptDirectory: transcriptDirectory, swarmAgent: swarmAgent, lane: lane
            )
            // Given a `resolved`, the terminal is the only thing `newSession` can refuse over, and it has
            // already told the user. Its unfiled draft is not a tab, so this is not a success.
            guard sessionExists(created.id) else { return .failure(.terminalUnavailable(displayAsleep: true)) }
            return .success(created.id)
        }

        // Named before `prepare`, not after: `thread/name/set` is what commits the thread,
        // and it sends this title. A failed creation therefore burns a number — "session 4"
        // following "session 2" is a far smaller cost than a tab whose codex thread is
        // called something else.
        //
        // Stamped with its account here, which is also what keys the app-server this
        // negotiation runs against — see `instance` below and `newSession` for why the stamp
        // cannot be deferred.
        //
        // Its Flight Control name too: `prepare` gives a Flight Control tab's thread its hooks. And its
        // lane, whose folders the thread may write.
        var draft = Session(
            title: nextSessionTitle(), workingDirectory: directory, transcriptDirectory: lane?.worktree ?? transcriptDirectory,
            agent: agent, accountID: account?.id, flywheelIdentity: flywheelIdentity(forNewTabIn: directory)
        )
        draft.lane = lane
        // Before `prepare`, which tells a guided codex thread whether it is a worker.
        draft.swarmAgent = swarmAgent
        let options = launchOptions
        // Resolved once, from the draft, and used for every registry the creation touches:
        // the adapter it prepares against, the app-server it holds open, and the teardown it
        // defers all have to name the same account, or the creation guards a stack nobody is
        // building.
        let instance = instance(for: draft)

        // Held across the whole negotiation, not just `prepare`. `closeSession` on the last
        // remaining codex tab runs `stopCodexIfUnused`, which counts tabs in `repos` — and
        // this one is not in `repos` until `addSession` below. Without this the app-server
        // could be killed between `thread/start` and `thread/name/set`, which evaporates the
        // thread, because naming is what commits it — under the `legacy` history contract
        // `CodexAdapter.historyMode` pins.
        //
        // OpenCode keeps its own count, for the same reason against its own server: a close of
        // the account's last OpenCode tab mid-creation must not stop the server this session is
        // being created on.
        if agent == .opencode {
            openCodeCreationsInFlight[instance.account, default: []].append(directory)
        } else {
            codexCreationsInFlight[instance.account, default: 0] += 1
        }
        defer {
            if agent == .opencode {
                if let ended = openCodeCreationsInFlight[instance.account]?.firstIndex(of: directory) {
                    openCodeCreationsInFlight[instance.account]?.remove(at: ended)
                }
                stopOpenCodeIfUnused(account: instance.account)
            } else {
                codexCreationsInFlight[instance.account, default: 0] -= 1
            }
            // Deferred, not skipped. A tab closed while this was in flight had its teardown
            // declined above; if this creation failed, nothing else will ever run it, and the
            // app-server would outlive every codex tab. A creation that SUCCEEDED inserted
            // its tab already, so the tab count below refuses the teardown by itself.
            stopCodexIfUnused(account: instance.account)
            // Same reasoning, one scope wider: a creation that never inserted its tab must not
            // leave a reconciler subscribed to the clock for the rest of the run.
            stopCodexPinReconcilerIfUnused()
        }

        let binding: AgentBinding
        do {
            let prepared = try await preparedAdapter(for: instance)
            await settleGuideSkills(for: [draft], using: prepared)
            binding = try await guiding(prepared, for: draft).prepare(for: draft, options: options)
        } catch {
            let failure = launchError(from: error, agent: agent)
            launchFailureReporter.report(failure)
            return .failure(failure)
        }

        // Rebuilt rather than mutated so the tab is pinned to what codex actually named,
        // including the rollout path it reported. `id` is carried over so the title minted
        // above still belongs to this tab.
        var session = Session(
            id: draft.id,
            title: draft.title,
            workingDirectory: directory,
            transcriptDirectory: draft.transcriptDirectory,
            pinnedConversationID: binding.conversationID,
            agent: agent,
            // Carried over from the draft, like `id`: the tab has to keep the account its
            // app-server was started for, or its next lookup keys a different instance.
            accountID: draft.accountID,
            transcriptPath: binding.transcriptURL?.path,
            flywheelIdentity: draft.flywheelIdentity
        )
        session.launchOverrides = Self.kept(overrides)
        session.swarmAgent = swarmAgent
        session.lane = draft.lane
        if opensNewProject(session) { nameOpening(&session) }
        // One of the three places a codex pin is first established — see
        // `codexThreadsEverPinned`. Recorded here rather than left to `repinCodex`, which this
        // path never calls: a thread this tab was born on must stay untakeable by its
        // neighbours even after the tab is closed.
        if agent == .codex { codexThreadsEverPinned.insert(binding.conversationID) }
        let adapter = adapter(for: instance)
        // `prepare` above can take seconds, and the display can sleep while it runs.
        _ = await awaitTerminalCreatable()
        addSession(
            session,
            in: url,
            initialInput: adapter.launchCommand(binding, session, options),
            at: index,
            selecting: selecting
        )
        if opensNewProject(session) { queueOpening(for: session.id) }
        leaseHandedOff = true
        fileLease(resolution, for: session)
        return .success(session.id)
    }

    /// The name a new tab's agent runs under in a Flight Control project; nil when it is off.
    ///
    /// Synchronous, and recorded before it returns, so tabs started together get different names
    /// without waiting for each other.
    func flywheelIdentity(forNewTabIn project: String) -> FlywheelIdentity? {
        guard preferences?.projectSettings(project).flywheelEnabled == true else { return nil }
        // The project as `PreferencesStore.key(_:)` spells it, which every lookup by project uses.
        let key = Self.flywheelStandardizedKey(project)
        var rng = SystemRandomNumberGenerator()
        let name = AgentNames.pick(taken: takenAgentNames(project: key), using: &rng)
        agentNamesThisRun.insert(name)
        return FlywheelIdentity(agentName: name, project: key)
    }

    /// Every agent name something still goes by. A name in here given to a second agent would make
    /// a dead agent's in-progress task look live.
    private func takenAgentNames(project: String) -> Set<String> {
        let tabs = repos.flatMap(\.sessions) + recentlyClosedSessions.map(\.session)
        var taken = agentNamesThisRun.union(tabs.compactMap(\.flywheelIdentity?.agentName))
        // Stopped swarms' too: their agents keep their claims. `restoreSwarmsIfPresent` builds the
        // service at launch when there are any, so an unbuilt one has none.
        taken.formUnion((swarmServiceStorage?.allRecords ?? []).flatMap(\.agents).map(\.agentName))
        // Whoever holds one of the project's tasks, its tab long gone or not. The graph is every
        // task, but only a project with a released intake has one. Observe reads the in-progress
        // tasks, but only of a project that was open at launch or had Flight Control turned on
        // this run. A project with neither read is not covered here. The forward is set once the
        // intake service is built, and one not built has read no graph.
        if intakeChangeForward != nil, let graph = intakeService.projectGraph(project) {
            taken.formUnion(graph.beads.values.compactMap(\.assignee))
        }
        if let observed = observeService.projection(forProject: project) {
            taken.formUnion(observed.beadsByID.values.compactMap(\.assignee))
        }
        return taken
    }

    /// Matches `PreferencesStore.key(_:)`'s standardization exactly (not
    /// `indexOfRepo`'s `comparablePath`, which additionally resolves symlinks) so a
    /// `flywheelSuggestions` entry cached from `url.path` is found by the same repo's
    /// `ProjectSettings` lookup and vice versa.
    private static func flywheelStandardizedKey(_ path: String) -> String {
        URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
    }

    /// The cached probe result for `repo`, if `insertSession` found it to be a flywheel
    /// project (`.beads`) when it was added. Its hooks were not read. `nil` for a project never
    /// probed as one — including one enabled by hand via Settings, which this cache does not
    /// track since the opt-in menu item only needs to know what to *suggest*.
    func flywheelSuggestion(for repo: URL) -> FlywheelStatus? {
        flywheelSuggestions[Self.flywheelStandardizedKey(repo.path)]
    }

    /// Runs the one-time flywheel repo setup, then marks the project flywheel-enabled on success.
    /// On failure, reports and leaves the flag unset (no partial enable).
    ///
    /// Returns the failure's words, nil on success. `reportingFailure: false` is the wire's: its
    /// caller is told, and an alert on a Mac nobody may be sitting at helps no one.
    @MainActor
    @discardableResult
    func enableFlywheel(for repo: URL, reportingFailure: Bool = true) async -> String? {
        await turnOnFlightControl(for: repo, failure: "Could not turn on Flight Control.", reportingFailure: reportingFailure) {
            try await flywheelSetup.enable(repo: repo)
        }
    }

    /// `work` and the flag are one turn: a Remove that waits for it must see the project as on.
    private func turnOnFlightControl(
        for repo: URL, failure what: String, reportingFailure: Bool, _ work: () async throws -> [String]
    ) async -> String? {
        do {
            try await hookTurns.take(flywheelSetup.hooks(repo)) {
                _ = try await work()
                var settings = preferences?.projectSettings(repo.path) ?? ProjectSettings()
                settings.flywheelEnabled = true
                preferences?.setProjectSettings(repo.path, settings)
                swarmServiceStorage?.flightControlTurnedOn(project: repo.path)
                startObserving(project: repo.path)
            }
            return nil
        } catch {
            let failure = AgentLaunchError.flightControl(what: what, why: error.localizedDescription)
            if reportingFailure { launchFailureReporter.report(failure) }
            return failure.errorDescription ?? "\(failure)"
        }
    }

    /// Spec §9: drain and stop the project's swarm, give back its claims, free its file locks, stop
    /// watching, and clear the flag. The repo is not edited.
    @discardableResult
    func turnOffFlightControl(project path: String) async -> FlightControlOff.Report {
        let off = FlightControlOff(
            swarm: swarmServiceStorage,
            releaseLocks: { [weak self] in self?.lockService.releaseAll(project: $0) ?? 0 },
            stopObserving: { [weak self] in self?.observeService.disable(project: $0) },
            setEnabled: { [weak self] project, enabled in
                guard let self else { return }
                var settings = self.preferences?.projectSettings(project) ?? ProjectSettings()
                settings.flywheelEnabled = enabled ? true : nil
                self.preferences?.setProjectSettings(project, settings)
            })
        let report = await off.run(project: path)
        // Now, not at the next pass: a test goes on until somebody ends it, and its files stay held.
        flightControlGraph?.landings?.service.turnedOff(path)
        return report
    }

    var flightControlRemoval: FlightControlRepoRemoval {
        FlightControlRepoRemoval(tools: flywheelTools, hooks: flywheelSetup.hooks, on: { [weak self] in
            guard let preferences = self?.preferences else { return [] }
            return preferences.configuredProjectPaths.filter { preferences.projectSettings($0).flywheelEnabled == true }
                .map { URL(fileURLWithPath: $0, isDirectory: true) }
        })
    }

    /// Spec §9 "Remove from repo…": undoes the guard, hook and AGENTS.md section; never `.beads`.
    /// A failure is reported, and so is keeping the hooks, unless that was in what the user `confirmed`.
    @discardableResult
    func removeFlightControl(from repo: URL, confirmed: [String] = []) async -> [String] {
        do {
            let result = try await hookTurns.take(flywheelSetup.hooks(repo)) { try await flightControlRemoval.remove(repo: repo) }
            if let kept = result.kept, !confirmed.contains(kept) {
                launchFailureReporter.report(.flightControl(what: "Flight Control was removed, but not its hooks.", why: kept + "."))
            }
            return result.done
        } catch {
            launchFailureReporter.report(.flightControl(what: "Could not remove Flight Control.", why: error.localizedDescription))
            return []
        }
    }

    /// The "Set Up Flight Control…" menu action's target — `enableFlywheel`'s sibling for a project
    /// the probe found no `.beads/` in. Bootstraps it first (`FlywheelSetup.initialize`, which also
    /// runs `enable`'s own steps), then marks
    /// the project flywheel-enabled on success. Same failure handling as `enableFlywheel`:
    /// report and leave the flag unset — a repo that only got partway through `initialize`
    /// stays un-enabled rather than being marked ready when it isn't.
    @MainActor
    @discardableResult
    func setupFlywheel(for repo: URL, reportingFailure: Bool = true) async -> String? {
        await turnOnFlightControl(for: repo, failure: "Could not set up Flight Control.", reportingFailure: reportingFailure) {
            try await flywheelSetup.initialize(repo: repo)
        }
    }

    /// The `.beads` store's confirmed watch targets — the SQLite file plus its WAL
    /// sidecar (`docs/superpowers/notes/2026-09-24-observe-command-shapes.md`, "Watch
    /// targets (mtime-gate)"; the same two paths that survived a `br list`/`br ready`
    /// read untouched there, confirmed by a before/after `stat`). The other lanes are the app's own
    /// tabs and file locks (`observeLanes`).
    private static func observeWatchPaths(for project: String) -> [URL] {
        let beadsDir = URL(fileURLWithPath: project, isDirectory: true).appendingPathComponent(".beads")
        return [
            beadsDir.appendingPathComponent("beads.db"),
            beadsDir.appendingPathComponent("beads.db-wal"),
        ]
    }

    /// Starts (idempotently — `FlywheelObserveService.enable` no-ops a second call) the
    /// Observe watcher for a project that just turned `flywheelEnabled` on, and requests
    /// notification authorization the first time ANY project does — see
    /// `hasRequestedFlywheelAuth`'s doc comment for why that is gated rather than
    /// unconditional. Shared by `enableFlywheel(for:)`, `setupFlywheel(for:)` (siblings
    /// that both flip `ProjectSettings.flywheelEnabled`), and the startup replay below
    /// that re-enables every already-flywheel-enabled project after a relaunch.
    private func startObserving(project path: String) {
        observeService.enable(project: path, watchPaths: Self.observeWatchPaths(for: path))
        guard !hasRequestedFlywheelAuth else { return }
        hasRequestedFlywheelAuth = true
        notifier?.requestAuthorization()
    }

    // MARK: Observe (Level 1, read-only)

    /// The shared `selectedSessionID → locate → session.flywheelIdentity` chain every
    /// `focused*` Observe helper below needs — extracted so the three of them (and any
    /// future one) share exactly one place that knows how to find "the identity the
    /// focused tab booted under", rather than three copies that could drift.
    var focusedFlywheelIdentity: FlywheelIdentity? {
        guard let id = selectedSessionID, let at = locate(id) else { return nil }
        return repos[at.repo].sessions[at.session].flywheelIdentity
    }

    /// `RootView`'s mount point: the currently selected tab's projected `Agent`, or nil
    /// when there is no selection, the selected tab never booted under a flywheel
    /// identity, or that identity's project has no live projection (not enabled, or no
    /// poll has landed yet). `FlywheelIdentity.project` IS the standardized project path
    /// — the same key `observeService` stores under — so no separate
    /// `Session.workingDirectory` lookup is needed.
    func focusedObserveAgent() -> FlywheelProjection.Agent? {
        guard let identity = focusedFlywheelIdentity,
              let proj = observeService.projection(forProject: identity.project) else { return nil }
        return proj.agent(for: identity)
    }

    /// The drawer's Assignment lane for the focused tab, when it is a swarm agent.
    func focusedSwarmAssignment() -> SwarmAssignmentDetail? {
        guard let id = selectedSessionID else { return nil }
        return swarmServiceIfBuilt?.assignment(for: id)
    }

    /// `DependencyDAGOverlay`'s mount point: the focused tab's whole-project projection
    /// (every agent/bead/edge the last poll saw), resolved the same way
    /// `focusedObserveAgent()` is. Kept separate from that method rather than having the
    /// overlay derive it from a single agent, since the overlay draws the WHOLE graph.
    func focusedObserveProjection() -> FlywheelProjection? {
        guard let identity = focusedFlywheelIdentity else { return nil }
        return observeService.projection(forProject: identity.project)
    }

    /// The standardized project path backing every Observe helper below that reads or
    /// writes `ProjectSettings` — the focused tab's flywheel identity project, same key
    /// `focusedObserveAgent()`/`focusedObserveProjection()` use.
    private var focusedObserveProjectPath: String? {
        focusedFlywheelIdentity?.project
    }

    /// The shared `(project, agentName) → session` lookup: resolves a flywheel identity
    /// back to the tab that has it, for whichever of this fleet's sessions carries it.
    /// Shared by `selectObserveSession(forBeadID:)` below and `FlightDeckApp`'s
    /// `FlywheelNotifier.route` closure, so a bead/notification resolves to a tab the
    /// same way regardless of caller.
    func session(project: String, agentName: String) -> Session? {
        repos.flatMap(\.sessions).first {
            $0.flywheelIdentity?.project == project && $0.flywheelIdentity?.agentName == agentName
        }
    }

    /// `nil ⇒ drawer open` mirrors `ProjectSettings.drawerCollapsed`'s own doc comment —
    /// `false` (not collapsed) with no focused Observe project, same "nothing to say yet"
    /// default every other per-project read here uses.
    var observeDrawerCollapsed: Bool {
        guard let path = focusedObserveProjectPath else { return false }
        return preferences?.projectSettings(path).drawerCollapsed == true
    }

    /// Read-modify-write via `setProjectSettings`, the store's one write path for
    /// `ProjectSettings` (see that method's doc comment) — matches how `enableFlywheel`/
    /// `setupFlywheel` above flip `flywheelEnabled`. A no-op with no focused Observe
    /// project (nothing to toggle).
    func toggleObserveDrawer() {
        guard let path = focusedObserveProjectPath else { return }
        var settings = preferences?.projectSettings(path) ?? ProjectSettings()
        settings.drawerCollapsed = !(settings.drawerCollapsed == true)
        preferences?.setProjectSettings(path, settings)
    }

    /// The drawer's "open DAG" button. `RootView` presents `DependencyDAGOverlay` off
    /// this flag, sourced from `focusedObserveProjection()` — GUI-verified in Task 13,
    /// not unit-tested (AGENTS.md rule 2: no headless app host to drive it against).
    func presentObserveDAG() {
        observeDAGPresented = true
    }

    /// `DependencyDAGOverlay.onJumpToTab`'s target: the tab belonging to whichever agent
    /// owns `beadID` in the focused project's last-polled projection. Best-effort and
    /// silently a no-op when unresolvable — a bead can be unassigned, or assigned to an
    /// agent with no live tab under this project (never booted, or already closed) —
    /// matching the overlay's own "nothing to jump to" case. GUI-verified in Task 13.
    func selectObserveSession(forBeadID beadID: String) {
        guard let path = focusedObserveProjectPath,
              let projection = observeService.projection(forProject: path),
              let owner = projection.agents.first(where: { $0.bead?.id == beadID })?.name,
              let target = session(project: path, agentName: owner)
        else { return }
        selectSession(target.id)
    }

    /// The drawer's "jump to root cause" button. Computes the SAME root cause
    /// `DependencyDAGOverlay` would show for this project — mirrors that view's
    /// `buildLayout()` (`DependencyDAGOverlay.swift:107-122`) node-set/`statusByBead`
    /// construction exactly, so the drawer's jump target and the DAG's highlighted node
    /// always agree, rather than a cheaper approximation that could disagree with it.
    /// Node/edge geometry (`nodeSize`/`spacing`) is irrelevant to `rootCauseID`, so `.zero`
    /// is correct here. A no-op (selection unchanged) with no focused project, or when the
    /// layout finds no root cause.
    func jumpToObserveRootCause() {
        guard let projection = focusedObserveProjection() else { return }

        var ids = Set(projection.beadsByID.keys)
        for edge in projection.depEdges {
            ids.insert(edge.from)
            ids.insert(edge.to)
        }

        var statusByBead: [String: AgentStatus] = [:]
        for agent in projection.agents {
            if let bead = agent.bead { statusByBead[bead.id] = agent.status }
            statusByBead[agent.name] = agent.status
        }

        let layout = DependencyGraphLayout.layout(beadIDs: Array(ids), edges: projection.depEdges,
                                                    statusByBead: statusByBead, nodeSize: .zero, spacing: .zero)
        guard let rootCauseID = layout.rootCauseID else { return }
        selectObserveSession(forBeadID: rootCauseID)
    }

    /// The Accounts pane's "Sign In" / "Sign In Again" path: an ordinary tab, bound to a
    /// specific account the caller names outright rather than one `launchAccount` would
    /// resolve from project settings — a login is not the project's default agent, it is
    /// whichever account the user just clicked.
    ///
    /// Deliberately bypasses `createSession`'s negotiation entirely rather than routing
    /// through it with an override: a login has no conversation to resume and no title to
    /// give codex, so the ordinary `--session-id … --name …` shape is wrong for it, and
    /// negotiating a codex thread before the account has even authenticated would be actively
    /// harmful — `thread/start` is not what `codex login` is.
    ///
    /// `invocation` is the agent's own `LoginInvocation`: its `command` (`"claude"`,
    /// `"codex login"`) is newline-terminated and typed at the shell, and its `inject`
    /// (`/login`, or nil) is queued for the agent once it is up. The store owns both halves so
    /// no caller has to know which agent it is holding.
    @discardableResult
    func openSignInSession(
        for account: AgentAccount, in directory: String, using invocation: LoginInvocation
    ) -> Session {
        guard ensureTerminalCreatable() else {
            launchFailureReporter.report(.terminalUnavailable(displayAsleep: true))
            // Same un-inserted-`Session` convention as `newSession(in:)`: this bypasses
            // `createSession` entirely (see the doc comment above), so it needs its own guard
            // rather than inheriting one — R1 missed this path.
            return Session(title: "", workingDirectory: directory)
        }
        let session = Session(
            title: nextSessionTitle(), workingDirectory: directory, agent: account.agent,
            accountID: account.id
        )
        let created = addSession(
            session, in: URL(fileURLWithPath: directory, isDirectory: true),
            initialInput: Self.terminated(invocation.command)
        )
        // Queued rather than sent: `inject` needs a composer box on screen, and this tab is a
        // bare shell that has not even started the agent yet — no rule-sandwiched box exists
        // until claude boots, so the gate refuses exactly the case this comment used to worry
        // about by name. The registry scan retries it until the agent is up, or the deadline
        // passes.
        //
        // Deliberately NOT routed through claude's rename channel, which is what this used
        // to do via `ClaudeAdapter.injectRename` (deleted as dead code once nothing reached
        // it): that channel typed `/rename /login` at the tab, and login is not a rename.
        if let inject = invocation.inject {
            pendingPrompts[created.id] = DeferredPrompt(
                text: inject, deadline: now().addingTimeInterval(Self.resumePromptWindow)
            )
        }
        return created
    }

    /// Terminates a command so the shell actually runs it.
    ///
    /// `initial_input` reaches the pty as typed characters and nothing downstream presses
    /// Return — which is why every other producer ends its own string with a newline
    /// (`ClaudeSession.launchCommand`, `resumeCommand`). `LoginInvocation` does not, and the
    /// symptom was a sign-in tab sitting at a prompt with `claude` typed into it forever.
    ///
    /// Normalized here rather than in each adapter's `LoginInvocation` deliberately: an
    /// adapter is asked *what to run*, and a future agent's author has no reason to know the
    /// answer is fed to a pty rather than to `Process`. One consumer cannot forget.
    static func terminated(_ command: String) -> String {
        command.hasSuffix("\n") ? command : command + "\n"
    }

    /// Applies a selection write under the client-selection rule, and the one chokepoint every
    /// `selecting:` parameter in this file funnels through.
    ///
    /// **A command or request arriving from a client must never move the Mac's selected tab.**
    /// Reopening, resuming or creating a tab from the phone is right for ⌘⇧T, ⌘K and ⌘N — the
    /// user is sitting at the desk and asked for exactly that — but a client acting on its own
    /// initiative has no business yanking the desk's focus off whatever is on screen. The
    /// phone's presence badge (`FleetCommand.viewing`) already exists to say "I'm looking at
    /// this one"; that is the channel for a client's own attention, not the desk's selection.
    ///
    /// The one exception this method makes: `selectedSessionID == nil`. With nothing selected
    /// there is no focus to steal, and the alternative is a sidebar showing tabs over an empty
    /// pane — so a client action resolves that exactly as a desk action would.
    ///
    /// One more exception exists outside this method's control: `closeSession` relocates the
    /// selection to `repos.flatMap(\.sessions).first` when a client closes the tab that was
    /// selected — something must be selected once the selected tab is gone, and there is no
    /// meaningful "whatever was on screen" left to preserve. Pre-existing, unavoidable, and out
    /// of scope here; named so the rule above is read against what actually holds rather than
    /// only what this one chokepoint enforces.
    private func select(_ id: UUID, selecting: Bool) {
        guard selecting || selectedSessionID == nil else { return }
        #if DEBUG
        selectionChangeReason = "select(_:selecting:)"
        #endif
        // Recorded like any other selection: the user sees a new tab open, get reopened, or
        // get resumed, so ⌃⌘← returning to whatever they had open before is exactly what they
        // expect — only `restore()`'s silent launch-time selection is not a navigation.
        selectedSessionID = id
    }

    /// The tail every creation shares: file the tab, reveal it, select it, save.
    ///
    /// Split from `insertSession` rather than folded into it because `restore` calls that one
    /// directly — for the reason the un-collapse below spells out.
    ///
    /// - Parameter selecting: whether this creation may move the Mac's selected tab. Defaults
    ///   to today's behaviour — every creation path selects what it just made — because a
    ///   caller at the desk (⌘N, ⌘⇧A, a folder drop) explicitly asked for a new tab and expects
    ///   to land on it. `false` is for a creation a client asked for (the phone's `+`): the
    ///   desk's selection is not this caller's to move. See `select(_:selecting:)`.
    @discardableResult
    private func addSession(
        _ session: Session, in url: URL, initialInput: String, at index: Int? = nil,
        selecting: Bool = true
    ) -> Session {
        let session = insertSession(session, in: url, initialInput: initialInput, at: index)
        // A session landing in a collapsed project is otherwise invisible: `SidebarRow.rows`
        // renders only the header for a collapsed repo, so the new row exists in `repos` but
        // nothing in the sidebar shows it happened. Un-collapsing here — not in
        // `insertSession` — is deliberate: `restore()` calls `insertSession` directly rather
        // than going through `newSession`, precisely so a project's persisted collapsed state
        // survives relaunch undisturbed. Moving this expansion down into `insertSession` would
        // spring every restored collapsed project open on the next launch.
        if let target = indexOfRepo(for: url), repos[target].isCollapsed {
            repos[target].isCollapsed = false
            emit(.projectCollapsed(id: repos[target].id, isCollapsed: false))
        }
        select(session.id, selecting: selecting)
        persist()
        syncGuideStages()
        return session
    }

    /// The next default tab name. One counter for every agent: the number is the tab's
    /// position in this run's history, not the agent's.
    private func nextSessionTitle() -> String {
        sessionCounter += 1
        return "session \(sessionCounter)"
    }

    /// A tab that starts a project is called that, and not by a number, until its plan has a name.
    private func nameOpening(_ session: inout Session) {
        session.title = Self.newProjectTitle
        session.ownTitle = Self.newProjectTitle
    }

    /// Folders Flight Deck made for a product since it was started (`guideFirstTab`).
    var madeFolders: Set<String> = []

    /// A title of Flight Deck's own, which is why the agent is not told.
    func setOwnTitle(_ title: String, of id: UUID) {
        guard let at = locate(id), repos[at.repo].sessions[at.session].title != title else { return }
        repos[at.repo].sessions[at.session].title = title
        repos[at.repo].sessions[at.session].ownTitle = title
        emit(.renamed(id: id, title: title, origin: .agent))
        persist()
    }

    /// The adapter to create a session with, with whatever has to be running behind it
    /// running.
    ///
    /// A caller that installed its own adapter through `overrideAdapter` owns the transport
    /// behind it, so nothing is spawned for it — which is also what keeps the committed test
    /// suite from ever running `codex`.
    private func preparedAdapter(for instance: AgentInstance) async throws -> any AgentAdapter {
        // Counted before the override check, deliberately: what the tests need to assert is
        // that a path *asked* for a running app-server, and a test that let it actually start
        // one would spawn `codex`. One ask is one account's — two logins asking is two.
        if instance.agent.needsRuntimeStart { codexServerRequestsForTesting += 1 }
        // Both codex paths pass through here — creation and restore — and this one still runs
        // when an override adapter short-circuits the lines below. See
        // `startCodexPinReconcilerIfNeeded` for why that matters and why the stack builder is
        // the wrong hook.
        if instance.agent == .codex { startCodexPinReconcilerIfNeeded() }
        if let registered = adapters[instance] { return registered }
        guard instance.agent.needsRuntimeStart else { return adapter(for: instance) }
        if instance.agent == .opencode {
            try await startOpenCode(account: instance.account)
            return makeOpenCodeStackIfNeeded(account: instance.account).adapter
        }
        try await startCodex(account: instance.account)
        return makeCodexStackIfNeeded(account: instance.account).adapter
    }

    /// `adapter` as this tab's conversation must be started or resumed with: a codex or OpenCode
    /// adapter carrying what a guided project's tab is told, and unchanged otherwise. The exception is
    /// a codex account that holds the guide skills, where a thread of any other project is told it is
    /// not guided (`GuideLaunch.standDown`). OpenCode needs none of that: Flight Deck joins only a
    /// server it started itself, and its guided commands carry their own variables.
    /// A copy, because the account's own adapter also serves projects that are not guided.
    private func guiding(_ adapter: any AgentAdapter, for session: Session) -> any AgentAdapter {
        guard preferences?.isGuided(project: session.workingDirectory) ?? false else {
            guard var codex = adapter as? CodexAdapter,
                  codexAccountsHoldingGuideSkills.contains(instance(for: session)) else { return adapter }
            codex.guideEnvironment = GuideLaunch.standDown
            return codex
        }
        if var codex = adapter as? CodexAdapter {
            codex.guideEnvironment = guideEnvironment(for: session)
            codex.guideHooks = codexGuideHooks(codex.guideEnvironment)
            codex.guideOrientation = GuideLaunch.orientation(guidePack: guidePack(), worker: session.isSwarmWorker)
            return codex
        }
        if var openCode = adapter as? OpenCodeAdapter {
            openCode.guideOrientation = GuideLaunch.openCodeOrientation(
                guidePack: guidePack(), environment: guideEnvironment(for: session))
            return openCode
        }
        return adapter
    }

    /// Puts the guide skills in a guided grok or agy tab's home; nil for every other tab. Once per
    /// account each run, since the files change only with the app.
    ///
    /// A creation waits for it. A restored or reopened tab is launched synchronously and cannot, so
    /// there the copy races the agent's own start: two small files against a shell and a CLI booting.
    /// Detached rather than on this actor, which a restore holds until its last tab is launched.
    @discardableResult
    private func copyGuideSkills(for session: Session) -> Task<Void, Never>? {
        guard session.agent == .grok || session.agent == .gemini,
              preferences?.isGuided(project: session.workingDirectory) ?? false,
              !accountIsMissing(for: session) else { return nil }
        let instance = instance(for: session)
        if let copy = guideSkillCopies[instance] { return copy }
        // Brings the owned copy of the pack up to date first: agy's orientation names the skills in it.
        _ = guidePack()
        let install = installHomeGuideSkills, home = home(ofAccount: instance.account, agent: instance.agent)
        let work = Task.detached { await install(instance.agent, home) }
        // Starts only once this actor is free, so the entry it may clear is already there.
        let copy = Task { [weak self] in
            if await !work.value { self?.guideSkillCopies[instance] = nil }
        }
        guideSkillCopies[instance] = copy
        return copy
    }

    /// Puts the guide skills in one account's codex home before its guided tabs start. When none of
    /// `tabs` is guided it installs nothing, and only learns whether an earlier run did, for
    /// `guiding`. `tabs` are all on one account. Not beside `launchSet` in `startCodex`: one account's
    /// stack serves guided and other projects alike, and a home that never runs a guided tab must
    /// not list them. Once installed they stay, in front of every project on the account, so each
    /// skill's first step is `fd-guide brief status` and it stops unless that says guided.
    ///
    /// The daemon may have been up, with its skill list cached, long before this copy, so it is
    /// told to read the folder again; otherwise the orientation would name a skill it cannot see.
    private func settleGuideSkills(for tabs: [Session], using adapter: any AgentAdapter) async {
        guard let instance = tabs.first.map({ self.instance(for: $0) }), let codex = adapter as? CodexAdapter else { return }
        let home = home(ofAccount: instance.account, agent: .codex)
        let guided = tabs.filter { preferences?.isGuided(project: $0.workingDirectory) ?? false }
        guard !guided.isEmpty else {
            // Only a yes is kept: another build, or a shared skills folder, can add them mid-run.
            if codex.sharedSocketPath != nil, !codexAccountsHoldingGuideSkills.contains(instance),
               await codexHomeHoldsGuideSkills(home) {
                codexAccountsHoldingGuideSkills.insert(instance)
            }
            return
        }
        await installCodexGuideSkills(home)
        // Without asking whether the copy landed: one that outlasts its deadline still lands later.
        codexAccountsHoldingGuideSkills.insert(instance)
        await CanvasSkillRefresh.codex(rpc: codex.rpc, shared: codex.sharedSocketPath != nil,
                                       cwds: guided.map(\.transcriptDirectory))
    }

    /// Probes the installed `codex`, spawns its app-server and completes the handshake —
    /// once, however many tabs ask at the same time.
    ///
    /// The version probe runs off the main actor because it spawns `codex --version` and
    /// waits for it, which is a visible hitch where the UI lives. Everything after it is
    /// main-actor work by construction: the transport and the client both are.
    private func startCodex(account: UUID?) async throws {
        if let handshake = codexHandshake[account] {
            try await handshake.value
            if let stack = codexStacks[account] {
                await canvasSkills?.prepare(skillsRoot: CodexDelegateSkill.resolvedHome(stack.transport.home).appendingPathComponent("skills"))
            }
            return
        }
        let stack = makeCodexStackIfNeeded(account: account)
        let task = Task { @MainActor in
            // Bounded, and that matters more here than anywhere else in this method: this
            // task is memoized in `codexHandshake`, so an unbounded probe would hang not
            // just this creation but every codex creation on this account for the rest of
            // the run, all of them awaiting the same wedged task. `verifyHandshake` below was
            // already bounded; the step in front of it was not. See `checkOffMainActor`.
            //
            // The mode is set on `stack.adapter` before `verifyHandshake` runs, not after —
            // every caller of `adapter(for:)` reads `stack.adapter` fresh once this task
            // completes (see the comment there), so there is no window where a caller could
            // observe the stack with the probe done but the mode unset.
            let version = try await CodexVersionProbe.checkOffMainActor()
            stack.adapter.historyMode = CodexVersionProbe.supportsHistoryMode(version) ? "legacy" : nil
            // Same timing and reason as `historyMode`: set before any launch line can be typed.
            // `controlSocket` reaches the adapter separately (its `didSet` and the stack
            // builder); the flags need both, and neither write depends on the other's order.
            stack.adapter.controlAccessSupported = CodexVersionProbe.supportsControlAccess(version)
            stack.adapter.approvalsReviewerSupported = CodexVersionProbe.supportsApprovalsReviewer(version)
            stack.adapter.orientation = AgentOrientation.text(root: AgentOrientation.root())
            // Not from a Debug build: the trust it writes names this build's plugin copy and CLI in
            // the user's real codex config, and the release app's own trust for its hook would then
            // read as modified (the same sharing that keeps Debug from installing skills).
            if !SessionDaemon.isDebugBuild {
                stack.adapter.switchAccountHook = CodexSwitchAccountHook.resolve(
                    script: AgentOrientation.promptHookScript(), cli: RouteShims.bundledCLI(), socket: controlSocket)
            }
            // Here rather than at app launch, so a user who never opens a codex tab never gets
            // a file written into their codex home. It also runs before any of this account's
            // tabs spawns its TUI, so even the first tab starts with the skill on disk. It is
            // off-main and bounded; see `installBundledOffMainActor`.
            await canvasSkills?.prepare(skillsRoot: CodexDelegateSkill.resolvedHome(stack.transport.home).appendingPathComponent("skills"))
            await CodexBundledSkill.installOffMainActor(
                skills: CodexBundledSkill.launchSet, codexHome: stack.transport.home)
            if CodexVersionProbe.isAtLeast(version, minimum: "0.163.0") {
                try await stack.transport.startShared()
                stack.adapter.sharedSocketPath = stack.transport.sharedSocketPath
            } else {
                stack.runtime.nativeDialogs = nil
                stack.adapter.nativeDialogs = nil
                stack.adapter.isStandalone = true
                try stack.transport.start()
            }
            try await CodexProcessTransport.verifyHandshake(stack.rpc)
            // The account daemon may already have loaded threads from before this app run.
            // Refresh only after initialize, on that same daemon, without starting a turn.
            if canvasSkills != nil { await refreshCanvasSkills(account: account, stack: stack) }
            if stack.transport.sharedSocketPath != nil {
                // Restore attached tabs only after initialize: an earlier request is dropped
                // by the unopened transport and would leave its sidebar status idle forever.
                stack.runtime.nativeDialogs = stack.dialogs
            }
        }
        codexHandshake[account] = task
        do {
            try await task.value
        } catch {
            // A failed launch must not poison the store: tearing the stack down means the
            // next attempt — after the user installs or upgrades codex — probes again instead
            // of replaying this failure for the rest of the run.
            //
            // `stopCodex()` rather than nilling the two fields, because the failure can come
            // from `verifyHandshake` — by which point a process is already running. Relying on
            // `CodexProcessTransport.deinit` to reap it would be correctness by retention
            // reasoning two files away, and would break the moment anything took a second
            // strong reference to the transport. `ClaudeRuntime.attach` refuses to lean on
            // exactly that; so does this.
            // The stack THIS attempt built, not whatever is current: a slow failure here can
            // land after a later creation has already replaced it.
            stopCodex(account: account, expected: stack)
            throw error
        }
    }

    func canvasCodexHome(for session: Session) -> URL {
        home(ofAccount: instance(for: session).account, agent: .codex)
    }

    /// Called after materialization/reconciliation, including startup with adopted tabs.
    /// Never builds a stack just to refresh it: only the account's existing connection is used.
    func canvasSkillsReconciled(skillsRoot: URL, changed: Bool, isCurrent: @escaping () -> Bool) {
        guard isCurrent() else { return }
        if CanvasSkill.sameRoot(skillsRoot, ClaudePluginLocation.materializedDirectory.appendingPathComponent("skills")) {
            if changed {
                let tabs = Set(repos.flatMap(\.sessions).filter { $0.agent == .claude }.map(\.id))
                armPluginReload(pluginChanged: true, adopted: tabs.union(pluginReload.stale),
                                stillStale: pluginReload.stale, save: savePluginReloadStale)
            }
            return
        }
        for (account, stack) in codexStacks where CanvasSkill.sameRoot(CodexDelegateSkill.resolvedHome(stack.transport.home).appendingPathComponent("skills"), skillsRoot) {
            Task { @MainActor [weak self, weak stack] in
                guard let self, let stack, self.codexStacks[account] === stack,
                      let handshake = self.codexHandshake[account] else { return }
                // Startup registration can finish while initialize is still in flight. Wait
                // for that SAME handshake; never send skills/list into an unopened transport.
                await Self.refreshCanvasSkillsAfterHandshake({ try await handshake.value }, isCurrent: isCurrent) {
                    guard self.codexStacks[account] === stack else { return }
                    await self.refreshCanvasSkills(account: account, stack: stack, isCurrent: isCurrent)
                }
            }
        }
    }

    /// Shared with the in-memory deferred-handshake regression; no process/stack is built here.
    static func refreshCanvasSkillsAfterHandshake(_ handshake: () async throws -> Void,
                                                  isCurrent: () -> Bool,
                                                  refresh: () async -> Void) async {
        guard isCurrent() else { return }
        do { try await handshake() } catch { return }
        // The same stack can survive a disable while initialize is suspended. Its identity
        // does not authorize a refresh from the superseded enable generation.
        guard isCurrent() else { return }
        await refresh()
    }

    private func refreshCanvasSkills(account: UUID?, stack: CodexStack, isCurrent: () -> Bool = { true }) async {
        guard isCurrent() else { return }
        let cwds = repos.flatMap(\.sessions).filter {
            instance(for: $0) == AgentInstance(agent: .codex, account: account)
        }.map(\.transcriptDirectory)
        let refreshed = await CanvasSkillRefresh.codex(rpc: stack.rpc,
            shared: stack.transport.sharedSocketPath != nil, cwds: cwds, isCurrent: isCurrent)
        if !refreshed && !cwds.isEmpty && isCurrent() {
            NSLog("[CanvasSkill] Codex skill refresh unavailable; if missing, open a new tab or restart the terminal when convenient. Existing sessions were retained.")
        }
    }

    /// Names the cause for the alert, in words rather than in case names.
    ///
    /// Neither default is usable as it stands: `localizedDescription` on a plain Swift error
    /// is "The operation couldn't be completed. (FlightDeck.CodexRPCError error 2.)", and
    /// `String(describing:)` is `transportClosed` — an alert that shows either has told the
    /// user nothing. The one exception is a remote error, whose message comes from codex and
    /// is the most specific thing anyone knows about the failure ("cwd is not trusted").
    ///
    /// `agent` is the agent a launch was for. Without one (a project-setup failure) the default
    /// branch has no agent to name.
    private func launchError(from error: Error, agent: AgentID? = nil) -> AgentLaunchError {
        switch error {
        case let launch as AgentLaunchError:
            return launch
        case CodexRPCError.transportClosed:
            return .prepareFailed("the Codex app-server stopped before it answered.")
        case CodexRPCError.timeout:
            return .prepareFailed("the Codex app-server did not answer in time.")
        case CodexRPCError.remote(_, let message):
            return .prepareFailed(message)
        case CodexRPCError.malformed(let what):
            return .prepareFailed("Codex sent something unusable (\(what)).")
        case let openCode as OpenCodeError:
            return .agentFailed(agent: "OpenCode", why: openCode.errorDescription ?? String(describing: openCode))
        default:
            let why = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            return agent.map { .agentFailed(agent: $0.displayName, why: why) } ?? .prepareFailed(why)
        }
    }

    /// Every SYNCHRONOUS user-facing claude tab-creation entry point's actual routing —
    /// `newSessionBelowActive`, `addProject` (and therefore `acceptDroppedURLs` and
    /// `addProjectFromMenu`), `newSession(inProject:)` (the phone's plain `+` tap) and
    /// `ProjectHeaderRow`'s context-menu "New Session" — funnels through here rather than
    /// calling `newSession(in:)` directly, so the flywheel branch lives in exactly one place.
    /// `createFromMenu(agent:)` and the New Session dropdown are NOT among these: Task 12
    /// already routes every agent, claude included, through `createSession(agent:in:)`, so
    /// they already boot an identity and need no change here.
    ///
    /// A flywheel-enabled project (`ProjectSettings.flywheelEnabled == true`) is rerouted to
    /// `createSession(agent: .claude, ...)`, which names the tab's agent, so a synchronously
    /// created tab gets `AGENT_NAME` too, instead of being the one claude tab a flywheel
    /// project's pre-commit guard cannot identify. Every other project takes the exact
    /// existing synchronous `newSession(in:)` call, unchanged.
    ///
    /// Fire-and-forget for the flywheel branch: `createSession` is `@MainActor async` and this
    /// stays synchronous — matching every caller above, none of which can afford to await
    /// (`newSessionBelowActive`'s own ⌘N heritage cannot suddenly block; `addProject` backs a
    /// `dropDestination` closure that must answer immediately) — so the `Task` below files the
    /// tab once `createSession` gets to it, and this returns before that happens.
    /// The `Session` handed back for that branch is the same un-inserted draft convention
    /// `newSession(in:)` itself uses on a refusal (see its own doc comment): nothing is in
    /// `repos` yet, so a caller that only checks non-nil (`acceptDroppedURLs`'s
    /// `dropDestination`) still reads success, and a caller that discards the result
    /// (`ProjectHeaderRow`'s button) is unaffected either way.
    @discardableResult
    func newClaudeTab(
        in url: URL, at index: Int? = nil, account: UUID? = nil, selecting: Bool = true
    ) -> Session {
        guard preferences?.projectSettings(url.path).flywheelEnabled == true else {
            return newSession(in: url, at: index, account: account, selecting: selecting)
        }
        Task {
            _ = await createSession(
                agent: .claude, in: url.path, at: index, account: account, selecting: selecting
            )
        }
        return Session(title: "", workingDirectory: url.path)
    }

    /// ⌘N. Creates a session in the ACTIVE session's project, directly below it, and
    /// activates it. Returns nil when nothing is active — the caller routes that case to
    /// `addProject` instead (see `SessionCreateAction`).
    @discardableResult
    func newSessionBelowActive() -> Session? {
        guard let activeID = selectedSessionID, let at = locate(activeID) else { return nil }
        let active = repos[at.repo].sessions[at.session]
        let url = URL(fileURLWithPath: active.workingDirectory, isDirectory: true)
        return newClaudeTab(in: url, at: at.session + 1)
    }

    /// ⌘⇧A and folder drops. A new folder becomes a project; a known one gains another
    /// session. Either way the new session is appended to its project and activated.
    ///
    /// - Parameter selecting: whether the new session may become the Mac's selection.
    ///   Defaults to true, unaffected for every desk caller here (⌘⇧A, a folder drop,
    ///   `createFromMenu`'s fallbacks). `openConversation`'s project-row branch passes its own
    ///   `selecting` through when it lands here for a project new to the sidebar — without
    ///   this, that branch would only be half-gated: the existing-repo side already honours
    ///   `selecting`, but this side would still select unconditionally through `newSession`'s
    ///   own default. See `select(_:selecting:)`.
    @discardableResult
    func addProject(at url: URL, selecting: Bool = true) -> Session {
        knownProjects?.record(url.path)
        return newClaudeTab(in: url, selecting: selecting)
    }

    /// The ⌘N / sidebar-button action. Routes to Add Project when nothing is open, which is
    /// why the menu item can stay enabled in both states.
    @discardableResult
    func createFromMenu(chooseFolder: () -> URL? = { FolderPicker.choose() }) -> Session? {
        switch SessionCreateAction.forState(hasProjects: !repos.isEmpty) {
        case .newSession:
            if let created = newSessionBelowActive() {
                return created
            }
            // `newSessionBelowActive` needs a selection, not just a non-empty `repos` — and
            // selection can be nil with sessions still present (e.g. clicking below the last
            // row in the sidebar's List clears it). Prefer the project the user was last
            // working in, *including* when it is now empty; only fall back to an arbitrary
            // project if we have never had one, and only prompt when nothing is open.
            if let url = lastActiveProjectURL, indexOfRepo(for: url) != nil {
                return addProject(at: url)
            }
            if let first = repos.first {
                return addProject(at: first.url)
            }
            guard let url = chooseFolder() else { return nil }
            return addProject(at: url)
        case .addProject:
            guard let url = chooseFolder() else { return nil }
            return addProject(at: url)
        }
    }

    /// The per-agent ⌘N action Task 12's per-slot menu items and the sidebar button both
    /// call. Mirrors `createFromMenu()`'s routing (the active session's project, else the
    /// last active project, else the first, else a chosen folder) but goes through the async
    /// `createSession(agent:in:)` rather than the synchronous claude-only `newSession`,
    /// because that is the only path able to start codex. Kept separate from the plain
    /// `createFromMenu()` above rather than folding an `agent` parameter into it, so every
    /// existing claude-only call site — and the regression suite pinning it — is untouched.
    ///
    /// `account`, when given, is the New Session dropdown's chosen login (Task 14) rather than
    /// this project's resolved default — threaded straight through to `create`/`createSession`,
    /// which is where it actually overrides `launchAccount`'s resolution.
    @discardableResult
    func createFromMenu(
        agent: AgentID, chooseFolder: () -> URL? = { FolderPicker.choose() }, account: UUID? = nil
    ) async -> Session? {
        switch SessionCreateAction.forState(hasProjects: !repos.isEmpty) {
        case .newSession:
            // A project view outranks the session selected behind it, for the reason
            // `renamableSessionID` gives: that session is not what the user is looking at.
            if let viewed = viewedProjectURL {
                return await create(agent, in: viewed.path, account: account)
            }
            if let activeID = selectedSessionID, let at = locate(activeID) {
                let active = repos[at.repo].sessions[at.session]
                return await create(agent, in: active.workingDirectory, at: at.session + 1, account: account)
            }
            if let url = lastActiveProjectURL, indexOfRepo(for: url) != nil {
                return await create(agent, in: url.path, account: account)
            }
            if let first = repos.first {
                return await create(agent, in: first.url.path, account: account)
            }
            guard let url = chooseFolder() else { return nil }
            return await create(agent, in: url.path, account: account)
        case .addProject:
            guard let url = chooseFolder() else { return nil }
            return await create(agent, in: url.path, account: account)
        }
    }

    /// `createSession`'s `Result` collapsed to the `Session?` shape the menu/button want —
    /// a failure already reported itself through `launchFailureReporter` inside
    /// `createSession`, so there is nothing left for the caller to do with it but stop.
    private func create(
        _ agent: AgentID, in path: String, at index: Int? = nil, account: UUID? = nil
    ) async -> Session? {
        guard case .success(let id) = await createSession(agent: agent, in: path, at: index, account: account)
        else { return nil }
        return session(for: id)
    }

    /// ⌘⇧A. Always prompts, regardless of what is open.
    @discardableResult
    func addProjectFromMenu(chooseFolder: () -> URL? = { FolderPicker.choose() }) -> Session? {
        guard let url = chooseFolder() else { return nil }
        return addProject(at: url)
    }

    /// Folder drop. Each URL becomes a project with one session; the last is activated.
    /// A file resolves to its containing folder, so dropping a file out of a repo adds
    /// that repo — see `SessionCreateAction.projectDirectory(for:)`.
    @discardableResult
    func acceptDroppedURLs(_ urls: [URL]) -> Session? {
        var last: Session?
        for url in urls {
            last = addProject(at: SessionCreateAction.projectDirectory(for: url))
        }
        return last
    }

    /// Shared by `newSession` and `restore`. `initialInput` is the only difference:
    /// a fresh session starts `claude`, a restored one resumes it.
    ///
    /// `url` decides only which project the tab is filed under. Both the shell's cwd and the
    /// watcher come from `session.transcriptDirectory`, and deliberately from the same field:
    /// `ClaudeSession.resumeCommand` runs `claude --resume <id>` in the shell's cwd and
    /// `claude` derives the transcript path from that same cwd, so the two disagreeing means
    /// watching a file the process it just started will never write. They differ from `url`
    /// for one caller — `restore`, rebuilding a tab that was last writing somewhere other
    /// than its project, a worktree being the usual reason — where
    /// starting the shell at the project would make `--resume` find no conversation and fall
    /// through to its `|| claude --session-id <id>` branch, losing the history.
    @discardableResult
    private func insertSession(
        _ session: Session, in url: URL, initialInput: String, at index: Int? = nil,
        deferSurface: Bool = false
    ) -> Session {
        var session = session
        let repoIndex: Int
        if let existing = indexOfRepo(for: url) {
            repoIndex = existing
            // See `recordedProject`. Where the agent runs is `transcriptDirectory`, which stays: claude
            // finds a conversation by that exact path.
            session.workingDirectory = repos[existing].url.path
        } else {
            repos.append(Repo(url: url))
            repoIndex = repos.count - 1
            // Detected once, here at add-time, not on the spawn hot path: a repo whose `.beads`
            // marks it as a flywheel project gets cached so the opt-in menu item
            // (`flywheelSuggestion(for:)`) can offer setup without re-probing the filesystem on
            // every render. Without its hooks, which take git to read: this is the main actor, and
            // a launch comes here once per project.
            let status = FlywheelProjectProbe.withoutHooks(of: url)
            if status.isFlywheelProject {
                flywheelSuggestions[Self.flywheelStandardizedKey(url.path)] = status
            }
            // Emitted here, before the session goes in, so a client never receives a
            // `sessionAdded` naming a project it has not been told about.
            emit(.projectAdded(
                FleetProjection.project(
                    repos[repoIndex], statuses: statuses, unread: unreadIdle,
                    backgroundWork: backgroundWorkSessions,
                    openPromptCalls: openPromptCalls, apiErrors: apiErrors,
                    planGates: planGates,
                    subagentTrees: subagentTrees, openPromptAgents: openPromptAgents,
                    openPromptOffers: openPromptOffers
                ),
                at: repoIndex
            ))
        }
        // `index` is a position within this repo's sessions; out-of-range falls back to
        // appending so a stale index can never trap.
        let insertedAt: Int
        if let index, index >= 0, index <= repos[repoIndex].sessions.count {
            repos[repoIndex].sessions.insert(session, at: index)
            insertedAt = index
        } else {
            repos[repoIndex].sessions.append(session)
            insertedAt = repos[repoIndex].sessions.count - 1
        }
        emit(.sessionAdded(wire(session), project: repos[repoIndex].id, at: insertedAt))

        // The caller builds this tab's terminal (and starts its watcher) itself, later — see
        // `rebuildLostTeleportWorktree`. Until then the tab has no surface, which every caller
        // already treats as "not yet", as for the teardown case below.
        if deferSurface { return session }

        let orphaned = accountIsMissing(for: session)
        // A reopen of a tab whose close is still tearing down: build its terminal only once
        // that has finished, or the teardown kills it (see `pendingTeardowns`). Until then the
        // tab has no surface, which every caller already treats as "not yet".
        if let teardown = pendingTeardowns[session.id] {
            let id = session.id
            deferredSurfaceBuilds[id] = Task { [weak self] in
                await teardown.task.value
                self?.deferredSurfaceBuilds[id] = nil
                guard let self, self.makeAttachSurface(id: id, typed: initialInput) != nil else { return }
                self.report(self.terminalSize, to: id)
                self.provider?.tick()
            }
            if !orphaned { startWatching(tabID: session.id) }
            return session
        }

        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = session.transcriptDirectory
        // `nil` when unset: `withCValue` already maps that to `0`, meaning "inherit
        // libghostty's configured default" — the same thing a never-touched size means.
        config.fontSize = preferences?.preferences.terminalFontSize
        let shell = preferences?.resolvedShell() ?? ShellResolver.resolve()
        do {
            try daemon.ensureDirectory()
            let live = daemonControl.isLive(session.id)
            attachedToLiveDaemon[session.id] = live
            let plan = try LaunchPlan.decide(
                sessionID: session.id, isLive: live, shell: shell,
                resumeOrLaunch: initialInput, daemon: daemon
            )
            config.command = plan.command
            config.initialInput = plan.typed
        } catch {
            // Graceful degradation: fd-abduco not resolvable (e.g. no app bundle in the
            // unit-test host). Fall back to today's non-detached behavior so nothing breaks.
            config.command = shell
            config.initialInput = initialInput
        }
        // The account is what actually makes this tab run as its login: the shell libghostty
        // forks below inherits these, and the agent reads its home out of one of them. Every
        // creation path and `restore` funnel through here, so a restored tab is relaunched as
        // the account it was created with rather than as today's default.
        //
        // A tab whose login has been deleted gets no variable at all, rather than the
        // built-in home `account(for:)` would otherwise collapse its dangling id to. Nothing
        // is typed into it either (`restore` passes an empty `initialInput`), so this shell
        // starts no agent — and a surface configuration can only *set* a variable, never
        // unset one, so "no variable" is the strongest refusal available here.
        config.environmentVariables = launchEnvironment(
            for: session, adapter: adapter(for: instance(for: session)), orphaned: orphaned
        )
        if attachedToLiveDaemon[session.id] != true { copyGuideSkills(for: session) }
        // Wrapped so the registry can identify the shell libghostty forks for this surface;
        // libghostty exposes no pid of its own. The identification finishes asynchronously,
        // after `makeSurface` returns — see `SurfaceProcessRegistry`.
        surfaceBuiltAt[session.id] = now()
        let created = processRegistry.record(for: session.id) { provider?.makeSurface(config) }
        if let surface = created {
            surfaces[session.id] = surface
            // TEMPORARY DIAGNOSTIC INSTRUMENTATION — see `selectedSessionID`'s `didSet` above.
            #if DEBUG
            surface.debugSessionID = session.id
            #endif
        }
        // Before `tick()`, and before anything can be typed at the shell: `ghostty_surface_new`
        // has already forked the child, and until this lands it is talking to libghostty's
        // placeholder 800x600 *pixel* grid — about 50 columns on a 2x display. Anything the
        // child prints in that window is hard-wrapped there for good, because reflow can only
        // rejoin rows the terminal soft-wrapped, not rows the program broke itself.
        //
        // That reasoning covers the case where a surface was actually created. The call is left
        // outside the `if let surface` above anyway: when `makeSurface` returns nil — no provider
        // at all, or a creation that failed — there is no forked child to protect, and `report`
        // finds no surface for this id and does nothing. Keeping it unconditional costs a
        // dictionary lookup and keeps `report(_:to:)` the single place a size leaves this class,
        // which is also what lets `sizeReporterOverride` observe creation-time sizing in tests,
        // where every surface is nil.
        report(terminalSize, to: session.id)
        provider?.tick()

        // Not for an orphaned tab: observation has to agree with the launch, and this one was
        // not launched. Watching would attach it to the built-in account's registry and
        // transcripts — the very substitution refused two dozen lines up — and report a status
        // glyph and a title for a shell running nothing.
        if !orphaned { startWatching(tabID: session.id) }
        return session
    }

    /// Rebuilds sessions from the last run. Returns false when there was nothing to
    /// restore, which is the caller's signal to seed a first session instead.
    /// Sessions whose working directory has since disappeared are dropped rather
    /// than resurrected as broken terminals.
    ///
    /// That drop is harsher for a project than for a session: a session with a missing
    /// directory is just not rebuilt, but an *empty* project (nothing left in it but its own
    /// record in `SessionSnapshot.projects`) whose directory is missing is skipped entirely in
    /// pass one below, and the `persist()` at the end of this method then writes a snapshot
    /// that no longer mentions it. A project on an unmounted external or network volume is
    /// therefore not merely hidden until the volume returns — it is permanently forgotten by a
    /// single launch that happens to occur while the volume is offline. This matches the
    /// long-standing behavior for sessions and is not being changed here; a future fix would
    /// need to distinguish "genuinely deleted" from "temporarily unreachable" before pruning an
    /// empty project.
    ///
    /// Kept internal rather than `private`: `SessionPersistenceTests` calls it directly
    /// to exercise restore in isolation, and `@testable import` only lifts `internal`
    /// access — a `private` method stays invisible even to `@testable` callers outside
    /// this file. Idempotency is guarded instead, on `repos.isEmpty`: a second call
    /// (there is no production path that makes one, but nothing stops a test or a
    /// future caller from trying) would otherwise re-insert every restored session on
    /// top of the ones already there.
    @discardableResult
    func restore(
        directoryExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> Bool {
        guard repos.isEmpty else { return false }
        guard let snapshot = persistence?.load() else { return false }
        // Before anything reconciles: the restore's own pin pass must already know every thread
        // a tab held last run, closed tabs' included.
        codexThreadsEverPinned.formUnion(snapshot.codexThreadsEverPinned ?? [])
        // Every saved tab's, one whose folder has gone included: its agent may still hold a task.
        agentNamesThisRun.formUnion(snapshot.sessions.compactMap(\.flywheelAgentName))

        // Above the emptiness guard on purpose. That guard returns early when the last run ended
        // with every session closed, and `SessionStore.init` answers a false return by calling
        // `seedInitialSession()` — which creates a surface that needs this size just as much as a
        // restored one does.
        if let size = snapshot.terminalSize,
           Self.plausibleTerminalDimension.contains(size.width),
           Self.plausibleTerminalDimension.contains(size.height) {
            terminalSize = CGSize(width: size.width, height: size.height)
        }

        // Projects outlive their sessions, so a snapshot can legitimately carry projects and
        // no sessions — the state you get after closing every session but no project. The
        // old "no sessions means nothing to restore" guard would have discarded it.
        let recorded = snapshot.projects ?? []
        guard !snapshot.sessions.isEmpty || !recorded.isEmpty else { return false }

        sessionCounter = snapshot.sessionCounter

        // One deadline for the whole restore, not one per session: they all resume together,
        // and staggering them by loop position would be noise.
        let autoResume = preferences?.autoResumesRunningSessions ?? false
        let promptDeadline = now().addingTimeInterval(Self.resumePromptWindow)

        // Pass one: seed the projects, in the recorded order, so the sessions below land in
        // existing repos rather than conjuring them in encounter order.
        for project in recorded where directoryExists(project.path) {
            let url = URL(fileURLWithPath: project.path, isDirectory: true)
            guard indexOfRepo(for: url) == nil else { continue }
            repos.append(Repo(url: url, isCollapsed: project.isCollapsed))
        }

        // Codex tabs whose resume command has not been typed yet. Collected rather than
        // handled in the loop because settling each one is `async` and this is not.
        var deferredCodexResumes: [UUID] = []

        // The agents that lost at least one tab to a deleted login. Collected rather than
        // reported in the loop so a login that took six tabs with it raises one alert.
        var orphanedAgents: Set<AgentID> = []

        // The accounts whose folder is signed in as someone else and so left tabs un-resumed
        // below: one sheet for them, not one per tab, for the reason above.
        var guardedAccounts: Set<UUID> = []

        // The branches with a tab that will not start, and why, for one alert each.
        var refusedLanes: [String: String] = [:]

        // Re-read every login before a single tab is resumed on one: a `/login` as somebody
        // else may have happened while Flight Deck was not running.
        reconcileAccountIdentities()

        // Wake a sleeping display before building a single surface. libghostty needs a
        // drawable to create one (see `DisplayInspecting`), and without it every restored tab
        // comes up inert: the 2026-09-30 release swap relaunched with the screen off and all
        // 61 tabs failed `ghostty_surface_new` ("invalid display count (0)"), leaving an empty
        // deck in front of agents that were still running inside their daemons.
        //
        // This deliberately reverses the display-wake spec's "restore stays non-waking", and
        // differs from `seedInitialSession`'s `.never` for a reason: seeding is the app
        // starting, and refusing it costs one home tab nobody asked for; restoring is bringing
        // back the whole fleet, and refusing costs every tab. Lighting the screen briefly on an
        // unattended relaunch is the cheaper failure.
        //
        // Once, up front, not per tab: one wake covers the whole synchronous loop below. The
        // result is ignored on purpose — a failed wake still restores every tab, inert, rather
        // than dropping them; a tab that vanishes at relaunch is its own bug, and Restart
        // Terminal (`respawnSurface`) remains the remedy. Gated on there being a session to
        // rebuild, so a snapshot of bare projects never wakes anything.
        if snapshot.sessions.contains(where: { directoryExists($0.workingDirectory) }) {
            _ = ensureTerminalCreatable()
        }

        // An older build saves no lane. The swarm's record still has it, and the swarm is not up yet.
        let lanes = snapshot.sessions.contains { $0.swarmAgent == true && $0.lane == nil } ? savedLanes() : [:]

        // Pass two: file the sessions. `insertSession` appends a repo for any working
        // directory pass one did not cover, which is what keeps a v1 snapshot working.
        for entry in snapshot.sessions where directoryExists(entry.workingDirectory) {
            let savedLane = entry.lane ?? lanes[entry.id]
            let url = URL(fileURLWithPath: entry.workingDirectory, isDirectory: true)
            let conversationID = entry.pinnedConversationID ?? entry.id
            // Absent means the snapshot predates the split, when the one field meant both.
            let recorded = entry.transcriptDirectory ?? entry.workingDirectory
            // A worktree deleted between runs takes the tab's transcript directory with it.
            // The resumed `claude` is started in the project instead (see `insertSession`)
            // and will write its transcript there, so the tab has to be rebuilt as a
            // project-directory session outright — leaving the dead path in place would
            // start the watcher on a transcript nobody writes, persist it back out, and
            // leave the tab without titles or sub-agent counts until the first registry
            // tick happened to retarget it.
            //
            // A lane's tab has only its worktree to go back to, and no other folder (`readyInLane` below).
            let transcriptDirectory = directoryExists(recorded) ? recorded : savedLane?.worktree ?? entry.workingDirectory
            var session = Session(
                id: entry.id,
                title: entry.title,
                workingDirectory: entry.workingDirectory,
                transcriptDirectory: transcriptDirectory,
                pinnedConversationID: conversationID,
                agent: entry.agent ?? .claude,
                accountID: entry.accountID,
                transcriptPath: entry.transcriptPath,
                flywheelIdentity: entry.flywheelAgentName.map {
                    FlywheelIdentity(agentName: $0,
                        project: URL(fileURLWithPath: entry.workingDirectory, isDirectory: true).standardizedFileURL.path)
                },
                cloudSessionID: entry.cloudSessionID.map(CloudSessionID.init(rawValue:))
            )
            session.launchOverrides = entry.launchOverrides
            session.swarmAgent = entry.swarmAgent ?? false
            session.lane = savedLane
            session.intake = entry.intake
            session.ownTitle = entry.ownTitle
            // Seeded from every restored codex pin, orphaned tabs included — see
            // `codexThreadsEverPinned`. An orphan is exactly the case that matters: it never
            // resumes and never re-pins, so this is the only chance to record the thread it
            // is holding, and a neighbour in the same directory must not be handed it.
            if session.agent == .codex { codexThreadsEverPinned.insert(conversationID) }
            // A tab whose login has been deleted since the last run. Rebuilt, but never
            // resumed — see `accountIsMissing`. The tab still appears, because a tab that
            // vanishes at relaunch is its own bug: the user has to be able to see which tabs
            // this affected, read their titles, and close them. What it does not get is a
            // resume command typed into its shell, an account variable naming somebody else's
            // home, a watcher, or an auto-resume prompt — `insertSession` asks the same
            // question for the last two, so every one of those refusals is made from one
            // predicate rather than from a flag passed around.
            let orphaned = accountIsMissing(for: session)
            if orphaned { orphanedAgents.insert(session.agent) }
            // Codex's resume text is deferred, and only codex's. `binding(for:)` is a pure
            // read of the pin — codex's own doc calls its contract "identity already
            // settled" — so it cannot tell a thread that still exists from one the user
            // deleted or archived between launches, and typing `codex resume <gone>` here
            // would open the tab onto an error instead of a session. `resumeRestoredCodex`
            // settles that against the app-server and types the command afterwards. Claude
            // needs none of it: its resume command carries `--resume || --session-id`.
            //
            // An orphaned codex tab is left out of that list rather than deferred into it:
            // settling it would spawn an app-server for a login that no longer exists.
            let deferred = session.agent.negotiatesIdentity
            // The agent never stopped: `fd-abduco` still has its shell attached and running,
            // so there is nothing to resume and nothing to nudge. Same probe `insertSession`
            // makes below (through `LaunchPlan.decide`) — this is the one that decides whether
            // a resume string is worth building at all, keyed on the tab's own id exactly as
            // the daemon is. Agent-agnostic on purpose: a live Codex shell is exactly as
            // "already running" as a live Claude one, and neither reads the daemon's answer
            // differently.
            let isLive = daemonControl.isLive(entry.id)
            // A tab whose login's folder is signed in as someone else now. Rebuilt and left
            // un-resumed, like an orphan, but NOT an orphan: its shell keeps the account's
            // variable, so a `claude` typed by hand still runs in the right home. A tab whose
            // agent is still running inside its daemon is "not interrupted" and needs nothing.
            let guarded = !orphaned && !isLive && accountIsMismatched(for: session)
            if guarded, let id = preferences?.resolvedAccountID(for: session.agent, in: session.accountID) {
                guardedAccounts.insert(id)
            }
            // An agent that still runs stays where it is, gone folder or not.
            var isRefused = false
            if !isLive, let lane = session.lane {
                session.transcriptDirectory = recorded
                let ready = readyInLane(session, directoryExists: directoryExists)
                session = ready.session
                if let why = ready.refusal {
                    isRefused = true
                    notStarted[session.id] = why
                    refusedLanes[lane.branch] = why
                }
            }
            if deferred, !orphaned, !guarded, !isRefused { deferredCodexResumes.append(session.id) }
            // `--plugin-dir` is claude's alone; codex picks its skill up from `CODEX_HOME`,
            // which `CodexDelegateSkill` keeps current without a command.
            if isLive, !orphaned, session.agent == .claude { adoptedClaudeTabs.insert(entry.id) }
            // A teleported tab that lost its worktree is the exception to the project-directory
            // fallback above: it keeps the path it lost, gets no terminal yet, and
            // `rebuildLostTeleportWorktree` brings the worktree back and resumes or teleports
            // there. Falling back would run claude in the main checkout.
            var rebuildsWorktree = false
            if !orphaned, !deferred, !isLive {
                var lost = session
                lost.transcriptDirectory = recorded
                if teleportWorktreeIsLost(lost, directoryExists: directoryExists) {
                    session = lost
                    rebuildsWorktree = true
                }
            }
            // A teleported tab whose transcript was never written: see `teleportRelaunchCommand`.
            // Live, it is still running that teleport and only its `/rename` is owed again —
            // the one queued last run died with that run.
            let unmaterialised = orphaned || deferred || rebuildsWorktree
                ? nil : teleportRelaunchCommand(for: session)
            let reteleport = isLive ? nil : unmaterialised
            let initialInput: String
            if orphaned || guarded || deferred || isLive || rebuildsWorktree || isRefused {
                initialInput = ""
            } else if let reteleport {
                initialInput = reteleport
            } else {
                // Built here rather than above the branch so an orphaned tab does not
                // memoize an adapter — and a status watcher behind it — for the built-in
                // account its stored id wrongly collapses to.
                let adapter = adapter(for: instance(for: session))
                initialInput = adapter.resumeCommand(
                    // The binding carries the pinned conversation, not the tab's own id — a
                    // tab that resumed an existing conversation must keep following that one
                    // across relaunches.
                    adapter.binding(for: session),
                    session,
                    // Resolved per entry, from that entry's own *project* directory rather
                    // than from wherever `claude` was writing, so a restored session picks
                    // up its project's overrides rather than the first repo's — and a
                    // session restored inside a worktree still gets its project's, which
                    // resolving from the transcript directory would silently lose.
                    options(for: session, project: entry.workingDirectory)
                )
            }
            insertSession(session, in: url, initialInput: initialInput, deferSurface: rebuildsWorktree || isRefused)
            if rebuildsWorktree { rebuildLostTeleportWorktree(session.id) }
            if unmaterialised != nil { queueTeleportRename(session.id) }
            // Seeded here rather than after the loop so it covers exactly the sessions that
            // were actually rebuilt — a session whose directory has gone has no row to draw a
            // mark on. Before the `selectedSessionID` assignment below on purpose: its
            // `didSet` clears the mark for the tab you land on, which is correct.
            if entry.unread == true { setUnread(entry.id, true) }

            // Migrates the pre-decomposition `"shell"` string, and prefers the explicit new
            // field when the file has one — see `restoredActivity` and `isResumable`.
            let restored = Self.restoredActivity(fromPersisted: entry.activity)
            let hasBackgroundWork = entry.hasBackgroundWork ?? restored.hasBackgroundWork
            // Seeded here rather than waiting for the next registry tick, so the sidebar
            // badge survives a relaunch — but NOT for `setUnread`'s reason just above. This
            // insert emits nothing and self-corrects nothing; it is safe only because
            // `emit()` early-returns while `replicator == nil`, and `FleetService` attaches
            // the replicator after `SessionStore.init` — and therefore after this whole
            // `restore()` — has already run. Moving this insert to run after that wiring
            // would need it to emit like `setUnread` does.
            if hasBackgroundWork { backgroundWorkSessions.insert(entry.id) }
            // Assigned directly rather than through `setAPIError`, for exactly the reason the
            // `backgroundWorkSessions` insert above is: this runs inside `SessionStore.init`,
            // before `FleetService` attaches the replicator, so an emit here would go nowhere.
            // Moving it after that wiring would require it to emit.
            //
            // Re-armed through `armed(_:for:attempt:)` rather than carried over verbatim: the
            // persisted schedule is stale by definition (its `nextRetryAt` is a timestamp from
            // the previous run, almost always already past), so keeping it would fire every
            // restored tab's nudge on the very first maintenance tick. `armed` overwrites both
            // `retryAttempt` and `nextRetryAt` on every path — including the refusal path,
            // where it strips them — so there is no need to clear them by hand first.
            //
            // `attempt: retryBackoff.count + 1` re-arms at the FLOOR, not rung 1: a relaunch is
            // not evidence the API recovered, and rung 1 would burst-type a resume into every
            // restored tab ~30s after launch. `Self.retryBackoff.count + 1` is exactly the
            // attempt `retryDelay` maps to the floor — see `retryDelay`'s own clamp — so if
            // that ladder ever grows a rung, this stays pinned to the floor without editing.
            //
            // `armed` calls `session(for: id)` and refuses when the session cannot be located.
            // That resolves here because `insertSession` a few lines up already appended this
            // exact `entry.id` to `repos` earlier in this same loop iteration — confirmed by
            // reading `insertSession` (it unconditionally appends before returning) and by a
            // restart test below that fails with an unarmed error if this call is ever moved
            // ahead of `insertSession`.
            if let error = entry.apiError {
                apiErrors[entry.id] = armed(error, for: entry.id, attempt: Self.retryBackoff.count + 1)
            }

            // `!orphaned`: offering to continue a tab that cannot be launched at all would
            // put the wrong-login resume one click behind a prompt the app raised itself.
            //
            // `textChannel`: this queue ends at `inject`, which types into a live TUI, so a
            // tab whose terminal this build cannot read must never get an entry in it. That is
            // the same failure `rename` records as the near-miss which justifies the codex
            // caution everywhere else — text queued against a pty, retried every registry
            // tick, waiting to match something and paste itself into a live session — and this
            // path simply predates the caution. It is reachable, not theoretical: codex emits
            // `.busy` on `task_started` and `.idle` on `task_complete`, and the 120-second
            // window is driven by the claude registry tick.
            //
            // After `!orphaned` on purpose: the ordering costs an orphaned codex tab nothing,
            // and it keeps this gate from being the thing that first asks about an agent.
            //
            // `!isLive`: "Keep going" exists to nudge an agent the restart actually stopped.
            // One still attached inside `fd-abduco` never stopped — it has been sitting there,
            // possibly finishing the very work `activity` describes, since before this launch
            // began — and pasting a nudge at it answers a question nobody asked.
            //
            // `teleportTranscriptExists`: a teleport tab with no transcript is owed exactly one
            // line, its `/rename`, and "Keep going" would start a model turn nobody asked for —
            // in the main checkout, when its worktree has gone.
            if autoResume, !orphaned, !guarded, !isLive, !isRefused, teleportTranscriptExists(session),
               session.agent.textChannel != nil,
               let activity = restored.activity,
               Self.isResumable(activity: activity, hasBackgroundWork: hasBackgroundWork) {
                pendingPrompts[entry.id] = DeferredPrompt(
                    text: Self.resumePrompt, deadline: promptDeadline
                )
            }
        }

        // One alert per agent, not per tab: a deleted login usually takes several tabs with
        // it, and five identical sheets is not five times the information. Ordered by
        // `allCases` so two agents produce the same two alerts in the same order every run.
        for agent in AgentID.allCases where orphanedAgents.contains(agent) {
            launchFailureReporter.report(.accountMissing(agent.displayName))
        }
        for (branch, why) in refusedLanes.sorted(by: { $0.key < $1.key }) {
            launchFailureReporter.report(Self.laneError(branch, why))
        }
        presentResumeRefusal(forAccounts: guardedAccounts)

        let restoredIDs = repos.flatMap(\.sessions).map(\.id)
        // Every session this run actually rebuilt is now known, so any daemon whose socket
        // outlived that set belongs to a tab this run has no other way of finding — see
        // `reconcileDaemons`.
        reconcileDaemons(restored: Set(restoredIDs))
        #if DEBUG
        selectionChangeReason = "restore()"
        #endif
        // Loaded BEFORE the assignment below: its `didSet` persists, and with the history
        // still empty that save would overwrite last run's stacks on every launch.
        selectionHistory = snapshot.selectionHistory ?? SelectionHistory()
        isSuppressingHistory = true
        selectedSessionID = snapshot.selectedSessionID.flatMap {
            restoredIDs.contains($0) ? $0 : nil
        } ?? restoredIDs.first
        isSuppressingHistory = false
        persist()
        // Started only when a codex tab actually came back, which is what keeps the app-server
        // lazy: a user who restores nothing but claude tabs must never have `codex` spawned
        // behind their back at launch. See `resumeRestoredCodex`.
        if !deferredCodexResumes.isEmpty {
            codexRestoreTask = Task { [weak self] in
                // The one caller whose pins came off disk rather than out of this run, so the
                // only one that reconciles before typing. See `resumeRestoredCodex`'s stage 2.
                await self?.resumeRestoredCodex(deferredCodexResumes, pinsPredateThisRun: true)
            }
        }
        // Projects count as "restored something": `SessionStore.init` reads this as
        // `if resetState || !restore() { seedInitialSession() }`, and seeding a home-directory
        // session on top of a restored project list would be wrong. (`seedInitialSession`
        // guards on `repos.isEmpty` too, so this is belt and braces — but the return value is
        // also read by tests, and it should mean what it says.)
        // The fleet was replaced, not changed. There is no event sequence that describes
        // that, and emitting one per restored row would be a lie about what happened — so
        // the replicator re-reads and anyone behind is sent back for a snapshot.
        replicator?.reset()
        return !restoredIDs.isEmpty || !repos.isEmpty
    }

    /// Kills every daemon whose socket is still on disk but whose session did not come back in
    /// this restore — a tab closed by a crash, a hand-edited `sessions.json`, or a snapshot
    /// from a run that predates this feature. `restore()` is the only caller: this is what
    /// keeps a daemon's lifetime from silently outliving the very last thing that could ever
    /// reattach to it.
    ///
    /// Never called from `reapAllForQuit` or `sweepOrphans` — see their own doc comments for
    /// why persisting daemons across quit is the point, not a gap.
    ///
    /// Guarded on `bundledBinary` for a reason neither surface-creation site needs to be: this
    /// runs unconditionally from `restore()`, with no `try/catch` and no dependence on the
    /// binary actually resolving — it only lists a directory and signals pids. A process with
    /// no app bundle (the unit-test host, chiefly) never created a daemon in the first place,
    /// but `daemon`'s *default* directory (`/tmp/flight-deck-<uid>`) is real and shared with
    /// whatever a genuinely bundled Flight Deck has left running there. Without this guard, a
    /// default-wired `SessionStore` built by a bundle-less process would list that real
    /// directory, find sockets for none of its own fixture ids, and `SIGTERM`/`SIGKILL` every
    /// live daemon it finds — destroying exactly the persisted agent state this feature exists
    /// to protect, from something as routine as running the unit tests. A process that cannot
    /// bundle the binary cannot have created any of the daemons in that directory, so it must
    /// never be the one deciding which of them are orphans.
    private func reconcileDaemons(restored: Set<UUID>) {
        guard daemon.bundledBinary != nil else { return }
        for id in daemon.liveSessionIDs() where !restored.contains(id) {
            daemonControl.terminate(id)
        }
    }

    /// Settles every restored codex tab against the app-server, then types its resume
    /// command. The asynchronous tail of `restore`.
    ///
    /// Three things happen here that a restored claude tab needs none of:
    ///
    /// - **The app-server is started.** A restored codex tab used to get a `CodexRuntime`
    ///   attached to a transport nobody had ever started: it reported no activity and never
    ///   marked unread until the user happened to create a *new* codex tab, which started the
    ///   memoized stack and incidentally revived it. `preparedAdapter` is what starts it, and
    ///   this method only runs when a codex tab came back, so the laziness holds.
    /// - **Identity is settled** — on a relaunch first by one `reconcileCodexPins` pass over
    ///   every codex tab, then per tab with `rebind` rather than read off the pin — and the tab
    ///   is re-pinned when codex answers with a different thread. See `CodexAdapter.rebind`.
    /// - **The resume command is typed afterwards**, which is why `restore` left
    ///   `initialInput` empty for these tabs.
    ///
    /// Degrades to the pinned thread whenever it cannot ask — no app-server, or one that will
    /// not answer. Not knowing whether a thread is gone is not the same as knowing it is, and
    /// the command this types then is exactly the one restore used to type unconditionally.
    ///
    /// **Three stages, and the order between them is the whole point.** Prepare every account,
    /// then reconcile once, then bind and send. See the comment on stage 2 for what typing
    /// first cost, and for why only a relaunch takes that middle stage.
    ///
    /// - Parameter pinsPredateThisRun: whether these tabs' pins were negotiated before this
    ///   process existed — true from `restore`, which reads them back off disk. Only then is
    ///   stage 2 a repair: a reopen (⌘⇧T, the phone's `reopenClosedSession`) resurrects a pin
    ///   the user chose seconds ago, and reconciling it would override that choice rather than
    ///   correct a stale one. ⌘K's `openConversation` passes false for the same reason on a
    ///   third path: a codex result resumes through here now, and its pin is the exact
    ///   conversation the user searched for and selected, not a stale directory default a pass
    ///   would be repairing. Passed explicitly at all three call sites rather than defaulted,
    ///   so a fourth caller has to answer the question instead of inheriting an answer.
    private func resumeRestoredCodex(_ tabIDs: [UUID], pinsPredateThisRun: Bool) async {
        // One prepare per account, not per tab. `startCodex` already memoizes the handshake,
        // so a second ask would not spawn a second app-server — but it would count as a
        // second ask (see `codexServerRequestsForTesting`) and re-await a settled task for
        // every restored tab. Restoring two accounts' tabs starts two servers, neither
        // waiting on the other's `initialize`.
        var preparedPerAccount: [AgentInstance: (any AgentAdapter)?] = [:]

        // **Stage 1 — every account's app-server up.** Nothing here reads or writes a pin, so
        // it can precede the reconcile pass, which is the point: that pass needs a started
        // app-server and nothing else this method produces.
        for tabID in tabIDs {
            // A tab the user closed while the app-server was starting has nothing to resume,
            // and re-pinning it would file state against a row that no longer exists.
            guard let session = session(for: tabID) else { continue }
            let instance = instance(for: session)
            let prepared: (any AgentAdapter)?
            if let already = preparedPerAccount[instance] {
                prepared = already
            } else {
                prepared = try? await preparedAdapter(for: instance)
                preparedPerAccount[instance] = prepared
            }

            // A failed probe or handshake tore the stack down — `startCodex` calls
            // `stopCodex` so the next attempt re-probes rather than replaying the failure —
            // and that orphaned the attachment `insertSession` made: it names a `CodexRuntime`
            // belonging to a stack the store has already forgotten, so `runtime(for:)` now
            // answers from a *new* one and this tab's events would arrive at an object nobody
            // is listening to. Re-attaching is the same fix requirement 3 exists for, on the
            // path where codex is missing or broken and the tab most needs to behave sanely.
            if prepared == nil {
                stopWatching(tabID)
                startWatching(tabID: tabID)
            }
        }
        // Once per account, not per tab: every tab waits for this stage, guided or not. And here
        // rather than beside `rebind`: stage 3 types the pin it has just read, so nothing slow may
        // sit between the reconcile pass and that read.
        for (instance, prepared) in preparedPerAccount {
            guard let prepared else { continue }
            await settleGuideSkills(
                for: tabIDs.compactMap { self.session(for: $0) }.filter { self.instance(for: $0) == instance },
                using: prepared)
        }

        // **Stage 2 — one pass, BEFORE anything is typed, and only for pins that predate this
        // run.** `rebind` below asks only whether the *pinned* thread still exists, never
        // whether it is still the thread the user works in, so a pin left behind by a previous
        // run survives it untouched. This pass is the only thing that answers the second
        // question, and it used to run after the loop — which meant a relaunch typed
        // `codex resume <abandoned-thread>` and only then learned better, leaving the store,
        // the watcher, the title and the phone on the right thread while the terminal sat on an
        // empty TUI. Flight Deck creates its pinned thread itself in `prepare`, so "wrong
        // thread" reads as "blank conversation": that is the whole of the "codex resume is
        // broken" symptom. Measured live across 26 Flight-Deck-created threads, only 2 ever
        // carried a turn.
        //
        // Immediate rather than waiting up to a throttle window for the reconciler's first
        // tick, for the same reason: a relaunch is precisely when a tab is most likely to be
        // pinned to a thread the user abandoned in the previous run.
        //
        // **Gated, because all of that is true only of a relaunch.** The live other callers
        // are the reopens — ⌘⇧T and the phone's `reopenClosedSession`, both through
        // `settleReopen` — and they hand this a pin the user chose seconds ago. Following the
        // directory's newest thread there overrides that choice instead of repairing a stale
        // pin, and it usually collides while doing it: the hand-started TUI that made the rival
        // thread newest is typically still alive, so the limitation below stops being a rare
        // risk and becomes the common case. Reopens therefore skip this stage and behave
        // exactly as they did before it existed; stages 1 and 3 run for every caller.
        //
        // ⌘K's `openConversation` passes `false` too, for the same reason on this now-live
        // third path: it resolves `launchAccount(for: agent, …)` off the result's own agent
        // and builds its `Session` with that `agent:`, so a searched codex result reaches
        // `resumeExisting`'s deferred branch and lands here. Its pin is the exact conversation
        // the user searched for and selected, not a stale directory default a reconcile pass
        // would be repairing.
        //
        // It needs no state stage 1 produced beyond a started app-server: it reads `repos` and
        // resolves its own adapters through `adapter(for:)`. A group whose server never came up
        // is skipped by its own per-group `try?`, so the degraded path is unchanged in what it
        // does — but not in when it waits. `threads(inDirectory:)` over the unstarted transport
        // a missing or wedged codex leaves behind burns the full `readTimeout` (5 s), per
        // directory, sequentially, and now it burns it *before* the first keystroke: four
        // broken-codex tabs across four directories sit at empty prompts for ~20 s where they
        // used to be populated at once. Total settle time is the same either way; only the
        // order of the wait moved, and on a relaunch that wait is what the pass costs.
        //
        // A perfectly healthy codex pays it too, once, for any **orphaned** tab in the fleet.
        // The pass visits every codex session in `repos`, and a tab whose login was deleted is
        // restored but deliberately never added to `deferredCodexResumes` — so stage 1 never
        // prepares it. Its `instance(for:)` collapses to the nil account, `adapter(for:)`
        // answers from `makeCodexStackIfNeeded`, and that builds a stack while spawning
        // nothing: an unstarted transport, one full `readTimeout` for that group, ahead of
        // every other tab's first keystroke.
        //
        // **Known limitation, deliberately not fixed.** Its `taken` set excludes threads pinned
        // by other Flight Deck tabs, not one held by a TUI started by hand outside Flight Deck.
        // Selecting such a thread while its writer lock is still held makes `codex resume` fail
        // visibly in the tab (`already has an active writer (code -32600)`) — a loud,
        // correctable failure, where the behaviour it replaces is a silent wrong thread. Lock
        // probing before selection is not worth the round trip for that trade — and the gate
        // above confines the trade to relaunch, where the thread being left behind is one
        // nobody has taken a turn in.
        if pinsPredateThisRun {
            // Through the reconciler rather than straight into `reconcileCodexPins()`, for the
            // stamp and nothing else — the pass itself is identical. `passNow()` also closes
            // this pass against any ticker pass already in flight or starting underneath it;
            // the stamp handles what those two do not, a *later* tick. `lastPass` was seeded
            // when stage 1 constructed the reconciler, so without it the first tick would fall
            // due a window from *that* instant, which this stage can outlast on its own (a
            // `readTimeout` per unreachable group, sequentially). That tick would then land
            // inside stage 3, which reads a tab's binding before awaiting `rebind` and types
            // what it read — so a pass moving the record across that suspension puts the
            // terminal and the record back on different threads. `passNow()` stamps, and the
            // next tick falls a full window after this pass instead. See its doc comment.
            //
            // nil by two routes, both benign. Either stage 1 reached `preparedAdapter` for no
            // tab at all — every restored tab closed between the two stages — because that
            // method starts the reconciler before anything in it can throw; `repos` can still
            // hold an orphaned codex tab for a pass to visit, so the fallback reconciles rather
            // than skipping. Or `stopCodexPinReconcilerIfUnused` tore it down mid-stage-1, from
            // a `closeSession` interleaved with this method's awaits — and on that route
            // `repos` holds no codex tab at all, by the very check that nilled it, so the
            // fallback pass below simply finds nothing to reconcile.
            if let reconciler = codexPinReconciler {
                await reconciler.passNow()
            } else {
                await reconcileCodexPins()
            }
        }

        // **Stage 3 — bind and send, on a pin stage 2 has just made current — or, on a reopen,
        // on the one the user picked, which is already current by construction.**
        for tabID in tabIDs {
            guard let session = session(for: tabID) else { continue }
            let instance = instance(for: session)
            // Flattened: a miss and a stored nil both mean "no app-server for this account",
            // and stage 1 visited exactly these tabs, so a miss here is a tab that has since
            // been closed — which the guard above has already dropped — or one whose account
            // was deleted between the stages: `instance(for:)` resolves through
            // `resolvedAccountID`, which collapses a tombstoned account to nil, so the key
            // stage 1 filed this tab's adapter under is no longer the key it is looked up by.
            // Benign, and the same answer either way: no `rebind`, no title read, the pin it
            // already had is typed — the degraded path's own contract.
            let prepared = preparedPerAccount[instance] ?? nil
            // Guided for `rebind`'s sake: it sends the tab's variables with `thread/resume`, and
            // starts a fresh thread when the pinned one is gone.
            let adapter = guiding(prepared ?? self.adapter(for: instance), for: session)
            // The tab's own agent: codex and OpenCode both restore through here (every agent
            // that negotiates identity does), and OpenCode's `rebind` creates a fresh session
            // with these options when the pinned one was deleted.
            let options = options(for: session, project: session.workingDirectory)

            var binding = adapter.binding(for: session)
            if prepared != nil,
               let settled = try? await adapter.rebind(for: session, options: options) {
                binding = settled
            }
            if binding.conversationID != session.pinnedConversationID {
                repinCodex(tabID, to: binding)
            }
            // Re-read: the re-pin above rewrote the row, and the command names the session.
            guard let repinned = self.session(for: tabID) else { continue }

            // Both watchers start at end-of-file (§2.5, §4), so a rename made while Flight
            // Deck was closed is invisible to them. This read is the only thing that can
            // still recover it. Only when an app-server was actually prepared — on the
            // degraded path there is nothing to ask — and title only: `thread/read` reports
            // `notLoaded` for a thread a TUI drives, so its activity is meaningless here, and
            // applying it would flick the tab's status off nothing. Non-fatal: a restore that
            // cannot reach the app-server must still produce a usable tab.
            if prepared != nil, let codexAdapter = adapter as? CodexAdapter,
               let read = try? await codexAdapter.read(binding), let title = read.title {
                apply(.title(title), to: tabID)
            }
            // OpenCode's twin of the read above: the session row's own title, for a rename
            // made in a TUI while Flight Deck was closed. Its event stream starts live, too.
            if prepared != nil, let openCode = adapter as? OpenCodeAdapter,
               let title = await openCode.title(of: binding, directory: repinned.transcriptDirectory) {
                apply(.title(title), to: tabID)
            }

            // A live daemon means `restore`'s `insertSession` already attached this tab to a
            // shell where `codex resume` (or the thread it opened) is still running — the
            // title refresh above is still worth doing, since that answers whether the
            // *thread* changed while Flight Deck was closed, not whether the *shell* did, but
            // typing the resume command again here would paste it into a live TUI.
            //
            // A reopen whose close is still tearing down has no terminal yet (see
            // `pendingTeardowns`): wait for it, or the command goes to no surface at all.
            if let teardown = pendingTeardowns[tabID] { await teardown.task.value }
            if let build = deferredSurfaceBuilds[tabID] { await build.value }
            guard self.session(for: tabID) != nil else { continue }
            if !(attachedToLiveDaemon[tabID] ?? daemonControl.isLive(tabID)) {
                // Codex only: if the pinned thread never wrote a rollout (it never got past
                // the trust prompt), `codex resume <id>` would error out to a bare shell — see
                // `CodexAdapter.coldCreateCommand`. Claude and any other adapter keep typing
                // `resumeCommand` exactly as before.
                let command: String
                if let codexAdapter = adapter as? CodexAdapter {
                    command = codexAdapter.coldCreateCommand(binding, repinned, options)
                } else {
                    command = adapter.resumeCommand(binding, repinned, options)
                }
                sendToShell(command, into: tabID)
            }
        }

        // No second pass behind the loop. The only pin stage 3 can change is one `rebind`
        // re-pointed because its thread was *gone*, and the replacement `prepare` creates is by
        // definition the newest thread in that directory — and already in
        // `codexThreadsEverPinned` — so a fresh pass would re-select it and stop at the
        // strictly-greater test, having paid one `thread/list` round trip per directory to
        // learn nothing.
        //
        // That is the benign half, and it holds only while the replacement's rollout is
        // already on disk. When it is not, `pinnedUpdatedAt` falls through to
        // `rolloutModifiedAt(session.transcriptPath)`, which answers 0 for a file codex has yet
        // to write — and against 0 *any* never-pinned candidate in the directory wins. A
        // retained second pass would then re-pin the record off the thread stage 3 has just
        // typed, recreating the exact terminal-versus-record split this ordering exists to
        // remove. Deleting it is the stronger call, not the cheaper one. The 5 s ticker covers
        // everything after restore.
    }

    /// Follows a codex tab to the thread it is actually driving.
    ///
    /// **The bug this closes.** A user who types `codex` at a Flight Deck tab's shell gets a
    /// brand-new thread and nothing tells the store. Claude's counterpart — `pinResolutions`
    /// → `repin` — is driven by claude's status registry; codex has no registry, so without
    /// this nothing follows it. Measured on the live machine: a tab driving a 676-line thread
    /// while its record pinned a different one whose rollout was one line long and three days
    /// stale. The rollout watcher, the phone, and the tab title were all reading the dead file.
    ///
    /// Called from `CodexPinReconciler` on a throttled tick, and once directly by
    /// `resumeRestoredCodex` on the relaunch path — between starting the app-servers and typing
    /// anything, never after, or a relaunch types a command naming the thread this pass is
    /// about to move off. Relaunch only: its reopen callers pass `pinsPredateThisRun: false`,
    /// because a pin the user picked out of history seconds ago is not one to second-guess.
    /// Directly callable, and taking nothing, so every rule below is assertable with no clock
    /// and no expectations.
    func reconcileCodexPins() async {
        // Grouped by the pair that decides which app-server to ask and what to ask it about.
        // `instance(for:)` is the store's one normalisation for the account key — a second one
        // invented here is how a group ends up asking the wrong login's server.
        struct Group: Hashable {
            let instance: AgentInstance
            let directory: String
        }
        var members: [Group: [UUID]] = [:]
        // Insertion-ordered alongside the dictionary so a pass visits groups in a stable order.
        // Dictionary iteration order is not, and a test that proves one group's RPC failure
        // does not abort another needs the two to be visited in a knowable sequence.
        var order: [Group] = []
        for session in repos.flatMap(\.sessions) where session.agent == .codex {
            let group = Group(instance: instance(for: session), directory: session.transcriptDirectory)
            if members[group] == nil { order.append(group) }
            members[group, default: []].append(session.id)
        }
        guard !order.isEmpty else { return }

        for group in order {
            guard let tabs = members[group] else { continue }
            // **Load-bearing guard.** Two live codex tabs in one directory: `thread/list`
            // reports the directory's threads, not which tab is driving which, so a newly
            // appeared thread cannot be attributed to either of them. Guessing wrong re-pins a
            // tab away from the user's real conversation — the unrecoverable loss
            // `CodexAdapter.rebind`'s doc comment exists to prevent — and the pin is the only
            // record of where that conversation was. Skipping costs the feature in a rare
            // layout; guessing costs a conversation.
            guard tabs.count == 1, let tabID = tabs.first else { continue }
            // **A creation in flight makes every other guard here stale.** `members`, `order`
            // and the two-tab count above are all read from `repos` before the round trip
            // below, and `createSession` does not insert its tab until long after
            // `thread/name/set` has committed — and named — the thread it is claiming. A tick
            // landing in that window sees a one-tab directory, cannot see the new thread in
            // the rebuilt `taken`, and re-pins the existing tab onto the thread the new tab is
            // about to be born on: two tabs, one thread, created by the guard that exists to
            // refuse exactly that. The same predicate `stopCodexIfUnused` uses at :484, for
            // the same reason — a creation between "asked for an app-server" and "tab
            // inserted" is invisible to anything that reads `repos`. Before the `await`, so a
            // pass that cannot act on the answer does not pay for one either.
            guard codexCreationsInFlight[group.instance.account, default: 0] == 0 else { continue }
            // `adapter(for:)`, never a fresh `CodexAdapter`: that is what lets an override
            // installed through `overrideAdapter` win, which is the only reason any of this is
            // testable without spawning `codex`.
            guard let codex = adapter(for: group.instance) as? CodexAdapter else { continue }

            // `try?` per group, not per pass. An app-server that is missing, crashed, or too
            // slow says nothing about this directory's threads — every pin in the group stays
            // exactly where it is — but it says nothing about the *other* directories either,
            // and aborting the pass on it would let one broken login silence every other one.
            // Task 3 deliberately does not collapse a remote error to `[]`, so "asked, and
            // there are none" and "could not ask" arrive here as genuinely different values.
            //
            // The directory is passed VERBATIM. `thread/list` matches `cwd` as an exact
            // string and answers a non-matching one with an empty array and no error, so any
            // normalisation — `standardizedFileURL`, resolving a symlink, a `/private` prefix,
            // adding or stripping a trailing slash — turns this into a silent no-op that looks
            // exactly like "no threads here". Probed live: an abbreviated form of a real cwd
            // came back `data: []`.
            guard let threads = try? await codex.threads(inDirectory: group.directory) else { continue }

            // Re-read after the await: the tab may have been closed, moved, or re-pinned by
            // the restore path while this round trip was in flight.
            guard let session = self.session(for: tabID) else { continue }
            // And the creation guard again: one that began during the round trip may already
            // have its thread in `threads`, with no tab in `repos` and nothing in
            // `codexThreadsEverPinned` to say so. On 2026-11-01 that moved the Visual Companion
            // tab onto a test tab's brand-new thread.
            guard codexCreationsInFlight[group.instance.account, default: 0] == 0 else { continue }
            let pinned = session.pinnedConversationID

            // Every pin held by a *different* live tab, whatever agent it runs. Built here
            // rather than from `ConversationPin.conflicted(_:)`: that one is claude-registry
            // code and a post-hoc detector of tabs that already collide, where what is needed
            // here is the opposite — refusing to create a collision in the first place.
            let taken = Set(
                repos.flatMap(\.sessions).filter { $0.id != tabID }.map(\.pinnedConversationID)
            )

            // Newest-first as the server sorted it (`sortKey: updated_at`, `desc`), so the
            // first survivor of the filters is the newest survivor.
            let candidate = threads.first { thread in
                // No rollout path means nothing for the watcher or the phone to read, so
                // re-pinning to it would trade one dead file for no file at all.
                thread.path != nil && !taken.contains(thread.id)
                    // The tab's own pin is deliberately exempt from the ever-pinned memory
                    // and left in the pool: it is `codexThreadsEverPinned`'s first entry, and
                    // the strictly-greater comparison below — not this filter — is what
                    // rejects it. Excluding it here would make a tie select some *other*
                    // thread and turn `>` into a rule nothing tests.
                    && (thread.id == pinned || !codexThreadsEverPinned.contains(thread.id))
            }
            guard let candidate, let path = candidate.path else { continue }

            // Strictly greater, never `>=`: an equal timestamp is not evidence that anything
            // moved, and re-pinning on one would flap between two threads written in the same
            // second. A `updatedAt` that failed to decode is 0 (see `CodexAdapter.threads`),
            // so it can never win either.
            //
            // **A pinned thread absent from the window is scored from its own rollout, not
            // from 0.** `thread/list` is capped at `codexThreadListLimit` (10), so any
            // long-lived project directory eventually pushes an idle tab's thread out of the
            // window — and scoring that 0 makes the comparison inert, because every candidate
            // beats 0. Raising the cap only moves the cliff. Failing closed on absence is
            // worse still: the reported bug's own stub rollout may not be listed at all (codex
            // need not list a thread that has taken no turn), so refusing the group would
            // un-fix it. The local answer is always available instead — when was this thread's
            // rollout last written.
            //
            // Mixing a wire `updatedAt` with a filesystem mtime is sound because they measure
            // the same thing in the same unit: wall-clock seconds since the epoch at which
            // this thread was last written. The only sensitivity is a sub-second tie, which
            // the strictly-greater rule resolves in the pin's favour and the next pass
            // restabilises.
            let pinnedUpdatedAt = threads.first { $0.id == pinned }?.updatedAt
                ?? Self.rolloutModifiedAt(session.transcriptPath)
            guard candidate.updatedAt > pinnedUpdatedAt else { continue }

            repinCodex(tabID, to: AgentBinding(
                conversationID: candidate.id,
                transcriptURL: URL(fileURLWithPath: path)
            ))
            // The same route `resumeRestoredCodex` takes for a title, and what makes the fix
            // visible on the Mac within one tick rather than only on the phone: without it the
            // tab keeps the name of a conversation it is no longer having.
            if let name = candidate.name, !name.isEmpty {
                apply(.title(name), to: tabID)
            }
        }
    }

    /// When a rollout file was last written, in unix seconds — 0 when there is no path, or
    /// nothing readable at it.
    ///
    /// The fallback `reconcileCodexPins` scores a pinned thread with when codex's own
    /// `thread/list` window does not carry it. 0 for a missing file is the right answer rather
    /// than a defeat: a pin whose rollout is gone names a thread that cannot be read, and a
    /// live candidate should win against it.
    ///
    /// `resourceValues` rather than `attributesOfItem`, as `SessionStatusWatcher` and
    /// `FleetService` both do: the latter builds a dictionary of every attribute the file
    /// system can report in order to read one date.
    private static func rolloutModifiedAt(_ path: String?) -> Int {
        guard let path,
              let mtime = (try? URL(fileURLWithPath: path)
                  .resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        else { return 0 }
        return Int(mtime.timeIntervalSince1970)
    }

    /// Points a codex tab at a different thread than the one its record names.
    ///
    /// Two callers, and the name says what it does rather than when it runs because they are
    /// nothing alike: `resumeRestoredCodex` uses it when the restored tab's thread was *gone*
    /// and codex started a fresh one, and `reconcileCodexPins` uses it when the thread is
    /// perfectly alive but the tab has been observed driving a different, newer one.
    ///
    /// Deliberately not `repin`: that one is claude's in-session `/resume`, and every step it
    /// takes past the pin describes an agent this is not — a transcript *directory* codex
    /// does not derive paths from, a sub-agent count no registry feeds, a title read out of a
    /// transcript file that has just been created empty. What has to happen here is narrower:
    /// follow the new thread, keep the rollout path codex reported for it, and repoint the
    /// runtime, because the attachment `insertSession` made names the old thread and no
    /// notification will ever arrive on it.
    private func repinCodex(_ tabID: UUID, to binding: AgentBinding) {
        guard let at = locate(tabID) else { return }
        // The chokepoint for both re-pinning callers — see `codexThreadsEverPinned`. Includes
        // the candidate `reconcileCodexPins` has just adopted, so a thread stays this tab's
        // even after it closes. Codex only: an OpenCode tab re-pinned by `rebind` (its session
        // was deleted) comes through here too, and its id is not a codex thread.
        if repos[at.repo].sessions[at.session].agent == .codex { codexThreadsEverPinned.insert(binding.conversationID) }
        repos[at.repo].sessions[at.session].pinnedConversationID = binding.conversationID
        repos[at.repo].sessions[at.session].transcriptPath = binding.transcriptURL?.path
        stopWatching(tabID)
        startWatching(tabID: tabID)
        persist()
    }

    /// Types a command at a tab's *shell*, the way `initialInput` would have — just later.
    ///
    /// `inject` is the wrong tool and is deliberately not reused: every gate it applies
    /// (a composer box on screen, a readable one-row `InputBar`, the kill-and-yank draft
    /// dance) describes Claude Code's TUI, and none of it exists at the bare shell prompt a
    /// restored tab is sitting at. The text/Return split is kept, though, and for the reason
    /// `TextInjecting.sendReturn()` gives: `sendText` is a paste, and a newline inside a
    /// bracketed paste is inserted rather than submitted.
    private func sendToShell(_ command: String, into tabID: UUID) {
        guard let injector = injector(for: tabID) else { return }
        injector.sendText(command.trimmingCharacters(in: .newlines))
        injector.sendReturn()
    }

    /// Saved on every mutation rather than at terminate, so a crash cannot lose the list.
    private func persist() {
        // `var`, because the process table and owner stamp below are assigned after
        // construction. `projects` carries the sidebar order and collapse state, which the
        // session list alone cannot express.
        var snapshot = SessionSnapshot(
            sessions: repos.flatMap(\.sessions).map {
                .init(
                    id: $0.id,
                    title: $0.title,
                    workingDirectory: $0.workingDirectory,
                    // Written on every entry, not just the diverging ones: absence is
                    // reserved for pre-split snapshots, and a file that names each tab's
                    // transcript directory outright shows which sessions are running
                    // somewhere other than the project they are filed under — the state this
                    // whole split exists for.
                    transcriptDirectory: $0.transcriptDirectory,
                    pinnedConversationID: $0.pinnedConversationID,
                    // `nil` rather than a sentinel when no `claude` is registered: restore
                    // has to distinguish "was not running" from "was running and idle".
                    activity: statuses[$0.id]?.activity.rawValue,
                    // `nil` rather than `false` so the common case adds no noise, matching
                    // `unread` directly below.
                    hasBackgroundWork: backgroundWorkSessions.contains($0.id) ? true : nil,
                    // `nil` for the common case, like `unread` and `hasBackgroundWork` above, so
                    // the file stays readable.
                    apiError: apiErrors[$0.id],
                    // `nil` rather than `false` so the common case adds no noise to a file
                    // that is meant to stay readable.
                    unread: unreadIdle.contains($0.id) ? true : nil,
                    agent: $0.agent,
                    accountID: $0.accountID,
                    transcriptPath: $0.transcriptPath,
                    flywheelAgentName: $0.flywheelIdentity?.agentName,
                    cloudSessionID: $0.cloudSessionID?.rawValue,
                    launchOverrides: $0.launchOverrides,
                    swarmAgent: $0.swarmAgent ? true : nil,
                    lane: $0.lane,
                    intake: $0.intake,
                    ownTitle: $0.ownTitle
                )
            },
            projects: repos.map { .init(path: $0.url.path, isCollapsed: $0.isCollapsed) },
            selectedSessionID: selectedSessionID,
            sessionCounter: sessionCounter,
            // Written on every save rather than only when it changes: it is one small object, and
            // the alternative is tracking dirtiness for a value whose whole job is to be present at
            // the next launch.
            terminalSize: .init(width: terminalSize.width, height: terminalSize.height)
        )
        let processes = Dictionary(
            uniqueKeysWithValues: processRegistry.all.map { ($0.key.uuidString, $0.value) }
        )
        // `nil` rather than `{}` when there is nothing recorded. Equivalent in effect —
        // `sweepOrphans` returns early on either — and this file is meant to stay readable by
        // a human, which an empty object in every snapshot works against.
        snapshot.processes = processes.isEmpty ? nil : processes
        // Stamped on every save so the next launch can tell "this run is still going" from
        // "this run died and left its children behind".
        snapshot.owner = Self.selfIdentity
        snapshot.selectionHistory = selectionHistory.isEmpty ? nil : selectionHistory
        snapshot.codexThreadsEverPinned = codexThreadsEverPinned.isEmpty
            ? nil : codexThreadsEverPinned.sorted { $0.uuidString < $1.uuidString }
        persistence?.save(snapshot)
    }

    /// No `persist()` call here: assigning `selectedSessionID` runs its `didSet`, which
    /// persists. Swift fires `didSet` on every assignment rather than only on a change, so
    /// this is covered even when re-selecting the already-selected tab. The explicit call
    /// that used to follow made every tab switch encode the snapshot twice and perform two
    /// synchronous atomic write-and-rename cycles on the main thread.
    func selectSession(_ id: UUID) {
        guard locate(id) != nil else { return }
        #if DEBUG
        selectionChangeReason = "selectSession(_:)"
        #endif
        selectedSessionID = id
    }

    /// ⌘⇧] — moves the selection one visible row down the sidebar's order (project rows
    /// included, a collapsed project's hidden sessions are not), wrapping to the top. ⌘⇧[ is
    /// the mirror image.
    func selectNextSession() { cycleSelection(forward: true) }

    /// ⌘⇧[. See `selectNextSession()`.
    func selectPreviousSession() { cycleSelection(forward: false) }

    /// ⌃⌘←. No-op when nothing earlier is still open.
    func goBack() { traverseHistory { $0.goBack(from: $1, isLive: $2) } }

    /// ⌃⌘→. See `goBack()`.
    func goForward() { traverseHistory { $0.goForward(from: $1, isLive: $2) } }

    private func traverseHistory(
        _ step: (inout SelectionHistory, SelectionTarget?, (SelectionTarget) -> Bool) -> SelectionTarget?
    ) {
        let current = displayedTarget(session: selectedSessionID)
        let destination = step(&selectionHistory, current) { [self] target in
            // Never land back on the row already showing — a keypress that visibly does
            // nothing but still eats a history entry. A session hidden behind its own project
            // view counts as "already showing" too, since `current` is the project in that
            // case, not the session underneath it — this one comparison covers both a session
            // and a project without a separate `selectedProjectID` check in each branch below.
            guard target != current else { return false }
            switch target {
            case .session(let id): return locate(id) != nil
            case .project(let path): return repos.contains { $0.url.standardizedFileURL.path == path }
            }
        }
        guard let destination else { return }
        #if DEBUG
        selectionChangeReason = "traverseHistory"
        #endif
        isSuppressingHistory = true
        defer { isSuppressingHistory = false }
        // The `didSet`/`selectProject`/`deselectProject` each persist on their own, which also
        // writes the stacks `step` just mutated.
        switch destination {
        case .session(let id):
            // The destination session is already `selectedSessionID` when a project view was
            // covering it. Reassigning the same id would work — `didSet` runs on every
            // assignment and clears `selectedProjectID` — but it would also do everything else
            // a fresh selection does: move the session to the front of `activationOrder` (so a
            // Back reorders ⌃Tab's recency) and drop a pending `renameRequest`. Closing the
            // project view is the whole change here, and `deselectProject()` is exactly that
            // and no more.
            if selectedProjectID != nil, selectedSessionID == id { deselectProject() }
            else { selectedSessionID = id }
        case .project(let path):
            if let repo = repos.first(where: { $0.url.standardizedFileURL.path == path }) {
                selectProject(repo.id)
            }
        }
        #if DEBUG
        // Same leak `cycleSelection` has: only a `selectedSessionID` assignment's `didSet` reads
        // and resets this tag, and `selectProject`/`deselectProject` never make one — so
        // without this reset "traverseHistory" would mislabel the next, unrelated change.
        selectionChangeReason = "unknown"
        #endif
    }

    /// Context-menu "Mark as Unread". `unreadIdle` is `private(set)`, so this is the sidebar's
    /// only way in.
    ///
    /// Deliberately does not special-case the *currently selected* session: `selectedSessionID`
    /// already removes an id from `unreadIdle` in its `didSet`, but only when that property is
    /// next assigned. Marking the active tab unread inserts it right back, and the dot
    /// typically stays up — even though the user is looking at that tab right now — until
    /// they navigate away and return, which reassigns `selectedSessionID` and clears it. That
    /// is not the *only* way it clears, though: `applyReadState` can also clear it sooner, if
    /// this session's status edges from working back to idle while it is still selected and
    /// the app is active — `SessionReadPolicy.change` returns `.clear` rather than `.mark` for
    /// exactly that edge when `isViewed` is true, because a running `claude` reporting it
    /// finished counts as the user having seen it too. Either way, marking here without a
    /// guard is intentional and matches Mail, where marking the open message unread sticks
    /// until something counts as having read it again; do not "fix" it by adding a guard here.
    ///
    /// Persists immediately, same as `rename(_:to:)`: unread marks are meant to survive a
    /// relaunch (see `unreadIdle`'s doc comment), so there is no "mark now, save later" here.
    func markUnread(_ id: UUID) {
        setUnread(id, true)
        persist()
    }

    /// The counterpart to `markUnread`, and the store method the phone's `markRead` command
    /// lands on.
    ///
    /// Added here rather than special-cased in the replicator on purpose: anything the phone
    /// can do, the Mac's own UI should be able to do, and a command with no store method
    /// behind it is a feature that exists on one device only. Writes through `setUnread`, so
    /// `unreadIdle` keeps its single writer.
    func markRead(_ id: UUID) {
        setUnread(id, false)
        persist()
    }

    /// The order is `sidebarRows` — exactly what the sidebar draws, top to bottom: each project
    /// row, then its sessions unless the project is collapsed. A project row is a stop because a
    /// project is selectable (its per-project view); a collapsed project's sessions are not,
    /// since landing on a row the user cannot see was the old behaviour's one surprise.
    /// `.empty` placeholder rows are never stops.
    ///
    /// The current position is the project view when one is up, else the selected session — with
    /// one wrinkle: a selected session inside a *collapsed* project has no row of its own to be
    /// (its project hides its sessions), so its collapsed project's header row stands in for it.
    /// Without that, the position reads as unknown and every cycle jumps to the first or last
    /// stop instead of moving one row from where the user actually is. An unknown position (no
    /// selection at all) lands on the first stop going forward and the last going backward.
    private func cycleSelection(forward: Bool) {
        // Intake rows are kept here only as positions: a selected session hidden in a collapsed
        // intake is "at" its intake row, so the cycle moves one row from there. They are never
        // destinations — an intake row is not selectable.
        let stops: [SidebarRow] = sidebarRows.filter {
            if case .empty = $0 { return false } else { return true }
        }
        guard stops.contains(where: { if case .intake = $0 { return false } else { return true } }) else { return }

        #if DEBUG
        selectionChangeReason = "cycleSelection(forward: \(forward))"
        #endif
        let collapsedHomeID: Repo.ID? = {
            guard selectedProjectID == nil, let sid = selectedSessionID, let at = locate(sid) else { return nil }
            return repos[at.repo].isCollapsed ? repos[at.repo].id : nil
        }()
        // With only one collapsed project on the board, `collapsedHomeID` both matches the
        // "current position" test below AND is the only other stop, so cycling in either
        // direction re-selects that same header and opens its project view. That is intended,
        // not a wrap-in-place bug: the hidden session has no row of its own, so stepping onto
        // the header standing in for it is the only visible move left.
        // The project's view is up with an intake selected that has a row: the cycle starts there.
        let selectedIntakeRowID = selectedIntakeRow()
        let collapsedIntakeHome: UUID? = {
            guard selectedProjectID == nil, collapsedHomeID == nil, let sid = selectedSessionID,
                  let group = intakeGroup(containing: sid)?.group, collapsedIntakes.contains(group.intake)
            else { return nil }
            return group.intake
        }()
        let index = stops.firstIndex { row in
            switch row {
            case .project(let id): return (selectedProjectID == id && selectedIntakeRowID == nil) || collapsedHomeID == id
            case .session(let id, _): return selectedProjectID == nil && selectedSessionID == id
            case .intake(let id, _): return collapsedIntakeHome == id || selectedIntakeRowID == id
            case .empty: return false
            }
        }
        func isDestination(_ row: SidebarRow) -> Bool {
            if case .intake = row { return false } else { return true }
        }
        var destination: SidebarRow
        if var at = index {
            repeat {
                at = forward ? stops.indexWrapping(after: at) : stops.indexWrapping(before: at)
                destination = stops[at]
            } while !isDestination(destination)
        } else {
            destination = (forward ? stops.first(where: isDestination) : stops.last(where: isDestination))!
        }
        switch destination {
        case .project(let id):
            selectProject(id)
            #if DEBUG
            // `selectProject` assigns `selectedProjectID` directly, never `selectedSessionID`,
            // so its `didSet` — the one place that normally resets this after logging — never
            // runs. Without this the reason set above would leak into whatever the NEXT
            // selection change logs, misattributing it to a cycle that already finished.
            selectionChangeReason = "unknown"
            #endif
        case .session(let id, _): selectedSessionID = id
        case .empty, .intake: break
        }
    }

    /// - Parameter recordingHistory: whether this close is offered to ⌘⇧T. Only
    ///   `closeProject` passes false, because it records one grouped entry of its own rather
    ///   than one per child — see `closeProject`.
    func closeSession(_ id: UUID, recordingHistory: Bool = true) {
        guard let (repoIndex, sessionIndex) = locate(id) else { return }
        // Read before the removal below: codex teardown is per account, and once the row is
        // gone there is nothing left to ask which account this tab was running as.
        let closed = instance(for: repos[repoIndex].sessions[sessionIndex])
        // Read here for the same reason, and used below by `resetComposerReadiness`: the hook
        // watcher keys by conversation, and once the row is gone there is nothing left to ask
        // which conversation this tab held. Reopening reuses this exact id, so a watcher left
        // remembering `.live` for it would swallow the rebuilt tab's `SessionStart`.
        let closedConversation = repos[repoIndex].sessions[sessionIndex].pinnedConversationID
        // Recorded before the removal, for the same reason and from the same row. The whole
        // `Session` value goes in, not a copy of its fields: reopening reuses its `id` and
        // `pinnedConversationID`, which is what makes the rebuilt tab resume this
        // conversation rather than start a new one.
        if recordingHistory {
            closedSessions.record(.session(ClosedSessionHistory.ClosedSession(
                session: repos[repoIndex].sessions[sessionIndex],
                projectPath: repos[repoIndex].url.path,
                indexInProject: sessionIndex
            )))
        }
        repos[repoIndex].sessions.remove(at: sessionIndex)
        emit(.sessionRemoved(id: id))
        // The tab's pool lease (unify brief R8) ends with the tab at the latest. While the tab
        // lives, `reconcileTabLeases` also gives it back when the agent process exits and
        // re-takes it when the agent runs again.
        accountResolver?.release(holder: id)
        delegationHooks?.sessionClosed(id)
        infraHooks?.sessionClosed(id)
        updatePluginReload { $0.forget(id) }
        // A tab closed while frozen or mid-rollover leaves nothing to restore a draft into.
        frozenComposers[id] = nil
        pendingDrafts[id] = nil

        // Detach and park rather than release. Two reasons this is not just `= nil`:
        //
        // 1. `closeSession` never removed the view from its superview, so a *selected*
        //    tab's surface stayed retained by `TerminalHostView` until SwiftUI's next
        //    `updateNSView` pass (`TerminalPane.swift:40-42`). Detaching here makes the
        //    close immediate and independent of that pass.
        // 2. Releasing the view runs `ghostty_surface_free` on the main actor, which joins
        //    the IO thread and spins in libghostty's SIGHUP-only `killpg` loop
        //    (`vendor/ghostty/src/termio/Exec.zig:1152-1185`). We hold the view until our
        //    own reap has killed the tree, so that loop finds a dead child and returns.
        if let surface = surfaces.removeValue(forKey: id) {
            surface.removeFromSuperview()
            parkedSurfaces[id] = surface
        }
        surfaceBuiltAt[id] = nil
        if notStarted[id] != nil { notStarted[id] = nil }
        reattachingSurfaces.remove(id)
        // Read, don't remove: the record has to survive until `reapSession` below has
        // actually confirmed the process is gone. See `reapSession`'s doc comment for why
        // forgetting it here — before the reap has even started — is the bug.
        let doomed = processRegistry.process(for: id)

        stopWatching(id)
        // After `stopWatching`, which still needs the runtime this may drop. Only the closed
        // tab's own account is considered: no other account's tab count changed here. A
        // claude tab's account keys no codex stack, so this is a no-op for it — except in a
        // store with no accounts configured at all, where the one nil key serves everything
        // and closing any tab runs exactly the check it always did.
        stopCodexIfUnused(account: closed.account)
        stopOpenCodeIfUnused(account: closed.account)
        // Not per account, unlike the line above: the reconciler is one object covering every
        // login, so it goes only when the last codex tab anywhere has gone.
        stopCodexPinReconcilerIfUnused()
        // The claude half of the same rule: an account whose last claude tab just closed has
        // no reason to keep scanning its registry, and a watcher left registered on the
        // `WatchClock` outlives every tab that justified it.
        stopStatusWatchingIfUnused(account: closed.account)
        statuses.removeValue(forKey: id)
        subagentCounts.removeValue(forKey: id)
        subagentTrees.removeValue(forKey: id)
        resetComposerReadiness(for: id, conversation: closedConversation)
        // **`promptQueue` and `acceptedPromptTokens` are kept, as `typedPrompts` is.** The
        // usual restart is a close and a reopen on this same id, and a phone prompt queued
        // behind a busy box must still reach the reopened agent. Dropping the queue here lost
        // it silently: the phone was told `.queued` and then nothing, neither `promptTyped`
        // nor `promptExpired` (the lost "Everything done here?" of 2026-11-13). While the tab
        // is gone, `flushPromptQueue(_:)` only runs expiry, so a tab that never comes back
        // ends each prompt with `promptExpired`. The tokens stay with the prompts they guard,
        // so a phone that resends one after the reopen gets `.duplicate` and not a second copy.
        // `flushPromptQueue()` prunes both once the tab is gone and its queue is empty.
        // The guide's own follow-up is the exception: it answers a turn the reopened agent is not in.
        guideGate?.tabClosed(id)
        guideStages.close(id)
        heldNotifications.remove(id)
        promptTypingLogged.removeValue(forKey: id)
        attachedToLiveDaemon.removeValue(forKey: id)
        answeredPromptTokens.removeValue(forKey: id)
        anchors.removeValue(forKey: id)
        lastActiveAtByID[id] = nil
        // `applyReadState` no longer clears a mark when a session's status disappears — a
        // mark now outlives its process. But closing a tab removes its id from `repos`
        // entirely, so no future tick will ever see it again; leaving the mark in
        // `unreadIdle` here would leak it forever rather than merely have it persist.
        // Runs after `emit(.sessionRemoved(id:))` above, so a session that was unread emits
        // a real `.unreadChanged` for an id the mirror has already dropped. That is not
        // drift: `.unreadChanged` for an unknown id is a no-op by contract on the receiving
        // side, and the store's own projection has no such session either — both sides
        // agree once the batch settles.
        setUnread(id, false)
        // Same "would leak it forever" argument as `setUnread` just above: closing a tab
        // removes its id from `repos` entirely, so no future transcript record will ever
        // clear this entry, and it would sit in `apiErrors` for the life of the process.
        setAPIError(id, nil)
        // The retry ladder's memory, which deliberately OUTLIVES the error entry above (see
        // `RetryEpisode`) and so is the one piece of retry state `setAPIError(id, nil)` does
        // not take with it. Same argument as `acceptedPromptTokens` a few lines up: it is
        // keyed by tab, so a reopened tab reusing this id must start at rung 1 rather than
        // inherit a ladder position from a session that is over.
        retryEpisodes.removeValue(forKey: id)
        // Same argument, for the same reason: keyed by tab, so a reopened tab reusing this id
        // must not inherit a refusal earned by a session that is over.
        retryInterrupted.remove(id)
        // Closing the row is the most literal case of "a prompt that will never resolve",
        // and applyRegistry cannot observe the waiting -> gone edge here because both its
        // before and after snapshots already lack this id.
        notifier?.withdraw(sessionID: id)
        // The project deliberately stays, even emptied. A project's lifetime is explicit:
        // it appears when added or when a session lands in it, and is removed only by
        // `closeProject` — the sidebar's project close button. That also settles a
        // long-standing disagreement with `moveSession`, which has always left an emptied
        // source project standing.
        if selectedSessionID == id {
            #if DEBUG
            selectionChangeReason = "closeSession fallback (closed selected session \(id))"
            #endif
            selectedSessionID = selectionAfterClosing(id, formerLocation: (repoIndex, sessionIndex))
        }
        // Prune regardless of whether the closed tab was active, so opening and closing
        // many tabs cannot grow activationOrder without bound. selectionAfterClosing
        // already skips dead entries, so this is tidiness, not correctness.
        activationOrder.removeAll { $0 == id }
        persist()

        // Recorded so a reopen of this same id waits for it: see `pendingTeardowns`.
        let token = UUID()
        let teardown = Task { [weak self] in
            await self?.reapSession(id, process: doomed, context: "tab close")
            // After the client reap above, not folded into `reapSession` itself: that method
            // is shared with `reapAllForQuit`, which must leave every daemon running — see its
            // doc comment. Closing a tab is the one path that actually means "end this agent",
            // and only the client's own tree needs to detach first; the daemon (and the agent
            // still attached to it) is torn down second.
            self?.daemonControl.terminate(id)
            if self?.pendingTeardowns[id]?.token == token { self?.pendingTeardowns[id] = nil }
        }
        pendingTeardowns[id] = (token, teardown)
    }

    /// Close teardowns still running, by tab id.
    ///
    /// **Everything that teardown touches is keyed by the tab id, and a reopen reuses it.** The
    /// daemon's socket and pidfile are named for the id, and `reapSession` forgets the id's
    /// process record. A tab reopened before its close finished therefore had its NEW record
    /// forgotten and its NEW daemon (or the old one it attached to) terminated a moment later,
    /// and came back with no terminal. `insertSession` builds a reopened tab's surface only
    /// after the teardown here has finished, so the two never overlap.
    private var pendingTeardowns: [UUID: (token: UUID, task: Task<Void, Never>)] = [:]

    /// Reopened tabs whose terminal is waiting on a teardown above.
    private var deferredSurfaceBuilds: [UUID: Task<Void, Never>] = [:]

    /// Whether each tab's terminal, when it was last built, attached to a daemon that was
    /// already running rather than creating one. Read by `resumeRestoredCodex`, which must not
    /// type a resume into a shell that is still running one. Asking `daemonControl.isLive` at
    /// that point instead answers for the daemon the build itself just created, which is live
    /// by then too.
    private var attachedToLiveDaemon: [UUID: Bool] = [:]

    /// Test seam: returns once every close teardown, and every reopened terminal waiting on
    /// one, has finished.
    func settleTeardownsForTesting() async {
        while let next = pendingTeardowns.values.first?.task ?? deferredSurfaceBuilds.values.first {
            await next.value
        }
    }

    /// Kill a tab's process tree, then release its parked surface. Shared by tab close and
    /// app quit, which differ only in their budget and in who waits for them.
    ///
    /// `processRegistry.forget` and the `persist()` that makes it stick happen here, only
    /// after the reap has run — never synchronously inside `closeSession`. `closeSession`
    /// used to forget the record immediately, which opened a window (up to the reap's own
    /// budget, worst case ~10 s) during which the doomed process existed in *no* record at
    /// all: gone from `processRegistry.all`, so `reapAllForQuit` would skip it, and already
    /// absent from the snapshot `closeSession`'s own `persist()` had just written, so the next
    /// launch's orphan sweep could not find it either. A quit or crash inside that window
    /// leaked the process permanently and invisibly — forgetting has to happen *after* the
    /// window closes, not before it opens.
    ///
    /// A consequence worth naming rather than hiding: quit and a tab's own close reap can now
    /// race the same session concurrently (quit sees the record because close hasn't forgotten
    /// it yet). That redundancy is benign, not invariant-violating — `SessionReaper.reap`'s
    /// `isAlive` gate makes a second reap of an already-dead target return `.clean` without
    /// signalling anything, and a second `forget`/`parkedSurfaces.removeValue` is a plain
    /// no-op. But the two ladders are genuinely independent: the actor serializes the calls,
    /// it does not deduplicate targets, so a session still alive when both race *can* receive
    /// the same signal twice from two separate `deliver` calls. That is fine because POSIX
    /// signals are idempotent, not because it cannot happen.
    ///
    /// The group to signal is re-derived here, from the live process table, exactly as
    /// `sweepOrphans` does — it is never carried on the record. Reading a pgid at record time
    /// races the child's own `setsid()`, and a read that wins that race captures Flight Deck's
    /// *own* process group and pins it to the session for the rest of its life: the self-group
    /// rail then downgrades every one of that session's signals to per-pid, silently, forever.
    /// A live process that has just passed the identity gate is the authority on its own group;
    /// nothing else is. That is why `SessionProcess` no longer carries a `pgid` at all.
    ///
    /// `forget` only fires on a confirmed-clean outcome. A budget expiry or an unkillable
    /// process reports `.survivors` — see this method's `if handled` below — and the
    /// record must stay exactly where it is, because "clean" here is the *only* signal this
    /// method has that the process is actually gone. Forgetting on `.survivors` would erase a
    /// still-live process from the one place (`processRegistry`, and therefore the persisted
    /// snapshot) that gives the next launch's orphan sweep a chance at it — reopening the same
    /// hole this method's window-closing fix above was written to close. `persist()` always
    /// runs regardless, because the snapshot must reflect whichever registry state is current
    /// — including "still recorded, because still alive" — not just the forgetting case.
    func reapSession(_ id: UUID, process: SessionProcess?, context: String) async {
        var handled = true
        if let process {
            let livePgid = processInspector.pgid(of: process.identity.pid)
            let outcome = await reaper.reap(shell: process.identity, pgid: livePgid)
            reapReporter?.report(outcome, context: context)
            handled = (outcome == .clean)
        }
        if handled { processRegistry.forget(id) }
        persist()
        // Releasing last: the deferred `ghostty_surface_free` this triggers now has nothing
        // left to wait for.
        parkedSurfaces.removeValue(forKey: id)
    }

    /// Pids of live processes already resuming `conversation`, from one registry read.
    /// Pure so the capture is unit-testable apart from the reap.
    static func duplicateResumePids(
        conversation: UUID, in rows: [pid_t: ClaudeStatusFile.Entry]
    ) -> [pid_t] {
        rows.values.filter { $0.sessionID == conversation }.map(\.pid)
    }

    /// Reap processes that were resuming a conversation we are about to resume again.
    ///
    /// Each identity is captured synchronously at reopen (pid + the OS start time read then),
    /// so a pid that has since died and been recycled to an unrelated process fails `isAlive`
    /// here and is skipped — never signalled. Mirrors `sweepOrphans`' identity-gated reap.
    func reapResumeDuplicates(_ doomed: [ProcessIdentity], context: String) async {
        for identity in doomed {
            guard processInspector.isAlive(identity) else { continue }
            let livePgid = processInspector.pgid(of: identity.pid)
            let outcome = await reaper.reap(shell: identity, pgid: livePgid)
            reapReporter?.report(outcome, context: context)
        }
    }

    /// Terminate processes recorded by a previous run that outlived it.
    ///
    /// Gated twice over: the recording instance must be gone (otherwise these are somebody
    /// else's live children, and killing them would be a second Flight Deck instance
    /// sabotaging the first), and each identity's start time must still match (otherwise the
    /// pid has been recycled and now belongs to an unrelated process).
    ///
    /// Never reaches a daemon, and must not: every `SessionProcess` here is a *client* shell,
    /// `setsid`'d into its own session by `fd-abduco` on attach — outside the process group
    /// this sweep signals — so a daemon was never reachable through this path even
    /// accidentally. Reconciling daemons against a dead run's leftovers is `reconcileDaemons`'s
    /// job, run once from `restore()`, not this method's.
    ///
    /// The pgid used to signal is re-derived from the live process table. A number carried on
    /// the record would be evidence about some previous boot's process table, not this one —
    /// which is why `SessionProcess` carries none at all any more, and why `reapSession`
    /// re-derives on the live path too. A process whose identity has just been confirmed to
    /// match is authoritative about its own process group; nothing else is. Re-deriving only
    /// after `isAlive` has passed means this is asking a process we have positively identified,
    /// not a stranger that happens to share a pid.
    func sweepOrphans(from snapshot: SessionSnapshot) async {
        guard let recorded = snapshot.processes, !recorded.isEmpty else { return }
        // Fails closed, not open: a snapshot whose provenance cannot be established (no
        // `owner`, e.g. a truncated/hand-edited file, a nil read at write time, or a future
        // writer that skips `persist()`) is left alone rather than swept. The identity gate
        // below cannot substitute for this — a live instance's own recorded children pass
        // `isAlive` by design, so matching identity is exactly what would make them killable
        // if this fell through.
        guard let owner = snapshot.owner else { return }
        if processInspector.isAlive(owner) { return }

        var cleaned = 0
        var survived = false
        // The map's keys are deliberately dropped. They are *previous-run tab ids*, and
        // `restore()` has already recreated this run's tabs under those very same UUIDs, each
        // with a live shell of its own recorded against them. Re-keying a survivor under its
        // old id would overwrite one of those live records — discarding a live process without
        // proof of death, and leaving it unreaped on close and on quit.
        for process in recorded.values where processInspector.isAlive(process.identity) {
            // `pgid` is the live process's own answer — see this method's doc comment above.
            // `reap` takes it as an `Optional` all the way through so "we could not ask" and
            // "killpg some sentinel group" are never conflated; `nil` here makes
            // `SessionReaper.deliver` signal the pid directly instead of guessing.
            let livePgid = processInspector.pgid(of: process.identity.pid)
            let outcome = await reaper.reap(shell: process.identity, pgid: livePgid)
            reapReporter?.report(outcome, context: "orphan sweep")
            if outcome == .clean {
                cleaned += 1
            } else {
                // A survivor of the *previous* run's sweep must not vanish once this run's
                // first unrelated `persist()` fires. `processRegistry` starts this run empty
                // (nothing here forked these children), so unless the survivor is put back
                // into it, the very next save anywhere in the app would silently drop the
                // one record that gives the *next* launch's sweep a chance at it.
                //
                // Under a fresh id: this is an orphan, not a tab. Nothing downstream reads the
                // key except `reapSession`'s `forget`, and a collision with a live tab's id
                // would be a live record destroyed. See the loop header above.
                processRegistry.keep(UUID(), as: process)
                survived = true
            }
        }
        if cleaned > 0 { reapReporter?.reportSweep(cleaned: cleaned) }
        if survived { persist() }
    }

    /// Total wall-clock budget for reaping every session at quit. Not per-session: quitting
    /// with twelve tabs open must not take twelve times as long. `nonisolated` because it is
    /// a plain `Sendable` constant referenced from `reapAllForQuit`'s default parameter value,
    /// which Swift evaluates outside this type's actor isolation — without this, the compiler
    /// warns (and Swift 6 mode errors) that a main-actor-isolated property cannot be read from
    /// that nonisolated context.
    nonisolated static let quitBudget: Double = 8.0

    /// What a resumed session is told. A constant rather than a preference: if the fixed
    /// string turns out to be wrong in practice, making it configurable is a smaller change
    /// than un-shipping a setting nobody wanted.
    static let resumePrompt = "Keep going"

    /// How long after a restore a pending prompt is still worth sending. Without a deadline
    /// an entry that never met its gates would sit in the queue and fire hours later, into a
    /// session the user has long since been working in.
    static let resumePromptWindow: TimeInterval = 120

    /// Waits between auto-retries, in seconds, then `retryBackoffFloor` forever.
    ///
    /// A literal ladder rather than a computed curve, matching `stuckPromptReportLadder`.
    /// It starts at 30s rather than immediately because this is a SECOND-order retry: both
    /// shipped agents run their own retry loop and have already exhausted it by the time a
    /// failure reaches us — claude's record means "the retry loop gave up", and codex's
    /// `response_too_many_failed_attempts` says so in the name.
    static let retryBackoff: [TimeInterval] = [30, 60, 120, 300, 480]
    /// The cadence a long outage is ridden at once the ladder is spent. There is no attempt
    /// cap: the stops that make that safe are the allowlist, the composer gate, and every
    /// path that clears the error. See the design doc §4.3.
    static let retryBackoffFloor: TimeInterval = 900

    /// `jitter` is a fraction in -0.1...0.1, injected rather than drawn here so the ladder is
    /// testable. Jitter at all so a fleet of tabs that all died on the same 529 does not
    /// re-nudge in lockstep and re-create the thundering herd that caused it.
    static func retryDelay(forAttempt attempt: Int, jitter: Double) -> TimeInterval {
        // Clamped rather than trusted, because the failure is a crash and not a wrong delay:
        // the ladder is 1-based, so `retryBackoff[attempt - 1]` TRAPS on zero or negative —
        // and `attempt <= retryBackoff.count` is true for zero, so the bounds check above it
        // waves that straight through. `restore` picks the floor with a *computed* attempt
        // (`retryBackoff.count + 1`), which is exactly the shape an off-by-one arrives in.
        let rung = max(1, attempt)
        let base = rung <= retryBackoff.count
            ? retryBackoff[rung - 1]
            : retryBackoffFloor
        return base * (1 + jitter)
    }

    /// Whether a restored tab was working when we went away.
    ///
    /// `waiting` is excluded: what it was blocked on does not survive the restart. Background
    /// work counts even at `.idle`, and that is not a special case — it is the same rule as
    /// before, now that `shell` is decomposed. A tab with a dev server up *was* working.
    static func isResumable(activity: SessionActivity, hasBackgroundWork: Bool) -> Bool {
        activity != .waiting && (activity == .busy || hasBackgroundWork)
    }

    /// Reads a persisted `activity` string, migrating the pre-decomposition `"shell"`.
    ///
    /// Permanent, not transitional: every `sessions.json` on every machine holds `"shell"`
    /// today, and `SessionActivity(rawValue:)` returns nil for it now. Dropping this read
    /// would blank the status of every backgrounded tab on first launch after the upgrade.
    static func restoredActivity(
        fromPersisted raw: String?
    ) -> (activity: SessionActivity?, hasBackgroundWork: Bool) {
        guard let raw else { return (nil, false) }
        if raw == "shell" { return (.idle, true) }
        return (SessionActivity(rawValue: raw), false)
    }

    /// Reap every live session concurrently, returning when they are all done or the budget
    /// expires — whichever comes first. Survivors are left for the next launch's sweep: each
    /// `reapSession` call already forgets its own record on `.clean` and keeps it on
    /// `.survivors`, so there is nothing left for this method to do about the registry once
    /// the group above returns. It must not do anything either — a blanket
    /// `processRegistry.restore([:])` here would erase precisely the records a budget expiry
    /// (or an unkillable process) needs kept, undoing `reapSession`'s own bookkeeping the
    /// instant it finishes.
    ///
    /// The deadline races the *aggregate* of every reap, not the fastest one: the fan-out
    /// lives in a single child task nested inside its own group, so `group.next()` above it
    /// only resolves once every reap inside has finished (or the sibling deadline task wins
    /// first). An earlier draft raced the deadline against each reap individually — the first
    /// session to finish would win the outer `group.next()`, and the `cancelAll()` that
    /// followed cancelled every reap still in flight, so quitting with several tabs open
    /// reaped only one of them.
    ///
    /// Deliberately never reaches `daemonControl.terminate` — the whole feature this daemon
    /// exists for is surviving an app quit so the next launch can reattach to it. `reapSession`
    /// (called below, same as `closeSession` calls it) only tears down the *client* shell,
    /// `setsid`'d outside this store's own process group; the daemon and the agent still
    /// attached to it are untouched, on purpose, until either a real tab close
    /// (`closeSession`'s own `Task` tail) or a future launch's `reconcileDaemons` decides its
    /// session is really gone.
    func reapAllForQuit(budget: Double = SessionStore.quitBudget) async {
        // Before any `await` — see `isTerminating`'s doc comment for the race this closes.
        isTerminating = true
        // Now, in case the rest is cut short, and again at the end: agents go on editing meanwhile.
        // Saved, not settled: `LockService.settle` waits on git, and a quit must not.
        saveLocks()
        defer { saveLocks() }
        // The app-servers are our children too, and unlike a tab's shell nothing else will
        // ever come looking for them: they have no entry in `processRegistry`, so a quit that
        // skipped this would leave `codex app-server` running with nobody left to talk to it.
        // Above the `live.isEmpty` return below, deliberately — quitting with no tabs still
        // has to stop them. Every account's, and each `expected:` is that account's own live
        // stack: on quit there is no successor to protect, so the identity guard is a
        // formality here and this is the one caller that sweeps the whole map.
        for (account, stack) in codexStacks { stopCodex(account: account, expected: stack) }
        let live = processRegistry.all
        guard !live.isEmpty else { return }

        await withTaskGroup(of: Void.self) { group in
            group.addTask { [weak self] in
                await withTaskGroup(of: Void.self) { inner in
                    for (id, process) in live {
                        inner.addTask { await self?.reapSession(id, process: process, context: "app quit") }
                    }
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(budget * 1_000_000_000))
            }
            await group.next()
            group.cancelAll()
        }
    }

    /// Closes every session in a project, then removes the project.
    ///
    /// Deliberately routed through `closeSession` per child rather than reimplementing the
    /// teardown: that method is where surface release, watcher shutdown, status and
    /// subagent-count removal, anchor removal, and notification withdrawal all live, and a
    /// second copy of that list would rot.
    /// ⌘⇧T. Brings back the most recently closed tab — or, if a whole project was closed, the
    /// project and everything that was in it — and walks further back on each press until the
    /// history runs out.
    ///
    /// A reopened tab is rebuilt exactly the way `restore` rebuilds a persisted one, through
    /// `reinsertClosed`: same resume command, same missing-login refusal, same codex
    /// deferral. The two are the same operation on different inputs, and anything that
    /// diverges here is a bug in one of them.
    ///
    /// No-ops on an empty history, which is also what the menu item relies on: it stays
    /// enabled in every state (a disabled `NSMenuItem` does not fire its key equivalent) and
    /// guards here instead.
    /// ⌘W. Closes the selected session, reporting whether there was one.
    ///
    /// The menu item binds here rather than to AppKit's `performClose:` because that route
    /// only works while focus is inside the terminal. `TerminalHostView` implements
    /// `performClose:` and sits below the terminal pane, so the responder chain reaches it
    /// from a focused surface — but from a focused *sidebar* there is nothing between the
    /// sidebar and the window, `NSWindow` implements `performClose:` itself, and the window
    /// claims the key. In a single-window app whose window closing quits
    /// (`applicationShouldTerminateAfterLastWindowClosed`), that turned ⌘W into ⌘Q.
    ///
    /// The `Bool` is what keeps the empty state honest: with no session there is nothing to
    /// close, and the caller falls back to closing the window rather than swallowing the key.
    ///
    /// With a project view up, ⌘W closes the VIEW: the selected session is hidden behind it,
    /// and closing a terminal the user cannot see is exactly what ⌘W must not do.
    @discardableResult
    func closeSelectedSession() -> Bool {
        // A document is up: ⌘W closes it, for the project view's reason.
        if selectedBookmarkID != nil {
            showBookmark(nil)
            return true
        }
        if selectedProjectID != nil {
            deselectProject()
            return true
        }
        guard let id = selectedSessionID else { return false }
        closeSession(id)
        return true
    }
    func reopenLastClosed(
        directoryExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) {
        guard let entry = closedSessions.takeLast() else { return }

        // Same collection-then-launch shape as `restore`: settling a codex thread is `async`
        // and this is not.
        var deferredCodexResumes: [UUID] = []

        switch entry {
        case .session(let closed):
            reopenSession(closed, directoryExists: directoryExists,
                          deferredCodexResumes: &deferredCodexResumes)

        case .project(let closed):
            let url = URL(fileURLWithPath: closed.path, isDirectory: true)
            // Seeded at its recorded sidebar position before the sessions go in, so they land
            // in it rather than making `insertSession` append a fresh repo at the end. Skipped
            // when the project is already back — a session closed before the project was, then
            // reopened first, recreates it.
            if indexOfRepo(for: url) == nil {
                let repo = Repo(url: url, isCollapsed: closed.isCollapsed)
                // Clamped: sessions may have been closed or projects added since, so the
                // recorded index can be past the end of a shorter sidebar.
                let at = min(max(closed.indexInSidebar, 0), repos.count)
                repos.insert(repo, at: at)
                emit(.projectAdded(
                    FleetProjection.project(
                        repo, statuses: statuses, unread: unreadIdle,
                        backgroundWork: backgroundWorkSessions,
                        openPromptCalls: openPromptCalls, apiErrors: apiErrors,
                        planGates: planGates,
                        subagentTrees: subagentTrees, openPromptAgents: openPromptAgents,
                        openPromptOffers: openPromptOffers
                    ), at: at
                ))
            }
            for child in closed.sessions {
                if reinsertClosed(child, directoryExists: directoryExists) {
                    deferredCodexResumes.append(child.session.id)
                }
            }
            // The top row of what just came back, which is where the eye goes. A project
            // records no "active tab" of its own to return to.
            if let first = closed.sessions.first {
                #if DEBUG
                selectionChangeReason = "reopenLastClosed(project)"
                #endif
                selectedSessionID = first.session.id
            }
        }

        settleReopen(deferredCodexResumes)
    }

    /// Rebuilds one recorded tab and un-collapses its project. The body ⌘⇧T's `.session` case
    /// and the phone's `reopenClosedSession` both run, so the two surfaces cannot disagree
    /// about what a reopen resurrects — only about whether it may also move the desk's
    /// selection, which `selecting:` below is for.
    ///
    /// Appends to `deferredCodexResumes` rather than settling anything itself: a caller
    /// reopening a whole project has several of these to collect before it starts one task.
    ///
    /// - Parameter selecting: whether this reopen may move the Mac's selected tab. Defaults to
    ///   true — ⌘⇧T is pressed at the desk and expects to land on what it just brought back.
    ///   `reopenClosedSession` passes `false`: the phone's reopen is a client request, and
    ///   under the client-selection rule it must not yank the desk's focus off whatever is on
    ///   screen. See `select(_:selecting:)`.
    private func reopenSession(
        _ closed: ClosedSessionHistory.ClosedSession,
        directoryExists: (String) -> Bool,
        deferredCodexResumes: inout [UUID],
        selecting: Bool = true
    ) {
        if reinsertClosed(closed, directoryExists: directoryExists) {
            deferredCodexResumes.append(closed.session.id)
        }
        // Matching `addSession` rather than `insertSession`: a tab reopened into a collapsed
        // project would otherwise come back invisible, since `SidebarRow.rows` renders only
        // the header for a collapsed repo. The `.project` case deliberately does not do this —
        // a project that was collapsed when it was closed is restored collapsed, because that
        // is the state being undone.
        let url = URL(fileURLWithPath: closed.projectPath, isDirectory: true)
        if let target = indexOfRepo(for: url), repos[target].isCollapsed {
            repos[target].isCollapsed = false
            emit(.projectCollapsed(id: repos[target].id, isCollapsed: false))
        }
        select(closed.session.id, selecting: selecting)
    }

    /// Persist, then start any codex tab whose resume text still has to be settled.
    ///
    /// Reuses `restore`'s task handle rather than adding a second one: the two never run
    /// concurrently in production — `restore` happens once at launch, before any tab can be
    /// closed — and sharing it keeps one place to await a settling codex tab.
    private func settleReopen(_ deferredCodexResumes: [UUID]) {
        persist()
        if !deferredCodexResumes.isEmpty {
            codexRestoreTask = Task { [weak self] in
                // No reconcile pass: a reopen names the thread the user picked out of the
                // closed-tab history seconds ago, so there is no stale pin to repair — only a
                // choice to obey. See `resumeRestoredCodex`'s stage 2 for the rest.
                await self?.resumeRestoredCodex(deferredCodexResumes, pinsPredateThisRun: false)
            }
        }
    }

    /// The top-level closed tabs, most recent first — what `FleetService` projects onto the
    /// wire for the phone's Recently Closed section.
    var recentlyClosedSessions: [ClosedSessionHistory.ClosedSession] {
        closedSessions.sessionEntries
    }

    /// Reopen one recorded tab by id, rather than whatever is on top of the stack.
    ///
    /// The phone's counterpart to ⌘⇧T. A no-op when the id is not in the history — ⌘⇧T got
    /// there first, or it aged past `depth`. Deliberately silent: the tab is in the fleet list
    /// either way, so there is nothing to tell the phone that it cannot already see.
    ///
    /// Hardcodes `selecting: false` rather than taking a parameter of its own: this is a
    /// phone-only entry point — only `FleetService` calls it, ⌘⇧T goes through
    /// `reopenLastClosed` instead — so there is no caller that would ever want `true` here. A
    /// client's reopen must not move the desk's selection off whatever is on screen; see
    /// `select(_:selecting:)`.
    func reopenClosedSession(
        id: UUID,
        directoryExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) {
        guard let closed = closedSessions.takeSession(id: id) else { return }
        var deferredCodexResumes: [UUID] = []
        reopenSession(closed, directoryExists: directoryExists,
                      deferredCodexResumes: &deferredCodexResumes, selecting: false)
        settleReopen(deferredCodexResumes)
    }

    /// Rebuilds one tab onto an existing conversation and starts it resuming.
    ///
    /// Extracted from `reinsertClosed` so ⌘⇧T and ⌘K search share one implementation. Every
    /// rule here is `restore`'s and is documented there: a transcript directory that has
    /// gone (a deleted worktree, usually) falls back to the project so `--resume` runs where
    /// claude actually wrote; a tab whose login was deleted is rebuilt but never launched;
    /// codex is typed at only after `resumeRestoredCodex` confirms its thread still exists.
    ///
    /// Confirms it, and nothing more. Every caller of this one is a reopen, so all of them pass
    /// `pinsPredateThisRun: false` and the settling skips the reconcile pass `restore` takes:
    /// the thread being resurrected here is one the user named seconds ago, not a pin left over
    /// from a previous run, so following the directory's newest thread instead would override
    /// the choice rather than repair anything — and would usually run into the writer lock of
    /// the TUI that made that thread newest.
    ///
    /// All three callers can now arrive with a codex tab: ⌘⇧T, the phone's reopen, and ⌘K's
    /// `openConversation`, which resolves whichever agent the searched result names and builds
    /// a `Session` for it — so `deferred` below, `negotiatesIdentity`, can answer true from any
    /// of the three.
    ///
    /// `inPlace` is Restart Terminal on a lane's tab: the tab is in its project already and gets its
    /// terminal there, by the same rules.
    ///
    /// Returns true when it is a codex tab whose resume text still has to be settled.
    @discardableResult
    private func resumeExisting(
        _ session: Session,
        inProjectAt projectPath: String,
        at index: Int?,
        directoryExists: (String) -> Bool,
        inPlace: Bool = false
    ) -> Bool {
        var session = session
        func place(_ session: Session, typed: String, deferSurface: Bool = false) {
            guard inPlace else {
                insertSession(session, in: URL(fileURLWithPath: projectPath, isDirectory: true), initialInput: typed,
                              at: index, deferSurface: deferSurface)
                return
            }
            guard let at = locate(session.id) else { return }
            repos[at.repo].sessions[at.session] = session
            // The rest as `respawnSurface` does it for any other tab.
            guard !deferSurface, makeAttachSurface(id: session.id, typed: typed) != nil else { return }
            updatePluginReload { $0.forget(session.id) }
            report(terminalSize, to: session.id)
            provider?.tick()
            if !accountIsMissing(for: session) { startWatching(tabID: session.id) }
        }
        func refuse(_ lane: LaneRef, _ why: String) -> Bool {
            // A reopened project can bring back several of its tabs: one alert, as in `restore`.
            let isKnown = !inPlace && repos.flatMap(\.sessions).contains { $0.lane?.worktree == lane.worktree && notStarted[$0.id] != nil }
            notStarted[session.id] = why
            place(session, typed: "", deferSurface: true)
            if !isKnown { launchFailureReporter.report(Self.laneError(lane.branch, why)) }
            return false
        }
        // As in `restore`: a lane whose worktree has gone has no other folder to start in.
        // Asked before the login, whose sheet is no help to a tab that cannot start on any.
        if let lane = session.lane, !directoryExists(lane.worktree) { return refuse(lane, Self.laneGone) }
        let orphaned = accountIsMissing(for: session)
        // As in `restore`: a tab on a login whose folder is signed in as someone else is
        // reopened, not resumed, and the sheet says why. Re-read first — this is a launch.
        reconcileAccountIdentities(Set([preferences?.resolvedAccountID(for: session.agent, in: session.accountID)].compactMap { $0 }))
        let guarded = !orphaned && accountIsMismatched(for: session)
        if guarded, let id = preferences?.resolvedAccountID(for: session.agent, in: session.accountID) {
            presentResumeRefusal(forAccounts: [id])
        }
        // A teleport tab whose worktree has gone: as in `restore`, no terminal until
        // `rebuildLostTeleportWorktree` has brought the worktree back. Never the fallback below,
        // which would run claude in the main checkout.
        if !orphaned, teleportWorktreeIsLost(session, directoryExists: directoryExists) {
            insertSession(
                session, in: URL(fileURLWithPath: projectPath, isDirectory: true), initialInput: "",
                at: index, deferSurface: true
            )
            rebuildLostTeleportWorktree(session.id)
            return false
        }
        if let lane = session.lane {
            // A closed tab's agent may still be ending. Then its transcript moves once it has, when
            // `insertSession` builds the terminal.
            let ready = readyInLane(session, directoryExists: directoryExists, movesTranscript: pendingTeardowns[session.id] == nil)
            if let why = ready.refusal { return refuse(lane, why) }
            session = ready.session
        } else if !directoryExists(session.transcriptDirectory) {
            session.transcriptDirectory = session.workingDirectory
        }

        let deferred = session.agent.negotiatesIdentity
        // A teleported tab whose transcript was never written: see `teleportRelaunchCommand`.
        let reteleport = orphaned || guarded || deferred ? nil : teleportRelaunchCommand(for: session)
        let initialInput: String
        if orphaned || guarded || deferred {
            initialInput = ""
        } else if let reteleport {
            initialInput = reteleport
        } else {
            // Built inside the else, as in `restore`, so an orphaned tab does not memoize an
            // adapter — and a status watcher behind it — for the built-in account its
            // dangling id would otherwise collapse to.
            let adapter = adapter(for: instance(for: session))
            initialInput = adapter.resumeCommand(
                adapter.binding(for: session),
                session,
                // From the tab's *project*, not from wherever it was last writing, so a tab
                // reopened inside a worktree still gets its project's overrides.
                options(for: session, project: session.workingDirectory)
            )
        }

        // Reap any live process already resuming this conversation before we spawn a fresh
        // `--resume` beside it. A tab whose process was started in restore()'s batch is
        // filed under a random UUID, so closing the tab could not reap it (see reapSession's
        // nil-process path); reopening then duplicates it. Two `claude --resume` on one
        // conversation also both append to one transcript, so this is a correctness fix, not
        // only a cosmetic one. Capture the doomed identities SYNCHRONOUSLY from the pre-spawn
        // registry snapshot — the fresh process has not written its status file yet, so it
        // cannot be in this snapshot and can never be self-reaped — then reap fire-and-forget
        // like closeSession does. Capturing the OS identity now, rather than re-resolving the
        // pid inside the later `Task`, is what stops a pid that dies and is recycled to an
        // unrelated process in the meantime from being signalled.
        let doomed = SessionStore.duplicateResumePids(
            conversation: session.pinnedConversationID,
            in: registryRows[session.accountID] ?? [:]
        ).compactMap { pid in
            processInspector.startTime(of: pid).map { ProcessIdentity(pid: pid, procStart: $0) }
        }
        if !doomed.isEmpty {
            Task { [weak self] in
                await self?.reapResumeDuplicates(doomed, context: "reopen dedupe")
            }
        }

        place(session, typed: initialInput)
        if reteleport != nil { queueTeleportRename(session.id) }
        return deferred && !orphaned && !guarded
    }

    // MARK: - Teleport tabs (cloud sessions brought to this Mac)

    /// The `TeleportPlan.accountID` that names the agent's built-in home rather than a
    /// configured account. Becomes a nil `Session.accountID`, which is how a tab says
    /// "built-in home" everywhere else.
    nonisolated static let builtInClaudeAccountID = "builtin:claude"

    /// How long a teleport tab's `/rename` waits for claude to reach its prompt. Longer than
    /// `resumePromptWindow`: a teleport fetches the whole cloud history before it gets there.
    static let teleportRenameWindow: TimeInterval = 900

    static let teleportLogger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.flightdeck.FlightDeck",
        category: "teleport"
    )

    /// Test seam: makes the teleport worktree, at `preferredPath` when that is free. Production
    /// runs real `git` through `TeleportWorktree.prepare`, always off the main actor — `fetch`
    /// and `ls-remote` may take up to `ShellGit.networkTimeout`, and the app must not freeze
    /// meanwhile.
    var prepareTeleportWorktree: @Sendable (
        _ checkout: String, _ plan: TeleportPlan, _ preferredPath: String?
    ) throws -> String = { checkout, plan, preferredPath in
        try TeleportWorktree.prepare(
            checkout: checkout, repo: plan.repo, branch: plan.branch, shortID: plan.cloudID.shortID,
            preferredPath: preferredPath
        )
    }

    /// Test seam: whether claude has written a transcript yet. See `teleportRelaunchCommand`.
    var transcriptFileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }

    /// The cloud owner keys (`CloudSyncAccount.id`) whose last listing succeeded, as the sync
    /// last reported them: which of a shared session's owners a teleport should run as.
    var cloudOwnersListed: Set<String> = []

    /// The teleport each cloud session has under way, so a second open while the first is
    /// still preparing its worktree joins it instead of making a second copy. See `teleport`.
    var teleportsInFlight: [CloudSessionID: Task<Result<UUID, TeleportFailure>, Never>] = [:]

    /// The tab account for a cloud session's owner: nil for `builtInClaudeAccountID` (the
    /// built-in home), else the live claude account with that id. Never `AccountResolver`'s
    /// pick: the session, and any local copy of it, belongs to one login.
    func teleportAccount(_ raw: String) -> Result<UUID?, TeleportFailure> {
        if raw == Self.builtInClaudeAccountID { return .success(nil) }
        guard let wanted = UUID(uuidString: raw),
              let account = preferences?.preferences.accounts(for: .claude).first(where: { $0.id == wanted })
        else { return .failure(.accountUnavailable) }
        return .success(account.id)
    }

    /// Opens a Claude Code Web session as a new tab: a fresh worktree of `checkout`, under the
    /// account that owns the session, running `claude --teleport <id> --session-id <localID>`.
    ///
    /// In order: the owning account (never `AccountResolver`'s pick — the session belongs to
    /// one login and only that login can fetch it); the worktree, off the main actor; a minted
    /// local conversation id; the cloud link, recorded before anything launches so the index
    /// can pair the local transcript with its cloud row the moment one appears; then the tab,
    /// filed under `checkout`'s project (added to the sidebar if absent, without the extra
    /// plain tab `addProject` would start). Last, `/rename <title>` is queued for when claude
    /// reaches its prompt: that writes the local transcript and its title with no model turn.
    ///
    /// `.accountUnavailable` and `.worktree` open nothing and record no link. `.launch` comes
    /// after both steps, so it leaves the new worktree and the recorded link behind.
    func openTeleport(
        _ plan: TeleportPlan, checkout: String, selecting: Bool
    ) async -> Result<UUID, TeleportFailure> {
        let accountID: UUID?
        switch teleportAccount(plan.accountID) {
        case .success(let id): accountID = id
        case .failure(let failure): return .failure(failure)
        }

        let prepare = prepareTeleportWorktree
        let prepared = await Task.detached { Result { try prepare(checkout, plan, nil) } }.value
        let worktree: String
        switch prepared {
        case .success(let path): worktree = path
        case .failure(let error): return .failure(.worktree(Self.teleportWorktreeMessage(error)))
        }

        let localID = UUID()
        do {
            try searchIndex?.recordCloudLink(CloudLink(
                cloudID: plan.cloudID, localConversationID: localID, accountID: plan.accountID,
                checkoutPath: checkout, worktreePath: worktree, teleportedAt: now()
            ))
        } catch {
            // The tab still opens: losing the link costs a duplicate search row, not the session.
            Self.teleportLogger.error("recordCloudLink failed: \(String(describing: error), privacy: .public)")
        }

        // An untitled session is named by its repo and short id: `/rename` needs a title.
        let title = CloudSessionSummary.displayTitle(plan.title, id: plan.cloudID, repo: plan.repo)
        let session = Session(
            title: AgentID.claude.sanitizedTitle(title) ?? title,
            // Filed under the checkout's project; claude runs in the worktree, exactly as a tab
            // that followed `EnterWorktree` does. See `Session.workingDirectory`.
            workingDirectory: checkout,
            transcriptDirectory: worktree,
            pinnedConversationID: localID,
            agent: .claude,
            accountID: accountID,
            cloudSessionID: plan.cloudID
        )
        guard let command = teleportCommand(for: session) else { return .failure(.launch) }

        let url = URL(fileURLWithPath: checkout, isDirectory: true)
        knownProjects?.record(checkout)
        insertSession(session, in: url, initialInput: command)
        guard locate(session.id) != nil else { return .failure(.launch) }
        if let target = indexOfRepo(for: url), repos[target].isCollapsed {
            repos[target].isCollapsed = false
            emit(.projectCollapsed(id: repos[target].id, isCollapsed: false))
        }
        select(session.id, selecting: selecting)
        persist()
        queueTeleportRename(session.id)
        return .success(session.id)
    }

    /// The command a restored or reopened teleport tab runs instead of `claude --resume`, or nil
    /// when the normal resume applies.
    ///
    /// claude writes a teleported session's transcript only when the first input arrives, so
    /// a tab closed or relaunched before its `/rename` landed has nothing to resume: `--resume`
    /// would fail and its `--session-id` fallback would start an empty conversation. Teleporting
    /// again with the same local id, in the same worktree, picks up where the first one left
    /// off. A worktree that has gone (its tab falls back to the project directory) never
    /// teleports again: that would run in the user's main checkout.
    private func teleportRelaunchCommand(for session: Session) -> String? {
        guard session.cloudSessionID != nil, !runsInItsProject(session), !teleportTranscriptExists(session)
        else { return nil }
        return teleportCommand(for: session)
    }

    /// A teleport tab whose worktree has gone, whether or not claude wrote its transcript, or
    /// one filed in its own checkout (an older build's directory fallback). Either way the only
    /// directory left to run claude in is the main checkout, which a teleport never touches; see
    /// `rebuildLostTeleportWorktree`.
    private func teleportWorktreeIsLost(_ session: Session, directoryExists: (String) -> Bool) -> Bool {
        session.cloudSessionID != nil
            && (runsInItsProject(session) || !directoryExists(session.transcriptDirectory))
    }

    /// Links resolved: a project opened through one is recorded by the link, and its agent reports the
    /// folder. Read as two places, a teleport would run in the user's main checkout.
    private func runsInItsProject(_ session: Session) -> Bool {
        Self.comparablePath(session.transcriptDirectory) == Self.comparablePath(session.workingDirectory)
    }

    /// Test seam: whether a teleport tab's worktree is still on disk, for Restart Terminal,
    /// which has no `directoryExists` of its own.
    var teleportWorktreeExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }

    private enum LostWorktreeError: Error {
        /// The index no longer has the cloud session, so there is no repo to make a worktree of.
        case sessionUnknown
    }

    /// Brings back the worktree a teleport tab lost (see `teleportWorktreeIsLost`) and builds
    /// the tab's terminal there. The tab has no terminal until then.
    ///
    /// The worktree comes from the tab's own checkout (its `workingDirectory`), for the repo and
    /// branch the index holds for its cloud session, at the lost path when that is free and a
    /// suffixed one otherwise — off the main actor, like `openTeleport`'s. The tab and its cloud
    /// link then move to the new path. A transcript claude wrote there before is resumed (the
    /// same path is what lets `--resume` find it); otherwise `makeAttachSurface` teleports again
    /// with the same local id and queues the `/rename` (`teleportRelaunchCommand`). On failure the tab stays
    /// as it is — no terminal, nothing typed, the lost path kept so the next launch or Restart
    /// Terminal tries again — and the reason goes to the launch-failure reporter. Never claude
    /// in the main checkout.
    private func rebuildLostTeleportWorktree(_ id: UUID) {
        // One rebuild at a time: Restart Terminal on a tab still waiting for git does nothing.
        guard deferredSurfaceBuilds[id] == nil,
              let session = session(for: id), let cloudID = session.cloudSessionID
        else { return }
        let checkout = session.workingDirectory
        let lost = session.transcriptDirectory
        let accountID = session.accountID?.uuidString ?? Self.builtInClaudeAccountID
        let title = session.title
        let prepare = prepareTeleportWorktree
        let teardown = pendingTeardowns[id]?.task
        deferredSurfaceBuilds[id] = Task { [weak self] in
            // A reopen whose close is still tearing down: the teardown would kill the new
            // terminal, as `insertSession` explains.
            await teardown?.value
            let index = self?.searchIndex
            let prepared = await Task.detached { () -> Result<String, Error> in
                Result {
                    guard let stored = try index?.cloudSessions().first(where: { $0.summary.id == cloudID }),
                          let repo = stored.summary.repo
                    else { throw LostWorktreeError.sessionUnknown }
                    let plan = TeleportPlan(
                        cloudID: cloudID, accountID: accountID, title: title, repo: repo,
                        branch: stored.summary.branch, checkout: checkout
                    )
                    return try prepare(checkout, plan, lost)
                }
            }.value
            guard let self else { return }
            self.deferredSurfaceBuilds[id] = nil
            // Closed while git ran: the worktree, if made, is left for the user like any other.
            guard let session = self.session(for: id) else { return }
            switch prepared {
            case .success(let worktree):
                do {
                    try self.searchIndex?.recordCloudLink(CloudLink(
                        cloudID: cloudID, localConversationID: session.pinnedConversationID,
                        accountID: accountID, checkoutPath: checkout, worktreePath: worktree,
                        teleportedAt: self.now()
                    ))
                } catch {
                    Self.teleportLogger.error("recordCloudLink failed: \(String(describing: error), privacy: .public)")
                }
                self.retarget(id, to: worktree)
                // Back at its own path, a written transcript is resumed; anywhere else (or
                // never written) `makeAttachSurface` teleports again with the same local id.
                guard let rebuilt = self.session(for: id) else { return }
                var resume: String?
                if self.teleportRelaunchCommand(for: rebuilt) == nil {
                    let adapter = self.adapter(for: self.instance(for: rebuilt))
                    resume = adapter.resumeCommand(
                        adapter.binding(for: rebuilt), rebuilt,
                        self.options(for: rebuilt, project: rebuilt.workingDirectory))
                }
                guard self.makeAttachSurface(id: id, typed: resume) != nil else { return }
                self.report(self.terminalSize, to: id)
                self.provider?.tick()
            case .failure(let error):
                let why = (error as? LostWorktreeError) == .sessionUnknown
                    ? "Flight Deck no longer has this cloud session on record."
                    : Self.teleportWorktreeMessage(error)
                Self.teleportLogger.error("could not recreate a teleport worktree: \(why, privacy: .public)")
                self.launchFailureReporter.report(.agentFailed(
                    agent: AgentID.claude.displayName,
                    why: "the worktree for “\(title)” is gone and could not be recreated. \(why)"
                ))
            }
        }
    }

    /// True for every tab that is not a teleport, and for a teleport tab whose local transcript
    /// claude has written.
    private func teleportTranscriptExists(_ session: Session) -> Bool {
        session.cloudSessionID == nil
            || transcriptFileExists(expectedTranscriptURL(for: session, cwd: session.transcriptDirectory))
    }

    /// `claude --teleport <cloud id> --session-id <pinned id> <flags>`, with the flags a resume
    /// in the tab's project would get.
    private func teleportCommand(for session: Session) -> String? {
        guard let cloudID = session.cloudSessionID, let catalog = AgentID.claude.cloudCatalog
        else { return nil }
        var flags = FlagSet()
        if case .claude(let set) = options(for: .claude, project: session.workingDirectory) { flags = set }
        let arguments = ClaudeSession.launchArguments(flags)
        if arguments == nil {
            // Launch anyway: a teleport without the user's flags beats no teleport.
            Self.teleportLogger.error("claude flags did not tokenize; teleporting without them")
        }
        return catalog.teleportCommand(cloudID, localID: session.pinnedConversationID, flags: arguments ?? [])
    }

    /// Queues `/rename <title>` for when the teleported claude reaches its prompt — and nothing
    /// else: any other input (a bash-mode `!` line included) starts a model turn in the cloud
    /// session's history. Not `rename`, which stops early when the title is already the tab's,
    /// and not `submitCommand`, which refuses a tab whose agent has not booted yet; the deferred
    /// queue retries every registry tick until the composer is there, as for a login tab.
    private func queueTeleportRename(_ id: UUID) {
        guard let session = session(for: id) else { return }
        // A tab from before untitled sessions had a fallback still needs one: without the
        // `/rename` the teleport never materialises.
        let fallback = session.cloudSessionID.map { CloudSessionSummary.displayTitle(session.title, id: $0, repo: nil) }
        guard let title = agent(of: id)?.sanitizedTitle(fallback ?? session.title) else { return }
        pendingPrompts[id] = DeferredPrompt(
            text: "/rename \(title)", deadline: now().addingTimeInterval(Self.teleportRenameWindow),
            materialisesTeleport: true
        )
    }

    private static func teleportWorktreeMessage(_ error: Error) -> String {
        switch error as? TeleportWorktreeError {
        case .noMatchingRemote(let repo)?: "No remote of this checkout points at \(repo)."
        case .gitFailed(let message)?: message
        case nil: error.localizedDescription
        }
    }

    /// Rebuilds one recorded tab. Returns true when it is a codex tab whose resume text still
    /// has to be settled against the app-server and typed afterwards. All the actual rules
    /// live on `resumeExisting`, which this and `openConversation` share.
    @discardableResult
    private func reinsertClosed(
        _ closed: ClosedSessionHistory.ClosedSession,
        directoryExists: (String) -> Bool
    ) -> Bool {
        resumeExisting(
            closed.session,
            inProjectAt: closed.projectPath,
            at: closed.indexInProject,
            directoryExists: directoryExists
        )
    }

    /// ⌘K activation. Selects an open tab, or rebuilds one onto a past conversation.
    ///
    /// The project is added back when it has left the sidebar, and un-collapsed either way:
    /// a tab resumed into a collapsed project would come back invisible, since
    /// `SidebarRow.rows` renders only the header for a collapsed repo. Same reasoning as
    /// `reopenLastClosed`, which un-collapses for the same reason.
    ///
    /// Returns the tab actually opened or selected, `nil` on every path that filed nothing —
    /// `@discardableResult` because ⌘K Return and the search panel's `onSelect` have never
    /// needed the answer, they read `selectedSessionID` same as before. `FleetService` is the
    /// first caller that does: a phone's `search.open` request has no `selectedSessionID` to
    /// fall back on, and reading that property after a call that took the failure branch below
    /// would hand back whatever tab happened to be selected beforehand — a confident answer
    /// naming the wrong conversation. Returning the id directly makes that failure mode
    /// unrepresentable rather than relying on every caller to remember the gap.
    ///
    /// - Parameter selecting: whether a filed, resumed, or already-open tab may become the
    ///   Mac's selection. Defaults to true — ⌘K and the search panel's `onSelect` already
    ///   expect Return to land on what it opened. `FleetService` passes `false` for the phone's
    ///   `search.open`: a command arriving from a client must never move the desk's selection
    ///   off whatever is on screen. The return value is unaffected either way — the phone still
    ///   needs the id it asked about to navigate its own side. Threaded through every place
    ///   this method can resolve a tab to hand back: the `.select` branch and the already-live
    ///   recheck call `select(_:selecting:)` directly; the resume branch below does too; the
    ///   project-row branch has two sides, and both honour it — the existing-repo side calls
    ///   `select(_:selecting:)` directly, and the new-project side passes `selecting` on to
    ///   `addProject(at:selecting:)` rather than taking `addProject`'s own default, so a
    ///   client's search landing on a project new to the sidebar cannot select unconditionally
    ///   through a path this parameter forgot to reach.
    /// Un-collapses the project holding `id`, so a ⌘K jump to an already-open tab lands on a
    /// visible row. Without it the selection moves to a tab whose project renders only its
    /// header, and the user cannot see where search took them. Only for a desk jump
    /// (`selecting`): a client's `.select` moves nothing on screen, so there is no hidden row
    /// to reveal and the sidebar must not change under the user for it.
    private func revealProject(of id: UUID) {
        guard let at = locate(id), repos[at.repo].isCollapsed else { return }
        repos[at.repo].isCollapsed = false
        emit(.projectCollapsed(id: repos[at.repo].id, isCollapsed: false))
        persist()
    }

    @discardableResult
    func openConversation(
        _ activation: SearchActivation.Activation,
        directoryExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        selecting: Bool = true
    ) -> UUID? {
        let projectPath: String
        let conversationID: String
        let title: String
        let agent: AgentID
        var workingDirectory: String
        var transcriptPath: String
        // Set only for a cloud session's local copy; see `SearchActivation.Activation.resume`.
        let ownerAccount: String?
        let cloudSessionID: CloudSessionID?

        switch activation {
        case .select(let id):
            // `selectSession` would itself be a no-op when `id` names no live tab — checked
            // here directly (rather than via that method) so this can honour `selecting` too:
            // a stale id (a tab closed between `plan` and this call) still reports `nil`
            // instead of an id that does not resolve to anything.
            guard locate(id) != nil else { return nil }
            if selecting { revealProject(of: id) }
            select(id, selecting: selecting)
            return id
        case .resume(
            let conversation, let project, let resultTitle, let resultAgent,
            let resultWorkingDirectory, let resultTranscriptPath, let owner, let cloud
        ):
            projectPath = project; conversationID = conversation; title = resultTitle
            agent = resultAgent; workingDirectory = resultWorkingDirectory
            transcriptPath = resultTranscriptPath; ownerAccount = owner; cloudSessionID = cloud
        case .addProjectThenResume(
            let project, let conversation, let resultTitle, let resultAgent,
            let resultWorkingDirectory, let resultTranscriptPath, let owner, let cloud
        ):
            projectPath = project; conversationID = conversation; title = resultTitle
            agent = resultAgent; workingDirectory = resultWorkingDirectory
            transcriptPath = resultTranscriptPath; ownerAccount = owner; cloudSessionID = cloud
        case .refuse(let message):
            // Nothing can be opened; say why rather than doing nothing on Return.
            launchFailureReporter.report(.cloudSession(message))
            return nil
        case .teleport:
            // A teleport prepares a worktree off the main actor, so it cannot answer here:
            // `activate(_:checkout:selecting:)` is the entry point that runs one. Every caller
            // goes through it; reaching this is a bug, and still says so rather than nothing.
            assertionFailure("teleport goes through activate")
            launchFailureReporter.report(.cloudSession(SessionStore.message(for: .launch)))
            return nil
        }

        let url = URL(fileURLWithPath: projectPath, isDirectory: true)
        // A project row, or a result whose conversation id we never learned: there is
        // nothing to resume, so land on the project instead of launching a nameless agent.
        guard let pinned = UUID(uuidString: conversationID) else {
            let opened: UUID?
            if let existing = indexOfRepo(for: url) {
                if repos[existing].isCollapsed {
                    repos[existing].isCollapsed = false
                    emit(.projectCollapsed(id: repos[existing].id, isCollapsed: false))
                }
                opened = repos[existing].sessions.first?.id
                if let opened { select(opened, selecting: selecting) }
            } else {
                let created = addProject(at: url, selecting: selecting)
                // `addProject` delegates to `newSession(in:)`, whose own `launchAccount`
                // failure branch returns a `Session` that was never filed — see that
                // method's doc comment. Checked here rather than trusted, for the same
                // reason `.select` re-checks `locate`: a fabricated id is worse than `nil`.
                opened = repos.flatMap(\.sessions).contains { $0.id == created.id }
                    ? created.id : nil
            }
            persist()
            return opened
        }

        // Enforced here too, not only inside `SearchActivation.plan`: a caller that fills
        // `plan`'s `openSessions` wrong — exactly the case-mismatch bug the `UUID` typing on
        // `ActiveSession.conversationID` exists to prevent — must not be trusted blind, or a
        // second `claude --resume` starts on a conversation that already has a tab, two
        // processes appending one transcript and colliding in claude's pid-keyed registry.
        if let live = repos.flatMap(\.sessions).first(where: { $0.pinnedConversationID == pinned }) {
            if selecting { revealProject(of: live.id) }
            select(live.id, selecting: selecting)
            return live.id
        }

        let project = recordedProject(url).path
        // Resolved before anything is filed, the same as `newSession`: nil would mean "the
        // built-in home" forever, which is correct only until this project's login is set or
        // changes — the silent wrong-login substitution `newSession`'s own comment refuses.
        var resolution: AccountResolution
        // A local conversation resumes from its CURRENT copy, under the account whose home
        // holds it (`resumeTarget`). The result's own path can name a stale twin, and the
        // project's login can be a different account, whose home holds nothing to resume.
        var pendingMove: ResumeTarget.Move?
        var resumeNotice: ThawNotice?
        var adoptsOwnerLease = false
        let target = ownerAccount == nil ? resumeTarget(
            agent: agent, conversationID: conversationID, projectPath: project,
            transcriptPath: transcriptPath, workingDirectory: workingDirectory
        ) : nil
        Self.resumeLogger.notice("""
            resume \(conversationID, privacy: .public): result path=\(transcriptPath, privacy: .public) \
            cloudOwner=\(ownerAccount ?? "-", privacy: .public) \
            target=\(target.map { t in
                let account = (try? t.resolution.get())?.account?.displayName ?? "error"
                return "\(account) path=\(t.transcriptPath) move=\(t.move?.target.displayName ?? "-")"
            } ?? "nil (project login)", privacy: .public)
            """)
        if let target {
            switch target.resolution {
            case .success(let resolved): resolution = resolved
            case .failure(let error):
                reportLaunchFailure(error, project: project)
                return nil
            }
            transcriptPath = target.transcriptPath
            workingDirectory = target.workingDirectory
            pendingMove = target.move
            resumeNotice = target.notice
            adoptsOwnerLease = target.move == nil && target.ownerIsResolved
        } else if let ownerAccount {
            // A cloud session's local copy lives in its owner's home, whatever this project's
            // login is. Named outright, so there is no pool and no lease: `fileLease` below
            // holds nothing for it, the same as `openTeleport`, which files none.
            guard case .success(let owner) = teleportAccount(ownerAccount) else {
                launchFailureReporter.report(.cloudSession(SearchActivation.accountNotSignedIn))
                return nil
            }
            resolution = AccountResolution(
                agent: agent, account: owner.flatMap { preferences?.account(id: $0) }, source: .assigned
            )
        } else {
            switch launchAccount(for: agent, project: project) {
            case .success(let resolved): resolution = resolved
            case .failure(let error):
                reportLaunchFailure(error, project: project)
                return nil
            }
        }
        var account = resolution.account

        var session = Session(
            // Falls back to the id only when the title sanitizes to nothing usable — not
            // when it merely differs from the id — so a tab found *by name* comes back
            // called that name rather than a raw UUID nobody could self-heal: `TailReader`
            // starts at end-of-file, so the transcript's own `custom-title` record already
            // written is never re-read.
            title: agent.sanitizedTitle(title) ?? agent.sanitizedTitle(conversationID) ?? "session",
            workingDirectory: project,
            // Empty means the corpus walk never recorded one — for a name match, which
            // carries no `TranscriptHit` at all, or an index built before that field
            // existed. Falling back to the project root mirrors `resumeExisting`'s own
            // "directory gone" rule just below, for the same reason: a tab has to open
            // *somewhere*, and the project is always a valid somewhere.
            transcriptDirectory: workingDirectory.isEmpty ? projectPath : workingDirectory,
            pinnedConversationID: pinned,
            agent: agent,
            accountID: account?.id,
            transcriptPath: transcriptPath.isEmpty ? nil : transcriptPath,
            cloudSessionID: cloudSessionID
        )
        session.lane = liveLane(session.pinnedConversationID, session.transcriptDirectory)
        if let move = pendingMove {
            switch performResumeMove(move, of: session, conversationID: conversationID) {
            case .moved(let moved):
                session = moved
            case .stayed(let reason):
                // The conversation is still in the owner's home, whole: resume it there.
                accountResolver?.release(resolution)
                guard let owner = move.owner else {
                    // Nobody to resume it as: the owner's account is gone and the move failed.
                    launchFailureReporter.report(.accountMissing(agent.displayName))
                    return nil
                }
                resolution = AccountResolution(agent: agent, account: owner, source: .assigned)
                account = owner
                session.accountID = owner.id
                adoptsOwnerLease = true
                resumeNotice = nil
                notifier?.notify(
                    sessionID: session.id, title: "“\(owner.displayName)” is over its limit", subtitle: session.title,
                    body: "Moving this conversation to “\(move.target.displayName)” failed (\(reason)), so it resumed on “\(owner.displayName)”.")
            }
        }
        let deferred = resumeExisting(
            session, inProjectAt: projectPath, at: nil, directoryExists: directoryExists
        )
        if let target = indexOfRepo(for: url), repos[target].isCollapsed {
            repos[target].isCollapsed = false
            emit(.projectCollapsed(id: repos[target].id, isCollapsed: false))
        }
        select(session.id, selecting: selecting)
        persist()
        // `resumeExisting` has filed the tab, so its lease is held from here and follows the
        // agent process like any other tab's (`reconcileTabLeases`, `closeSession`).
        fileLease(resolution, for: session)
        // Resumed on the owner's own login: lease THAT account, as a thaw does, whatever the
        // pool would pick for a new tab. The conversation lives in its home.
        if adoptsOwnerLease, resolution.lease == nil, let account {
            accountResolver?.reacquire(agent: agent, project: project, account: account, for: session.id)
        }
        if let resumeNotice { notify(resumeNotice, session: session) }
        Self.resumeLogger.notice("""
            resume \(conversationID, privacy: .public): filed tab \(session.id.uuidString, privacy: .public) \
            as \(account?.displayName ?? "built-in", privacy: .public), \
            filed account \(self.session(for: session.id)?.accountID?.uuidString ?? "nil", privacy: .public)
            """)

        if deferred {
            codexRestoreTask = Task { [weak self] in
                // No reconcile pass, for `settleReopen`'s reason at its sharpest: this pin is
                // the conversation the user searched for by name and selected, so a pass that
                // followed the directory's newest thread would answer a different question
                // than the one they asked. `pinsPredateThisRun` is spelled out rather than
                // defaulted for the same reason — a codex result resumes through here now, so
                // `deferred` really can be true, and a default would decide this the wrong way
                // round the first time it was.
                await self?.resumeRestoredCodex([session.id], pinsPredateThisRun: false)
            }
        }
        return session.id
    }

    /// One line per search-result resume: which copy, whose home, which login, and why. A
    /// wrong-account resume is otherwise invisible until the tab opens empty.
    static let resumeLogger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "dev.flightdeck.FlightDeck",
                                     category: "resume")

    /// Where a search result's local conversation is now, and which login resumes it.
    struct ResumeTarget {
        /// A move the resume must make first: the conversation is in `from`, and resumes in
        /// `target`'s home.
        struct Move {
            let from: URL
            /// The account whose home holds the conversation, or nil when no live account does
            /// (it was removed). With nil, a failed move has nobody to fall back to.
            let owner: AgentAccount?
            let target: AgentAccount
            let reason: String
        }

        var resolution: Result<AccountResolution, AgentLaunchError>
        /// The current copy's path.
        var transcriptPath: String
        var workingDirectory: String
        var move: Move?
        var notice: ThawNotice?
        /// The resolution is the owner itself, not the project's pick.
        var ownerIsResolved: Bool
    }

    /// The A + C rule for resuming a conversation that has no tab:
    /// - **C — the current copy.** Of every indexed file for the conversation, the newest
    ///   (`SearchIndex.currentTranscript`). Moves leave one copy, but builds before 2026-11-02
    ///   copied, and the stale twin must never be resumed.
    /// - **A — the owner.** The account whose home holds that copy: the index's record of
    ///   where the walk found it, or else the live account whose home contains the path.
    ///   Resuming under the project's login instead is what opened "Bend Ideas" empty on
    ///   2026-11-02. `claude --resume` looks only in its own home and silently starts fresh.
    /// - **Spent owner.** When the project has a hosted pool and the owner is over its hard
    ///   limit, the pool's next member with headroom takes the conversation, which moves into
    ///   its home first (`AccountResolver.resumePlan`).
    /// - **No owner.** A home no live account owns (a removed login): the project's login runs,
    ///   and the conversation moves into its home.
    ///
    /// nil when there is no transcript on disk to go by (a name match from an index with no
    /// file for it, a conversation never written): the caller resolves the project's login,
    /// as it always did.
    func resumeTarget(agent: AgentID, conversationID: String, projectPath: String,
                      transcriptPath: String, workingDirectory: String) -> ResumeTarget? {
        let fm = FileManager.default
        let current = (try? searchIndex?.currentTranscript(forConversation: conversationID))
            ?? (try? searchIndex?.currentTranscript(forConversation: conversationID.lowercased()))
        let path: String
        if let current, fm.fileExists(atPath: current.path) {
            path = current.path
        } else if !transcriptPath.isEmpty, fm.fileExists(atPath: transcriptPath) {
            path = transcriptPath
        } else {
            return nil
        }
        let directory = (current?.path == path ? current?.workingDirectory : nil).flatMap { $0.isEmpty ? nil : $0 }
            ?? workingDirectory
        let indexedHome = current?.path == path ? current?.accountHome.map { URL(fileURLWithPath: $0) } : nil
        guard let home = indexedHome ?? ownerHome(ofTranscript: path, agent: agent) else { return nil }

        let liveAccounts = (preferences?.preferences.accounts ?? []).filter { $0.agent == agent && !$0.isRemoved }
        let owner = liveAccounts.first { AgentAccount.key($0.home) == AgentAccount.key(home) }

        if var owner {
            // The conversation lives in this home and would resume as whoever is signed in over
            // it now, which `launchAccount` is never asked about on this path.
            reconcileAccountIdentities([owner.id])
            owner = preferences?.account(id: owner.id) ?? owner
            if owner.isMismatched {
                return ResumeTarget(resolution: .failure(.accountMismatched(owner)), transcriptPath: path,
                                    workingDirectory: directory, move: nil, notice: nil, ownerIsResolved: true)
            }
            let plan = accountResolver?.resumePlan(agent: agent, project: projectPath, owner: owner) ?? .inPlace(nil)
            switch plan {
            case .inPlace(let notice):
                return ResumeTarget(
                    resolution: .success(AccountResolution(agent: agent, account: owner, source: .assigned)),
                    transcriptPath: path, workingDirectory: directory, move: nil, notice: notice, ownerIsResolved: true)
            case .rollOver(let next, let resolution):
                return ResumeTarget(
                    resolution: .success(resolution), transcriptPath: path, workingDirectory: directory,
                    move: .init(from: owner.home, owner: owner, target: next, reason: "resume"),
                    notice: nil, ownerIsResolved: false)
            }
        }
        // The built-in home with no account record: what every install had before accounts.
        // Nothing to switch between, so it resumes there.
        if AgentAccount.key(home) == AgentAccount.key(agent.builtInHome), liveAccounts.isEmpty {
            return ResumeTarget(
                resolution: .success(AccountResolution(agent: agent, account: nil, source: .unassigned)),
                transcriptPath: path, workingDirectory: directory, move: nil, notice: nil, ownerIsResolved: false)
        }
        // No live account owns the home: the project's login takes it, moved into its home.
        let resolved = launchAccount(for: agent, project: projectPath)
        guard case .success(let resolution) = resolved, let target = resolution.account,
              AgentAccount.key(target.home) != AgentAccount.key(home)
        else {
            return ResumeTarget(resolution: resolved, transcriptPath: path, workingDirectory: directory,
                                move: nil, notice: nil, ownerIsResolved: false)
        }
        return ResumeTarget(
            resolution: resolved, transcriptPath: path, workingDirectory: directory,
            move: .init(from: home, owner: nil, target: target, reason: "resume"),
            notice: nil, ownerIsResolved: false)
    }

    /// The account home a transcript file is under, judged from its path alone: the longest
    /// home of `agent` (every account, removed ones too, and the built-in home) that contains
    /// it. For a file only a live tab has reported, whose index row names no home.
    func ownerHome(ofTranscript path: String, agent: AgentID) -> URL? {
        let homes = (preferences?.preferences.accounts ?? []).filter { $0.agent == agent }.map(\.home)
            + [agent.builtInHome]
        let file = AgentAccount.key(URL(fileURLWithPath: path))
        return homes
            .filter { file.hasPrefix(AgentAccount.key($0) + "/") }
            .max { AgentAccount.key($0).count < AgentAccount.key($1).count }
    }

    enum ResumeMoveOutcome {
        case moved(Session)
        /// Nothing moved; the reason is for the notice.
        case stayed(String)
    }

    /// Moves a conversation that nothing is writing into `move.target`'s home, logs the move in
    /// the search index, and returns the session repointed at the moved files. A move the agent
    /// cannot make synchronously (OpenCode) or that fails leaves every file where it was.
    func performResumeMove(_ move: ResumeTarget.Move, of session: Session,
                           conversationID: String) -> ResumeMoveOutcome {
        guard let transfer = session.agent.conversationTransfer else {
            return .stayed("\(session.agent.displayName) cannot carry a conversation to another account")
        }
        let result: (session: Session, moved: [MovedTranscript])?
        do {
            result = try transfer.moveNow(session, from: move.from, to: move.target.home)
        } catch {
            return .stayed("\(error)")
        }
        guard let result else {
            return .stayed("\(session.agent.displayName) cannot move a conversation while opening it")
        }
        var moved = result.session
        if let path = moved.transcriptPath, let file = result.moved.first(where: { $0.from == path }) {
            moved.transcriptPath = file.to
        }
        recordTranscriptMove(conversationID: conversationID, agent: session.agent, from: move.from,
                             to: move.target.home, files: result.moved, reason: move.reason)
        return .moved(moved)
    }

    /// Logs a move in the search index and re-points its rows. Best effort: the index is a
    /// cache, and the next walk finds the file at its new path regardless.
    func recordTranscriptMove(conversationID: String, agent: AgentID, from: URL, to: URL,
                              files: [MovedTranscript], reason: String) {
        try? searchIndex?.recordMove(TranscriptMove(
            conversationID: conversationID.lowercased(), agent: agent.rawValue,
            fromHome: from.standardizedFileURL.path, toHome: to.standardizedFileURL.path,
            fromPath: files.first?.from ?? "", toPath: files.first?.to ?? "",
            movedAt: now(), reason: reason
        ), files: files)
    }
    /// - Parameter recordingHistory: false for a project the person never used (`guideFirstTab`), which
    ///   ⌘⇧T would otherwise bring back.
    func closeProject(_ id: Repo.ID, recordingHistory: Bool = true) {
        guard let index = repos.firstIndex(where: { $0.id == id }) else { return }
        // One history entry for the whole project, and the children below are closed with
        // `recordingHistory: false` so they do not each push one as well. That is what makes
        // a closed project cost a single ⌘⇧T rather than one per tab — the same way a browser
        // reopens a closed window rather than making you undo its tabs one at a time.
        //
        // Recorded before the closes, from the live repo: `closeSession` rewrites `repos`,
        // and by the end of the loop there is nothing left here to read.
        let repo = repos[index]
        if recordingHistory {
            closedSessions.record(.project(ClosedSessionHistory.ClosedProject(
                path: repo.url.path,
                isCollapsed: repo.isCollapsed,
                indexInSidebar: index,
                sessions: repo.sessions.enumerated().map { offset, session in
                    ClosedSessionHistory.ClosedSession(
                        session: session, projectPath: repo.url.path, indexInProject: offset
                    )
                }
            )))
        }
        // Same one-entry argument, for `selectionHistory` rather than `closedSessions`: if the
        // selected tab lives in this project, each child close below lets `selectionAfterClosing`
        // pick a sibling, and — unsuppressed — every one of those picks would push its own Back
        // entry, turning one ⌘W-on-a-project into a stack of history hops that all point inside
        // a project which no longer exists. Captured before the loop and recorded once after,
        // from wherever the selection actually started to wherever it lands once every child
        // (and any cascade among them) is gone.
        //
        // Both ends are what the detail column shows, not the bare session id: with this
        // project's own view up, the user was looking at the project, and a `from` read off
        // `selectedSessionID` would record a session hidden underneath it — a place they never
        // saw. `from` is taken here, before a child close's `didSet` clears `selectedProjectID`.
        let displayedBeforeClose = displayedTarget(session: selectedSessionID)
        isSuppressingHistory = true
        // Snapshot the ids first: `closeSession` mutates `repos`, so iterating the live
        // array would walk off the end.
        for sessionID in repos[index].sessions.map(\.id) {
            closeSession(sessionID, recordingHistory: false)
        }
        isSuppressingHistory = false
        // Re-found rather than reusing `index`: every `closeSession` above rewrote `repos`.
        repos.removeAll { $0.id == id }
        // A view of a project that no longer exists. Left set, it also made `isViewed` false
        // for the terminal actually on screen (the detail column falls back to it when the
        // project is gone), so that terminal collected unread marks while being looked at.
        if selectedProjectID == id { selectedProjectID = nil }
        // `to` only after the project view above is gone, so it names what is really on
        // screen now rather than the project this call just removed.
        noteSelectionChange(from: displayedBeforeClose, to: displayedTarget(session: selectedSessionID))
        emit(.projectRemoved(id: id))
        persist()
    }

    // MARK: Projects

    /// The sidebar's rendering order, flattened. Computed rather than stored so it cannot
    /// drift from `repos`; it is cheap, and `repos` is already `@Published`.
    var sidebarRows: [SidebarRow] {
        SidebarRow.rows(for: repos, groups: { self.intakeGroups(for: $0) }, collapsedIntakes: collapsedIntakes)
    }

    /// Open a new session in a project named by id rather than by URL.
    ///
    /// The wire has only the id — a phone has no business knowing a path on this machine, and
    /// a path arriving from off-box would be a directory this process opens on a client's say
    /// so. Resolving it here also means the project's own defaults are applied by the one
    /// method that already knows them.
    ///
    /// `nil` when the project is gone, which a phone holding a stale snapshot can ask about.
    ///
    /// Hardcodes `selecting: false` rather than taking a parameter of its own: this is a
    /// phone-only entry point — only `FleetService` calls it, the sidebar's ⌘N and its `+`
    /// button go through `newSessionBelowActive`/`addProject` instead — so there is no caller
    /// that would ever want `true` here. A client's `+` must not move the desk's selection off
    /// whatever is on screen. See `select(_:selecting:)`.
    ///
    /// Waits for the launch and returns its real result: the new tab's id, or why it failed.
    /// `newClaudeTab` cannot be used here. In a Flight Control project it starts the launch in a
    /// background task and returns a placeholder at once, so a caller that checks the
    /// placeholder reports `launch_failed` for every launch there, including the ones that
    /// open a tab a moment later. A refusal that gives no reason has a nil `error`.
    ///
    /// `transcriptDirectory` runs the tab somewhere other than the project (a worktree made for
    /// it), still filed under the project.
    func newSession(inProject id: Repo.ID, transcriptDirectory: String? = nil) async -> Result<UUID, NewTabRefusal>? {
        guard let index = repos.firstIndex(where: { $0.id == id }) else { return nil }
        let url = repos[index].url
        if preferences?.projectSettings(url.path).flywheelEnabled == true {
            return await createSession(agent: .claude, in: url.path, selecting: false,
                                       transcriptDirectory: transcriptDirectory)
                .mapError { NewTabRefusal(error: $0) }
        }
        // `newSession(in:)` returns an unfiled draft when it refuses a launch. It reports the
        // reason to the user itself and does not return it.
        let session = newSession(in: url, selecting: false, transcriptDirectory: transcriptDirectory)
        return sessionExists(session.id) ? .success(session.id) : .failure(NewTabRefusal(error: nil))
    }

    /// Stamps open tabs with their intake (`Session.intake`), never overwriting one. The one writer
    /// of the field; `SessionStore+IntakeGroups` decides which tabs and intakes.
    func setSessionIntakes(_ stamps: [UUID: UUID]) {
        guard !stamps.isEmpty else { return }
        var updated = repos
        var changed = false
        for r in updated.indices {
            for s in updated[r].sessions.indices {
                let id = updated[r].sessions[s].id
                guard updated[r].sessions[s].intake == nil, let intake = stamps[id] else { continue }
                updated[r].sessions[s].intake = intake
                changed = true
            }
        }
        guard changed else { return }
        repos = updated
        persist()
    }

    /// The one writer of `collapsedIntakes`; `SessionStore+IntakeGroups` decides when.
    func storeCollapsedIntakes(_ next: Set<UUID>) {
        guard next != collapsedIntakes else { return }
        collapsedIntakes = next
        intakeCollapseDefaults?.set(next.map(\.uuidString).sorted(), forKey: Self.collapsedIntakesKey)
    }

    func setCollapsed(_ isCollapsed: Bool, forProjectAt id: Repo.ID) {
        guard let index = repos.firstIndex(where: { $0.id == id }),
              repos[index].isCollapsed != isCollapsed else { return }
        repos[index].isCollapsed = isCollapsed
        emit(.projectCollapsed(id: id, isCollapsed: isCollapsed))
        persist()
    }

    /// ← and → on a highlighted project header (`SidebarInputMonitor`). Returns whether a
    /// project was selected at all — NOT whether anything changed — because that is what decides
    /// who owns the key: → on an already-expanded header is still the sidebar's keystroke, and
    /// letting it fall through would only beep. With a session selected instead, the arrow is
    /// left alone for the table and whatever else wants it.
    @discardableResult
    func setSelectedProjectCollapsed(_ isCollapsed: Bool) -> Bool {
        guard let id = selectedProjectID, repos.contains(where: { $0.id == id }) else { return false }
        // The selection is on an intake's row, not the header: its arrows open and close the intake.
        guard selectedIntakeRow() == nil else { return false }
        setCollapsed(isCollapsed, forProjectAt: id)
        return true
    }

    /// The sidebar's single `.onMove` target. The policy — what may move where — lives in
    /// `SidebarReorder`, which is tested without a store; this only applies the result.
    func moveSidebarRows(fromOffsets source: IndexSet, toOffset destination: Int) {
        var owner: [Session.ID: UUID] = [:]
        for repo in repos {
            for group in intakeGroups(for: repo) { for id in group.sessions { owner[id] = group.intake } }
        }
        guard let updated = SidebarReorder.apply(
            to: repos, rows: sidebarRows, from: source, to: destination, intakeOf: { owner[$0] }
        ) else { return }
        let before = repos
        repos = updated
        emitReorder(from: before, to: updated)
        persist()
    }

    /// A reorder is the one mutation whose input is already a whole rebuilt array — the
    /// policy lives in `SidebarReorder` and hands back `[Repo]`, not a move. Comparing the
    /// two is therefore describing what the caller did, not the store-wide diffing the
    /// design rejected: the comparison is bounded by one gesture.
    private func emitReorder(from before: [Repo], to after: [Repo]) {
        if before.map(\.id) != after.map(\.id) {
            emit(.projectsReordered(order: after.map(\.id)))
        }
        for repo in after {
            guard
                let old = before.first(where: { $0.id == repo.id }),
                old.sessions.map(\.id) != repo.sessions.map(\.id)
            else { continue }
            emit(.sessionsReordered(project: repo.id, order: repo.sessions.map(\.id)))
        }
    }

    /// Whether any session in this project is running a background task — the collapsed
    /// header's counterpart to a session row's own `backgroundWorkSessions.contains(id)`.
    /// Not part of `ProjectTally`: true for hours at a time and nothing to act on, so the closed
    /// row says it only on hover and to VoiceOver.
    func projectHasBackgroundWork(forProjectAt id: Repo.ID) -> Bool {
        guard let repo = repos.first(where: { $0.id == id }) else { return false }
        return repo.sessions.contains { backgroundWorkSessions.contains($0.id) }
    }

    /// Test seam. Production statuses arrive through `applyRegistry`, which takes registry
    /// rows keyed by pid; a test that only cares about the sidebar's reading of a status
    /// should not have to fabricate those.
    ///
    /// Routed through `commitStatuses` rather than writing `statuses` directly: this seam
    /// is a stand-in for a registry tick, and a tick that skipped read-state, notifications
    /// and replication would make every test built on it exercise a path production never
    /// takes.
    /// Re-runs the commit over the statuses this store already holds, for an input that moved
    /// between registry ticks: `PromptService` landing an off-main widened read is the one
    /// caller. Equivalent to a tick on which the registry itself changed nothing, so every
    /// consequence still comes off the diff exactly as `commitStatuses` documents.
    func recommitStatuses() {
        commitStatuses(statuses, backgroundWork: backgroundWorkSessions)
    }

    func applyRegistryForTesting(_ next: [UUID: SessionStatus], backgroundWork: Set<UUID>? = nil) {
        commitStatuses(next, backgroundWork: backgroundWork ?? backgroundWorkSessions)
    }

    /// The hook watcher's dialog feed, without a hook log on disk.
    func ingestDialogChangesForTesting(_ changes: [DialogAttribution.Change]) {
        ingestDialogChanges(changes)
    }

    /// Test seams. Production drives both from `applyRegistry`; a test that only cares about
    /// the prompt queue should not have to fabricate registry rows.
    func flushPendingResumePromptsForTesting() { flushPendingPrompts() }
    func cancelSupersededPromptsForTesting(_ transitions: [StatusTransition]) {
        cancelSupersededPrompts(transitions)
    }

    /// Marks a tab as mid-injection so a test can assert the shared gate refuses a second
    /// driver. There is no production caller and there must not be one.
    func holdInjectionForTesting(_ id: UUID) { injecting.insert(id) }

    /// Seeds the deferred-prompt queue directly, in the same charter as
    /// `holdInjectionForTesting`: no production caller, and there must not be one.
    ///
    /// It exists because `restore`'s gate now stops the production path from ever queuing for
    /// an agent with no text channel, and `inject`'s own refusal has to be provable *on its
    /// own*. A test that could only reach the injector through that queue would be green
    /// because of the gate above it rather than because of the guard it names — and the two
    /// are the difference between "nothing was queued" and "nothing was typed", which is what
    /// this bug needs asserted separately.
    func queuePendingPromptForTesting(_ text: String, for id: UUID) {
        pendingPrompts[id] = DeferredPrompt(
            text: text, deadline: now().addingTimeInterval(Self.resumePromptWindow)
        )
    }

    /// Test seam, in the style of `flushPendingResumePromptsForTesting`. The registry tick is
    /// the production driver, and a test that wants a second pass without fabricating another
    /// registry scan says so here.
    func flushPromptQueueForTesting() { flushPromptQueue() }

    /// Test seam, in the style of `flushPromptQueueForTesting`. Drives BOTH call sites'
    /// shared body at once, which is the point: a codex-only fleet has no `applyRegistry`
    /// tick to fall back on, so this is the only way to advance its clock in a test.
    func maintenanceTickForTesting() { maintenanceTick() }

    /// Test seam, mirroring `DisplayWakeTests.testTheRealWakerIsWiredIn`'s job for a
    /// registration instead of a stored property: proves the `clock.add(self) { ... }` line
    /// in `convenience init` actually ran. `maintenanceTickForTesting()` above drives
    /// `maintenanceTick()` directly and so cannot detect that line being deleted — this checks
    /// registration only, not behavior; `SessionStoreMaintenanceTickTests` already covers
    /// `maintenanceTick`'s effects using the seam above.
    var isRegisteredForMaintenanceTickTesting: Bool { clock.isRegistered(self) }

    /// Test seam. Production marks come from `applyReadState` and from restore; a test that
    /// only cares about how a mark is *pruned* should not have to script an edge to create it.
    func markUnreadForTesting(_ ids: Set<UUID>) {
        for id in ids { setUnread(id, true) }
    }

    /// Test seam: what `flushPluginReloads`' `onSent` records, without driving a terminal.
    func pluginReloadSentForTesting(_ id: UUID) { pluginReload.sent(id, at: now()) }

    /// Test seam. Production leaves this nil and injection goes to the live surface.
    var injectorOverride: TextInjecting?

    /// Test seam, in the style of `injectorOverride`. Production leaves this nil and
    /// `turnRecovery(for:)` reads the agent's own answer.
    ///
    /// It exists for one arm that has no reachable fixture: `AgentID.turnRecovery` is a
    /// static switch and both shipped agents answer it non-nil, so the `nil` refusal — which
    /// is what keeps an agent added later from typing into a terminal before anyone has
    /// written and tested its classifier — could not otherwise be exercised at all. Without
    /// this the fail-closed branch would ship unproven and read as dead code to the next
    /// person over it.
    var turnRecoveryOverride: ((AgentID) -> AgentTurnRecovery?)?

    /// Test seam, in the style of `adapterCountForTesting`. `RetryEpisode` is private and
    /// projected nowhere by design, so "the episode was forgotten" — what `closeSession` and
    /// `reapDecayedRetryEpisodes` promise — has no other observable.
    var retryEpisodeCountForTesting: Int { retryEpisodes.count }

    /// The one place the retry loop asks whether an agent has a classifier, so the arming
    /// gate and the due-attempt loop cannot come to different answers about the same tab.
    ///
    /// `if let` rather than `?? agent.turnRecovery`: the override's whole purpose is to
    /// answer `nil`, and a coalesce would fall straight back to the real agent and make the
    /// seam silently inert.
    private func turnRecovery(for agent: AgentID) -> AgentTurnRecovery? {
        if let turnRecoveryOverride { return turnRecoveryOverride(agent) }
        return agent.turnRecovery
    }

    /// Test seam. The default reads the resumed conversation's transcript off the main
    /// actor and calls back on it; tests substitute a synchronous closure so they need no
    /// expectations. The read is one-shot per resume and can touch a multi-megabyte file,
    /// which is why it does not run inline.
    ///
    /// **It carries the agent, and that is the fix rather than a tidy-up.** The default used
    /// to be `ConversationTitle.resolve` — a claude JSONL parser — reached from `repin`
    /// through an agent-blind `binding(for:).transcriptURL`, so a repointed codex tab would
    /// have had its rollout parsed as a claude transcript. `AgentAdapter.title(fromTranscriptAt:)`
    /// answers `nil` for an agent whose names do not live in its transcript.
    var titleResolver: @MainActor (AgentID, URL, @escaping @MainActor (String?) -> Void) -> Void = {
        agent, url, done in
        Task.detached(priority: .userInitiated) {
            let title = agent.title(fromTranscriptAt: url)
            await done(title)
        }
    }

    func pinnedConversationID(of id: UUID) -> UUID? {
        guard let at = locate(id) else { return nil }
        return repos[at.repo].sessions[at.session].pinnedConversationID
    }

    /// The directory a tab's transcript watcher is pointed at right now — distinct from
    /// `watchedTranscriptURL(of:)`, which names the file the watcher already resolved that
    /// directory to. `checkStuckPrompts`'s tests read this before and after a tick to prove a
    /// mismatched path was actually repaired, the same way `retarget(_:to:)` itself sets it.
    func transcriptDirectory(of id: UUID) -> String? {
        guard let at = locate(id) else { return nil }
        return repos[at.repo].sessions[at.session].transcriptDirectory
    }

    /// Test seam: which tabs are currently attached to an agent runtime. `attachments`
    /// itself stays private; this exposes just enough to assert a closed tab's late `repin`
    /// completion did not resurrect one.
    var watchedSessionIDs: Set<UUID> { Set(attachments.keys) }

    /// Test seam, the other half of `watchedSessionIDs`: *which* transcript a tab is
    /// tailing. Presence alone cannot catch a watcher left behind on the pre-retarget or
    /// pre-repin path, which is the failure both of those paths exist to prevent.
    func watchedTranscriptURL(of id: UUID) -> URL? { attachments[id]?.binding.transcriptURL }

    /// Which agent a tab runs, and which file its conversation is read from.
    ///
    /// Three answers rather than an optional, because a phone renders them differently: a tab
    /// that is gone is a stale row, a tab whose agent reports no transcript can never have
    /// one, and a transcript that is simply not on disk yet is the ordinary state of a claude
    /// session before its first turn (`TimelineReader` reports that one, not this).
    ///
    /// Keyed on the tab `id`, never `conversationID`: the latter is not stable across a
    /// re-pin, and for codex it differs from the tab id from birth.
    ///
    /// The live attachment first, then the adapter: an attached tab is being tailed right now
    /// and its binding is settled, while a tab with no agent process still has a conversation
    /// worth reading. Everything agent-shaped goes through `AgentAdapter.binding(for:)` and
    /// never through `Session.transcriptDirectory` or `ClaudeSession` — same rule
    /// `toolContext()` follows, so that claude deriving its path from a cwd does not become a
    /// rule every future agent inherits.
    ///
    /// A read, and only a read. It changes no fleet state, so it adds no mutation site for
    /// `FleetReplicator`'s DEBUG drift check to miss and needed no `FleetEvent` case.
    func timelineSource(of id: UUID) -> TimelineSource {
        guard let at = locate(id) else { return .unknownSession }
        let session = repos[at.repo].sessions[at.session]
        let url = attachments[id]?.binding.transcriptURL
            ?? adapter(for: instance(for: session)).binding(for: session).transcriptURL
        guard let url else { return .noTranscript }
        return .file(agent: session.agent, url: url)
    }

    /// Rebuilds the copy even though no tab changed: what a path is derived *through* did.
    private func republishPhoneReadFacts() {
        phoneReadInputs = nil
        publishPhoneReadFacts()
    }

    private func publishPhoneReadFacts() {
        let sessions = repos.flatMap(\.sessions)
        let inputs = sessions.map {
            PhoneReadInput(id: $0.id, agent: $0.agent, account: $0.accountID, conversation: $0.pinnedConversationID,
                           transcriptDirectory: $0.transcriptDirectory, workingDirectory: $0.workingDirectory,
                           transcriptPath: $0.transcriptPath, attached: attachments[$0.id]?.binding.transcriptURL)
        }
        guard inputs != phoneReadInputs else { return }
        phoneReadInputs = inputs
        phoneReadFacts.replace(Dictionary(
            sessions.map { session in
                (session.id, PhoneReadFacts.Tab(agent: session.agent, transcript: phoneTranscript(of: session),
                                                subagents: session.agent.openPromptReader,
                                                bases: fileBases(for: session)))
            },
            uniquingKeysWith: { first, _ in first }))
    }

    /// `timelineSource(of:)`'s answer without building anything: `adapter(for:)` memoizes (a
    /// whole stack, for codex), and a publish happens inside the `didSet` it would write to.
    private func phoneTranscript(of session: Session) -> PhoneReadFacts.Transcript {
        if let url = attachments[session.id]?.binding.transcriptURL { return .file(url) }
        let instance = instance(for: session)
        let registered = adapters[instance]
        let url: URL?
        switch session.agent {
        case .grok where registered == nil || registered is GrokAdapter:
            return .grok(home: home(ofAccount: instance.account, agent: .grok),
                         workingDirectory: session.transcriptDirectory, conversation: session.pinnedConversationID)
        case .claude:
            url = (registered ?? makeClaudeAdapter(account: instance.account)).binding(for: session).transcriptURL
        case .gemini:
            url = (registered ?? GeminiAdapter(paths: geminiPaths)).binding(for: session).transcriptURL
        case .codex, .opencode, .grok:
            url = registered.map { $0.binding(for: session).transcriptURL }
                ?? session.transcriptPath.map { URL(fileURLWithPath: $0) }
        }
        return url.map { .file($0) } ?? .none
    }

    /// The directories a relative path in tab `id`'s transcript can mean, most likely first:
    /// where the agent is working now (a worktree it followed into), then where the tab was
    /// opened. `nil` for a tab that is gone. A read for `FileReadService`; changes nothing.
    func fileBases(of id: UUID) -> [String]? {
        guard let at = locate(id) else { return nil }
        return fileBases(for: repos[at.repo].sessions[at.session])
    }

    private func fileBases(for session: Session) -> [String] {
        var bases = [session.transcriptDirectory]
        if session.workingDirectory != session.transcriptDirectory { bases.append(session.workingDirectory) }
        return bases
    }

    func title(of id: UUID) -> String? {
        guard let at = locate(id) else { return nil }
        return repos[at.repo].sessions[at.session].title
    }

    /// A tab's title together with the project it sits under — what a notification needs, and
    /// what `title(of:)` alone cannot answer without a second `locate` on the same id.
    func titleAndProject(of id: UUID) -> (title: String, project: String)? {
        guard let at = locate(id) else { return nil }
        return (repos[at.repo].sessions[at.session].title, repos[at.repo].displayName)
    }

    /// Which agent a tab runs, for a caller that has to ask a *capability* about it — today
    /// `PromptService`, so its refusal can be `AgentAdapter.dialogDriver` rather than a
    /// second name check of its own. `nil` for a tab that is gone, which every caller already
    /// has to handle.
    ///
    /// Deliberately not derived from `timelineSource(of:)`: that answers `.noTranscript`
    /// without naming an agent, so a caller reading the agent off it would silently lose the
    /// question for exactly the tabs least able to answer it.
    func agent(of id: UUID) -> AgentID? {
        guard let at = locate(id) else { return nil }
        return repos[at.repo].sessions[at.session].agent
    }

    /// The `claude` pid backing a tab, for `PlanGateService`'s `pid` closure — the same field
    /// `applyRegistry` already keys `rows[anchor.pid]` on, so a plan gate and a status read
    /// agree about which process they mean.
    func claudePID(of id: UUID) -> pid_t? {
        anchors[id]?.pid
    }

    /// When the claude process a tab follows started, to the microsecond (`KERN_PROC_PID`).
    ///
    /// **Memoized per anchor.** Every `SubagentWatcher` asks this on every clock beat, and the
    /// `sysctl` behind it was 658 samples of a 5s main-thread sample with 65 tabs open
    /// (2026-10-14). An anchor is a pid AND the registry's `procStart`, so it names one process
    /// and its start never changes; a recycled pid arrives with a different `procStart` and
    /// misses.
    func agentStartDate(of tab: UUID) -> Date? {
        guard let anchor = anchors[tab] else { return nil }
        if let known = agentStartDates[anchor] { return known }
        guard let micros = ProcessTree().startTime(of: anchor.pid) else { return nil }
        // Pruned to the live anchors when it outgrows them, so restarts cannot grow it forever.
        if agentStartDates.count >= 2 * max(anchors.count, 8) {
            let live = Set(anchors.values)
            agentStartDates = agentStartDates.filter { live.contains($0.key) }
        }
        let started = Date(timeIntervalSince1970: TimeInterval(micros) / 1_000_000)
        agentStartDates[anchor] = started
        return started
    }

    private var agentStartDates: [ConversationPin.Anchor: Date] = [:]

    /// Every session this Mac knows, for `PlanGateService`'s `sessions` closure. Order is
    /// whatever `repos` is in; `PlanGateService` only ever uses this to scan, never to display.
    func allSessionIDs() -> [UUID] {
        repos.flatMap(\.sessions).map(\.id)
    }

    /// Sidebar → the agent. Updates the title immediately, then tells the agent, by whatever
    /// route that agent renames its own conversation.
    ///
    /// The title lands here and now; only the telling can be deferred or fail. A rename is
    /// therefore never lost from the sidebar, just occasionally late reaching the agent.
    ///
    /// **This used to be claude-only, and every tab took claude's route.** Renaming a codex
    /// tab therefore never sent `thread/name/set`, so the sidebar title and codex's thread
    /// name diverged permanently — and since the thread name is what `session_index.jsonl`
    /// and `thread/read` both report, the next tail or restore flicked the sidebar back to
    /// the old one.
    ///
    /// **The second half of that warning was wrong, and is retracted here rather than left
    /// to mislead.** It claimed the queued `/rename <name>` would be pasted into the user's
    /// live codex session, because `InputBar.read` keys on a line starting with `❯` — a
    /// common shell prompt glyph. Codex draws `›` (U+203A), so claude's marker matched
    /// NOTHING on a codex screen and no stray paste was ever possible;
    /// `CodexTextChannelTests.testClaudesMarkerFindsNothingOnACodexScreen` pins exactly that.
    /// The real defect was the opposite of a stray paste — it was silence.
    ///
    /// Both halves are closed now, and through one funnel rather than two paths. The `.codex`
    /// arm below sends `thread/name/set` AND seeds `pendingRenames`, so the name is also
    /// typed at codex's own composer under `CodexTextChannel`'s grammar. The "queued for a
    /// pty nothing would ever retire it from" hazard is real for that queue, and it is
    /// answered in `flushPendingRename`, which retires a codex entry on an ABORT as well as
    /// on success — see the deferral-versus-abort note there.
    ///
    /// Claude's leg stays synchronous and inline, deliberately. `AgentAdapter.rename` is
    /// `async`, and dispatching claude through it would push `injectPendingRename` into a
    /// later turn of the run loop — which is exactly the guarantee the injection contract is
    /// built on (`inject` decides *now* whether the bar is busy, and defers only if it is).
    /// Codex has no such constraint: its rename is a request, and nothing waits on it.
    /// `@discardableResult` because every existing caller is a local UI action that has
    /// already validated its own field; the Bool exists for the fleet command, which has to
    /// answer a phone that sent a title this agent cannot use.
    /// Read with:
    /// `log show --predicate 'subsystem == "dev.flightdeck.FlightDeck" AND category == "rename"' --last 30m`
    static let renameLogger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.flightdeck.FlightDeck",
        category: "rename"
    )

    @discardableResult
    func rename(_ id: UUID, to newTitle: String) -> Bool {
        guard let at = locate(id),
              // Sanitized by THIS agent's rule, not by claude's for everyone. It is what the
              // sidebar shows and what the rename below sends, and those two must agree —
              // but which characters are legal is a property of the channel the name travels
              // down, and codex's is JSON-RPC. See `AgentAdapter.sanitizedTitle`.
              let name = agent(of: id)?.sanitizedTitle(newTitle)
        else { return false }

        // **Already called that, so stop here.** Everything below this line is observable: a
        // `.renamed` event to every paired phone, a `persist()`, and — for claude — a rename
        // TYPED INTO THE LIVE PTY. Re-sending the current name is not merely wasted work, it
        // interrupts a running agent to tell it something it already knows, and the injector
        // may defer it behind a busy turn or a multi-row draft first.
        //
        // Reached by the ordinary gesture rather than by a corner case: both editors seed
        // themselves with the CURRENT title — `SessionSidebar.beginRename` and the phone's
        // rename alert — so opening one and pressing Return without typing lands exactly here.
        //
        // Compared AFTER sanitising, so a title differing only by what this agent's own rule
        // strips is the same title. Comparing the raw string would disagree with the person
        // who typed a trailing space, and then type at the pty to prove the point.
        //
        // `true`, not `false`: false is this method's "that title is unusable" answer, which
        // `FleetService` turns into a `rejected_title` error on the phone. The session has
        // exactly the name the caller asked for, which is acceptance by any reading.
        guard repos[at.repo].sessions[at.session].title != name else { return true }

        repos[at.repo].sessions[at.session].title = name
        emit(.renamed(id: id, title: name, origin: .user))
        persist()

        let session = repos[at.repo].sessions[at.session]
        switch session.agent {
        case .claude:
            // The user's own `/rename` materialises a teleported transcript just as well, and
            // the queued one would type the original title over theirs afterwards.
            if pendingPrompts[id]?.materialisesTeleport == true { pendingPrompts[id] = nil }
            // Inline, not through `adapter.rename` — see this method's doc comment above for
            // why claude's leg stays synchronous.
            injectPendingRename(id, name)
        case .codex:
            let adapter = adapter(for: instance(for: session))
            let binding = adapter.binding(for: session)
            // Fire and forget: the sidebar already has the name, and a thread that refuses
            // the rename (or an app-server that is gone) must not block the user's edit or
            // pop an alert over a cosmetic failure.
            //
            // Fire-and-forget is NOT fire-and-say-nothing, and the difference is the whole
            // reason this is logged. When the request never lands, codex keeps the old name;
            // `CodexNameWatcher` then tails that name out of `session_index.jsonl` and pushes
            // it back UP into the sidebar, so the user's rename appears to revert on its own
            // and the working up-path is what disguises the broken down-path. Swallowing the
            // error with a bare `try?` left no evidence anywhere — not a log line, not a
            // failed test — which is why "renames don't reach codex" could only be reported
            // as a symptom and never traced. Cosmetic enough not to alert, never so cosmetic
            // that it should be invisible.
            Task {
                do {
                    try await adapter.rename(binding, to: name)
                } catch {
                    Self.renameLogger.error(
                        "codex rename failed for thread \(binding.conversationID.uuidString.lowercased(), privacy: .public): \(String(describing: error), privacy: .public)"
                    )
                }
            }
            // **Belt and braces, and the two are not redundant.** The wire call above renames
            // the thread's METADATA, and it is the only half that works when no TUI is
            // attached — it reaches the app-server rather than the screen, which is why it
            // survives the writer lock a live `codex resume` holds. What it cannot do is
            // reach that running TUI, which owns the screen and goes on drawing the old name.
            // This types the same name at its composer. Drop either half and a real case
            // breaks: without the wire call a tab with no surface never renames at all,
            // without this one the sidebar and the TUI disagree until the tab restarts.
            //
            // **Double-writing cannot echo-loop, and that is provable rather than hoped.**
            // Typing the rename makes codex write a `session_index.jsonl` line, which
            // `CodexNameWatcher` tails and delivers as an `AgentEvent.title`. That lands in
            // `CodexRuntime`'s `apply(_:to:)` → `applyExternalTitle`, which sets the title
            // directly behind an equality loop-guard and NEVER re-enters `rename()`. So the
            // line our own typing produces either equals the title already set and stops at
            // that guard, or is a genuine external rename — and neither outcome can queue a
            // second injection.
            injectPendingRename(id, name)
        case .grok:
            // claude's shape: `/rename <name>` is one submission into grok's composer, and it
            // is the whole of grok's rename — it writes the session's `summary.json` itself.
            injectPendingRename(id, name)
        case .gemini:
            // agy's `/rename <name>` is one submission with an inline argument (probed: it
            // answers `Conversation renamed to: <name>` and rewrites `annotations/<id>.pbtxt`),
            // so it takes claude's queued composer route; `GeminiAdapter.renameTyping` is nil.
            injectPendingRename(id, name)
        case .opencode:
            // The wire call alone, and that is the whole rename: OpenCode's server owns the
            // title and every attached TUI redraws it from the server's own `session.updated`
            // event (live-probed: the header changed within a second with nothing typed). There
            // is no pty half to type — see `OpenCodeAdapter.renameTyping`. Logged for codex's
            // reason: a failure must leave evidence even though it does not alert.
            let adapter = adapter(for: instance(for: session))
            let binding = adapter.binding(for: session)
            Task {
                do {
                    try await adapter.rename(binding, to: name)
                } catch {
                    Self.renameLogger.error(
                        "opencode rename failed for \(binding.conversationID.uuidString.lowercased(), privacy: .public): \(String(describing: error), privacy: .public)"
                    )
                }
            }
        }
        // True means the name was ACCEPTED and the local title changed — not that the agent
        // has been told. The codex arm above is deliberately fire-and-forget and the claude
        // arm queues, so "renamed" here is the same ack-means-dispatched promise every other
        // fleet command makes.
        return true
    }

    /// Queues a rename for `claude` and tries it at once. `SessionStore.rename` above is the
    /// only route into `pendingRenames` — `ClaudeAdapter.rename` never reaches here; see its
    /// doc comment for why claude's leg stays inline instead — so `inject`'s `injecting`
    /// guard stays the single place a second injection into a busy tab can be refused.
    ///
    /// Sanitized *here*, not only in `rename`: what this queues becomes text typed into a
    /// pty, and an adapter's caller arrives with whatever its agent was handed. `rename` runs
    /// the same filter first for a different job — it needs the cleaned value for the sidebar
    /// title, and must reject an unusable one before touching it — and the filter is
    /// idempotent, so an already-clean name passes through unchanged.
    ///
    /// One pending rename per tab, replaced rather than queued: renaming twice before the
    /// injection lands should type the second name once, not both names in turn.
    private func injectPendingRename(_ id: UUID, _ title: String) {
        // **This agent's rule, by lookup.** It was claude's rule by name, hardcoded, on the
        // reasoning that whatever queued here became text at claude's pty — and every
        // sentence of that is now false: codex reaches here too, so the tab asking is no
        // longer evidence of which grammar the name is about to be typed into. A codex name
        // run through claude's shell-metacharacter strip would be sanitized for a hazard
        // codex does not have, and would disagree with the title `rename` already put in the
        // sidebar, which used this same per-agent rule.
        //
        // Safe for codex's modal regardless of which agent answers: `AgentTitle.sanitized`
        // holds the half BOTH rules share, and it strips control characters for every agent.
        // A newline therefore still cannot be smuggled into the modal to submit it early.
        // See `AgentAdapter.sanitizedTitle`.
        guard let name = agent(of: id)?.sanitizedTitle(title) else { return }
        pendingRenames[id] = name
        flushPendingRename(id)
    }

    // MARK: - A prompt from a paired phone

    /// What a client's prompt did.
    ///
    /// Three cases ack and four refuse. The refusals are distinguished on the wire because
    /// each sends the reader somewhere different: `unsupportedAgent` means never on this tab,
    /// `notRunning` means not until something starts, and a `rejected` means edit the text.
    /// One code for all four would leave someone retyping a message the Mac will never take.
    enum PromptDispatch: Equatable {
        /// Accepted, and the injection has started. `ack`.
        case sent
        /// Accepted and queued — the bar was busy, or claude has not finished booting. `ack`.
        case queued
        /// This token has already been accepted for this tab; nothing was queued a second
        /// time. `ack`, because from the client's side a retry that lands is a send that
        /// landed. See `acceptedPromptTokens`.
        case duplicate
        case rejected(PromptText.Rejection)
        /// No such tab.
        case unknownSession
        /// This tab's agent has no route for a prompt. See `submitPrompt`.
        case unsupportedAgent
        /// Nothing to type into: no surface, no status, or a bare shell.
        case notRunning

        /// The wire spelling — `err`'s `code` — or `nil` for the three that ack. Computed
        /// here rather than in `FleetService` so the mapping lives beside the decision.
        var errorCode: String? {
            switch self {
            case .sent, .queued, .duplicate: return nil
            case .rejected(let reason): return reason.rawValue
            case .unknownSession: return "unknown_session"
            case .unsupportedAgent: return "unsupported_agent"
            case .notRunning: return "not_running"
            }
        }
    }

    /// One phone-sent prompt waiting for a moment when it can be typed.
    ///
    /// **Deliberately NOT `DeferredPrompt`/`pendingPrompts`**, which is one-per-tab with
    /// REPLACE semantics and is cancelled the instant a session goes busy or waiting. Both
    /// are right for what that queue holds — a restore's "Keep going" and a sign-in's
    /// `/login`, where a second request supersedes the first and an agent that started
    /// working on its own has already done the thing — and both are wrong here. Two messages
    /// typed on a phone are two messages, in order. And a prompt arriving mid-turn is the
    /// ORDINARY case rather than the edge one: mid-turn is when a person reaches for their
    /// phone. Reusing that queue would have silently dropped the first of two prompts and
    /// then cancelled the survivor at the next status change.
    struct QueuedPrompt: Equatable {
        let text: String
        /// The client's idempotency key, kept so a flush can identify the entry it retires
        /// without comparing text — two identical messages are two messages.
        let token: UUID
        /// When it stops being worth typing. See `phonePromptWindow`.
        let deadline: Date
        /// Spoken on the phone. Typing it to an idle agent writes a voice-turn marker; see
        /// `VoiceTurnWriter`.
        let voice: Bool
        /// When `submitPrompt` accepted it. Kept by a restart requeue, which re-queues the same
        /// entry, so a retyped prompt does not earn a fresh freshness window.
        let enqueuedAt: Date
    }

    /// Writes the voice-turn marker when a spoken prompt is typed. Replaced in tests.
    var voiceTurns = VoiceTurnWriter()

    /// FIFO per tab. Internal rather than private so tests can watch a deferral stay
    /// deferred, in the same style as `pendingPrompts`; nothing outside this type writes it.
    private(set) var promptQueue: [UUID: [QueuedPrompt]] = [:]

    /// A prompt `flushPromptQueue` typed, and the claude process it was typed into.
    struct TypedPrompt: Equatable {
        let prompt: QueuedPrompt
        let typedAt: Date
        /// `anchors[id]` when it was typed. `nil` means no process was known, and then a
        /// restart cannot be told apart from the same process, so nothing is retyped.
        let anchor: ConversationPin.Anchor?
    }

    /// Prompts typed into each tab, kept until their `phonePromptWindow` ends.
    ///
    /// **This is what a restarted claude gets back.** Typed into a busy claude, a prompt waits
    /// in claude's in-memory queue until the running tool call returns. If the process exits
    /// before then, the prompt is lost, even though `promptTyped` has already told the phone it
    /// was typed. When `applyRegistry` sees a new process for the same conversation, it puts
    /// back into `promptQueue` each prompt that went into a different process and that the
    /// transcript shows still queued (`ClaudeQueueLedger`). See `requeuePromptsLostInRestart`.
    ///
    /// **Kept across `closeSession`, as `promptQueue` is.** The usual restart is a close and a
    /// reopen with the same tab id, and that is when these prompts need retyping. If the tab
    /// is never reopened, the entries expire with their window.
    private(set) var typedPrompts: [UUID: [TypedPrompt]] = [:]

    /// What `flushPromptQueue(_:)` last wrote to the typing log for each tab's head prompt:
    /// which token, and the `inject` result once one was logged (nil = only "attempt" so far).
    ///
    /// A queued prompt waiting on a non-empty composer retries every tick and gets the same
    /// refusal every time; logging each retry wrote ~20 lines a second (the log reached 73 MB)
    /// and read the terminal viewport for each. Only the first attempt for a token and a
    /// change of outcome are news. Pruned in `flushPromptQueue()` to the tabs that still have a
    /// queue, and dropped on close, so a retired entry cannot leak or suppress a later one.
    private var promptTypingLogged: [UUID: (token: UUID, started: Bool?)] = [:]

    /// How long a phone-sent prompt stays worth typing.
    ///
    /// Fifteen minutes against `resumePromptWindow`'s two, and the gap is the whole point.
    /// That one is a restore's "Keep going", which stops making sense within a couple of
    /// minutes of the restore. This one waits out a claude turn, and a turn running a test
    /// suite is routinely longer than two minutes. Bounded at all for the reason that window
    /// is bounded, and the reason is stronger here: this text is the user's own words rather
    /// than two fixed ones, so a prompt surfacing hours later in a conversation that has
    /// moved on is a stranger thing to read.
    static let phonePromptWindow: TimeInterval = 900

    /// Tokens this store has already accepted, oldest first, per tab.
    ///
    /// **This is the whole answer to "what if the phone retries".** The socket can drop
    /// between a prompt being queued and its `ack` being read, and nothing below the phone's
    /// screen model runs a liveness timer — a half-open socket reports nothing until the TCP
    /// retransmit horizon, which is minutes. So the phone genuinely cannot tell "the Mac
    /// never got it" from "the Mac got it and I never heard". Without a key the only safe
    /// client behaviour is never to retry, which makes a lost prompt lost silently; with one,
    /// a retry is free — the same token acks and queues nothing.
    ///
    /// Bounded, and per-tab, because the window in which a retry happens is one screen's
    /// session rather than a day, and an unbounded list keyed on a tab left open for a week
    /// is a leak with a client on the other end of it. Kept across `closeSession` with the
    /// queue, and pruned by `flushPromptQueue()` once the tab is gone and its queue is empty.
    private var acceptedPromptTokens: [UUID: [UUID]] = [:]
    static let maxRememberedPromptTokens = 16

    /// A capability's slash command (a context reset), typed through `submitPrompt`'s gate with a
    /// fresh token — each reset is its own message, never a retry of the last one.
    func submitCommand(_ text: String, to session: UUID) -> PromptDispatch {
        submitPrompt(text, token: UUID(), to: session)
    }

    /// A client asked for text to be typed into a live agent and submitted.
    ///
    /// **Only an agent with a text channel, and that question is asked of the agent rather
    /// than re-decided here.** `AgentAdapter.textChannel` holds the refusal and its evidence,
    /// and a `nil` there IS the refusal; this is one of the three places that consult it —
    /// `inject` and `restore`'s auto-resume gate are the others — so no two of them can come
    /// to different conclusions about one agent. Both shipped agents take the route `rename`
    /// already takes: type into the pty through `inject`, the single funnel where an idle
    /// status, a readable one-row composer and the draft dance are all decided. Each brings
    /// its own reading of that composer — `ClaudeTextChannel` and `CodexTextChannel`, keyed
    /// on different marker glyphs — so this stays a capability question and never becomes a
    /// name check. Guessing at a TUI's input box with the user's own words is a bug this
    /// codebase has already paid for — see `rename` — which is why a channel must be *built*
    /// against that agent's captured screens before it appears here.
    ///
    /// **The order of the checks is load-bearing twice.** The capability test comes before
    /// the status test, so an agent with no channel is told `unsupportedAgent` — never on this
    /// tab — rather than `notRunning`, which would invite a retry that can never succeed. And the token
    /// test comes before the text is validated, so a retry of something already accepted is
    /// idempotent even if the two sends disagreed about the text; they cannot, since a token
    /// is minted per composed message, and if they ever did the first send is the one the
    /// user watched land.
    ///
    /// Changes no fleet state and this call itself emits no `FleetEvent`, deliberately: what
    /// a phone typed becomes visible through the transcript the agent writes, not through a
    /// mirrored field, so this feature adds no mutation site for `FleetReplicator`'s drift
    /// check to police. The moment of typing IS signalled, but from `flushPromptQueue`'s
    /// `onSent` — the point where the text actually lands in the pty, which for a queued
    /// prompt can be well after this call returns.
    @discardableResult
    func submitPrompt(_ raw: String, token: UUID, to id: UUID, voice: Bool = false) -> PromptDispatch {
        guard let at = locate(id) else { return .unknownSession }
        guard repos[at.repo].sessions[at.session].agent.textChannel != nil else {
            return .unsupportedAgent
        }
        if acceptedPromptTokens[id, default: []].contains(token) { return .duplicate }
        guard let text = PromptText(raw) else {
            // `rejection(for:)` and `init?` are the same predicate; this call is only to
            // recover the reason. `.empty` is unreachable and is a safe default rather
            // than a force-unwrap.
            return .rejected(PromptText.rejection(for: raw) ?? .empty)
        }
        // A tab with no status and no surface has nothing to type into. That is now the only
        // reason to refuse: `.shell` used to be refused here as "a bare prompt where the text
        // would be RUN rather than read", which was simply wrong — Claude Code writes it for
        // `idle && hasBackgroundTasks`, so it meant the turn had *finished*. Background work
        // is a decoration now and is deliberately not consulted.
        // `reattaching: false`: a tab whose surface lost its client is queued for, not refused;
        // the flush below rebuilds the surface and types once it has attached.
        guard status(for: id)?.activity != nil, injector(for: id, reattaching: false) != nil
        else { return .notRunning }

        // Before this one joins the queue: a guide follow-up still waiting ahead of it would be typed first.
        guideGate?.promptAccepted(for: id)
        guideStages.somethingWasSent(to: id)
        remember(token, for: id)
        // `text.value`, never `raw`: `PromptText` normalises before it measures, so the
        // stripped string is the one the length and control-character guarantees actually
        // cover — and a trailing newline typed into the box would insert a blank line rather
        // than submit anything. It is also what the phone's outbox looks for verbatim in a
        // transcript page before it calls the send confirmed.
        promptQueue[id, default: []].append(
            QueuedPrompt(
                text: text.value, token: token,
                deadline: now().addingTimeInterval(Self.phonePromptWindow),
                voice: voice, enqueuedAt: now()
            )
        )
        // Tried at once rather than left for the next registry tick, so an idle tab feels
        // immediate. `flushPromptQueue(_:)` is exactly what the tick runs; this is only
        // earlier, the same relationship `injectPendingRename` has with `flushPendingRenames`.
        flushPromptQueue(id)
        // Still queued means the injection was deferred. `inject` decides *now* whether the
        // bar is busy, and its `onSent` runs inside the settle — synchronous under a test's
        // substituted `injectionSettle`, one turn later in production — so by the time this
        // line runs the entry is either gone or genuinely waiting.
        return promptQueue[id]?.contains { $0.token == token } == true ? .queued : .sent
    }

    /// The first message of an agent that takes none on its command line. Not through `submitPrompt`, which
    /// refuses a tab whose agent has not started, and not `pendingPrompts`, which a sign-in or trust screen
    /// empties: this has to wait behind them.
    private func queueOpening(for id: UUID) {
        promptQueue[id, default: []].append(QueuedPrompt(
            text: GuideLaunch.openingWords, token: UUID(), deadline: now().addingTimeInterval(Self.phonePromptWindow),
            voice: false, enqueuedAt: now()))
    }

    /// What is typed in the tab's prompt: "" for an empty one, nil when no prompt can be read. Asked on
    /// every beat, so it never goes through `injector(for:)`, which wakes a sleeping tab. A `fresh` read is
    /// not the one the screen's cache has kept for up to half a second.
    func composerDraft(of id: UUID, fresh: Bool = false) -> String? {
        guard let channel = session(for: id)?.agent.textChannel, moving[id] == nil, let screen = injectorOverride ?? surfaces[id] else { return nil }
        if fresh { surfaces[id]?.cachedVisibleContents.invalidate() }
        return channel.draft(screen)
    }

    /// Whether a prompt accepted as `.queued` is still waiting to be typed. The swarm's first
    /// prompt waits on this rather than on an event, because "typed" is the queue letting go.
    func isPromptQueued(_ token: UUID, for id: UUID) -> Bool {
        promptQueue[id]?.contains { $0.token == token } == true
    }

    /// How long `typeAppPrompt` waits for a prompt to be typed.
    var appPromptWait: Duration = .seconds(5)

    /// `submitPrompt` for something Flight Deck itself must tell an agent: whether the agent has
    /// it. **Queued is not told.** A queued prompt can expire unread or go with the app, and no
    /// phone is holding its token to notice, so a caller that hears `false` says it another way.
    /// The prompt stays queued; a caller that does not want it said twice withdraws it.
    func typeAppPrompt(_ text: String, token: UUID, to id: UUID) async -> Bool {
        guard submitPrompt(text, token: token, to: id).errorCode == nil else { return false }
        // Even a prompt that can be typed now is still queued here: `inject` settles first.
        let deadline = ContinuousClock.now + appPromptWait
        while isPromptQueued(token, for: id), ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(50))
        }
        return !isPromptQueued(token, for: id)
    }

    /// Whether a queued prompt is past taking back: its channel has been told to go ahead and has not
    /// said how it went. Codex and OpenCode report the turn it starts before that.
    func isPromptSending(_ token: UUID, for id: UUID) -> Bool { sendingPrompts[id] == token }

    /// The queued prompt each tab's channel is sending. See `isPromptSending`.
    private var sendingPrompts: [UUID: UUID] = [:]

    /// Takes back a queued prompt nobody should receive any more — a swarm agent that never
    /// showed a composer has had its claim returned to open, and its task prompt must not be
    /// typed into it minutes later.
    func withdrawQueuedPrompt(_ token: UUID, from id: UUID) {
        promptQueue[id]?.removeAll { $0.token == token }
        if promptQueue[id]?.isEmpty == true { promptQueue[id] = nil }
    }

    /// `withdrawQueuedPrompt`, refusing one whose typing has begun: its turn may already be running
    /// (codex's daemon reports `busy` before it answers the send), so it was sent and not taken back.
    func withdrawUntypedPrompt(_ token: UUID, from id: UUID) -> Bool {
        guard isPromptQueued(token, for: id),
              !(injecting.contains(id) && promptQueue[id]?.first?.token == token) else { return false }
        withdrawQueuedPrompt(token, from: id)
        return true
    }

    /// Whether anything is waiting to be typed into this tab as a message.
    func hasQueuedPrompt(for id: UUID) -> Bool { promptQueue[id] != nil || pendingPrompts[id] != nil }

    /// Classifies what the tab's live surface reads as, for the typing-path instrumentation.
    /// A pure read (no fleet-state mutation), same contract as `viewport(of:)`.
    func promptTypingComposerState(for id: UUID) -> String {
        guard let inj = injector(for: id) else {
            return reattachingSurfaces.contains(id) ? "detached" : "noInjector"
        }
        guard let vp = inj.readViewport() else { return "viewportNil" }
        if vp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "viewportEmpty" }
        let empty = session(for: id)?.agent.textChannel?.isComposerEmpty(inj) ?? false
        return "\(empty ? "boxEmpty" : "boxNonEmpty")(vp=\(vp.count))"
    }

    /// Emits one `.typing` record through the same sink dialog records use.
    private func logPromptTyping(_ stage: String, for id: UUID) {
        promptLifecycleSink(PromptLifecycleRecord(
            session: id,
            event: .typing(
                stage: stage,
                activity: statuses[id].map { String(describing: $0.activity) },
                selected: selectedSessionID == id,
                injector: injector(for: id) != nil,
                composer: promptTypingComposerState(for: id)
            )
        ))
    }

    /// Files a token against a tab, oldest evicted first. See `acceptedPromptTokens`.
    private func remember(_ token: UUID, for id: UUID) {
        var tokens = acceptedPromptTokens[id, default: []]
        tokens.append(token)
        if tokens.count > Self.maxRememberedPromptTokens {
            tokens.removeFirst(tokens.count - Self.maxRememberedPromptTokens)
        }
        acceptedPromptTokens[id] = tokens
    }

    /// Types the head of every tab's queue that is finally ready for it.
    ///
    /// Driven by the registry scan for the reason `flushPendingPrompts` is: what a queued
    /// prompt waits on — a turn ending, a draft being cleared, claude finishing its boot — is
    /// often not a status change at all, so gating the retry on one would strand it.
    private func flushPromptQueue() {
        promptTypingLogged = promptTypingLogged.filter { promptQueue[$0.key] != nil }
        if !typedPrompts.isEmpty {
            let currentTime = now()
            typedPrompts = typedPrompts
                .mapValues { $0.filter { currentTime < $0.prompt.deadline } }
                .filter { !$0.value.isEmpty }
        }
        for id in promptQueue.keys { flushPromptQueue(id) }
        // After the flush, whose expiry can empty a closed tab's queue. A closed tab keeps its
        // tokens only while it still holds a prompt they guard (see `closeSession`).
        acceptedPromptTokens = acceptedPromptTokens.filter {
            promptQueue[$0.key] != nil || locate($0.key) != nil
        }
    }

    /// A new claude process now backs `tab`'s conversation. Puts back into `promptQueue`, at
    /// the front and in their original order, the prompts typed into an earlier process that
    /// its transcript shows were still in claude's queue when it stopped. See `typedPrompts`.
    ///
    /// Each prompt keeps its token and its deadline. The phone's outbox is matched on the
    /// token, so a second `promptTyped` is a no-op there. The deadline is still the one from
    /// `submitPrompt`, so a prompt older than `phonePromptWindow` expires through the queue's
    /// own path, and the phone hears `promptExpired` rather than nothing.
    private func requeuePromptsLostInRestart(_ tab: UUID, to anchor: ConversationPin.Anchor) {
        guard let typed = typedPrompts[tab], let session = session(for: tab) else { return }
        // Only prompts typed into some other process. One typed into this same process is
        // still in its queue. That happens when an anchor drops for a tick and comes back,
        // which a second account's first scan causes.
        let earlier = typed.filter { $0.anchor != nil && $0.anchor != anchor }
        guard let since = earlier.map(\.typedAt).min() else { return }
        // Every prompt in `earlier` is settled now. The ones the old process took are done,
        // and the ones it did not take go back in the queue. None of them may be checked a
        // second time.
        typedPrompts[tab] = typed.filter { !earlier.contains($0) }
        if typedPrompts[tab]?.isEmpty == true { typedPrompts.removeValue(forKey: tab) }
        // Claude stamps the enqueue about when the Return lands, which can be a moment before
        // `onSent` runs. A second of slack covers that, and a restart takes longer than that.
        var orphaned = ClaudeQueueLedger.orphanedEnqueues(
            in: expectedTranscriptURL(for: session, cwd: session.transcriptDirectory),
            since: since.addingTimeInterval(-1))
        let queued = Set(promptQueue[tab, default: []].map(\.token))
        var lost: [QueuedPrompt] = []
        for entry in earlier.sorted(by: { $0.typedAt < $1.typedAt }) {
            let text = ClaudeQueueLedger.comparable(entry.prompt.text)
            guard !queued.contains(entry.prompt.token),
                  let index = orphaned.firstIndex(of: text) else { continue }
            orphaned.remove(at: index)
            lost.append(entry.prompt)
        }
        guard !lost.isEmpty else { return }
        promptQueue[tab] = lost + promptQueue[tab, default: []]
    }

    /// One tab's turn at the input box.
    ///
    /// **The head only, never the whole queue — this loop's own rule, not the only thing left
    /// enforcing it.** `inject` submits with a Return, so a second entry in the same pass would
    /// be typed into a bar that has just started a turn. The screen right after a submit — the
    /// echo, `busy-echo-only` — used to be refused by `hasComposerBox`, which gave the legacy
    /// path an accidental backstop behind this rule. Both halves of that are gone: a tab
    /// reporting `.live` is gated on the dialog veto, which an echo-only screen trips neither
    /// rule of, and `hasComposerBox` now **accepts** that screen too, because it is a real
    /// composer and refusing it lost renames (see
    /// `ClaudeComposerDetectorTests.testTheEchoOnlyScreenRightAfterSubmittingIsAComposer`).
    /// `injectionGate`'s own `guard !injecting.contains(id)` is a second, independent guard
    /// against exactly the case this rule protects: the mark set before `inject` calls out is
    /// held across the settle, so a second `inject` in the same pass is refused there too. That
    /// makes it a backstop, not a design assumption this loop is allowed to lean on — the
    /// head-only rule is what this loop actually relies on. One per pass, and the next pass is
    /// a registry tick away — by which point the screen has moved on and the second prompt is
    /// typed mid-turn, which claude queues, which is the point.
    private func flushPromptQueue(_ id: UUID) {
        // Expiry first, and it runs whether or not this tab can be typed into: a queue that
        // is never drained because its tab lost its surface must still empty itself.
        let currentTime = now()
        // Captured before the filter drops them, because a phone is waiting on each one. The
        // window expiring is not an error on anyone's part — the tab was busy longer than the
        // message stayed worth typing — but it IS the end of that message, and the only place
        // that fact exists. Dropping these silently left the phone's outbox row saying
        // "Waiting for your Mac to type this" about a prompt that no longer existed anywhere,
        // with the `.queued` ack as the last thing it had ever been told.
        let expired = promptQueue[id]?.filter { currentTime >= $0.deadline } ?? []
        promptQueue[id] = promptQueue[id]?.filter { currentTime < $0.deadline }
        if promptQueue[id]?.isEmpty == true { promptQueue.removeValue(forKey: id) }
        if !expired.isEmpty {
            emit(expired.map { .promptExpired(id: id, token: $0.token) })
        }
        guard let head = promptQueue[id]?.first else { return }
        // A closed tab's queue waits for a reopen on the same id (see `closeSession`). Until
        // then only the expiry above runs: there is no surface to type into, and asking for
        // one would wake whatever the sleep controller still remembers for this id.
        guard locate(id) != nil else { return }
        // Both other users of this input box go first, and neither costs anything to wait
        // for: a rename is a direct user action that clears within a tick or two, and the
        // resume queue holds text that stops making sense in two minutes. This queue has
        // fifteen.
        //
        // **The rename holds only a prompt that would be typed at the same composer.** A
        // codex tab on its account's shared daemon is sent the prompt as `turn/start`, which
        // reads no screen, while its rename still types and keeps every screen gate. On
        // 2026-11-25 a new codex tab's rename deferred on a screen this build could not read,
        // and a phone prompt queued behind it was never tried, acked and then reported
        // `neverDelivered`. `injectionGate` still refuses while a rename is mid-drive
        // (`injecting`), so the two cannot interleave.
        guard pendingPrompts[id] == nil else { return }
        if pendingRenames[id] != nil, !promptGoesOffScreen(id) { return }
        // Spoken prompts are typed mid-turn on purpose, as typed ones are. Holding them until
        // idle lost them at `phonePromptWindow` behind a long turn. The cost: a mid-turn prompt
        // gets no voice marker, so its reply goes unconditioned, and may be read at the wrong
        // moment, until the voice control tower ships
        // (docs/superpowers/specs/2026-12-16-voice-control-tower-design.md).
        //
        // No marker, because claude often attaches a mid-turn prompt to the running turn without
        // firing `UserPromptSubmit`, and an interrupted turn usually fires no `Stop`. The marker
        // would then wait for the next prompt typed at the desk and tell that one it is on a
        // call. Read here and not in `onSent`, where the status may already be busy with the turn
        // this prompt started. `agentActivity`, so subagents over an idle composer do not count
        // (unless claude reports that state as waiting: FOLLOWUPS, "Voice fixes before the tower").
        let startsATurn = statuses[id]?.agentActivity == .idle
        // Same token, same refusal as last time writes nothing and reads no viewport: see
        // `promptTypingLogged`. A new head token starts over, so each prompt is still traced.
        if promptTypingLogged[id]?.token != head.token {
            promptTypingLogged[id] = (head.token, nil)
            logPromptTyping("attempt", for: id)
        }
        let started = inject(
            head.text,
            into: id,
            // Re-checked after the settle: the tab can be closed, or the entry can expire,
            // while claude repaints. Matched on the TOKEN and not on the text, because two
            // identical messages are two messages and retiring the wrong one loses the other.
            // The tab is asked for too: a close keeps the queue for a reopen, so the head can
            // still be this token while the surface that was being typed into is gone.
            stillWanted: { [weak self] in
                guard let self, self.locate(id) != nil, self.promptQueue[id]?.first?.token == head.token else { return false }
                // The channel asks this last, and goes ahead on a yes.
                self.sendingPrompts[id] = head.token
                return true
            },
            onSent: { [weak self] in
                guard let self, self.locate(id) != nil,
                      self.promptQueue[id]?.first?.token == head.token else { return }
                self.promptQueue[id]?.removeFirst()
                if self.promptQueue[id]?.isEmpty == true {
                    self.promptQueue.removeValue(forKey: id)
                }
                var typed = self.typedPrompts[id, default: []]
                typed.append(TypedPrompt(prompt: head, typedAt: self.now(), anchor: self.anchors[id]))
                if typed.count > Self.maxRememberedPromptTokens {
                    typed.removeFirst(typed.count - Self.maxRememberedPromptTokens)
                }
                self.typedPrompts[id] = typed
                // At the moment of typing, not acceptance: a queued prompt must not leave a
                // marker behind for whatever is typed at the desk before it flushes. A restart
                // requeue lands here again with the same token, which overwrites the same file.
                if head.voice, startsATurn {
                    self.voiceTurns.promptTyped(tab: id, token: head.token, enqueuedAt: head.enqueuedAt)
                }
                self.emit([.promptTyped(id: id, token: head.token)])
            },
            onFinished: { [weak self] in self?.sendingPrompts[id] = nil }
        )
        if promptTypingLogged[id]?.token == head.token, promptTypingLogged[id]?.started != started {
            promptTypingLogged[id]?.started = started
            logPromptTyping("inject=\(started)", for: id)
        }
    }

    // MARK: - Answering a dialog from a paired phone

    /// What a client's answer did.
    ///
    /// **`dispatched` is the ceiling, and that is honest rather than lazy.** The option and
    /// allow paths act across `injectionSettle` — move, wait for claude to repaint, re-read,
    /// then Return — so whether the answer LANDED is not knowable when this returns. §4's rule
    /// is the same one: `ack` means dispatched, and the observable effect arrives separately.
    /// Here it arrives twice over — the session stops being `waiting`, which the phone is
    /// pushed, and the transcript grows a `tool_result`, which the phone's next fetch reads.
    ///
    /// Everything knowable BEFORE the settle is a distinct refusal, because each sends the
    /// reader somewhere different.
    enum AnswerDispatch: Equatable {
        /// Accepted, and the driver has started. `ack`.
        case dispatched
        /// This token has already been answered for this tab. `ack`, because from the client's
        /// side a retry that lands is an answer that landed.
        case duplicate
        case unknownSession
        /// This tab's agent has no dialog Flight Deck can drive. Codex, and anything newer.
        case unsupportedAgent
        /// Nothing is blocked on this tab right now.
        case notWaiting
        /// A shape this build will not drive — see `PromptQuestion.unanswerable`.
        case unanswerable
        /// Abort only. This Mac **can** name the dialog on this tab, so a blind Escape is the
        /// wrong instrument for it — see `dispatchAbort`'s own comment.
        case promptNameable
        /// The terminal could not be read, the dialog was not on it, the answer named a
        /// different kind of dialog than the one derived, the index or the label named
        /// nothing, or another injection is already resolving for this tab.
        ///
        /// **One code for six states deliberately.** Every one means "not right now, and the
        /// phone should look again", and splitting them would invite a client to treat some as
        /// permanent and stop asking. The distinctions are worth a log line, not a wire code.
        case unreadableScreen
        /// A screen-derived dialog (`answerScreenPrompt`) whose screen no longer shows the dialog
        /// the phone drew. The same word the transcript path uses for the same fact — the phone
        /// says "your Mac has moved on" — spelled here because that path's refusal is made by
        /// `PromptService`, which has no screen to compare.
        case promptChanged

        var errorCode: String? {
            switch self {
            case .dispatched, .duplicate: return nil
            case .unknownSession: return "unknown_session"
            case .unsupportedAgent: return "unsupported_agent"
            case .notWaiting: return "not_waiting"
            case .unanswerable: return "unanswerable"
            case .promptNameable: return "prompt_nameable"
            case .unreadableScreen: return "unreadable_screen"
            case .promptChanged: return "prompt_changed"
            }
        }
    }

    /// Tokens this store has already answered with, per tab. Same shape, same bound and same
    /// reasoning as `acceptedPromptTokens` — see it for why a retry has to be free. A separate
    /// list, because a typed prompt's token and an answer's token are minted by different taps
    /// and a shared list would let one silence the other.
    private var answeredPromptTokens: [UUID: [UUID]] = [:]

    /// Where an aborted drive's description goes. See `AnswerAbort`, and `AnswerAbortLog` for
    /// the two places production puts one.
    ///
    /// A seam on the SINK rather than a `#if DEBUG` around the recording: the failure this
    /// exists for reproduces only on the installed Release build, so what gets recorded must be
    /// identical in both configurations and it is only the destination a test replaces.
    var answerAbortSink: (AnswerAbort) -> Void = AnswerAbortLog.record

    /// Where `abortPrompt` and `checkStuckPrompts` file their own `PromptLifecycleRecord`s.
    /// Same shape as `answerAbortSink` above and for the same reason: `PromptLifecycleLog.record`
    /// writes to a real file and os_log unconditionally, so a test that wants to see what this
    /// store decided — dispatch, which guard refused, or a stuck-tick's diagnosis — replaces the
    /// destination rather than the call site.
    ///
    /// **A second seam, not a reuse of `PromptService.lifecycleSink`, and that is a deliberate
    /// departure from the convention that property's own doc states** — "files through this
    /// property too rather than owning a second one, so a dialog's whole life … reads as one
    /// stream." Both of this task's callers run on the store itself: `abortPrompt` can be
    /// dispatched, and `checkStuckPrompts` runs on every registry tick, whether or not any
    /// `PromptService` has ever been attached to this store (see `openPromptProbe`'s doc for why
    /// a bare `SessionStore` in a test has none). Routing either through `PromptService` would
    /// make the store depend on a service that exists only to serve the phone, for a write the
    /// store can and must make on its own. Production behavior is identical either way — both
    /// default to `PromptLifecycleLog.record` — so the "one stream" a person reading the log
    /// sees is unaffected; only a test that wants every record now has two closures to redirect
    /// instead of one, which `FleetTestHarness.init` and `AbortPromptLoopbackTests.standUp` both
    /// do together for exactly this reason.
    var promptLifecycleSink: (PromptLifecycleRecord) -> Void = PromptLifecycleLog.record

    /// A client answered the dialog tab `id` is blocked on.
    ///
    /// `open` is the Mac's **own** derivation, from `PromptService`, never the client's claim.
    /// The command from the phone contributes a tab, a call id (already checked against this
    /// derivation by the caller), an intent, and a token. Nothing a phone sends becomes a label
    /// matched on screen. That is the difference between a remote control and a remote keyboard.
    ///
    /// **The order of the checks is load-bearing twice**, as `submitPrompt`'s is. The
    /// capability test — `AgentAdapter.dialogDriver`, and a `nil` there is the refusal —
    /// precedes the status test, so a tab that happens to be `waiting` on an agent whose
    /// dialogs this build has never read is told `unsupportedAgent` — never on this tab —
    /// rather than being let through to that terminal. And the token test precedes anything
    /// being typed, so a retry types nothing even if the screen has moved on.
    ///
    /// **A different question from `submitPrompt`'s, deliberately.** That one asks for a text
    /// channel; this asks for a dialog driver, and an agent can have the second without the
    /// first — driving a dialog needs no input box and no kill ring, only a screen grammar
    /// and arrows. Collapsing the two back into one capability would make an agent's dialogs
    /// undrivable for a reason that is about its composer.
    ///
    /// Files an `AnswerAbort` for a guard in `answerPrompt`/`dispatchAbort` that fails before any
    /// plan step exists — `drive()`'s own aborts always have a step; these never do. `from: 0,
    /// to: 0` is intentional: from/to are meaningless for a pre-move guard, so the `check` name
    /// alone carries the meaning.
    private func recordEarlyAbort(
        _ check: AnswerAbort.Check,
        expected: String? = nil,
        focused: Int? = nil,
        injector: (any TextInjecting)? = nil
    ) {
        answerAbortSink(AnswerAbort(
            check: check, step: nil, purpose: nil, from: 0, to: 0,
            expected: expected, focused: focused, viewport: injector?.readViewport()
        ))
    }

    /// Changes no fleet state and emits no `FleetEvent`: what the phone answered becomes
    /// visible through the status the agent writes and the transcript it appends.
    @discardableResult
    func answerPrompt(
        _ open: OpenPrompt, with answer: PromptAnswer, in id: UUID, token: UUID
    ) -> AnswerDispatch {
        guard let at = locate(id) else { return .unknownSession }
        let agent = repos[at.repo].sessions[at.session].agent
        // **By request id first, when the agent can be answered that way** — see
        // `AgentAdapter.promptResponder` for why it outranks a drive. The guards it keeps are
        // the ones that are not about the screen: the duplicate token, and `waiting`. An answer
        // for a prompt that is no longer pending fails on the agent's server rather than
        // landing anywhere, so the screen interlocks below have nothing left to protect.
        if let responder = agent.promptResponder, agent != .codex || open.callID.hasPrefix("codex-native:") {
            if answeredPromptTokens[id, default: []].contains(token) { return .duplicate }
            guard statuses[id]?.activity == .waiting else { return .notWaiting }
            guard let target = agentTarget(for: id) else { return .unknownSession }
            guard responder.answer(open, with: answer, for: target) else { return .unanswerable }
            remember(answered: token, for: id)
            return .dispatched
        }
        guard let driver = agent.dialogDriver else {
            return .unsupportedAgent
        }
        if answeredPromptTokens[id, default: []].contains(token) { return .duplicate }
        // `inject`'s gate, inverted. A session that is not `waiting` has no dialog up, and a
        // Return there submits whatever is in the input bar — the exact failure `inject`'s own
        // comment describes from the other side. Escape is gated too: a stray Escape into a
        // live TUI is not free either.
        guard statuses[id]?.activity == .waiting else { return .notWaiting }
        guard let injector = injector(for: id) else {
            recordEarlyAbort(.noInjector)
            return .unreadableScreen
        }
        // The same set the other two users of this terminal hold, so a rename or a queued
        // phone prompt mid-settle cannot interleave with a dialog being driven.
        guard !injecting.contains(id) else {
            recordEarlyAbort(.tabBusy, injector: injector)
            return .unreadableScreen
        }

        // A question refused WITHOUT cancelling the turn, where the agent has a key for it
        // (grok's Shift+x — see `AgentQuestionDismisser`). Read-guarded, unlike the blind deny
        // below: the shared deny on grok is Ctrl+C, which ends the agent's whole turn.
        if answer == .deny, case .question(_, let questions) = open,
           let dismisser = driver as? AgentQuestionDismisser {
            return dismissQuestion(questions, dismisser: dismisser, injector: injector, id: id, token: token)
        }

        // An agent whose list must never see a Return answers by key instead (grok — see
        // `AgentKeyedDialogDriver`). Deny stays on the shared path below: one key, nothing read.
        if let keyed = driver as? AgentKeyedDialogDriver, answer != .deny {
            return answerByKey(open, with: answer, keyed: keyed, injector: injector, id: id, token: token)
        }

        switch answer {
        case .deny:
            // **One key event, and nothing is read.** No viewport, no marker, no row
            // arithmetic, no settle, no confirmation pass. This is the path a worried person
            // reaches for, and it is deliberately the one that cannot be wrong about which row
            // it is on. It is also therefore the only answer that works on a screen this build
            // cannot parse at all. Escape is a real denial and not a dismissal: the transcript
            // closes the call `is_error=True "The user doesn't want to proceed with this tool
            // use. The tool use was rejected"`, measured against claude 2.1.241 in Task 3.
            //
            // Routing this through the interlock below for symmetry would be a regression, not
            // a tidy-up: it would make the refusal depend on a parse, so a screen that could
            // not be read would leave a person unable to say no from their phone.
            //
            // agy is the exception: its refusal is a row, so its driver reads the screen, and one that
            // found no such row pressed nothing. That is a refusal to say so, not a denial.
            guard driver.deny(injector) else {
                recordEarlyAbort(.noFocusedRow, injector: injector)
                return .unreadableScreen
            }
            remember(answered: token, for: id)
            return .dispatched

        case .allow:
            // **The approval row, and only ever the approval row.** Both shipped agents order
            // a permission dialog plain-yes / DURABLE GRANT / deny, so the target is
            // `driver.allowRow` and there is no `PromptAnswer` case that names another row
            // and no arithmetic here that can reach one. See `PromptAnswer`'s own comment,
            // and `AgentDialogDriver.allowRow` for why that number has no default: an agent
            // that inherited claude's would be one release away from granting "and don't ask
            // again" from a pocket.
            //
            // The ordering claim is checked against each agent's own captures — claude's by
            // `ChoiceDialogTests.testEveryRealDialogOpensWithTheCursorOnItsFirstRow`, codex's
            // by `CodexDialogDriverTests`. If a future build reorders the dialog, those
            // fixtures fail first — and the driver must be rewritten, not the fixtures.
            //
            // **This interlock is STRUCTURALLY WEAKER than `.option`'s for claude, and saying
            // so is the point.** A claude permission dialog's wording is assembled in the TUI
            // at display time from the live permission rule set, so it exists nowhere Flight
            // Deck can read: no transcript record carries it, and there is therefore no label
            // to confirm the row against. All that can be required after the move is that the
            // marker is ON that row. A screen that renumbered its rows would satisfy that.
            // The two paths are not equally verified and must not be read as if they were.
            //
            // **And this is why `.allow` KEPT the `focusedRow` read that `.answers` no longer
            // makes, which is deliberate rather than a job half done.** Two reasons, both
            // specific to a permission dialog:
            //
            // 1. It has no label the Mac can check — see the paragraph above. Cursor position
            //    is the only interlock this path has ever had, so dropping it would leave none.
            // 2. The target is `allowRow` = 0, and the row below it is "Yes, and don't ask
            //    again for …" — a DURABLE PERMISSION GRANT. A blind Return on a cursor somebody
            //    moved would create one, silently, from a pocket. An `.answers` drive that
            //    STOPS is recoverable — claude draws a review screen before anything commits
            //    (except on a lone single-select question, whose one press is the commit), so
            //    an abort part-way leaves a dialog a human can still finish or cancel — and
            //    that is the whole of the claim: an `.answers` drive that continues onto the
            //    wrong row commits a wrong answer, exactly as
            //    `drive(_:driver:injector:id:token:)` sets out. What is not recoverable in
            //    EITHER direction is a grant made here, which is why this path keeps its read.
            //
            // A drive that refuses here leaves the dialog up for the person at the keyboard,
            // which is the direction this path fails in on purpose.
            guard case .permission = open else {
                recordEarlyAbort(.allowNotPermission, injector: injector)
                return .unreadableScreen
            }
            guard let viewport = injector.readViewport() else {
                recordEarlyAbort(.unreadableBeforePress)
                return .unreadableScreen
            }
            // **The card said permission; the screen must not say question.** `open` is a claim
            // built from the hook log and the transcripts, and it has been wrong about which of
            // two dialogs is drawn: on 2026-12-20 an Allow for a subagent's Bash call pressed
            // Return on the main agent's question and chose its first option for the person.
            // Asked again after the move, since the settle leaves time for a dialog to change.
            guard !driver.showsQuestion(inViewport: viewport) else {
                recordEarlyAbort(.allowOnQuestion, injector: injector)
                return .unreadableScreen
            }
            guard let current = driver.focusedRow(inViewport: viewport) else {
                recordEarlyAbort(.noFocusedRow, injector: injector)
                return .unreadableScreen
            }
            return drive(
                from: current, to: driver.allowRow,
                confirm: {
                    driver.focusedRow(inViewport: $0) == driver.allowRow
                        && !driver.showsQuestion(inViewport: $0)
                },
                driver: driver, injector: injector, id: id, token: token,
                settleRetries: agent == .codex ? 9 : 0
            )

        case .answers(let selections):
            // The set path. Everything it needs is checked before a key moves: the answers fit
            // the questions the TRANSCRIPT holds, each label matches this Mac's own copy, and
            // the plan exists at all.
            guard case .question(_, let questions) = open else {
                recordEarlyAbort(.setNotQuestion, injector: injector)
                return .unreadableScreen
            }
            guard selections.count == questions.count else {
                recordEarlyAbort(.setCountMismatch, injector: injector)
                return .unreadableScreen
            }
            for (question, chosen) in zip(questions, selections) {
                for selection in chosen {
                    // A typed answer has no label in any transcript to check, so what is held
                    // to account is its position: the "Type something" row and nowhere else.
                    // Its words are judged by `AnswerPlan.plan` below, which refuses ones that
                    // would be keystrokes rather than text.
                    if selection.text != nil {
                        guard selection.index == question.options.count else {
                            recordEarlyAbort(.setLabelMismatch, injector: injector)
                            return .unreadableScreen
                        }
                        continue
                    }
                    guard question.options.indices.contains(selection.index),
                          question.options[selection.index].label == selection.label
                    else {
                        let expected = question.options.indices.contains(selection.index)
                            ? question.options[selection.index].label : nil
                        recordEarlyAbort(.setLabelMismatch, expected: expected, injector: injector)
                        return .unreadableScreen
                    }
                }
            }
            guard let plan = AnswerPlan.plan(
                for: questions,
                picks: selections.map { $0.map { $0.text.map(AnswerPlan.Pick.typed) ?? .option($0.index) } }
            ) else { return .unanswerable }
            return drive(plan, driver: driver, injector: injector, id: id, token: token)

        case .option(let index, let label):
            // `option` indexes an `AskUserQuestion`'s own options, so a permission dialog —
            // which has no options this build can enumerate — has no list for the index to
            // mean anything in.
            guard case .question(_, let questions) = open else {
                recordEarlyAbort(.optionNotQuestion, injector: injector)
                return .unreadableScreen
            }
            // **One question, and this refusal is the guard rail.** `.option` names an index
            // into ONE question's options; a set has several lists and a screen showing
            // whichever of them claude has advanced to, so the index would be counted against
            // the wrong question. Nothing drives a set yet, and refusing here is what keeps a
            // client that tries anyway from typing an answer into the wrong dialog.
            guard questions.count == 1, let question = questions.first else {
                return .unanswerable
            }
            guard question.isAnswerable else { return .unanswerable }
            // **`.option` is a commit, and a checkbox row is not.** On a multiSelect question
            // Enter TOGGLES and stays put (`question-checkbox-toggled.captured.txt`), so this
            // path would tick one box, believe it had answered, and leave the dialog open. A
            // checkbox question is answered through the whole-set payload, which knows to
            // press the action row afterwards.
            guard !question.multiSelect else { return .unanswerable }
            // The client's label against the Mac's own copy, before any screen is consulted.
            // A phone naming words this transcript never carried is a reader looking at
            // something else, and its index is not to be trusted either.
            guard question.options.indices.contains(index),
                  question.options[index].label == label
            else {
                let expected = question.options.indices.contains(index)
                    ? question.options[index].label : nil
                recordEarlyAbort(.optionLabelMismatch, expected: expected, injector: injector)
                return .unreadableScreen
            }
            guard let viewport = injector.readViewport() else {
                recordEarlyAbort(.unreadableBeforePress)
                return .unreadableScreen
            }
            guard let current = driver.focusedRow(inViewport: viewport) else {
                recordEarlyAbort(.noFocusedRow, injector: injector)
                return .unreadableScreen
            }
            // The pre-flight half of the interlock: before counting arrows across a
            // list, confirm the row the cursor is already on says what this question
            // says it should. Without it a dialog that has been answered and replaced
            // would be moved through — two keystrokes into someone else's cursor —
            // and only the re-read would catch it, too late to have sent nothing.
            //
            // A cursor outside the transcript's options is refused rather than counted
            // from: claude appends rows at display time (`Type something.`, `Chat about
            // this`) that appear in no transcript, so there is no label to confirm.
            guard question.options.indices.contains(current) else {
                recordEarlyAbort(.optionCursorOutside, focused: current, injector: injector)
                return .unreadableScreen
            }
            guard driver.row(current, reads: question.options[current].label,
                              inViewport: viewport)
            else {
                recordEarlyAbort(.optionRowMismatch, expected: question.options[current].label,
                                  focused: current, injector: injector)
                return .unreadableScreen
            }
            return drive(
                from: current, to: index,
                confirm: {
                    driver.focusedRow(inViewport: $0) == index
                        && driver.row(index, reads: label, inViewport: $0)
                },
                driver: driver, injector: injector, id: id, token: token
            )
        }
    }

    /// Answer a dialog this Mac read off the **screen** (`ScreenPromptReader`), named by a call id
    /// that is the screen's own (`ScreenPromptID`) — claude's `/login` menu, its sign-in prompt.
    ///
    /// **Everything is re-read here and nothing is trusted from the tick that offered it.** There
    /// is no transcript to derive from, so the screen is the only authority, and it is asked
    /// twice: now, before any key, whether it still shows the dialog the phone drew (`callID`
    /// equal — the identity is a hash of the menu's own words, so a different menu is a different
    /// id); and, for a menu, again after the arrows, whether the cursor landed on the row whose
    /// label the phone named. Either disagreeing is a refusal with nothing pressed — or, after
    /// the arrows, nothing further pressed — never a keypress on a row nobody chose.
    ///
    /// **Claude only**, checked first and by agent rather than by driver: another agent's
    /// `dialogDriver` knows another agent's marker, and this reader is claude's grammar.
    ///
    /// The shapes it takes, and nothing else:
    /// - a menu: `.option` or a one-question, one-pick `.answers`, with no typed text — a menu
    ///   has no "Type something" row;
    /// - a sign-in: `.answers` carrying exactly one `AnswerSelection.typed`, which is the code.
    ///   That reuses the wire's existing free-text selection rather than growing `PromptAnswer`,
    ///   whose closed vocabulary is a stated security property;
    /// - `.deny` on either: one Escape, after the identity check. Unlike a transcript dialog's
    ///   blind deny this one has just read the screen, and an Escape sent to a screen that is no
    ///   longer the dialog would interrupt a running turn.
    ///
    /// `.allow` is refused. Nothing on a screen menu is a permission.
    ///
    /// **Labels never reach the unified log.** The aborts below pass no `expected` — that string
    /// is part of `AnswerAbort.summary`, which goes to os_log — and a sign-in's aborts pass no
    /// viewport at all, since the whole screen is the authorize URL and its `state`.
    @discardableResult
    func answerScreenPrompt(
        _ call: String, with answer: PromptAnswer, in id: UUID, token: UUID
    ) -> AnswerDispatch {
        guard let at = locate(id) else { return .unknownSession }
        let agent = repos[at.repo].sessions[at.session].agent
        let trustScreen = agent.trustScreen
        // grok is here for its folder-trust screen alone (`GrokTrustScreen`); every other grok
        // dialog is answered by the transcript-derived path in `answerPrompt`.
        guard agent == .claude || agent == .codex || trustScreen?.isAnswerable == true, let driver = agent.dialogDriver
        else { return .unsupportedAgent }
        if answeredPromptTokens[id, default: []].contains(token) { return .duplicate }
        guard statuses[id]?.activity == .waiting else { return .notWaiting }
        guard let injector = injector(for: id) else {
            recordScreenAbort(.noInjector)
            return .unreadableScreen
        }
        guard !injecting.contains(id) else {
            recordScreenAbort(.tabBusy)
            return .unreadableScreen
        }
        guard let viewport = injector.readViewport() else {
            recordScreenAbort(.unreadableBeforePress)
            return .unreadableScreen
        }
        let parseScreen: (String) -> OpenPrompt? = switch agent {
        case .codex: CodexScreenPrompt.read
        case .claude: { ScreenPromptReader.read(inViewport: $0) }
        default: { trustScreen?.read(inViewport: $0)?.prompt }
        }
        guard let seen = parseScreen(viewport), seen.callID == call else {
            recordScreenAbort(.screenPromptChanged)
            return .promptChanged
        }

        if answer == .deny {
            remember(answered: token, for: id)
            // A screen answered by key is declined by the key its decline row prints; Escape or
            // Ctrl+C on it is a guess nobody probed.
            if let trust = trustScreen?.read(inViewport: viewport), let keys = trust.keys,
               let decline = trust.declineRow {
                injector.sendCharacterKey(keys[decline])
            } else {
                driver.deny(injector)
            }
            return .dispatched
        }

        switch seen {
        case .signIn:
            guard case .answers(let selections) = answer, selections.count == 1,
                  selections[0].count == 1, let typed = selections[0].first?.text
            else {
                recordScreenAbort(.screenAnswerShape)
                return .unanswerable
            }
            // Trimmed first, so a code pasted from a page with a trailing newline is the code;
            // what remains is held to `acceptsTyped`'s rule (no control characters, which in
            // claude's one-line field are Return and Escape). The length cap is a sanity bound:
            // the code is a short token, and a megabyte is not one.
            let code = typed.trimmingCharacters(in: .whitespacesAndNewlines)
            guard AnswerPlan.acceptsTyped(code), code.count <= Self.maxSignInCodeLength else {
                recordScreenAbort(.signInTextRefused)
                return .unanswerable
            }
            remember(answered: token, for: id)
            injecting.insert(id)
            injector.sendText(code)
            // The same seam every drive settles on, then the screen once more: the paste has to
            // repaint into the field, and the sign-in must STILL be what is up. A login finished
            // in the Mac's own browser in the meantime would put claude on its next screen, and a
            // Return there submits whatever that screen has focused.
            injectionSettle { [weak self] in
                guard let self else { return }
                defer { self.injecting.remove(id) }
                guard let after = injector.readViewport(),
                      parseScreen(after)?.callID == call
                else {
                    self.recordScreenAbort(.screenPromptChanged)
                    return
                }
                injector.sendReturn()
            }
            return .dispatched

        case .question(_, let questions):
            guard questions.count == 1, let question = questions.first else { return .unanswerable }
            let index: Int
            let label: String
            switch answer {
            case .option(let i, let l):
                (index, label) = (i, l)
            case .answers(let selections):
                guard selections.count == 1, selections[0].count == 1,
                      let pick = selections[0].first, pick.text == nil
                else {
                    recordScreenAbort(.screenAnswerShape)
                    return .unanswerable
                }
                (index, label) = (pick.index, pick.label)
            case .allow, .deny:
                return .unanswerable
            }
            // The folder-trust screen has no numbered rows since claude 2.1.310, so `driver`'s
            // interlock — which requires them — reads nothing on it. Its own reader carries the
            // same two facts, the cursor and each row's words, and the same checks are made of
            // them: before any key, and again after the arrows, before the Return.
            if let trust = trustScreen?.read(inViewport: viewport) {
                guard trust.rows.indices.contains(index), trust.rows[index] == label else {
                    recordScreenAbort(.screenRowMismatch, focused: trust.focused, viewport: viewport)
                    return .unreadableScreen
                }
                // A screen with no cursor to drive (grok's) is answered by the row's own key:
                // one press, after the identity and row checks above, and nothing to land on.
                if let keys = trust.keys {
                    remember(answered: token, for: id)
                    injector.sendCharacterKey(keys[index])
                    return .dispatched
                }
                return drive(
                    from: trust.focused, to: index,
                    confirm: {
                        guard let landed = trustScreen?.read(inViewport: $0) else { return false }
                        return landed.focused == index && landed.rows[index] == label
                            && landed.prompt.callID == call
                    },
                    driver: driver, injector: injector, id: id, token: token,
                    // Re-read for up to ~1 s for the arrow to show, sending nothing more. Both
                    // live misses so far (17:37:50 and 18:31:57 in flight-deck-answer.log) were a
                    // freshly reattached tab whose arrow had not repainted by the first read.
                    settleRetries: 9
                )
            }
            // A framed panel (`/chrome` in 2.1.346) has unnumbered rows too, so the same holds:
            // its own reader carries the cursor and the labels, checked before any key and again
            // after the arrows. Asked only when the call is the panel's, so a numbered menu on
            // the same screen keeps the path below.
            if agent == .claude, let panel = ScreenPromptReader.panel(inViewport: viewport),
               panel.prompt.callID == call {
                guard panel.rows.indices.contains(index), panel.rows[index].label == label else {
                    recordScreenAbort(.screenRowMismatch, focused: panel.focused, viewport: viewport)
                    return .unreadableScreen
                }
                return drive(
                    from: panel.focused, to: index,
                    confirm: {
                        guard let landed = ScreenPromptReader.panel(inViewport: $0) else { return false }
                        return landed.focused == index && landed.rows.indices.contains(index)
                            && landed.rows[index].label == label && landed.prompt.callID == call
                    },
                    driver: driver, injector: injector, id: id, token: token,
                    settleRetries: 9
                )
            }
            // The client's label against the Mac's own reading of this very screen — the same
            // check `.option` makes against a transcript, with the screen as the copy.
            guard question.options.indices.contains(index),
                  question.options[index].label == label,
                  driver.row(index, reads: label, inViewport: viewport),
                  let current = driver.focusedRow(inViewport: viewport),
                  question.options.indices.contains(current)
            else {
                // The one abort that carries the screen, because it is the one that has just
                // verified the screen is a MENU — a menu's rows are what a person needs to see
                // to tell a parser bug from a stale tap, and nothing on it is a URL.
                recordScreenAbort(.screenRowMismatch,
                                  focused: driver.focusedRow(inViewport: viewport),
                                  viewport: viewport)
                return .unreadableScreen
            }
            return drive(
                from: current, to: index,
                confirm: {
                    driver.focusedRow(inViewport: $0) == index
                        && driver.row(index, reads: label, inViewport: $0)
                        && parseScreen($0)?.callID == call
                },
                driver: driver, injector: injector, id: id, token: token,
                settleRetries: agent == .codex ? 9 : 0
            )

        case .permission:
            return .unanswerable
        }
    }

    /// Files an abort for `answerScreenPrompt`. **No `expected` and, by default, no viewport**:
    /// the first is part of `AnswerAbort.summary`, which goes to the unified log, and the second
    /// is the whole screen — which, while a sign-in is up, is the authorize URL and its `state`.
    /// A caller passes a viewport only after it has verified the screen holds neither.
    private func recordScreenAbort(
        _ check: AnswerAbort.Check, focused: Int? = nil, viewport: String? = nil
    ) {
        answerAbortSink(AnswerAbort(
            check: check, step: nil, purpose: nil, from: 0, to: 0, expected: nil,
            focused: focused, viewport: viewport
        ))
    }

    /// A sign-in code is a short token. This bounds what a phone can paste into claude's field,
    /// not what claude accepts; it is far above any real code and far below a document.
    private static let maxSignInCodeLength = 1024

    /// Escape, sent blind, for a dialog this Mac cannot name at all.
    ///
    /// **Every attempt is logged, dispatch and every refusal alike** — unlike `answerPrompt`,
    /// which is recorded by its caller (`PromptService.answer`, through `lifecycleSink`) because
    /// that caller also knows `sent`/`open` call ids worth writing down. There is no such
    /// caller here and no call ids to compare, so this writes its own `.aborted` record rather
    /// than leaving that to whoever dispatches it — the store is the only thing that knows which
    /// guard actually stopped it, and a record with no writer is a record that does not exist.
    @discardableResult
    func abortPrompt(in id: UUID, token: UUID) -> AnswerDispatch {
        // Taken once, up front, and used twice: as the guard inside `dispatchAbort` and as this
        // record's account of what this Mac believed at the instant Escape was considered.
        // Once, because it is a transcript tail read — asking twice would be two reads and, far
        // worse, two answers, so the line in the log could disagree with the decision it
        // describes.
        let probe = probeVerdict(for: id)
        let outcome = dispatchAbort(in: id, token: token, probe: probe)
        promptLifecycleSink(PromptLifecycleRecord(
            session: id,
            // `sent` and not just `code`: `.dispatched` and `.duplicate` both report no error,
            // so without this the log could not say how many Escapes were actually typed — a
            // replayed token no-ops before `driver.deny` and reads identically to a keystroke.
            // That ambiguity was the previously-deferred one, and the abort story cannot be
            // audited with it in place.
            event: .aborted(code: outcome.errorCode, sent: outcome == .dispatched, probe: probe)
        ))
        return outcome
    }

    /// What this Mac's own dialog derivation says about `id` right now, in the shape the
    /// `.aborted` record carries. See `openPromptProbe` for why it can be absent entirely.
    private func probeVerdict(for id: UUID) -> PromptLifecycleRecord.AbortProbe {
        guard let probe = openPromptProbeInline ?? openPromptProbe else { return .unavailable }
        guard let result = probe(id) else { return .nameable }
        switch result {
        case .success: return .nameable
        case .failure(let code): return .unnameable(code: code.code)
        }
    }

    /// `answerPrompt`'s own guards, in the same order, minus the call comparison it has nothing
    /// to compare — there is no call on either side of this path, which is the entire premise
    /// `FleetCommand.abortPrompt` documents. The action is `driver.deny`, one key event with no
    /// viewport parse: the only answer that works on a screen this build cannot read, which is
    /// exactly the screen this exists for.
    ///
    /// **`notWaiting` is not a formality.** A stray Escape typed into a live TUI is not free —
    /// `answerPrompt`'s own comment on this same guard says so — so a session that left
    /// `waiting` between the phone drawing its card and the tap landing is refused exactly as
    /// hard here as it would be for a normal answer.
    ///
    /// **`promptNameable` is the guard that stops this Mac trusting the phone about its own
    /// screen.** Everything the phone weighs before drawing Blocked is phone-side: its chase
    /// exhausted, its feed holds no card. None of that is evidence that *this Mac* cannot name
    /// the dialog — an unparseable body or a page that never landed produces the same phone
    /// state over a call `PromptService.openPrompt` resolves perfectly well, and Escape there
    /// blind-denies a real tool call nobody was shown. So when the probe can name it, this
    /// command is refused as the wrong instrument: a nameable dialog has `answerPrompt`, which
    /// carries a call id and can be checked. A distinct code, not one of the five above, because
    /// none of them is true — the tab exists, its agent is drivable, it is waiting, and its
    /// screen is readable.
    ///
    /// **Costs codex nothing.** `openPromptProbeInline` runs `PromptService.pushedOpenPrompt`, which
    /// refuses a codex tab `unsupported_agent` before reading anything — a refusal, so
    /// `.unnameable`, so codex tabs stay abortable exactly as before. A store with no probe at
    /// all (`openPromptProbe` nil — every test with no fleet behind it) is `.unavailable` and
    /// is not refused either: an absent derivation is not a naming.
    private func dispatchAbort(
        in id: UUID, token: UUID, probe: PromptLifecycleRecord.AbortProbe
    ) -> AnswerDispatch {
        guard let at = locate(id) else { return .unknownSession }
        // Ahead of the activity check below, on purpose — see `answerPrompt`'s own comment on
        // this same ordering, which this guard mirrors exactly. **Untestable by fixture today,
        // for the reason `AnswerPromptTests.testAnIdleCodexTabIsRefusedByTheStatusGateLikeAnyOther`
        // records rather than hides**: `AgentID` has exactly two cases and both now carry a real
        // `dialogDriver` (`ClaudeAdapter`'s and `CodexAdapter`'s), so nothing reachable through
        // `newSession` can make this `nil` — it would take a third agent. The order is pinned in
        // prose here and in `answerPrompt`'s doc, not by a passing assertion, until one exists.
        guard let driver = repos[at.repo].sessions[at.session].agent.dialogDriver else {
            return .unsupportedAgent
        }
        if answeredPromptTokens[id, default: []].contains(token) { return .duplicate }
        guard statuses[id]?.activity == .waiting else { return .notWaiting }
        // After the status gate, because a tab that is not waiting has no dialog to name and
        // `not_waiting` is the truer sentence; before the screen, because this is a question
        // about the transcript and reaching a terminal to answer it would be backwards.
        if probe == .nameable { return .promptNameable }
        guard let injector = injector(for: id) else {
            recordEarlyAbort(.noInjector)
            return .unreadableScreen
        }
        // The same set the other two users of this terminal hold, so a rename or a queued
        // phone prompt mid-settle cannot interleave with a dialog being driven.
        guard !injecting.contains(id) else {
            recordEarlyAbort(.tabBusy, injector: injector)
            return .unreadableScreen
        }
        // An agent that can refuse by request id does, rather than sending a blind key — it
        // rejects exactly what is pending, subagents' requests included.
        if let responder = repos[at.repo].sessions[at.session].agent.promptResponder,
           let target = agentTarget(for: id),
           repos[at.repo].sessions[at.session].agent != .codex ||
               (target.adapter as? CodexAdapter)?.nativeDialogs?.openPrompt(for: target.location.binding.conversationID) != nil {
            responder.abort(for: target)
        } else if let dismisser = driver as? AgentQuestionDismisser,
                  let screen = injector.readViewport(),
                  dismisser.dismissStep(for: nil, inViewport: screen).startsDismiss {
            // A question card is what is up: dismissed, so the turn goes on, rather than the
            // blind deny's Ctrl+C ending it. Anything else — a permission card, a screen this
            // build cannot read — keeps the blind deny this path exists for.
            injecting.insert(id)
            performDismiss(nil, dismisser: dismisser, injector: injector, id: id, phase: .start, rereads: 0)
        } else {
            // agy's, which presses nothing when it finds no refusal on screen. See `answerPrompt`.
            guard driver.deny(injector) else {
                recordEarlyAbort(.noFocusedRow, injector: injector)
                return .unreadableScreen
            }
        }
        // Only now: a tap that pressed nothing has to work when it is sent again.
        remember(answered: token, for: id)
        return .dispatched
    }

    /// `answerPrompt`'s `.deny` for a question an `AgentQuestionDismisser` can dismiss. The first
    /// read is checked here, synchronously, so a screen that does not show this question's card
    /// with a key it can take — another card, an open editor, nothing — is refused
    /// `unreadable_screen` with nothing sent and the screen filed (`keyed-screen-mismatch`).
    private func dismissQuestion(
        _ questions: [PromptQuestion], dismisser: AgentQuestionDismisser,
        injector: TextInjecting, id: UUID, token: UUID
    ) -> AnswerDispatch {
        guard let viewport = injector.readViewport() else {
            recordEarlyAbort(.unreadableBeforePress)
            return .unreadableScreen
        }
        guard dismisser.dismissStep(for: questions, inViewport: viewport).startsDismiss else {
            answerAbortSink(AnswerAbort(check: .keyedScreenMismatch, step: nil, purpose: nil, from: 0, to: 0,
                                        expected: Self.dismissExpectation, focused: nil, viewport: viewport))
            return .unreadableScreen
        }
        remember(answered: token, for: id)
        injecting.insert(id)
        performDismiss(questions, dismisser: dismisser, injector: injector, id: id, phase: .start, rereads: 0)
        return .dispatched
    }

    /// Where a dismiss drive is. Each phase re-reads before it acts and never re-sends its own
    /// keys: a Tab or a dismiss that has not repainted yet is waited for (`keyedRereads`
    /// settles), not pressed again — a second Shift+x on the NEXT card would dismiss a question
    /// nobody refused.
    enum DismissPhase: Int { case start = 0, refocused = 1, pressed = 2 }

    /// The `expected` an aborted dismiss files: what the drive was waiting to see.
    private static let dismissExpectation = "question card holding the keyboard"

    private func performDismiss(
        _ questions: [PromptQuestion]?, dismisser: AgentQuestionDismisser,
        injector: TextInjecting, id: UUID, phase: DismissPhase, rereads: Int
    ) {
        guard let screen = injector.readViewport() else {
            answerAbortSink(AnswerAbort(check: .unreadableBeforePress, step: phase.rawValue, purpose: nil,
                                        from: 0, to: 0, expected: nil, focused: nil, viewport: nil))
            injecting.remove(id)
            return
        }
        func send(_ keys: [KeyedKeystroke], then next: DismissPhase) {
            for key in keys {
                switch key {
                case .character(let character): injector.sendCharacterKey(character)
                case .arrowUp: injector.sendArrowUp()
                case .arrowDown: injector.sendArrowDown()
                case .paste(let text): injector.sendText(text)
                case .returnKey: injector.sendReturn()
                case .tab: injector.sendTab()
                }
            }
            injectionSettle { [weak self] in
                self?.performDismiss(questions, dismisser: dismisser, injector: injector, id: id,
                                     phase: next, rereads: 0)
            }
        }
        switch (phase, dismisser.dismissStep(for: questions, inViewport: screen)) {
        case (.pressed, .absent):
            injecting.remove(id)   // the card closed: dismissed
            return
        case (.start, .press(let keys)), (.refocused, .press(let keys)):
            send(keys, then: .pressed)
            return
        case (.start, .refocus(let keys)):
            send(keys, then: .refocused)
            return
        default:
            break
        }
        if rereads < Self.keyedRereads {
            injectionSettle { [weak self] in
                self?.performDismiss(questions, dismisser: dismisser, injector: injector, id: id,
                                     phase: phase, rereads: rereads + 1)
            }
            return
        }
        answerAbortSink(AnswerAbort(
            check: .keyedScreenMismatch, step: phase.rawValue, purpose: nil, from: 0, to: 0,
            expected: phase == .pressed ? "question card closed" : Self.dismissExpectation,
            focused: nil, viewport: screen))
        injecting.remove(id)
    }

    /// Answer a whole set of questions in one drive.
    ///
    /// **The plan is built first and the screen is not read to decide anything.** `AnswerPlan`
    /// knows every move and press from the transcript and the reader's choices, so this walks a
    /// fixed program; all the screen is asked, once per step, is whether a select list is on it
    /// at all. Nothing else here is derived from what is drawn.
    ///
    /// **The per-step cursor and label checks were removed because they refused a screen with
    /// nothing wrong with it.** `ChoiceDialog.list()` needs a contiguous run of numbered rows,
    /// and an option description that wraps onto a line beginning `0. ` breaks that run — so
    /// `focusedRow` returned nil and every answer to that dialog was refused, deterministically,
    /// for as long as it was on screen. The capture is
    /// `Fixtures/Claude/question-numbered-description.captured.txt` and the drive over it is
    /// `AnswerPromptTests.testASetIsDrivenOnAScreenWhoseDescriptionBreaksTheListParse`.
    ///
    /// **What that costs, stated exactly, because the obvious sentence about it is wrong.**
    /// claude shows a review screen listing every question with its chosen answer and asks
    /// "Ready to submit your answers?" — for a set or a checkbox question; a lone single-select
    /// question has none, and its one press commits — and that screen bounds a drive that
    /// **STOPS**, not one that continues wrong. The plan's last step is an unconditional `.submit`
    /// (`AnswerPlan.plan`), so a press that landed on the wrong row is carried straight through
    /// to the commit by the very next step. "Continues wrong" is the new failure mode and it is
    /// the one `cursorBeforePress` and `landingAfterMove` used to catch:
    ///
    /// - a cursor the plan did not expect (a human touched the terminal, or claude opened a
    ///   dialog this Mac's transcript copy does not describe) selects a neighbouring option, and
    ///   the submit step presses again on whatever follows.
    ///   `AnswerDiagnosticsTests.testACursorSomewhereElseCommitsTheWrongAnswer` pins as much of
    ///   that as a fake can: a Return goes out while the marker sits on a row the reader did not
    ///   choose, and nothing is filed. The spy models no review screen and no commit, so the
    ///   press is what is asserted — the commit is this paragraph's reasoning, not the test's;
    /// - a dropped or unrepainted arrow does the same thing one row over.
    ///
    /// **And multiSelect is NOT the bounded case — it is the worse one.** A previous version of
    /// this comment offered it as the consolation ("a mis-landed press only toggles a box"),
    /// which is false of the step that matters. `AnswerPlan.plan` gives every multiSelect
    /// question a `.action` step onto `actionRow(optionCount:)`, and that row is `Next`/`Submit`:
    /// it advances the question rather than toggling anything, so a multiSelect drive contains a
    /// committing press even when every keystroke lands. Two things make it worse than
    /// single-select rather than better:
    ///
    /// - that `.action` press, landing one row off, hits a checkbox or one of the unnumbered
    ///   `Type something` / `Chat about this` rows `ChoiceDialog` documents below it, and the
    ///   unconditional `.submit` then fires a Return into whatever that opened —
    ///   `AnswerDiagnosticsTests.testAMissingActionRowNoLongerStopsACheckboxDrive` is the
    ///   sibling case, with the action row simply absent;
    /// - the cursor CARRIES from step to step inside one multiSelect question (`AnswerPlan.plan`
    ///   says so at the only place it does), so one bad landing displaces every later step of
    ///   that question, where a single-select question's steps each start from row 0 afresh.
    ///
    /// Nothing here is more bounded than anything else; the honest summary is that the screen no
    /// longer stops a plan that has gone wrong, and what remains is that a stopped drive still
    /// leaves a dialog a person can finish.
    ///
    /// **`.allow` is not driven this way, and the asymmetry is deliberate**, for two reasons
    /// that belong to it alone — no label to check a row against, and a durable permission grant
    /// one row below its target — both written out at its own call site above.
    private func drive(
        _ plan: AnswerPlan,
        driver: any AgentDialogDriver,
        injector: TextInjecting,
        id: UUID,
        token: UUID
    ) -> AnswerDispatch {
        remember(answered: token, for: id)
        injecting.insert(id)
        perform(plan.steps, at: 0, driver: driver, injector: injector, id: id)
        return .dispatched
    }

    /// One step, then the next from inside its settle. Recursive rather than a loop because
    /// each press repaints asynchronously and the next step is only meaningful once the
    /// repaint has landed — the same 120ms seam `injectionSettle` is everywhere else.
    private func perform(
        _ steps: [AnswerPlan.Step],
        at index: Int,
        driver: any AgentDialogDriver,
        injector: TextInjecting,
        id: UUID
    ) {
        guard index < steps.count else { injecting.remove(id); return }
        let step = steps[index]

        // One guard per check, so that whichever one refused has a NAME: an abort sends no
        // further key and is otherwise indistinguishable from a drive that finished.
        //
        // **This read happens BEFORE the arrow burst and the settle, so it sits one settle plus
        // N keystrokes ahead of the Return it is guarding.** The post-move re-read used to close
        // that window; it was removed with the rest of the per-step screen reading, so a dialog
        // that closes inside the seam is pressed into whatever replaced it. Stated rather than
        // hidden — it is the same window `drive(from:to:confirm:)` below still closes for
        // `.allow` and `.option`.
        guard let screen = injector.readViewport() else {
            note(.unreadableBeforePress, step: index, step, viewport: nil)
            injecting.remove(id)
            return
        }
        guard driver.hasSelectList(inViewport: screen) else {
            note(.noDialogOnScreen, step: index, step, viewport: screen)
            injecting.remove(id)
            return
        }

        let distance = step.to - step.from
        for _ in 0..<abs(distance) {
            if distance > 0 { injector.sendArrowDown() } else { injector.sendArrowUp() }
        }

        // A typed answer is pasted once the cursor has landed on its row, and only then pressed —
        // or not, on a checkbox question, where the paste alone ticks the box. A seam either
        // side, because the row turns into a text field when the cursor reaches it and the
        // paste has to repaint before a Return reads it.
        if case .typed(_, let text, let thenPress) = step.purpose {
            injectionSettle { [weak self] in
                guard let self else { return }
                injector.sendText(text)
                self.injectionSettle { [weak self] in
                    guard let self else { return }
                    guard thenPress else {
                        self.perform(steps, at: index + 1, driver: driver, injector: injector, id: id)
                        return
                    }
                    injector.sendReturn()
                    self.injectionSettle { [weak self] in
                        self?.perform(steps, at: index + 1, driver: driver, injector: injector, id: id)
                    }
                }
            }
            return
        }

        // The 120ms seam stays between the move and the press, unchanged. It is the same
        // `injectionSettle` the other paths that drive a TUI wait out — `inject`, `rename`, and
        // the one-step drive below; not every keystroke path in this file does, `sendToShell`
        // types straight at a pty. What the seam is worth HERE was not measured when the re-read
        // that used to sit inside it was removed, so nothing is claimed about what the TUI does
        // with a Return that arrives sooner. It was kept because removing a delay nobody has
        // measured, in front of an irreversible press, is not a change this task had evidence for.
        injectionSettle { [weak self] in
            guard let self else { return }
            injector.sendReturn()
            self.injectionSettle { [weak self] in
                self?.perform(steps, at: index + 1, driver: driver, injector: injector, id: id)
            }
        }
    }

    /// Files one abort against `answerAbortSink`. A method rather than the literal at each
    /// site: the step is the source of every field, so only the screen is written out where the
    /// drive can be read.
    ///
    /// **`expected` and `focused` are always nil from here, so they are not parameters.** Both
    /// checks left in `perform` are about the screen as a whole rather than a row — one found no
    /// screen, the other found no list on it — and neither has a label it compared or a row it
    /// read. The two row-shaped fields still exist on `AnswerAbort` because the early guards in
    /// `answerPrompt` and the one-step drive do fill them.
    private func note(
        _ check: AnswerAbort.Check,
        step index: Int,
        _ step: AnswerPlan.Step,
        viewport: String?
    ) {
        answerAbortSink(AnswerAbort(
            check: check, step: index, purpose: step.purpose, from: step.from, to: step.to,
            expected: nil, focused: nil, viewport: viewport
        ))
    }

    /// Move the selection, wait for the repaint, re-read, and only then submit — the one-step
    /// drive `.allow` and `.option` take.
    ///
    /// **Measured, not assumed, and the re-read is the whole safety property.** Arrows are
    /// relative: a miscounted, dropped or late-repainted keystroke leaves the marker somewhere
    /// this code cannot know about without looking again. `inject` kills first and compares
    /// because the screen cannot be trusted to say whether the buffer was empty; this moves
    /// first and confirms because the screen cannot be trusted to say whether the keystroke
    /// arrived. Same idiom, same reason, and the consequence of skipping it is a Return on a
    /// row nobody chose.
    ///
    /// A failed confirmation sends nothing further and reports nothing: the answer is already
    /// `dispatched` to the client, the cursor has moved, and a moved cursor is recoverable by
    /// the person at the keyboard in a way a wrong Return is not.
    ///
    /// **The planned drive above does NOT do this any more; see its own doc for why the two
    /// differ.** The short version is that `.allow` commits a permission decision on the press
    /// and has no label to check the row against, so its cursor read is the only interlock it
    /// has ever had.
    private func drive(
        from current: Int,
        to target: Int,
        confirm: @escaping (String) -> Bool,
        driver: any AgentDialogDriver,
        injector: TextInjecting,
        id: UUID,
        token: UUID,
        settleRetries: Int = 0
    ) -> AnswerDispatch {
        remember(answered: token, for: id)
        injecting.insert(id)

        let steps = target - current
        for _ in 0..<abs(steps) {
            if steps > 0 { injector.sendArrowDown() } else { injector.sendArrowUp() }
        }

        // Codex may repaint after the first 120ms read. Wait for the verified destination
        // without repeating arrows: another arrow could select a different permission scope.
        func finish(after retries: Int) {
          injectionSettle { [weak self] in
            guard let self else { return }
            // Split for the reason `perform`'s is, and one more: `confirm` is a closure the
            // caller composed, so the only thing that can be said about its refusal here is
            // where the marker ended up — which is worth saying, because that is the number
            // the caller disagreed with.
            guard let screen = injector.readViewport() else {
                self.injecting.remove(id)
                self.answerAbortSink(AnswerAbort(
                    check: .unreadableAfterMove, step: nil, purpose: nil,
                    from: current, to: target, expected: nil, focused: nil, viewport: nil
                ))
                return
            }
            guard confirm(screen) else {
                if retries > 0 {
                    finish(after: retries - 1)
                    return
                }
                self.injecting.remove(id)
                self.answerAbortSink(AnswerAbort(
                    check: .landingAfterMove, step: nil, purpose: nil,
                    from: current, to: target, expected: nil,
                    focused: driver.focusedRow(inViewport: screen), viewport: screen
                ))
                return
            }
            injector.sendReturn()
            self.injecting.remove(id)
          }
        }
        finish(after: settleRetries)
        return .dispatched
    }

    /// **One keypress that names the row, read off the screen — the whole drive for a keyed
    /// agent.** Every check runs before the key: the open prompt's own shape, the client's label
    /// against this Mac's transcript copy, and the screen's row for that label. The key then
    /// picks AND submits, so there is no cursor to move, no landing to confirm and no Return
    /// that could commit a focused durable grant (grok's first card focuses always-approve).
    ///
    /// A permission's plain "Yes" is that one key. A question — one or a set, single-select,
    /// checkbox or typed — goes through `driveKeyed`, the driver's own step-by-step program
    /// (`AgentKeyedQuestionDriver`), whose FIRST step is checked here against the screen already
    /// read, so a dialog this Mac does not recognise is refused before the phone is told
    /// `dispatched`. A keyed driver with no question program answers questions `unanswerable`.
    private func answerByKey(
        _ open: OpenPrompt, with answer: PromptAnswer, keyed: AgentKeyedDialogDriver,
        injector: TextInjecting, id: UUID, token: UUID
    ) -> AnswerDispatch {
        guard let viewport = injector.readViewport() else {
            recordEarlyAbort(.unreadableBeforePress)
            return .unreadableScreen
        }
        let key: Character
        switch answer {
        case .deny:
            remember(answered: token, for: id)
            keyed.deny(injector)
            return .dispatched
        case .allow:
            guard case .permission = open else {
                recordEarlyAbort(.allowNotPermission, injector: injector)
                return .unreadableScreen
            }
            guard let found = keyed.allowKey(inViewport: viewport) else {
                recordEarlyAbort(.optionRowMismatch, expected: "Yes", injector: injector)
                return .unreadableScreen
            }
            key = found
        case .option, .answers:
            guard case .question(_, let questions) = open else {
                recordEarlyAbort(.optionNotQuestion, injector: injector)
                return .unreadableScreen
            }
            guard let program = keyed as? AgentKeyedQuestionDriver else { return .unanswerable }
            let picks: [[AnswerPlan.Pick]]
            switch answer {
            case .option(let index, let label):
                // One index names one list, so `.option` means a lone question; a set is the
                // whole-set payload's job, as on the arrow path.
                guard questions.count == 1, let question = questions.first else { return .unanswerable }
                guard question.options.indices.contains(index), question.options[index].label == label else {
                    let expected = question.options.indices.contains(index) ? question.options[index].label : nil
                    recordEarlyAbort(.optionLabelMismatch, expected: expected, injector: injector)
                    return .unreadableScreen
                }
                picks = [[.option(index)]]
            case .answers(let selections):
                guard selections.count == questions.count else {
                    recordEarlyAbort(.setCountMismatch, injector: injector)
                    return .unreadableScreen
                }
                // The client's labels against this Mac's own transcript copy, as on the arrow
                // path; a typed answer is held to its position, the free-text row.
                for (question, chosen) in zip(questions, selections) {
                    for selection in chosen {
                        if selection.text != nil {
                            guard selection.index == question.options.count else {
                                recordEarlyAbort(.setLabelMismatch, injector: injector)
                                return .unreadableScreen
                            }
                            continue
                        }
                        guard question.options.indices.contains(selection.index),
                              question.options[selection.index].label == selection.label
                        else {
                            let expected = question.options.indices.contains(selection.index)
                                ? question.options[selection.index].label : nil
                            recordEarlyAbort(.setLabelMismatch, expected: expected, injector: injector)
                            return .unreadableScreen
                        }
                    }
                }
                picks = selections.map { $0.map { $0.text.map(AnswerPlan.Pick.typed) ?? .option($0.index) } }
            default:
                return .unanswerable
            }
            guard let plan = program.answerPlan(for: questions, picks: picks), let first = plan.first
            else { return .unanswerable }
            guard program.keystrokes(for: first, questions: questions, inViewport: viewport) != nil else {
                recordEarlyAbort(.keyedScreenMismatch, injector: injector)
                return .unreadableScreen
            }
            remember(answered: token, for: id)
            injecting.insert(id)
            performKeyed(plan, at: 0, questions: questions, driver: program, injector: injector, id: id, rereads: 0)
            return .dispatched
        }
        remember(answered: token, for: id)
        injector.sendCharacterKey(key)
        return .dispatched
    }

    /// How many extra settles a keyed step waits for the screen to show what it expects before
    /// the drive gives up. A commit repaints the NEXT question asynchronously, and grok's repaint
    /// was seen to take longer than one 120ms settle under load in the probe; re-reading costs
    /// nothing, and only a read is retried — never a key.
    static let keyedRereads = 8

    /// One keyed step: read, check, press, settle, next. Every step is checked against a fresh
    /// read, because a keyed agent's keys commit (see `KeyedAnswerStep`); a mismatch after the
    /// re-reads files a `keyed-screen-mismatch` abort and leaves the card for a person.
    private func performKeyed(
        _ steps: [KeyedAnswerStep], at index: Int, questions: [PromptQuestion],
        driver: AgentKeyedQuestionDriver, injector: TextInjecting, id: UUID, rereads: Int
    ) {
        guard index < steps.count else { injecting.remove(id); return }
        guard let screen = injector.readViewport() else {
            answerAbortSink(AnswerAbort(check: .unreadableBeforePress, step: index, purpose: nil,
                                        from: 0, to: 0, expected: nil, focused: nil, viewport: nil))
            injecting.remove(id)
            return
        }
        guard let keys = driver.keystrokes(for: steps[index], questions: questions, inViewport: screen) else {
            if rereads < Self.keyedRereads {
                injectionSettle { [weak self] in
                    self?.performKeyed(steps, at: index, questions: questions, driver: driver,
                                       injector: injector, id: id, rereads: rereads + 1)
                }
                return
            }
            answerAbortSink(AnswerAbort(check: .keyedScreenMismatch, step: index, purpose: nil,
                                        from: 0, to: 0, expected: nil, focused: nil, viewport: screen))
            injecting.remove(id)
            return
        }
        for key in keys {
            switch key {
            case .character(let character): injector.sendCharacterKey(character)
            case .arrowUp: injector.sendArrowUp()
            case .arrowDown: injector.sendArrowDown()
            case .paste(let text): injector.sendText(text)
            case .returnKey: injector.sendReturn()
            case .tab: injector.sendTab()
            }
        }
        injectionSettle { [weak self] in
            self?.performKeyed(steps, at: index + 1, questions: questions, driver: driver,
                               injector: injector, id: id, rereads: 0)
        }
    }

    /// Files an answered token against a tab, oldest evicted first. See `answeredPromptTokens`.
    private func remember(answered token: UUID, for id: UUID) {
        var tokens = answeredPromptTokens[id, default: []]
        tokens.append(token)
        if tokens.count > Self.maxRememberedPromptTokens {
            tokens.removeFirst(tokens.count - Self.maxRememberedPromptTokens)
        }
        answeredPromptTokens[id] = tokens
    }

    /// Types `text` into a session's input box and submits it, preserving whatever draft was
    /// there. Returns false when this is a bad moment — nothing was sent, and the caller
    /// should leave its request pending and try again on a later tick.
    ///
    /// The gates, and why each one:
    ///
    /// - **An agent with a text channel only.** What gets typed, and how, is *the agent's* —
    ///   claude's is `InputBar`'s one-row box and a kill-and-yank dance that works only
    ///   because Claude Code keeps a deleted-text ring — and this is reached from callers
    ///   that carry no agent at all: `flushPendingPrompts` drains a queue seeded by
    ///   `restore`, and `flushPendingRename` drains one seeded by a keystroke. This is the
    ///   single funnel both pass through, so it is the one place that can refuse a terminal
    ///   this build cannot read, and `AgentID.textChannel` is the question it asks — a `nil`
    ///   there is the whole refusal.
    ///
    ///   **Widening this back out is still not the cautious move — but the reason has moved.**
    ///   It used to be that nothing codex had came through here at all. That is no longer
    ///   true: a codex rename does, via `injectRename` below, which shares these same gates.
    ///   What has NOT changed is that every one of them arrives holding a channel this build
    ///   can actually read — claude's `/login`, claude's `/rename`, a restore's "Keep going",
    ///   a phone's message, and now codex's rename, each typed into a box its own agent's
    ///   grammar can find. The refusal being narrow is what makes that true, so the caution
    ///   is aimed at the same place: widen the set of agents by giving one a channel, never
    ///   by letting a `nil` through. `sendToShell`'s resume commands and `initialInput` still
    ///   go straight to the pty without touching this funnel, and
    ///   `CodexAdapter.loginInvocation` still has `inject: nil`, so no codex sign-in text is
    ///   queued here either.
    /// - **A composer box on screen, not an activity.** The status file used to gate this —
    ///   `idle` or `busy` only, `waiting` refused — and it was the wrong question: `.busy` and
    ///   `.idle` both draw the composer, so gating on them was really gating on what the
    ///   screen happens to show anyway, one step removed and stale by up to a registry tick.
    ///   Worse, a tab running back-to-back turns never reached `idle` at all, so a phone's
    ///   message sat in the queue until `phonePromptWindow` expired, having never been typed,
    ///   while the identical text typed at the Mac worked because Claude queues it mid-turn.
    ///   The screen is asked directly instead, and a turn running back-to-back therefore never
    ///   starves the queue. A dialog's select-list, which draws its own `❯` but is not a
    ///   composer, still refuses: a Return there would PICK AN OPTION instead of submitting,
    ///   and answering a dialog is `answerPrompt`'s job, behind an interlock that reads the
    ///   screen before committing. This applies to a rename exactly as it does to a prompt:
    ///   `injectRename` shares this same gate rather than keeping an idle-only rule of its own,
    ///   because there is no longer an idle-only rule to keep.
    /// - **And, since the hook feed landed, a lifecycle the agent reports for itself.** Which
    ///   of the two screen predicates is asked — `AgentTextChannel.hasComposerBox`, which must
    ///   recognise a composer, or `isKnownNonComposer`, which only has to recognise a dialog —
    ///   now depends on whether the agent has said it is up. See `injectionGate` below, which
    ///   is where the whole rule lives.
    ///
    /// Everything past that gate — finding the input box, the kill, the settle, the
    /// before/after comparison and the yank — is `AgentTextChannel.submit`'s, and the reasons
    /// each step is shaped the way it is live with it in `ClaudeTextChannel`.
    ///
    /// `stillWanted` is re-checked after the first settle delay, because the request can be
    /// replaced or cancelled while the agent repaints. `onSent` runs once the text has really
    /// been submitted — and only then — and is where the caller retires its pending entry. A
    /// drive that unwinds instead never reaches it, which is deliberate; see the wrapper below.
    @discardableResult
    private func inject(
        _ text: String,
        into id: UUID,
        stillWanted: @escaping @MainActor () -> Bool,
        onSent: @escaping @MainActor () -> Void,
        onFinished: @escaping @MainActor () -> Void = {}
    ) -> Bool {
        guard let gate = injectionGate(id, offScreen: true) else { return false }

        // Marked before the channel is asked, and cleared again if it refuses: released in the
        // wrapped `onFinished` below, not tied to any one `settle` call —
        // `AgentTextChannel.submit` now allows `settle` to fire more than once per drive
        // (codex's Return needs a hop of its own, separate from its text; see
        // `CodexTextChannel.submit`), so a mark released inside settle's own defer, as a
        // single-settle contract once allowed, would reopen the tab mid-drive, between that
        // text and its Return. `onFinished` is `submit`'s one guaranteed-once signal instead,
        // exactly as it is `submitRename`'s below — this is that same pattern, not a new one.
        injecting.insert(id)
        let started = gate.channel.submit(
            text, into: gate.injector,
            settle: { [weak self] work in
                // Runs `work` even with no store left, for the same reason `injectRename`'s
                // settle does below: the channel's own drive still needs to reach its
                // `stillWanted` check to unwind cleanly, and a dropped continuation would
                // instead leave a kill — or, now, a typed line with no Return — on screen with
                // no restore ever attempted.
                guard let self else { return work() }
                self.injectionSettle(work)
            },
            stillWanted: stillWanted,
            onFinished: { [weak self] sent in
                // **Two jobs, and only one of them is unconditional.** The mark comes off on
                // every outcome: it exists to keep a second driver out of a half-typed box,
                // and a drive that unwound is not typing into anything — a release that
                // depended on text having gone out left the tab refusing every later rename
                // and phone prompt for the life of the process, which is the defect this
                // split fixes.
                self?.injecting.remove(id)
                // Retiring the caller's pending entry is NOT unconditional, and collapsing
                // the two would trade that wedged tab for a lost rename: `stillWanted`
                // reading false means `pendingRenames[id]` already holds a NEWER name, and
                // `onSent` is exactly the closure that clears it.
                if sent { onSent() }
                onFinished()
            }
        )
        if !started { injecting.remove(id) }
        return started
    }

    /// **The gate list `inject` and `injectRename` both stand behind, in exactly one copy.**
    ///
    /// Extracted so the two cannot drift apart. They differ in what they type and in when
    /// they release the `injecting` mark, and in nothing else that bears on whether this is a
    /// good moment — and a second copy of these conditions is how one caller quietly acquires
    /// a laxer idea of "a good moment" than the other.
    ///
    /// **Two questions, each asked of the source that can actually answer it.** Whether the
    /// session is up at all is a durable fact the agent reports through its own lifecycle —
    /// claude's hook plugin, codex's rollout evidence — and no screen grammar can be relied on
    /// to re-derive it. Whether a dialog is covering the composer *right now* is a property of
    /// this instant, which only the screen knows: hook events cannot see one, because denying
    /// a permission prompt with Esc fires no hook at all and claude raises select-lists of its
    /// own right after `Stop`. So a reported-live session is gated on the dialog veto, which
    /// only has to recognise a dialog and therefore degrades by letting an unfamiliar composer
    /// through rather than by refusing every one of them.
    ///
    /// **`.unknown` means nothing has reported yet, and it takes exactly the path it took
    /// before any of this existed.** A session restored from an older build's snapshot, one
    /// whose plugin failed to load, one in a folder claude does not trust — each falls back to
    /// `hasComposerBox`, the full-grammar check. That is the migration guarantee: the new path
    /// is only ever reached by a tab that positively said something.
    ///
    /// **And `.live` is not sticky, because neither agent reliably announces its own death.**
    /// `applyRegistry` demotes a tab on any tick where no registry row names its conversation —
    /// see the comment there — grading the evidence rather than resetting blind: `.absent` on
    /// a confirmed death, `.unknown` on weaker evidence. `.unknown` alone does NOT stop a dead
    /// tab's bare shell from being typed into — `hasComposerBox` accepts the composer a dead
    /// claude leaves on screen exactly as readily as a live one's (pty probe, 2026-09-21), so
    /// falling back to it protects nothing. `.absent` is what stops it, by refusing outright
    /// without consulting the screen at all. The demotion is re-armable rather than terminal
    /// either way: it clears the hook watcher's memory too, so the next event from a resumed
    /// agent is reported as news instead of swallowed as unchanged.
    /// A poll is up to one tick behind, and two callers reach this gate between ticks, so
    /// `injectableReadiness` below re-probes the anchor's pid here as well — read as one rule
    /// in two places, not two rules.
    ///
    /// **Presence, not activity, on either path.** A rename used to be held to a stricter,
    /// idle-only rule than a prompt on the theory that its effect is something the user is
    /// watching for. That theory did not survive the screen replacing activity here:
    /// there is no longer an idle/busy distinction available to hold a rename to, and codex's
    /// own `submitRename` was already written activity-agnostic — its composer reads the same
    /// mid-turn as idle, by design (see `CodexTextChannel`'s header). Gating the rename tighter
    /// than the prompt it shares this function with would be inventing an asymmetry neither
    /// agent's screen grammar asks for.
    ///
    /// `nil` here is a DEFERRAL, never a failure: nothing has been typed, so the caller
    /// leaves its entry pending and the registry tick retries it. Telling that apart from an
    /// abort — typed, but the agent did not do what we expected — is `flushPendingRename`'s
    /// job, and the two must not be conflated.
    ///
    /// **The channel handed back is the `textChannel`, even on the rename path**, and that is
    /// deliberate. The only things this gate needs a channel FOR are `hasComposerBox` and
    /// `isKnownNonComposer`, both of which live on `AgentTextChannel`; codex has both channels,
    /// so asking for that one costs the rename path nothing. An agent declaring `renameTyping`
    /// but no `textChannel` is refused here — correct, since nothing could then say whether its
    /// composer was on screen.
    private func injectionGate(
        _ id: UUID, offScreen: Bool = false
    ) -> (channel: AgentTextChannel, injector: TextInjecting)? {
        guard let (channel, injector) = addressedChannel(for: id) else { return nil }
        let readiness = injectableReadiness(for: id)
        // A prompt (`offScreen`, which only `inject` passes) that the channel delivers through
        // its agent's own server types nothing, so the screen is not asked. A rename still
        // types, and keeps every screen rule below. See `AgentTextChannel.deliversOffScreen`.
        if offScreen, readiness != .absent, channel.deliversOffScreen(injector) {
            guard !injecting.contains(id) else { return nil }
            return (channel, injector)
        }

        switch readiness {
        case .absent:
            return nil
        case .live:
            // **A readable screen is a precondition on this path, not merely an input to the
            // veto below.** `isKnownNonComposer` fails OPEN on a screen it cannot read, and
            // must: a predicate that only fires on a positively-recognised dialog has to
            // answer "unsure" as "no veto", or a transient read failure looks exactly like a
            // dialog and silently drops the message. That direction was safe only while the
            // legacy path stood in front of it — `hasComposerBox` independently fails CLOSED
            // on nil — and `.live` is precisely the path that no longer calls it. Without this
            // line a live session whose surface cannot be read would have NO screen gate at
            // all and would be typed into blind.
            //
            // Asked here rather than by teaching the veto to answer `true` on nil, so the veto
            // keeps the fail-open contract its own doc comment prescribes for its own purpose.
            // The second `readViewport()` below is not a second screen grab: both are served
            // from the 500 ms cache `TextInjecting.readViewport()` documents.
            //
            // Every channel's `submit` also refuses a screen it cannot read, so today this
            // changes no outcome that a test could see from outside — which is exactly why it
            // is written as a rule of the gate rather than left to the channel. A gate whose
            // safety is really somebody else's loses it the day that somebody changes. See
            // `injectionGateAdmitsForTesting`, which is how the suite watches this line.
            guard injector.readViewport() != nil else { return nil }
            if channel.isKnownNonComposer(injector) { return nil }
        case .unknown:
            if !channel.hasComposerBox(injector) { return nil }
        }
        // See `injecting`'s doc comment: this is the one place every caller funnels through,
        // so it is the one place that can refuse a second injection for a tab that already
        // has one resolving.
        guard !injecting.contains(id) else { return nil }
        return (channel, injector)
    }

    /// The tab's text channel and its surface, handed over ADDRESSED. The screen-driven
    /// channels never look past the `TextInjecting` they receive, and this still is one; a
    /// channel that delivers over its agent's own API needs to know which conversation and
    /// which account's server — see `TargetedInjector`.
    private func addressedChannel(for id: UUID) -> (AgentTextChannel, TextInjecting)? {
        guard let channel = session(for: id)?.agent.textChannel,
              let surface = injector(for: id)
        else { return nil }
        let injector: TextInjecting = agentTarget(for: id).map { TargetedInjector(base: surface, target: $0) } ?? surface
        return (channel, injector)
    }

    /// Whether a prompt for this tab would go through its agent's own server rather than be
    /// typed at its composer: `injectionGate`'s `offScreen` branch, asked without the
    /// `injecting` check, so a caller can tell whether the input box is the contended resource.
    private func promptGoesOffScreen(_ id: UUID) -> Bool {
        guard let (channel, injector) = addressedChannel(for: id) else { return false }
        return injectableReadiness(for: id) != .absent && channel.deliversOffScreen(injector)
    }

    /// The tab's agent and where it is working, as `AgentTarget`. Nil for a tab the store no
    /// longer holds — or whose adapter has not been built.
    ///
    /// Only an adapter that ALREADY exists is used. `adapter(for:)` builds on a miss, and the
    /// injection gate runs for every agent's tabs: an orphaned codex tab, whose account
    /// collapses to the nil key, would otherwise get an unstarted nil-account codex stack built
    /// behind it on every injection. A live tab's adapter exists by the time anything is typed
    /// into it, because attaching its runtime built it.
    private func agentTarget(for id: UUID) -> AgentTarget? {
        guard let session = session(for: id) else { return nil }
        let instance = instance(for: session)
        let adapter: (any AgentAdapter)?
        if let registered = adapters[instance] {
            adapter = registered
        } else {
            switch instance.agent {
            case .codex: adapter = codexStacks[instance.account]?.adapter
            case .opencode: adapter = openCodeStacks[instance.account]?.adapter
            case .claude, .grok, .gemini: adapter = nil
            }
        }
        guard let adapter else { return nil }
        return AgentTarget(adapter: adapter, location: adapter.location(for: session))
    }

    /// The peer inbox of a codex tab whose TUI is attached to its account's shared daemon, or nil
    /// for any other tab — those keep receiving peer messages as typed prompts.
    func codexPeerInbox(for id: UUID) -> CodexPeerInbox? {
        guard let target = agentTarget(for: id), let adapter = target.adapter as? CodexAdapter,
              adapter.sharedSocketPath != nil else { return nil }
        return CodexPeerInbox(rpc: adapter.rpc, thread: target.location.binding.conversationID,
                              rollout: target.location.binding.transcriptURL)
    }

    /// The codex tab pinned to `thread`, on an account whose tabs share codex's daemon, for a
    /// command whose caller token was `tab`'s — or no token at all (`tab` nil). See
    /// `ControlCallerHello` for why a shared daemon's commands present whichever token started it.
    ///
    /// - A live codex `tab` narrows only within its own account, as before.
    /// - A `tab` that is gone is the common case, not an edge one: the daemon outlives the tab
    ///   that happened to start it, and on 2026-10-26 closing that one tab ("Codex") left every
    ///   other codex tab's `flightdeck peer send` attributed to a tab that no longer existed.
    /// - No token is a human shell, which is unscoped, so naming the tab can only narrow it.
    /// - A live non-codex `tab` is never re-attributed: a thread id is not a credential, and it
    ///   must not let one tab act as another.
    func codexTab(sharingDaemonWith tab: UUID?, thread: UUID) -> UUID? {
        // Only a live codex presenter pins the account; a gone or absent one leaves it open.
        var pinned = false
        var account: UUID?
        if let tab, let presenter = session(for: tab) {
            guard presenter.agent == .codex else { return nil }
            pinned = true
            account = instance(for: presenter).account
        }
        for session in repos.flatMap(\.sessions)
        where session.agent == .codex && session.pinnedConversationID == thread {
            let owner = instance(for: session).account
            if pinned, owner != account { continue }
            if codexAdapterIfBuilt(account: owner)?.sharedSocketPath != nil { return session.id }
        }
        return nil
    }

    /// The one codex tab pinned to `thread`, on the account of a live codex `presenter`; nil when there is
    /// none, or more than one. Connected to codex or not.
    func codexTab(pinnedTo thread: UUID, presenter: UUID?) -> UUID? {
        let pinned = repos.flatMap(\.sessions).filter { $0.agent == .codex && $0.pinnedConversationID == thread }
        let presenter = presenter.flatMap { session(for: $0) }
        let tabs = pinned.filter { tab in presenter.map { instance(for: $0) == instance(for: tab) } ?? true }
        return tabs.count == 1 ? tabs[0].id : nil
    }

    private func codexAdapterIfBuilt(account: UUID?) -> CodexAdapter? {
        adapters[AgentInstance(agent: .codex, account: account)] as? CodexAdapter ?? codexStacks[account]?.adapter
    }

    /// Whether `tab`'s token says nothing about who runs a codex command: the tab is gone, or is a codex
    /// tab that shares the daemon or (not connected to it) may, and so may only have started it.
    func mayOnlyHaveStartedCodex(_ tab: UUID) -> Bool {
        guard let session = session(for: tab) else { return true }
        return session.agent == .codex && codexAdapterIfBuilt(account: instance(for: session).account)?.isStandalone != true
    }

    /// **The tab's reported readiness, re-checked against the process at the instant of
    /// injection rather than as of the last poll.**
    ///
    /// `applyRegistry` already demotes a claude tab on any tick where no registry row names
    /// its conversation — to `.absent` on a confirmed death, `.unknown` on weaker evidence —
    /// which is the durable half of this rule and stays where it is; it also clears the hook
    /// watcher's memory, which a read like this one cannot do. What it cannot cover is the gap
    /// *between* ticks, and two callers land squarely in it: `submitPrompt` runs
    /// `flushPromptQueue(id)` inline and `rename` runs `flushPendingRename(id)` inline, both
    /// arriving from a phone or a sidebar click at whatever moment the user chose. A claude
    /// that died a moment ago therefore had up to one poll interval — 500 ms frontmost, 2 s
    /// backgrounded — of reading `.live` at a bare shell, where the veto finds no dialog to
    /// catch and `ClaudeTextChannel.submit`'s only screen precondition is `InputBar.read`
    /// finding one `❯`, which a shell prompt satisfies. `/rename foo` would then be RUN as a
    /// command.
    ///
    /// **It demotes only on a positively dead anchor, never on a missing one.** A tab with no
    /// anchor is the boot window — `SessionStart` logged before claude has written its status
    /// file — and `applyRegistry` owns that case one tick later by design. Demoting here as
    /// well would refuse a `claude` that is coming up perfectly well, and would do it on the
    /// absence of evidence rather than on evidence. The only question asked is the one a
    /// syscall can answer for certain: the process we are anchored to, is it still there.
    ///
    /// **`.absent`, not `.unknown`, and the difference is the whole value of this design.**
    /// An earlier cut demoted to `.unknown` on the argument that the tab would fall back to
    /// `hasComposerBox`, "which is precisely what refuses a bare shell today". That argument
    /// is false, and a live probe settled it: a real `claude` was run under a pty and its
    /// screen rendered before and after it exited (2026-09-21).
    ///
    ///     WHILE ALIVE:   hasComposerBox: true   isKnownNonComposer: false
    ///     AFTER EXIT:    hasComposerBox: true   isKnownNonComposer: false
    ///
    /// Claude Code does not clear the terminal on exit, so the composer it drew — rule, `❯`,
    /// rule — is still the last one in the viewport with the process gone. `hasComposerBox`
    /// cannot tell a composer from its corpse, and the dialog veto rightly finds no dialog
    /// because there is none, so BOTH arms of `injectionGate` admitted and a sidebar rename was
    /// typed at the bare shell underneath, where `zsh` ran it as a command. Demoting to
    /// `.unknown` hands the decision to the one predicate that provably cannot make it;
    /// `.absent` refuses without consulting the screen at all, which is the one thing this
    /// design can do that the screen-only gate never could.
    ///
    /// The probe is the same one `SessionStatusWatcher` uses to decide a registry row is stale,
    /// through the same injected seam, so a test can make a tab's process dead without killing
    /// anything. A tab left `.absent` here is not stranded: this is a read, so it stores
    /// nothing — the next call re-probes, and a resumed process answers alive again.
    private func injectableReadiness(for id: UUID) -> ComposerReadiness {
        let reported = composerReadiness(for: id)
        // Only claude is anchored: `pinResolutions` filters on `hasStatusRegistry`, so a codex
        // tab has no anchor to probe and must not be demoted for lacking one. What protects it
        // instead is `CodexTextChannel.composer(_:)`, which requires codex's `›` marker — and
        // a real codex quit under a pty (Ctrl-C/Ctrl-D, codex-cli 0.155.1, 2026-09-21) showed
        // why that is enough on its own: codex REMOVES its `›` marker on exit, where claude
        // leaves its `❯` box drawn. `composer(_:)` finds no marker at all and returns nil, so
        // `submit`/`submitRename`'s opening `guard let bar = composer(injector)` refuses — not
        // because a shell draws no footer, which was never the operative fact, but because a
        // dead codex draws no marker for the footer check to even run against. This is
        // measured, not guaranteed: it is a property of codex's own teardown, which could
        // change out from under this file with no signal here. See `docs/FOLLOWUPS.md`,
        // "Hook-fed composer state".
        guard reported == .live, let anchor = anchors[id] else { return reported }
        let isAlive = statusIsAlive ?? SessionStatusWatcher.processIsAlive
        return isAlive(anchor.pid) ? .live : .absent
    }

    /// Whether the gate above would admit a typing attempt for this tab right now — its
    /// verdict alone, with nothing typed and nothing marked.
    ///
    /// **A seam, because one of the gate's own rules is deliberately invisible from outside.**
    /// Every channel's `submit` ALSO refuses a screen it cannot read, so an unreadable
    /// viewport produces an identical transcript — nothing typed — whether or not this gate
    /// checks for one itself. Relying on that is exactly what the readable-viewport rule above
    /// forbids: a gate whose safety is really the channel's loses it the day a channel
    /// changes. This is how a test can tell the two apart. Same idiom as `stuckCheckForTesting`
    /// and `stuckEpisodeForTesting`.
    func injectionGateAdmitsForTesting(_ id: UUID) -> Bool { injectionGate(id) != nil }

    /// Types a rename through an agent's two-stage modal, or defers. Codex's leg; claude
    /// declares no `renameTyping` and never arrives here. See `AgentRenameTyping`.
    ///
    /// **The single difference from `inject` that matters is not WHEN the `injecting` mark is
    /// released — both release it in `onFinished`, never inside a `settle` closure — but how
    /// much has to happen before that fires.** `submitRename` nests five `settle` calls on its
    /// success path, one per repaint across its two submissions, so the mark has to survive
    /// every one of them: releasing it any earlier would drop it while the modal was still
    /// open and unnamed, and a rename arriving in that window would fire a second Ctrl+U into
    /// a half-driven modal. That is the race `injecting`'s own doc comment exists to close,
    /// reopened at a worse moment. So the mark is held across BOTH stages and released in
    /// `onFinished`, which `AgentRenameTyping` guarantees runs exactly once on every path:
    /// success, a refused modal, or cancellation.
    ///
    /// **The settle wrapper therefore has to run its closure on every path, including the one
    /// where the store is already gone.** `submitRename` only ever reaches `onFinished` from
    /// inside a closure it hands to `settle`, so a wrapper that dropped one would leave
    /// `onFinished` unfired and this tab's mark held forever — wedging every later injection
    /// into that tab, not just this rename. That is why `self` is unwrapped below with a
    /// fallback that still runs the work, rather than with a `self?.` that would silently
    /// swallow it. No test can be relied on to catch that mistake: a test's settle is
    /// `{ $0() }` and always fires.
    @discardableResult
    private func injectRename(
        _ name: String,
        into id: UUID,
        stillWanted: @escaping @MainActor () -> Bool,
        onFinished: @escaping @MainActor (Bool) -> Void
    ) -> Bool {
        guard let typing = session(for: id)?.agent.renameTyping,
              let gate = injectionGate(id)
        else { return false }

        injecting.insert(id)
        let started = typing.submitRename(
            name, into: gate.injector,
            settle: { [weak self] work in
                // Runs `work` even with no store left — see this method's doc comment. With
                // `self` gone, `stillWanted` below reads false and `submitRename` unwinds
                // without typing anything, which is the right answer regardless.
                guard let self else { return work() }
                self.injectionSettle(work)
            },
            stillWanted: stillWanted,
            onFinished: { [weak self] committed in
                // Released HERE rather than in the settle above, which is what holds it
                // across both stages of the modal.
                self?.injecting.remove(id)
                onFinished(committed)
            }
        )
        if !started { injecting.remove(id) }
        return started
    }

    /// Types a pending rename into a session, or leaves it pending if this is a bad moment.
    ///
    /// Branches on the agent's declared capability rather than on its name: an agent with a
    /// `renameTyping` has a modal to drive and goes through `injectRename`; everything else
    /// types `/rename <name>` in a single shot through `inject`. Claude is the second case,
    /// and its leg is byte-for-byte what it always was.
    ///
    /// **An entry here also holds that tab's prompt queue, which is new for codex.** Both
    /// `flushPromptQueue(_:)` and `flushPendingPrompts` skip a tab while `pendingRenames[id]`
    /// is non-nil, and before codex reached this queue no codex tab ever had an entry in it —
    /// now every codex rename seeds one, and `testTheWireCallStillFiresWithNoAttachedInjector`
    /// pins that a tab with no injector keeps its entry pending indefinitely, by design. So
    /// "deferral is free" is not quite the whole story, and the part that makes it safe today
    /// is worth stating rather than rediscovering: every condition that defers a rename
    /// forever — no injector, an unreadable composer — also makes a TYPED prompt refuse on its
    /// own, and `flushPromptQueue` expires its entries BEFORE it consults this interlock, so a
    /// phone still gets its `.promptExpired` instead of hanging. A prompt the shared codex
    /// daemon delivers is not typed, so an unreadable composer does not refuse it, and the
    /// interlock skips it: holding it behind a rename stuck on that screen lost a phone message
    /// on 2026-11-25 (`promptGoesOffScreen`). Whoever next widens the set of agents that queue
    /// here should re-check all of those.
    private func flushPendingRename(_ id: UUID) {
        guard let name = pendingRenames[id] else { return }
        // Shared verbatim by both legs. A second rename during the settle window replaces the
        // first; typing the superseded name would be wrong, and typing both in turn worse.
        // This identity check is what makes "replaced, not queued" actually true.
        let stillWanted: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.pendingRenames[id] == name
        }

        guard session(for: id)?.agent.renameTyping != nil else {
            inject(
                "/rename \(name)",
                into: id,
                stillWanted: stillWanted,
                onSent: { [weak self] in self?.pendingRenames[id] = nil }
            )
            return
        }

        injectRename(
            name,
            into: id,
            stillWanted: stillWanted,
            onFinished: { [weak self] committed in
                guard let self else { return }
                // **Retired on BOTH outcomes, because a DEFERRAL and an ABORT are different
                // things and only one of them is worth retrying.**
                //
                // A deferral never reaches here at all: the gates refused before anything was
                // typed, `injectRename` returned false, and the entry sits in the queue until
                // the registry tick retries it. That is the good case, and it is unchanged.
                //
                // An abort DOES reach here, as `committed == false`: `/rename`⏎ was really
                // typed and no modal came up, so our model of codex is wrong. Retrying that
                // on every tick for the life of the process is precisely the "queued
                // `/rename` for a pty nothing would ever retire it from" hazard `rename`'s
                // own doc comment warns about — and unlike when that warning was written,
                // there is now a real `›` composer for it to land in. Retiring is defensible
                // exactly because `thread/name/set` was sent unconditionally: the thread
                // really is renamed, so the cost here is a stale tab label until the TUI
                // restarts, not a lost rename.
                //
                // Guarded on identity for the same reason `stillWanted` is. A cancellation
                // also arrives as `committed == false`, and it means a SECOND rename replaced
                // this one mid-flight — the entry in the queue is the newer name, and
                // retiring blind would throw that replacement away unsent.
                guard self.pendingRenames[id] == name else { return }
                self.pendingRenames[id] = nil
                guard !committed else { return }
                Self.renameLogger.error(
                    "codex rename typed but no modal appeared for tab \(id.uuidString.lowercased(), privacy: .public); the thread was renamed over the wire, the attached TUI still shows the old name"
                )
            }
        )
    }

    /// Retries every deferred rename. Driven by the registry scan, which is what turns a
    /// deferral into a delay rather than a loss.
    private func flushPendingRenames() {
        for id in pendingRenames.keys { flushPendingRename(id) }
    }

    /// Types every queued prompt that is finally ready for it.
    ///
    /// Driven by the registry scan because a queued prompt usually waits on an agent that has
    /// not finished booting — which is not a status change, so gating the retry on one would
    /// strand it.
    ///
    /// No agent test of its own: `inject`'s first gate is the one that refuses a terminal
    /// this build cannot type into, and it is deliberately there rather than here so
    /// `flushPendingRename` is covered by the same guard. An entry that cannot be typed sits
    /// until its deadline and is dropped unsent, which is what this loop already does with
    /// one that never becomes injectable.
    private func flushPendingPrompts() {
        let currentTime = now()
        for (id, prompt) in pendingPrompts {
            guard currentTime < prompt.deadline else {
                // Dropped unsent. See `resumePromptWindow`.
                pendingPrompts.removeValue(forKey: id)
                continue
            }
            // A rename is a direct user action and wants the same input box. It will clear
            // itself within a tick or two, and this is queued anyway.
            guard pendingRenames[id] == nil else { continue }
            inject(
                prompt.text,
                into: id,
                // Cancelled during the settle window — the session started working on its
                // own, or the deadline passed on another path.
                stillWanted: { [weak self] in self?.pendingPrompts[id] != nil },
                onSent: { [weak self] in self?.pendingPrompts.removeValue(forKey: id) }
            )
        }
    }

    /// Arms `/reload-plugins` for the claude tabs adopted at launch that still run a plugin
    /// older than this bundle's (C7's probe P1: a `--plugin-dir` skill added mid-session never
    /// appears without it). `adopted` defaults to what `restore` recorded; a tab closed since
    /// then is dropped. `stillStale` is the previous run's record and `save` keeps this run's,
    /// so a tab not activated before the app quits is still owed its reload next run.
    func armPluginReload(pluginChanged: Bool, guidePackChanged: Bool = false, adopted: Set<UUID>? = nil,
                         stillStale: Set<UUID> = [], save: ((Set<UUID>) -> Void)? = nil) {
        let live = (adopted ?? adoptedClaudeTabs).filter { session(for: $0) != nil }
        // A tab that is not guided never loaded the pack, so only the guided ones are behind.
        let behind = guidePackChanged
            ? live.filter { session(for: $0).map { preferences?.isGuided(project: $0.workingDirectory) ?? false } ?? false } : []
        pluginReload = PluginReload(adopted: live, pluginChanged: pluginChanged, stillStale: stillStale.union(behind))
        savePluginReloadStale = save
        save?(pluginReload.stale)
    }

    /// Applies `change` and saves the stale set if it moved.
    private func updatePluginReload(_ change: (inout PluginReload) -> Void) {
        let before = pluginReload.stale
        change(&pluginReload)
        if pluginReload.stale != before { savePluginReloadStale?(pluginReload.stale) }
    }

    /// The tab that may be sent `/reload-plugins` right now: the selected one, with the app
    /// frontmost, still stale and not yet tried this activation, and idle by the status
    /// registry. Only the tab the user is looking at: a background tab may be asleep or off
    /// screen, and that is where a Return used to go missing. Idle, not just showing a
    /// composer, which is all `inject`'s own gate asks: claude queues a slash command typed
    /// mid-turn as a message. A tab with a user's rename or prompt still queued gets those first.
    /// Never a teleport tab claude has not written a transcript for: until its `/rename` lands
    /// (and if that expired unsent), nothing else may be typed into the cloud session.
    func pluginReloadsDue() -> [UUID] {
        guard appIsActive(), let id = selectedSessionID, pluginReload.needsReload(id),
              statuses[id]?.activity == .idle, pendingRenames[id] == nil, pendingPrompts[id] == nil,
              promptQueue[id]?.isEmpty ?? true,
              let session = session(for: id), teleportTranscriptExists(session)
        else { return [] }
        return [id]
    }

    private func flushPluginReloads() {
        for id in pluginReloadsDue() {
            inject(
                PluginReload.command,
                into: id,
                // Re-asked after the settle: a turn that started meanwhile, or the user moving
                // to another tab, makes it wait.
                stillWanted: { [weak self] in self?.pluginReloadsDue().contains(id) ?? false },
                onSent: { [weak self] in
                    guard let self else { return }
                    self.pluginReload.sent(id, at: self.now())
                    self.injectionSettle { [weak self] in self?.checkPluginReload(id) }
                }
            )
        }
    }

    /// Read with:
    /// `log show --predicate 'subsystem == "dev.flightdeck.FlightDeck" AND category == "plugin-reload"' --last 1d`
    static let pluginReloadLogger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.flightdeck.FlightDeck",
        category: "plugin-reload"
    )

    /// Reads the box back after `/reload-plugins` went out. Empty, or anything else the user
    /// put there, means it was submitted. The command still in it means the Return was lost:
    /// every copy of it is cleared, any draft behind it is put back, and the tab stays stale
    /// until it is next activated. Left alone the copy would be killed by the next injection's
    /// probe and yanked back behind a second one, which is how `/reload-plugins/reload-plugins`
    /// piled up. An unreadable box counts as submitted, as it did before this check existed.
    private func checkPluginReload(_ id: UUID, attempt: Int = 0) {
        guard pluginReload.checking.contains(id) else { return }
        // Another drive mid-settle on this tab has the box; reading or clearing it now would
        // land between its kill and its typing.
        if injecting.contains(id), attempt < 10 {
            injectionSettle { [weak self] in self?.checkPluginReload(id, attempt: attempt + 1) }
            return
        }
        guard let injector = injector(for: id),
              let draft = session(for: id)?.agent.textChannel?.draft(injector),
              let leftover = PluginReload.leftover(in: draft)
        else {
            updatePluginReload { $0.checked(id, submitted: true) }
            return
        }
        Self.pluginReloadLogger.notice("/reload-plugins stayed in \(id, privacy: .public)'s box; cleared it")
        injector.sendKillLine()
        if !leftover.isEmpty { injector.sendText(leftover) }
        updatePluginReload { $0.checked(id, submitted: false) }
    }

    /// Drops a queued prompt for any session that has started working on its own.
    ///
    /// Covers both the user getting there first and a resumed `claude` picking its own turn
    /// back up: either way something is already in flight, and "Keep going" would be a second
    /// instruction on top of it. Conservative on purpose — a session that flickers through
    /// `busy` while booting loses its prompt, which is a silent no-op rather than a stray
    /// message typed into someone's work.
    private func cancelSupersededPrompts(_ transitions: [StatusTransition]) {
        guard !pendingPrompts.isEmpty else { return }
        for transition in transitions {
            switch transition.new?.activity {
            case .busy, .waiting:
                guard pendingPrompts[transition.id]?.materialisesTeleport != true else { continue }
                pendingPrompts.removeValue(forKey: transition.id)
            case .idle, nil:
                continue
            }
        }
    }

    /// One unbroken run of API failures on a tab, outliving the `apiErrors` entry itself.
    ///
    /// **This exists because the nudge destroys its own schedule.** The resume text is a user
    /// record in the transcript, so typing it produces progress, progress reports
    /// `.apiError(nil)`, and that removes the entry — rung and all. The retry then fails again
    /// seconds later, a fresh error arrives, and without a memory outside the entry it would
    /// arm at rung 1 every single time: a long outage ridden at a nudge every ~45s forever
    /// instead of the design's one per fifteen minutes. The ladder has to survive the very
    /// event it schedules.
    ///
    /// Modelled on `StuckEpisode` — a private per-tab record whose ladder position survives
    /// the state changes around it — and kept deliberately out of fleet state: nothing
    /// projects, emits or persists it (`FleetProjection.project` is handed `apiErrors` and
    /// never reads the store), so it cannot become a drift-assertion problem the way a second
    /// writer of `apiErrors` would.
    private struct RetryEpisode {
        /// The rung the tab is currently on. Set by `armed`, advanced only by the queueing
        /// site in `flushRetryBackoff` — so the ladder climbs once per NUDGE, not once per
        /// failure report. A session the user keeps retrying by hand does not ratchet.
        var attempt: Int
        /// When this episode was last touched — a failure report, or the tick that advanced
        /// its rung. Either is evidence the outage is still going. See `resumedRung`.
        var lastArmed: Date
    }
    private var retryEpisodes: [UUID: RetryEpisode] = [:]

    /// Tabs whose user interrupted a turn while a failure was standing — `armed`'s refusal
    /// for "the user got there first", in its strongest form.
    ///
    /// **Stripping the schedule is not enough on its own, which is the whole reason this
    /// exists.** `flushRetryBackoff`'s unarmed branch re-arms any retryable error it finds on
    /// the very next tick, deliberately, so that flipping the preference back on resumes the
    /// loop. An abort that only cleared `nextRetryAt` would therefore be undone within one
    /// tick — and at rung 1, because clearing the episode resets the ladder, so the user
    /// pressing Esc would make the typing arrive *sooner*.
    ///
    /// One entry per tab at most, and only for a tab that had a standing failure when it was
    /// interrupted. Lifted when a turn completes cleanly (`.apiError(nil)` is the evidence the
    /// outage is actually over) and dropped with the tab in `closeSession`. Not lifted by a
    /// re-report of the same failure: the user stopped this loop by hand and a repeat of the
    /// error they stopped it over is not new information.
    private var retryInterrupted: Set<UUID> = []

    /// Where a fresh failure picks the ladder up.
    ///
    /// Decay is by time, not by trying to work out who caused the progress that cleared the
    /// error. That is the point rather than a compromise: a session that genuinely recovers,
    /// runs clean for the floor duration and only then fails again is a NEW outage and should
    /// start at thirty seconds. Only a failure inside the floor window is the same one.
    private func resumedRung(for id: UUID, at time: Date) -> Int {
        guard let episode = retryEpisodes[id],
              time.timeIntervalSince(episode.lastArmed) < Self.retryBackoffFloor
        else { return 1 }
        return episode.attempt
    }

    /// Whether a tab is mid-turn *right now*.
    ///
    /// Asked with exactly the partition `cancelSupersededPrompts` switches on, deliberately:
    /// that function drops a nudge when a session STARTS working, and this asks the same
    /// question of a session that was ALREADY working when a rung came due — which produces
    /// no `StatusTransition` at all, so nothing else in the system would ever ask it. Two
    /// different ideas of "already working" is precisely the drift worth designing out.
    ///
    /// **`nil` is not working, and that is load-bearing for codex.** A `== .idle` test would
    /// refuse every statusless tab, and for an agent with no status registry that would have
    /// been an invisible way to make this feature claude-only again — the failure Task 5
    /// exists to prevent. As it happens codex's status is never nil once it can fail (it is
    /// seeded `.idle` at attachment and written by `applyActivity` thereafter), but the guard
    /// does not depend on that holding.
    ///
    /// `inject` is no help here: its own idle/busy gate was deliberately removed in favour of
    /// composer PRESENCE (see `injectionGate`), and codex's composer reads identical mid-turn
    /// by design. The composer check would let the nudge straight through.
    private func isAlreadyWorking(_ id: UUID) -> Bool {
        switch statuses[id]?.activity {
        case .busy, .waiting: return true
        case .idle, nil: return false
        }
    }

    /// One tab's login works again (`AgentEvent.loginRestored`), so every other tab on the
    /// same login whose last turn died on an expired login gets the resume nudge.
    ///
    /// Why a nudge is enough: claude rereads the shared stored credential on its next request,
    /// so a still-running claude whose turn died on the expired login works as soon as anything
    /// is typed into it — no `/login` of its own, no restart. Measured on 2026-11-11: tab
    /// de85e3a3 ran `/login` at 22:38, and tab 4c24007d on the same account, which had failed
    /// at 20:55 and never ran `/login`, answered "Keep going" at 22:44.
    ///
    /// "Same login" is `instance(for:)`, the key every registry is keyed by, so a tab on
    /// another account of the same agent is never touched. Through `pendingPrompts` for the
    /// reasons `flushRetryBackoff` gives: it waits for a composer, defers behind a rename, and
    /// is cancelled the moment the tab starts working on its own. A tab whose claude has
    /// exited has no composer, so its nudge expires unsent after `resumePromptWindow`.
    private func resumeTabsStoppedOnLogin(after tabID: UUID) {
        guard let restored = session(for: tabID) else { return }
        let login = instance(for: restored)
        let currentTime = now()
        for (id, error) in apiErrors where id != tabID && error.isLoginExpired {
            guard pendingPrompts[id] == nil,
                  !isAlreadyWorking(id),
                  let session = session(for: id),
                  instance(for: session) == login,
                  !accountIsMissing(for: session),
                  session.agent.textChannel != nil,
                  let recovery = turnRecovery(for: session.agent)
            else { continue }
            pendingPrompts[id] = DeferredPrompt(
                text: recovery.resumeText,
                deadline: currentTime.addingTimeInterval(Self.resumePromptWindow))
        }
    }

    /// Whether this tab's failure is for the retry ladder at all: the preference says so, or the tab
    /// is a swarm agent with a task.
    ///
    /// Such an agent is retried whatever the preference says. The preference is opt-in because the
    /// ladder types into a terminal, and the swarm types into this one already. And nothing else gets
    /// it going: its lease never nudges an agent whose requests fail (`AgentLeasePolicy`), because the
    /// ladder does. With the preference off, a ten-minute network failure at night kept a task with a
    /// stopped agent for 6.5 hours (2026-12-15).
    ///
    /// Not its rate limits: the lease waits for the reset, or the task goes to another account.
    private func mayRetry(_ error: SessionAPIError, for id: UUID) -> Bool {
        if preferences?.autoRetriesAPIErrors == true { return true }
        return swarmServiceIfBuilt?.holdsTask(id) == true
            && !RateLimitClassifier.isRateLimit(status: error.status, kind: error.kind)
    }

    /// Returns `error` with retry state attached, or with any retry state stripped when this
    /// failure must not be retried.
    ///
    /// Pure apart from the clock and the jitter draw, and applied BEFORE `setAPIError` — so
    /// arming costs no second event and `setAPIError` stays the single writer the
    /// replicator's drift assertion depends on. Arming in a write of its own would emit twice
    /// per failure and be the exact shape that assertion exists to catch.
    ///
    /// **Refusing DISARMS rather than merely declining to arm**, and that is not tidiness:
    /// `flushRetryBackoff` re-arms through here with the tab's own current error, so a
    /// refusal that handed it back untouched would leave a now-past `nextRetryAt` in place
    /// and re-queue the nudge on every tick for as long as the tab lived. For an agent's own
    /// report — which never carries retry state — stripping is a no-op.
    /// `attempt` nil means "wherever this tab's episode left the ladder" — the ordinary case,
    /// used by every new failure report. The two callers that pass one explicitly are the
    /// queueing site below, which advances the rung it already holds, and `restore`, which
    /// starts a relaunched fleet at the floor.
    private func armed(_ error: SessionAPIError?, for id: UUID, attempt: Int? = nil) -> SessionAPIError? {
        guard var error else { return nil }
        guard mayRetry(error, for: id),
              // The user interrupted this tab by hand; see `retryInterrupted`.
              !retryInterrupted.contains(id),
              let session = session(for: id),
              // Nothing to nudge with: `inject` would refuse this tab forever anyway, and an
              // armed schedule nothing can ever act on is just a wrong badge.
              session.agent.textChannel != nil,
              let recovery = turnRecovery(for: session.agent),
              recovery.retries(error)
        else {
            error.retryAttempt = nil
            error.nextRetryAt = nil
            return error
        }
        let currentTime = now()
        let rung = attempt ?? resumedRung(for: id, at: currentTime)
        error.retryAttempt = rung
        error.nextRetryAt = currentTime.addingTimeInterval(
            Self.retryDelay(forAttempt: rung, jitter: Double.random(in: -0.1...0.1)))
        // Stamped here rather than at the call sites because this is the one place that knows
        // which rung was chosen. Writing a *private* dictionary, never `apiErrors` — the
        // single-writer rule the drift assertion rests on is untouched.
        retryEpisodes[id] = RetryEpisode(attempt: rung, lastArmed: currentTime)
        return error
    }

    /// Queues the nudge for every tab whose next attempt has come due.
    ///
    /// Feeds `pendingPrompts` rather than calling `inject` directly, which is the whole
    /// reason this is small: that queue already waits for a composer, defers behind a
    /// rename, and is cancelled by `cancelSupersededPrompts` the moment the session starts
    /// working on its own. Its 120s deadline dropping an unsent nudge is harmless here —
    /// unlike a restore's one-shot prompt, the next rung tries again.
    private func flushRetryBackoff() {
        let currentTime = now()
        // For every episode, whatever the preference says. This is the only thing that ever
        // drops an episode short of the tab closing, so one created before a toggle-off would
        // otherwise linger for the life of the process. Cheap here: it returns immediately on
        // an empty dictionary.
        reapDecayedRetryEpisodes(at: currentTime)
        // Iterating `apiErrors` while `setAPIError` writes it is safe, and is left explicit
        // here because it reads like a bug: a Swift dictionary is a value type, so this walks
        // a copy taken when the loop began, and the writes below land on the property rather
        // than on that copy. What makes the divergence harmless is not the guard — the guard
        // reads the snapshot's fields, so it would NOT skip an entry a write had removed —
        // it is that nothing in this body ever touches another tab's entry: each iteration
        // writes only `id`, after every read of `id` it is going to make.
        for (id, error) in apiErrors {
            guard mayRetry(error, for: id) else {
                disarmRetry(error, for: id)
                continue
            }
            guard let attempt = error.retryAttempt, let due = error.nextRetryAt else {
                // Not armed, though it may be retried: the failure arrived while the preference
                // was off, the toggle went off and `disarmRetry` stripped it, or it was restored
                // before the swarms were read. Arming here is what makes the toggle symmetric — off stops the loop on
                // the next tick, on resumes it — and `armed` re-judges the failure on its own
                // merits, so a permanent one stays unarmed at the cost of one refused call
                // per tick. Exception: a tab latched in `retryInterrupted` stays unarmed
                // across the cycle too, because nothing in this preference path touches that
                // set — a per-tab user interrupt outranks the global toggle, deliberately.
                setAPIError(id, armed(error, for: id))
                continue
            }
            guard currentTime >= due,
                  // One nudge in flight per tab. Without this a rung that comes due while the
                  // previous nudge is still waiting on a composer would overwrite it and
                  // advance the ladder for typing that never happened.
                  pendingPrompts[id] == nil,
                  // **The session is already working.** `cancelSupersededPrompts` cannot cover
                  // this: it fires on a transition INTO busy, and it runs inside
                  // `applyRegistry` above the `defer { maintenanceTick() }` — so a tab that
                  // was already busy when the rung came due produces no edge and nothing
                  // cancels the nudge. On codex that is not even a race: `.apiError(nil)`
                  // arrives only on `task_complete`, so a tab whose last turn failed and
                  // whose user then retried by hand stays armed for the whole new turn, and
                  // rung 1 is thirty seconds. See `isAlreadyWorking`.
                  !isAlreadyWorking(id),
                  let recovery = session(for: id).flatMap({ turnRecovery(for: $0.agent) })
            else { continue }
            pendingPrompts[id] = DeferredPrompt(
                text: recovery.resumeText,
                deadline: currentTime.addingTimeInterval(Self.resumePromptWindow))
            setAPIError(id, armed(error, for: id, attempt: attempt + 1))
        }
    }

    /// Drops episodes that can no longer answer anything an absent episode would not.
    ///
    /// Once an episode is older than the floor, `resumedRung` returns 1 for it — the same
    /// answer it gives when there is no episode at all — so keeping it only leaks one entry
    /// per tab that has ever failed, for the life of the process. An episode whose error is
    /// still armed is never reaped regardless of age: the floor rung plus its +10% jitter can
    /// outlast the decay window, and reaping mid-wait would silently reset that tab's ladder.
    ///
    /// Runs on every tick whatever the preference says — see the call site. An episode is
    /// per-tab bookkeeping, not part of the loop, so switching the loop off is not a reason to
    /// stop collecting them.
    private func reapDecayedRetryEpisodes(at currentTime: Date) {
        guard !retryEpisodes.isEmpty else { return }
        retryEpisodes = retryEpisodes.filter { id, episode in
            apiErrors[id]?.retryAttempt != nil
                || currentTime.timeIntervalSince(episode.lastArmed) < Self.retryBackoffFloor
        }
    }

    /// The user interrupted this tab's turn, so the retry loop stops — the badge does not.
    ///
    /// **Why the badge stays.** The turn that failed really did fail and nothing has changed
    /// that; an abort is evidence about what the *user* wants, not about the API. Only the
    /// schedule and the ladder go.
    ///
    /// **Why the episode goes with it.** `RetryEpisode` exists to carry a rung across the
    /// nudge that clears its own error, i.e. across our own typing. An explicit interrupt ends
    /// the run rather than punctuating it, so there is no position left to remember — and
    /// leaving one would put the next genuine outage at whatever rung this one reached.
    ///
    /// Written through `armed` rather than by clearing the two fields here, so the strip
    /// happens in the one place that owns it and still lands via `setAPIError`, the single
    /// writer the replicator's drift assertion depends on.
    private func applyTurnAborted(to id: UUID) {
        // Nothing standing means nothing to stop: an interrupt on a healthy tab is ordinary
        // and must not leave a latch behind that refuses a genuine failure hours later.
        guard let error = apiErrors[id] else { return }
        retryEpisodes.removeValue(forKey: id)
        retryInterrupted.insert(id)
        setAPIError(id, armed(error, for: id))
    }

    /// Strips a tab's retry state, without disturbing the error itself — the badge is still
    /// true, only the loop stops. Reached when the preference goes off mid-backoff, which is the
    /// one stop a user expects to be instant, and when a swarm agent's task is taken from it.
    ///
    /// Runs on every tick while the tab may not be retried, and that is cheap by construction:
    /// only the FIRST tick has anything to clear, because nothing can arm meanwhile.
    private func disarmRetry(_ error: SessionAPIError, for id: UUID) {
        guard error.retryAttempt != nil else { return }
        var cleared = error
        cleared.retryAttempt = nil
        cleared.nextRetryAt = nil
        setAPIError(id, cleared)
    }

    /// Claude → sidebar. Applied from the transcript watcher; never injects.
    /// The equality check is the loop guard: a `custom-title` line caused by our own
    /// `rename` matches the title we already set and stops here.
    func applyExternalTitle(_ id: UUID, _ title: String) {
        guard let at = locate(id),
              let name = repos[at.repo].sessions[at.session].agent.sanitizedTitle(title),
              repos[at.repo].sessions[at.session].title != name
        else { return }
        // The agent does not know the plan's name (`planIsNamed`), and says the one it was started with again
        // at every chance, with a word after it when another agent has the same.
        let session = repos[at.repo].sessions[at.session]
        if session.ownTitle == session.title, name == Self.newProjectTitle || name.hasPrefix(Self.newProjectTitle + "-") { return }

        repos[at.repo].sessions[at.session].title = name
        emit(.renamed(id: id, title: name, origin: .agent))
        persist()
    }

    /// Tabs sharing a conversation with another tab. Computed rather than stored so it can
    /// never go stale: `repos` is `@Published`, so any change to a pin or to the list
    /// re-evaluates this on the next view update.
    var conflictedSessionIDs: Set<UUID> {
        ConversationPin.conflicted(repos.flatMap(\.sessions))
    }

    /// Tabs running as a login their own project would not have picked today — a work session
    /// left open in a personal repo, or the reverse. Empty whenever there is no
    /// `PreferencesStore` to resolve against, same as `conflictedSessionIDs` degrades to
    /// nothing rather than guessing.
    ///
    /// Memoized: `SessionSidebar.body` reads this on every render (several per second while
    /// sessions stream status), and each evaluation resolves preferences for every session in
    /// every project. Its only inputs are `repos` and `preferences`, so the memo is dropped by
    /// `repos`' `didSet` and by the `preferences.objectWillChange` forward — the two places
    /// that can change the answer.
    var accountMismatchedSessionIDs: Set<UUID> {
        if let accountMismatchCache { return accountMismatchCache }
        let computed = computeAccountMismatchedSessionIDs()
        accountMismatchCache = computed
        return computed
    }

    /// Backing memo for `accountMismatchedSessionIDs`; nil means "recompute on next read".
    private var accountMismatchCache: Set<UUID>?

    private func computeAccountMismatchedSessionIDs() -> Set<UUID> {
        guard let preferences else { return [] }
        return Set(repos.flatMap { repo in
            repo.sessions.filter { session in
                let sessionAccount = preferences.resolvedAccountID(for: session.agent, in: session.accountID)
                // A pool project's login is ANY live member: leasing spreads its tabs across
                // them, so comparing against one member would mark the feature working.
                if case .pool(let pool)? = preferences.effectiveAssignment(for: session.agent, project: repo.url.path) {
                    let members = preferences.effectivePools.first { $0.id == pool }?.accounts ?? []
                    return !members.contains { $0 == sessionAccount }
                }
                let projectAccount = preferences.account(for: session.agent, project: repo.url.path)?.id
                return SidebarRow.accountMismatched(session: sessionAccount, project: projectAccount)
            }.map(\.id)
        })
    }

    /// The project new-session UI reasons about when nothing else names one explicitly: the
    /// active session's project, else the last one that was active, else the first repo.
    /// Mirrors `createFromMenu`'s own routing (which folder a new tab lands in) but has no
    /// side effects — no folder picker, no creation — so `SessionSidebar`'s account dropdown
    /// and the File menu's New Session rows (`NewSessionMenuController`) can both ask "which project" without duplicating that
    /// walk or triggering it.
    var currentProjectPath: String? {
        if let viewed = viewedProjectURL { return viewed.path }
        if let activeID = selectedSessionID, let at = locate(activeID) {
            return repos[at.repo].sessions[at.session].workingDirectory
        }
        if let url = lastActiveProjectURL, indexOfRepo(for: url) != nil {
            return url.path
        }
        return repos.first?.url.path
    }

    /// The project the window title names — the display name of the repo the ACTIVE session
    /// is filed under, and nil when nothing is selected.
    ///
    /// Deliberately not `currentProjectPath`'s walk. That property answers "where would a new
    /// tab land", so it falls back to the last active project and then to the first repo,
    /// which is right for ⌘N and wrong for a title: with the selection cleared the detail pane
    /// shows the "No Session" empty state, and a title still naming a project would be telling
    /// the user they are somewhere they are not.
    ///
    /// Reads the repo's `displayName` rather than deriving a name from the session's
    /// `workingDirectory`. The two disagree once an agent follows itself into a worktree —
    /// `transcriptDirectory` moves to `<project>/.claude/worktrees/<name>`, and a title built
    /// from a path would start naming the worktree instead of the project the sidebar files
    /// the tab under.
    var currentProjectName: String? {
        guard let activeID = selectedSessionID, let at = locate(activeID) else { return nil }
        return repos[at.repo].displayName
    }

    func status(for id: UUID) -> SessionStatus? { statuses[id] }

    /// This tab's hook-derived composer readiness. `.unknown` for any tab the hook watcher
    /// has not reported on yet — a tab restored from an older build, one in an untrusted
    /// folder, or simply one no `.lifecycle` event has reached — which is what falls back to
    /// the legacy screen grammar. See `ComposerReadiness`.
    func composerReadiness(for tabID: UUID) -> ComposerReadiness {
        composerReadinessByTab[tabID] ?? .unknown
    }

    /// Forgets everything this build believes about a tab's composer lifecycle — **both**
    /// halves of it, which is the whole reason this is a method rather than two lines.
    ///
    /// `composerReadinessByTab` is what `injectionGate` reads, but it is not the only memory
    /// in the system: `HookEventWatcher` keeps its own fold per session and emits only on a
    /// change, so a store-side reset that left that map holding `.live` would be one-way. The
    /// next `SessionStart` for the same conversation — and claude reuses the id across a
    /// resume — would fold to `.live`, compare equal, and never be emitted, leaving the tab on
    /// the legacy path for the rest of the process's life. See `HookEventWatcher.forget`.
    ///
    /// - Parameter conversation: the claude `session_id` the watcher keys by, which for a
    ///   Flight Deck tab is its `pinnedConversationID` — the same UUID passed as
    ///   `--session-id`. A codex tab has no entry in that map, so passing its thread id is
    ///   harmless and keeps this caller-agnostic.
    private func resetComposerReadiness(for tabID: UUID, conversation: UUID) {
        composerReadinessByTab.removeValue(forKey: tabID)
        hookEventWatcher?.forget(conversation)
        pendingDialogs[conversation] = nil
    }

    /// The registry tick's half of the same rule, which is a *demotion* and not a reset: it
    /// grades the evidence it has rather than clearing the slate.
    ///
    /// **`.absent` on a certain death, `.unknown` on a merely missing row.** The two are not
    /// the same fact. A row that has gone where a row we were anchored to used to be, plus a
    /// syscall saying that pid is gone, is proof the process died — and proof is what `.absent`
    /// costs, because `.absent` refuses injection outright without consulting the screen. Every
    /// weaker case keeps today's answer: a tab that was never anchored is the boot window
    /// (`SessionStart` logged before claude has written its status file) and is
    /// indistinguishable from a claude coming up perfectly well, so it goes to `.unknown` and
    /// the legacy screen grammar, exactly as it did before any of this existed.
    ///
    /// **The write is unconditional on what this map held before, not just on `.live`.** A tab
    /// whose hook feed never reported anything — never anchored through a hook event at all,
    /// only ever through a status-registry row — reads `.unknown` here the whole time it is
    /// alive, exactly like a boot window that never resolves. Its `priorAnchor` dying is just
    /// as certain a death as a `.live` tab's, so this still writes `.absent` over that
    /// `.unknown`, not only over `.live`. That is deliberate: the certainty this branch acts on
    /// comes from the syscall on `priorAnchor.pid`, which owes nothing to what the tab was
    /// last reported as.
    ///
    /// **It never promotes, which is what makes `.absent` survive the next tick.** Once a tab
    /// is `.absent` the anchor stays gone, so every later tick arrives with no prior anchor to
    /// probe and lands in the weak case. Clearing the entry there would put the tab back on the
    /// screen grammar a beat after refusing it — a one-tick fix for a permanent condition — so
    /// the weak case drops `.live` and leaves `.absent` where it is.
    ///
    /// **And it promotes exactly once, on an anchor appearing where there was none, which is
    /// what stops `.absent` becoming a tombstone.** The hook feed normally recovers a tab by
    /// itself: the demotion clears `HookEventWatcher`'s memory of the session (see
    /// `resetComposerReadiness`), so a resumed claude's `SessionStart` is reported as news
    /// rather than swallowed as unchanged. But a tab with no working hook feed at all — an
    /// untrusted folder, a session restored from an older build — has no such event coming, and
    /// nothing else would ever clear a mark this method wrote. A registry row naming this
    /// conversation where none did is a live process's own file, which is evidence of a new
    /// agent independent of hooks, so it returns the tab to `.unknown` and lets the screen
    /// grammar speak again. It cannot short-circuit a `SessionEnd`-driven `.absent` on a still
    /// running process: that tab keeps its anchor throughout, so there is no such transition.
    ///
    /// - Parameter priorAnchor: what `anchors[tabID]` held before this tick overwrote it.
    /// - Parameter anchor: what this tick resolved, i.e. what it now holds.
    private func demoteComposerReadiness(
        for tabID: UUID,
        conversation: UUID,
        priorAnchor: ConversationPin.Anchor?,
        anchor: ConversationPin.Anchor?
    ) {
        guard anchor == nil else {
            // A row where there was none. See the doc comment: the only state this may change
            // is a mark left by a death, and only into the legacy path — never into `.live`,
            // which remains the lifecycle's word alone.
            if priorAnchor == nil, composerReadinessByTab[tabID] == .absent {
                composerReadinessByTab.removeValue(forKey: tabID)
            }
            return
        }
        // The same seam and the same question as `injectableReadiness`'s probe, deliberately:
        // one definition of "this process is gone" for both halves of the rule, so they cannot
        // drift into disagreeing about a tab.
        //
        // **It is also what keeps the multi-account amplification harmless.** Rows arrive per
        // account and are merged, so before a second account's watcher has ever scanned, every
        // tab of that account resolves `anchor == nil` on every tick — with a live `claude`
        // behind it. Demoting those to `.absent` would refuse injection into perfectly healthy
        // tabs for as long as the other account took to start. The probe answers "alive" for
        // them, so they take the weak branch and keep the behaviour they have always had.
        let isAlive = statusIsAlive ?? SessionStatusWatcher.processIsAlive
        if let priorAnchor, !isAlive(priorAnchor.pid) {
            composerReadinessByTab[tabID] = .absent
        } else if composerReadinessByTab[tabID] != .absent {
            composerReadinessByTab.removeValue(forKey: tabID)
        }
        hookEventWatcher?.forget(conversation)
        pendingDialogs[conversation] = nil
    }

    /// The tab's terminal screen, or nil when there is no surface or it cannot be read.
    ///
    /// A read and only a read: it changes no fleet state and adds no mutation site for
    /// `FleetReplicator`'s DEBUG drift check.
    func viewport(of id: UUID) -> String? { injector(for: id)?.readViewport() }

    /// The tab's keyboard, for `GrokPlanDriver`: a plan review is answered by key and nothing
    /// else carries it.
    func planInjector(for id: UUID) -> TextInjecting? { injector(for: id) }

    func sessionExists(_ id: UUID) -> Bool { locate(id) != nil }

    /// The project half of `sessionExists`, for the commands whose only precondition is that
    /// their target still exists. A phone can hold a snapshot older than a project's removal.
    func projectExists(_ id: Repo.ID) -> Bool { repos.contains { $0.id == id } }

    /// The project a tab belongs to, for `ControlScope`'s own-project Flight Control reach.
    func projectID(ofSession id: UUID) -> Repo.ID? {
        repos.first { $0.sessions.contains { $0.id == id } }?.id
    }

    /// The project an intake was filed in, or nil if the intake or its project is gone.
    func projectID(ofIntake id: UUID) -> Repo.ID? {
        guard let path = intakeService.intake(id)?.projectPath else { return nil }
        return repos.first { $0.url.path == path }?.id
    }

    /// Where project `id` lives, or nil if there is no such project. The path is what the
    /// preference lookups are keyed on — agent order and resolved accounts are both per
    /// project directory — so a caller holding only an id needs this to ask them anything.
    func projectPath(_ id: Repo.ID) -> String? {
        repos.first { $0.id == id }?.url.path
    }

    /// Switches registry polling on and covers the tabs that already exist. Called from the
    /// production convenience init only, so tests using `init(provider:persistence:)` never
    /// touch the real registry or spin a timer.
    ///
    /// A sweep rather than a single watcher: restore has already put every tab back by the
    /// time this runs, and each login among them has its own registry to scan. Tabs created
    /// after this point are picked up by `startWatching(tabID:)`.
    func startStatusWatching() {
        isStatusWatchingEnabled = true
        for session in repos.flatMap(\.sessions) where session.agent.hasStatusRegistry {
            startStatusWatching(account: instance(for: session).account)
        }
        startHookEventWatching()
    }

    /// Builds this account's registry watcher on first ask and memoizes it — the same
    /// once-per-account guard `makeCodexStackIfNeeded` keeps, and for a sharper reason: a
    /// watcher registers itself on the shared `WatchClock`, so a second one for an account
    /// that already has one polls for the rest of the run with nothing holding a reference
    /// able to stop it.
    ///
    /// Silent until `startStatusWatching()` has run. Watchers are created on the tab path now
    /// rather than once at launch, and a test that made a claude tab must not thereby start
    /// scanning the developer's live registry.
    private func startStatusWatching(account: UUID?) {
        guard isStatusWatchingEnabled, statusWatchers[account] == nil else { return }
        let watcher = SessionStatusWatcher(
            root: statusRoot(forAccount: account),
            isAlive: statusIsAlive ?? SessionStatusWatcher.processIsAlive,
            // Faked liveness means pids that name no process of ours, so whatever really holds
            // one says nothing about the file.
            startTime: statusIsAlive == nil ? SessionStatusWatcher.processStartTime : { _ in nil },
            clock: clock
        ) { [weak self] entries in
            self?.recordRegistry(entries, from: account)
        }
        // Idempotent (replaces by owner), so every watcher's creation can say it; the merged
        // pass then runs once per beat however many accounts there are. See `recordRegistry`.
        clock.addAfterTick(self) { [weak self] in self?.applyPendingRegistry() }
        watcher.start()
        statusWatchers[account] = watcher
    }

    /// Builds the single hook-event watcher on first ask and memoizes it — the once-only
    /// half of `startStatusWatching(account:)`'s guard, without the per-account keying: the
    /// hook log is one shared file, not a directory per account, so there is only ever one
    /// watcher to build.
    ///
    /// Silent until `startStatusWatching()` has run, for the identical reason
    /// `startStatusWatching(account:)` is: a test that never calls it must not start tailing
    /// the developer's live hook log via `hookEventDirectory`'s fallback.
    private func startHookEventWatching() {
        guard isStatusWatchingEnabled, hookEventWatcher == nil else { return }
        let watcher = HookEventWatcher(
            directory: hookEventDirectory,
            clock: clock,
            onChange: { [weak self] readiness in
                self?.ingestHookEvents(readiness)
            },
            onDialog: { [weak self] in self?.ingestDialogChanges($0) }
        )
        watcher.start()
        hookEventWatcher = watcher
    }

    private func ingestDialogChanges(_ changes: [DialogAttribution.Change]) {
        for change in changes {
            switch change {
            case .raised(let conversation, let dialog):
                // A new front where another call was named means that call was answered: a
                // request joining the queue never moves the front.
                if let was = pendingDialogs[conversation], was != dialog {
                    dialogAnsweredAt[conversation] = now()
                }
                pendingDialogs[conversation] = dialog
                pendingDialogRaisedAt[conversation] = now()
            case .cleared(let conversation):
                pendingDialogs[conversation] = nil
                dialogAnsweredAt[conversation] = now()
            case .promptSubmitted(let conversation, let at):
                // A subagent's dialog outlives the parent's next turn — see
                // `DialogAttribution`'s UserPromptSubmit case, which also reports the new
                // front ahead of this change, so a queued subagent dialog is not dropped here.
                if pendingDialogs[conversation]?.agentID == nil { pendingDialogs[conversation] = nil }
                lastPromptSubmits[conversation] = at
            }
        }
        recommitStatuses()
    }

    /// Retires a tab's attributed dialog when the wait it was raised for has observably ended:
    /// the tab went from `waiting` to anything else (or lost its status), or a tab still
    /// waiting changed what it waits for.
    ///
    /// **Why the hook log alone is not enough.** It clears on PostToolUse, UserPromptSubmit
    /// and SessionEnd. Approving a long-running subagent Bash in the terminal fires none of
    /// those until the tool finishes, so the call stays unresolved and still named. If the
    /// parent then waits on something that raises no PermissionRequest — an AskUserQuestion
    /// (written only at resolve) or claude's own select list after Stop —
    /// `PromptService.attributingSubagents` would offer the stale call, and an Allow tap would
    /// pass every check and press Return on whatever list is on screen.
    ///
    /// **Why only on an observed edge, never on "not waiting now".** PermissionRequest fires
    /// ~70ms BEFORE the registry flips the tab to `waiting`, and `ingestDialogChanges` then
    /// recommits while the tab still reads `busy`. A rule of "clear while not waiting" would
    /// erase every fresh attribution in that window, before the wait it belongs to began.
    ///
    /// **Three edges that are not this dialog's, and are skipped.**
    /// - A reason filling in where there was none (`waitingFor` nil or empty → a value) is the
    ///   same wait: the registry may write `waiting` before it writes why. Only a change between
    ///   two non-empty reasons is a new wait.
    /// - An edge within `answeredDialogGrace` of a dialog leaving the queue because it was
    ///   answered is that dialog's, which has been retired already. Whatever is named now is the
    ///   next dialog.
    /// - A dialog raised within `dialogRetireGrace` of the edge belongs to the NEXT wait. With
    ///   back-to-back dialogs, B's PermissionRequest is ingested on the same 500ms tick as a
    ///   registry read that still says `busy`; the waiting → busy edge is A's. Retiring on it
    ///   dropped B's attribution for roughly 1 in 7 consecutive subagent dialogs. No human
    ///   answers a dialog within a second of it appearing, so the window costs nothing real.
    private func retireEndedDialogs(previous: [UUID: SessionStatus], next: [UUID: SessionStatus]) {
        let now = now()
        for (id, old) in previous where old.activity == .waiting {
            let new = next[id]
            let left = new?.activity != .waiting
            let before = old.waitingFor ?? "", after = new?.waitingFor ?? ""
            let moved = !left && !before.isEmpty && !after.isEmpty && before != after
            guard left || moved, let at = locate(id) else { continue }
            let conversation = repos[at.repo].sessions[at.session].pinnedConversationID
            if let raised = pendingDialogRaisedAt[conversation],
               now.timeIntervalSince(raised) < Self.dialogRetireGrace { continue }
            if let answered = dialogAnsweredAt[conversation],
               now.timeIntervalSince(answered) < Self.answeredDialogGrace { continue }
            // The watcher persists its attribution across launches; an ended wait must not
            // come back as a restored dialog on the next one. Only the dialog on screen is
            // retired: one queued behind it (a parallel call's) is the next one claude draws.
            let next = hookEventWatcher?.forgetDialog(conversation) ?? nil
            pendingDialogs[conversation] = next
            pendingDialogRaisedAt[conversation] = next == nil ? nil : now
        }
    }

    /// The Mac typed an answer to `callID`'s dialog in `tab`. Drops that call from the
    /// conversation's queue so the next queued dialog is named straight away. Without this
    /// the answered call stays the front until its tool finishes, and for a parallel batch
    /// the phone would offer Allow for it while claude draws the next call's dialog.
    func dialogAnswered(in tab: UUID, callID: String) {
        guard let at = locate(tab) else { return }
        let conversation = repos[at.repo].sessions[at.session].pinnedConversationID
        let current = pendingDialogs[conversation]
        let next: PendingDialog?
        if let watcher = hookEventWatcher {
            next = watcher.resolveDialog(conversation, callID: callID)
        } else {
            next = current?.callID == callID ? nil : current
        }
        guard next != current else { return }
        pendingDialogs[conversation] = next
        pendingDialogRaisedAt[conversation] = next == nil ? nil : now()
        dialogAnsweredAt[conversation] = now()
        recommitStatuses()
    }

    /// See `retireEndedDialogs`: two registry ticks of margin over the hook's ~70ms lead.
    static let dialogRetireGrace: TimeInterval = 1.0

    /// When each conversation's pending dialog was ingested, for `dialogRetireGrace`.
    private var pendingDialogRaisedAt: [UUID: Date] = [:]

    /// How long after an answer an edge is still taken for the answered dialog's.
    ///
    /// claude writes a wait's end to its status file well after the answer: median 1.6 s, 95th
    /// percentile 4.3 s over the 705 phone answers in the prompt log (2026-12-21). With only the
    /// 1 s above, 505 of those edges came too late to be excused, and any of them could retire
    /// the NEXT dialog, still on screen. Someone who answers that next dialog in the terminal
    /// inside this window leaves its entry until its `PostToolUse`.
    static let answeredDialogGrace: TimeInterval = 5.0

    /// When each conversation last had a dialog answered: by the Mac, or as the hook log saw it.
    private var dialogAnsweredAt: [UUID: Date] = [:]

    /// Fans one hook-log tick out to every live claude runtime. The log carries no account —
    /// only the conversation id each `ClaudeRuntime.sources` is keyed by — so unlike
    /// `applyRegistry`'s per-account merge, this hands the same report to every runtime and
    /// lets each one keep only the sessions it actually has a subscriber for.
    private func ingestHookEvents(_ readiness: [UUID: ComposerReadiness]) {
        for runtime in runtimes.values {
            (runtime as? ClaudeRuntime)?.ingest(readiness: readiness)
        }
    }

    /// Stops one account's registry scan once that account's last claude tab is gone — the
    /// claude half of `stopCodexIfUnused`, narrowed the same way. Only the closing tab's own
    /// account can have just lost its last tab.
    ///
    /// Its rows go with it: leaving them in `registryRows` would keep merging a dead login's
    /// last scan into every later tick, and pids get reused.
    private func stopStatusWatchingIfUnused(account: UUID?) {
        guard let watcher = statusWatchers[account] else { return }
        guard !repos.flatMap(\.sessions).contains(where: {
            $0.agent.hasStatusRegistry && instance(for: $0).account == account
        }) else { return }
        watcher.stop()
        statusWatchers[account] = nil
        registryRows[account] = nil
    }

    /// One account's scan, parked until the beat ends. See `registryRows` for why the merge is
    /// not optional, and `applyPendingRegistry` for when it runs.
    ///
    /// **Not applied here.** Each account's watcher reports every beat, and applying the merged
    /// registry from each report ran the whole pass (reconcile, commit, every flush, plan-gate
    /// poll) once per account per beat — 6 accounts at 2 Hz was 12 Hz, and six
    /// `flushPromptQueue` attempts per 500 ms. Coalescing at the clock rather than with a
    /// deferred main-actor hop keeps it synchronous and deterministic: `WatchClock.fire()`
    /// invokes the barrier right after the last watcher drained.
    private func recordRegistry(_ rows: [pid_t: ClaudeStatusFile.Entry], from account: UUID?) {
        registryRows[account] = rows
        registryApplyPending = true
    }

    /// The once-per-beat merged pass, run by `WatchClock`'s after-tick barrier.
    ///
    /// Gated on a report having arrived, not on anything having changed: the beat is the
    /// retry tick for deferred renames and queued prompts (see `maintenanceTick`), so a quiet
    /// registry must still run it. A beat where no watcher reported (none exist) has nothing
    /// to merge and `maintenanceTick` already has its own clock registration.
    private func applyPendingRegistry() {
        guard registryApplyPending else { return }
        registryApplyPending = false
        applyRegistry(registryRows.values.reduce(into: [:]) { merged, rows in
            // The newer process, not the later dictionary entry: account order is random per
            // launch, and a pid has only ever one live holder.
            merged.merge(rows) { $0.startedAt >= $1.startedAt ? $0 : $1 }
        })
    }

    /// Everything that must run on a timer regardless of which agents are open.
    ///
    /// **Called from two places on purpose.** `applyRegistry`'s `defer` keeps claude's
    /// cadence exactly as it was; the `WatchClock` registration in `init` is what covers a
    /// fleet with no claude tab in it. Registry scans exist only for agents that declare
    /// `hasStatusRegistry` — codex does not — so before this split a codex-only fleet never
    /// flushed a deferred rename, a phone prompt, or anything else parked here.
    ///
    /// Safe to run twice in one instant: every flush below is idempotent and
    /// deadline-guarded, and `inject` refuses re-entry for a tab already mid-settle.
    private func maintenanceTick() {
        refreshRegistrylessTrustScreens()
        // First: a carried draft goes back into its composer before anything else is typed
        // there, so every later injection (which preserves drafts) types around it.
        flushPendingDrafts()
        // This is the retry tick for deferred renames: a rename usually waits on something
        // that never shows up in `statuses` at all — the user clearing their half-typed
        // draft moves no status, so gating the retry on a status change would strand it.
        flushPendingRenames()
        // Same reason as the line above: this is the retry tick, and a prompt usually
        // waits on a `claude` that has not finished booting — which is not a status
        // change, so gating the retry on one would strand it.
        flushPendingPrompts()
        // And the phone's queue, for the same reason and one more: what a phone-sent
        // prompt waits on is usually a turn ENDING, and the tick is where that is seen.
        flushPromptQueue()
        // Last, because what it produces is an entry in `pendingPrompts` above: a nudge
        // queued here is typed by the NEXT tick rather than this one. That ordering is
        // deliberate — the tick runs far more often than the 30s shortest rung, so the cost
        // is invisible, and the extra pass gives `cancelSupersededPrompts` one more chance to
        // drop a nudge for a session that started working in the meantime.
        flushRetryBackoff()
        // After every queue above, so a user's own text always reaches an idle composer
        // first; `inject` refuses a tab already mid-drive, and this retries next tick.
        flushPluginReloads()
        refreshGuideStages()
        // Throttled inside: a tab's pool lease follows its agent process (see the method).
        reconcileTabLeasesIfDue()
        // A fleet with no claude tab has no registry beat, and `applyRegistry` is the only
        // other caller: without this a grok plan under review was never polled, so it never
        // became a gate (measured live, 2026-11-04). When the registry did poll this beat, skip.
        if lastPlanGatePoll.map({ now().timeIntervalSince($0) >= Self.planGatePollInterval }) ?? true {
            pollPlanGates()
        }
    }

    /// When `pollPlanGates()` last ran, so `maintenanceTick` polls only on beats the registry
    /// did not. Longer than one 500 ms beat, so a claude fleet keeps its single poll per beat.
    private var lastPlanGatePoll: Date?
    static let planGatePollInterval: TimeInterval = 0.75

    /// Rebuilds `statuses` from a registry scan and keeps each tab's anchor current.
    /// Entries for processes Flight Deck does not own are dropped: the registry lists
    /// every `claude` on the machine.
    func applyRegistry(_ rows: [pid_t: ClaudeStatusFile.Entry]) {
        // Quitting: see `isTerminating`'s doc comment. A tick landing here reads an emptied
        // registry, not a real one — returning before even the `defer` below runs is
        // deliberate, so nothing clears a mark or persists over the state auto-resume wants.
        guard !isTerminating else { return }
        registryApplyCountForTesting += 1
        // `defer` because this method returns early when nothing changed, and the
        // timer-driven work below must still run regardless — see `maintenanceTick`.
        defer { maintenanceTick() }

        // Resolve against a snapshot of the list before touching anything. Later tasks
        // apply repins and project moves here, and those mutate `repos` — iterating it
        // while it changes would resolve some tabs against a stale view.
        //
        // **Filtered by the same capability as the status rebuild below, and that closes a
        // drift rather than changing an outcome.** These rows are a scan of `claude`
        // processes, so a tab on an agent with no such registry has nothing here that could
        // describe it: the match is `sessionID == pinnedConversationID`, and a claude
        // conversation UUID colliding with a codex thread UUID is not a thing. So codex
        // always resolved `unchanged` and all three branches below found nothing to do —
        // safe by UUID improbability rather than by a guard, while the loop sixty lines down
        // *was* guarded. Two loops over one list, one gated and one not, is how they come
        // apart; and were this one ever to fire, `repin` would hand a codex rollout to
        // `ConversationTitle.resolve`, which is a claude JSONL parser.
        let resolutions = pinResolutions(rows)
        // Two independent questions per tab, because a reported cwd now answers both: where
        // `claude` is writing (the transcript always follows it) and which project the tab
        // is filed under (it moves only into a project that is already open).
        for (tab, resolution) in resolutions {
            // Read before the line below overwrites it, because it is the evidence the
            // demotion turns on: the pid we WERE following is the only thing a syscall can be
            // asked about once the row naming it has gone.
            let priorAnchor = anchors[tab]
            anchors[tab] = resolution.anchor
            guard let session = session(for: tab) else { continue }
            // A new process for the same conversation is a restart. The prompts claude had
            // queued but not taken died with the old process. See `typedPrompts`.
            if let anchor = resolution.anchor, anchor != priorAnchor,
               resolution.conversationID == session.pinnedConversationID {
                requeuePromptsLostInRestart(tab, to: anchor)
            }
            // **A tab with no live `claude` behind it stops reading `.live`.** Neither agent
            // reliably announces its own death — `SessionReaper`'s `SIGHUP → SIGTERM →
            // SIGKILL` escalation means the `SessionEnd` hook usually never fires, and codex
            // has no session-end rollout record at all — so without this a dead tab would keep
            // the last readiness its lifecycle reported, for the life of the process. That is
            // harmless only until `.live` starts bypassing `hasComposerBox`, which is exactly
            // what `injectionGate` now does: the screen a dead agent leaves behind carries no
            // dialog markers, so `isKnownNonComposer` cannot veto it, and the text would be RUN
            // as a command instead of sent to anybody.
            //
            // **And the screen cannot be fallen back to either, which is what a live probe
            // settled and an earlier comment here got wrong.** Claude Code does not clear the
            // terminal on exit: a real `claude` run under a pty answered `hasComposerBox: true`
            // on its own screen AFTER exiting, exactly as it had while alive (2026-09-21),
            // because the composer box it drew is still the last one in the viewport. So
            // demoting to `.unknown` — "it routes the tab back to the legacy screen check,
            // which is precisely what protects a bare shell today" — protects nothing: it hands
            // the verdict to the one predicate that provably cannot give it. A death we are
            // CERTAIN of therefore demotes to `.absent`, which refuses without asking the
            // screen; see `demoteComposerReadiness` for what "certain" means here and for the
            // weaker cases that still get `.unknown`.
            //
            // **The signal is the anchor, the test is LEVEL rather than its falling edge, and
            // the falling edge is what grades the answer.** `SessionStatusWatcher` drops rows
            // whose pid is dead and serves the last good value through a torn read, so "no row
            // names this conversation" means no process does. An earlier cut fired only on
            // `had one, then lost it`, to protect the boot window where `SessionStart` can be
            // logged before `claude` has written its status file. That could not fire AFTER
            // either, so a `claude` that died before ever writing that file — the same
            // sub-second window, entered from the other side — left the tab reading `.live`
            // permanently, at a bare shell, where `ClaudeTextChannel.submit`'s only screen
            // precondition is `InputBar.read` finding one `❯` row, which a shell prompt
            // satisfies. Unbounded once entered, and a sidebar rename would then run
            // `/rename foo` as a command.
            //
            // So the test stays level — every tab with no row is demoted, and `.live` never
            // survives one — but the falling edge is not thrown away: it is exactly what tells
            // a death from a boot, and `demoteComposerReadiness` spends it on the difference
            // between `.absent` and `.unknown`.
            //
            // Either way the demotion is re-armable rather than terminal: it also clears the
            // hook watcher's memory of the session, so the session's next hook event re-reports
            // `.live` instead of being swallowed as unchanged.
            //
            // **That wait is a turn, not a beat, and it is the ordinary state of an idle
            // tab.** Hook events fire on lifecycle, not on a clock: a freshly booted claude
            // that logs `SessionStart` before writing its status file is demoted here, and then
            // emits nothing at all until somebody submits a prompt. So the honest cost of the
            // level test is "every not-yet-anchored tab reads `.unknown` until its next turn",
            // which is affordable only because `.unknown` is a working path, not because the
            // window is short — and which is also why the boot window may not be answered with
            // `.absent`, a path that works for nobody.
            //
            // **One tick of latency, and the two callers it does not cover.** This is a polled
            // signal at `WatchClock.foregroundInterval` (500 ms, 2 s when Flight Deck is not
            // frontmost), so a death is seen up to one tick after it happens. The three
            // flushes in the `defer` above run AFTER this demotion, so anything the *tick*
            // drives is covered. Two paths are not driven from the tick: `submitPrompt` calls
            // `flushPromptQueue(id)` inline and `rename` calls `flushPendingRename(id)` inline,
            // both arriving whenever a phone or a sidebar click says so. What covers those is
            // `injectableReadiness`, which re-probes the anchor's pid at the instant of
            // injection and answers `.absent` on the same evidence — see its doc comment; this
            // demotion remains the durable half, because it is the half that can also clear the
            // hook watcher's memory and the half that outlives the anchor it probed.
            //
            // Only claude tabs reach here — `pinResolutions` filters on `hasStatusRegistry` —
            // which is why a codex tab keeps whatever its rollout last reported. Codex needs no
            // equivalent today for a reason worth stating rather than rediscovering:
            // `CodexTextChannel.submit` and `submitRename` both refuse outright unless
            // `composer(_:)` finds codex's `›` marker, and a real codex quit under a pty
            // (codex-cli 0.155.1, 2026-09-21) showed that a dead codex draws no marker at all —
            // unlike claude, which leaves its `❯` box drawn (see `injectableReadiness`'s doc
            // comment for the measurement). Claude has no such second line — `InputBar.read`
            // locks onto a shell's own `❯` perfectly happily, and on the composer a dead claude
            // leaves on screen even more happily — which is what makes this demotion
            // load-bearing there, and codex's teardown behavior only measured, not guaranteed
            // (`docs/FOLLOWUPS.md`, "Hook-fed composer state").
            // `SessionStoreInjectionGateTests` pins both halves, claude's and codex's.
            demoteComposerReadiness(
                for: tab,
                conversation: session.pinnedConversationID,
                priorAnchor: priorAnchor,
                anchor: resolution.anchor
            )
            // Safe on every tick: it is the tab's own transcript directory echoed back when
            // no row named one, so the two branches below simply find nothing to do.
            let cwd = resolution.transcriptDirectory
            if resolution.conversationID != session.pinnedConversationID {
                // `repin` stores this same directory and rebuilds the watcher from it, so
                // the retarget below would stop and restart an identical watcher. `else`
                // rather than a second `if` keeps exactly one owner of "who repoints this
                // tab's watcher" per tick — which is the assumption the deferral in
                // `repin`'s async title-read completion is written against.
                repin(tab, to: resolution.conversationID, transcriptDirectory: cwd)
            } else if !cwd.isEmpty, cwd != session.transcriptDirectory {
                // Compared raw, deliberately, unlike the project comparison below:
                // `ClaudeSession.encodedProjectDirName` is a byte-for-byte encoding of this
                // exact string, so two paths that `comparablePath` calls equal (a symlink
                // and its target) name two different transcript files. Normalizing here
                // would leave a project opened through a symlink watching a path `claude`
                // never writes to.
                retarget(tab, to: cwd)
            }
            // `reportedDirectory`, emphatically not `cwd`: refiling a tab is the one decision
            // here that must fire only on new information. `cwd` is the echo above, so on a
            // tick that reported nothing — no rows at all, or a live row with an empty `cwd`
            // — it comes back naming the tab's *transcript* directory, and a tab whose
            // transcript is inside a worktree the user still has open as a project would be
            // refiled into it on no evidence at all. Before the split the echo was the tab's
            // own project and always compared equal, which is why this branch could read it.
            //
            // A cwd that matches no open project still creates nothing — that is what filed
            // a tab under a phantom project every time `EnterWorktree` ran. Moving into a
            // project that is *already* open remains allowed: the resumed-into-another-
            // project case §7 of the pinning design describes.
            //
            // And only when `claude` has moved: a directory it was already writing from (the
            // tab's `transcriptDirectory` before this tick) is no evidence about the project.
            // A tab filed under another project by hand runs `claude` in its old directory, and
            // every tick reports that directory. Read as a move, it put the tab back in its old
            // project one tick after the user moved it (`moveSession`, `openConversation` with
            // `--project`).
            //
            // Never a lane's tab: the project it is filed under is the one whose task store it uses.
            if session.lane == nil, let reported = resolution.reportedDirectory,
               Self.comparablePath(reported) != Self.comparablePath(session.workingDirectory),
               Self.comparablePath(reported) != Self.comparablePath(session.transcriptDirectory),
               let destination = indexOfRepo(
                   for: URL(fileURLWithPath: reported, isDirectory: true)
               ) {
                // The repo's own recorded path, not the row's cwd: they differ when the
                // project was opened through a symlink, and filing the tab under the
                // resolved path would leave `Repo.url` and `Session.workingDirectory`
                // disagreeing about the project they both name.
                moveSession(tab, toProjectAt: repos[destination].url)
            }
        }

        var next: [UUID: SessionStatus] = [:]
        var nextBackgroundWork: Set<UUID> = []
        var nextTrustScreenTabs: Set<UUID> = []
        for session in repos.flatMap(\.sessions) {
            // A tab on an agent that has no claude status registry behind it keeps whatever
            // its runtime last reported. This scan can neither confirm nor refute a codex
            // thread — it lists `claude` processes — so rebuilding blindly would erase a
            // codex tab's status on every tick and hand the diff below a fabricated
            // `busy → gone` edge, marking it unread and withdrawing its banner on no
            // evidence at all.
            guard session.agent.hasStatusRegistry else {
                next[session.id] = statuses[session.id]
                continue
            }
            guard let anchor = anchors[session.id], let entry = rows[anchor.pid] else {
                // No row, and no hook either: claude writes neither until its folder-trust
                // screen is answered, so a tab stopped there would otherwise read as nothing at
                // all. The screen is the only witness, and it says waiting.
                if trustScreen(for: session.id) != nil {
                    next[session.id] = SessionStatus(activity: .waiting, waitingFor: "folder trust")
                    nextTrustScreenTabs.insert(session.id)
                }
                continue
            }
            next[session.id] = SessionStatus.tree(
                agent: entry.activity,
                waitingFor: entry.waitingFor,
                subagentCount: subagentCounts[session.id] ?? 0
            )
            // Latched, not rebuilt: `false` from the registry means "not reported", and only
            // an idle tick is proof the task ended. See `backgroundWorkSessions`.
            if entry.reportsBackgroundWork {
                nextBackgroundWork.insert(session.id)
            } else if entry.activity != .idle, backgroundWorkSessions.contains(session.id) {
                nextBackgroundWork.insert(session.id)
            }
        }

        trustScreenTabs = nextTrustScreenTabs
        commitStatuses(next, backgroundWork: nextBackgroundWork)
        answerTrustScreensTrustedElsewhere()

        // Driven off this same tick, deliberately not a second timer: one poll of two
        // directories (the registry above, `PlannotatorRegistry` inside `refresh()`) is
        // cheaper than two, and two would let a gate and a status be read at different
        // instants — see the brief this method was written against.
        pollPlanGates()

        // After the resolution loop above, not before: a `retarget` that loop already applied
        // this tick must be visible here, so a path it just fixed is not immediately flagged
        // stuck again against the row that fixed it. Handed the same `resolutions` that loop
        // ran on, never `rows` — see `checkStuckPrompts`'s own comment on why picking a row
        // out of the registry by hand is the bug this argument exists to prevent.
        //
        // `openPromptFailureCodes` is this same tick's read, taken by `commitStatuses` a few
        // lines up through `derivedOpenPromptCalls` — not a second probe of the transcript.
        checkStuckPrompts(
            Dictionary(uniqueKeysWithValues: resolutions.map { ($0.tab, $0.1) }),
            codes: openPromptFailureCodes
        )
    }

    /// Every claude tab reconciled against one registry read — pure, applying nothing.
    ///
    /// Its own method because `checkStuckPrompts` must be driven by the **same** mapping
    /// `applyRegistry` applies, and a test seam that rebuilt the mapping its own way would be
    /// testing something production does not do.
    private func pinResolutions(
        _ rows: [pid_t: ClaudeStatusFile.Entry]
    ) -> [(tab: UUID, resolution: ConversationPin.Resolution)] {
        // Surface ownership disambiguates two live processes on one conversation, but reading
        // it means a process-tree walk — so only pay it where a conversation actually has more
        // than one row this tick. Everywhere else `ownedPIDs` stays empty and `resolve` takes
        // its ordinary anchor/newest path.
        let duplicated = Set(
            Dictionary(grouping: rows.values, by: \.sessionID)
                .filter { $0.value.count > 1 }
                .keys
        )
        return repos.flatMap(\.sessions).filter(\.agent.hasStatusRegistry).map { session in
            var ownedPIDs: Set<pid_t> = []
            if duplicated.contains(session.pinnedConversationID),
               let surface = processRegistry.process(for: session.id),
               processInspector.isAlive(surface.identity) {
                // The tab's own claude is a descendant of its surface's `login` child; a
                // stranger resuming the same conversation elsewhere is not.
                ownedPIDs = Set(processInspector.descendants(of: surface.identity.pid).map(\.pid))
            }
            return (session.id, ConversationPin.resolve(
                conversationID: session.pinnedConversationID,
                // The transcript directory, not the project: this is the value echoed
                // back when no row names one, and what comes back feeds
                // `ClaudeSession.transcriptURL`. Passing the project would move a
                // worktree session's watcher back onto the project's transcript the
                // first time a row omitted its cwd.
                transcriptDirectory: session.transcriptDirectory,
                anchor: anchors[session.id],
                rows: rows,
                ownedPIDs: ownedPIDs
            ))
        }
    }

    /// Re-reads `PlannotatorRegistry` through `planGates` and delivers any resulting
    /// notification. Fire-and-forget: this tick's caller (`applyRegistry`) does not await it,
    /// the same way `.newSession`'s command handler does not await its own dispatch — a poll
    /// that is a tick late is a poll, not a failure.
    private func pollPlanGates() {
        guard let planGates else { return }
        lastPlanGatePoll = now()
        Task { @MainActor [weak self] in
            await planGates.refresh()
            self?.deliverPlanGateNotifications()
        }
    }

    /// One unbroken run of registry ticks on which a `waiting` tab's dialog could not be named.
    /// Dropped the moment it can be, so an ordinary race never opens one for long.
    private struct StuckEpisode {
        /// When the run began, by `now()`. **Wall clock, not a tick count** — see
        /// `stuckPromptReportLadder`.
        let began: Date
        /// How many rungs of that ladder this episode has already reported. Only grows.
        var reported: Int
    }
    private var stuckPromptEpisodes: [UUID: StuckEpisode] = [:]

    /// How long a dialog must stay unnameable before each successive `.stuck` record, in
    /// seconds of continuous unnameability.
    ///
    /// **Wall clock, because a tick count could not carry the discriminator this event exists
    /// for.** The previous rule was "two consecutive ticks", and `WatchClock.foregroundInterval`
    /// is 500 ms with `SessionStatusWatcher.drain` calling back on *every* tick rather than only
    /// on a change — so it fired after ~0.5–1 s, which is the same order as the ordinary race it
    /// was meant to exclude (16:37:57 `unnamed` → 16:37:58 `opened`). At one second in, a
    /// 24-minute stall and a race that resolves at 1.2 s have identical `fileAgeMs` and
    /// `lastRecordAgeMs`; the spec's stated discriminator — *"`pathMatches == true` with a stale
    /// `lastRecordAgeMS` means the record was never written"* — therefore never fired at a
    /// moment when it carried information, and the absent-record cause was identifiable only by
    /// the negative (a `.stuck` with no `.opened` after it).
    ///
    /// **And it re-emits, because one line can only ever be an early one.** A single record per
    /// episode is written seconds in, when every age is young by construction. The later rungs
    /// are the ones that say something: at 2 minutes, at 10, at half an hour, a `lastRecordAgeMs`
    /// that has grown in step with the wall clock *is* the absent-record signature, stated
    /// positively and without waiting to see what does not follow.
    ///
    /// **Bounded by construction.** The ladder is finite, each rung fires at most once per
    /// episode, and an episode ends the moment the dialog is named or the tab stops waiting —
    /// so the worst case is six lines for a session blocked for hours, not one every 500 ms.
    /// The observed failures ran 24 minutes to 3 hours, which this covers end to end.
    private static let stuckPromptReportLadder: [TimeInterval] = [5, 30, 120, 600, 1_800, 7_200]

    /// One simulated tick, for tests that drive `checkStuckPrompts` directly rather than through
    /// `applyRegistry` — see that class's own doc comment for why. Goes through `commitStatuses`
    /// first, exactly as a real tick does, so `openPromptFailureCodes` and `stuckPromptEpisodes`
    /// are freshly read against whatever the test's transcript seam currently serves, rather
    /// than a stale answer from whenever the fixture last committed a status.
    func stuckCheckForTesting(rows: [pid_t: ClaudeStatusFile.Entry]) {
        commitStatuses(statuses, backgroundWork: backgroundWorkSessions)
        checkStuckPrompts(
            Dictionary(uniqueKeysWithValues: pinResolutions(rows).map { ($0.tab, $0.1) }),
            codes: openPromptFailureCodes
        )
    }
    /// The open episode for `id`, or nil when none is — how long it has been running and how
    /// many records it has produced.
    func stuckEpisodeForTesting(_ id: UUID) -> (began: Date, reported: Int)? {
        stuckPromptEpisodes[id].map { ($0.began, $0.reported) }
    }

    /// Assert that a blocked tab this Mac cannot read is at least being read from the right
    /// file — and repair it when it is not.
    ///
    /// Runs on every registry tick and records on a schedule: `stuckPromptReportLadder` decides
    /// when, and its comment is where the reasoning for both the delay and the repeats lives.
    ///
    /// **Branches on `resolutions`, this tick's own reconciliation of the registry — never on
    /// the `PromptLifecycleLog` record below.** That log is observability only (see its own
    /// header comment); a self-heal that read its own diagnostic back would make the log a
    /// second, undocumented input to behavior, and the two would be free to disagree the moment
    /// either changed shape.
    ///
    /// **The repair rides the same schedule as the record, rather than firing earlier.** So a
    /// mismatch is now corrected here a few seconds in rather than a second in — which costs
    /// nothing real, because this is a backstop: `applyRegistry`'s own resolution loop, twenty
    /// lines above the call site, already retargets a tab the instant a row reports a new `cwd`.
    /// What reaches here is the residue that loop's `else if` did not take, and one rule read
    /// twice is worth more than a second threshold nobody would remember to keep aligned.
    ///
    /// **Reads no transcript of its own.** This used to call `openPromptProbe` a second time,
    /// over the same file `commitStatuses` had just read through `derivedOpenPromptCalls` on
    /// this same tick — that method's own former comment named the duplication and where to
    /// fold it. `codes` is that fold: `derivedOpenPromptCalls` already created or continued
    /// `stuckPromptEpisodes` for every tab it is worth tracking (specifically `"prompt_changed"`
    /// while `waiting`, cleared for everything else), so this only ever finds an episode for a
    /// tab `codes` names, and never has to reset one itself.
    private func checkStuckPrompts(
        _ resolutions: [UUID: ConversationPin.Resolution], codes: [UUID: String]
    ) {
        guard openPromptProbe != nil else { return }
        let now = now()
        for session in repos.flatMap(\.sessions) where session.agent.hasStatusRegistry {
            let id = session.id
            guard let code = codes[id], var episode = stuckPromptEpisodes[id] else { continue }

            let elapsed = now.timeIntervalSince(episode.began)
            // How many rungs this episode has now passed. Compared against what it has already
            // reported rather than tested for equality, so a tick that crosses two at once — an
            // app that spent the interval in the background at `WatchClock.backgroundInterval`,
            // or a Mac that slept — files the one record it is due and not a backlog of them.
            let due = Self.stuckPromptReportLadder.prefix { elapsed >= $0 }.count
            guard due > episode.reported else { continue }
            episode.reported = due
            stuckPromptEpisodes[id] = episode

            let watched = watchedTranscriptURL(of: id)
            // **Through the pin, never by hand.** This used to be
            // `rows.values.first { $0.sessionID == session.pinnedConversationID }?.cwd`, which
            // is exactly the rule `ConversationPin.resolve` exists to replace and whose own
            // comment says why: `rows.values` has no defined order, and two processes really
            // can hold one conversation once resumes are in play. So with two such rows the
            // recorded `registryCwd` — and the `retarget` below, which is the same mutation the
            // hardened path drives — were both non-deterministic between ticks, and a row the
            // pin had deliberately refused as a recycled pid would be followed anyway. A wrong
            // retarget on a genuinely stuck session moves this Mac off the correct transcript,
            // manufacturing the very "wrong file" cause the record it sits beside had just
            // reported.
            //
            // `reportedDirectory`, not `transcriptDirectory`: the latter echoes the tab's own
            // directory back when no row named one, which would compare equal to itself and
            // report a match on no evidence at all.
            let registryCWD = resolutions[id]?.reportedDirectory
            let expected = registryCWD.map { expectedTranscriptURL(for: session, cwd: $0) }
            let matches = Self.pathMatches(watched: watched, expected: expected)

            promptLifecycleSink(PromptLifecycleRecord(
                session: id,
                event: .stuck(
                    code: code,
                    watched: watched?.path, registryCWD: registryCWD, pathMatches: matches,
                    fileAgeMS: watched.flatMap(Self.fileAgeMS(of:)),
                    lastRecordAgeMS: watched.flatMap(Self.lastRecordAgeMS(of:)),
                    tailRecords: PromptService.tailRecords
                )
            ))

            // The repair, and the only branch above that is not observation. `registryCWD` is
            // this tick's row, read fresh — never the record just written.
            if !matches, let cwd = registryCWD, !cwd.isEmpty, cwd != session.transcriptDirectory {
                retarget(id, to: cwd)
            }
        }
    }

    /// Where the registry's `cwd` says `session`'s transcript should be, resolved through
    /// *this* session's own account rather than the default.
    ///
    /// `watched` came from an adapter built by `makeClaudeAdapter(account:)`, which resolves its
    /// root from this account's `transcriptsRoot(forAccount:)` — the same override a test or a
    /// second login relies on (see that method's doc comment). Threading it through here, rather
    /// than leaving `ClaudeSession.transcriptURL` at its default `projectsRoot`, is what makes
    /// `pathMatches` meaningful for every account other than the unconfigured default: dropping
    /// this argument would make every such account, and every test with a fixture root, read as
    /// a mismatch even when the two paths genuinely agree.
    func expectedTranscriptURL(for session: Session, cwd: String) -> URL {
        ClaudeSession.transcriptURL(
            sessionID: session.pinnedConversationID, workingDirectory: cwd,
            projectsRoot: transcriptsRoot(forAccount: session.accountID)
        )
    }

    /// Whether the transcript this Mac is watching is the one the registry's `cwd` derives.
    /// Raw equality, never `comparablePath`: `ClaudeSession.encodedProjectDirName` maps every
    /// non-alphanumeric byte to `-`, so a symlink and the directory it points at encode to two
    /// different project directories. Normalizing here would call that a match and never repair
    /// it — the opposite of what this field exists to report.
    ///
    /// Pulled out to its own pure function, rather than inlined at the call site, because
    /// nothing in `checkStuckPrompts` else forces its two arguments apart: `!matches` alone
    /// never decides a retarget in this file's tests unless this rule — raw-equality, with
    /// `expected` resolved through the caller's own `projectsRoot` — is asserted directly.
    static func pathMatches(watched: URL?, expected: URL?) -> Bool {
        guard let watched, let expected else { return false }
        return watched.path == expected.path
    }

    /// Age of `url`'s last write, or `nil` when it cannot be stat'd — deleted between the probe
    /// above and here, or never existed. Never throws: this runs inside a registry tick.
    private static func fileAgeMS(of url: URL) -> Int? {
        guard let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate
        else { return nil }
        return Int(Date().timeIntervalSince(mtime) * 1000)
    }

    /// Age of the newest record's own `timestamp`, read the same tail `PromptService` reads —
    /// `PromptService.tailRecords` records back through `TranscriptPager`, the same reader
    /// `openPrompt` itself pages with. `nil` when that window holds no parseable timestamp,
    /// which alongside `pathMatches == true` is this event's whole point: the file is the right
    /// one and still nothing named the call, so the record was never written — claude's bug,
    /// not this Mac's file.
    private static func lastRecordAgeMS(of url: URL) -> Int? {
        guard let lines = TranscriptPager.page(
            url: url, anchor: .latest, limit: PromptService.tailRecords
        )?.lines else { return nil }
        let stamps: [Date] = lines.compactMap { line in
            guard let data = line.text.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let stamp = object["timestamp"] as? String
            else { return nil }
            return Self.timestampFormatter.date(from: stamp)
        }
        guard let newest = stamps.max() else { return nil }
        return Int(Date().timeIntervalSince(newest) * 1000)
    }

    /// claude writes millisecond-precision timestamps (`2026-08-26T21:57:19.490Z`); without
    /// `.withFractionalSeconds` every one of them fails to parse and `lastRecordAgeMS` reports
    /// `nil` for every transcript that exists, which would make the field look unimplemented
    /// rather than merely absent.
    private static let timestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    /// The plan-gate half of `deliverNotifications`, and why it cannot be folded into that
    /// one method: a gate opening moves neither `statuses` nor `backgroundWorkSessions` —
    /// claude's registry still reports `busy` while a gate is open, which is the defect this
    /// feature exists to fix — so `commitStatuses`'s diff never produces a `StatusTransition`
    /// for it. This runs on its own tick, after `refresh()`, against its own remembered map of
    /// what each session's gate was last time, so a re-poll of an unchanged gate is not a
    /// re-notify and a closed one still gets its banner withdrawn.
    ///
    /// **Emits `.planGateChanged` on every real change, independent of `notifier`.** The wire
    /// event is what lets `FleetSnapshot.apply` fold `planGate` at all — without it, a client
    /// resuming from a replay window never learns a gate opened or closed, and the projection
    /// oracle (which reads `planGates` live) permanently disagrees with the event-fold mirror.
    /// That has to hold even when this Mac has no local notifier — a headless `SessionStore`,
    /// or one under test — so only the OS-banner half below is gated on `notifier`'s presence.
    ///
    /// **Batched into one `emit`, not one per session — the same reason `emitActivity` batches
    /// its whole transition list.** `refresh()` (the caller's caller, `pollPlanGates()`) already
    /// updated `planGates.gates` for every session before this method runs, so the oracle's
    /// live read reflects *all* of this tick's changes from the first line. Emitting per
    /// session inside the loop would `record([event])` — and therefore `checkForDrift()` — one
    /// session at a time: the very first emit, for session A, would already see the oracle
    /// projecting session B's new gate while the mirror still held B's old one (no event for B
    /// has been recorded yet), and trip the DEBUG drift assertion on two gates changing in one
    /// tick. Collecting the events and emitting once after the loop folds the whole tick before
    /// any drift check runs, closing that window the same way `emitActivity` already does for
    /// activity transitions. Not `internal` for the batching to hold, `func` rather than
    /// `private` only so `FleetService` can call this directly after a successful
    /// `annotate`/`resolve` — see the doc comment there for the matching window on that path.
    func deliverPlanGateNotifications() {
        guard let planGates else { return }
        let active = appIsActive()
        var events: [FleetEvent] = []
        for id in repos.flatMap(\.sessions).map(\.id) {
            let gate = planGates.gate(for: id)
            let previous = previousPlanGates[id]
            // Unchanged: `old.status == new.status` always below (both read `statuses[id]` at
            // this same instant), so when the gate itself has not moved, `action` was already
            // guaranteed `.none` — this is a fast path, not a behavior change.
            guard gate != previous else { continue }
            previousPlanGates[id] = gate

            events.append(.planGateChanged(id: id, gate: gate))

            guard notifier != nil else { continue }
            let old = SessionNotificationPolicy.Input(status: statuses[id], planGate: previous)
            let new = SessionNotificationPolicy.Input(status: statuses[id], planGate: gate)
            switch SessionNotificationPolicy.action(old: old, new: new, appActive: active) {
            case .none:
                continue
            case .notify:
                // The person is told the tab wants them, which is all a held notice had to say.
                heldNotifications.remove(id)
                postPlanGate(id)
            case .withdraw:
                withdrawNotice(from: id)
            }
        }
        emit(events)
    }

    func lastActiveAt(for id: UUID) -> Date? { lastActiveAtByID[id] }

    /// Whether tab `id`'s agent has started a turn since `since`. Only an agent with a status
    /// registry (claude) can be said not to have: its "idle" is its own report, and it writes its
    /// transcript at its first turn. Others read idle until Flight Deck hears otherwise.
    func turnEvidence(for id: UUID, transcript: URL?, since: Date) -> TurnEvidence {
        guard let session = session(for: id) else { return .unknown }
        let reports = session.agent.hasStatusRegistry
        let files = [transcript, reports ? expectedTranscriptURL(for: session, cwd: session.transcriptDirectory) : nil].compactMap { $0 }
        let wrote = files.contains { url in
            let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
            return modified.map { $0 >= since } ?? false
        }
        return wrote ? .started : reports ? .notStarted : .unknown
    }

    /// The single writer of `statuses`, and the one place a status change turns into its
    /// consequences.
    ///
    /// Every caller hands over a whole rebuilt map rather than a single edit, because every
    /// consequence below is read off the *diff*: an unread mark, a notification, a superseded
    /// resume prompt and the save are all decided per transition. A caller that wrote
    /// `statuses` directly instead would skip all of it — and worse, its value would become
    /// the `previous` snapshot the next tick diffs against, so a later tick could fabricate
    /// or swallow an edge that never happened.
    private func commitStatuses(_ next: [UUID: SessionStatus], backgroundWork: Set<UUID>) {
        let previous = statuses
        let previousBackgroundWork = backgroundWorkSessions
        let previousOpenPromptCalls = openPromptCalls
        // Stamped before any early return below: an activity transition is news for the row's
        // "active N min ago" even on a tick whose published fields end up equal.
        let stamp = now()
        for (id, status) in next where previous[id]?.activity != status.activity {
            // Flight Deck's own `/reload-plugins` is not activity the row should report.
            if pluginReload.masks(id, from: previous[id]?.activity, to: status.activity, now: stamp) { continue }
            lastActiveAtByID[id] = stamp
            // A swarm agent's block ends with a new turn, and its card shows once it is idle. Not on
            // the store's first commit, where a restored tab's first status is no turn at all.
            if !previous.isEmpty { swarmServiceStorage?.agentActivityChanged(id, busy: status.activity == .busy) }
        }
        let previousOpenPromptAgents = openPromptAgents
        let previousOpenPromptOffers = openPromptOffers
        // Shadowed, mutable: `derivedOpenPromptCalls` fills in `answerless` on every `waiting`
        // entry below, ahead of every comparison this function makes — a tick where only that
        // field moves must be recognized as a change exactly like any other, not smuggled in
        // through a side channel `FleetReplicator`'s drift assertion never sees.
        var next = next
        // Seeded from the CURRENT `statuses`, not left at `next`'s default `false` — every
        // caller builds `next` fresh with `answerless: false`, having no way to know the
        // ongoing episode this field remembers. Without this seed, the first comparison below
        // would read a real, unchanged `answerless: true` episode as "changed" on every single
        // tick for as long as it runs (`stuckPromptReportLadder`'s own comment documents
        // episodes lasting 24 minutes to 3 hours), publishing `false` then immediately
        // republishing `true` once `derivedOpenPromptCalls` recomputes it — the exact
        // "re-assigning an equal value... twice a second" cost the comment below already says
        // this file avoids, just not avoided for this field before this line existed.
        //
        // Scoped to tabs `next` itself already calls `waiting`: `derivedOpenPromptCalls`
        // overwrites this field unconditionally for every one of those, so the seed only ever
        // matters for making the FIRST comparison agree with what the second is about to
        // recompute anyway. A tab `next` does not call `waiting` is left at the constructed
        // default (`false`) — seeding it here from a stale `true` would plant a value nothing
        // downstream ever clears, since `derivedOpenPromptCalls` only visits `waiting` tabs.
        for id in next.compactMap({ $0.value.activity == .waiting ? $0.key : nil }) {
            next[id]?.answerless = statuses[id]?.answerless ?? false
            // Seeded like `answerless`, for the same reason: the field is recomputed below
            // after the probe, and without the seed the pre-probe assignment would differ from
            // `statuses` on every tick of an attributed prompt and publish twice per tick.
            next[id]?.blockedSubagentType = statuses[id]?.blockedSubagentType
        }
        // Ahead of `derivedOpenPromptCalls`, so a dialog this tick retires is not offered by
        // the very probe that runs against it below.
        retireEndedDialogs(previous: previous, next: next)
        // Installed **above** the guard rather than below it, because the third axis is
        // derived FROM them: `openPromptProbe` asks this store what each tab is doing, and
        // asking it against the statuses this tick is replacing would report no dialog on
        // the very tick a tab first blocks — a card a poll late for no reason. Written through
        // an equality check so an unchanged tick still publishes nothing, which is what the
        // single `guard` used to buy: both of these are `@Published`, and re-assigning an
        // equal value at 2 Hz would invalidate the whole sidebar twice a second.
        //
        // **`statuses` is assigned here, BEFORE `derivedOpenPromptCalls` runs, and again
        // after it — not once.** `PromptService.openPrompt` (which the probe calls into) reads
        // this tab's activity off `store.status(for:)`, i.e. off `self.statuses` — never off a
        // parameter — so a probe run before this line sees LAST tick's activity and refuses a
        // freshly-`waiting` tab `"not_waiting"`, exactly the "a card a poll late" bug the
        // comment above already names for `openPromptCalls`. Thanks to the seed above, both
        // assignments are no-ops (caught by the same equality check) on every tick that does
        // not touch `answerless` OR any other field — which, for a tab sitting in a steady-state
        // episode, is every tick until the episode ends.
        if next != statuses { statuses = next }
        let derived = derivedOpenPromptCalls(&next)
        // Every waiting tab, every tick (nil when unattributed), so an unchanged tick stays equal.
        for id in next.compactMap({ $0.value.activity == .waiting ? $0.key : nil }) {
            next[id]?.blockedSubagentType = derived.agents[id].flatMap { subagentTrees[id]?.node($0)?.type }
        }
        if next != statuses { statuses = next }
        if backgroundWork != backgroundWorkSessions { backgroundWorkSessions = backgroundWork }
        openPromptCalls = derived.calls
        openPromptAgents = derived.agents
        openPromptOffers = derived.offers
        openPromptFailureCodes = derived.codes
        // THREE axes, not one. A task starting or ending under an otherwise-idle tab moves
        // only `backgroundWork` — guarding on `statuses` alone swallowed that tick entirely,
        // so the badge never lit and no event ever reached the phone. One dialog replaced by
        // the next moves only `openPromptCalls`: same activity, often the same `waitingFor`,
        // and until this axis existed the tick was swallowed the same way, leaving a phone
        // holding a card for a dialog that was gone.
        guard next != previous
            || backgroundWork != previousBackgroundWork
            || openPromptCalls != previousOpenPromptCalls
            // The same call id moving from the parent to a subagent (or between subagents)
            // changes where the phone must read it, so it is a change even though the id is not.
            || openPromptAgents != previousOpenPromptAgents
            // The words of a dialog the phone cannot derive; they move with the id in practice,
            // and are compared anyway so they can never move alone without reaching the wire.
            || openPromptOffers != previousOpenPromptOffers
        else { return }
        // A session that HAD a status and no longer does means its `claude` exited.
        // Drop its sub-agent count too, so a later process reusing the same session
        // UUID does not inherit a count from the dead one. Counts for sessions that
        // never had a status are deliberately left alone — that is the
        // count-arrives-before-registry case.
        //
        // The tree is NOT dropped here: its lifetime follows the runtime attachment (cleared at
        // repin, retarget and close through `applySubagents(tab, .empty)`), not the registry
        // row. `SubagentWatcher` republishes only when its own tree changes, and a blocked
        // agent writes nothing — so a tree dropped on a registry blink came back as
        // `subagents: []` on the phone for good, in exactly the case this feature is for.
        for id in previous.keys where next[id] == nil {
            subagentCounts.removeValue(forKey: id)
        }
        // Also `emitActivity`'s second and third axes, below: a tick can move either of these
        // alone, with every `SessionStatus` unchanged, and that tick still has to reach the
        // wire.
        let backgroundWorkChanged = previousBackgroundWork.symmetricDifference(backgroundWork)
        // The agent that owns the dialog is part of the same fact: the same call id moving
        // between files changes where a phone must read it and which node it marks blocked.
        let openPromptChanged = Set(previousOpenPromptCalls.keys).union(openPromptCalls.keys)
            .filter { previousOpenPromptCalls[$0] != openPromptCalls[$0] }
            .union(Set(previousOpenPromptAgents.keys).union(openPromptAgents.keys)
                .filter { previousOpenPromptAgents[$0] != openPromptAgents[$0] })
            .union(Set(previousOpenPromptOffers.keys).union(openPromptOffers.keys)
                .filter { previousOpenPromptOffers[$0] != openPromptOffers[$0] })
        // `openPromptChanged` is deliberately not unioned in: a tab with a dialog has a status,
        // so it is already in `next.keys`, and adding it would only be a way for this set to
        // disagree with itself.
        let touched = Set(previous.keys)
            .union(next.keys)
            .union(backgroundWorkChanged)
        let transitions = touched.map {
            StatusTransition(id: $0, old: previous[$0], new: next[$0])
        }
        // Emitted first, ahead of `applyReadState`: `statuses` above is already mutated for
        // every session in this tick, so the fleet's activity fields are already "actual"
        // before any event has recorded them. `applyReadState` below records its own event
        // per transition as it goes (through `setUnread`), and the DEBUG drift check runs
        // after every one of those — if it ran before this, it would catch the live
        // activity having changed with no event on the wire for it yet, which is real
        // drift, just not a bug: the fix is recording activity first, not silencing the
        // check.
        emitActivity(transitions, backgroundWorkChanged: backgroundWorkChanged,
                     openPromptChanged: openPromptChanged)
        applyReadState(transitions, now: stamp)
        // Taken before the window closes, for the gate below: the reload ends no turn, and the reply
        // on screen was judged when its own turn ended.
        let turns = guideGate == nil ? [] : transitions.filter {
            !pluginReload.masks($0.id, from: $0.old?.activity, to: $0.new?.activity, now: stamp)
        }
        // After `applyReadState`, which still needs the window this tick may close.
        pluginReload.settle(transitions, now: stamp)
        // Ahead of the notifications, which wait for a dialog it takes in hand.
        guideGate?.observe(turns)
        // After the gate, which may take a dialog in hand. The beat alone would leave keys up for half a
        // second into a turn.
        guideStages.refresh()
        deliverNotifications(transitions)
        // A `/login` typed in a tab is caught within the turn it was typed in: the turn ending
        // is the earliest moment after it that anything is idle enough to look.
        reconcileAccountsOfFinishedTurns(transitions)
        cancelSupersededPrompts(transitions)
        // Below the three-axis guard above, so this writes only on a real transition — a
        // handful of small atomic writes a minute, not one per poll.
        // Recording activity here rather than at quit is what covers a SIGKILL (which is
        // how scripts/swap-release.sh stops the app) and a panic, and an unplanned exit is
        // the case auto-resume is most wanted for.
        persist()
    }

    /// One read/unread decision per session, over every edge this tick produced.
    private func applyReadState(_ transitions: [StatusTransition], now: Date) {
        let active = appIsActive()
        for transition in transitions {
            // The reload blip finished nothing the user missed, and saw nothing they watched.
            if pluginReload.masks(transition.id, from: transition.old?.activity,
                                  to: transition.new?.activity, now: now) { continue }
            switch SessionReadPolicy.change(
                old: transition.old, new: transition.new,
                // `selectedProjectID == nil` matters as much as the session match: while a
                // project view covers the detail column, `selectedSessionID` still names the
                // session that will reappear when the project view closes, but that
                // session's terminal is not on screen right now, so a completion under it
                // must not be swallowed as "viewed".
                isViewed: active && selectedProjectID == nil && selectedBookmarkID == nil && selectedSessionID == transition.id
            ) {
            case .none:
                continue
            case .mark:
                setUnread(transition.id, true)
            case .clear:
                setUnread(transition.id, false)
            }
        }
    }

    /// One notification decision per session, over every edge this tick produced — so a
    /// session that vanished while waiting still gets its banner withdrawn.
    private func deliverNotifications(_ transitions: [StatusTransition]) {
        guard notifier != nil else { return }
        let active = appIsActive()
        for transition in transitions {
            let wasHeld = transition.new?.activity != .waiting && heldNotifications.remove(transition.id) != nil
            // **The session's CURRENT gate on both sides, not `nil` on both sides.** This
            // pipeline only ever sees status edges — a gate opening moves neither `statuses`
            // nor `backgroundWorkSessions`, so it produces no `StatusTransition` at all, and
            // `deliverPlanGateNotifications` is where that half of `Input` changes. But
            // `wantsYou` is *"waiting OR a gate"*, so passing `nil` here does not mean "the
            // gate is not this pipeline's business", it means "there is no gate" — and a
            // `waiting`→`busy` edge under an open gate then computed
            // `true`→`false` = `.withdraw`, pulling the banner off a plan still waiting to be
            // read. Nothing could put it back: the gate itself had not changed, so
            // `deliverPlanGateNotifications`'s `guard gate != previous` skips the session
            // forever after. Identical on both sides is what makes this pipeline blind to
            // gates instead of wrong about them — same `wantsYou`, same `subject`, so a
            // status edge under a standing gate neither re-notifies nor withdraws.
            let gate = planGates?.gate(for: transition.id)
            // A plan gate that opened during the hold, while the person was at the app, posted nothing,
            // and below it makes both sides want them, which posts nothing either. The dialog is over and
            // the plan is not. A gate not announced yet is `deliverPlanGateNotifications`' to post.
            if wasHeld, !active, gate != nil, gate == previousPlanGates[transition.id] {
                postPlanGate(transition.id)
                continue
            }
            switch SessionNotificationPolicy.action(
                old: .init(status: transition.old, planGate: gate),
                new: .init(status: transition.new, planGate: gate),
                appActive: active
            ) {
            case .none:
                continue
            case .notify:
                // Guided tabs only: `GuideGate` usually answers this dialog itself, and a banner for one
                // that is gone by the time it is read sends the person looking for nothing.
                if guideGate?.isHandlingDialog(transition.id) == true {
                    heldNotifications.insert(transition.id)
                    continue
                }
                postWaiting(transition.id, transition.new)
            case .withdraw:
                withdrawNotice(from: transition.id)
            }
        }
    }

    private func postPlanGate(_ id: UUID) {
        guard let named = titleAndProject(of: id) else { return }
        notifier?.notify(sessionID: id, title: named.title, subtitle: named.project, body: "A plan is ready for your review.")
    }

    private func postWaiting(_ id: UUID, _ status: SessionStatus?) {
        guard let status, let named = titleAndProject(of: id) else { return }
        notifier?.notify(sessionID: id, title: named.title, subtitle: named.project, body: status.tooltip)
    }

    /// Tabs whose notification waits for `GuideGate` to finish with their dialog. Emptied by its
    /// release, or by the tab leaving `waiting`.
    private var heldNotifications: Set<UUID> = []

    /// The gate left the dialog to the person, or its answer did not take: they are told now, unless
    /// they are back at the app, where a banner was never posted.
    func deliverHeldNotification(for id: UUID) {
        guard heldNotifications.remove(id) != nil, statuses[id]?.activity == .waiting, !appIsActive() else { return }
        postWaiting(id, statuses[id])
    }

    /// Forgets the status of a tab whose agent a move just retired, and tells a paired phone.
    /// The status named the old process; the next tick reads the new one. Not through
    /// `commitStatuses`: the old agent did not finish a turn, so nothing here may mark the tab
    /// unread or notify. Written directly, as it was before, it reached no phone: the phone
    /// kept the old activity until the new agent's first status, and the replicator's drift
    /// check failed on the next event recorded in between.
    private func dropRetiredStatus(_ id: UUID) {
        guard let old = statuses.removeValue(forKey: id) else { return }
        emitActivity([StatusTransition(id: id, old: old, new: nil)],
                     backgroundWorkChanged: [], openPromptChanged: [])
    }

    /// The fourth consumer of a tick's transitions, and the only one of the four that also
    /// answers to `backgroundWorkChanged`: `SessionStatus` equality is silent about the
    /// background flag, so a tick that moves only that set produces transitions with
    /// `old == new` throughout. Filtering on `old != new` alone would drop it — the sidebar
    /// (Task 5) would still update, because it reads `backgroundWorkSessions` directly, but a
    /// connected phone would hear nothing until some other field on that session happened to
    /// change too. `openPromptChanged` is the same argument again for a different field, and
    /// the one this Mac's stale-card reports were about: which dialog is up is invisible to
    /// `SessionStatus` equality, so a supersede produces `old == new` throughout too.
    /// `changed` is therefore three axes, not one: it does not read off quite the same diff
    /// `applyReadState`, `deliverNotifications` and `cancelSupersededPrompts` do.
    private func emitActivity(
        _ transitions: [StatusTransition], backgroundWorkChanged: Set<UUID>,
        openPromptChanged: Set<UUID>
    ) {
        let changed = transitions.filter {
            $0.old != $0.new
                || backgroundWorkChanged.contains($0.id)
                || openPromptChanged.contains($0.id)
        }
        emit(changed.map { transition in
            .activityChanged(
                id: transition.id,
                // nil rather than "idle": no status means no agent process, and the two
                // render differently.
                activity: transition.new?.activity.rawValue,
                waitingFor: transition.new?.waitingFor,
                subagentCount: transition.new?.subagentCount ?? 0,
                hasBackgroundWork: backgroundWorkSessions.contains(transition.id),
                openPromptCall: openPromptIdentity(of: transition.id),
                answerless: transition.new?.answerless ?? false,
                subagents: wireSubagents(of: transition.id),
                openPromptAgent: openPromptAgents[transition.id],
                openPrompt: openPromptOffers[transition.id].map(WireOpenPrompt.init)
            )
        })
    }

    /// Which dialog every blocked tab is on, as this Mac reads it right now — and, from the
    /// same read, whether a tab that cannot be named has gone unnameable long enough to call
    /// `answerless`.
    ///
    /// **Asked on every commit, never cached by session.** `PromptService` keeps no `served`
    /// table — see that type for why one fails the case this whole feature is about: claude
    /// answers one dialog and raises the next without the session leaving `waiting`. What it
    /// does cache is keyed on the transcript file's stamp, which that very append moves, so an
    /// unchanged transcript costs one `stat` and a changed one is re-derived.
    ///
    /// Only `waiting` tabs are asked, so the cost is bounded to the state a human is being
    /// waited on in: an idle or busy fleet reads nothing at all. A transcript that changed
    /// since the last tick costs one `PromptService.tailRecords`-record read inline; if that
    /// misses and the file holds more history, the widen toward `PromptService.maxTailRecords`
    /// runs off the main actor, the probe answers nil ("not known yet") for this tick, and
    /// `recommitStatuses` publishes the answer when it lands. `openPromptProbe` refuses a codex
    /// tab on the agent alone, before any transcript is resolved, so an agent this build cannot
    /// read a dialog for is free too.
    ///
    /// **One read per waiting tab, this tick — not two.** `checkStuckPrompts` used to run this
    /// same derivation a second time, over the same transcript, purely to learn the refusal
    /// code; that method's own former comment named the duplication and proposed folding it in
    /// here. `next[id].answerless` and `openPromptFailureCodes` (returned as `codes`) are both
    /// written from this one pass, so `checkStuckPrompts` — called moments later, still in this
    /// same tick, from `applyRegistry` — never has to ask the transcript again.
    ///
    /// **`stuckPromptEpisodes` is created, continued, or cleared here**, exactly as
    /// `checkStuckPrompts` always did it, just moved beside the read it depends on. Gated on
    /// `code.code == "prompt_changed"` specifically, not on "any refusal": a codex tab's
    /// `"unsupported_agent"` refusal means this build cannot even ask, which is a different
    /// sentence — `answerless` and the episode behind it must never fire for it — and every
    /// `hasStatusRegistry` tab this ever ran for realistically produced only `"prompt_changed"`
    /// anyway, so nothing observable changes for the case that already existed.
    ///
    /// **`answerless` flips true the instant `stuckPromptEpisodes` crosses
    /// `stuckPromptReportLadder`'s first rung (5s)** — the same episode, the same threshold,
    /// checked here rather than waited for from `checkStuckPrompts`'s own ladder math, so the
    /// two can never read as two different moments for what is one underlying fact.
    private func derivedOpenPromptCalls(
        _ next: inout [UUID: SessionStatus]
    ) -> (calls: [UUID: String], codes: [UUID: String], agents: [UUID: String],
          offers: [UUID: OpenPrompt]) {
        var calls: [UUID: String] = [:]
        var agents: [UUID: String] = [:]
        var offers: [UUID: OpenPrompt] = [:]
        var codes: [UUID: String] = [:]
        let now = now()
        // Snapshotted before the loop, deliberately: the loop below mutates `next[id]` on every
        // iteration, and `next` is the same `inout` dictionary being read here. Iterating a
        // dictionary while writing into it through its own subscript is exactly the mutate-
        // while-iterating hazard the standard library warns about — harmless for some shapes of
        // edit and silently wrong for others, which is not a trade this method should make for
        // the sake of skipping one array of ids.
        let waitingIDs = next.compactMap { id, status in status.activity == .waiting ? id : nil }
        for id in waitingIDs {
            // A tab on claude's folder-trust screen has no transcript to probe, and no reason
            // to sit out the debounce below: the screen is all there is, and it is unambiguous.
            if trustScreenTabs.contains(id) || registrylessTrustTabs.contains(id),
               let trust = trustScreen(for: id) {
                // No card for a screen that Flight Deck does not answer: `waitingFor` names it.
                if session(for: id)?.agent.trustScreen?.isAnswerable == true {
                    calls[id] = trust.prompt.callID
                    offers[id] = trust.prompt
                }
                stuckPromptEpisodes[id] = nil
                next[id]?.answerless = false
                continue
            }
            switch openPromptProbe.flatMap({ $0(id) }) {
            case .success(let callID):
                calls[id] = callID
                agents[id] = openPromptAgentProbe?(id)
                // Kept only when it names the call just probed: words for any other call would
                // put one dialog's text on the wire under another's id.
                if let offer = openPromptOfferProbe?(id), offer.callID == callID {
                    offers[id] = offer
                }
                stuckPromptEpisodes[id] = nil
                next[id]?.answerless = false
            case .failure(let code) where code.code == "prompt_changed":
                codes[id] = code.code
                let episode = stuckPromptEpisodes[id] ?? StuckEpisode(began: now, reported: 0)
                stuckPromptEpisodes[id] = episode
                let unnameable = now.timeIntervalSince(episode.began) >= Self.stuckPromptReportLadder[0]
                // **The same debounce `answerless` rides, and for the same reason**: for the
                // first seconds of any episode this is the ordinary status-file/transcript race,
                // and a screen read then would offer a card for a dialog the very next tick
                // names properly. Past it, the transcript has had its chance and has nothing —
                // which is exactly a dialog claude never writes down (`/login`, `/model`).
                //
                // **The episode is deliberately NOT cleared when this finds one.** The transcript
                // probe fails on every tick for as long as the menu is up; clearing the episode
                // here would restart the 5 s debounce each time, and the card would blink out and
                // back every few seconds. It ends the way it always did: the tab stops waiting,
                // or the transcript names something.
                if unnameable, let screen = screenPrompt(for: id) {
                    calls[id] = screen.callID
                    offers[id] = screen
                    next[id]?.answerless = false
                } else {
                    next[id]?.answerless = unnameable
                }
            case .failure, nil:
                // A refusal this Mac cannot yet call "nothing to answer" (`"unsupported_agent"`,
                // an agent this build cannot even ask) — or no probe installed at all, or an
                // answer still being widened off the main actor. In every case, not the state
                // `answerless` exists to report.
                stuckPromptEpisodes[id] = nil
                next[id]?.answerless = false
            }
        }
        // A tab that stopped waiting this tick — or was filtered out of the loop above by not
        // being in `next` at all — must not carry a stale episode into the next one. Snapshotted
        // into an array first, for the same mutate-while-iterating reason `waitingIDs` above is:
        // `stuckPromptEpisodes.keys` is a live view over the same dictionary this loop writes.
        let staleEpisodeIDs = stuckPromptEpisodes.keys.filter { next[$0]?.activity != .waiting }
        for id in staleEpisodeIDs {
            stuckPromptEpisodes[id] = nil
        }
        return (calls, codes, agents, offers)
    }

    /// The dialog a claude tab's **screen** shows, for the dialogs its transcript never holds —
    /// see `ScreenPromptReader`. Asked only of a tab whose transcript derivation has already
    /// failed for longer than the debounce (`derivedOpenPromptCalls`), and only for claude.
    ///
    /// **Does not wake a sleeping tab**, which `injector(for:)` would: this runs on every
    /// registry tick for as long as a dialog stays unnameable, and a poll that rebuilt a
    /// frozen surface would undo smart sleep by merely looking. A tab with no live surface has
    /// no screen to read, so it is no card, which is "Waiting for you" as before. The read is
    /// served from `TextInjecting.readViewport()`'s 500 ms cache, so a 2 Hz tick is at most one
    /// real read a tick, and only while a tab is blocked on something it cannot name.
    func screenPrompt(for id: UUID) -> OpenPrompt? {
        guard let at = locate(id), repos[at.repo].sessions[at.session].agent == .claude,
              moving[id] == nil,
              let viewport = (injectorOverride ?? surfaces[id])?.readViewport()
        else { return nil }
        return ScreenPromptReader.read(inViewport: viewport)
    }

    /// Whether a claude tab shows one of claude's own setup questions (`ScreenPromptReader.showsSetup`). For
    /// a tab with no status yet. Same rules as `screenPrompt(for:)`.
    func showsSetupScreen(for id: UUID) -> Bool {
        guard let at = locate(id), repos[at.repo].sessions[at.session].agent == .claude, moving[id] == nil,
              let viewport = (injectorOverride ?? surfaces[id])?.readViewport() else { return false }
        return ScreenPromptReader.showsSetup(inViewport: viewport)
    }

    /// A folder-trust screen, when that is what a tab is showing — read with its own agent's
    /// grammar (`AgentAdapter.trustScreen`; claude's and grok's). Same rules as
    /// `screenPrompt(for:)`: never a sleeping or rolling-over tab, and served from the viewport
    /// cache.
    func trustScreen(for id: UUID) -> ScreenPromptReader.WorkspaceTrust? {
        guard let at = locate(id),
              let reader = repos[at.repo].sessions[at.session].agent.trustScreen,
              moving[id] == nil,
              let viewport = (injectorOverride ?? surfaces[id])?.readViewport()
        else { return nil }
        return reader.read(inViewport: viewport)
    }

    /// Claude tabs the last registry tick found with no row and a folder-trust screen up — the
    /// tabs whose `waiting` came from the screen rather than from claude, and the only ones the
    /// trust card and the automatic answer are asked about.
    private var trustScreenTabs: Set<UUID> = []

    /// The same, for agents with **no status registry** (grok): tabs whose `waiting` this store
    /// put there from a trust screen, because nothing else reports for an agent that has not
    /// created its session yet. Kept apart from `trustScreenTabs`, which `applyRegistry` rebuilds
    /// from claude's rows on every tick, and which alone the automatic carry-over answer
    /// (`answerTrustScreensTrustedElsewhere`, a claude-account feature) walks.
    private var registrylessTrustTabs: Set<UUID> = []

    /// Gives a registry-less agent's tab on its folder-trust screen the status claude's registry
    /// tick gives its own: `waiting`, for "folder trust". Run from `maintenanceTick`, which
    /// every fleet has, since grok has no registry tick of its own.
    ///
    /// **Only a tab that is idle or has no status yet is read**, plus the tabs this put there:
    /// a grok tab mid-turn, or waiting on a permission card its runtime reported, never has its
    /// screen read for this, so the poll costs nothing while a session runs. When the screen is
    /// gone the status goes back to `idle`; from there grok's own events (`GrokRuntime`) take
    /// over, as they did before.
    private func refreshRegistrylessTrustScreens() {
        var next = statuses
        var tabs: Set<UUID> = []
        for session in repos.flatMap(\.sessions)
        where !session.agent.hasStatusRegistry && session.agent.trustScreen != nil {
            let id = session.id
            let ours = registrylessTrustTabs.contains(id)
            guard ours || statuses[id] == nil || statuses[id]?.activity == .idle else { continue }
            if trustScreen(for: id) != nil {
                next[id] = SessionStatus(activity: .waiting, waitingFor: "folder trust")
                tabs.insert(id)
            } else if ours {
                next[id] = SessionStatus.tree(agent: .idle, waitingFor: nil, subagentCount: subagentCounts[id] ?? 0)
            }
        }
        guard tabs != registrylessTrustTabs || next != statuses else { return }
        registrylessTrustTabs = tabs
        commitStatuses(next, backgroundWork: backgroundWorkSessions)
    }

    /// One trust screen as the automatic answer sees it.
    private struct TrustScreenSighting {
        var call: String
        var since: Date
        /// Whether another account's trust covers this folder (`ClaudeFolderTrust.carries`); nil until
        /// looked up, which happens once per screen rather than every tick it stays up.
        var trustedElsewhere: Bool?
        var attempts = 0
        var lastAttempt: Date?
    }

    /// Trust screens on screen now, by tab.
    private var trustScreenSightings: [UUID: TrustScreenSighting] = [:]

    /// How long a trust screen must have been up before it is answered automatically. Against a
    /// real claude 2.1.310 in a pty, a Return sent the moment the rows were drawn was dropped —
    /// the screen stayed exactly as it was — while the same keys two seconds later took.
    static let trustScreenSettle: TimeInterval = 1.5
    /// How far apart, and how many, automatic attempts at one screen. **More than one because one
    /// was measured to fail:** on the first release, a tab reattached at relaunch was answered
    /// five seconds later and its arrow had not shown on the re-read, so the landing check
    /// refused the Return and the screen sat there. A retry is safe for the reason the first
    /// try is: each starts from the cursor it reads at that moment, so an arrow that landed late
    /// is not added to, and each ends on the same read-back before any Return.
    static let trustScreenRetryInterval: TimeInterval = 3
    static let trustScreenMaxAttempts = 3

    /// Answers a tab's folder-trust screen with yes when another claude account already trusts
    /// **exactly** that folder, or, for a lane's worktree, the project itself (`ClaudeFolderTrust`).
    /// claude then records the trust under this account itself. Runs after `commitStatuses`, because
    /// `answerScreenPrompt` refuses a tab that is not `waiting`.
    private func answerTrustScreensTrustedElsewhere() {
        let stamp = now()
        var seen: Set<UUID> = []
        for id in trustScreenTabs where statuses[id]?.activity == .waiting {
            guard let trust = trustScreen(for: id), let session = session(for: id) else { continue }
            seen.insert(id)
            let call = trust.prompt.callID
            if trustScreenSightings[id]?.call != call {
                trustScreenSightings[id] = TrustScreenSighting(call: call, since: stamp)
            }
            guard var sighting = trustScreenSightings[id],
                  stamp.timeIntervalSince(sighting.since) >= Self.trustScreenSettle,
                  sighting.attempts < Self.trustScreenMaxAttempts,
                  sighting.lastAttempt.map({ stamp.timeIntervalSince($0) >= Self.trustScreenRetryInterval }) ?? true
            else { continue }
            if sighting.trustedElsewhere == nil {
                let homes = preferences?.preferences.accounts(for: .claude).map(\.home)
                    ?? [AgentID.claude.builtInHome]
                sighting.trustedElsewhere = ClaudeFolderTrust.carries(
                    to: trust.folder, scope: trust.scope, lane: session.lane, project: session.workingDirectory, homes: homes)
            }
            guard sighting.trustedElsewhere == true else {
                trustScreenSightings[id] = sighting
                continue
            }
            sighting.attempts += 1
            sighting.lastAttempt = stamp
            trustScreenSightings[id] = sighting
            let outcome = answerScreenPrompt(
                call, with: .option(index: trust.acceptRow, label: trust.rows[trust.acceptRow]),
                in: id, token: UUID()
            )
            Self.folderTrustLogger.notice("folder trust carried from another account, attempt \(sighting.attempts, privacy: .public): \(String(describing: outcome), privacy: .public)")
        }
        trustScreenSightings = trustScreenSightings.filter { seen.contains($0.key) }
    }

    static let folderTrustLogger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.flightdeck.FlightDeck",
        category: "folder-trust"
    )

    /// One tab's identity as it goes on the wire. Never `.unreported` — this build always
    /// looks, so nothing found is this Mac asserting there is nothing to answer, which is the
    /// assertion that retires a phone's card. Same rule `FleetProjection` states.
    private func openPromptIdentity(of id: UUID) -> OpenPromptIdentity {
        openPromptCalls[id].map(OpenPromptIdentity.call) ?? .noPrompt
    }

    /// Click-to-activate. The window ordering is the AppDelegate's job; this only moves
    /// the selection.
    private func observeActivationRequests() {
        guard activationObserver == nil else { return }
        activationObserver = NotificationCenter.default.addObserver(
            forName: .flightDeckActivateSession, object: nil, queue: .main
        ) { [weak self] note in
            guard let raw = note.userInfo?["sessionID"] else { return }
            let id = (raw as? UUID) ?? (raw as? String).flatMap(UUID.init(uuidString:))
            guard let id else { return }
            MainActor.assumeIsolated { self?.openAlert(id) }
        }
    }

    /// What a click on a notification opens: its tab, or, for a landing, which has none, its intake.
    func openAlert(_ id: UUID) {
        if session(for: id) == nil, let landing = flightControlGraph?.landings?.service.intake(ofAlert: id),
           let repo = indexOfRepo(for: URL(fileURLWithPath: landing.project, isDirectory: true)) {
            return openIntake(landing.intake, inProject: repos[repo].id)
        }
        selectSession(id)
    }

    /// Returning to the app marks the tab you return *to* as read.
    ///
    /// Distinct from `observeActivationRequests`, which handles an explicit click on a
    /// notification. This covers the ordinary case: a session finished while you were in
    /// another app, you ⌘-tab back, and the tab you are already looking at should not keep
    /// telling you there is something new in it.
    private func observeAppActivation() {
        guard appActivationObserver == nil else { return }
        appActivationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let id = self.selectedSessionID else { return }
                self.setUnread(id, false)
                self.pluginReload.activated()
            }
        }
    }

    /// The shell exited (or a `close_surface` binding fired), so retire the tab it belonged to.
    ///
    /// libghostty posts this through `GhosttyApp.closeSurface`. Without it the row stayed in
    /// the sidebar pointing at a dead terminal — the surface would render its final frame
    /// forever and never accept input again.
    ///
    /// The notification's object is the `SurfaceView`, so the session is found by identity
    /// rather than by an id libghostty does not know about.
    private func observeSurfaceClose() {
        guard closeObserver == nil else { return }
        closeObserver = NotificationCenter.default.addObserver(
            forName: Ghostty.Notification.ghosttyCloseSurface, object: nil, queue: .main
        ) { [weak self] note in
            guard let view = note.object as? Ghostty.SurfaceView else { return }
            MainActor.assumeIsolated {
                guard let self,
                      let id = self.surfaces.first(where: { $0.value === view })?.key
                else { return }
                self.closeSession(id)
            }
        }
    }

    /// Stored per tab, and told to the fleet. A node appearing or finishing moves no status
    /// field, so without its own emission a connected phone would hold yesterday's tree until
    /// some unrelated tick happened to carry it. Skipped when there is no status yet, like
    /// `applySubagentCount`: the first `commitStatuses` emission carries the tree then.
    ///
    /// **Emitted only when the WIRE form moves.** `SubagentNode.modified` is part of tree
    /// equality, so every append to a live agent's file is a "new" tree; emitting on that sent
    /// a byte-identical `activityChanged` to every phone, and took a replay-ring slot, on each
    /// write. The latest tree is still stored: the Mac's popover reads it directly.
    func applySubagents(_ id: UUID, _ tree: SubagentTree) {
        guard subagentTrees[id] != tree else { return }
        let before = wireSubagents(of: id)
        subagentTrees[id] = tree
        guard let status = statuses[id], wireSubagents(of: id) != before else { return }
        emit(.activityChanged(
            id: id, activity: status.activity.rawValue,
            waitingFor: status.waitingFor, subagentCount: status.subagentCount,
            hasBackgroundWork: backgroundWorkSessions.contains(id),
            openPromptCall: openPromptIdentity(of: id),
            answerless: status.answerless,
            subagents: wireSubagents(of: id),
            openPromptAgent: openPromptAgents[id],
            openPrompt: openPromptOffers[id].map(WireOpenPrompt.init)
        ))
    }

    /// Applied from a transcript watcher. Stored even when the registry has not yet
    /// reported this session, so the next `applyRegistry` picks it up.
    func applySubagentCount(_ id: UUID, _ count: Int) {
        guard subagentCounts[id] != count else { return }
        subagentCounts[id] = count
        guard var status = statuses[id] else { return }
        // The count is part of the session's activity (see `SessionStatus.tree`), so a change
        // that flips it is a real transition: routed through `commitStatuses`, where unread,
        // notifications and the fleet event are decided — the last subagent finishing under an
        // idle agent IS the session finishing. Waiting for the next registry tick instead
        // would hold the sidebar wrong for up to a poll.
        let tree = SessionStatus.tree(
            agent: status.agentActivity, waitingFor: status.waitingFor, subagentCount: count
        )
        if tree.activity != status.activity {
            var next = statuses
            next[id] = tree
            commitStatuses(next, backgroundWork: backgroundWorkSessions)
            return
        }
        status.subagentCount = count
        statuses[id] = status
        emit(.activityChanged(
            id: id, activity: status.activity.rawValue,
            waitingFor: status.waitingFor, subagentCount: status.subagentCount,
            hasBackgroundWork: backgroundWorkSessions.contains(id),
            // Carried, not re-derived: a sub-agent count arriving is not news about a dialog,
            // and reading a transcript to say so would put a tail read on the watcher's path.
            // Omitting it is not an option either — the fold overwrites unconditionally, so an
            // event without it would replace a live call id with `.unreported` and drop this
            // Mac's assertion on the floor.
            openPromptCall: openPromptIdentity(of: id),
            // Carried for the same reason: a sub-agent count is not news about whether a dialog
            // is nameable, so `status.answerless` — already current, `commitStatuses` is the
            // only writer of it — rides along unchanged.
            answerless: status.answerless,
            subagents: wireSubagents(of: id),
            openPromptAgent: openPromptAgents[id],
            openPrompt: openPromptOffers[id].map(WireOpenPrompt.init)
        ))
    }

    /// A tab's subagents as they go on the wire right now, or nil for an agent this build does
    /// not model them for. Shared by every `activityChanged` emission because the fold
    /// overwrites `subagents` unconditionally: one emission that left it out would replace a
    /// phone's tree with nil.
    private func wireSubagents(of id: UUID) -> [WireSubagent]? {
        guard let session = session(for: id),
              let tree = FleetProjection.subagentModel(
                  of: session, trees: subagentTrees, status: statuses[id])
        else { return nil }
        return FleetProjection.wire(
            tree, blocked: openPromptAgents[id], call: openPromptCalls[id])
    }

    /// `reattaching: false` only asks whether the tab has a surface at all, as `submitPrompt`
    /// does before it queues: a detached surface is a reason to wait, not to refuse.
    private func injector(for id: UUID, reattaching: Bool = true) -> TextInjecting? {
        wakeIfAsleep(id)   // rebuilds the surface (+ SIGCONT) if this session was asleep
        // Mid-rollover the agent on screen (if any) is the one being replaced: anything typed
        // now would land in a process about to be killed. nil defers every caller to a later
        // tick, which finds the resumed agent.
        guard moving[id] == nil else { return nil }
        // A surface with no client behind it shows a frozen screen and swallows what is typed.
        // nil defers every caller until the rebuilt one has attached.
        if reattaching, reattachIfDetached(id) { return nil }
        return injectorOverride ?? surfaces[id]
    }

    /// How long a surface is given to attach to its daemon before a missing client means it
    /// is detached. A new surface's client connects within milliseconds; this is slack.
    static let detachedSurfaceGrace: TimeInterval = 5

    /// When each tab's current surface was built (or a build was tried). See
    /// `reattachIfDetached`.
    private var surfaceBuiltAt: [UUID: Date] = [:]

    /// Tabs whose surface `reattachIfDetached` rebuilt and whose daemon has not yet shown a
    /// client attached again.
    private var reattachingSurfaces: Set<UUID> = []

    /// Rebuilds the surface of a tab whose daemon is live but has no client attached, and says
    /// whether the tab's surface is detached (true: nothing should be typed into it now).
    ///
    /// **Why (2026-12-12).** At 10:09:01 every fd-abduco attach client on the Mac died at once.
    /// The daemons and their agents kept running and libghostty closed none of the surfaces, so
    /// every tab stayed open on a terminal with nothing behind it: its screen frozen on its last
    /// frame, everything typed into it lost. A phone prompt to such a tab was read against the
    /// frozen screen, refused on every tick for `phonePromptWindow`, and reported
    /// `neverDelivered`. Nothing on Flight Deck's side noticed; only the daemon knew, and it
    /// says so on its socket (`DaemonControlling.hasAttachedClient`).
    ///
    /// The rebuild is the one the sleep controller's wake does: a new attach surface, whose
    /// daemon replays the screen. Asked only after `detachedSurfaceGrace` from the surface's
    /// build, so a surface still connecting is never mistaken for a detached one, and so a
    /// rebuild that does not attach is retried once per grace rather than on every tick.
    private func reattachIfDetached(_ id: UUID) -> Bool {
        guard surfaces[id] != nil || injectorOverride != nil else { return false }
        // The socket first: `isLive` connects, and its own connection marks a client attached.
        guard daemonControl.hasAttachedClient(id) == false, daemonControl.isLive(id) else {
            reattachingSurfaces.remove(id)
            return false
        }
        let t = now()
        if let built = surfaceBuiltAt[id], t.timeIntervalSince(built) < Self.detachedSurfaceGrace {
            return reattachingSurfaces.contains(id)
        }
        // A terminal needs a drawable, and one built without it is inert. Without one, wait:
        // the old surface is no better to type into.
        guard ensureTerminalCreatable() else { return true }
        Self.surfaceLogger.notice("tab \(id.uuidString, privacy: .public) has no client attached to its live daemon; rebuilding its surface")
        surfaces[id] = nil
        _ = processRegistry.forget(id)
        reattachingSurfaces.insert(id)
        if makeAttachSurface(id: id) != nil {
            report(terminalSize, to: id)
            provider?.tick()
        }
        surfaceBuiltAt[id] = t
        return true
    }

    private static let surfaceLogger = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "surface")

    /// Escape into a tab whose agent is mid-turn: both claude's and codex's TUIs stop the turn on
    /// it. Flight Control's hand-off deadline uses it (L3-U §5.1).
    ///
    /// Refuses an idle tab — a stray Escape there clears the user's draft — and a tab sitting in
    /// a dialog unless the caller says so, because Escape there is a *denial*, which restarts a
    /// turn rather than ending one. Retiring an agent (`retireAgent`) is the one caller that
    /// wants the denial.
    @discardableResult
    func interruptTurn(_ id: UUID, includingDialog: Bool = false) -> Bool {
        // `.busy` is read from `agentActivity` (what the agent itself reported), not `activity`:
        // `activity` is lifted to busy while a background subagent runs, and an agent idle at
        // its composer would take the Escape, losing the user's draft for nothing (ruling M3).
        guard let status = statuses[id],
              status.agentActivity == .busy || (includingDialog && status.activity == .waiting),
              let injector = injector(for: id) else { return false }
        sendInterruptKey(id, to: injector)
        return true
    }

    /// `FleetCommand.interruptSession`: stop the turn a tab's agent is running, for the CLI and a
    /// phone. Returns the wire code of a refusal, or nil when the stop was sent.
    ///
    /// The same guard as `interruptTurn`, with each refusal named: an idle tab would lose its
    /// draft to the key, and a waiting tab's key is a denial, which `prompt.answer` and
    /// `prompt.abort` already say with a call in hand. An agent with an API stop (opencode)
    /// takes that instead of the key.
    func interruptSession(_ id: UUID) -> String? {
        guard let session = session(for: id) else { return "unknown_session" }
        guard let status = statuses[id] else { return "not_busy" }
        if status.activity == .waiting { return "waiting" }
        guard status.agentActivity == .busy else { return "not_busy" }
        if let responder = session.agent.promptResponder, let target = agentTarget(for: id),
           responder.interruptTurn(for: target) {
            return nil
        }
        guard let injector = injector(for: id) else { return "unreadable_screen" }
        sendInterruptKey(id, to: injector)
        return nil
    }

    /// The agent's own stop key: Escape for claude and codex, Ctrl+C for grok, whose Escape
    /// neither cancels a turn nor answers a card (`GrokAdapter.interruptKey`).
    private func sendInterruptKey(_ id: UUID, to injector: TextInjecting) {
        switch session(for: id)?.agent.interruptKey ?? .escape {
        case .escape: injector.sendEscape()
        case .controlC: injector.sendControlKey("c")
        }
    }

    func surface(for id: UUID) -> Ghostty.SurfaceView? { surfaces[id] }

    func tick() { provider?.tick() }

    /// libghostty's configured default terminal font size, in points. `FontSizeCommands`
    /// resolves against this rather than reaching for `GhosttyApp.shared` directly, so it
    /// stays testable against a stub provider. No provider at all falls back to 12, matching
    /// `GhosttyApp.defaultFontSize`'s own initializer default.
    var defaultFontSize: Float { provider?.defaultFontSize ?? 12 }

    // MARK: - Helpers

    /// The tab's `claude` switched conversations in place (an in-session `/resume`).
    ///
    /// Step order is load-bearing at the end: the title is resolved *before* the new
    /// watcher starts. A resumed conversation's transcript exists by the time we point a
    /// watcher at it, and `TranscriptWatcher` starts tailing an already-existing file from
    /// its current end, so it will not replay history — but if it were started first, an
    /// old rename record could still land before the resolved title and overwrite it.
    private func repin(
        _ tabID: UUID, to conversationID: UUID, transcriptDirectory: String
    ) {
        guard let at = locate(tabID) else { return }
        let left = repos[at.repo].sessions[at.session]
        let leftTranscript = adapter(for: instance(for: left)).binding(for: left).transcriptURL

        // Refers to a prompt in a conversation this tab has left.
        notifier?.withdraw(sessionID: tabID)

        repos[at.repo].sessions[at.session].pinnedConversationID = conversationID
        // Stored, not just used below: a resumed conversation carries its own directory, and
        // the next tick compares the row's cwd against this field to decide whether anything
        // moved. Leaving it at the pre-resume value would make that comparison fire a
        // pointless retarget on every subsequent tick.
        repos[at.repo].sessions[at.session].transcriptDirectory = transcriptDirectory

        // The old conversation's outstanding Agent ids can never be answered in the new
        // transcript, so the count would otherwise stick at its last value forever.
        // Only the backing count is reset, not `statuses`: the sole caller is
        // `applyRegistry`, which rebuilds `statuses` from these counts immediately after
        // and diffs the result against the pre-call snapshot to decide notifications.
        // Editing `statuses` here would corrupt that "before" picture.
        subagentCounts[tabID] = 0
        // Through `applySubagents`, not a bare removal: a tree of finished agents leaves the
        // count at 0 already, so no later status tick would tell a phone the tree is gone.
        applySubagents(tabID, .empty)

        // The conversation this tab left ended with a `SessionEnd` (reason `clear`/`resume`)
        // that folded the tab to `.absent` — but the process is the same one, still up. The new
        // conversation's `SessionStart` was logged before this repin, so it reached no tab and
        // the watcher now remembers it as `.live`: every later event for it compares equal and
        // is never emitted. Without this reset the tab refuses every phone prompt and rename for
        // the life of the process (2026-10-31). Back to `.unknown` — the screen grammar — until
        // the new conversation's next hook event reports `.live` as news.
        resetComposerReadiness(for: tabID, conversation: conversationID)

        stopWatching(tabID)

        // Derived from the session as just mutated above, so the directory is the registry
        // row's — a resumed conversation carries its own project path, and the row is
        // authoritative about where `claude` is actually writing.
        guard let updated = session(for: tabID) else { return }
        guard let url = adapter(for: instance(for: updated)).binding(for: updated).transcriptURL else {
            // An agent with no transcript to read has no title to resolve from one; it
            // reports titles through its runtime instead.
            startWatching(tabID: tabID)
            persist()
            return
        }
        titleResolver(updated.agent, url) { [weak self] title in
            // Two things can happen during a read that is a whole-file load: the tab can
            // close, and the tab can be repinned again (a second resume, or a fork).
            // `pinnedConversationID(of:)` covers both — it is nil for a closed tab, whose
            // completion would otherwise resurrect a `TranscriptWatcher` nothing will ever
            // stop again, and it differs for a re-repinned one, whose completion would
            // otherwise apply a superseded title and hand the tab a watcher tailing the
            // conversation it has already left. It is also what makes `startWatching`'s
            // unconditional `watchers[tabID] =` safe by construction.
            guard let self, self.pinnedConversationID(of: tabID) == conversationID else {
                return
            }
            // "Copy to … and continue" in claude's account dialog (`ClaudeSessionOwner`) names the
            // copy "<name> (Branch)". It is the same conversation moved, not a branch the user
            // asked for, so the tab keeps its name — and claude is told it, because claude
            // repeats its own name in the transcript and the watcher would take it up later. By
            // the suffix, not "<name> (Branch)" whole: claude shortens a long name before it.
            if updated.agent == .claude, let leftTranscript,
               let from = ClaudeSessionOwner.ofTranscript(leftTranscript),
               let to = ClaudeSessionOwner.ofTranscript(url), from != to,
               let name = self.session(for: tabID)?.title,
               title?.range(of: #" \(Branch( \d+)?\)$"#, options: .regularExpression) != nil {
                self.injectPendingRename(tabID, name)
            } else if let title {
                self.applyExternalTitle(tabID, title)
            }
            // Only when nothing has re-watched this tab in the meantime. `repin` cleared the
            // entry, so a watcher being present means a `retarget` landed during the read
            // and already pointed one at the tab's *newer* directory; `url` was built from
            // the pre-retarget one. A project move cannot be the cause: `moveSession` stopped
            // touching watchers when the transcript path stopped depending on the project.
            if self.attachments[tabID] == nil {
                self.startWatching(tabID: tabID)
            }
        }

        persist()
    }

    /// The tab's `claude` changed directory without changing conversation — a plain `cd`, or
    /// the case this exists for: `EnterWorktree` moving it into
    /// `<project>/.claude/worktrees/<name>`.
    ///
    /// Only the transcript follows. The project the tab is filed under deliberately does not
    /// change, because a worktree is not another project — see `applyRegistry`. The watcher
    /// must follow, though: `claude` names the transcript's directory after its live cwd, so
    /// the old watcher is now tailing a file nothing will ever append to, and the tab would
    /// stop receiving renames and sub-agent counts with nothing to show for it.
    ///
    /// Unlike `repin` there is no title read to defer to: the conversation is the same one,
    /// so its title is already correct and only the path it is written at has moved. The
    /// sub-agent count *is* reset like a repin's, though — see below.
    private func retarget(_ tabID: UUID, to directory: String) {
        guard let at = locate(tabID) else { return }
        repos[at.repo].sessions[at.session].transcriptDirectory = directory

        // Same reasoning as `repin`, and for the same reason it is only the backing count:
        // the new watcher starts with an empty `outstandingAgents`, so an `agentFinished` or
        // task notification for an id the old one was tracking is a no-op and `countChanged`
        // never fires. The badge would sit at its pre-retarget value until the new watcher
        // happens to count something itself, which may be never.
        subagentCounts[tabID] = 0
        // Through `applySubagents`, not a bare removal: a tree of finished agents leaves the
        // count at 0 already, so no later status tick would tell a phone the tree is gone.
        applySubagents(tabID, .empty)

        stopWatching(tabID)
        startWatching(tabID: tabID)
        persist()
    }

    /// Files a session under a different project, creating that project if it is new.
    ///
    /// This does not prune a source project it empties, matching `closeSession`: a
    /// project's lifetime is explicit, and an empty project is a legitimate sidebar state
    /// that now survives a relaunch too, via `SessionSnapshot.projects`.
    ///
    /// The tab id does not change, so `selectedSessionID` needs no fixing up and SwiftUI
    /// animates the same row moving within the sidebar's one flat `ForEach` rather than
    /// recreating it — there are no `Section`s in the sidebar to move between.
    ///
    /// The watcher is deliberately left alone. It used to be restarted here, because
    /// `workingDirectory` was also the input to `ClaudeSession.transcriptURL` — since the
    /// split it is not, `transcriptDirectory` is, and that field is untouched by a move. A
    /// tab moved into another project keeps tailing the transcript `claude` is actually
    /// writing; only `retarget` and `repin` may repoint a watcher now.
    func moveSession(_ id: UUID, toProjectAt url: URL) {
        guard let at = locate(id) else { return }
        let target = url.standardizedFileURL
        guard Self.comparablePath(repos[at.repo].url.path)
                != Self.comparablePath(target.path) else { return }

        // Resolved before the removal below, and its `projectAdded` emitted immediately —
        // not because the index would go stale otherwise (removing a *session* never removes
        // a repo, so `at.repo` stays valid either way), but because the removal and the
        // append are one logical move with no event of their own until `sessionMoved` below.
        // Letting `projectAdded` land between them would emit it against a store that has
        // already lost the session from its source project, one event ahead of where the
        // folded mirror is — exactly the momentary mismatch the drift check exists to catch.
        let destination: Int
        if let existing = indexOfRepo(for: target) {
            destination = existing
        } else {
            repos.append(Repo(url: target))
            destination = repos.count - 1
            emit(.projectAdded(
                FleetProjection.project(
                    repos[destination], statuses: statuses, unread: unreadIdle,
                    backgroundWork: backgroundWorkSessions,
                    openPromptCalls: openPromptCalls, apiErrors: apiErrors,
                    planGates: planGates,
                    subagentTrees: subagentTrees, openPromptAgents: openPromptAgents,
                    openPromptOffers: openPromptOffers
                ),
                at: destination
            ))
        }

        var session = repos[at.repo].sessions.remove(at: at.session)
        // Stored as reported, not as compared: normalization is for deciding *whether* to
        // move. `transcriptDirectory` is not touched — where `claude` writes has nothing to
        // do with which project the user files this tab under.
        session.workingDirectory = target.path
        repos[destination].sessions.append(session)
        emit(.sessionMoved(
            id: id, project: repos[destination].id,
            at: repos[destination].sessions.count - 1
        ))
        // Same reasoning as `newSession`: a session landing in a collapsed destination must
        // make that destination visible, or the move is invisible in the sidebar.
        if repos[destination].isCollapsed {
            repos[destination].isCollapsed = false
            emit(.projectCollapsed(id: repos[destination].id, isCollapsed: false))
        }

        if selectedSessionID == id { lastActiveProjectURL = target }
        persist()
    }

    /// Points a tab's agent runtime at whatever conversation the tab currently follows.
    ///
    /// Takes only the tab id, deliberately: the conversation and the directory it is written
    /// in both live on the session, and every caller here mutates the session first and then
    /// re-derives. Passing them separately is how a caller ends up watching a conversation
    /// the tab has already left.
    private func startWatching(tabID: UUID) {
        guard let session = session(for: tabID) else { return }
        let instance = instance(for: session)
        let binding = adapter(for: instance).binding(for: session)
        // Alongside the runtime, because it is the other half of observing this tab: the
        // runtime tails its transcript, and its account's registry is where the status glyph
        // comes from. A no-op for every account that already has one, and for codex, whose
        // tabs have no registry behind them at all.
        // `hasStatusRegistry` rather than `== .claude`: the property is the adapter's own
        // answer and codex's is false, so a third agent with a registry starts being watched
        // by declaring it rather than by someone remembering to widen a comparison here.
        if instance.agent.hasStatusRegistry { startStatusWatching(account: instance.account) }
        // The token is the routing identity: the closure below names its tab directly, so
        // nothing scans `attachments` to decide who an event belongs to. Two tabs following
        // one conversation are two subscribers on one source inside the runtime, which is
        // where that multiplexing now lives.
        let token = runtime(for: instance).attach(binding, for: tabID) { [weak self] event in
            self?.apply(event, to: tabID)
        }
        attachments[tabID] = TabAttachment(instance: instance, binding: binding, token: token)

        // **An agent with no registry has no resting state unless one is seeded here, and
        // without it the tab reads as "no agent running" forever.**
        //
        // A claude tab gets its activity from the status registry, which reports whether the
        // agent is there at all. Codex has none — `hasStatusRegistry` is false — so its only
        // source of activity is `CodexRolloutWatcher`, which speaks exclusively in TURN
        // BOUNDARIES: `task_started` -> busy, `task_complete` -> idle. A codex tab that has
        // never taken a turn therefore never produces a single activity event, and
        // `statuses[tabID]` stays nil for the life of the tab.
        //
        // That nil is not cosmetic. `submitPrompt` refuses a statusless tab with
        // `notRunning`, and the phone renders it as "There's no agent running in this tab
        // right now" — on a tab where `codex resume` is sitting at its composer, ready. It is
        // why typing into codex from the phone stayed broken after the channel existed.
        //
        // `.idle` is the honest claim: attachment happens only once the thread is bound and
        // the tab has been told to run `codex resume`, so there IS an agent and it is not
        // mid-turn. Anything the agent actually does overwrites this within milliseconds —
        // the first `task_started` makes it busy — so this only ever describes the gap
        // before the first turn, which is exactly the gap that was unrepresentable.
        //
        // Seeded only for agents with no registry: a claude tab must keep getting this from
        // the registry, whose absence genuinely means the agent is gone.
        if !instance.agent.hasStatusRegistry, statuses[tabID] == nil {
            applyActivity(.idle, to: tabID)
        }
    }

    /// Drops a tab's subscription. The runtime tears its source down when the last
    /// subscriber leaves, so the store no longer has to ask whether anyone else is following.
    private func stopWatching(_ tabID: UUID) {
        guard let attachment = attachments.removeValue(forKey: tabID) else { return }
        runtime(for: attachment.instance).detach(attachment.token)
    }

    /// One place where an agent's report becomes tab state, whichever agent reported it.
    ///
    /// Internal rather than private so the fleet-emission and projection suites can deliver an
    /// `AgentEvent` without standing up a runtime and a live transcript — the same seam
    /// `applyRegistry` is for the status path.
    func apply(_ event: AgentEvent, to tabID: UUID) {
        switch event {
        case .title(let title): applyExternalTitle(tabID, title)
        case .activity(let activity): applyActivity(activity, to: tabID)
        case .subagentCount(let count): applySubagentCount(tabID, count)
        case .subagents(let tree): applySubagents(tabID, tree)
        case .turnEnded: applyTurnEnded(to: tabID)
        case .turnAborted:
            applyTurnAborted(to: tabID)
            guideGate?.turnAborted(tabID)
        case .loginRestored: resumeTabsStoppedOnLogin(after: tabID)
        case .outputSignals(let signals):
            // First: it does nothing for any other tab, and the Integrator's need not be one that the rest is for.
            flightControlGraph?.landings?.integrator.heard(signals, from: tabID)
            // Contested detection (L3-S §7). Only flywheel tabs count: building the service adds a
            // permanent WatchClock subscriber, which a stray `BLOCKED:` line in an ordinary tab
            // must never cause. A flywheel tab builds it, because the Observe enrichment reads
            // signals for any agent in the project, swarm or not.
            guard session(for: tabID)?.flywheelIdentity != nil else { break }
            swarmService.recordSignals(signals, session: tabID)
        // Persisted only when it actually changed. The watcher already suppresses an unchanged
        // report (`TranscriptWatcher.lastAPIError`), so this guard is the second line: it also
        // covers a restore-seeded error re-reported identically by the first live scan, which
        // would otherwise rewrite sessions.json for no change.
        case .apiError(let error):
            // A turn that completed with no error is the one piece of evidence that the outage
            // is over, so it is what lifts an earlier interrupt's refusal — placed above the
            // equality guard below, which returns early when there was nothing standing.
            if error == nil { retryInterrupted.remove(tabID) }
            // Compared against the stored error with its retry state removed, because the
            // retry state is the store's and an agent's report never carries one. Without
            // that removal a re-report of the SAME failure would look like news — `armed`
            // draws a fresh `nextRetryAt` every time it runs — and would reset the ladder to
            // rung 1 and rewrite sessions.json — the restore-seeded case the comment above
            // names, now with a worse consequence than a needless save. Re-arming is
            // `flushRetryBackoff`'s job, not a re-report's.
            var stored = apiErrors[tabID]
            stored?.retryAttempt = nil
            stored?.nextRetryAt = nil
            guard error != stored else { return }
            // Armed before the write, never after — see `armed`.
            if setAPIError(tabID, armed(error, for: tabID)) { persist() }
        // In-memory only — see `composerReadinessByTab`'s doc comment. No `persist()` call
        // here, deliberately: this is the one case in this switch that must never reach
        // `sessions.json`.
        case .lifecycle(let readiness):
            composerReadinessByTab[tabID] = readiness
            // An agent with no status registry (grok) has no row to lose when it exits, so its
            // last report would read idle at a bare shell for good. `.absent` is its exit:
            // the status goes, as a claude tab's does when its registry row does.
            if readiness == .absent, statuses[tabID] != nil,
               session(for: tabID)?.agent.hasStatusRegistry == false {
                var next = statuses
                next.removeValue(forKey: tabID)
                commitStatuses(next, backgroundWork: backgroundWorkSessions)
            }
        case .rebound(let binding):
            repinRebound(tabID, to: binding)
        }
    }

    /// The tab's agent named its conversation after launch (`AgentEvent.rebound`). Pins the tab
    /// to it, keeps the transcript path the agent reported, and re-attaches the runtime, whose
    /// attachment names the conversation the tab has just left. `repinCodex`'s shape without
    /// codex's ever-pinned bookkeeping, which only codex's pin reconciler reads.
    private func repinRebound(_ tabID: UUID, to binding: AgentBinding) {
        guard let at = locate(tabID),
              repos[at.repo].sessions[at.session].pinnedConversationID != binding.conversationID
        else { return }
        repos[at.repo].sessions[at.session].pinnedConversationID = binding.conversationID
        repos[at.repo].sessions[at.session].transcriptPath = binding.transcriptURL?.path
        stopWatching(tabID)
        startWatching(tabID: tabID)
        persist()
    }

    /// An agent reported what it is doing.
    ///
    /// Routed through `commitStatuses` rather than written into `statuses`, which is the
    /// whole point of this method existing: that is where the diff lives, and every unread
    /// mark, notification, superseded resume prompt and save is decided from it. Writing the
    /// map directly would skip all of them *and* corrupt the snapshot the next registry tick
    /// diffs against.
    ///
    /// Claude never arrives here in production — its activity comes off the registry tick,
    /// which already carries it — so this is codex's route in practice. It is not gated on
    /// the agent even so: an agent that reports activity is reporting activity, and a gate
    /// would only mean a second rule to keep in step with the one in `applyRegistry`.
    ///
    /// What keeps claude out is that `ClaudeRuntime.ingest` has no production caller, and it
    /// must stay that way: wiring it to the registry tick would route claude's activity in
    /// here on a *different* row-selection rule — an `.activity` event names a conversation,
    /// not an anchored pid — skipping `ConversationPin.resolve`'s pid-recycling validation and
    /// its newest-wins tiebreak, and blanking `waitingFor` on every tick. Claude's status has
    /// one writer, `applyRegistry`, and this is not it.
    private func applyActivity(_ activity: SessionActivity, to tabID: UUID) {
        guard session(for: tabID) != nil else { return }
        var next = statuses
        next[tabID] = SessionStatus.tree(
            agent: activity,
            // Not carried over from the previous status: `waitingFor` describes *this*
            // report's block, and keeping a stale reason on a tab that has moved on would
            // put the wrong sentence in the sidebar and in the notification body.
            waitingFor: nil,
            subagentCount: subagentCounts[tabID] ?? 0
        )
        commitStatuses(next, backgroundWork: backgroundWorkSessions)
    }

    /// An agent finished a turn.
    ///
    /// Nothing for claude to do: its turn boundary reaches the store as a status transition
    /// to `.idle` on the next registry tick, and `applyRegistry` is what turns that into
    /// unread marks and notifications. Codex has no registry to tick and reports the boundary
    /// outright — and the unread mark is exactly what keys off it, so without this a codex
    /// session silently never marks unread.
    ///
    /// Idempotent with the `.activity(.idle)` that `turn/completed` maps to just ahead of it:
    /// landing idle on an already-idle tab produces no change, so `commitStatuses` returns
    /// without touching anything. That is why this is expressed as "the turn left it idle"
    /// rather than as its own kind of edge.
    private func applyTurnEnded(to tabID: UUID) {
        applyActivity(.idle, to: tabID)
    }

    /// The path a project's settings are kept under: the one it was opened by, when it is open.
    ///
    /// The search index, the agents and the CLI name a project by its resolved path. For a project
    /// opened through a link that is another string, so a conversation resumed from ⌘K missed the
    /// project's login, flags and guided setting, and ran on the global ones.
    private func recordedProject(_ url: URL) -> URL { indexOfRepo(for: url).map { repos[$0].url } ?? url }

    private func indexOfRepo(for url: URL) -> Int? {
        let target = Self.comparablePath(url.path)
        return repos.firstIndex { Self.comparablePath($0.url.path) == target }
    }

    /// The form in which two directory paths are compared for "same project".
    ///
    /// The two sides come from different places: `claude` reports `process.cwd()`, which
    /// `getcwd` has already resolved through symlinks, while Flight Deck stores whatever
    /// the folder picker or a drop handed it — `standardizedFileURL` collapses `.`/`..`
    /// but never follows a symlink. Comparing those raw makes a project reached through a
    /// symlink look like a different project, which files a duplicate repo and leaves an
    /// empty ghost behind on the first registry tick.
    ///
    /// `resolvingSymlinksInPath()` is a no-op for a path that does not exist on disk, so
    /// directories that are only ever named (tests, a project on an unmounted volume)
    /// still compare exactly as written.
    static func comparablePath(_ path: String) -> String {
        URL(fileURLWithPath: path, isDirectory: true)
            .standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// What a tool's command template is expanded against, for the current selection.
    ///
    /// Assembled here rather than in the tools subsystem because this type owns both halves:
    /// `adapter(for:)` resolves the agent, and `repos` knows which project the tab is filed
    /// under. Tools code never holds an adapter.
    ///
    /// Everything agent-shaped goes through `AgentAdapter.location(for:)` — never through
    /// `Session.transcriptDirectory` or `ClaudeSession` — so that claude deriving its
    /// transcript path from the cwd does not become a rule every future agent inherits. See
    /// `ClaudeAdapter`'s doc comment, which keeps `encodedProjectDirName` off the protocol for
    /// the same reason.
    ///
    /// nil when nothing is selected: there is no working directory then, and a tool expanded
    /// against blanks would run somewhere arbitrary. Callers disable themselves instead.
    ///
    /// The account fields come from `account(for:)`, which is nil for both "no accounts
    /// configured" and "this tab's account was deleted" — and both leave `accountName`,
    /// `accountHome` and `accountEnvironment` at their empty defaults rather than refusing to
    /// build a context. A tool is not a session: opening an editor without an account's
    /// variables is better than refusing to open it because a login went away.
    func toolContext() -> ToolContext? {
        guard let id = selectedSessionID, let at = locate(id) else { return nil }
        let repo = repos[at.repo]
        let session = repo.sessions[at.session]
        let adapter = adapter(for: instance(for: session))
        let location = adapter.location(for: session)
        let account = account(for: session)
        return ToolContext(
            workingDirectory: location.workingDirectory,
            projectPath: repo.url.path,
            projectName: repo.displayName,
            sessionTitle: session.title,
            agent: session.agent,
            conversationID: location.binding.conversationID,
            transcriptPath: location.binding.transcriptURL?.path,
            accountName: account?.displayName,
            accountHome: account?.home.path,
            accountEnvironment: account.map(adapter.environment(for:)) ?? [:]
        )
    }

    /// Not private: `SessionStore+AccountGuard` is in another file.
    func session(for id: UUID) -> Session? {
        guard let at = locate(id) else { return nil }
        return repos[at.repo].sessions[at.session]
    }

    private func locate(_ id: UUID) -> (repo: Int, session: Int)? {
        for (r, repo) in repos.enumerated() {
            if let s = repo.sessions.firstIndex(where: { $0.id == id }) {
                return (r, s)
            }
        }
        return nil
    }

    /// The session to select once `closed` (at `at` before its removal) is gone: the
    /// most recently active still-live session other than `closed`, or — when history
    /// has nothing to offer — the closed tab's sidebar neighbor. Never the top of the list.
    private func selectionAfterClosing(
        _ closed: UUID, formerLocation at: (repo: Int, session: Int)
    ) -> UUID? {
        // MRU first. The liveness check skips ids for tabs closed earlier, so a stale
        // history entry is invisible rather than wrong.
        if let predecessor = activationOrder.first(where: { $0 != closed && locate($0) != nil }) {
            return predecessor
        }
        // No history: the sidebar neighbor. `closed` is already removed from `repos`,
        // so the survivor now at the closed tab's old flattened position is the
        // "next one down"; clamping to the last index lands on the "previous" when the
        // closed tab was last.
        let ordered = repos.flatMap(\.sessions)
        guard !ordered.isEmpty else { return nil }
        let flattened = repos[..<at.repo].reduce(0) { $0 + $1.sessions.count } + at.session
        return ordered[min(flattened, ordered.count - 1)].id
    }
}

/// Why an answer drive stopped, described well enough to diagnose it without the handset.
///
/// **A drive aborts silently on purpose, and that silence used to reach the log too.** Sending
/// no further key is the right behaviour — a stopped drive leaves a dialog a person can still
/// finish, a Return on the wrong row leaves nothing — but it recorded nothing at all, so a
/// four-option checkbox question that ticked one box and stopped could not be told apart from
/// one that never started. Which check refused, and what it refused against, cost a human a
/// round trip on a phone to find out.
///
/// Every field here answers a question that round trip was spent on. `viewport` is the one
/// that matters: without the actual screen there is no way to say whether the terminal drew
/// something unexpected or the parser misread something ordinary.
struct AnswerAbort: Equatable {
    /// Which check refused, named apart rather than collapsed into "failed". The repairs are
    /// unrelated: no select list on screen is a dialog that closed or was never there, a
    /// landing failure is a keystroke the TUI dropped or has yet to repaint, and an unreadable
    /// viewport is not about the dialog at all.
    ///
    /// **`pre-press-cursor` and `pre-press-label` were removed with the checks that filed
    /// them** — the planned drive's per-step cursor and label reads, which refused a real
    /// screen whose only fault was an option description that wrapped onto a line beginning
    /// `0. `. Both `after-move` cases survive because `.allow` and `.option` still walk
    /// `drive(from:to:confirm:)`, which reads the screen after its move and files them.
    enum Check: String, Equatable {
        case unreadableBeforePress = "unreadable-viewport-before-press"
        case noDialogOnScreen = "no-dialog-on-screen"
        case unreadableAfterMove = "unreadable-viewport-after-move"
        case landingAfterMove = "post-move-landing"
        case noInjector          = "no-injector"
        case tabBusy             = "tab-busy"
        case allowNotPermission  = "allow-not-permission"
        /// `.allow` for a permission dialog, with a question on screen instead.
        case allowOnQuestion     = "allow-on-question"
        case noFocusedRow        = "no-focused-row"
        case setNotQuestion      = "set-not-question"
        case setCountMismatch    = "set-count-mismatch"
        case setLabelMismatch    = "set-label-mismatch"
        case optionNotQuestion   = "option-not-question"
        case optionLabelMismatch = "option-label-mismatch"
        case optionCursorOutside = "option-cursor-outside"
        case optionRowMismatch   = "option-row-mismatch"
        /// A keyed drive's step found a screen other than the one it expects (`KeyedAnswerStep`).
        case keyedScreenMismatch = "keyed-screen-mismatch"
        /// `answerScreenPrompt`: the screen no longer shows the dialog the phone's call id names.
        case screenPromptChanged = "screen-prompt-changed"
        /// `answerScreenPrompt`: the row the phone named is not the row the screen has there.
        case screenRowMismatch   = "screen-row-mismatch"
        /// `answerScreenPrompt`: an answer of a shape a screen dialog does not take.
        case screenAnswerShape   = "screen-answer-shape"
        /// `answerScreenPrompt`: a sign-in code that is empty, long, or holds a control character.
        case signInTextRefused   = "sign-in-text-refused"
    }

    let check: Check
    /// Which step of the plan, or `nil` for the one-step drive that walks no plan.
    let step: Int?
    let purpose: AnswerPlan.Step.Purpose?
    let from: Int
    let to: Int
    /// The label the check wanted the row to read, verbatim — the string that was compared,
    /// not a description of it, because a trailing space or a stripped glyph is exactly the
    /// kind of difference this is here to expose.
    let expected: String?
    /// What `focusedRow` returned. `nil` covers both "no marker found on the screen" and "no
    /// screen to look at", which the `check` tells apart.
    let focused: Int?
    /// The whole screen the check saw, and the reason any of this goes to a file.
    let viewport: String?

    /// The one-line form. Kept short deliberately: os_log truncates a message, and everything
    /// here has to survive that — which is why the viewport is not part of it.
    var summary: String {
        "answer abort check=\(check.rawValue) step=\(step.map(String.init) ?? "-")"
            + " purpose=\(Self.describe(purpose)) from=\(from) to=\(to)"
            + " focused=\(focused.map(String.init) ?? "nil")"
            + " expected=\(expected.map { "\"\($0)\"" } ?? "-")"
    }

    private static func describe(_ purpose: AnswerPlan.Step.Purpose?) -> String {
        switch purpose {
        case .option(let question, let option): return "option(q\(question),o\(option))"
        case .action(let question, let isLast):
            return "action(q\(question),\(AnswerPlan.actionLabel(isLast: isLast)))"
        case .typed(let question, let text, let thenPress):
            // The length, never the words: this line goes to the unified log, and what a
            // reader typed is theirs.
            return "typed(q\(question),\(text.count)ch\(thenPress ? ",press" : ""))"
        case .submit: return "submit"
        case nil: return "-"
        }
    }
}

/// Puts an `AnswerAbort` in the two places it can be read after the fact.
///
/// **Two channels because neither is enough alone.** The unified log is where every other
/// subsystem's summary goes and where a person already looks, but os_log truncates — and the
/// field that decides whether the terminal or the parser was at fault is a whole 40-row screen.
/// So the summary goes to `Logger` and the screen to a file beside it, delimited so consecutive
/// dumps come apart again.
///
/// Unconditional: not `#if DEBUG`, and not behind a preference. The failure this exists for
/// reproduces only on the installed Release build, and an abort is rare enough that always
/// writing one costs nothing worth measuring.
enum AnswerAbortLog {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.flightdeck.FlightDeck",
        category: "answer"
    )

    /// Beside the system's own logs, where `Console.app` lists it and a `tail -f` finds it
    /// without knowing anything about this app. Not in a container — this build is unsandboxed,
    /// and a path a human can type is the whole point.
    static let fileURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/flight-deck-answer.log")

    static func record(_ abort: AnswerAbort) {
        logger.error("\(abort.summary, privacy: .public)")
        write(abort, to: fileURL)
    }

    /// Appends one record: a timestamp, the same fields, then the screen between markers.
    ///
    /// **Every failure is swallowed, and the file is only ever appended to.** This runs inside
    /// a drive a person is waiting on, so a log that cannot be written is not a reason to
    /// behave differently from one that can — and an unopenable file is left alone rather than
    /// replaced, because the history already in it is worth more than this one record.
    static func write(_ abort: AnswerAbort, to url: URL) {
        let stamp = ISO8601DateFormatter()
        stamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        // Local time, with its offset, because the other half of this record is in the unified
        // log — which Console shows in local time — and correlating the two should not need
        // arithmetic.
        stamp.timeZone = .current
        let record = """
            \(stamp.string(from: Date())) \(abort.summary)
            --- viewport begin ---
            \(abort.viewport ?? "(none — readViewport() returned nil)")
            --- viewport end ---

            """
        let manager = FileManager.default
        if !manager.fileExists(atPath: url.path) {
            try? manager.createDirectory(at: url.deletingLastPathComponent(),
                                         withIntermediateDirectories: true)
            manager.createFile(atPath: url.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(record.utf8))
    }
}

extension SessionStore: SessionCommandSink {}

/// Why `SessionStore.newSession(inProject:)` opened no tab. `error` is nil when the launch path
/// that refused does not return its reason.
struct NewTabRefusal: Error {
    let error: AgentLaunchError?
}

/// What a bug report (`BugReportSnapshot`) can learn only from this file's private state. Reads,
/// and builds nothing: no lazy service, no surface, no re-attach.
extension SessionStore {
    struct ReportFacts {
        var hasSurface: Bool
        /// The status registry of this tab's account is being read. Without it the tab shows no status.
        var watchesStatus: Bool
        var composer: ComposerReadiness
        var anchor: ConversationPin.Anchor?
        var renamePending: Bool
        var retryAttempt: Int?
    }

    func reportFacts(_ session: Session) -> ReportFacts {
        let account = preferences?.resolvedAccountID(for: session.agent, in: session.accountID) ?? session.accountID
        return ReportFacts(
            hasSurface: surfaces[session.id] != nil, watchesStatus: statusWatchers[account] != nil || statusWatchers[session.accountID] != nil,
            composer: composerReadinessByTab[session.id] ?? .unknown, anchor: anchors[session.id],
            renamePending: pendingRenames[session.id] != nil, retryAttempt: retryEpisodes[session.id]?.attempt)
    }

    /// Every account's rows as last scanned, before they are merged by pid.
    var reportRegistryRows: [(account: UUID?, row: ClaudeStatusFile.Entry)] {
        registryRows.flatMap { account, rows in rows.values.sorted { $0.pid < $1.pid }.map { (account, $0) } }
    }
}
