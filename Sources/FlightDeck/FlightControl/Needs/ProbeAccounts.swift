import Foundation
import IntakeKit

/// The accounts a need's probe must pass on: every account that could be leased for the tasks
/// the need blocks.
struct ProbeAccounts {
    /// A pinned block covers only its own pool: the router never moves it. An unpinned block can
    /// spill to any pool, another agent's included (`RouterCore.spill`), so it covers every pool.
    /// So does a nil block (none stored, or one that does not decode) and an empty list (no
    /// dependent task to say where it would run). Order follows `accounts`; removed accounts
    /// never run.
    static func resolve(blocks: [ExecutionBlock?], pools: [CapacityPool], accounts: [AgentAccount]) -> [AgentAccount] {
        let entries = blocks.isEmpty ? [nil] : blocks
        var covered = Set<UUID>()
        for case let block? in entries where block.pinned {
            covered.formUnion(pools.filter { $0.id == block.pool }.flatMap(\.accounts))
        }
        if entries.contains(where: { $0 == nil || $0?.pinned == false }) {
            covered.formUnion(pools.flatMap(\.accounts))
        }
        return accounts.filter { !$0.isRemoved && covered.contains($0.id) }
    }
}
