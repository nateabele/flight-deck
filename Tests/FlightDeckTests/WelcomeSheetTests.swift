import XCTest
@testable import FlightDeck

/// The welcome screen's picture and keys. What an answer records is `FirstRunTests`.
final class WelcomeSheetTests: XCTestCase {
    func testEveryAnswerHasOneKeyThatSaysWhatItDoes() {
        XCTAssertEqual(FirstRunSheet.answers.map(\.mode), [.developer, .guidedExplain, .guided])
        XCTAssertEqual(FirstRunSheet.answers.map(\.title), ["Yes", "A little", "No"])
        XCTAssertEqual(FirstRunSheet.answers.map(\.identifier), ["first-run-yes", "first-run-little", "first-run-no"])
        XCTAssertTrue(FirstRunSheet.answers.allSatisfy { !$0.detail.isEmpty })
    }

    /// Pointing at any key has to change the picture, also from the resting one, or that key looks dead.
    func testEachAnswerHasItsOwnSky() {
        let skies = [nil, GuideMode.developer, .guidedExplain, .guided].map(FirstRunSheet.sky(for:))
        for (index, sky) in skies.enumerated() {
            XCTAssertEqual(sky.night + sky.dawn + sky.day, 1, accuracy: 0.0001)
            XCTAssertFalse(skies[(index + 1)...].contains(sky))
        }
    }
}
