import Foundation
import IntakeKit
import OSLog

/// The Integrator: one agent tab per project, opened in the project's landing worktree when a landing
/// first needs judgment, and asked again for the next one. It answers through `flightdeck landing …`,
/// which the landing service handles. This only asks, and notices when no answer will come.
@MainActor
final class LandingAgent: LandingHelper {
    static let nudgeAfter: TimeInterval = 15 * 60
    static let giveUpAfter: TimeInterval = 30 * 60
    /// Bytes read from the end of a log. The prompt shows far fewer.
    private nonisolated static let tailBytes = 16_384
    private static let logger = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "landing")

    /// The agent to open, and how.
    struct Launch: Equatable {
        var agent: AgentID
        var overrides: LaunchOverrides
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
        /// nil while no agent runs in the tab.
        var status: (UUID) -> SessionStatus?
        /// Closes a tab so that its conversation can be reopened.
        var close: (UUID) -> Void
        /// What the project's rules say for the kind `integrate`; nil when none matches.
        var route: (String) -> ModelRef?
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

    private struct Question: Codable, Equatable {
        var run: UUID
        /// `LandingRun.question`.
        var about: String
        var askedAt: Date
        var nudged = false
        /// What it said after `BLOCKED:`.
        var blocked: String?
    }
    private struct Tab: Codable, Equatable {
        var session: UUID
        var question: Question?
        /// The project's last branch has landed, so the tab closes as soon as its agent is idle.
        var retiring = false
    }
    private struct File: Codable { var v = 1; var projects: [String: Tab] }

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

    /// `root` is the folder `swarms.json` is in.
    init(root: URL, inputs: Inputs, now: @escaping () -> Date = Date.init) {
        url = root.appendingPathComponent("landings/agents.json")
        self.inputs = inputs
        self.now = now
        guard let data = try? Data(contentsOf: url) else { return }
        do { tabs = try JSONDecoder().decode(File.self, from: data).projects } catch {
            // It costs a tab that nobody closes, and the next question opens another.
            Self.logger.error("agents.json did not decode: \(String(describing: error), privacy: .public)")
        }
    }

    func isIntegrator(_ session: UUID, project: String) -> Bool { tabs[project]?.session == session }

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
        if let tab = tabs[project], let open = tab.question, open.run == run.id, open.about == about, inputs.exists(tab.session) { return true }
        let prompt = await text(ask, run)
        // Twice at most: a tab whose agent has ended takes no prompt, and gets no second chance.
        while true {
            let known = tabs[project].flatMap { inputs.exists($0.session) ? $0.session : nil }
            let session: UUID
            if let known { session = known } else if let new = await openTab(project) { session = new } else {
                return refuse(project, "Flight Deck could not open a tab for the Integrator")
            }
            // Return would answer that screen, and its first choice is to leave.
            if asksForTrust(session) { return refuse(project, Self.trust) }
            // In memory before it is typed, for an answer that comes at once. On disk only after: a
            // restart in between must ask again.
            tabs[project] = Tab(session: session, question: Question(run: run.id, about: about, askedAt: now()))
            quiet[project] = now()
            if await inputs.deliver(session, prompt) {
                save()
                return true
            }
            tabs[project]?.question = nil
            if asksForTrust(session) { return refuse(project, Self.trust) }
            guard known != nil, inputs.status(session) == nil else {
                return refuse(project, "the Integrator's tab did not take the question")
            }
            tabs[project] = nil
        }
    }

    private static let trust = "the Integrator's tab asks whether you trust its folder. Answer it there, then retry"

    private func refuse(_ project: String, _ why: String) -> Bool {
        refusals[project] = why
        return false
    }

    private func openTab(_ project: String) async -> UUID? {
        var launch = inputs.route(project).map { Launch(agent: $0.agent, overrides: LaunchOverrides(model: $0.model, knobs: $0.knobs)) } ?? .claude
        // Nobody would hear its `BLOCKED:`, which is how the Integrator says that it cannot tell.
        if !AgentOutputScan.reads(launch.agent) { launch = .claude }
        guard let session = await inputs.open(project, launch, LaneNames.landing(checkout: project)), inputs.exists(session) else { return nil }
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
            // It went on past it.
            case .spoke: question.blocked = nil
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
        for (project, tab) in before {
            let open = openQuestion(tab)
            // Answered, or over in another way.
            if open == nil { tabs[project]?.question = nil }
            guard inputs.exists(tab.session) else {
                if let open { stopped.append(Stopped(run: open.run.id, reason: "the Integrator's tab was closed before it answered")) }
                tabs[project] = nil
                continue
            }
            guard let open else {
                if tab.retiring { closeIfIdle(project) }
                continue
            }
            if let reason = reason(project, tab.session, open.question) {
                stopped.append(Stopped(run: open.run.id, reason: reason))
                tabs[project]?.question = nil
            } else if !open.question.nudged, isQuiet(project, for: Self.nudgeAfter), inputs.status(tab.session)?.activity == .idle {
                tabs[project]?.question?.nudged = true
                Task { _ = await inputs.deliver(tab.session, LandingPrompt.nudge(open.run)) }
            }
        }
        if tabs != before { save() }
        return stopped
    }

    /// The tab's question with its landing, if that landing still waits for the answer.
    private func openQuestion(_ tab: Tab) -> (run: LandingRun, question: Question)? {
        guard let question = tab.question, let run = inputs.run(question.run), run.question == question.about else { return nil }
        return (run, question)
    }

    /// Why no answer will come, or nil while one still can.
    private func reason(_ project: String, _ session: UUID, _ question: Question) -> String? {
        let status = inputs.status(session)
        if status?.activity == .busy {
            quiet[project] = now()
            return nil
        }
        if let blocked = question.blocked { return "the Integrator cannot settle it: \(blocked)" }
        if asksForTrust(session) { return Self.trust }
        guard isQuiet(project, for: Self.giveUpAfter) else { return nil }
        return status?.activity == .waiting ? "the Integrator's tab has waited 30 minutes for you" : "the Integrator gave no answer for 30 minutes"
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
        guard let tab = tabs[project], openQuestion(tab) == nil, inputs.status(tab.session)?.activity == .idle else { return }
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
