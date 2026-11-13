import XCTest
import FleetKit

/// The architecture view's added and removed colours (spec §3): the system green and red with
/// brightness and saturation each multiplied by 0.9, in HSB. The maths is here; the dynamic
/// colours that resolve the system colour per appearance are `ArchView`'s (`ArchPaletteTests`).
final class ArchToneTests: XCTestCase {
    func testSaturationAndBrightnessAreEachMultipliedByNineTenthsAndHueAndAlphaStay() {
        let out = ArchTone.softened(hue: 0.33, saturation: 0.8, brightness: 0.5, alpha: 0.7)
        XCTAssertEqual(out.hue, 0.33, accuracy: 1e-9)
        XCTAssertEqual(out.saturation, 0.72, accuracy: 1e-9)
        XCTAssertEqual(out.brightness, 0.45, accuracy: 1e-9)
        XCTAssertEqual(out.alpha, 0.7, accuracy: 1e-9)
    }

    func testAFullyBrightColourDropsToNinetyPercent() {
        let out = ArchTone.softened(hue: 0, saturation: 1, brightness: 1, alpha: 1)
        XCTAssertEqual(out.saturation, 0.9, accuracy: 1e-9)
        XCTAssertEqual(out.brightness, 0.9, accuracy: 1e-9)
    }

    func testGreyAndBlackStayWhereTheyAre() {
        let out = ArchTone.softened(hue: 0, saturation: 0, brightness: 0, alpha: 1)
        XCTAssertEqual(out.saturation, 0)
        XCTAssertEqual(out.brightness, 0)
    }

    func testTheFactorIsOneTenthOff() {
        XCTAssertEqual(ArchTone.factor, 0.9)
    }
}
