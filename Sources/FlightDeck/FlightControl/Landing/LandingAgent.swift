import Foundation
import IntakeKit
import OSLog

/// What the landing service needs of the Integrator beside `LandingHelper`.
@MainActor
protocol LandingIntegrator: LandingHelper {
    func isIntegrator(_ session: UUID, project: String) -> Bool
    /// Why the project's last `ask` answered false.
    func refusal(project: String) -> String?
    /// The landings that will get no answer, each once.
    func pass() -> [LandingAgent.Stopped]
    func heard(_ signals: [AgentOutputSignal], from session: UUID)
    var waiting: [UUID] { get }
    /// Reads what was saved. Only once this instance is the one that writes: the app it takes over from goes on
    /// asking until it is gone.
    func load()
    /// The tab answered the project's question itself. Any other end is told to it.
    func answered(project: String)
    /// A tab whose agent works in the project's landing folder, with a question open or not. Nothing else may
    /// use the folder meanwhile.
    func atWork(project: String) -> LandingAgent.Worker?
    /// The same, or one that had a turn since then.
    func wasAtWork(project: String, since: Date) -> LandingAgent.Worker?
    /// `atWork`, without the guess that a tab with no status yet may work: a run is not blamed on that.
    func atWorkForSure(project: String) -> LandingAgent.Worker?
}

extension LandingIntegrator {
    func atWorkForSure(project: String) -> LandingAgent.Worker? { atWork(project: project) }
}

