import FleetKit
import SwiftUI
import UIKit
import XCTest
@testable import FlightDeckMobile

/// Draws a released intake's screen on the Now, Map and List tabs, on a 66-task plan with an agent
/// asking you and an external gate holding 61 tasks, so they can be looked at. `testDrawLandings`
/// draws the Sessions list's rows, the intake's screen and the banner while a branch lands.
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

    func testDrawLandings() throws {
        let value = ProcessInfo.processInfo.environment["RENDER_NOW"]
        try XCTSkipUnless(value != nil, "set RENDER_NOW to draw the landings")
        let directory = URL(fileURLWithPath: value!, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        func write(_ image: UIImage, _ name: String) throws {
            let url = directory.appendingPathComponent("\(name).png")
            try XCTUnwrap(image.pngData()).write(to: url)
            print("RENDERED \(url.path)")
        }
        for style in [UIUserInterfaceStyle.light, .dark] {
            let name = style == .dark ? "dark" : "light"
            // A model per image: one with no Mac to reach gives up after a few seconds, and its screens fade. No
            // image over 2,700 points: a taller one came back blank.
            for (label, size, height) in [("", .large, 1000), ("-xxxl", .xxxLarge, 1500), ("-ax3", .accessibility3, 2700),
                                          ("-ax5", .accessibility5, 2700)] as [(String, DynamicTypeSize, CGFloat)] {
                try write(image(of: FleetListScreen(model: Landings.model()), style: style, size: size, height: height), "landing-rows\(label)-\(name)")
            }
            for (label, intake) in [("going", Landings.going), ("stopped", Landings.stopped), ("none", Landings.none),
                                    ("partial", Landings.partial), ("unsaid", Landings.unsaid)] {
                try write(landingScreen(intake, fleet: Landings.model(), style: style, size: .large, height: 852), "landing-screen-\(label)-\(name)")
            }
            for (label, intake) in [("stopped", Landings.stopped), ("unsaid", Landings.unsaid)] {
                try write(landingScreen(intake, fleet: Landings.model(), style: style, size: .accessibility3, height: 1500),
                          "landing-screen-\(label)-ax3-\(name)")
            }
            let banner = try XCTUnwrap(BannerPolicy.banners(
                previous: [Landings.stopped: Landings.summary(Landings.stopped, "History", "landing", needsYou: false)],
                next: [Landings.summary(Landings.stopped, "History", "landing", needsYou: true)],
                swarms: Landings.model().fleet.projects.flatMap { $0.swarms ?? [] }, project: "Project A", onScreen: nil).first)
            try write(image(of: AttentionBanner(banner: banner, onOpen: {}, onDismiss: {}), style: style, size: .large, height: 140),
                      "landing-banner-\(name)")
        }
    }

    private func landingScreen(_ id: UUID, fleet: FleetModel, style: UIUserInterfaceStyle, size: DynamicTypeSize, height: CGFloat) -> UIImage {
        let summary = fleet.fleet.projects.flatMap { $0.intakes ?? [] }.first { $0.id == id }!
        typealias F = ReleasedFixtures
        // A stopped landing's other tasks go on; a last wave's are all closed.
        let review = F.review([F.task("a", "done", title: "Move the store"), F.task("b", "done", title: "Wire the cache"),
                               F.task("c", "inProgress", wave: 1, title: "Show the history", holder: "QuietChapel"),
                               F.task("d", "ready", wave: 1, title: "Search the history"),
                               F.task("e", "blocked", wave: 2, after: ["c"], title: "Document it")], state: summary.state)
        var detail = WireIntakeDetail(etag: "l", project: UUID(), summary: summary, intent: "Show it.", servedAt: Date())
        detail.review = true
        let fetcher = ReleasedRenderFetcher(detail: detail, review: review)
        fetchers.append(fetcher)
        let model = IntakeDetailModel(id: id, fetcher: fetcher)
        model.refresh()
        fleet.flightControl.reviewModel(for: id).load(review)
        return image(of: NavigationStack { IntakeScreen(id: id, model: model, fleet: fleet) }, style: style, size: size, height: height)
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
        return image(of: NavigationStack { IntakeScreen(id: id, model: model, fleet: fleet) }, style: style,
                     size: size ?? .large, height: height)
    }

    private func image(of content: some View, style: UIUserInterfaceStyle, size: DynamicTypeSize, height: CGFloat) -> UIImage {
        let view = content.environment(\.dynamicTypeSize, size)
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

/// A project whose intakes land, or do not, in each way the phone draws.
@MainActor
private enum Landings {
    static let going = UUID(), stopped = UUID(), partial = UUID(), blocked = UUID(), newer = UUID(), none = UUID()
    /// Its landing stopped, and no swarm says why.
    static let unsaid = UUID()

    static func summary(_ id: UUID, _ title: String, _ execution: String, needsYou: Bool? = nil, attention: Bool? = nil,
                        state: String = "released") -> WireIntakeSummary {
        WireIntakeSummary(id: id, title: title, state: state, needsAttention: attention ?? (needsYou == true), preset: "fullPlan",
                          now: "Review", releasedTaskCount: 5, createdAt: Date(), execution: execution, releasedTasksDone: 2,
                          landingNeedsYou: needsYou)
    }

    private static func swarm(_ intake: UUID, lane: String?, _ line: String? = nil, needsYou: Bool = false, ago: TimeInterval = 252) -> WireSwarm {
        WireSwarm(state: "running", summary: "swarm 2/3", banner: nil, agents: [], meters: [], waiting: 0, etaMinutes: 40,
                  id: UUID(), intake: intake, lane: lane,
                  landing: line.map { WireLanding(stage: "s", line: $0, wave: 2, since: Date().addingTimeInterval(-ago), needsYou: needsYou) })
    }

    /// Restored from a cache, as at launch: no Mac answers here.
    static func model() -> FleetModel {
        let halted = "Landing stopped: main changed the same files 3 times"
        var project = WireProject(
            id: UUID(), name: "Project A", path: "/p/a", sessions: [],
            intakes: [summary(going, "Search across sessions", "landing", needsYou: false),
                      summary(stopped, "History", "landing", needsYou: true),
                      summary(partial, "Settings import", "landing", needsYou: true, state: "partiallyReleased"),
                      summary(unsaid, "Offline drafts", "landing", needsYou: true),
                      summary(blocked, "Voice notes", "blocked", attention: true),
                      summary(newer, "From a newer Mac", "someFutureStatus"),
                      summary(none, "A Mac that sends no landing", "executing")],
            swarms: [swarm(going, lane: "fc/search-across-sessions-5e6f7a8b", "Landing wave 2 · running tests"),
                     swarm(stopped, lane: "fc/history-1a2b3c4d", halted, needsYou: true, ago: 4_980),
                     swarm(partial, lane: "fc/settings-import-9c0d1e2f", halted, needsYou: true, ago: 4_980),
                     swarm(blocked, lane: "fc/voice-notes-3a4b5c6d", "Landing waits for CopperDuck to commit Router.swift"),
                     swarm(newer, lane: "main"), swarm(none, lane: nil)])
        // Rows of one rank sort newest first: keep them in the order above.
        for i in project.intakes!.indices { project.intakes![i].createdAt = Date().addingTimeInterval(Double(-i)) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("landing-renders")
        try? FileManager.default.removeItem(at: directory)
        let cache = PhoneCache(directory: directory)
        let mac = PairedMac(key: .mint(), macName: "MacBook Pro", serviceName: "landing-renders", endpoints: [])
        cache.save(CachedFleet(mac: mac.serviceName, epoch: "harness", seq: 1, fleet: FleetSnapshot(projects: [project]), savedAt: Date()))
        let store = InMemoryPairedMacStore()
        store.save(mac)
        return FleetModel(store: store, cache: cache)
    }
}
