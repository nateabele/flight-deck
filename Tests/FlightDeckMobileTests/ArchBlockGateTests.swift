import FleetKit
import SwiftUI
import UIKit
import XCTest
@testable import FlightDeckMobile

/// The plan reader's architecture blocks (plan architecture view, spec §4), and the gate in front
/// of them: a Mac whose detail does not say `arch == true` gets the fence as the plain code block
/// it always was. Also the phone's resolution of the viewer's green and red.
final class ArchBlockGateTests: XCTestCase {
    private let block = "```fd-arch\n* packages/server\n  + src/a.mts\n```"

    private func detail(arch: Bool?) -> WireIntakeDetail {
        WireIntakeDetail(etag: "e", project: UUID(),
                         summary: WireIntakeSummary(id: UUID(), title: "T", state: "shaping", needsAttention: false,
                                                    createdAt: Date()),
                         intent: "i", servedAt: Date(), arch: arch)
    }

    func testTheGateIsTheDetailsFlagAndNothingElse() {
        XCTAssertTrue(PlanReaderStyle.archAllowed(detail: detail(arch: true)))
        XCTAssertFalse(PlanReaderStyle.archAllowed(detail: detail(arch: false)))
        XCTAssertFalse(PlanReaderStyle.archAllowed(detail: detail(arch: nil)))
        XCTAssertFalse(PlanReaderStyle.archAllowed(detail: nil))
    }

    func testWithoutTheGateTheFenceIsPlainCodeAsBefore() {
        let segments = PlanReaderStyle.segments(of: block, arch: false)
        XCTAssertEqual(segments, [.code(language: "fd-arch", "* packages/server\n  + src/a.mts")])
        XCTAssertEqual(segments, PlanReaderStyle.segments(of: block), "the old entry point is the closed gate")
        XCTAssertEqual(PlanReaderStyle.segments(of: block, visuals: true), segments, "the visuals gate does not open it")
    }

    func testWithTheGateTheFenceIsAnArchSegmentWithItsBody() {
        XCTAssertEqual(PlanReaderStyle.segments(of: block, arch: true), [.arch(body: "* packages/server\n  + src/a.mts")])
    }

    func testProseAroundABlockIsKeptAndAPlainFenceStaysCode() {
        let text = "Before.\n\n\(block)\n\n```swift\nlet x = 1\n```\n\nAfter."
        let segments = PlanReaderStyle.segments(of: text, arch: true)
        XCTAssertEqual(segments.count, 4)
        XCTAssertEqual(segments[1], .arch(body: "* packages/server\n  + src/a.mts"))
        XCTAssertEqual(segments[2], .code(language: "swift", "let x = 1"))
    }

    func testAnArchSegmentIsNotSelectableProse() {
        XCTAssertFalse(TimelineSegment.arch(body: "b").isSelectable)
        XCTAssertEqual(TimelineSegment.arch(body: "b").text, "b")
    }

    /// The phone's dynamic green and red follow the system colour in each interface style, softened.
    func testAddedAndRemovedAreTheSystemColoursAtNinetyPercentInLightAndDark() {
        for style in [UIUserInterfaceStyle.light, .dark] {
            let traits = UITraitCollection(userInterfaceStyle: style)
            for (palette, base, system) in [(ArchPalette.added, UIColor.systemGreen, ArchPalette.System.green),
                                            (ArchPalette.removed, UIColor.systemRed, .red)] {
                var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
                base.resolvedColor(with: traits).getHue(&h, saturation: &s, brightness: &b, alpha: &a)
                var gh: CGFloat = 0, gs: CGFloat = 0, gb: CGFloat = 0, ga: CGFloat = 0
                UIColor(palette).resolvedColor(with: traits).getHue(&gh, saturation: &gs, brightness: &gb, alpha: &ga)
                XCTAssertEqual(gh, h, accuracy: 0.003, "hue \(style.rawValue)")
                XCTAssertEqual(gs, s * 0.9, accuracy: 0.004, "saturation \(style.rawValue)")
                XCTAssertEqual(gb, b * 0.9, accuracy: 0.004, "brightness \(style.rawValue)")
                let soft = ArchPalette.softened(system, dark: style == .dark)
                XCTAssertEqual(soft.brightness, Double(b) * 0.9, accuracy: 0.004)
            }
        }
    }

    // MARK: - The card follows a refreshed plan (review M1)

    private final class Box: ObservableObject {
        @Published var body: String
        @Published var tasks: [String: [String]]
        init(_ body: String, _ tasks: [String: [String]] = [:]) { self.body = body; self.tasks = tasks }
    }

    private struct Host: View {
        @ObservedObject var box: Box
        var body: some View { ArchBlockCard(body: box.body, archTasks: box.tasks).frame(width: 360).padding(8) }
    }

    @MainActor private func picture(_ controller: UIHostingController<Host>, in window: UIWindow) -> Data {
        controller.view.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 376, height: 700))
        return renderer.pngData { _ in controller.view.drawHierarchy(in: CGRect(x: 0, y: 0, width: 376, height: 700), afterScreenUpdates: true) }
    }

    /// The reader keeps the card while the plan refreshes under it: a new body and new chips must show.
    @MainActor func testTheCardShowsARefreshedBodyAndChips() {
        let one = "* packages/a\n  + src/a.mts\n    + func first()"
        let two = "* packages/b\n  - src/b.mts\n    - func second()"
        let box = Box(one)
        let controller = UIHostingController(rootView: Host(box: box))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 376, height: 700))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        let first = picture(controller, in: window)
        box.body = two
        let changed = picture(controller, in: window)
        XCTAssertNotEqual(first, changed, "the new tree is drawn")

        let fresh = Box(two)
        let freshController = UIHostingController(rootView: Host(box: fresh))
        window.rootViewController = freshController
        XCTAssertEqual(picture(freshController, in: window), changed, "and it is the tree a new card would draw")

        window.rootViewController = controller
        box.tasks = ["packages/b/src/b.mts": ["T-9"]]
        let chipped = picture(controller, in: window)
        XCTAssertNotEqual(chipped, changed, "new chips show")
    }

    // MARK: - Increase Contrast (review L7)

    func testTheHighContrastVariantsAreSoftenedToo() {
        for style in [UIUserInterfaceStyle.light, .dark] {
            let traits = UITraitCollection(traitsFrom: [UITraitCollection(userInterfaceStyle: style),
                                                        UITraitCollection(accessibilityContrast: .high)])
            for (palette, base) in [(ArchPalette.added, UIColor.systemGreen), (ArchPalette.removed, UIColor.systemRed)] {
                var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
                base.resolvedColor(with: traits).getHue(&h, saturation: &s, brightness: &b, alpha: &a)
                var gh: CGFloat = 0, gs: CGFloat = 0, gb: CGFloat = 0, ga: CGFloat = 0
                UIColor(palette).resolvedColor(with: traits).getHue(&gh, saturation: &gs, brightness: &gb, alpha: &ga)
                XCTAssertEqual(gs, s * 0.9, accuracy: 0.004, "saturation, high contrast \(style.rawValue)")
                XCTAssertEqual(gb, b * 0.9, accuracy: 0.004, "brightness, high contrast \(style.rawValue)")
            }
        }
        let normal = UIColor.systemGreen.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
        let high = UIColor.systemGreen.resolvedColor(with: UITraitCollection(traitsFrom: [UITraitCollection(userInterfaceStyle: .light),
                                                                                       UITraitCollection(accessibilityContrast: .high)]))
        XCTAssertNotEqual(normal, high, "the system has a high-contrast green to keep")
    }
}
