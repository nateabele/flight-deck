import FleetKit
import XCTest
@testable import FlightDeckMobile

/// A tab whose conversation is moving to another account (or project) cannot take a message
/// for a few seconds. The phone says so, in the list, the timeline footer and the composer,
/// instead of accepting a message the Mac would refuse or type into the agent it is retiring.
@MainActor
final class SessionMovingDisplayTests: XCTestCase {
    private func session(moving: String?, activity: String? = "idle") -> WireSession {
        WireSession(id: UUID(), title: "t", agent: "claude", activity: activity, moving: moving)
    }

    func testTheCaptionNamesWhatTheTabIsMovingTo() {
        XCTAssertEqual(SessionStatusGlyph.movingCaption(for: session(moving: WireSessionMove.account)),
                       "Switching accounts…")
        XCTAssertEqual(SessionStatusGlyph.movingCaption(for: session(moving: WireSessionMove.project)),
                       "Moving to another project…")
        XCTAssertEqual(SessionStatusGlyph.movingCaption(for: session(moving: "somewhere-new")), "Moving…")
        XCTAssertNil(SessionStatusGlyph.movingCaption(for: session(moving: nil)))
    }

    /// The old agent's status is dropped mid-move, so `activity` is nil for part of it. The
    /// label must still say what is happening rather than nothing.
    func testTheLabelSaysSoEvenWithNoAgentRunning() {
        XCTAssertEqual(SessionStatusGlyph.label(for: session(moving: WireSessionMove.account, activity: nil)),
                       "Switching accounts…")
        XCTAssertEqual(SessionStatusGlyph.label(for: session(moving: WireSessionMove.account, activity: "busy")),
                       "Switching accounts…")
    }

    func testTheTimelineFooterShowsTheMoveAsWork() {
        XCTAssertEqual(SessionTimelineScreen.activityFooter(for: session(moving: WireSessionMove.account, activity: nil)),
                       .working("Switching accounts…"))
    }

    func testTheComposerIsUnavailableWhileTheTabMoves() {
        XCTAssertEqual(PromptComposer.unavailable(for: session(moving: WireSessionMove.account)),
                       "Switching accounts. This tab takes messages again in a few seconds.")
        XCTAssertEqual(PromptComposer.unavailable(for: session(moving: WireSessionMove.project, activity: nil)),
                       "Moving to another project. This tab takes messages again in a few seconds.")
        XCTAssertNil(PromptComposer.unavailable(for: session(moving: nil)))
    }
}