/// The Integrator: one agent tab per project, opened in the project's landing worktree when a landing
/// first needs judgment, and asked again for the next one. It answers through `flightdeck landing …`,
/// which the landing service handles. This only asks, and notices when no answer will come.
@MainActor
final class LandingAgent: LandingIntegrator {
    static let nudgeAfter: TimeInterval = 15 * 60
    static let giveUpAfter: TimeInterval = 30 * 60
    /// The longest a question stays open, its agent at work or not.
    static let longest: TimeInterval = 2 * 60 * 60
    /// Tabs opened in an hour without one that took a question. Retry would otherwise add one each time.
    static let mostOpened = 3
    /// Bytes read from the end of a log. The prompt shows far fewer.
    private nonisolated static let tailBytes = 16_384
    private static let logger = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "landing")

    /// The agent to open, and how.
    struct Launch: Equatable {
        var agent: AgentID
        var overrides: LaunchOverrides
        /// Folders outside its own that it must be able to read without asking you. For Claude only.
        var readable: [String] = []
        static let claude = Launch(agent: .claude, overrides: LaunchOverrides(model: nil, knobs: [:]))
    }

    struct Inputs {
        /// Opens a tab of a project that runs in a folder. nil when it was refused.
        var open: (_ project: String, Launch, _ folder: String) async -> UUID?
        /// Types a prompt once the tab can take it. Whether the agent has it.
        var deliver: (UUID, String) async -> Bool
        /// Whether the tab is there, its agent running or not, and still runs in the landing worktree. A tab
        /// restored while that folder was gone runs in the main checkout, and must not settle a merge there.
        var exists: (UUID) -> Bool
        /// Whether the tab's agent is known to have ended. False when that cannot be told.
        var ended: (UUID) -> Bool
        /// nil while no agent is known to run in the tab, so also for a moment after the app starts.
        var status: (UUID) -> SessionStatus?
        /// Tells a tab something, its agent at work or not. Whether it has it.
        var tell: (UUID, String) async -> Bool = { _, _ in false }
        /// All tabs whose agent runs in a folder, also one that this no longer knows.
        var tabs: (_ folder: String) -> [UUID] = { _ in [] }
        var name: (UUID) -> String? = { _ in nil }
        /// Whether a tab's agent works, or a command that it left in the background.
        var isAtWork: (UUID) -> Bool = { _ in false }
        /// When a tab's agent last began or ended a turn.
        var lastActive: (UUID) -> Date? = { _ in nil }
        /// Closes a tab so that its conversation can be reopened.
        var close: (UUID) -> Void
        /// What the project's rules say for the kind `integrate`; nil when none matches.
        var route: (String) -> ModelRef?
        /// Whether Codex runs with full access in a project. Any other sandbox keeps the git folder read-only,
        /// and `git add` writes there.
        var codexHasFullAccess: (String) -> Bool
        /// The folders that a project's questions name outside its landing worktree: the one with the logs.
        var readable: (String) -> [String]
        /// The landing as it is now; nil when there is none.
        var run: (UUID) -> LandingRun?
        /// The work on each side that touched these files.
        var sides: (LandingRun, [String]) async -> (main: LandingPrompt.Side, branch: LandingPrompt.Side)
        /// The tasks of the branch that this landing brings.
        var tasks: (LandingRun) async -> [TaskDetail]
    }

    /// A landing that will get no answer, and why, worded to follow "Landing stopped: ".
    struct Stopped: Equatable {
        var run: UUID
        var reason: String
    }

    fileprivate struct Question: Codable, Equatable {
        var run: UUID
        /// `LandingRun.question`.
        var about: String
        var askedAt: Date
        var nudged = false
        /// What it said after `BLOCKED:`.
        var blocked: String?
        /// What it said after `WAITING:`. Not a block: its limits are the silent one's.
        var waits: String?
        /// `LandingPrompt.over`, from when it was asked: the landing can be gone once that is needed.
        var over: String?
    }
    /// A tab at work in the landing folder.
    struct Worker: Equatable {
        var session: UUID
        var name: String
    }
    fileprivate struct Tab: Codable, Equatable {
        var session: UUID
        var question: Question?
        /// What it was not told yet: that its question is over, and that it changes nothing more.
        var over: String?
        /// The project's last branch has landed, so the tab closes as soon as its agent is idle.
        var retiring = false
    }
    fileprivate struct File: Codable { var v = 1; var projects: [String: Tab] }

    private let url: URL
    private let inputs: Inputs
    private let now: () -> Date
    private var tabs: [String: Tab] = [:]
    /// Project → since when its Integrator has not worked. Not saved: the app was not there to see it
    /// work before a restart, so the wait starts again.
    private var quiet: [String: Date] = [:]
    /// Project → the last question on its way, so that two never open two tabs.
    private var asking: [String: Task<Bool, Never>] = [:]
    private var refusals: [String: String] = [:]
    /// Projects whose tab is being opened or is getting a question. Until it has that, nothing it says is an
    /// answer, and it is neither reported nor closed.
    private var delivering: Set<String> = []
    /// Projects whose tab is being told that its question is over.
    private var telling: Set<String> = []
    /// Projects whose tab is being reminded of its question.
    private var reminding: Set<String> = []
    /// Project → when its tab was last told something that no landing waits for, and how often that failed.
    private var toldAt: [String: Date] = [:]
    private var untold: [String: Int] = [:]
    /// How long after a message a tab counts as at work, until its status says so itself.
    private static let wakesWithin: TimeInterval = 60
    /// Passes after which an idle tab that takes no message is closed.
    private static let mostUntold = 3
    private var isLoaded = false
    private let startedAt: Date
    /// Project → when tabs were opened since one last took a question.
    private var opened: [String: [Date]] = [:]

    /// `root` is the folder `swarms.json` is in.
    init(root: URL, inputs: Inputs, now: @escaping () -> Date = Date.init) {
        url = root.appendingPathComponent("landings/agents.json")
        self.inputs = inputs
        self.now = now
        startedAt = now()
    }

    func load() {
        guard !isLoaded else { return }
        isLoaded = true
        guard let data = try? Data(contentsOf: url) else { return }
        do { tabs = try JSONDecoder().decode(File.self, from: data).projects } catch {
            // It costs a tab that nobody closes, and the next question opens another.
            Self.logger.error("agents.json did not decode: \(String(describing: error), privacy: .public)")
        }
    }

    func isIntegrator(_ session: UUID, project: String) -> Bool { tabs[project]?.session == session }

    /// The tabs with an open question, for what they said while the app was not there to hear it.
    var waiting: [UUID] { tabs.values.filter { $0.question != nil }.map(\.session) }

    func answered(project: String) {
        guard tabs[project]?.question != nil else { return }
        tabs[project]?.question = nil
        save()
    }

    func atWork(project: String) -> Worker? { atWork(project: project, isSure: false) }

    func atWorkForSure(project: String) -> Worker? { atWork(project: project, isSure: true) }

    private func atWork(project: String, isSure: Bool) -> Worker? {
        for session in ([tabs[project]?.session].compactMap { $0 } + inputs.tabs(LaneNames.landing(checkout: project))) { noteFirstStatus(session) }
        let known = tabs[project]?.session
        // One that is getting a message is about to work, and so is one that still has to get it: told in the
        // middle of the next landing's tests, it would begin a turn under them.
        if delivering.contains(project) { return known.map { Worker(session: $0, name: name($0)) } ?? Worker(session: UUID(), name: "Integrator") }
        if let known, let tab = tabs[project], isUsable(known), reminding.contains(project) || isOwedWord(tab) || toldAt[project].map({ now().timeIntervalSince($0) < Self.wakesWithin }) == true {
            return Worker(session: known, name: name(known))
        }
        return ([known].compactMap { $0 } + inputs.tabs(LaneNames.landing(checkout: project))).first(where: { isWorking($0, isSure: isSure) })
            .map { Worker(session: $0, name: name($0)) }
    }

    func wasAtWork(project: String, since: Date) -> Worker? {
        if let worker = atWork(project: project) { return worker }
        return ([tabs[project]?.session].compactMap { $0 } + inputs.tabs(LaneNames.landing(checkout: project))).first { session in
            noteFirstStatus(session)
            // After the stamp that its first status got: a restored tab is stamped at the start, and that is no turn.
            guard let first = firstStamp[session], let stamp = inputs.lastActive(session) else { return false }
            return stamp >= since && stamp > first
        }.map { Worker(session: $0, name: name($0)) }
    }

    /// Tab → the stamp that it had when its first status was seen.
    private var firstStamp: [UUID: Date] = [:]

    private func noteFirstStatus(_ session: UUID) {
        guard firstStamp[session] == nil, inputs.status(session) != nil else { return }
        firstStamp[session] = inputs.lastActive(session) ?? .distantPast
    }

    /// Whether it still has to hear that its question is over.
    private func isOwedWord(_ tab: Tab) -> Bool { tab.over != nil || (tab.question != nil && openQuestion(tab) == nil) }

    private func name(_ session: UUID) -> String { inputs.name(session) ?? "Integrator" }

    /// How long after the app started a tab that has said nothing yet may still turn out to work.
    private static let knownAfter: TimeInterval = 120

    private func isWorking(_ session: UUID, isSure: Bool = false) -> Bool {
        guard isUsable(session) else { return false }
        if inputs.isAtWork(session) { return true }
        switch inputs.status(session)?.activity {
        case .busy: return true
        // It goes on once somebody answers its dialog. At the trust screen it has not begun.
        case .waiting: return !asksForTrust(session)
        case nil: return !isSure && now().timeIntervalSince(startedAt) < Self.knownAfter
        default: return false
        }
    }

    /// Why the project's last `ask` answered false, worded as `Stopped.reason`.
    func refusal(project: String) -> String? { refusals[project] }

    // MARK: Asking

    /// `run` must already be in `conflict` or `triage`. A question that is still open is not put twice,
    /// so a landing that goes on after a restart can simply ask.
    func ask(_ ask: LandingAsk, run: LandingRun) async -> Bool {
        let before = asking[run.project]
        let mine = Task { () -> Bool in
            _ = await before?.value
            return await put(ask, run)
        }
        asking[run.project] = mine
        return await mine.value
    }

    private func put(_ ask: LandingAsk, _ run: LandingRun) async -> Bool {
        let project = run.project
        refusals[project] = nil
        guard let about = run.question else { return refuse(project, "there was nothing to ask the Integrator") }
        if let tab = tabs[project], let open = tab.question, open.run == run.id, open.about == about, isUsable(tab.session) { return true }
        delivering.insert(project)
        defer { delivering.remove(project) }
        tabs[project]?.question = nil
        // The next question says so itself.
        tabs[project]?.over = nil
        let prompt = await text(ask, run)
        // Twice at most: a tab whose agent has ended takes no prompt, and gets no second chance.
        while true {
            // Looked at again after every wait: the landing can be halted or go on without an answer.
            guard isWanted(run, about) else { return refuse(project, Self.over) }
            let known = tabs[project].flatMap { isUsable($0.session) ? $0.session : nil }
            let session: UUID
            if let known { session = known } else if let new = await openTab(project) { session = new } else { return false }
            guard isWanted(run, about) else { return refuse(project, Self.over) }
            // Return would answer that screen, and its first choice is to leave.
            if asksForTrust(session) { return refuse(project, Self.trust) }
            if await inputs.deliver(session, prompt) {
                opened[project] = nil
                guard isWanted(run, about) else {
                    _ = await inputs.deliver(session, LandingPrompt.over(run))
                    toldAt[project] = now()
                    return refuse(project, Self.over)
                }
                tabs[project] = Tab(session: session, question: Question(run: run.id, about: about, askedAt: now(), over: LandingPrompt.over(run)))
                quiet[project] = now()
                save()
                return true
            }
            if asksForTrust(session) { return refuse(project, Self.trust) }
            guard known != nil, inputs.status(session) == nil else {
                return refuse(project, "the Integrator's tab did not take the question")
            }
            tabs[project] = nil
        }
    }

    private func isUsable(_ session: UUID) -> Bool { inputs.exists(session) && !inputs.ended(session) }

    private func isWanted(_ run: LandingRun, _ about: String) -> Bool { inputs.run(run.id)?.question == about }

    private static let over = "the question was over before the Integrator had it"
    private static let trust = "the Integrator's tab asks whether you trust its folder. Answer it there, then retry"

    private func refuse(_ project: String, _ why: String) -> Bool {
        refusals[project] = why
        return false
    }

    /// nil, with the reason in `refusals`, when there is no tab to use.
    private func openTab(_ project: String) async -> UUID? {
        let recent = (opened[project] ?? []).filter { now().timeIntervalSince($0) < 60 * 60 }
        guard recent.count < Self.mostOpened else {
            _ = refuse(project, "\(recent.count) tabs for the Integrator took no question in the last hour. See why its agent does not start, then retry later")
            return nil
        }
        var launch = inputs.route(project).map { Launch(agent: $0.agent, overrides: LaunchOverrides(model: $0.model, knobs: $0.knobs)) } ?? .claude
        // Nobody would hear agy's `BLOCKED:`, which is how the Integrator says that it cannot tell.
        if !AgentOutputScan.reads(launch.agent) || (launch.agent == .codex && !inputs.codexHasFullAccess(project)) { launch = .claude }
        if launch.agent == .claude { launch.readable = inputs.readable(project) }
        guard let session = await inputs.open(project, launch, LaneNames.landing(checkout: project)) else {
            _ = refuse(project, "Flight Deck could not open a tab for the Integrator")
            return nil
        }
        opened[project] = recent + [now()]
        guard inputs.exists(session) else {
            inputs.close(session)
            _ = refuse(project, "the Integrator's tab did not open in the landing folder")
            return nil
        }
        tabs[project] = Tab(session: session)
        save()
        return session
    }

    private func text(_ ask: LandingAsk, _ run: LandingRun) async -> String {
        switch ask {
        case .conflict(let files):
            let sides = await inputs.sides(run, files)
            return LandingPrompt.conflict(run, files: files, main: sides.main, branch: sides.branch)
        case .failed(let logs, let main, let failures, let undecided):
            let tasks = await inputs.tasks(run)
            let read = await Task.detached { (logs.map(Self.log), main.map(Self.log)) }.value
            return LandingPrompt.failure(run, logs: read.0, mainLog: read.1, failures: failures, tasks: tasks, undecided: undecided)
        }
    }

    /// A log can be many megabytes.
    private nonisolated static func log(_ url: URL) -> LandingPrompt.Log {
        var tail = ""
        if let file = try? FileHandle(forReadingFrom: url) {
            defer { try? file.close() }
            let size = (try? file.seekToEnd()) ?? 0
            let start = size > UInt64(tailBytes) ? size - UInt64(tailBytes) : 0
            try? file.seek(toOffset: start)
            tail = String(decoding: (try? file.readToEnd()) ?? Data(), as: UTF8.self)
            // The first line of what was read began before it.
            if start > 0, let end = tail.firstIndex(where: \.isNewline) { tail = String(tail[tail.index(after: end)...]) }
        }
        return LandingPrompt.Log(path: url.path, tail: tail)
    }

    // MARK: Waiting

    /// What the tab's agent said. Called for every tab, so it does nothing for one with no open question.
    func heard(_ signals: [AgentOutputSignal], from session: UUID) {
        guard let project = tabs.first(where: { $0.value.session == session })?.key, var question = tabs[project]?.question else { return }
        for signal in signals {
            switch signal {
            // One line on the intake's card.
            case .blocked(let why): question.blocked = LockText.shown(String(why.prefix(400)))
            // The Integrator is not woken for other work (`BlockedAgentWaker` wakes swarm agents only), so it is
            // no reason to give up at once, and the card says it when the limits are over.
            case .waiting(let why): question.waits = LockText.shown(String(why.prefix(400)))
            // It went on past it.
            case .spoke: question.blocked = nil; question.waits = nil
            case .guardBlock, .blockerForm, .need: break
            }
        }
        guard question != tabs[project]?.question else { return }
        tabs[project]?.question = question
        save()
    }

    /// The landings whose Integrator will not answer. Each is reported once. Also reminds a quiet one,
    /// and closes the tabs that `retire` had to leave open.
    func pass() -> [Stopped] {
        let before = tabs
        var stopped: [Stopped] = []
        for (project, tab) in before where !delivering.contains(project) {
            let open = openQuestion(tab)
            // Over, and not by its answer (`answered`).
            if open == nil, let question = tab.question { end(project, question) }
            guard inputs.exists(tab.session) else {
                if let open { stopped.append(Stopped(run: open.run.id, reason: "the Integrator's tab was closed before it answered")) }
                tabs[project] = nil
                continue
            }
            guard let open else {
                if tab.retiring { closeIfIdle(project) }
                // Nothing is left to close: what remains is a shell, with the end of the conversation above it.
                if tab.retiring, inputs.ended(tab.session) { tabs[project] = nil }
                continue
            }
            if let reason = reason(project, tab.session, open.question) {
                stopped.append(Stopped(run: open.run.id, reason: reason))
                end(project, open.question)
            } else if !open.question.nudged, isQuiet(project, for: Self.nudgeAfter), inputs.status(tab.session)?.activity == .idle {
                tabs[project]?.question?.nudged = true
                remind(project, open.question)
            }
        }
        if tabs != before { save() }
        tellOver()
        return stopped
    }

    private func end(_ project: String, _ question: Question) {
        tabs[project]?.question = nil
        tabs[project]?.over = question.over
    }

    /// Once to each, at the next pass again if it did not arrive.
    private func tellOver() {
        for (project, tab) in tabs where !telling.contains(project) && !delivering.contains(project) {
            guard let text = tab.over else { continue }
            guard isUsable(tab.session) else { tabs[project]?.over = nil; save(); continue }
            telling.insert(project)
            Task {
                let has = await inputs.tell(tab.session, text)
                telling.remove(project)
                guard tabs[project]?.session == tab.session, tabs[project]?.over == text else { return }
                untold[project] = has ? nil : untold[project, default: 0] + 1
                if has {
                    toldAt[project] = now()
                    tabs[project]?.over = nil
                } else if untold[project, default: 0] >= Self.mostUntold, !isWorking(tab.session) {
                    // It sleeps, or takes nothing. Closed, it cannot begin again either, and the folder is free.
                    untold[project] = nil
                    tabs[project] = nil
                    inputs.close(tab.session)
                }
                save()
            }
        }
    }

    private func remind(_ project: String, _ question: Question) {
        Task {
            // It can have answered since. Until this is typed, the folder is not free (`atWork`).
            guard !delivering.contains(project), let tab = tabs[project], let open = openQuestion(tab), open.question.run == question.run,
                  open.question.about == question.about, inputs.status(tab.session)?.activity == .idle else { return }
            reminding.insert(project)
            _ = await inputs.deliver(tab.session, LandingPrompt.nudge(open.run))
            reminding.remove(project)
            toldAt[project] = now()
        }
    }

    /// The tab's question with its landing, if that landing still waits for the answer.
    private func openQuestion(_ tab: Tab) -> (run: LandingRun, question: Question)? {
        guard let question = tab.question, let run = inputs.run(question.run), run.question == question.about else { return nil }
        return (run, question)
    }

    /// Why no answer will come, or nil while one still can.
    private func reason(_ project: String, _ session: UUID, _ question: Question) -> String? {
        let status = inputs.status(session), blocked = question.blocked.map { "the Integrator cannot settle it: \($0)" }
        // Before anything else: an agent can work for ever on what it cannot do.
        if now().timeIntervalSince(question.askedAt) >= Self.longest { return blocked ?? "the Integrator gave no answer for 2 hours" }
        if inputs.ended(session) { return blocked ?? "the Integrator's agent ended before it answered" }
        if status?.activity == .busy {
            quiet[project] = now()
            return nil
        }
        if let blocked { return blocked }
        if asksForTrust(session) { return Self.trust }
        guard isQuiet(project, for: Self.giveUpAfter) else { return nil }
        let waits = question.waits.map { ". It said that it waits: \($0)" } ?? ""
        return (status?.activity == .waiting ? "the Integrator's tab has waited 30 minutes for you" : "the Integrator gave no answer for 30 minutes") + waits
    }

    private func isQuiet(_ project: String, for time: TimeInterval) -> Bool {
        let since = quiet[project] ?? now()
        quiet[project] = since
        return now().timeIntervalSince(since) >= time
    }

    private func asksForTrust(_ session: UUID) -> Bool {
        let status = inputs.status(session)
        return status?.activity == .waiting && status?.waitingFor == "folder trust"
    }

    // MARK: Closing

    /// The project's last branch has landed. A tab at work is closed by a later `pass`.
    func retire(project: String) {
        guard tabs[project] != nil else { return }
        tabs[project]?.retiring = true
        closeIfIdle(project)
        save()
    }

    private func closeIfIdle(_ project: String) {
        guard !delivering.contains(project), let tab = tabs[project], openQuestion(tab) == nil, inputs.status(tab.session)?.activity == .idle else { return }
        tabs[project] = nil
        inputs.close(tab.session)
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(File(projects: tabs)).write(to: url, options: .atomic)
        } catch {
            Self.logger.error("could not save agents.json: \(String(describing: error), privacy: .public)")
        }
    }
}

