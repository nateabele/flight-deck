import XCTest
@testable import FleetKit

/// The fold that turns a flat item list into rows, moved out of the phone's view so the
/// macOS suite can hold its one hard invariant: a tool result is paired with its call across a
/// page boundary and never dropped when its call sits on an adjacent page.
final class TimelineRenderTests: XCTestCase {
    private func item(_ id: String, _ kind: TimelineItem.Kind, callID: String? = nil) -> TimelineItem {
        TimelineItem(id: id, kind: kind, status: .complete,
                     body: TimelineItem.Body(text: id, callID: callID))
    }

    func testAProseRowFoldsToOneEntryWithNoResult() {
        let entries = TimelineRender.entries(from: [item("0#0", .assistantText)])
        XCTAssertEqual(entries.map(\.id), ["0#0"])
        XCTAssertNil(entries[0].result)
    }

    func testAToolResultIsFoldedIntoItsCallByCallID() {
        let entries = TimelineRender.entries(from: [
            item("0#0", .toolCall, callID: "tA"),
            item("10#0", .toolResult, callID: "tA"),
        ])
        XCTAssertEqual(entries.map(\.id), ["0#0"], "the result folds away into its call's row")
        XCTAssertEqual(entries[0].result?.id, "10#0")
    }

    /// The invariant this whole move exists to protect: a result whose call is NOT in the
    /// window must survive as its own row rather than being dropped.
    func testAToolResultWhoseCallIsAbsentSurvivesAsItsOwnRow() {
        let entries = TimelineRender.entries(from: [item("10#0", .toolResult, callID: "tA")])
        XCTAssertEqual(entries.map(\.id), ["10#0"])
        XCTAssertNil(entries[0].result)
    }

    /// Two tools running at once interleave; each result must pair with ITS call, never "the
    /// next result".
    func testInterleavedCallsPairEachResultWithItsOwnCall() {
        let entries = TimelineRender.entries(from: [
            item("0#0", .toolCall, callID: "tA"),
            item("10#0", .toolCall, callID: "tB"),
            item("20#0", .toolResult, callID: "tB"),
            item("30#0", .toolResult, callID: "tA"),
        ])
        XCTAssertEqual(entries.map(\.id), ["0#0", "10#0"])
        XCTAssertEqual(entries[0].result?.id, "30#0", "tA's call paired with tA's result")
        XCTAssertEqual(entries[1].result?.id, "20#0", "tB's call paired with tB's result")
    }

    /// The first result for a call wins; a duplicate result does not fold and stays a row.
    func testASecondResultForOneCallIsNotFoldedTwice() {
        let entries = TimelineRender.entries(from: [
            item("0#0", .toolCall, callID: "tA"),
            item("10#0", .toolResult, callID: "tA"),
            item("20#0", .toolResult, callID: "tA"),
        ])
        XCTAssertEqual(entries[0].result?.id, "10#0")
        XCTAssertEqual(entries.map(\.id), ["0#0", "20#0"],
                       "the call folds its first result; the second stands alone")
    }
}

/// A slash command and the output claude prints for it are one row, the way a tool call and
/// its result are.
final class TimelineRenderCommandTests: XCTestCase {
    private func notice(_ id: String, _ tool: String, _ text: String) -> TimelineItem {
        TimelineItem(id: id, kind: .systemNotice, status: .complete, body: .init(text: text, tool: tool))
    }

    func testACommandTakesTheOutputRightAfterIt() {
        let entries = TimelineRender.entries(from: [
            notice("0#0", "command-name", "/rename Phone"),
            notice("10#0", "local-command-stdout", "Session renamed to: Phone"),
            TimelineItem(id: "20#0", kind: .userTurn, status: .complete, body: .init(text: "hi")),
        ])
        XCTAssertEqual(entries.map(\.id), ["0#0", "20#0"])
        XCTAssertEqual(entries[0].result?.id, "10#0")
    }

    /// Output that is not right after a command is not that command's, and stays a row.
    func testOutputAfterSomethingElseStaysItsOwnRow() {
        let entries = TimelineRender.entries(from: [
            notice("0#0", "command-name", "/compact"),
            TimelineItem(id: "5#0", kind: .assistantText, status: .complete, body: .init(text: "ok")),
            notice("10#0", "local-command-stdout", "Compacted"),
        ])
        XCTAssertEqual(entries.map(\.id), ["0#0", "5#0", "10#0"])
        XCTAssertNil(entries[0].result)
    }

    /// Long output (a `/context` table) keeps its own row, which clamps and opens a screen;
    /// a command row never has to.
    func testLongOutputIsNotFolded() {
        let table = Array(repeating: "row", count: TimelineRender.commandOutputMaxLines + 1).joined(separator: "\n")
        let entries = TimelineRender.entries(from: [
            notice("0#0", "command-name", "/context"),
            notice("10#0", "local-command-stdout", table),
        ])
        XCTAssertEqual(entries.map(\.id), ["0#0", "10#0"])
        XCTAssertNil(entries[0].result)
    }

    /// One output, one command: a second command right after takes nothing from the first.
    func testOneOutputFoldsIntoOneCommand() {
        let entries = TimelineRender.entries(from: [
            notice("0#0", "command-name", "/a"),
            notice("10#0", "local-command-stdout", "A"),
            notice("20#0", "local-command-stdout", "B"),
        ])
        XCTAssertEqual(entries.map(\.id), ["0#0", "20#0"])
        XCTAssertEqual(entries[0].result?.id, "10#0")
    }
}
