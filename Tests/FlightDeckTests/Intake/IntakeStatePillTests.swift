import XCTest
import SwiftUI
import IntakeKit
@testable import FlightDeck

final class IntakeStatePillTests: XCTestCase {
    private func intake(_ state: IntakeState, appliedSteps: Int = 3) -> Intake {
        var i = Intake(projectPath: "/tmp/project", intent: "do a thing")
        i.state = state
        if state == .released || state == .partiallyReleased {
            i.release = ReleaseRecord(releasedAt: Date(), appliedSteps: appliedSteps, idMap: [:])
        }
        return i
    }

    /// Every `IntakeState` case, spelled out per spec §Intakes list — a missing case here
    /// would leave a real state silently unlabeled in the list/detail pill.
    func testLabelCoversEveryState() {
        XCTAssertEqual(IntakeStatePill.label(for: intake(.triaging)), "triaging")
        XCTAssertEqual(IntakeStatePill.label(for: intake(.needsAnswers)), "needs answers")
        XCTAssertEqual(IntakeStatePill.label(for: intake(.awaitingChoice)), "choose fidelity")
        XCTAssertEqual(IntakeStatePill.label(for: intake(.parked)), "parked")
        XCTAssertEqual(IntakeStatePill.label(for: intake(.review)), "review")
        XCTAssertEqual(IntakeStatePill.label(for: intake(.releasing)), "releasing")
        XCTAssertEqual(IntakeStatePill.label(for: intake(.partiallyReleased)), "partial")
        XCTAssertEqual(IntakeStatePill.label(for: intake(.failed)), "failed")
        XCTAssertEqual(IntakeStatePill.label(for: intake(.interrupted)), "interrupted")
        XCTAssertEqual(IntakeStatePill.label(for: intake(.discarded)), "discarded")
    }

    /// While shaping, the pill says where the rounds are (`ShapingModel.pillLabel`), and falls
    /// back to "Shaping" before the tape has been read.
    func testShapingLabelFollowsTheTape() {
        XCTAssertEqual(IntakeStatePill.label(for: intake(.shaping)), "Shaping")
        var tape = Tape()
        tape.status = .reachedReview
        XCTAssertEqual(IntakeStatePill.label(for: intake(.shaping), tape: tape), ShapingModel.pillLabel(for: tape))
        XCTAssertEqual(IntakeStatePill.label(for: intake(.shaping), tape: tape), "review ready")
    }

    /// `released` is the one label that needs more than the state itself — the count lives on
    /// `Intake.release`. It counts STEPS, and says so: `appliedSteps` includes every recheck
    /// and edge, so "7 beads" for a release that created one bead was simply false.
    func testReleasedLabelCountsAppliedSteps() {
        XCTAssertEqual(IntakeStatePill.label(for: intake(.released, appliedSteps: 7)), "released · 7 steps")
        XCTAssertEqual(IntakeStatePill.label(for: intake(.released, appliedSteps: 1)), "released · 1 step")
    }

    /// A `.released` intake with no release record (should never happen, but the pure
    /// function must not crash on it) falls back to zero.
    func testReleasedLabelWithoutRecordFallsBackToZero() {
        XCTAssertEqual(IntakeStatePill.label(for: Intake(projectPath: "/tmp/p", intent: "x").with(state: .released)), "released · 0 steps")
    }

    /// Matches `SessionStatusIcon`'s colour language: orange means "needs your attention".
    func testTintMarksAttentionStatesOrange() {
        for state: IntakeState in [.needsAnswers, .awaitingChoice, .review, .partiallyReleased, .failed, .interrupted] {
            XCTAssertEqual(IntakeStatePill.tint(for: state), .orange, "\(state)")
        }
    }

    func testTintMarksActiveWorkAsAccent() {
        XCTAssertEqual(IntakeStatePill.tint(for: .triaging), Color.accentColor)
        XCTAssertEqual(IntakeStatePill.tint(for: .releasing), Color.accentColor)
    }

