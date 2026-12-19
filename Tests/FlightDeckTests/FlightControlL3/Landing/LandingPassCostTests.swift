import IntakeKit
import XCTest
@testable import FlightDeck

/// What a pass costs the main actor in a big project. The task graph is the app's whole one, and most of it
/// is closed.
@MainActor
final class LandingPassCostTests: XCTestCase {
    /// A pass runs three times a minute, all day. Each git it starts wakes the Mac.
    func testAPassWithNothingToDoReadsTheBranchesOnce() async throws {
        let r = try LandingServiceRig()
        try await r.start()
        _ = try await r.two(b: ["b1"])
        _ = r.lane.release(["c1"], title: "Export"); _ = r.lane.release(["d1"], title: "Import")
        await r.pass(); await r.pass()
        XCTAssertEqual(r.lane.service.allRecords.filter(\.keepsLane).count, 3)
        for _ in 0..<3 {
            r.lane.runner.forget()
            await r.landing.pass()
            await r.landing.settle()
            XCTAssertEqual(r.lane.runner.calls.map { $0.first { !$0.hasPrefix("-") } ?? "" }, ["for-each-ref"], "\(r.lane.runner.calls)")
        }
        await r.remove()
    }

    /// Every git of the project for a minute: three passes of the reconciler and the landings, and the swarms'
    /// twelve beats. A project with lanes may start 12 of them at most, while it waits for nobody.
    private func gitsInAMinute(_ r: LandingServiceRig) async -> [[String]] {
        r.lane.runner.forget()
        for _ in 0..<3 {
            await r.pass(after: 20)
            for _ in 0..<4 { await r.lane.tick() }
        }
        return r.lane.runner.calls
    }

    func testAnIdleProjectWithLanesStartsFewGits() async throws {
        let r = try LandingServiceRig()
        try await r.start()
        _ = try await r.two(b: ["b1"])
        _ = r.lane.release(["c1"], title: "Export"); _ = r.lane.release(["d1"], title: "Import")
        await r.pass(); await r.pass()
        XCTAssertEqual(r.lane.service.allRecords.filter(\.keepsLane).count, 3)
        _ = await gitsInAMinute(r)
        let calls = await gitsInAMinute(r)
        print("IDLE GITS A MINUTE, 3 lanes with open work: \(calls.count) \(calls)")
        XCTAssertLessThanOrEqual(calls.count, 12, "\(calls)")
        await r.remove()
    }

    func testAProjectWhoseLaneHasLandedStartsFewGitsToo() async throws {
        let r = try LandingServiceRig()
        try await r.start()
        let (_, b) = try await r.two(b: ["b1", "b2"])
        try await r.finish("b1", in: b)
        try await r.landed(b, "b1.swift")
        await r.pass(); await r.pass()
        _ = await gitsInAMinute(r)
        let calls = await gitsInAMinute(r)
        print("IDLE GITS A MINUTE, a lane after its landing: \(calls.count) \(calls)")
        XCTAssertLessThanOrEqual(calls.count, 12, "\(calls)")
        await r.remove()
    }

    func testAPassOverTwoThousandTasksAndThreeBranches() async throws {
        let r = try LandingServiceRig()
        try await r.start()
        let (a, b) = try await r.two(b: ["b1"])
        let c = r.lane.release(["c1"], title: "Export"), d = r.lane.release(["d1"], title: "Import")
        await r.pass(); await r.pass()
        XCTAssertEqual(r.lane.service.allRecords.filter(\.keepsLane).count, 3)
        for n in 0..<2_000 {
            let owner = [a, b, c, d][n % 4]
            r.lane.graph.beads["big-\(n)"] = BeadSnapshot(
                id: "big-\(n)", title: "Task \(n)", status: n % 20 < 3 ? "open" : "closed", updatedAt: "2026-12-15T10:00:00Z",
                externalRef: IntakeStamp(intake: owner.id, tempId: "n\(n)").externalRef)
        }
        func cpu() -> Double {
            var time = timespec()
            clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
            return Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
        }
        var spent: [Double] = []
        let asked = r.ownersAsked
        for _ in 0..<6 {
            let before = cpu()
            await r.landing.pass()
            spent.append((cpu() - before) * 1_000)
            await r.settle()
        }
        print("PASS COST ms of the main thread, each: \(spent.map { String(format: "%.1f", $0) })")
        XCTAssertLessThanOrEqual(r.ownersAsked - asked, 6, "the owners are made from all tasks, so once a pass")
        await r.remove()
    }
}
