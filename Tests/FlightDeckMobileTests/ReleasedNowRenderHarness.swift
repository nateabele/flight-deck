import FleetKit
import SwiftUI
import UIKit
import XCTest
@testable import FlightDeckMobile

/// Draws a released intake's screen on the Now, Map and List tabs, on a 66-task plan with an agent
/// asking you and an external gate holding 61 tasks, so they can be looked at.
///
/// **Not a test, and it asserts nothing** (see `IntakeRenderHarness`: layout is not reachable by an
/// assertion). Skipped unless `RENDER_NOW` is set to an absolute output directory; an app-hosted
/// suite takes its environment from the scheme (`docs/MOBILE-UI.md`, "An offscreen render").
@MainActor
final class ReleasedNowRenderHarness: XCTestCase {
    private static let width: CGFloat = 393
    private var fetchers: [ReleasedRenderFetcher] = []

    func testDrawReleasedTabs() throws {
        let value = ProcessInfo.processInfo.environment["RENDER_NOW"]
        try XCTSkipUnless(value != nil, "set RENDER_NOW to draw the released tabs")
        let directory = URL(fileURLWithPath: value!, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for style in [UIUserInterfaceStyle.light, .dark] {
            let name = style == .dark ? "dark" : "light"
            let cases: [(String, ReleasedTab, Bool, DynamicTypeSize?, CGFloat)] = [
                ("now", .now, false, nil, 852),
                ("now-expanded", .now, true, nil, 2600),
                ("map", .map, false, nil, 852),
                ("list", .list, false, nil, 852),
                ("now-ax3", .now, false, .accessibility3, 1700),
            ]
            for (label, tab, expanded, size, height) in cases {
                let image = screen(tab: tab, expanded: expanded, style: style, size: size, height: height)
                let url = directory.appendingPathComponent("\(label)-\(name).png")
                try XCTUnwrap(image.pngData()).write(to: url)
                print("RENDERED \(url.path)")
            }
        }
    }

    private func screen(tab: ReleasedTab, expanded: Bool, style: UIUserInterfaceStyle, size: DynamicTypeSize?,
                        height: CGFloat) -> UIImage {
        let review = ReleasedFixtures.security()
        let id = UUID()
        var detail = WireIntakeDetail(
            etag: "now", project: UUID(),
            summary: WireIntakeSummary(id: id, title: "Harden the sync client", state: "released", needsAttention: false,
                                       preset: "fullPlan", now: "Review", releasedTaskCount: 66,
                                       createdAt: Date().addingTimeInterval(-86_400), execution: "waiting",
                                       releasedTasksDone: 3, waitingOn: "Security S1"),
            intent: "Harden it.", servedAt: Date())
        detail.review = true
        detail.blockerReply = true
        let fetcher = ReleasedRenderFetcher(detail: detail, review: review)
        fetchers.append(fetcher)
        let fleet = FleetModel(store: InMemoryPairedMacStore())
        let model = IntakeDetailModel(id: id, fetcher: fetcher)
        model.refresh()
        let reviewModel = fleet.flightControl.reviewModel(for: id)
        reviewModel.load(review)
        reviewModel.releasedTab = tab
        if expanded { reviewModel.nowExpanded = ["waiting", "done"] }
        let view = NavigationStack { IntakeScreen(id: id, model: model, fleet: fleet) }
            .environment(\.dynamicTypeSize, size ?? .large)

        let frame = CGRect(x: 0, y: 0, width: Self.width, height: height)
        let controller = UIHostingController(rootView: AnyView(view))
        controller.overrideUserInterfaceStyle = style
        controller.view.backgroundColor = .systemBackground
        controller.view.frame = frame
        let window = UIWindow(frame: frame)
        window.rootViewController = controller
        window.overrideUserInterfaceStyle = style
        window.isHidden = false
        window.layoutIfNeeded()
        let until = Date().addingTimeInterval(0.8)
        while Date() < until {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            window.layoutIfNeeded()
        }
        defer { window.isHidden = true }
        return UIGraphicsImageRenderer(size: frame.size).image { _ in
            controller.view.drawHierarchy(in: controller.view.bounds, afterScreenUpdates: true)
        }
    }
}

@MainActor
private final class ReleasedRenderFetcher: IntakeFetching, ReviewFetching {
    let detail: WireIntakeDetail
    let review: WireReleaseReview
    init(detail: WireIntakeDetail, review: WireReleaseReview) { self.detail = detail; self.review = review }

    func intakeDetail(_ id: UUID, ifNot: String?, then: @escaping (Result<WireIntakeDetail?, FleetRequestError>) -> Void) {
        then(.success(ifNot == detail.etag ? nil : detail))
    }
    func intakePlan(_ id: UUID, checkpoint: Int?, changes: Bool, then: @escaping (Result<WireIntakePlan, FleetRequestError>) -> Void) {
        then(.failure(.disconnected))
    }
    func intakeReview(_ id: UUID, then: @escaping (Result<WireReleaseReview, FleetRequestError>) -> Void) {
        then(.success(review))
    }
}
