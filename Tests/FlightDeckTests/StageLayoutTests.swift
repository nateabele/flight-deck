import AppKit
import XCTest
@testable import FlightDeck

/// Where the stage stands, and how its keys do.
final class StageLayoutTests: XCTestCase {
    private let cell: CGFloat = 8

    private func terminal(_ width: CGFloat, height: CGFloat = 700, cell: CGFloat? = 8, scale: CGFloat = 1, isOpen: Bool = false) -> CGRect {
        StageSplit.frames(in: CGSize(width: width, height: height), cell: cell, scale: scale, isOpen: isOpen).terminal
    }

    /// Hiding the stage once left nothing on the screen that could bring it back.
    func testAHiddenStageLeavesItsHandleAtTheEdge() {
        func frames(_ width: CGFloat, hidden: Bool = true) -> (terminal: CGRect, stage: CGRect, handle: CGRect) {
            StageSplit.frames(in: CGSize(width: width, height: 700), cell: cell, scale: 1, isOpen: false, isHidden: hidden)
        }
        let strip = StageHandle.width
        XCTAssertEqual(frames(1600).handle, CGRect(x: 1600 - strip, y: 0, width: strip, height: 700))
        XCTAssertEqual(frames(1600).terminal, CGRect(x: 0, y: 0, width: 1600 - strip, height: 700))
        XCTAssertEqual(frames(500).handle, CGRect(x: 0, y: 700 - strip, width: 500, height: strip), "folded, it goes out at the foot")
        XCTAssertEqual(frames(500).terminal, CGRect(x: 0, y: 0, width: 500, height: 700 - strip))
        for width in [500, 1600] as [CGFloat] {
            XCTAssertEqual(frames(width).stage, frames(width, hidden: false).stage, "it slides out of the place it had")
        }
    }

    func testThePanelTakesTheWidthItIsDraggedTo() {
        func panel(_ wanted: CGFloat?, in width: CGFloat = 1400) -> CGFloat {
            StageSplit.frames(in: CGSize(width: width, height: 700), cell: cell, scale: 1, isOpen: false, wanted: wanted).stage.width
        }
        XCTAssertEqual(panel(nil), 520, "as before until somebody drags it")
        XCTAssertEqual(panel(700), 700, accuracy: cell)
        XCTAssertEqual(panel(100), 340, "never too narrow for its keys")
        XCTAssertEqual(panel(5000), 1400 - 50 * cell - StageArrangement.padding, "never over the last 50 columns of the terminal")
        for wanted in stride(from: CGFloat(340), through: 900, by: 3) {
            let terminal = 1400 - panel(wanted) - StageArrangement.padding
            if panel(wanted) > 340 { XCTAssertEqual(terminal.truncatingRemainder(dividingBy: cell), 0, "whole columns, so a drag reflows once a column") }
        }
        let narrow = StageSplit.frames(in: CGSize(width: 760, height: 700), cell: cell, scale: 1, isOpen: false, wanted: 600)
        XCTAssertEqual(narrow.stage.minX, 0, "a narrow window still folds it")
    }

    func testTheTerminalKeepsEightyColumnsAtEveryWidth() {
        for cell in [6.5, 8, 11, 16] as [CGFloat] {
            for scale in [0.9, 1, 1.6] as [CGFloat] {
                for width in stride(from: CGFloat(400), through: 3000, by: 7) {
                    let frames = StageSplit.frames(in: CGSize(width: width, height: 700), cell: cell, scale: scale, isOpen: false)
                    if frames.stage.minX > 0 {
                        XCTAssertGreaterThanOrEqual(frames.terminal.width, 80 * cell + StageArrangement.padding)
                        XCTAssertGreaterThanOrEqual(frames.stage.width, (340 * scale).rounded(.down))
                        XCTAssertLessThanOrEqual(frames.stage.width, 520 * scale)
                        XCTAssertEqual(frames.terminal.height, 700)
                    } else {
                        XCTAssertEqual(frames.terminal.width, width, "folded, the terminal has the whole width")
                        XCTAssertEqual(frames.stage.minY, frames.terminal.maxY)
                    }
                }
            }
        }
    }

    func testItFoldsWhereThePanelWouldNotFit() {
        XCTAssertEqual(StageArrangement.fit(width: 80 * 8 + 8 + 340, cell: cell, scale: 1), .beside(panel: 340))
        XCTAssertEqual(StageArrangement.fit(width: 80 * 8 + 8 + 339, cell: cell, scale: 1), .folded(console: StageArrangement.foldedHeight(1)))
    }

