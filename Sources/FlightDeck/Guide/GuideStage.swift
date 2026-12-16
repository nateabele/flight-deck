import FleetKit
import Foundation
import GuideKit

// The stage: the panel beside a guided tab's terminal. This is its model. It shows what the conversation
// has produced and offers the next things to say; the conversation itself stays in the terminal.
// Contract: docs/superpowers/specs/2026-12-15-new-project-stage.md.

/// One per guided tab. Get it from `SessionStore.guideStages`.
@MainActor
final class GuideStage: ObservableObject {
    enum Turn: Equatable {
        /// The agent has finished and waits for the person.
        case theirs
        /// The agent is busy, or a pressed key is on its way to it (`saying`).
        case working
        /// The person has text of their own in the prompt. The keys stay, dimmed: "Press Return to send yours."
        case typing
        /// The terminal shows a dialog. `keys` are its choices. With no keys Flight Deck cannot read it:
        /// "Claude is asking you something in the terminal."
        case dialog
    }

    enum Approval: Equatable {
        case notReady
        /// Complete and waiting for "Looks right".
        case ready(digest: String)
        case approved
        /// Edited after it was approved. `changes` says how.
        case changed(digest: String)
    }

    /// One part of the plan that is not what was approved: `before` holds the approved words. Either
    /// `isEmpty` where that side does not have the part. The product's name is one, with the id "name".
    typealias Change = Plan.Change

    let tab: UUID

    /// The product's name, or nil while it has none.
    @Published private(set) var name: String?
    /// Always the five sections in order, empty ones included, then anything else the brief holds
    /// (`kind == .other`). **Draw every one of them**: an approval covers the whole file.
    @Published private(set) var plan: [GuideKit.PlanSection] = Plan.empty.sections
    @Published private(set) var keys: [GuideKey] = []
    @Published private(set) var turn: Turn = .working
    /// The sentence of the key just pressed, until the agent starts on it.
    @Published private(set) var saying: String?
    /// Keys have just appeared and take no press yet. Only for how they look: `press` checks by itself.
    @Published private(set) var isSettling = false
    @Published private(set) var product: URL?
    /// What is being built, while the product is not there to look at.
    @Published private(set) var building: String?
    @Published private(set) var approval: Approval = .notReady
    /// What an amendment changed. Empty unless `approval` is `.changed`.
    @Published private(set) var changes: [Change] = []
    /// Whether the approved text is at hand, so "Keep the old plan" can be offered.
    @Published private(set) var canKeepOldPlan = false
    /// The brief card's own rules (held for a second, read to its end) for the text on the stage, or nil
    /// when there is nothing to approve. The view calls `appeared()` once the plan is on screen and
    /// `reachedEnd(of:)` when its end has been, with this text's digest, and enables the approve button
    /// on `canConfirm`. New text starts over by itself. `shown.notice` is a sentence to show.
    @Published private(set) var reading: BriefCardState?

    private let seams: GuideStageSeams?
    private let hold: Duration
    private let now: () -> Date
    private let pause: () async -> Void

    init(tab: UUID, seams: GuideStageSeams? = nil, hold: Duration = .seconds(1), now: @escaping () -> Date = Date.init,
         pause: @escaping () async -> Void = { try? await Task.sleep(for: .milliseconds(400)) }) {
        self.tab = tab
        self.seams = seams
        self.hold = hold
        self.now = now
        self.pause = pause
    }

    func refresh() {}
    func somethingWasSent() {}
    func receive(_ change: StageChange) {}
    func settle() async {}

    /// Types the key's sentence and sends it, or answers the dialog with it. Nothing while the keys
    /// settle, over the person's own text, or for a key that is not up any more.
    func press(_ key: GuideKey) {}

    /// "Looks right" and "Approve the change". Nothing unless `reading` allows it for this very text.
    func approve(digest: String) {}

    /// "Keep the old plan": puts the approved text back.
    func keepOldPlan(digest: String) {}

    /// A click on a section: asks the agent to talk about it next. Works when a key would.
    func talkAbout(_ section: GuideKit.PlanSection) {}
}

/// What a stage asks of the app. `StoreGuideGateSeams` is the real one.
@MainActor
protocol GuideStageSeams: AnyObject {
    func status(of tab: UUID) -> SessionStatus?
    /// What is in the tab's prompt: "" for an empty one, nil when no prompt can be read. Wakes no sleeping tab.
    func draft(of tab: UUID) -> String?
    /// Whether the agent, not far enough along to report a status, shows a question of its own on the screen.
    func showsSetupScreen(_ tab: UUID) -> Bool
    /// Whether a message for this tab is accepted and not typed yet.
    func hasQueuedPrompt(_ tab: UUID) -> Bool
    /// The reply the last turn ended on; nil when it ended on anything else.
    func lastReply(of tab: UUID) async -> String?
    /// The id of the dialog that is up, from memory. Nil when it cannot be named.
    func dialogCall(of tab: UUID) -> String?
    /// That dialog in words. May read the disk.
    func dialog(of tab: UUID) -> OpenPrompt?
    /// Whether `GuideGate` has the dialog in hand, and the person is not needed.
    func gateHasDialog(_ tab: UUID) -> Bool
    func answer(_ open: OpenPrompt, _ answer: PromptAnswer, in tab: UUID) -> Bool
    /// Types `text` into the tab and sends it, as the person. False when it was not taken.
    func say(_ text: String, to tab: UUID) -> Bool
    /// The folder holding the `.guide/` this tab works under. Reads the disk.
    func projectRoot(of tab: UUID) -> URL?
    /// Whether an agent waits for this project's brief to be confirmed.
    func isAsked(_ project: URL) -> Bool
    /// Throws what `Brief.confirm` and `Brief.keepConfirmed` throw.
    func approve(_ project: URL, digest: String, on tab: UUID) throws
    func keepOldPlan(_ project: URL, over digest: String, on tab: UUID) throws
}

