import XCTest

/// Stray keys again, in a window ordered in off the screen. SwiftUI gives a control the keyboard in no
/// other window, so if the card ever goes back to SwiftUI's buttons, only these tests can catch it.
/// Run on the UI-test Mac only.
@MainActor
final class BriefConfirmCardLiveTests: XCTestCase {
    private var fixture: BriefCardFixture!

    override func setUp() async throws { fixture = try BriefCardFixture(parked: true) }
    override func tearDown() async throws { fixture.tearDown() }

    func testKeysMeantForTheTerminalAnswerNothing() async { await fixture.checkKeysMeantForTheTerminalAnswerNothing() }
    func testSpaceOnConfirmNeverConfirmsTextThatJustChanged() async throws { try await fixture.checkSpaceOnConfirmNeverConfirmsTextThatJustChanged() }
    func testSpaceOnConfirmNeverConfirmsTheNextCard() async throws { try await fixture.checkSpaceOnConfirmNeverConfirmsTheNextCard() }
}
