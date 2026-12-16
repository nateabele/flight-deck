import AppKit
import Combine
import XCTest
@testable import FlightDeck

/// View ▸ Hide Plan. That SwiftUI's menu survives it is `scripts/test-menu-bar.sh`'s.
@MainActor
final class StageMenuTests: XCTestCase {
    private let tabs = CurrentValueSubject<Set<UUID>, Never>([])
    private let tab = UUID()
    private var selected: UUID?

    private func controller(_ stages: GuideStages) -> StageMenuController {
        StageMenuController(stages: stages, tabs: tabs.eraseToAnyPublisher()) { [weak self] in self?.selected }
    }

    private func viewMenu() -> (main: NSMenu, view: NSMenu) {
        let main = NSMenu(), view = NSMenu(title: "View"), inspector = NSMenu(title: InspectorMenuShell.title)
        for (title, submenu) in [("Show Sidebar", nil), ("Inspector", inspector), ("Bigger", nil)] as [(String, NSMenu?)] {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = submenu
            view.addItem(item)
        }
        let item = NSMenuItem(title: "View", action: nil, keyEquivalent: "")
        item.submenu = view
        main.addItem(item)
        return (main, view)
    }

    func testAPersonWhoWritesCodeHasTheMenuTheyAlwaysHad() {
        let controller = controller(GuideStages(defaults: nil)), (main, view) = viewMenu()
        controller.install(in: main)
        XCTAssertEqual(view.items.map(\.title), ["Show Sidebar", "Inspector", "Bigger"])
        tabs.value = [tab]
        XCTAssertEqual(view.items.map(\.title), ["Show Sidebar", "Inspector", "Hide Plan", "Use Plan with Keyboard", "Bigger"])
        tabs.value = []
        XCTAssertEqual(view.items.map(\.title), ["Show Sidebar", "Inspector", "Bigger"])
    }

    func testItHidesAndShowsTheStageOfTheTabOnScreen() {
        let stages = GuideStages(defaults: nil), controller = controller(stages)
        tabs.value = [tab]
        let toggle = controller.items[0], keyboard = controller.items[1]
        XCTAssertFalse(controller.validateMenuItem(toggle), "no tab is on screen")
        selected = UUID()
        XCTAssertFalse(controller.validateMenuItem(toggle), "a tab without a stage")
        selected = tab
        XCTAssertTrue(controller.validateMenuItem(toggle))
        XCTAssertTrue(controller.validateMenuItem(keyboard))
        controller.toggleStage()
        XCTAssertFalse(stages.isShown)
        XCTAssertTrue(controller.validateMenuItem(toggle))
        XCTAssertEqual(toggle.title, "Show Plan")
        XCTAssertFalse(controller.validateMenuItem(keyboard), "there is nothing to put it in")
    }
}
