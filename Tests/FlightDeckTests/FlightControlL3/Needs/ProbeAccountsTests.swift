import XCTest
import IntakeKit
@testable import FlightDeck

final class ProbeAccountsTests: XCTestCase {
    private let work = AgentAccount(agent: .claude, displayName: "Work", home: URL(fileURLWithPath: "/tmp/work"))
    private let team = AgentAccount(agent: .claude, displayName: "Field Team", home: URL(fileURLWithPath: "/tmp/team"))
    private let codex = AgentAccount(agent: .codex, displayName: "Codex", home: URL(fileURLWithPath: "/tmp/codex"))

    private var pools: [CapacityPool] {
        [.hosted(id: "claude-a", label: "A", agent: .claude, accounts: [work.id]),
         .hosted(id: "claude-b", label: "B", agent: .claude, accounts: [team.id]),
         .hosted(id: "codex-default", label: "Codex", agent: .codex, accounts: [codex.id])]
    }

    private func block(pool: PoolID, agent: AgentID = .claude, pinned: Bool) -> ExecutionBlock {
        ExecutionBlock(kind: "code", agent: agent, model: "m", pool: pool,
                       source: AssignmentSource(by: .rule, reason: "t", at: Date(timeIntervalSince1970: 0)), pinned: pinned)
    }

    func testPinnedOnlyOwnPool() {
        let got = ProbeAccounts.resolve(blocks: [block(pool: "claude-a", pinned: true)], pools: pools, accounts: [work, team, codex])
        XCTAssertEqual(got.map(\.displayName), ["Work"])
    }

    func testUnpinnedIncludesSpillPools() {
        let got = ProbeAccounts.resolve(blocks: [block(pool: "claude-a", pinned: false)], pools: pools, accounts: [work, team, codex])
        XCTAssertEqual(got.map(\.displayName), ["Work", "Field Team", "Codex"])
    }

    func testNoBlocksCoversEveryAccount() {
        let got = ProbeAccounts.resolve(blocks: [], pools: pools, accounts: [work, team, codex])
        XCTAssertEqual(got.map(\.displayName), ["Work", "Field Team", "Codex"])
    }

    func testNilBlockCoversEveryAccount() {
        let got = ProbeAccounts.resolve(blocks: [nil], pools: pools, accounts: [work, team, codex])
        XCTAssertEqual(got.map(\.displayName), ["Work", "Field Team", "Codex"])
    }

    func testSharedAccountsAreListedOnceAndRemovedOnesSkipped() {
        var gone = team
        gone.removedAt = Date()
        let got = ProbeAccounts.resolve(blocks: [block(pool: "claude-a", pinned: false), block(pool: "claude-b", pinned: true)],
                                        pools: pools, accounts: [work, gone, codex])
        XCTAssertEqual(got.map(\.displayName), ["Work", "Codex"])
    }
}