/// Every open tab's stage, and whether the person wants to see them.
@MainActor
final class GuideStages: ObservableObject {
    /// Only guided tabs of a person who does not code have one.
    @Published private(set) var byTab: [UUID: GuideStage] = [:]
    /// The person's choice, for every tab, from the View menu or the panel's own button. Remembered.
    /// While it is false the brief card comes back, and `fd-guide keys` answers that no stage is open.
    @Published var isShown = true
    /// Set once by `FleetService.init`, which owns the services a stage reads. No tab has one before that.
    var seams: GuideStageSeams?
    var defaults: UserDefaults?
    init(defaults: UserDefaults? = .standard) { self.defaults = defaults }

    func sync(_ tabs: Set<UUID>) {}
    func refresh() {}
    func somethingWasSent(to tab: UUID) {}
    func apply(_ change: StageChange, to tab: UUID) -> Bool { false }

    /// The stage to draw beside `tab`'s terminal, or nil.
    func visible(for tab: UUID?) -> GuideStage? { isShown ? tab.flatMap { byTab[$0] } : nil }
}

/// The stage at each step of a conversation, for previews and layout tests. Nothing is behind it: its
/// keys type nowhere.
@MainActor
enum PreviewStage {
    enum Step: CaseIterable {
        case opening, question, typing, working, dialog, unreadableDialog, ready, approved, building, product, changed
    }

    private static let filled: [GuideKit.PlanSection] = [
        GuideKit.PlanSection(kind: .what, text: "A page where people order bread for Saturday."),
        GuideKit.PlanSection(kind: .who, text: "Regulars who already know the bakery."),
        GuideKit.PlanSection(kind: .first, text: "- Loaves and prices\n- An order form\n- A Friday baking list"),
        GuideKit.PlanSection(kind: .later, text: "Paying online. Delivery."),
        GuideKit.PlanSection(kind: .cost, text: "Free to build. Up to $20 a month once it’s online."),
    ]
    private static let answers = [
        GuideKey(label: "My regulars", says: "My regulars. They already know us.", note: "They know the bakery"),
        GuideKey(label: "Anyone nearby", says: "Anyone nearby. I want new customers too.", note: "New customers too"),
        GuideKey(label: "You decide", says: "You decide. Pick what’s simplest."),
    ]

    static func make(_ step: Step) -> GuideStage { GuideStage.fixture(step, filled: filled, answers: answers) }
}

extension GuideStage {
    fileprivate static func fixture(_ step: PreviewStage.Step, filled: [GuideKit.PlanSection], answers: [GuideKey]) -> GuideStage {
        let stage = GuideStage(tab: UUID())
        let digest = "preview"
        func show(_ sections: Int) {
            stage.name = sections > 0 ? "Saturday Bread" : nil
            stage.plan = filled.enumerated().map { $0 < sections ? $1 : GuideKit.PlanSection(kind: $1.kind) }
        }
        func read() {
            let text = filled.map { "## \($0.title)\n\($0.text)" }.joined(separator: "\n\n")
            stage.reading = BriefCardState(
                request: BriefRequest(id: UUID(), project: URL(fileURLWithPath: "/Products/Saturday Bread"), markdown: text, digest: digest),
                hold: .seconds(1), onAnswer: { _, _ in })
        }
        stage.turn = .theirs
        show(5)
        switch step {
        case .opening:
            show(0)
            stage.keys = [
                GuideKey(label: "A small business", says: "I run a small business.", note: "Say what you need"),
                GuideKey(label: "Something for my team", says: "Something for my team at work."),
                GuideKey(label: "An event", says: "I’m planning an event.", note: "Sign-ups and details"),
                GuideKey(label: "Not sure yet", says: "I’m not sure yet. Help me find an idea.", note: "Help me find an idea"),
            ]
        case .question:
            show(1)
            stage.keys = answers
        case .typing:
            show(1)
            stage.keys = answers
            stage.turn = .typing
        case .working:
            show(1)
            stage.turn = .working
        case .dialog:
            stage.turn = .dialog
            stage.keys = [GuideKey(label: "Yes", says: "Yes"), GuideKey(label: "No", says: "No")]
        case .unreadableDialog: stage.turn = .dialog
        case .ready:
            stage.approval = .ready(digest: digest)
            read()
        case .approved: stage.approval = .approved
        case .building:
            stage.approval = .approved
            stage.turn = .working
            stage.building = "Adding your prices"
        case .product:
            stage.approval = .approved
            stage.product = URL(string: "http://localhost:3000")
            stage.keys = [GuideKey(label: "What’s next?", says: "What’s next?"),
                          GuideKey(label: "Explain what you did", says: "Explain what you did.")]
        case .changed:
            let now = GuideKit.PlanSection(kind: .later, text: "Delivery.")
            stage.plan[3] = now
            stage.changes = [Change(before: filled[3], after: now)]
            stage.canKeepOldPlan = true
            stage.approval = .changed(digest: digest)
            read()
        }
        return stage
    }
}