    func testTintMarksRestingStatesSecondary() {
        XCTAssertEqual(IntakeStatePill.tint(for: .parked), Color.secondary)
        XCTAssertEqual(IntakeStatePill.tint(for: .discarded), Color.secondary)
    }
}

/// A released intake's pill follows its tasks, not the release: the checkmark colour (green)
/// is for Completed alone.
extension IntakeStatePillTests {
    private func released(_ state: IntakeState = .released) -> Intake {
        var i = Intake(projectPath: "/tmp/project", intent: "do a thing")
        i.state = state
        i.release = ReleaseRecord(releasedAt: Date(), appliedSteps: 5, idMap: ["n1": "bd-1", "n2": "bd-2", "n3": "bd-3"])
        return i
    }

    private func status(_ i: Intake, _ live: [String: String]?, blocked: Set<String> = []) -> IntakeDisplayStatus {
        IntakeDisplayStatus.derive(i, taskStatuses: live, blockedTasks: blocked)
    }

    func testReleasedSaysExecutingWithoutAReadAndNeverCompleted() {
        XCTAssertEqual(IntakeStatePill.label(for: released()), "Executing")
        XCTAssertEqual(IntakeStatePill.tint(for: IntakeDisplayStatus.derive(released(), taskStatuses: nil)), .accentColor)
        XCTAssertEqual(IntakeStatePill.stateName(.released), "Executing")
    }

    func testExecutingCountsTheClosedTasks() {
        let i = released()
        let s = status(i, ["bd-1": "closed", "bd-2": "open", "bd-3": "in_progress"])
        XCTAssertEqual(IntakeStatePill.label(for: i, status: s), "Executing · 1 of 3")
        XCTAssertEqual(IntakeStatePill.tint(for: s), .accentColor)
        XCTAssertEqual(IntakeStatePill.stateName(s), "Executing")
    }

    func testBlockedIsOrange() {
        let i = released()
        let s = status(i, ["bd-1": "closed", "bd-2": "blocked", "bd-3": "open"])
        XCTAssertEqual(IntakeStatePill.label(for: i, status: s), "Blocked · 1 of 3")
        XCTAssertEqual(IntakeStatePill.tint(for: s), .orange)
        XCTAssertEqual(IntakeStatePill.stateName(s), "Blocked")
    }

    func testWaitingIsNeutralAndNamesWhatItWaitsOn() {
        let i = released()
        let s = IntakeDisplayStatus.derive(i, taskStatuses: ["bd-1": "closed", "bd-2": "open", "bd-3": "open"],
                                           waitingTasks: ["bd-2", "bd-3"], waitingOn: ["Sign-off"])
        XCTAssertEqual(IntakeStatePill.label(for: i, status: s), "Waiting on gate · 1 of 3")
        XCTAssertEqual(IntakeStatePill.tint(for: s), .secondary)
        XCTAssertEqual(IntakeStatePill.stateName(s), "Waiting on gate")
        XCTAssertEqual(s.waitingOn, ["Sign-off"])
        let running = IntakeDisplayStatus.derive(i, taskStatuses: ["bd-1": "closed", "bd-2": "in_progress", "bd-3": "open"],
                                                 waitingTasks: ["bd-3"], waitingOn: ["Sign-off"])
        XCTAssertEqual(running.execution, .executing)
        XCTAssertEqual(running.waitingOn, [], "only a Waiting intake names what it waits on")
    }

    /// Neutral while it goes on by itself; orange means that a person is needed.
    func testLandingIsNeutralUntilItNeedsYou() {
        let i = released(), live = ["bd-1": "closed", "bd-2": "closed", "bd-3": "open"]
        for (needsYou, tint) in [(false, Color.secondary), (true, .orange)] {
            let s = IntakeDisplayStatus.derive(i, taskStatuses: live, landing: .open(needsYou: needsYou))
            XCTAssertEqual(IntakeStatePill.label(for: i, status: s), "Landing · 2 of 3")
            XCTAssertEqual(IntakeStatePill.stateName(s), "Landing")
            XCTAssertEqual(IntakeStatePill.tint(for: s), tint)
        }
    }

