import FleetKit
import SwiftUI

/// A test-only probe, reachable ONLY under a launch argument, that reproduces one question
/// in isolation: when a `Text(AttributedString)` carrying a `.link` run sits inside a whole-row
/// `NavigationLink(value:)`, does a tap on the URL open the link (Safari) or does the
/// `NavigationLink` swallow the tap and navigate?
///
/// This exists to settle the untested claim in `SessionTimelineScreen.entryRow`'s doc comment —
/// "a `NavigationLink` swallows the tap on any control inside it" — against the linkified
/// plain-kind rows introduced by `TimelineStyle.linkedPlainText`. It mirrors that exact
/// structure and nothing else: no fleet, no model, no data path, so the outcome is purely the
/// SwiftUI tap-precedence answer. See `FlightDeckMobileUITests`.
///
/// Gated behind `-UITestHarness <name>` so it can never appear in a shipping run: the app only
/// consults it when the argument is present, which XCUITest sets via `launchArguments`.
enum UITestHarness {
    /// The value passed as `-UITestHarness` for the link-in-NavigationLink probe.
    static let linkInNavLink = "linkInNavLink"
    /// The swarm card with fixture data, for `SwarmCardUITests`.
    static let swarmCard = "swarmCard"
    /// A two-question prompt card above the composer, lifted by the keyboard exactly as the
    /// conversation screen lifts them, for `PromptKeyboardUITests`.
    static let promptKeyboard = "promptKeyboard"
    /// The real `SessionTimelineScreen`, whose session's dialog the test changes from the
    /// toolbar, for `PromptArrivalUITests`.
    static let promptArrival = "promptArrival"
    /// Plan diagram cards (`DiagramBlockCard`) with the Quarry H2a plan's diagrams and a broken one.
    static let planDiagram = "planDiagram"
    /// The real intake screen on a 101-task released plan, for `TaskViewScrollPerfTests`.
    static let taskViewPerf = "taskViewPerf"
    /// The real `ThreadScreen` over a stub Mac with a running turn, for `AskThreadUITests`.
    static let askThread = "askThread"
    /// The real intake screen on a 66-task released plan with a blocked agent and a gate, for `ReleasedRedesignUITests`.
    static let releasedRedesign = "releasedRedesign"
    /// The composer alone, with slash commands to complete, lifted by the keyboard as the
    /// conversation screen lifts it, for `ComposerCompletionKeyboardUITests`.
    static let composerCompletions = "composerCompletions"
    /// The real Sessions list over a cached fixture fleet whose swarm agents group under their
    /// intakes. `-collapsedIntakeGroups <ids>` closes groups (`IntakeGroupsHarness.blocked` …).
    static let intakeGroups = "intakeGroups"
    /// The real `SessionTimelineScreen` over one message per kind of block — prose, a fence, a
    /// list, a quote, a table, a tool card, a command — for `TimelineSelectionUITests`.
    static let selectableTimeline = "selectableTimeline"
    /// The real `SessionTimelineScreen` over a 2,000-message transcript paged from a stub Mac,
    /// for `ScrollbackUITests`.
    static let scrollback = "scrollback"
    /// The real `PlanReviewScreen` over a long plan whose blocks take comments, for
    /// `PlanReviewScrollUITests`.
    static let planReview = "planReview"

    /// The harness the current launch asks for, if any. `UserDefaults` surfaces a
    /// `-Key Value` launch argument pair as a string default, which is how XCUITest hands
    /// this in without the app parsing `CommandLine` itself.
    static var requested: String? {
        UserDefaults.standard.string(forKey: "UITestHarness")
    }

    /// The root view for a requested harness, or nil when none was asked for (the normal app).
    @ViewBuilder @MainActor
    static func view(for name: String) -> some View {
        switch name {
        case linkInNavLink:
            LinkInNavLinkHarness()
        case swarmCard:
            SwarmCardHarness()
        case promptKeyboard:
            PromptKeyboardHarness()
        case promptArrival:
            PromptArrivalHarness()
        case planDiagram:
            PlanDiagramHarness()
        case taskViewPerf:
            TaskViewPerfHarness()
        case askThread:
            AskThreadHarness()
        case releasedRedesign:
            ReleasedRedesignHarness()
        case composerCompletions:
            ComposerCompletionsHarness()
        case intakeGroups:
            IntakeGroupsHarness()
        case selectableTimeline:
            SelectableTimelineHarness()
        case scrollback:
            ScrollbackHarness()
        case planReview:
            PlanReviewHarness()
        default:
            // An unknown harness name is a test bug, not a state to render silently.
            Text("Unknown UITestHarness: \(name)")
        }
    }
}

