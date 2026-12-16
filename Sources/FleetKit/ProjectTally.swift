import Foundation

/// What a closed project (or a closed intake's group) says about the rows it hides: how many things
/// need you, how many tabs are working, how many finished tabs you have not read.
///
/// The Mac's sidebar and the phone's Sessions list both draw this, from this one rule, so the two
/// cannot count a project differently. It answers "do I need to open this?", so it leaves out what
/// does not: how many tabs there are, swarm slots, account usage, a background command.
public struct ProjectTally: Equatable, Sendable {
    /// One tab, in the terms both devices can state.
    public struct Tab: Sendable {
        public var activity: String?
        /// The Mac's verdict that a `waiting` tab has nothing a person can answer.
        public var answerless: Bool
        /// Its last turn ended in an API error and no retry is armed.
        public var failed: Bool
        /// Its conversation is moving to another agent.
        public var moving: Bool
        public var unread: Bool
        /// A swarm's agent. Its finished work is read through its intake, never tab by tab, so it is
        /// never counted unread: a project whose agents were done read "21 unread" for 3 of your own.
        public var isAgent: Bool

        public init(activity: String?, answerless: Bool = false, failed: Bool = false, moving: Bool = false,
                    unread: Bool = false, isAgent: Bool = false) {
            self.activity = activity; self.answerless = answerless; self.failed = failed
            self.moving = moving; self.unread = unread; self.isAgent = isAgent
        }
    }

    public var waitingTabs = 0
    public var failedTabs = 0
    /// Flight Control plans that need you.
    public var plans = 0
    /// Swarms that stopped, or whose last command failed, and that no counted plan speaks for.
    public var swarms = 0
    public var working = 0
    public var unread = 0

    public init() {}

    /// Each tab lands in one bucket, the loudest that fits. `workingPlans` are plans being shaped or
    /// released: their agents run outside any tab, so nothing else here counts them.
    public init(tabs: [Tab], plans: Int = 0, workingPlans: Int = 0, swarms: Int = 0) {
        self.plans = plans
        self.swarms = swarms
        working = workingPlans
        for tab in tabs {
            if tab.moving { working += 1 }
            else if tab.failed { failedTabs += 1 }
            else if tab.activity == "waiting", !tab.answerless { waitingTabs += 1 }
            else if tab.activity == "busy" || tab.activity == "waiting" { working += 1 }
            else if tab.unread, !tab.isAgent { unread += 1 }
        }
    }

    /// Everything that waits on you, as one number.
    public var needsYou: Int { waitingTabs + failedTabs + plans + swarms }
    public var isEmpty: Bool { needsYou == 0 && working == 0 && unread == 0 }

    /// The needs-you badge's SF Symbol: the same mark the loudest hidden row draws. Nil for none.
    public var needsYouSymbol: String? {
        if waitingTabs > 0 { return "questionmark" }
        if plans > 0 { return "list.bullet.clipboard.fill" }
        return failedTabs + swarms > 0 ? "exclamationmark" : nil
    }

    /// The tally in words, for VoiceOver and hover: what the symbols stand for, loudest first.
    public var words: [String] {
        func count(_ n: Int, _ one: String, _ many: String) -> String? { n == 0 ? nil : "\(n) \(n == 1 ? one : many)" }
        return [
            count(waitingTabs, "session waiting for you", "sessions waiting for you"),
            count(plans, "plan needs you", "plans need you"),
            count(failedTabs, "session stopped on an error", "sessions stopped on an error"),
            count(swarms, "swarm needs you", "swarms need you"),
            count(working, "working", "working"),
            count(unread, "unread", "unread"),
        ].compactMap { $0 }
    }
}

extension WireIntakeSummary {
    /// The plan waits on you: the Mac's attention rule, or an ask thread with an answer due.
    public var needsYou: Bool { needsAttention || (threadsNeedingYou ?? 0) > 0 }

    /// Alive and not waiting on you: triage, a release, or a plan whose rounds are starting or
    /// running. A shaping plan whose runner stopped is `needsAttention` already. A released plan is
    /// not counted: its agents are tabs.
    public var isPlanning: Bool { !needsYou && ["triaging", "releasing", "shaping"].contains(state) }
}

extension ProjectTally {
    /// A project as the wire carries it. `failed` holds the intakes or swarms (by `WireSwarm.id`)
    /// whose last pause or resume was refused.
    public init(_ project: WireProject, failed: Set<UUID> = []) {
        let swarms = project.swarms ?? project.swarm.map { [$0] } ?? []
        let intakes = project.intakes ?? []
        let agents = Set(IntakeSessionGrouping.intakeBySession(swarms, intakes: intakes).keys)
            .union(swarms.flatMap { $0.agents.map(\.session) })
        let asking = Set(intakes.filter(\.needsYou).map(\.id))
        self.init(
            tabs: project.sessions.map { Tab($0, isAgent: agents.contains($0.id)) },
            plans: asking.count, workingPlans: intakes.filter(\.isPlanning).count,
            swarms: swarms.filter { swarm in
                if let intake = swarm.intake, asking.contains(intake) { return false }
                return swarm.banner?.isEmpty == false || failed.contains(swarm.id ?? project.id)
            }.count)
    }
}

extension ProjectTally.Tab {
    public init(_ session: WireSession, isAgent: Bool) {
        self.init(activity: session.activity, answerless: session.answerless,
                  failed: session.apiError.map { $0.nextRetryAt == nil } ?? false,
                  moving: session.moving != nil, unread: session.isUnread, isAgent: isAgent)
    }
}
