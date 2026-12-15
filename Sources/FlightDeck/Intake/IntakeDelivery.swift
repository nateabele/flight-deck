import Foundation
import CryptoKit
import IntakeKit

/// Carries out the `DeliveryAction`s `DeliveryPlanner` produces: it runs `br`, and calls back into
/// the app to reach a live tab. Every side effect this type performs is a *warning* on failure,
/// never a thrown error — a release that already happened must not roll back because a message to
/// one holder didn't land.
///
/// A holder is never missed in silence. What its tab did not take goes on the task as a comment,
/// and a comment that could not be written is a warning on the release.
struct IntakeDelivery {
    let runner: FlywheelProcessRunner
    let brPath: String
    /// `(agentName, text, token) -> Bool`: types a prompt into the agent's tab. False unless the
    /// agent has it: one still waiting to be typed may expire, or go with the app.
    let inject: (String, String, UUID) async -> Bool
    /// `(agentName, text) -> Bool`: tells the agent without interrupting it.
    let notice: (String, String) async -> Bool
    /// Frees the file locks of a task taken back from its holder.
    let releaseLocks: (String) -> Void

    init(
        runner: FlywheelProcessRunner = SystemFlywheelProcessRunner(),
        brPath: String = "br",
        inject: @escaping (String, String, UUID) async -> Bool,
        notice: @escaping (String, String) async -> Bool,
        releaseLocks: @escaping (String) -> Void
    ) {
        self.runner = runner
        self.brPath = brPath
        self.inject = inject
        self.notice = notice
        self.releaseLocks = releaseLocks
    }

    /// Deterministic per (intake, bead) so a retried release re-injects the identical token —
    /// `submitPrompt` treats a repeat as `.duplicate` rather than typing the prompt twice.
    static func injectToken(intake: UUID, bead: String) -> UUID {
        let d = Array(SHA256.hash(data: Data("\(intake.uuidString)|\(bead)".utf8)))
        return UUID(uuid: (d[0], d[1], d[2], d[3], d[4], d[5], d[6], d[7],
                           d[8], d[9], d[10], d[11], d[12], d[13], d[14], d[15]))
    }

    /// What became of each task the release meant to take back.
    struct Reclaims {
        enum Outcome {
            case reclaimed
            /// Not attempted: the task is no longer in progress under the holder the plan names.
            case movedOn(String)
            /// The task could not be read, or the `br update` failed.
            case failed
        }
        fileprivate struct Key: Hashable { let bead, agent: String }
        fileprivate var outcomes: [Key: Outcome] = [:]
        fileprivate(set) var warnings: [String] = []
    }

    /// How many holders are told at once.
    private static let holdersAtOnce = 8

    /// Takes back every task the plan says to, each once, and before anyone is told anything: a
    /// message can wait seconds on a tab, and a task can be finished or change hands meanwhile.
    ///
    /// `br` has no conditional update, so the holder is read immediately before each one. A task
    /// that is not still in progress under that holder is left alone, locks and all: reopening it
    /// would undo finished work, or take it from an agent the release never meant.
    @MainActor
    func reclaim(_ actions: [DeliveryAction], project: String, intakeID: UUID) async -> Reclaims {
        var result = Reclaims()
        for case .reclaim(let bead, let agent, _) in actions {
            let key = Reclaims.Key(bead: bead, agent: agent)
            guard result.outcomes[key] == nil else { continue }
            func leave(_ outcome: Reclaims.Outcome, _ why: String) {
                result.outcomes[key] = outcome
                result.warnings.append("\(bead) was not taken back from \(agent): \(why)")
            }
            switch await br(["show", bead, "--json"], project) {
            case .failure(let failure):
                leave(.failed, "br show \(failure.message)")
            case .success(let stdout):
                guard let task = SwarmTaskDecoding.detail(Data(stdout.utf8)), task.id == bead, task.status != "unknown" else {
                    leave(.failed, "its state could not be read")
                    continue
                }
                guard task.status == "in_progress", task.assignee == agent else {
                    let state = task.status != "in_progress" ? "now \(task.status)" : "now held by \(task.assignee ?? "no one")"
                    leave(.movedOn(state), "it is \(state)")
                    continue
                }
                let update = ["update", bead, "--status", "open", "--assignee", "", "--actor", Self.actor(intakeID)]
                if case .failure(let failure) = await br(update, project) {
                    leave(.failed, "br update \(failure.message)")
                } else {
                    result.outcomes[key] = .reclaimed
                    releaseLocks(bead)
                }
            }
        }
        return result
    }

