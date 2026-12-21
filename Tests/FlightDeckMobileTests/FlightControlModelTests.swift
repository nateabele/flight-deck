import FleetKit
import XCTest
@testable import FlightDeckMobile

@MainActor
private final class StubFetcher: IntakeFetching {
    var detailCalls: [(UUID, String?)] = []
    var detailReplies: [Result<WireIntakeDetail?, FleetRequestError>] = []
    var planCalls = 0
    var planReply: Result<WireIntakePlan, FleetRequestError> = .failure(.disconnected)
    /// Consumed first, one per call; `planReply` answers once it is empty.
    var planReplies: [Result<WireIntakePlan, FleetRequestError>] = []
    func intakeDetail(_ id: UUID, ifNot: String?, then: @escaping (Result<WireIntakeDetail?, FleetRequestError>) -> Void) {
        detailCalls.append((id, ifNot)); then(detailReplies.isEmpty ? .failure(.disconnected) : detailReplies.removeFirst())
    }
    func intakePlan(_ id: UUID, checkpoint: Int?, changes: Bool, then: @escaping (Result<WireIntakePlan, FleetRequestError>) -> Void) {
        planCalls += 1; then(planReplies.isEmpty ? planReply : planReplies.removeFirst())
    }
}

@MainActor
final class FlightControlModelTests: XCTestCase {
    private func summary(_ id: UUID, attention: Bool, state: String) -> WireIntakeSummary {
        WireIntakeSummary(id: id, title: "T", state: state, needsAttention: attention, createdAt: Date())
    }
    private func fleet(_ project: UUID, _ intakes: [WireIntakeSummary]) -> FleetSnapshot {
        FleetSnapshot(projects: [WireProject(id: project, name: "larkOS", path: "/w", intakes: intakes)])
    }

    func testASnapshotBaselinesWithoutBannersAndALiveTransitionFiresOne() {
        let model = FlightControlModel(fetcher: StubFetcher())
        let project = UUID(), id = UUID()
        let waiting = [summary(id, attention: false, state: "triaging")]
        model.baseline(fleet(project, waiting))
        XCTAssertEqual(model.banners, [])
        let now = [summary(id, attention: true, state: "needsAnswers")]
        model.intakesChanged(project: project, intakes: now, fleet: fleet(project, now))
        XCTAssertEqual(model.banners.map(\.id), [id])
        model.intakesChanged(project: project, intakes: now, fleet: fleet(project, now))
        XCTAssertEqual(model.banners.count, 1, "the same state again is not a new transition")
        model.dismissBanner(id)
        XCTAssertEqual(model.banners, [])
    }

    func testDetailKeepsItsEtagAndIgnoresUnchangedReplies() {
        let fetcher = StubFetcher()
        let id = UUID()
        let d = WireIntakeDetail(etag: "e1", project: UUID(),
                                 summary: summary(id, attention: false, state: "triaging"), intent: "I", progress: [],
                                 agents: [], rounds: [], pendingNotes: 0, servedAt: Date(timeIntervalSinceReferenceDate: 110))
        fetcher.detailReplies = [.success(d), .success(nil)]
        let model = IntakeDetailModel(id: id, fetcher: fetcher, receivedAt: { Date(timeIntervalSinceReferenceDate: 100) })
        model.refresh()
        model.refresh()
        XCTAssertEqual(fetcher.detailCalls.map(\.1), [nil, "e1"])
        XCTAssertEqual(model.detail, d, "nil means unchanged: keep what we have")
        XCTAssertEqual(model.macClockOffset, 10)
    }

    func testAnUnknownIntakeSaysItIsGone() {
        let fetcher = StubFetcher()
        fetcher.detailReplies = [.failure(.server(code: "unknown_intake"))]
        let model = IntakeDetailModel(id: UUID(), fetcher: fetcher)
        model.refresh()
        XCTAssertTrue(model.gone)
    }

    func testAGoneIntakeThatComesBackClearsGone() {
        let fetcher = StubFetcher()
        let id = UUID()
        let d = WireIntakeDetail(etag: "e", project: UUID(), summary: summary(id, attention: false, state: "triaging"),
                                 intent: "I", progress: [], agents: [], rounds: [], pendingNotes: 0, servedAt: Date())
        fetcher.detailReplies = [.failure(.server(code: "unknown_intake")), .success(d)]
        let model = IntakeDetailModel(id: id, fetcher: fetcher)
        model.refresh()
        XCTAssertTrue(model.gone)
        model.refresh()
        XCTAssertFalse(model.gone, "a successful fetch means the Mac has it again")
        XCTAssertEqual(model.detail, d)
    }