    /// The window the app first opens, on the smallest MacBook's screen and on a big one.
    func testAFirstWindowGrowsUntilThePlanStandsBesideTheTerminal() {
        let first = CGRect(x: 256, y: 141, width: 1000, height: 700), sidebar: CGFloat = 240
        func fits(_ window: CGRect) -> Bool {
            if case .beside = StageArrangement.fit(width: window.width - sidebar, cell: cell, scale: 1) { true } else { false }
        }
        XCTAssertFalse(fits(first))
        for screen in [CGRect(x: 0, y: 60, width: 1440, height: 815), CGRect(x: -2560, y: 0, width: 2560, height: 1415)] {
            let start = first.offsetBy(dx: screen.minX, dy: 0), grown = StageArrangement.roomy(start, in: screen)
            XCTAssertTrue(fits(grown))
            XCTAssertTrue(screen.contains(grown), "\(grown) on \(screen)")
        }
        let wide = CGRect(x: 0, y: 0, width: 1800, height: 1000)
        XCTAssertEqual(StageArrangement.roomy(wide, in: CGRect(x: 0, y: 0, width: 2560, height: 1415)), wide, "a window they made big stays as it is")
        let small = CGRect(x: 0, y: 0, width: 1024, height: 700)
        XCTAssertEqual(StageArrangement.roomy(CGRect(x: 10, y: 10, width: 900, height: 600), in: small), small)
    }

    /// A reflow of the whole grid each time, and the person reading it.
    func testOpeningTheFoldedPlanDoesNotResizeTheTerminal() {
        XCTAssertEqual(terminal(760), terminal(760, isOpen: true))
        XCTAssertEqual(StageSplit.frames(in: CGSize(width: 760, height: 700), cell: 8, scale: 1, isOpen: true).stage, CGRect(x: 0, y: 0, width: 760, height: 700))
    }

    func testTheStageKnowsWhatItIsByWhereItWasPut() {
        func form(_ width: CGFloat, isOpen: Bool = false) -> StagePanel.Form {
            StageSplit.form(of: StageSplit.frames(in: CGSize(width: width, height: 700), cell: 8, scale: 1, isOpen: isOpen).stage)
        }
        XCTAssertEqual(form(1200), .beside)
        XCTAssertEqual(form(1200, isOpen: true), .beside, "the window was widened with the plan open")
        XCTAssertEqual(form(760), .folded(console: StageArrangement.foldedHeight(1), isOpen: false))
        guard case .folded(_, true) = form(760, isOpen: true) else { return XCTFail("not open") }
    }

    func testTheWordsFollowTheTerminalsSize() {
        XCTAssertEqual(StageScale.of(fontSize: nil, default: 13), 1)
        XCTAssertEqual(StageScale.of(fontSize: 13, default: 13), 1)
        XCTAssertEqual(StageScale.of(fontSize: 19.5, default: 13), 1.5)
        XCTAssertEqual(StageScale.of(fontSize: 96, default: 13), 1.6)
        XCTAssertEqual(StageScale.of(fontSize: 4, default: 13), 0.9)
    }

    // MARK: Keys

    private func widest(_ label: String, _ size: CGFloat) -> CGFloat {
        label.split(separator: " ").map {
            (String($0) as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: .heavy, width: .expanded)]).width
        }.max() ?? 0
    }

    func testNoWordIsBrokenInAnyPanel() {
        let labels = ["Internationalisierungen!", "Something for my team", "WWWWWWWWWWWW WWWWWWWWWWW", "Yes"]
        for count in 1...4 {
            for width in [296, 386, 476] as [CGFloat] {
                let grid = StageKeyGrid.fit(Array(labels.prefix(count)), width: width)
                XCTAssertEqual(grid.rows.flatMap { $0 }, Array(0..<count))
                for row in grid.rows {
                    let room = (width - StageKeyGrid.spacing * CGFloat(row.count - 1)) / CGFloat(row.count) - StageKeyGrid.inset * 2
                    for label in row.map({ labels[$0] }) { XCTAssertLessThanOrEqual(widest(label, grid.size), room, "\(label) in \(width)") }
                }
            }
        }
    }

    func testLongLabelsStandOnTopOfEachOther() {
        XCTAssertEqual(StageKeyGrid.fit(["Yes", "No"], width: 386).rows, [[0, 1]])
        XCTAssertEqual(StageKeyGrid.fit(["My regulars", "Anyone nearby", "You decide"], width: 386).rows, [[0], [1, 2]])
        XCTAssertEqual(StageKeyGrid.fit(["Internationalisierungen!", "Donaudampfschifffahrten!"], width: 386).rows, [[0], [1]])
    }

    /// Folded, there is one height, so many long labels get two low rows and not a third line.
    func testTheFoldedKeysStayInTheirHeight() {
        let short = StageKeyGrid.fit(["Yes", "No"], width: 720, height: .strip)
        XCTAssertEqual(short.rows, [[0, 1]])
        XCTAssertFalse(short.isLow)
        let long = StageKeyGrid.fit(["Internationalisierungen!", "Something for my team", "Explain what you did to me", "No"], width: 520, height: .strip)
        XCTAssertEqual(long.rows, [[0, 1], [2, 3]])
        XCTAssertTrue(long.isLow)
    }

    /// A window 500 points high still has to show a plan above the keys.
    func testInALowPanelTheKeysGetLow() {
        let labels = ["Internationalisierungen!", "Donaudampfschifffahrten!", "Explain what you did to me", "No"]
        XCTAssertEqual(StageKeyGrid.fit(labels, width: 296, height: .low).rows, [[0], [1], [2], [3]])
        XCTAssertTrue(StageKeyGrid.fit(labels, width: 296, height: .low).isLow)
        XCTAssertEqual(StageKeyGrid.fit(["Yes", "No"], width: 296, height: .low).rows, [[0, 1]])
    }
}