/// A single row wrapped in `NavigationLink(value:)`, exactly as `entryRow` wraps a plain-kind
/// row, whose label is a `Text(AttributedString)` with a `.link` run over a bare URL. Tapping
/// the URL either follows the link (nothing navigates here) or fires the `NavigationLink` and
/// pushes the destination carrying the "probe-detail" identifier.
private struct LinkInNavLinkHarness: View {
    private static let url = URL(string: "https://example.com")!

    /// The whole visible label is the bare URL, styled exactly as `TimelineStyle.linkedPlainText`
    /// styles a detected run (`.link` + `.accentColor`). Making the URL the entire label means a
    /// tap anywhere on the row lands on the `.link` run — so the tap under test is unambiguously
    /// "on the link AND on the enclosing NavigationLink", which is the precedence question.
    private var linkedText: AttributedString {
        var attributed = AttributedString("https://example.com")
        attributed.link = Self.url
        attributed.foregroundColor = .accentColor
        return attributed
    }

    var body: some View {
        NavigationStack {
            List {
                NavigationLink(value: "probe") {
                    Text(linkedText)
                        .accessibilityIdentifier("probe-row")
                }
            }
            .navigationDestination(for: String.self) { _ in
                Text("Detail screen")
                    .accessibilityIdentifier("probe-detail")
            }
        }
    }
}

/// The swarm card with fixture data and a local pause state — no fleet, no Mac — so the UI test
/// exercises the card's layout and its Pause/Resume swap in isolation.
private struct SwarmCardHarness: View {
    @State private var paused = false
    private var swarm: WireSwarm {
        WireSwarm(state: paused ? "paused" : "running", summary: paused ? "swarm paused · 2/3" : "swarm 2/3 · 1 waiting",
                  banner: nil, agents: [],
                  meters: [WireSwarmMeter(pool: "claude-subs", accountName: "Work", utilization: 0.62, state: "underSoft")],
                  waiting: 1)
    }
    var body: some View {
        List { SwarmCard(swarm: swarm, inFlight: false, onPause: { paused = true }, onResume: { paused = false }) }
    }
}

/// The bottom of `SessionTimelineScreen`, rebuilt around fixture data: a long `List`, and in its
/// bottom inset the prompt card over the composer inside the same `KeyboardLiftedInset`, with
/// the same keyboard modifiers. The prompt is a two-question set whose questions differ in
/// height, because what this exists to show is the card against the keyboard as it pages.
private struct PromptKeyboardHarness: View {
    final class NoFleet: TimelinePaging, PromptSending, PromptAnswering, PresenceReporting {
        func viewing(_ session: UUID?) {}
        func markRead(_ id: UUID) {}
        func timelinePage(_ request: FleetRequest,
                          then completion: @escaping (Result<TimelinePage, FleetRequestError>) -> Void) {}
        func sendPrompt(_ command: FleetCommand,
                        then completion: @escaping (Result<Void, FleetRequestError>) -> Void) {}
        func answerPrompt(_ command: FleetCommand,
                          then completion: @escaping (Result<Void, FleetRequestError>) -> Void) {}
    }

    @State private var model = SessionTimelineModel(sessionID: UUID(), fleet: NoFleet())
    @State private var typing = false
    private let session = WireSession(id: UUID(), title: "Harness", agent: "claude",
                                      activity: "waiting", acceptsTypedAnswers: true)
    /// `-UITestSingle YES` keeps only the first question, so a lone question's heading and
    /// title layout can be looked at too.
    private var open: OpenPrompt {
        guard UserDefaults.standard.bool(forKey: "UITestSingle") else { return set }
        return .question(callID: "toolu_HARNESS", [PromptQuestion(
            header: "Reconnect",
            question: "When the phone has lost its connection to the Mac for more than a few "
                + "minutes and then reconnects, should the conversation jump to the newest "
                + "message, or stay where the reader was?",
            options: [.init(label: "Stay and offer",
                            detail: "Keep the reader's place and show a 'New messages' button."),
                      .init(label: "Jump to newest",
                            detail: "Scroll straight to the newest message on reconnect.")])])
    }
    private let set = OpenPrompt.question(callID: "toolu_HARNESS", [
        PromptQuestion(header: "Color", question: "Which color do you like best?",
                       options: [.init(label: "Red", detail: "Warm and bold"),
                                 .init(label: "Blue", detail: "Cool and calm")]),
        PromptQuestion(
            header: "Approach",
            question: "How should the group encapsulation land across the eight lanes?",
            options: [
                .init(label: "One lane at a time",
                      detail: "Merge each lane behind its own flag so a regression names its lane, at the cost of a longer critical path."),
                .init(label: "All lanes together",
                      detail: "One integration branch, one review, one merge; fastest if nothing goes wrong, hardest to bisect if something does."),
                .init(label: "Pairs of lanes",
                      detail: "Four merges of two lanes each, a middle path that keeps bisection cheap without serialising everything."),
                .init(label: "Spike first",
                      detail: "A throwaway end-to-end spike through one lane before committing to an order for the rest."),
            ]),
    ])

