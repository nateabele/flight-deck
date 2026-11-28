import SwiftUI
import UIKit
import XCTest
@testable import FlightDeckMobile

/// The phone's architecture card stays as wide as the column it is given. A module five tasks cite
/// carried its chips in one row that could not shrink, about 540 pt of them, so on a phone held
/// upright the whole card was laid out past the screen's edge. There it drew nothing, and its
/// height (thousands of points for a large plan) was a blank band in the reader. Landscape was
/// wide enough to hide it.
@MainActor
final class ArchCardWidthTests: XCTestCase {
    /// An iPhone 17 Pro held upright, less the reader's margins.
    private let column: CGFloat = 349

    private let block = """
    * server
      * test/quarry_server_web/channels/history_channel_test.exs
        * func setup
    """

    func testAModuleManyTasksCiteFitsAPhoneHeldUpright() {
        let key = "server/test/quarry_server_web/channels/history_channel_test.exs"
        let card = ArchBlockCard(body: block, archTasks: [
            key: ["Negotiate his…", "Prove the dir…", "Commit checke…", "Verify timeli…", "Run the cross…"],
        ])
        let width = size(of: card, width: column).width
        XCTAssertLessThanOrEqual(width, column + 0.5, "the chips wrap under the name rather than widening the card")
    }

    func testTheCardIsTallerWhenItsChipsWrap() {
        let key = "server/test/quarry_server_web/channels/history_channel_test.exs"
        let few = size(of: ArchBlockCard(body: block, archTasks: [key: ["Negotiate his…"]]), width: column).height
        let many = size(of: ArchBlockCard(body: block, archTasks: [
            key: ["Negotiate his…", "Prove the dir…", "Commit checke…", "Verify timeli…", "Run the cross…"],
        ]), width: column).height
        XCTAssertGreaterThan(many, few, "five chips take a second line")
    }

    private func size(of view: some View, width: CGFloat) -> CGSize {
        let controller = UIHostingController(rootView: view)
        controller.safeAreaRegions = []
        controller.view.frame = CGRect(x: 0, y: 0, width: width, height: 2000)
        let window = UIWindow(frame: controller.view.frame)
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        window.layoutIfNeeded()
        defer { window.isHidden = true }
        return controller.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
    }
}
