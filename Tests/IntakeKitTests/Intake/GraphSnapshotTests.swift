import XCTest
import IntakeKit

final class GraphSnapshotTests: XCTestCase {
    private func load(_ name: String) throws -> Data {
        try Data(contentsOf: try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: name, withExtension: "json", subdirectory: "Fixtures/Intake")))
    }
    func testDecodesBeadsAndEdges() throws {
        let g = try GraphSnapshot.decode(list: try load("br-list-all"), graph: try load("br-graph-all"))
        XCTAssertEqual(g.beads.count, 3)
        XCTAssertEqual(g.beads["t-lqw"]?.assignee, "BlueFalcon")
        XCTAssertEqual(g.beads["t-c1"]?.status, "closed")
        XCTAssertEqual(g.beads["t-5mi"]?.labels, ["x", "y"])
        XCTAssertEqual(g.edges, [DepEdge(dependent: "t-5mi", dependency: "t-lqw")])
    }
    func testListDecodesEstimateAndCloseReason() throws {
        let graph = Data(#"{"components":[]}"#.utf8)
        let with = try GraphSnapshot.decode(
            list: Data(#"{"issues":[{"id":"t-1","title":"T","status":"closed","estimated_minutes":30,"close_reason":"done"}]}"#.utf8),
            graph: graph)
        XCTAssertEqual(with.beads["t-1"]?.estimatedMinutes, 30)
        XCTAssertEqual(with.beads["t-1"]?.closeReason, "done")
        let without = try GraphSnapshot.decode(
            list: Data(#"{"issues":[{"id":"t-2","title":"T","status":"open"}]}"#.utf8), graph: graph)
        XCTAssertNil(without.beads["t-2"]?.estimatedMinutes)
        XCTAssertNil(without.beads["t-2"]?.closeReason)
    }
    func testEmptyGraphHasNoComponents() throws {
        let g = try GraphSnapshot.decode(list: Data(#"{"issues":[]}"#.utf8),
                                         graph: Data(#"{"components":[]}"#.utf8))
        XCTAssertTrue(g.beads.isEmpty); XCTAssertTrue(g.edges.isEmpty)
    }

    func testDescriptionIsReadFromListButNeverEncoded() throws {
        let list = Data(#"{"issues":[{"id":"a","title":"A","status":"open","description":"hello"}]}"#.utf8)
        let g = try GraphSnapshot.decode(list: list, graph: Data(#"{"components":[]}"#.utf8))
        XCTAssertEqual(g.beads["a"]?.description, "hello")
        let json = String(decoding: try IntakeJSON.encoder.encode(g), as: UTF8.self)
        XCTAssertFalse(json.contains("hello"))
        XCTAssertFalse(json.contains("description"))
    }

    func testListDecodesExternalRefAndNeverEncodesIt() throws {
        let ref = "fd:6F1C2B9A-0000-4000-8000-000000000001:n1"
        let list = Data(#"{"issues":[{"id":"a","title":"A","status":"open","external_ref":"\#(ref)"}]}"#.utf8)
        let g = try GraphSnapshot.decode(list: list, graph: Data(#"{"components":[]}"#.utf8))
        XCTAssertEqual(g.beads["a"]?.externalRef, ref)
        let json = String(decoding: try IntakeJSON.encoder.encode(g), as: UTF8.self)
        XCTAssertFalse(json.contains("external"))
        XCTAssertFalse(json.contains("fd:"))
    }
}