    var body: some View {
        NavigationStack {
            List(0..<40, id: \.self) { row in
                Text("Conversation row \(row)")
            }
            .listStyle(.plain)
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge: .bottom) {
                KeyboardLiftedInset {
                    PromptCard(open: open, agent: "claude", state: .idle, model: model,
                               blockedChaseExhausted: false, allowsBlockedAbort: false,
                               acceptsTypedAnswers: true, activity: "waiting",
                               openPromptCall: .call("toolu_HARNESS"), answerless: false,
                               onAbortBlocked: {}, fromSubagent: nil,
                               onHidesComposerChange: { typing = $0 })
                    if !typing { PromptComposer(session: session, model: model) }
                }
            }
            .ignoresSafeArea(.keyboard, edges: .bottom)
            .navigationTitle("Harness")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// The bottom of `SessionTimelineScreen` with no dialog up: a long `List` and the composer in
/// the same `KeyboardLiftedInset`, with the same keyboard modifiers, seeded with enough slash
/// commands that a `/c` fills the completion list.
private struct ComposerCompletionsHarness: View {
    @State private var model = SessionTimelineModel(sessionID: UUID(), fleet: PromptKeyboardHarness.NoFleet())
    private let session = WireSession(id: UUID(), title: "Harness", agent: "claude", activity: "idle")
    private let commands: [WireSlashCommand] = [
        .init(name: "clear", summary: "Start a new conversation in this tab"),
        .init(name: "compact", summary: "Summarize the conversation to free up context. Optional instructions."),
        .init(name: "context", summary: "Show what is using the context window"),
        .init(name: "cost", summary: "Show this session's cost and duration"),
        .init(name: "claude-api", summary: "Reference for the Claude API / Anthropic SDK", source: WireSlashCommand.skill),
        .init(name: "claude-approvals", summary: "Use BEFORE creating, changing, cleaning up or explaining a policy", source: WireSlashCommand.skill),
        .init(name: "help", summary: "Show help"),
    ]

    var body: some View {
        NavigationStack {
            List(0..<40, id: \.self) { row in
                Text("Conversation row \(row)")
            }
            .listStyle(.plain)
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge: .bottom) {
                KeyboardLiftedInset {
                    // `-UITestTall YES`: something tall that is not the list, because the defect
                    // was the inset's and not the list's.
                    if UserDefaults.standard.bool(forKey: "UITestTall"), model.draft.hasPrefix("x") {
                        Color.gray.frame(height: 290)
                    }
                    PromptComposer(session: session, model: model, commands: commands,
                                   uploadImage: { _ in .success("/tmp/x.png") })
                }
            }
            .ignoresSafeArea(.keyboard, edges: .bottom)
            .navigationTitle("Harness")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// `SessionTimelineScreen` itself, not a copy of its inset, over a session whose open dialog
/// the toolbar replaces — the way a dialog reaches the phone, after the screen is up.
private struct PromptArrivalHarness: View {
    private static let id = UUID()
    @State private var model = SessionTimelineModel(sessionID: id, fleet: PromptKeyboardHarness.NoFleet())
    @State private var session = WireSession(id: id, title: "Harness", agent: "claude",
                                             activity: "working", acceptsTypedAnswers: true)

    private static func question(_ call: String, _ header: String) -> OpenPrompt {
        .question(callID: call, [PromptQuestion(
            header: header, question: "Which one, for \(header)?",
            options: [.init(label: "This", detail: "The first."),
                      .init(label: "That", detail: "The second.")])])
    }

    private func show(_ open: OpenPrompt?) {
        session.activity = open == nil ? "working" : "waiting"
        session.openPromptCall = open.map { .call($0.callID) } ?? .noPrompt
        session.openPrompt = open.map(WireOpenPrompt.init)
    }

    var body: some View {
        NavigationStack {
            SessionTimelineScreen(session: session, model: model, onAbortBlocked: { _ in })
                .toolbar {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button("Ask A") { show(Self.question("toolu_A", "First")) }
                        Button("Ask B") { show(Self.question("toolu_B", "Second")) }
                        Button("Permit") { show(.permission(callID: "toolu_P", tool: "Bash", summary: "ls")) }
                        Button("Clear") { show(nil) }
                    }
                }
        }
    }
}

/// The plan reader's diagram cards over fixture text, as `PlanReaderScreen` lays its blocks out.
private struct PlanDiagramHarness: View {
    static let state = """
    stateDiagram-v2
        state "Unchanged (prior state kept)" as Unchanged
        [*] --> Live: eligible edit or AI turn
        Live --> Checking: undo
        Redoable --> Checking: redo
        Checking --> Blocked: dependency, unreadable basis, or missing snapshot
        Blocked --> Checking: refreshed state permits retry
        Checking --> Held: checked Batch held; no move
        Held --> Checking: accepted; revalidate same target
        Held --> Unchanged: cancelled or refused
        Checking --> Unchanged: stale target, demotion, or conflict
        Checking --> Redoable: undo appended; original dots hollow
        Checking --> Live: redo appended; original dots live
        Redoable --> Redoable: independent peer edit
        Redoable --> ArchivedLane: own new edit clears redo; hollow dots remain
    """
    static let sequence = """
    sequenceDiagram
        participant D as Designer
        participant C as Workspace channel
        participant O as Owner and per-member guard
        D->>C: undo or redo with patchId and expectedTarget
        C->>O: check history role; on_owner
        O-->>C: original committed result
        C-->>D: re-read role; filtered reply
    """
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: PlanReaderStyle.blockSpacing) {
                    Text("**Undo and redo state transitions**")
                    DiagramBlockCard(diagram: PlanDiagram(language: .mermaid, source: Self.state))
                    Text("**Undo request and commit message order**")
                    DiagramBlockCard(diagram: PlanDiagram(language: .mermaid, source: Self.sequence))
                    DiagramBlockCard(diagram: PlanDiagram(language: .mermaid, source: "sequenceDiagram\n  A->>B: one\n  two"))
                }
                .padding()
            }
            .navigationTitle("Plan")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// `FleetListScreen` itself, over a fleet restored from a seeded `PhoneCache`: the path a cold
/// launch takes, so no Mac is needed. The pairing has no endpoints, so nothing ever connects and
/// the list stays on the cached copy.
private struct IntakeGroupsHarness: View {
    static let executing = UUID(uuidString: "00000000-0000-0000-0000-00000000E001")!
    static let blocked = UUID(uuidString: "00000000-0000-0000-0000-00000000E002")!
    static let done = UUID(uuidString: "00000000-0000-0000-0000-00000000E003")!

    @State private var model: FleetModel = {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("intake-groups-harness")
        try? FileManager.default.removeItem(at: directory)
        let cache = PhoneCache(directory: directory)
        let mac = PairedMac(key: .mint(), macName: "MacBook Pro", serviceName: "intake-groups-harness", endpoints: [])
        cache.save(CachedFleet(mac: mac.serviceName, epoch: "harness", seq: 1, fleet: fleet, savedAt: Date()))
        let store = InMemoryPairedMacStore()
        store.save(mac)
        return FleetModel(store: store, cache: cache)
    }()

    var body: some View { FleetListScreen(model: model) }

    private static func session(_ title: String, _ activity: String?, unread: Bool = false, waiting: String? = nil,
                                subagents: Int = 0) -> WireSession {
        WireSession(id: UUID(), title: title, agent: "claude", activity: activity, waitingFor: waiting,
                    subagentCount: subagents, isUnread: unread)
    }

    private static func agent(_ s: WireSession, _ task: String, _ kind: String = "claude", marker: String? = nil) -> WireSwarmAgent {
        WireSwarmAgent(session: s.id, task: task, kind: kind, model: "opus", accountName: "Work", state: "working",
                       marker: marker, contested: false, handoffPending: false)
    }

    private static func intake(_ id: UUID, _ title: String, execution: String, done: Int, of total: Int,
                               attention: Bool = false, asks: Int? = nil) -> WireIntakeSummary {
        var s = WireIntakeSummary(id: id, title: title, state: "released", needsAttention: attention,
                                  createdAt: Date(), threadsNeedingYou: asks)
        s.execution = execution
        s.releasedTaskCount = total
        s.releasedTasksDone = done
        return s
    }

    static var fleet: FleetSnapshot {
        let g1 = session("sidebar-intake-groups", "busy", subagents: 2), g2 = session("phone-disclosure-row", "busy"),
            g3 = session("intake-ui-state", "waiting", waiting: "Approve edit to SidebarRow.swift?")
        let b1 = session("fc-locks-hooks", "busy"), b2 = session("lease-reclaim", "busy"),
            b3 = session("intake-queue-ui", "idle"), b4 = session("dry-run-hooks", "idle", unread: true)
        let d1 = session("voice-clear-button", "idle")
        let loose = [session("Task Sessions", "busy"), session("release swap", "idle", unread: true),
                     session("scrub unpushed", "idle")]
        func swarm(_ intake: UUID, _ summary: String, _ agents: [WireSwarmAgent], _ use: Double) -> WireSwarm {
            WireSwarm(state: "running", summary: summary, banner: nil, agents: agents,
                      meters: [WireSwarmMeter(pool: "claude", accountName: "Work", utilization: use, state: "underSoft")],
                      waiting: 0, id: UUID(), intake: intake)
        }
        let flightDeck = WireProject(
            id: UUID(), name: "flight-deck", path: "/p/flight-deck",
            sessions: [loose[0], g1, b1, g2, loose[1], b2, g3, b3, d1, b4, loose[2]],
            intakes: [intake(executing, "Task sessions under intakes", execution: "executing", done: 1, of: 4),
                      intake(blocked, "FC parallel intakes, phase 2", execution: "blocked", done: 2, of: 6,
                             attention: true, asks: 1),
                      intake(done, "Phone voice mode follow-ups", execution: "completed", done: 3, of: 3)],
            swarms: [swarm(executing, "swarm 3/3", [agent(g1, "fd-7k2"), agent(g2, "fd-7k4"), agent(g3, "fd-7k5", "codex")], 0.62),
                     swarm(blocked, "swarm 3/4 · 1 waiting", [agent(b1, "fd-5r1"), agent(b2, "fd-5r3"),
                                                               agent(b3, "fd-5r6", "codex", marker: "waiting"),
                                                               agent(b4, "fd-5r2", marker: "done fd-5r2")], 0.91),
                     swarm(done, "swarm idle", [agent(d1, "fd-6q1", marker: "done")], 0.2)])
        let quarry = WireProject(id: UUID(), name: "quarry", path: "/p/quarry",
                                 sessions: [session("docs pass", "idle"), session("perf trace", "idle")])
        // Closed projects, for the header's tally: one with everything, one only working, one quiet,
        // one whose name has to give way.
        let larkos = WireProject(
            id: UUID(), name: "larkos", path: "/p/larkos", isCollapsed: true,
            sessions: [session("a", "waiting", waiting: "input needed"), session("b", "busy"), session("c", "idle", unread: true)],
            intakes: [intake(UUID(), "Crew calendar", execution: "blocked", done: 1, of: 4, attention: true)],
            swarms: [swarm(executing, "swarm idle · 0/11 · 1 need waiting", [], 1), swarm(blocked, "swarm 1/4", [], 1)])
        let harbor = WireProject(id: UUID(), name: "harbor", path: "/p/harbor", isCollapsed: true,
                                 sessions: [session("a", "busy"), session("b", "idle")])
        let pelican = WireProject(id: UUID(), name: "pelican", path: "/p/pelican", isCollapsed: true,
                                  sessions: [session("a", "idle"), session("b", "idle")])
        let long = WireProject(id: UUID(), name: "aws-global-infrastructure-and-edge-routing", path: "/p/long", isCollapsed: true,
                               sessions: (0..<12).map { session("\($0)", "idle", unread: true) } + [session("w", "waiting", waiting: "x")])
        return FleetSnapshot(projects: [larkos, harbor, pelican, long, flightDeck, quarry])
    }
}

/// One message per kind of timeline block, in the real conversation screen, so a UI test can
/// long-press each and check it selects text where it sits rather than lifting into a menu —
/// and that a tool card still opens on a tap.
private struct SelectableTimelineHarness: View {
    final class Fleet: TimelinePaging, PromptSending, PromptAnswering, PresenceReporting {
        let session: UUID
        init(session: UUID) { self.session = session }
        func viewing(_ session: UUID?) {}
        func markRead(_ id: UUID) {}
        func timelinePage(_ request: FleetRequest,
                          then completion: @escaping (Result<TimelinePage, FleetRequestError>) -> Void) {
            completion(.success(TimelinePage(session: session, items: SelectableTimelineHarness.items,
                                             start: 0, end: 1_000, hasMore: false, reset: false)))
        }
        func sendPrompt(_ command: FleetCommand,
                        then completion: @escaping (Result<Void, FleetRequestError>) -> Void) {}
        func answerPrompt(_ command: FleetCommand,
                          then completion: @escaping (Result<Void, FleetRequestError>) -> Void) {}
    }

    private static let id = UUID()
    @State private var model = SessionTimelineModel(sessionID: id, fleet: Fleet(session: id))
    private let session = WireSession(id: id, title: "Harness", agent: "claude",
                                      activity: "idle", acceptsTypedAnswers: true)

    private static func say(_ n: Int, _ text: String) -> TimelineItem {
        TimelineItem(id: "\(n)#0", kind: .assistantText, status: .complete, body: .init(text: text),
                     at: "2026-12-14T10:00:\(String(format: "%02d", n))Z")
    }

    static let items: [TimelineItem] = [
        TimelineItem(id: "1#0", kind: .userTurn, status: .complete,
                     body: .init(text: "Which blocks can I select in?"), at: "2026-12-14T10:00:01Z"),
        say(2, "Prose paragraph one sits here, with **bold**, `inline code` and a [link](https://example.com)."),
        say(3, "```swift\nlet fence = \"selectable code\"\nprint(fence)\n```"),
        say(4, "- list item alpha\n- list item beta\n  - nested gamma\n1. ordered delta"),
        say(5, "> quoted wisdom about selecting text in place"),
        say(6, "| Column | Value |\n|---|---|\n| tablecell | 42 |"),
        TimelineItem(id: "7#0", kind: .toolCall, status: .complete,
                     body: .init(text: "{\"command\":\"ls -la\"}", summary: "ls -la Sources", tool: "Bash",
                                 callID: "toolu_1"), at: "2026-12-14T10:00:07Z"),
        TimelineItem(id: "8#0", kind: .toolResult, status: .complete,
                     body: .init(text: "toolcard output line one\ntoolcard output line two", tool: "Bash",
                                 callID: "toolu_1"), at: "2026-12-14T10:00:08Z"),
        TimelineItem(id: "9#0", kind: .systemNotice, status: .complete,
                     body: .init(text: "/rename Selectable Harness", tool: "command-name"),
                     at: "2026-12-14T10:00:09Z"),
        TimelineItem(id: "10#0", kind: .systemNotice, status: .complete,
                     body: .init(text: "Session renamed to: Selectable Harness", tool: "local-command-stdout"),
                     at: "2026-12-14T10:00:10Z"),
    ]

    var body: some View {
        NavigationStack {
            SessionTimelineScreen(session: session, model: model, onAbortBlocked: { _ in })
        }
    }
}

/// A plan of every kind of block, several screens long, in the `annotate` tier: there each block
/// takes a tap, and it is those taps that can cost the screen its scrolling.
private struct PlanReviewHarness: View {
    @State private var model = PlanReviewModel(
        session: UUID(),
        gate: WirePlanGate(callID: "toolu_plan", tier: "annotate", plan: plan,
                           startedAt: "2026-12-15T10:00:00Z", annotationCount: 0)) { _ in }

    private static let plan = (1...12).map { n in
        """
        ## Section \(n)

        Paragraph \(n) explains what this part of the plan changes, at enough length to wrap \
        over several lines on a phone, so that a finger put down anywhere lands on a block.

        - Step one of section \(n)
        - Step two of section \(n), with `inline code`

        | Column | Value |
        |---|---|
        | row \(n) | \(n * 7) |

        ```swift
        let section = \(n)
        ```
        """
    }.joined(separator: "\n\n")

    var body: some View {
        NavigationStack { PlanReviewScreen(model: model) }
    }
}
