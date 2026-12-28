import FleetKit
import Foundation
import IntakeKit

/// What the app's Integrator tab does, on a server.
///
/// Failed tests need no judgment here: a lane lands one task at a time, so a branch that fails tests which main
/// passes was broken by that task, and it goes back to its lane with the end of the log. Only a merge conflict is
/// put to a worker.
@MainActor
final class FactoryIntegrator: LandingIntegrator {
    /// After this many a person has to look: an agent that failed the same tests so often will fail them again.
    static let mostSentBack = 5

    private let mailbox: Mailbox
    weak var landings: LandingService?
    /// The tasks that a landing brings.
    var tasks: (LandingRun) -> [String] = { _ in [] }
    var sentBack: (_ task: String) -> Int = { _ in 0 }
    var note: (_ tasks: [String], _ failures: [String]) -> Void = { _, _ in }
    private var refusals: [String: String] = [:]
    private var questions: [UUID: String] = [:]

    init(mailbox: Mailbox) { self.mailbox = mailbox }

    private static func id(_ run: LandingRun) -> String { "merge-\(run.id.uuidString.prefix(8))-\(run.question ?? "")".lowercased() }

    func ask(_ ask: LandingAsk, run: LandingRun) async -> Bool {
        switch ask {
        case .failed(_, _, let failures, _):
            let tasks = tasks(run)
            guard !tasks.isEmpty else { refusals[run.project] = "its tests fail, and no task of it is known"; return false }
            if let often = tasks.first(where: { sentBack($0) >= Self.mostSentBack }) {
                refusals[run.project] = "\(often) was sent back \(Self.mostSentBack) times and its tests still fail"
                return false
            }
            // Aside: the landing waits for this function, and answers no request meanwhile.
            Task { [weak self] in
                let text = failures.isEmpty ? "The project's tests fail with this work, and pass on main without it." : "These tests fail with this work, and not on main: "
                    + failures.prefix(20).joined(separator: ", ")
                let reply = await self?.landings?.handle(.init(op: WireLandingRequest.Op.blame, intake: run.intake.uuidString, tasks: tasks, text: text,
                                                               about: run.question), caller: .human)
                if reply?.status == "ok" { self?.note(tasks, failures) }
            }
            return true
        case .conflict(let files):
            let id = Self.id(run), folder = LaneNames.landing(checkout: run.project)
            guard !(mailbox.jobs(.open) + mailbox.jobs(.taken)).contains(where: { $0.id == id }) else { return true }
            questions[run.id] = id
            let prompt = """
                Settle a merge conflict. In \(folder), main is merged with the branch \(run.branch) (\(run.title)), and git could not merge these files:
                \(files.map { "- " + $0 }.joined(separator: "\n"))

                Keep what both sides meant: `git log --oneline HEAD` and `git log --oneline MERGE_HEAD` show the two histories. Change nothing else.
                Run `git add` on each file that you settled. Do not commit, and switch no branch: the factory makes the merge commit and runs the project's tests on it.
                Then run `fd-factory worker done \(id)`. If you cannot settle it, run `fd-factory worker fail \(id) --reason "<why>"`.
                """
            do {
                try mailbox.post(.init(id: id, kind: .integrate, task: id, title: "Merge \(run.title)", project: run.project, worktree: folder, branch: run.branch,
                                       prompt: prompt, createdAt: Date()))
                return true
            } catch { refusals[run.project] = "the mailbox cannot be written: \(error)"; return false }
        }
    }

    /// A worker finished a merge. The reason it does not count, or nil.
    func finished(_ job: Mailbox.Job) async -> String? {
        guard let run = landings?.projects.values.flatMap(\.book.runs).first(where: { $0.stage == .conflict && Self.id($0) == job.id }) else { return nil }
        guard job.report?.ok == true else {
            landings?.projects.values.first { $0.run(run.id) != nil }?.noAnswer(.init(run: run.id, reason: job.report?.text ?? "a worker could not settle the merge"))
            return nil
        }
        let reply = await landings?.handle(.init(op: WireLandingRequest.Op.resolved, intake: run.intake.uuidString, about: run.question), caller: .human)
        return reply?.status == "ok" ? nil : reply?.text ?? "the landing is gone"
    }

    func refusal(project: String) -> String? { refusals[project] }
    func atWork(project: String) -> LandingAgent.Worker? {
        // One that is still open changes nothing in the folder.
        mailbox.jobs(.taken).first { $0.kind == .integrate && $0.project == project }.map { .init(session: UUID(), name: $0.worker ?? "a worker") }
    }
    func wasAtWork(project: String, since: Date) -> LandingAgent.Worker? { atWork(project: project) }
    func retire(project: String) { mailbox.withdraw { $0.kind == .integrate && $0.project == project } }

    // An answer comes through `finished`, never from a tab.
    func isIntegrator(_ session: UUID, project: String) -> Bool { false }
    func pass() -> [LandingAgent.Stopped] { [] }
    func heard(_ signals: [AgentOutputSignal], from session: UUID) {}
    var waiting: [UUID] { [] }
    func load() {}
    func answered(project: String) {}
}