// A field that is missing must not lose the tab, nor one bad entry the others: the next question would open
// a second tab for that project.
extension LandingAgent.Question {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let run = try c.decodeIfPresent(UUID.self, forKey: .run), let about = try c.decodeIfPresent(String.self, forKey: .about) else {
            throw DecodingError.dataCorrupted(.init(codingPath: c.codingPath, debugDescription: "a question about nothing"))
        }
        self.init(run: run, about: about, askedAt: try c.decodeIfPresent(Date.self, forKey: .askedAt) ?? Date(),
                  nudged: try c.decodeIfPresent(Bool.self, forKey: .nudged) ?? false,
                  blocked: try c.decodeIfPresent(String.self, forKey: .blocked), waits: try c.decodeIfPresent(String.self, forKey: .waits),
                  over: try c.decodeIfPresent(String.self, forKey: .over))
    }
}

extension LandingAgent.Tab {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let session = try c.decodeIfPresent(UUID.self, forKey: .session) else {
            throw DecodingError.dataCorrupted(.init(codingPath: c.codingPath, debugDescription: "no session"))
        }
        // A question that cannot be read is asked again.
        self.init(session: session, question: (try? c.decodeIfPresent(LandingAgent.Question.self, forKey: .question)) ?? nil,
                  over: (try? c.decodeIfPresent(String.self, forKey: .over)) ?? nil,
                  retiring: try c.decodeIfPresent(Bool.self, forKey: .retiring) ?? false)
    }
}

extension LandingAgent.File {
    private struct Entry: Decodable {
        let tab: LandingAgent.Tab?
        init(from decoder: Decoder) throws { tab = try? LandingAgent.Tab(from: decoder) }
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(v: try c.decodeIfPresent(Int.self, forKey: .v) ?? 1,
                  projects: (try c.decodeIfPresent([String: Entry].self, forKey: .projects) ?? [:]).compactMapValues(\.tab))
    }
}
