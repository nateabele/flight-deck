import XCTest
@testable import IntakeKit

final class SwarmPlannerEndingTests: XCTestCase {
    func testWhatASwarmDoesWhenNothingIsLeftToStart() {
        XCTAssertEqual(SwarmPlanner.ending(members: nil, statuses: [:]), .finish)
        XCTAssertEqual(SwarmPlanner.ending(members: ["t1"], statuses: nil), .keepGoing)
        XCTAssertEqual(SwarmPlanner.ending(members: ["t1", "t2"], statuses: ["t1": "open", "t2": "closed"]), .park)
        XCTAssertEqual(SwarmPlanner.ending(members: ["t1", "t2"], statuses: ["t1": "tombstone", "t2": "closed"]), .finish)
        XCTAssertEqual(SwarmPlanner.ending(members: ["t1"], statuses: [:]), .park, "unknown to the read is not closed")
    }
}
