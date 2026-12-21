import AppKit
import IntakeKit
import SwiftUI
import XCTest
@testable import FlightDeck

/// The collapsed Intakes list's pure parts: each state's mark (`IntakeRailMark`) and the ↑/↓
/// selection walk (`IntakeRailNavigation`).
final class IntakeRailTests: XCTestCase {
    /// Spelled out rather than `CaseIterable` (IntakeKit doesn't conform): the switch in
    /// `IntakeRailMark.mark(for:)` is what fails to compile on a new case; this list is what
    /// makes the tests below cover it.
    static let every: [IntakeState] = [.triaging, .needsAnswers, .awaitingChoice, .shaping, .parked, .review,
                                       .releasing, .released, .partiallyReleased, .failed, .interrupted, .discarded]

    func testEveryStateHasItsOwnRealSymbol() {
        let symbols = Self.every.map { IntakeRailMark.mark(for: $0).symbol }
        XCTAssertEqual(Set(symbols).count, Self.every.count, "two states sharing a glyph can't be told apart in the rail: \(symbols)")
        for (state, symbol) in zip(Self.every, symbols) {
            // A misspelled SF Symbol name draws nothing at all — an empty circle in the rail.
            XCTAssertNotNil(NSImage(systemSymbolName: symbol, accessibilityDescription: nil), "\(state): no SF Symbol \(symbol)")
        }
    }

    /// The pill's colour language, never a second one: the rail and the list must agree on what
    /// is orange.
    func testTintIsThePills() {
        for state in Self.every {
            XCTAssertEqual(IntakeRailMark.mark(for: state).tint, IntakeStatePill.tint(for: state), "\(state)")
        }
    }

    /// The states that want the human are a solid disc — the one thing a glance down the rail
    /// has to find — and exactly those: the same set `IntakeState.needsAttention` (the
    /// sidebar badge) counts, and every one of them orange.
    func testAttentionStatesAreFilled() {
        for state in Self.every {
            let mark = IntakeRailMark.mark(for: state)
            XCTAssertEqual(mark.filled, state.needsAttention, "\(state)")
            if mark.filled { XCTAssertEqual(mark.tint, .orange, "\(state)") }
        }
    }

    /// VoiceOver reads a rail row as its title and its state, the pill's words.
    func testAccessibilityLabelIsTitleAndState() {
        var intake = Intake(projectPath: "/p", intent: "Add a dark mode toggle. It should follow the system by default.")
        intake.state = .needsAnswers
        XCTAssertEqual(IntakeRailMark.accessibilityLabel(for: intake), "Add a dark mode toggle, needs answers")
        intake.state = .released
        intake.release = ReleaseRecord(releasedAt: Date(), appliedSteps: 1, idMap: [:])
        XCTAssertEqual(IntakeRailMark.accessibilityLabel(for: intake), "Add a dark mode toggle, released · 1 step")
    }

    // MARK: - A released intake follows its tasks

    private func released(_ state: IntakeState = .released) -> Intake {
        var i = Intake(projectPath: "/p", intent: "Add a dark mode toggle.")
        i.state = state
        i.release = ReleaseRecord(releasedAt: Date(), appliedSteps: 2, idMap: ["a": "bd-1", "b": "bd-2"])
        return i
    }

    private func mark(_ i: Intake, _ live: [String: String]?, blocked: Set<String> = []) -> IntakeRailMark {
        let status = IntakeDisplayStatus.derive(i, taskStatuses: live, blockedTasks: blocked)
        return .mark(for: status, needsYou: status.needsAttention(now: Date()))
    }

    func testOnlyACompletedIntakeGetsTheCheckmark() {
        let i = released()
        XCTAssertEqual(mark(i, ["bd-1": "closed", "bd-2": "closed"]).symbol, "checkmark")
        XCTAssertEqual(mark(i, ["bd-1": "closed", "bd-2": "closed"]).tint, .green)
        for live in [["bd-1": "open", "bd-2": "open"], ["bd-1": "closed", "bd-2": "in_progress"], nil] as [[String: String]?] {
            XCTAssertNotEqual(mark(i, live).symbol, "checkmark", "\(String(describing: live))")
            XCTAssertEqual(mark(i, live).tint, .accentColor)
            XCTAssertFalse(mark(i, live).filled)
        }
        XCTAssertNotEqual(IntakeRailMark.mark(for: IntakeState.released).symbol, "checkmark")
    }

    func testBlockedIsASolidOrangeDisc() {
        let i = released()
        let blocked = mark(i, ["bd-1": "open", "bd-2": "blocked"])
        XCTAssertEqual(blocked.tint, .orange)
        XCTAssertTrue(blocked.filled)
        XCTAssertEqual(mark(i, ["bd-1": "open", "bd-2": "open"], blocked: ["bd-2"]), blocked)
        XCTAssertNotEqual(blocked.symbol, mark(i, nil).symbol)
        XCTAssertNotEqual(blocked.symbol, "checkmark")
    }

