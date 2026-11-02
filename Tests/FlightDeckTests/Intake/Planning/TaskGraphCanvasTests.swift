import IntakeKit
import XCTest
@testable import FlightDeck

final class TaskGraphCanvasTests: XCTestCase {
    private let rect = CGRect(x: 0, y: 0, width: 800, height: 400)
    private let start = DAGCamera(scale: 1, center: .zero)

    func testNoFitAtZeroSize() {
        XCTAssertNil(TaskGraphCanvas.fittedCamera(start, to: rect, viewport: .zero))
        XCTAssertNil(TaskGraphCanvas.fittedCamera(start, to: rect, viewport: CGSize(width: 0, height: 300)))
    }

    func testNoFitWithNothingToShow() {
        XCTAssertNil(TaskGraphCanvas.fittedCamera(start, to: .zero, viewport: CGSize(width: 600, height: 300)))
    }

    /// Zero size first, then a real one: the second still fits, and shows all of the rect.
    func testFitsOnceThereIsRoom() throws {
        XCTAssertNil(TaskGraphCanvas.fittedCamera(start, to: rect, viewport: .zero))
        let camera = try XCTUnwrap(TaskGraphCanvas.fittedCamera(start, to: rect, viewport: CGSize(width: 600, height: 300)))
        XCTAssertEqual(camera.center, CGPoint(x: 400, y: 200))
        XCTAssertLessThanOrEqual(rect.width * camera.scale, 600)
        XCTAssertLessThanOrEqual(rect.height * camera.scale, 300)
    }
}
