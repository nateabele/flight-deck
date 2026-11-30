import Foundation
import IntakeKit

/// The accounts a need's probe must pass on: every account that could be leased for the tasks
/// the need blocks.
struct ProbeAccounts {
    /// A pinned block covers its own pool. An unpinned block also covers every pool of the same
    /// agent, because the swarm spills there when the pool is full; a probe that skipped them
    /// could pass and the agent then fail. A nil block (none stored, or one that does not
    /// decode) could land anywhere, so it covers every pool of every agent. Order follows
    /// `accounts`; removed accounts never run.
    static func resolve(blocks: [ExecutionBlock?], pools: [CapacityPool], accounts: [AgentAccount]) -> [AgentAccount] {
        var covered = Set<UUID>()
        for block in blocks {
            let reach: [CapacityPool]
            if let block {
                reach = pools.filter { block.pinned ? $0.id == block.pool : $0.id == block.pool || $0.agent == block.agent }
            } else {
                reach = pools
            }
            for pool in reach { covered.formUnion(pool.accounts) }
        }
        return accounts.filter { !$0.isRemoved && covered.contains($0.id) }
    }
}
