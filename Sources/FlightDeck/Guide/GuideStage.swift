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

    /// One part of the plan that is not what was approved.
    struct Change: Identifiable, Equatable {
        /// The approved words; `isEmpty` for a part that was not there.
        let before: PlanSection
        let after: PlanSection
        var id: String { after.id }
    }

    let tab: UUID

    /// The product's name, or nil while it has none.
    @Published private(set) var name: String?
    /// Always the five sections in order, empty ones included, then anything else the brief holds
    /// (`kind == .other`). **Draw every one of them**: an approval covers the whole file.
    @Published private(set) var plan: [PlanSection] = Plan.empty.sections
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

    init(tab: UUID) { self.tab = tab }

    /// Types the key's sentence and sends it, or answers the dialog with it. Nothing while the keys
    /// settle, over the person's own text, or for a key that is not up any more.
    func press(_ key: GuideKey) {}

    /// "Looks right" and "Approve the change". Nothing unless `reading` allows it for this very text.
    func approve(digest: String) {}

    /// "Keep the old plan": puts the approved text back.
    func keepOldPlan(digest: String) {}

    /// A click on a section: asks the agent to talk about it next. Works when a key would.
    func talkAbout(_ section: PlanSection) {}
}

/// Every open tab's stage, and whether the person wants to see them.
@MainActor
final class GuideStages: ObservableObject {
    /// Only guided tabs of a person who does not code have one.
    @Published private(set) var byTab: [UUID: GuideStage] = [:]
    /// The person's choice, for every tab, from the View menu or the panel's own button. Remembered.
    /// While it is false the brief card comes back, and `fd-guide keys` answers that no stage is open.
    @Published var isShown = true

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

    private static let filled: [PlanSection] = [
        PlanSection(kind: .what, text: "A page where people order bread for Saturday."),
        PlanSection(kind: .who, text: "Regulars who already know the bakery."),
        PlanSection(kind: .first, text: "- Loaves and prices\n- An order form\n- A Friday baking list"),
        PlanSection(kind: .later, text: "Paying online. Delivery."),
        PlanSection(kind: .cost, text: "Free to build. Up to $20 a month once it’s online."),
    ]
    private static let answers = [
        GuideKey(label: "My regulars", says: "My regulars. They already know us.", note: "They know the bakery"),
        GuideKey(label: "Anyone nearby", says: "Anyone nearby. I want new customers too.", note: "New customers too"),
        GuideKey(label: "You decide", says: "You decide. Pick what’s simplest."),
    ]

    static func make(_ step: Step) -> GuideStage { GuideStage.fixture(step, filled: filled, answers: answers) }
}

extension GuideStage {
    fileprivate static func fixture(_ step: PreviewStage.Step, filled: [PlanSection], answers: [GuideKey]) -> GuideStage {
        let stage = GuideStage(tab: UUID())
        let digest = "preview"
        func show(_ sections: Int) {
            stage.name = sections > 0 ? "Saturday Bread" : nil
            stage.plan = filled.enumerated().map { $0 < sections ? $1 : PlanSection(kind: $1.kind) }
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
            let now = PlanSection(kind: .later, text: "Delivery.")
            stage.plan[3] = now
            stage.changes = [Change(before: filled[3], after: now)]
            stage.canKeepOldPlan = true
            stage.approval = .changed(digest: digest)
            read()
        }
        return stage
    }
}
