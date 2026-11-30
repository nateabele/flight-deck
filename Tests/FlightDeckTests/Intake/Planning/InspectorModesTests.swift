import IntakeKit
import XCTest
@testable import FlightDeck

/// The Needs inspector mode (⌥⌘4): offered in every state, hosting the needs list, labelled with
/// the count of needs still waiting.
final class InspectorModesTests: XCTestCase {
    private typealias M = DetailLayout.InspectorMode

    func testNeedsModeOfferedEverywhere() {
        XCTAssertTrue(DetailLayout.inspectorModes(preset: .bead).contains(.needs), "a single task still has needs")
        XCTAssertTrue(DetailLayout.inspectorModes(preset: .fullPlan).contains(.needs))
        XCTAssertTrue(DetailLayout.inspectorModes(preset: nil).contains(.needs))
        XCTAssertEqual(DetailLayout.inspectorModes(preset: .fullPlan, hasTasks: true), [M.notes, .rounds, .task, .needs],
                       "Needs comes last")
        XCTAssertEqual(DetailLayout.inspectorModes(preset: .bead), [M.notes, .needs])
        let released = InspectorModeActions(intakeID: UUID(), modes: DetailLayout.inspectorModes(preset: .fullPlan),
                                            mode: { .needs }, select: { _ in })
        XCTAssertTrue(released.offers(.needs))
        XCTAssertTrue(InspectorModeActions(intakeID: UUID(), modes: [], mode: { .notes }, select: { _ in }).offers(.needs))
    }

    func testInspectorContentForNeeds() {
        typealias I = DetailLayout.InspectorContent
        for state in [IntakeState.shaping, .review, .released, .partiallyReleased, .triaging] {
            XCTAssertEqual(DetailLayout.inspector(for: state, preset: .fullPlan, mode: .needs), I.needs, "\(state)")
        }
        XCTAssertEqual(DetailLayout.inspector(for: .review, preset: .bead, mode: .needs), I.needs)
        XCTAssertEqual(DetailLayout.inspectorMode(stored: .needs, preset: .bead), M.needs, "a remembered Needs survives")
    }

    func testShortcutFour() {
        XCTAssertEqual(M.needs.shortcut, "4")
        XCTAssertEqual(M.needs.title, "Needs")
        XCTAssertEqual(M.needs.symbol, "exclamationmark.bubble")
        XCTAssertEqual(M.allCases.map(\.shortcut), ["1", "2", "3", "4"])
    }

    func testSegmentLabelCountsUnmetNeeds() {
        XCTAssertEqual(InspectorModeHeader.label(.needs, unmetNeeds: 3), "Needs (3)")
        XCTAssertEqual(InspectorModeHeader.label(.needs, unmetNeeds: 0), "Needs")
        XCTAssertEqual(InspectorModeHeader.label(.notes, unmetNeeds: 3), "Notes")
    }
}
