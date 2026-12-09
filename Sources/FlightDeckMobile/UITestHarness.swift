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
