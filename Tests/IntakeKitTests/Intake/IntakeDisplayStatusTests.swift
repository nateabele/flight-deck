import XCTest
import IntakeKit

final class IntakeDisplayStatusTests: XCTestCase {
    private func released(_ state: IntakeState = .released, tasks: [String: String] = ["a": "bd-1", "b": "bd-2", "c": "bd-3"]) -> Intake {
        var i = Intake(projectPath: "/p", intent: "x")
        i.state = state
        i.release = ReleaseRecord(releasedAt: Date(timeIntervalSince1970: 1), appliedSteps: tasks.count, idMap: tasks)
        return i
    }

    private func statuses(_ a: String, _ b: String, _ c: String) -> [String: String] {
        ["bd-1": a, "bd-2": b, "bd-3": c]
    }

    private func status(_ i: Intake, _ live: [String: String]?, blocked: Set<String> = []) -> IntakeDisplayStatus {
        IntakeDisplayStatus.derive(i, taskStatuses: live, blockedTasks: blocked)
    }

    func testAllOpenIsExecuting() {
        let s = status(released(), statuses("open", "open", "open"))
        XCTAssertEqual(s.execution, .executing)
        XCTAssertEqual(s.done, 0)
        XCTAssertEqual(s.total, 3)
        XCTAssertFalse(s.isPartial)
    }

    func testSomeClosedIsStillExecuting() {
        let s = status(released(), statuses("closed", "closed", "in_progress"))
        XCTAssertEqual(s.execution, .executing)
        XCTAssertEqual(s.done, 2)
    }

    func testABlockedTaskBlocksTheIntake() {
        XCTAssertEqual(status(released(), statuses("closed", "blocked", "open")).execution, .blocked)
    }

    func testAnAgentsDeclaredBlockOnAnOpenTaskBlocksTheIntake() {
        XCTAssertEqual(status(released(), statuses("open", "in_progress", "open"), blocked: ["bd-2"]).execution, .blocked)
    }

    func testBlockClearedGoesBackToExecuting() {
        let live = statuses("open", "in_progress", "open")
        XCTAssertEqual(status(released(), live, blocked: ["bd-2"]).execution, .blocked)
        XCTAssertEqual(status(released(), live, blocked: []).execution, .executing)
    }

    func testABlockOnAClosedTaskOrAnotherIntakesTaskIsIgnored() {
        XCTAssertEqual(status(released(), statuses("closed", "open", "open"), blocked: ["bd-1", "bd-other"]).execution, .executing)
    }

    func testWaitingOnAPrerequisiteIsNotBlocked() {
        // A task behind an open dependency is plain `open` in br: ordinary execution.
        XCTAssertEqual(status(released(), statuses("in_progress", "open", "open")).execution, .executing)
        XCTAssertEqual(status(released(), statuses("open", "deferred", "open")).execution, .executing)
    }

    /// A paused swarm runs nothing: open tasks wait on a Resume, so the intake reads Paused. A stuck
    /// task still reads Blocked, and a finished intake Completed, whatever the swarm does.
    func testAPausedSwarmPausesAnIntakeWithOpenTasks() {
        let i = released()
        func paused(_ live: [String: String]?, blocked: Set<String> = []) -> IntakeDisplayStatus.Execution? {
            IntakeDisplayStatus.derive(i, taskStatuses: live, blockedTasks: blocked, swarmPaused: true).execution
        }
        XCTAssertEqual(paused(statuses("closed", "open", "open")), .paused)
        XCTAssertEqual(paused(nil), .paused, "before a read lands")
        XCTAssertEqual(paused(statuses("closed", "blocked", "open")), .blocked)
        XCTAssertEqual(paused(statuses("open", "open", "open"), blocked: ["bd-1"]), .blocked)
        XCTAssertEqual(paused(statuses("closed", "closed", "closed")), .completed)
        XCTAssertEqual(IntakeDisplayStatus.Execution.paused.word, "Paused")
    }

    func testEveryTaskClosedIsCompleted() {
        let s = status(released(), statuses("closed", "closed", "closed"))
        XCTAssertEqual(s.execution, .completed)
        XCTAssertEqual(s.done, 3)
    }

    func testADeletedTaskCountsAsClosed() {
        XCTAssertEqual(status(released(), statuses("closed", "tombstone", "closed")).execution, .completed)
    }

    func testBlockedBeatsCompletedOnlyForUnclosedTasks() {
        XCTAssertEqual(status(released(), statuses("closed", "closed", "closed"), blocked: ["bd-3"]).execution, .completed)
    }

    func testUnreadTasksAreNeverCompleted() {
        XCTAssertEqual(status(released(), nil).execution, .executing)
        XCTAssertNil(status(released(), nil).done)
    }

    func testATaskTheReadDoesNotHaveIsNotClosed() {
        XCTAssertEqual(status(released(), ["bd-1": "closed", "bd-2": "closed"]).execution, .executing)
    }

    func testPartialReleaseFollowsTheSameProgression() {
        let i = released(.partiallyReleased)
        XCTAssertEqual(status(i, statuses("open", "open", "open")).execution, .executing)
        XCTAssertEqual(status(i, statuses("open", "blocked", "open")).execution, .blocked)
        let done = status(i, statuses("closed", "closed", "closed"))
        XCTAssertEqual(done.execution, .completed)
        XCTAssertTrue(done.isPartial)
        XCTAssertEqual(done.state, .partiallyReleased)
    }

    func testNoTasksLandedHasNoProgression() {
        let none = released(.partiallyReleased, tasks: [:])
        XCTAssertNil(status(none, [:]).execution)
        XCTAssertTrue(status(none, [:]).isPartial)
        var noRecord = released()
        noRecord.release = nil
        XCTAssertNil(status(noRecord, nil).execution)
        XCTAssertNil(status(released(tasks: [:]), [:]).execution)
    }

    func testStatesBeforeReleaseAreUnchanged() {
        let states: [IntakeState] = [.triaging, .needsAnswers, .awaitingChoice, .parked, .review, .releasing,
                                     .failed, .interrupted, .discarded, .shaping]
        for state in states {
            var i = released(state)
            i.state = state
            let s = status(i, statuses("closed", "closed", "closed"), blocked: ["bd-1"])
            XCTAssertNil(s.execution, "\(state)")
            XCTAssertEqual(s.state, state)
            XCTAssertFalse(s.isPartial)
        }
    }

    func testTheRawStateIsNeverChanged() {
        XCTAssertEqual(IntakeState.released.rawValue, "released")
        XCTAssertEqual(IntakeState.partiallyReleased.rawValue, "partiallyReleased")
        XCTAssertEqual(status(released(), statuses("closed", "closed", "closed")).state, .released)
    }

    func testTheWordsAreOneVocabulary() {
        XCTAssertEqual(IntakeDisplayStatus.Execution.executing.word, "Executing")
        XCTAssertEqual(IntakeDisplayStatus.Execution.blocked.word, "Blocked")
        XCTAssertEqual(IntakeDisplayStatus.Execution.completed.word, "Completed")
    }
}
