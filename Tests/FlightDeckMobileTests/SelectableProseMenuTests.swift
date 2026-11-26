import UIKit
import XCTest
@testable import FlightDeckMobile

/// Where a plan's Ask and Note (and a conversation's Reply) land in a selection's edit menu:
/// right after Copy, not pages later behind Look Up, Translate and Share.
@MainActor
final class SelectableProseMenuTests: XCTestCase {
    private typealias Coordinator = SelectableProseView.Coordinator

    private let copy = UICommand(title: "Copy", action: #selector(UIResponderStandardEditActions.copy(_:)))
    private let lookUp = UIAction(title: "Look Up") { _ in }
    private let share = UIAction(title: "Share") { _ in }
    private let ask = UIAction(title: "Ask") { _ in }
    private let note = UIAction(title: "Note…") { _ in }

    private func titles(_ elements: [UIMenuElement]) -> [String] { elements.map(\.title) }

    func testTheActionsFollowTheStandardEditGroupThatHoldsCopy() {
        let edit = UIMenu(title: "edit", identifier: .standardEdit, options: .displayInline, children: [copy])
        let lookup = UIMenu(title: "lookup", options: .displayInline, children: [lookUp])
        let sharing = UIMenu(title: "share", options: .displayInline, children: [share])

        let children = Coordinator.children(suggested: [edit, lookup, sharing], adding: [ask, note])

        XCTAssertEqual(titles(children), ["edit", "Ask", "Note…", "lookup", "share"])
    }

    /// Found by its selector, so a group without the standard identifier still counts, and so
    /// does Copy on its own at the top level.
    func testCopyIsFoundByItsSelectorInAnyGroupOrOnItsOwn() {
        let group = UIMenu(title: "group", options: .displayInline, children: [copy])
        XCTAssertEqual(titles(Coordinator.children(suggested: [group, lookUp], adding: [ask])),
                       ["group", "Ask", "Look Up"])
        XCTAssertEqual(titles(Coordinator.children(suggested: [copy, lookUp, share], adding: [ask])),
                       ["Copy", "Ask", "Look Up", "Share"])
    }

    func testAMenuWithNoCopyGetsTheActionsFirst() {
        XCTAssertEqual(titles(Coordinator.children(suggested: [lookUp, share], adding: [ask, note])),
                       ["Ask", "Note…", "Look Up", "Share"])
    }
}

