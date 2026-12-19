import FleetKit
import IntakeKit
import XCTest
@testable import FlightDeck

/// Only an approved `main` is acted on. While the settings wait for approval, the branch that they name is
/// nobody's choice yet: nothing is merged into a lane from it, nothing is noted as landed on it, and no lane is
/// retired because of it. Real git, as in `LandingServiceTests`.
@MainActor
final class LandingApprovedMainTests: XCTestCase {
    private var r: LandingServiceRig!

    override func setUp() async throws {
        r = try LandingServiceRig()
        try await r.start()
    }
    override func tearDown() async throws { await r.remove() }

    /// What a commit of somebody else changed: `main` is `develop`, and nobody approved that.
    private var other: LaneSettings { var other = r.settings; other.main = "develop"; return other }

    private func book() throws -> LandingBook { try XCTUnwrap(LandingStore(root: r.stateRoot).load().values.first) }

    /// A lane whose tip is on `develop`: if that were main, its work would have landed.
    func testALanesWorkOnAnUnapprovedMainIsNotNotedAsLandedAndTheLaneIsKept() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        r.lane.readiness = .needsApproval(other)
        try await r.finish("b1", in: b)
        let checkout = try r.lane.swarm(b).checkout
        let tip = try await r.lane.git("rev-parse", "HEAD", in: checkout)
        try await r.lane.git("branch", "develop", tip, in: r.project)
        for _ in 0..<8 { await r.pass() }
        let book = try book()
        XCTAssertEqual(book.landed, [:], "nothing is noted as landed")
        let swarm = try r.lane.swarm(b)
        XCTAssertNotEqual(swarm.state, .stopped, "the swarm does not finish for it")
        XCTAssertTrue(r.lane.exists(checkout), "its worktree is not retired")
        let line = try XCTUnwrap(try r.line(b))
        XCTAssertTrue(line.contains("wait for your approval") && !line.contains("does not answer"), line)
        XCTAssertNil(r.read("b1.swift"), "nothing reached main")
        // The old text is restored: the old approval fits again, and the wave lands on the real main.
        r.lane.readiness = .ready(r.settings)
        try await r.landed(b, "b1.swift")
        let merges = try await r.merges()
        XCTAssertEqual(merges, 1)
    }

    /// A stopped agent waits for code that only the unapproved branch has: it does not come into the lane.
    func testCodeFromAnUnapprovedMainDoesNotComeIntoALane() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        let swarm = try r.lane.swarm(b)
        let agent = try XCTUnwrap(swarm.agents.first { $0.task == "b1" })
        r.lane.rig.backend.dependsOn["b1"] = ["a1"]
        r.lane.service.recordSignals([.blocked("needs what a1 builds")], session: agent.session)
        r.lane.readiness = .needsApproval(other)
        // a1 is closed on develop only.
        try await r.lane.git("checkout", "-q", "-b", "develop", in: r.project)
        try await r.commitOnMain("a1.swift", "a1")
        await r.close("a1")
        try await r.lane.git("checkout", "-q", "main", in: r.project)
        for _ in 0..<6 { await r.pass() }
        XCTAssertNil(r.read("a1.swift", in: swarm.checkout), "not merged from a branch nobody approved")
        // The old text restored: a1 is not on main, so still nothing.
        r.lane.readiness = .ready(r.settings)
        for _ in 0..<6 { await r.pass() }
        XCTAssertNil(r.read("a1.swift", in: swarm.checkout))
        // Approved as it is: it goes on.
        r.lane.readiness = .ready(other)
        for _ in 0..<6 { await r.pass() }
        XCTAssertEqual(r.read("a1.swift", in: swarm.checkout), "a1")
    }

    // MARK: Settings that are gone

    /// `main` is `develop`, approved; git's own default is `main`. A commit that deletes lanes.json or empties `gate`
    /// leaves the project "not set up": that must not turn git's default into the branch that is acted on.
    private var developApproved: LaneSettings { var s = r.settings; s.main = "develop"; return s }

    private func makeDevelop() async throws {
        try await r.lane.git("branch", "develop", "main", in: r.project)
    }

    /// The lane's work is on `main`, which nobody approved while `main: develop` is the approval.
    func testSettingsThatAreGoneDoNotNoteALaneAsLandedOnGitsDefaultBranch() async throws {
        try await makeDevelop()
        r.lane.readiness = .ready(developApproved)
        let (_, b) = try await r.two(b: ["b1"])
        r.lane.readiness = .notSetUp
        try await r.finish("b1", in: b)
        let checkout = try r.lane.swarm(b).checkout
        try await r.lane.git("merge", "-q", "--ff-only", try await r.lane.git("rev-parse", "HEAD", in: checkout), in: r.project)
        for _ in 0..<8 { await r.pass() }
        XCTAssertEqual(try book().landed, [:], "nothing is noted as landed")
        XCTAssertNotEqual(try r.lane.swarm(b).state, .stopped, "the swarm does not finish for it")
        XCTAssertTrue(r.lane.exists(checkout), "its worktree is not retired")
        let line = try XCTUnwrap(try r.line(b))
        XCTAssertTrue(line.contains(LandingText.notSetUp), line)
        // The file is back, as it was approved: the wave lands on `develop`, not on what git calls main.
        r.lane.readiness = .ready(developApproved)
        for _ in 0..<4 { await r.pass() }
        XCTAssertFalse(try XCTUnwrap(try r.line(b)).contains(LandingText.notSetUp))
    }

    func testCodeFromGitsDefaultBranchDoesNotComeIntoALaneWhileTheSettingsAreGone() async throws {
        try await makeDevelop()
        r.lane.readiness = .ready(developApproved)
        let (_, b) = try await r.two(b: ["b1"])
        let swarm = try r.lane.swarm(b)
        let agent = try XCTUnwrap(swarm.agents.first { $0.task == "b1" })
        r.lane.rig.backend.dependsOn["b1"] = ["a1"]
        r.lane.service.recordSignals([.blocked("needs what a1 builds")], session: agent.session)
        r.lane.readiness = .notSetUp
        try await r.commitOnMain("a1.swift", "a1")
        await r.close("a1")
        for _ in 0..<6 { await r.pass() }
        XCTAssertNil(r.read("a1.swift", in: swarm.checkout), "not merged from a branch nobody approved")
        r.lane.readiness = .ready(developApproved)
        for _ in 0..<6 { await r.pass() }
        XCTAssertNil(r.read("a1.swift", in: swarm.checkout), "a1 is on main, and the approval says develop")
        r.lane.readiness = .ready(r.settings)
        for _ in 0..<6 { await r.pass() }
        XCTAssertEqual(r.read("a1.swift", in: swarm.checkout), "a1", "approved as main: it goes on")
    }

    /// A project that never had a branch lane is not touched: Flight Control works as it did.
    func testAProjectWithoutLanesIsAsBefore() async throws {
        r.lane.readiness = .notSetUp
        let a = r.lane.release(["a1"], title: "Search")
        await r.pass()
        await r.close("a1")
        for _ in 0..<6 { await r.pass(); await r.lane.tick() }
        XCTAssertEqual(try r.lane.swarm(a).stopCause, .finished)
        XCTAssertNil(try r.view(a), "no landing, no card")
        XCTAssertEqual(try r.lane.swarm(a).laneRef == nil, true)
    }

    // MARK: A tag that looks like main

    /// Git takes `refs/tags/main` before `refs/heads/main` for a bare `main`. The checks for open files look at the
    /// branch, so the merge must be of the branch too.
    func testATagCalledMainDoesNotDecideWhatComesIntoALane() async throws {
        let (_, b) = try await r.two(b: ["b1"])
        let swarm = try r.lane.swarm(b)
        let agent = try XCTUnwrap(swarm.agents.first { $0.task == "b1" })
        r.lane.rig.backend.dependsOn["b1"] = ["a1"]
        r.lane.service.recordSignals([.blocked("needs what a1 builds")], session: agent.session)
        // A tag `main` on a commit that is not main's.
        try await r.lane.git("checkout", "-q", "-b", "side", in: r.project)
        try await r.commitOnMain("tagged.swift", "from the tag")
        try await r.lane.git("tag", "main", in: r.project)
        try await r.lane.git("checkout", "-q", "main", in: r.project)
        try await r.commitOnMain("a1.swift", "a1")
        await r.close("a1")
        for _ in 0..<6 { await r.pass() }
        XCTAssertEqual(r.read("a1.swift", in: swarm.checkout), "a1", "main's commit came in")
        XCTAssertNil(r.read("tagged.swift", in: swarm.checkout), "not the tag's")
    }
}