    func testTheLastDetailsClockOffsetReachesTheList() {
        let fetcher = StubFetcher()
        let id = UUID()
        fetcher.detailReplies = [.success(WireIntakeDetail(
            etag: "e", project: UUID(), summary: summary(id, attention: false, state: "triaging"), intent: "I",
            progress: [], agents: [], rounds: [], pendingNotes: 0, servedAt: Date(timeIntervalSinceReferenceDate: 110)))]
        let model = FlightControlModel(fetcher: fetcher, receivedAt: { Date(timeIntervalSinceReferenceDate: 100) })
        XCTAssertEqual(model.macClockOffset, 0, "no detail yet: assume no skew")
        model.detailModel(for: id).refresh()
        XCTAssertEqual(model.macClockOffset, 10, "the list's clocks use the skew the intake screen learned")
    }

    func testEnteringAnIntakeDropsItsQueuedBanner() {
        let model = FlightControlModel(fetcher: StubFetcher())
        let project = UUID(), id = UUID(), other = UUID()
        let before = [summary(id, attention: false, state: "triaging"), summary(other, attention: false, state: "triaging")]
        model.baseline(fleet(project, before))
        let after = [summary(id, attention: true, state: "needsAnswers"), summary(other, attention: true, state: "review")]
        model.intakesChanged(project: project, intakes: after, fleet: fleet(project, after))
        XCTAssertEqual(model.banners.map(\.id), [id, other])
        model.enter(id)
        XCTAssertEqual(model.banners.map(\.id), [other], "its own screen is open: its banner would cover it")
    }

    // MARK: A stopped landing's banner

    private func landing(_ id: UUID, needsYou: Bool?, execution: String = "landing") -> WireIntakeSummary {
        WireIntakeSummary(id: id, title: "T", state: "released", needsAttention: needsYou == true, createdAt: Date(timeIntervalSince1970: 0),
                          execution: execution, landingNeedsYou: needsYou)
    }

    private func swarm(_ intake: UUID, _ line: String) -> WireSwarm {
        WireSwarm(state: "running", summary: "", banner: nil, agents: [], meters: [], waiting: 0, id: UUID(), intake: intake,
                  landing: WireLanding(stage: "halted", line: line, since: Date(timeIntervalSince1970: 0), needsYou: true))
    }

    /// A model with two banners up: the landing's, and another intake's.
    private func modelWithAStoppedLanding(_ project: UUID, _ id: UUID, _ other: UUID) -> FlightControlModel {
        let model = FlightControlModel(fetcher: StubFetcher())
        model.baseline(fleet(project, [landing(id, needsYou: false), summary(other, attention: false, state: "triaging")]))
        let now = [landing(id, needsYou: true), summary(other, attention: true, state: "needsAnswers")]
        model.intakesChanged(project: project, intakes: now, fleet: fleet(project, now))
        XCTAssertEqual(model.banners.map(\.id), [id, other], "the premise")
        return model
    }

    func testAStoppedLandingsBannerGoesWhenTheLandingGoesOnOrLands() {
        for after in [("landing", false), ("executing", nil), ("completed", nil)] as [(String, Bool?)] {
            let project = UUID(), id = UUID(), other = UUID()
            let model = modelWithAStoppedLanding(project, id, other)
            let now = [landing(id, needsYou: after.1, execution: after.0), summary(other, attention: true, state: "needsAnswers")]
            model.intakesChanged(project: project, intakes: now, fleet: fleet(project, now))
            XCTAssertEqual(model.banners.map(\.id), [other], after.0)
        }
    }

    /// The landing went on while the phone was away: the snapshot says so.
    func testASnapshotDropsTheBannerOfALandingThatIsNoLongerStopped() {
        let project = UUID(), id = UUID(), other = UUID()
        let model = modelWithAStoppedLanding(project, id, other)
        let waiting = summary(other, attention: true, state: "needsAnswers")
        model.baseline(fleet(project, [landing(id, needsYou: true), waiting]))
        XCTAssertEqual(model.banners.map(\.id), [id, other], "still stopped")
        model.baseline(fleet(project, [landing(id, needsYou: nil, execution: "completed"), waiting]))
        XCTAssertEqual(model.banners.map(\.id), [other])
    }