    /// Every state that needs the human is a solid disc, not only Blocked.
    func testEveryHonestStateThatNeedsYouIsASolidDisc() {
        let now = Date()
        let live = ["bd-1": "open", "bd-2": "open"]
        let views: [(IntakeSwarmView, Set<String>)] = [
            (IntakeSwarmView(runnable: true), ["bd-1"]),                                  // waiting on you
            (IntakeSwarmView(stalled: ["bd-1"], runnable: true), []),                     // stalled
            (IntakeSwarmView(runnable: true, unstaffedSince: now - 300), []),             // unstaffed
            (IntakeSwarmView(pause: .system(banner: "x", since: now - 1_800), runnable: true), []),
        ]
        for (view, needs) in views {
            let status = IntakeDisplayStatus.derive(released(), taskStatuses: live, needTasks: needs, swarm: view, now: now)
            XCTAssertTrue(status.needsAttention(now: now), "\(String(describing: status.execution))")
            XCTAssertTrue(IntakeRailMark.mark(for: status, needsYou: true).filled)
        }
        let quiet = IntakeDisplayStatus.derive(released(), taskStatuses: live, swarm: IntakeSwarmView(active: ["bd-1"]), now: now)
        XCTAssertFalse(quiet.needsAttention(now: now))
        XCTAssertFalse(IntakeRailMark.mark(for: quiet, needsYou: false).filled)
        // The disc follows the service's needs-you answer, not a clock read in the view's body.
        let paused = IntakeDisplayStatus.derive(released(), taskStatuses: live,
                                                swarm: IntakeSwarmView(pause: .system(banner: "x", since: now), runnable: true), now: now)
        XCTAssertNotEqual(IntakeRailMark.mark(for: paused, needsYou: false), IntakeRailMark.mark(for: paused, needsYou: true))
    }

    func testLandingIsAQuietArrivalUntilItNeedsYou() {
        func mark(_ needsYou: Bool) -> IntakeRailMark {
            .mark(for: IntakeDisplayStatus.derive(released(), taskStatuses: ["bd-1": "closed", "bd-2": "closed"], landing: .open(needsYou: needsYou)),
                  needsYou: needsYou)
        }
        XCTAssertEqual(mark(false), IntakeRailMark(symbol: "airplane.arrival", tint: .secondary, filled: false))
        XCTAssertEqual(mark(true), IntakeRailMark(symbol: "airplane.arrival", tint: .orange, filled: true))
        XCTAssertNotNil(NSImage(systemSymbolName: "airplane.arrival", accessibilityDescription: nil))
    }

    func testWaitingIsAQuietHourglassNotADisc() {
        let waiting = IntakeRailMark.mark(for: IntakeDisplayStatus.derive(
            released(), taskStatuses: ["bd-1": "closed", "bd-2": "open"], waitingTasks: ["bd-2"]), needsYou: false)
        XCTAssertEqual(waiting.symbol, "hourglass")
        XCTAssertEqual(waiting.tint, .secondary)
        XCTAssertFalse(waiting.filled)
    }

    func testAPartialReleaseStaysTheWarningDiscThroughTheProgression() {
        let i = released(.partiallyReleased)
        for live in [["bd-1": "open", "bd-2": "open"], ["bd-1": "blocked", "bd-2": "open"], ["bd-1": "closed", "bd-2": "closed"]] {
            let m = mark(i, live)
            XCTAssertEqual(m.tint, .orange, "\(live)")
            XCTAssertTrue(m.filled, "\(live)")
        }
        XCTAssertEqual(mark(i, ["bd-1": "closed", "bd-2": "closed"]).symbol, "checkmark")
        XCTAssertNotEqual(mark(i, ["bd-1": "open", "bd-2": "open"]).symbol, "checkmark")
    }

    func testOtherStatesKeepTheirMarkWhateverTheStatus() {
        var i = released()
        i.state = .review
        XCTAssertEqual(mark(i, ["bd-1": "closed", "bd-2": "closed"]), .mark(for: .review))
    }

    func testTheRowIsReadAsItsStatus() {
        let i = released()
        let s = IntakeDisplayStatus.derive(i, taskStatuses: ["bd-1": "closed", "bd-2": "closed"])
        XCTAssertEqual(IntakeRailMark.accessibilityLabel(for: i, status: s), "Add a dark mode toggle, Completed")
    }

    // MARK: - Navigation

    private let ids = [UUID(), UUID(), UUID()]

    func testArrowsWalkTheRowsAndStopAtTheEnds() {
        XCTAssertEqual(IntakeRailNavigation.move(ids[0], by: 1, in: ids), ids[1])
        XCTAssertEqual(IntakeRailNavigation.move(ids[1], by: -1, in: ids), ids[0])
        // Clamped, as a List is: ↓ on the last row stays put rather than wrapping to the top.
        XCTAssertEqual(IntakeRailNavigation.move(ids[2], by: 1, in: ids), ids[2])
        XCTAssertEqual(IntakeRailNavigation.move(ids[0], by: -1, in: ids), ids[0])
    }

    func testArrowsWithNothingSelectedStartAtTheNearEnd() {
        XCTAssertEqual(IntakeRailNavigation.move(nil, by: 1, in: ids), ids[0])
        XCTAssertEqual(IntakeRailNavigation.move(nil, by: -1, in: ids), ids[2])
        // A selection the rail no longer lists (discarded) counts as none.
        XCTAssertEqual(IntakeRailNavigation.move(UUID(), by: 1, in: ids), ids[0])
        XCTAssertNil(IntakeRailNavigation.move(nil, by: 1, in: []))
    }
}