    func testAWaitForCodeIsNotCalledAGate() {
        let i = released()
        let s = IntakeDisplayStatus.derive(i, taskStatuses: ["bd-1": "closed", "bd-2": "open", "bd-3": "closed"],
                                           swarm: IntakeSwarmView(waitingForCode: ["bd-2": "Router"]))
        XCTAssertEqual(IntakeStatePill.label(for: i, status: s), "Waiting · 2 of 3")
        XCTAssertEqual(IntakeStatePill.stateName(s), "Waiting")
    }

    func testCompletedIsGreenAndOnlyWhenEveryTaskIsClosed() {
        let i = released()
        let s = status(i, ["bd-1": "closed", "bd-2": "closed", "bd-3": "closed"])
        XCTAssertEqual(IntakeStatePill.label(for: i, status: s), "Completed")
        XCTAssertEqual(IntakeStatePill.tint(for: s), .green)
        XCTAssertEqual(IntakeStatePill.stateName(s), "Completed")
    }

    func testPartialKeepsSayingPartialThroughTheProgression() {
        let i = released(.partiallyReleased)
        let running = status(i, ["bd-1": "closed", "bd-2": "open", "bd-3": "open"])
        XCTAssertEqual(IntakeStatePill.label(for: i, status: running), "Partial · Executing · 1 of 3")
        XCTAssertEqual(IntakeStatePill.stateName(running), "Partially released · Executing")
        let blocked = status(i, ["bd-1": "blocked", "bd-2": "open", "bd-3": "open"])
        XCTAssertEqual(IntakeStatePill.label(for: i, status: blocked), "Partial · Blocked · 0 of 3")
        let done = status(i, ["bd-1": "closed", "bd-2": "closed", "bd-3": "closed"])
        XCTAssertEqual(IntakeStatePill.label(for: i, status: done), "Partial · Completed")
        XCTAssertEqual(IntakeStatePill.stateName(done), "Partially released · Completed")
        // A warning state stays orange whatever its tasks do.
        for s in [running, blocked, done] { XCTAssertEqual(IntakeStatePill.tint(for: s), .orange) }
    }

    func testAReleaseThatWroteNoTasksKeepsItsStateWords() {
        let none = Intake(projectPath: "/tmp/p", intent: "x").with(state: .partiallyReleased)
        XCTAssertEqual(IntakeStatePill.label(for: none), "partial")
        XCTAssertEqual(IntakeStatePill.stateName(IntakeDisplayStatus.derive(none, taskStatuses: [:])), "Partially released")
    }

    func testStatesBeforeReleaseAreUntouchedByAStatus() {
        var i = Intake(projectPath: "/tmp/p", intent: "x")
        i.state = .review
        let s = IntakeDisplayStatus.derive(i, taskStatuses: nil)
        XCTAssertEqual(IntakeStatePill.label(for: i, status: s), "review")
        XCTAssertEqual(IntakeStatePill.tint(for: s), .orange)
        XCTAssertEqual(IntakeStatePill.stateName(s), "Review")
    }
}

private extension Intake {
    func with(state: IntakeState) -> Intake {
        var copy = self
        copy.state = state
        return copy
    }

    /// The detail header's eyebrow names the stage only, in words — never a code or "bead".
    func testStateNameForTheHeaderEyebrow() {
        XCTAssertEqual(IntakeStatePill.stateName(.shaping), "Shaping")
        XCTAssertEqual(IntakeStatePill.stateName(.awaitingChoice), "Choose fidelity")
        XCTAssertEqual(IntakeStatePill.stateName(.partiallyReleased), "Partially released")
    }
}
