import Foundation
import IntakeKit

/// What a need's probe runs under: the project's pools and accounts, and each account's session
/// environment (`PreferencesStore.sessionEnvironment`).
struct NeedProbeSetup {
    var pools: [CapacityPool] = []
    var accounts: [AgentAccount] = []
    var environment: (AgentAccount) -> [String: String] = { _ in [:] }
}

/// The actions the Needs inspector offers. Before release (`NeedItem.id` starts `new:`) they edit
/// the plan's change set through `ReviewAmendments`; after it they write to beads with `br`.
extension IntakeService {
    enum NeedActionResult: Equatable {
        case met
        case probeFailed(ProbeOutcome)
        case failed(String)
    }

    private static let unreleasedPrefix = "new:"

    /// Runs the probe under every account that could be leased for the need's tasks, and keeps
    /// what it showed in `lastProbe`. nil when the need has no probe.
    func checkNeed(_ item: NeedItem, intake: UUID) async -> ProbeOutcome? {
        guard let i = self.intake(intake) else { return nil }
        let setup = needProbeSetup?() ?? NeedProbeSetup()
        let blocks = await dependentBlocks(of: item, project: i.projectPath)
        let accounts = ProbeAccounts.resolve(blocks: blocks, pools: setup.pools, accounts: setup.accounts)
        let runner = NeedProbeRunner(runner: needCommandRunner, environment: setup.environment, now: now)
        guard let outcome = await runner.run(item.need, accounts: accounts, cwd: URL(fileURLWithPath: i.projectPath, isDirectory: true))
        else { return nil }
        recordProbe(outcome, for: item.id)
        return outcome
    }

    /// A probe that fails leaves the need as it was. A need with no probe is met on the click.
    func markNeedMet(_ item: NeedItem, intake: UUID, note: String?) async -> NeedActionResult {
        guard let i = self.intake(intake) else { return .failed("That plan is gone.") }
        let outcome = await checkNeed(item, intake: intake)
        if let outcome, !outcome.passed { return .probeFailed(outcome) }
        let reason = Self.metReason(outcome, note: note)
        if isUnreleased(item) {
            guard let op = item.opIndex else { return .failed("That need is not in the plan.") }
            let resolution = NeedResolution(reason: reason, at: now())
            return amend(intake) { (am: inout ReviewAmendments) throws(ReviewEditError) in
                try am.setNeedMet(at: op, resolution: resolution)
            }
        }
        let writer = writer(project: i.projectPath)
        do { try await writer.close(item.id, reason: reason) }
        catch { return .failed(Self.message(error)) }
        // The need is closed now; a comment that does not land must not undo that.
        for dependent in item.blocks { try? await writer.comment(dependent, "Need \(item.id) met: \(reason)") }
        return .met
    }

    func markNeedNotNeeded(_ item: NeedItem, intake: UUID, reason: String) async -> NeedActionResult {
        guard let i = self.intake(intake) else { return .failed("That plan is gone.") }
        if isUnreleased(item) {
            guard let op = item.opIndex, dropTask(intake, op: op) != nil else { return .failed("That need is not in the plan.") }
            return .met
        }
        do { try await writer(project: i.projectPath).close(item.id, reason: "not needed: \(reason)") }
        catch { return .failed(Self.message(error)) }
        return .met
    }

    /// Hands every task that waits on `item` over to `target`, then retires `item`.
    func mergeNeed(_ item: NeedItem, into target: NeedItem, intake: UUID) async -> NeedActionResult {
        guard let i = self.intake(intake) else { return .failed("That plan is gone.") }
        guard item.id != target.id else { return .failed("A need cannot be merged into itself.") }
        if isUnreleased(item) {
            guard let op = item.opIndex else { return .failed("That need is not in the plan.") }
            let (to, dependents) = (BeadRef(parsing: target.id), item.blocks.map(BeadRef.init(parsing:)))
            return amend(intake) { (am: inout ReviewAmendments) throws(ReviewEditError) in
                am.merge(need: op, into: to, dependents: dependents)
            }
        }
        do { try await writer(project: i.projectPath).moveEdges(from: item.id, to: target.id, dependents: item.blocks) }
        catch { return .failed(Self.message(error)) }
        return .met
    }

    func addNeedNote(_ item: NeedItem, intake: UUID, note: String) async -> NeedActionResult {
        guard let i = self.intake(intake) else { return .failed("That plan is gone.") }
        if isUnreleased(item) {
            guard let op = item.opIndex, case .createBead(let bead)? = reviewOps(intake)[safe: op] else {
                return .failed("That need is not in the plan.")
            }
            let text = bead.description.isEmpty ? note : bead.description + "\n\n" + note
            return setField(intake, op: op, .description, text).map { .failed($0.message) } ?? .met
        }
        do { try await writer(project: i.projectPath).comment(item.id, note) }
        catch { return .failed(Self.message(error)) }
        return .met
    }

    // MARK: - Helpers

    private func isUnreleased(_ item: NeedItem) -> Bool { item.id.hasPrefix(Self.unreleasedPrefix) }

    private func writer(project: String) -> NeedBeadWriter {
        NeedBeadWriter(runner: processRunner, project: project, brPath: brPath)
    }

    /// Applies `change` to the plan's amendments; `.met` when it landed.
    private func amend(_ intake: UUID, _ change: (inout ReviewAmendments) throws(ReviewEditError) -> Void) -> NeedActionResult {
        switch amending(intake, change) {
        case .success?: .met
        case .failure(let error)?: .failed(error.message)
        case nil: .failed("The plan is not open for review.")
        }
    }

    /// Each blocked task's execution block, nil where it has none or none decodes. Before release
    /// the tasks do not exist in beads yet, so there is nothing to read.
    private func dependentBlocks(of item: NeedItem, project: String) async -> [ExecutionBlock?] {
        guard !isUnreleased(item), !item.blocks.isEmpty else { return item.blocks.map { _ in nil } }
        let rows = (try? await BrOpenTaskReader(runner: processRunner, brPath: brPath).openTasks(project: project).get()) ?? []
        let contexts = Dictionary(rows.map { ($0.id, $0.agentContext) }, uniquingKeysWith: { first, _ in first })
        return item.blocks.map { id in
            guard let context = contexts[id], case .success(let block) = ExecutionBlockCodec.decode(agentContext: context) else { return nil }
            return block
        }
    }

    private static func metReason(_ outcome: ProbeOutcome?, note: String?) -> String {
        if let outcome { return "probe passed: " + outcome.results.map(\.account).joined(separator: ", ") }
        let text = note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? "met" : "met: \(text)"
    }

    private static func message(_ error: Error) -> String {
        (error as? NeedWriteError)?.message ?? error.localizedDescription
    }
}