    func testTheMacsLineReplacesOnlyTheLandingsOwnBanner() {
        let project = UUID(), id = UUID(), other = UUID()
        let model = modelWithAStoppedLanding(project, id, other)
        model.swarmsChanged([swarm(id, " ")])
        XCTAssertEqual(model.banners.first?.title, "T is waiting: its landing stopped", "a blank line is no reason")
        model.swarmsChanged([swarm(id, "Landing stopped: no gate")])
        XCTAssertEqual(model.banners.first?.title, "Landing stopped: no gate")
        model.swarmsChanged([swarm(id, "")])
        XCTAssertEqual(model.banners.first?.title, "Landing stopped: no gate", "a reason is not lost again")

        var blocked = landing(id, needsYou: true, execution: "blocked"); blocked.needsAttention = true
        let now = [blocked, summary(other, attention: true, state: "needsAnswers")]
        model.intakesChanged(project: project, intakes: now, fleet: fleet(project, now))
        model.swarmsChanged([swarm(id, "Landing stopped: no gate")])
        XCTAssertEqual(model.banners.first { $0.id == id }?.title, "T is blocked")
    }

    func testPresenceIsReferenceCounted() {
        let model = FlightControlModel(fetcher: StubFetcher())
        let id = UUID(), other = UUID()
        model.enter(id)                       // the intake screen
        model.enter(id)                       // a pushed child appears BEFORE the parent disappears
        model.leave(id)
        XCTAssertEqual(model.onScreen, id, "the child is still on screen")
        model.enter(other)
        XCTAssertEqual(model.onScreen, other, "the most recent enter wins")
        model.leave(other)
        XCTAssertEqual(model.onScreen, id)
        model.leave(id)
        XCTAssertNil(model.onScreen)
        model.leave(id)
        XCTAssertNil(model.onScreen, "an unbalanced leave is harmless")
    }

    func testADisconnectKeepsTheLastDetail() {
        let fetcher = StubFetcher()
        let d = WireIntakeDetail(etag: "e", project: UUID(), summary: summary(UUID(), attention: false, state: "triaging"),
                                 intent: "I", progress: [], agents: [], rounds: [], pendingNotes: 0, servedAt: Date())
        fetcher.detailReplies = [.success(d), .failure(.disconnected)]
        let model = IntakeDetailModel(id: d.summary.id, fetcher: fetcher)
        model.refresh(); model.refresh()
        XCTAssertEqual(model.detail, d)
        XCTAssertFalse(model.gone)
    }

    func testPlansAreCachedByCheckpointAndChanges() {
        let fetcher = StubFetcher()
        fetcher.planReply = .success(WireIntakePlan(checkpoint: 3, roundName: "Refine 1", editsVersion: "", markdown: "# P", outline: [], notes: []))
        let model = FlightControlModel(fetcher: fetcher)
        let id = UUID()
        model.plan(id, checkpoint: 3, changes: false) { _ in }
        model.plan(id, checkpoint: 3, changes: false) { _ in }
        XCTAssertEqual(fetcher.planCalls, 1)
        model.plan(id, checkpoint: 3, changes: true) { _ in }
        XCTAssertEqual(fetcher.planCalls, 2)
        for c in 10..<15 { model.plan(id, checkpoint: c, changes: false) { _ in } }
        model.plan(id, checkpoint: 3, changes: false) { _ in }
        XCTAssertEqual(fetcher.planCalls, 8, "LRU of 4: checkpoint 3 was evicted")
    }

    func testTheHeadIsNeverServedFromCacheAndItsReplyOverwritesTheCheckpointEntry() {
        let fetcher = StubFetcher()
        func plan(_ v: String) -> Result<WireIntakePlan, FleetRequestError> {
            .success(WireIntakePlan(checkpoint: 3, roundName: "Refine 1", editsVersion: v, markdown: "# P", outline: [], notes: []))
        }
        fetcher.planReplies = [plan("a"), plan("b")]
        let model = FlightControlModel(fetcher: fetcher)
        let id = UUID()
        model.plan(id, checkpoint: nil, changes: false) { _ in }
        model.plan(id, checkpoint: nil, changes: false) { _ in }
        XCTAssertEqual(fetcher.planCalls, 2, "a head request always goes to the Mac")
        var served: String?
        model.plan(id, checkpoint: 3, changes: false) { if case .success(let p) = $0 { served = p.editsVersion } }
        XCTAssertEqual(fetcher.planCalls, 2, "the explicit checkpoint is served from cache")
        XCTAssertEqual(served, "b", "the latest head reply replaced the older entry")
    }
}
