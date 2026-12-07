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

    /// On the main actor, where the app's side of each closure lives.
    @MainActor
    func deliver(_ actions: [DeliveryAction], project: String, intakeID: UUID) async -> [String] {
        let actor = "flightdeck-intake:\(intakeID.uuidString)"
        var warnings: [String] = []
        // The reason of each reclaim that failed, so the inject after it never says "it has been
        // reclaimed".
        var notReclaimed: [String: String] = [:]
        // How many injects each task has had: a second is another message, not a retry.
        var injects: [String: Int] = [:]

        for action in actions {
            let bead = action.bead
            var untold: String?
            switch action {
            case .inject(let agent, _, let planned):
                let text = notReclaimed[bead].map { DeliveryPlanner.notReclaimed(bead: bead, reason: $0) } ?? planned
                let nth = injects[bead, default: 0]
                injects[bead] = nth + 1
                let token = Self.injectToken(intake: intakeID, bead: nth == 0 ? bead : "\(bead)#\(nth)")
                if await !inject(agent, text, token) { untold = text }
            case .notice(let agent, _, let text):
                if await !notice(agent, text) { untold = text }
            case .comment(_, _, let text):
                untold = text
            case .reclaim(_, _, let reason):
                if let failure = await br(["update", bead, "--status", "open", "--assignee", "", "--actor", actor], project) {
                    warnings.append("br update \(bead) \(failure)")
                    notReclaimed[bead] = reason
                } else {
                    releaseLocks(bead)
                }
            }
            guard let untold else { continue }
            let comment = DeliveryPlanner.asComment(untold, for: action.agent)
            if let failure = await br(["comments", "add", bead, comment, "--actor", actor], project) {
                warnings.append("\(action.agent) was not told that \(bead) changed: the comment on the task \(failure)")
            }
        }
        return warnings
    }

    /// Runs one `br`. Nil when it worked, else how it failed, quoting the first line it printed:
    /// a warning wants one sentence, not a dump of `br`'s logging.
    private func br(_ argv: [String], _ project: String) async -> String? {
        do {
            let (stdout, exitCode) = try await runner.run(brPath, argv, cwd: project)
            guard exitCode != 0 else { return nil }
            let line = stdout.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true).first
            return "failed (exit \(exitCode)): \(line ?? "(no output)")"
        } catch {
            return "failed: \(error)"
        }
    }
}
