import FleetKit
import XCTest
@testable import FlightDeckMobile

/// The intake row's one status: what its swarm adds, and nothing the row or its sessions already say.
final class IntakeSwarmLineTests: XCTestCase {
    private func swarm(_ state: String, banner: String? = nil, eta: Int? = nil) -> WireSwarm {
        WireSwarm(state: state, summary: "swarm 3/4", banner: banner, agents: [],
                  meters: [WireSwarmMeter(pool: "pool-1", accountName: "Work", utilization: 0.6, state: "underSoft")],
                  waiting: 0, etaMinutes: eta, id: UUID(), intake: UUID())
    }

    func testNoSwarmAddsNothing() {
        XCTAssertNil(IntakeSwarmLine.make(nil, message: nil))
    }

    func testRunningAddsTheTimeLeftAndPause() {
        XCTAssertEqual(IntakeSwarmLine.make(swarm("running", eta: 40), message: nil),
                       IntakeSwarmLine(suffix: "~40m", control: .pause))
        // No estimate: nothing to add but the control. No agent count, no meters, no second state word.
        XCTAssertEqual(IntakeSwarmLine.make(swarm("running"), message: nil), IntakeSwarmLine(control: .pause))
    }

    func testPausedOffersResumeAndNoTimeLeft() {
        XCTAssertEqual(IntakeSwarmLine.make(swarm("paused", eta: 40), message: nil), IntakeSwarmLine(control: .resume))
    }

    func testTheBannerIsTheReasonAndReplacesTheFact() {
        XCTAssertEqual(IntakeSwarmLine.make(swarm("paused", banner: "Work hit its limit", eta: 40), message: nil),
                       IntakeSwarmLine(fact: "Work hit its limit", tone: .warning, control: .resume))
    }

    func testDrainingTakesThePillAndResumes() {
        XCTAssertEqual(IntakeSwarmLine.make(swarm("draining"), message: nil),
                       IntakeSwarmLine(pill: "Draining", control: .resume))
    }

    func testACompletedIntakeOffersNoControl() {
        XCTAssertEqual(IntakeSwarmLine.make(swarm("idle"), message: nil, completed: true), IntakeSwarmLine())
    }

    /// The landing is a line of its own: the fact, the time left and the control stay, because the
    /// intake's other tasks can go on, even under a landing that has stopped.
    func testALandingIsAddedAndTakesNothingAway() {
        for needsYou in [false, true] {
            let landing = WireLanding(stage: "s", line: "Landing wave 2 · running tests", since: Date(timeIntervalSinceReferenceDate: 0),
                                      needsYou: needsYou)
            var s = swarm("running", eta: 40)
            s.landing = landing
            XCTAssertEqual(IntakeSwarmLine.make(s, message: nil, landingNeedsYou: needsYou),
                           IntakeSwarmLine(suffix: "~40m", control: .pause,
                                           landing: LandingNote(text: landing.line, since: landing.since, needsYou: needsYou)))
        }
        XCTAssertNil(IntakeSwarmLine.make(swarm("running"), message: nil)?.landing, "a Mac that sends none")
    }

    /// The intake says that its landing stopped: the row has a line for it whatever the swarm says, and
    /// with no swarm at all.
    func testAStoppedLandingHasALineWithoutTheSwarms() {
        let stopped = LandingNote(text: "Its landing stopped", since: nil, needsYou: true)
        XCTAssertEqual(IntakeSwarmLine.make(swarm("running", eta: 40), message: nil, landingNeedsYou: true),
                       IntakeSwarmLine(suffix: "~40m", control: .pause, landing: stopped))
        XCTAssertEqual(IntakeSwarmLine.make(nil, message: nil, landingNeedsYou: true), IntakeSwarmLine(landing: stopped))
        XCTAssertNil(IntakeSwarmLine.make(nil, message: nil, landingNeedsYou: false))
    }

    func testARefusedCommandShowsInRed() {
        XCTAssertEqual(IntakeSwarmLine.make(swarm("running", eta: 40), message: "Couldn't pause"),
                       IntakeSwarmLine(fact: "Couldn't pause", tone: .error, control: .pause))
    }
}
