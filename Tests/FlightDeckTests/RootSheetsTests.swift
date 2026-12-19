import XCTest
@testable import FlightDeck

/// The sheets over Flight Deck's window come up one at a time, in the order they were asked for.
@MainActor
final class RootSheetsTests: XCTestCase {
    func testTheSheetThatIsUpStaysAndTheOthersFollowInTurn() {
        let sheets = RootSheets()
        XCTAssertNil(sheets.up)
        sheets.ask(.brief, true)
        sheets.ask(.report, true)
        sheets.ask(.accountGuard, true)
        XCTAssertEqual(sheets.up, .brief, "somebody is reading it")
        sheets.ask(.brief, true)
        sheets.ask(.brief, false)
        XCTAssertEqual(sheets.up, .report)
        sheets.ask(.brief, true)
        XCTAssertEqual(sheets.up, .report, "asked again, it waits again")
        sheets.ask(.report, false)
        XCTAssertEqual(sheets.up, .accountGuard)
        sheets.ask(.accountGuard, false)
        XCTAssertEqual(sheets.up, .brief)
        sheets.ask(.brief, false)
        XCTAssertNil(sheets.up)
    }

    /// Withdrawn before its turn: a brief confirmed elsewhere must not leave an empty turn behind.
    func testASheetNoLongerWantedIsPassedOver() {
        let sheets = RootSheets()
        for sheet in [RootSheet.firstRun, .brief, .report] { sheets.ask(sheet, true) }
        sheets.ask(.brief, false)
        XCTAssertEqual(sheets.up, .firstRun)
        sheets.ask(.firstRun, false)
        XCTAssertEqual(sheets.up, .report)
    }

    /// SwiftUI lets the sheet whose modifier is innermost push out the one that is up, whoever is reading
    /// it. So every sheet here has to take its turn (`RootSheets`), a new one too.
    func testEverySheetOfTheWindowTakesItsTurn() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/FlightDeck")
        for file in ["RootView.swift", "BugReport/BugReportNotice.swift", "Guide/BriefConfirmSheet.swift"] {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
                .replacingOccurrences(of: "(?m)^\\s*//.*$", with: "", options: .regularExpression)
            XCTAssertNil(text.range(of: #"\.sheet\((item|isPresented):"#, options: .regularExpression), file)
            XCTAssertTrue(text.contains(".sheet(."), file)
        }
    }
}