    /// Tells each holder, after `reclaim`. Holders are told side by side, so one blocked tab does
    /// not hold up the rest; one holder's messages go in order.
    @MainActor
    func tell(_ actions: [DeliveryAction], after reclaims: Reclaims, project: String, intakeID: UUID) async -> [String] {
        // How many injects each task has had: a second is another message, not a retry.
        var injects: [String: Int] = [:]
        var holders: [String] = []
        var messages: [String: [(action: DeliveryAction, token: UUID)]] = [:]
        for action in actions {
            var token = UUID()
            if case .inject(_, let bead, _) = action {
                let nth = injects[bead, default: 0]
                injects[bead] = nth + 1
                token = Self.injectToken(intake: intakeID, bead: nth == 0 ? bead : "\(bead)#\(nth)")
            }
            if messages[action.agent] == nil { holders.append(action.agent) }
            messages[action.agent, default: []].append((action, token))
        }

        let queues = holders.map { messages[$0] ?? [] }
        return await withTaskGroup(of: (Int, [String]).self) { group in
            func add(_ n: Int) {
                group.addTask { @MainActor in (n, await tell(queues[n], after: reclaims, project: project, intakeID: intakeID)) }
            }
            var next = min(Self.holdersAtOnce, queues.count)
            for n in 0..<next { add(n) }
            var warnings = [[String]](repeating: [], count: queues.count)
            while let (n, said) = await group.next() {
                warnings[n] = said
                if next < queues.count { add(next); next += 1 }
            }
            return warnings.flatMap { $0 }
        }
    }

    /// One holder's messages, in order.
    @MainActor
    private func tell(_ messages: [(action: DeliveryAction, token: UUID)], after reclaims: Reclaims,
                      project: String, intakeID: UUID) async -> [String] {
        var warnings: [String] = []
        // Each task whose reclaim is planned and whose stop-work is the next inject about it.
        var stopping: [String: String] = [:]
        for (action, token) in messages {
            let bead = action.bead, agent = action.agent
            var untold: String?
            switch action {
            case .reclaim(_, _, let reason):
                stopping[bead] = reason
            case .inject(_, _, let planned):
                var text = planned
                // The planner words a stop-work as if its reclaim worked.
                if let reason = stopping.removeValue(forKey: bead) {
                    switch reclaims.outcomes[.init(bead: bead, agent: agent)] {
                    case .reclaimed: break
                    case .movedOn(let state): text = DeliveryPlanner.movedOn(bead: bead, reason: reason, state: state)
                    case .failed, nil: text = DeliveryPlanner.notReclaimed(bead: bead, reason: reason)
                    }
                }
                if await !inject(agent, text, token) { untold = text }
            case .notice(_, _, let text):
                if await !notice(agent, text) { untold = text }
            case .comment(_, _, let text):
                untold = text
            }
            guard let untold else { continue }
            let comment = ["comments", "add", bead, DeliveryPlanner.asComment(untold, for: agent), "--actor", Self.actor(intakeID)]
            if case .failure(let failure) = await br(comment, project) {
                warnings.append("\(agent) was not told that \(bead) changed: the comment on the task \(failure.message)")
            }
        }
        return warnings
    }

    /// What the maintainer is told, at the next launch, if Flight Deck quits before `tell` ends.
    static func untold(_ actions: [DeliveryAction]) -> [String] {
        var seen = Set<String>()
        return actions.map { "\($0.agent) may not have been told that \($0.bead) changed: Flight Deck quit first." }
            .filter { seen.insert($0).inserted }
    }

    private static func actor(_ intakeID: UUID) -> String { "flightdeck-intake:\(intakeID.uuidString)" }

    /// How a `br` failed.
    private struct BrFailure: Error { let message: String }

    /// Runs one `br`. A failure quotes the first line it printed, stderr first, which is where `br`
    /// gives its reasons: a warning wants one sentence, not a dump of its logging.
    private func br(_ argv: [String], _ project: String) async -> Result<String, BrFailure> {
        do {
            let (stdout, stderr, exitCode) = try await runner.runCapturingStderr(brPath, argv, cwd: project)
            guard exitCode != 0 else { return .success(stdout) }
            let line = (stderr + "\n" + stdout).split(whereSeparator: \.isNewline)
                .first { !$0.allSatisfy(\.isWhitespace) }
            return .failure(BrFailure(message: "failed (exit \(exitCode)): \(line ?? "(no output)")"))
        } catch {
            return .failure(BrFailure(message: "failed: \(error)"))
        }
    }
}
