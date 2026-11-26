import UIKit
import XCTest
@testable import FlightDeckMobile

/// The plan view may turn to landscape; everything else stays portrait. Pushing the reader over
/// the outline opens the gate twice, in either order with the outline's disappearance, and the
/// app goes back to portrait only once both are gone.
@MainActor
final class OrientationGateTests: XCTestCase {
    func testLandscapeOnlyWhileAPlanScreenIsShown() {
        let gate = OrientationGate()
        XCTAssertEqual(gate.mask, .portrait)
        gate.open()                       // the outline
        XCTAssertEqual(gate.mask, .allButUpsideDown)
        gate.open()                       // the reader pushed over it
        gate.close()                      // the outline's disappearance
        XCTAssertEqual(gate.mask, .allButUpsideDown, "the reader is still shown")
        gate.close()                      // back out of the reader
        XCTAssertEqual(gate.mask, .portrait)
        gate.close()                      // an unmatched close never goes negative
        XCTAssertEqual(gate.holders, 0)
        XCTAssertEqual(gate.mask, .portrait)
    }

    func testTheInfoPlistAllowsLandscapeForTheGateToOpen() throws {
        let listed = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "UISupportedInterfaceOrientations") as? [String])
        XCTAssertEqual(Set(listed), ["UIInterfaceOrientationPortrait", "UIInterfaceOrientationLandscapeLeft",
                                     "UIInterfaceOrientationLandscapeRight"])
    }
}
