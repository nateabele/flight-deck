import XCTest
import IntakeKit
@testable import FlightDeck

/// A hand-off moves the old agent's file locks to the new one, and the new agent's prompt names the
/// files. The composition gives the hand-off and the swarm the app's own locks.
@MainActor
final class HandoffReservationsTests: XCTestCase {
    private var rig: L3IntegrationRig!
    private var locks: FakeSwarmLocks!

    override func setUp() async throws {
        rig = try L3IntegrationRig.standard()
        locks = FakeSwarmLocks(log: SwarmCallLog())
    }
    override func tearDown() async throws {
        await rig?.swarm.settle()
        rig = nil
    }

    /// Launches, gives the first agent `files`, and hands off.
    private func handOff(holding files: [String]) async throws -> (first: L3IntegrationRig.Spawn, second: L3IntegrationRig.Spawn) {
        rig.swarm.locks = locks
        rig.launcher.onCreate = { [locks] ref in if locks?.held.isEmpty == true { locks?.held[ref.id] = files } }
        let first = try await rig.launchAndCrossHard()
        return (first, try XCTUnwrap(rig.spawns.dropFirst().first, "the hand-off must have spawned"))
    }

    func testTheSwarmHasTheAppsOwnLocks() {
        XCTAssertTrue(rig.swarm.locks === rig.store.lockService)
    }

    func testAHandOffMovesTheLocksAndNamesTheFiles() async throws {
        let (first, second) = try await handOff(holding: ["Sources/A.swift", "Docs/**"])
        XCTAssertTrue(second.firstPrompt.contains("These files may hold uncommitted work: Sources/A.swift, Docs/**."), second.firstPrompt)
        XCTAssertEqual(locks.carried.map(\.from), [first.session.id])
        XCTAssertEqual(locks.carried.map(\.to), [LockHolder(session: second.session.id, agentName: try XCTUnwrap(second.session.agentName),
                                                            task: "fx-valid", lane: "main")])
        XCTAssertEqual(locks.freed, [], "moved, never freed")
    }

    func testAnAgentThatHeldNothingGetsNoLine() async throws {
        let (_, second) = try await handOff(holding: [])
        XCTAssertFalse(second.firstPrompt.contains("file locks"), second.firstPrompt)
    }

    /// The swarm refuses to record a nameless agent, but it has the task all the same.
    func testARefusedRecordStillMovesTheLocks() async throws {
        rig.launcher.onCreate = { [rig] _ in rig?.nextAgentName = "" }
        rig.swarm.locks = locks
        _ = try await rig.launchAndCrossHard()
        let second = try XCTUnwrap(rig.spawns.dropFirst().first)
        XCTAssertNil(rig.swarm.agentRecord(second.session.id), "precondition: refused")
        XCTAssertEqual(locks.carried.map(\.to.session), [second.session.id])
    }

    func testAFailedHandOffMovesNothing() async throws {
        rig.swarm.locks = locks
        rig.launcher.onCreate = { [rig] _ in rig?.failNextCreate = true }
        _ = try await rig.launchAndCrossHard()
        XCTAssertEqual(rig.handoffLog.map(\.outcome), [.spawnFailed])
        XCTAssertEqual(locks.carried.count, 0)
        XCTAssertEqual(locks.freed, [])
    }
}
