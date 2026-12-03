import FleetKit
import SwiftUI
import UIKit
import XCTest
@testable import FlightDeckMobile

/// Draws the ask thread's screen in the states it has, so they can be looked at.
///
/// **Not a test, and it asserts nothing**, as `IntakeRenderHarness`: whether the answering card
/// reads as one status, whether Stop sits in the card's corner, whether the steps and the amber
/// pill hold at the largest type size, is a picture. Skipped unless
/// `DerivedData/thread-renders-ios/.render` exists (the scheme's environment is not reachable from
/// the command line; the simulator shares this Mac's file system). If that file holds an absolute
/// path, the PNGs go there, otherwise beside it.
@MainActor
final class ThreadRenderHarness: XCTestCase {
    private static let width: CGFloat = 393
    private static let screenHeight: CGFloat = 852

    private var outputDirectory: URL!
    /// The models hold their fetcher weak (the real one outlives them).
    private var fetchers: [ThreadStubFetcher] = []

    private func begin() throws {
        let marked = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("DerivedData/thread-renders-ios", isDirectory: true)
        let marker = marked.appendingPathComponent(".render")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: marker.path), "touch \(marker.path) to draw the thread screen")
        let target = (try? String(contentsOf: marker, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        outputDirectory = target.hasPrefix("/") ? URL(fileURLWithPath: target, isDirectory: true) : marked
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
    }

    // MARK: - Fixtures

    private let intake = UUID(), thread = UUID()
    private let now = Date()
    private func ago(_ s: TimeInterval) -> Date { now.addingTimeInterval(-s) }

    private func detail(stop: Bool = true) -> WireIntakeDetail {
        var d = WireIntakeDetail(
            etag: "thread", project: UUID(),
            summary: WireIntakeSummary(id: intake, title: "Drain the queue", state: "shaping", needsAttention: false,
                                       createdAt: ago(5_000)),
            intent: "Drain the queue before flipping the flag.", headCheckpoint: 3, servedAt: now)
        d.steer = true
        d.threads = true
        d.threadStop = stop ? true : nil
        return d
    }

    private func summary(_ status: String, quote: String? = "wait until the queue drains") -> WireThreadSummary {
        WireThreadSummary(id: thread, title: "Is it safe to wait only for the queue to drain?",
                          anchor: quote.map { WireThreadAnchor(checkpoint: 3, block: 4, quote: $0, section: "## 3. Rollout order") },
                          status: status, counts: WireThreadCounts(turns: 2), agentName: "Claude")
    }

    private let steps = [
        WireThreadStep(label: "Read PLAN.md", done: true),
        WireThreadStep(label: "Searched for “drain”", done: true),
        WireThreadStep(label: "Read Sources/Queue/Drain.swift", done: true),
        WireThreadStep(label: "Reading the rollout section", done: false),
    ]

    private var first: WireThreadTurn {
        WireThreadTurn(seq: 1, messageID: "m1", you: "Is it safe to wait only for the queue to drain?",
                       reply: "Not quite. A producer can enqueue **after** the pause, so the queue can look empty and then fill again.\n\nWait for each producer to confirm it has paused, then drain.",
                       decision: "Wait for each producer to confirm.", checkpoint: 3, startedAt: ago(900), endedAt: ago(840))
    }

    private func running(steps: [WireThreadStep]?, started: TimeInterval = 221) -> WireThreadTurn {
        WireThreadTurn(seq: 2, messageID: "m2", you: "And what if one producer never confirms?", checkpoint: 3,
                       startedAt: ago(started), steps: steps)
    }

    private var stopped: WireThreadTurn {
        WireThreadTurn(seq: 2, messageID: "m2", you: "And what if one producer never confirms?", checkpoint: 3,
                       startedAt: ago(300), endedAt: ago(68), steps: Array(steps.prefix(3)), stopped: true)
    }

    private var answered: WireThreadTurn {
        WireThreadTurn(seq: 2, messageID: "m2", you: "And what if one producer never confirms?",
                       reply: "Then the drain waits forever. Give each producer a deadline (the plan's five minutes) and **fail the flip** if any has not confirmed by then.",
                       checkpoint: 3, startedAt: ago(300), endedAt: ago(60))
    }

    // MARK: - Renders

    func testDrawThreadStates() throws {
        try begin()
        let cases: [(String, WireThreadSummary, [WireThreadTurn], Bool, Date?)] = [
            ("answering", summary("answering"), [first, running(steps: steps)], true, nil),
            ("answering-no-steps", summary("answering"), [first, running(steps: nil)], true, nil),
            ("answering-old-mac", summary("answering"), [first, running(steps: steps)], false, nil),
            ("answering-first", summary("answering"), [WireThreadTurn(seq: 1, messageID: "m1", you: "Is it safe to wait only for the queue to drain?",
                                                                        checkpoint: 3, startedAt: ago(40), steps: Array(steps.prefix(2)))], true, nil),
            ("silent", summary("answering"), [first, running(steps: steps, started: 520)], true, ago(150)),
            ("stopped", summary("open"), [first, stopped], true, nil),
            ("answered", summary("open"), [first, answered], true, nil),
            ("whole-plan", summary("open", quote: nil), [first, answered], true, nil),
        ]
        for (name, thread, turns, stop, quietSince) in cases {
            for style in [UIUserInterfaceStyle.light, .dark] {
                try draw(thread, turns, stop: stop, quietSince: quietSince, style: style, size: nil,
                         to: "thread-\(name)-\(Self.styleName(style)).png")
            }
        }
        try draw(summary("answering"), [first, running(steps: steps)], stop: true, quietSince: nil, style: .light,
                 size: .accessibility3, to: "thread-answering-ax3.png", height: 1800)
    }

    /// Stop pressed, the Mac not yet reporting the turn over.
    func testDrawStopping() throws {
        try begin()
        for style in [UIUserInterfaceStyle.light, .dark] {
            try draw(summary("answering"), [first, running(steps: steps)], stop: true, quietSince: nil, stopping: 2,
                     style: style, size: nil, to: "thread-stopping-\(Self.styleName(style)).png")
        }
    }

    // MARK: - Drawing

    private func draw(_ summary: WireThreadSummary, _ turns: [WireThreadTurn], stop: Bool, quietSince: Date?, stopping: Int? = nil,
                      style: UIUserInterfaceStyle, size: DynamicTypeSize?, to name: String, height: CGFloat = screenHeight) throws {
        let fetcher = ThreadStubFetcher(detail: detail(stop: stop), page: WireThreadPage(thread: summary, turns: turns))
        fetchers.append(fetcher)
        let flightControl = FlightControlModel(fetcher: fetcher)
        flightControl.detailModel(for: intake).refresh()
        // A Mac last heard from at `quietSince`: each page the screen applies is stamped then.
        let model = quietSince.map { at in ThreadPageModel(now: { at }) } ?? ThreadPageModel()
        let view = NavigationStack {
            ThreadScreen(intake: intake, threadID: thread, flightControl: flightControl, model: model, stoppingTurn: stopping)
        }
        try write(screenImage(of: view, style: style, size: size, height: height), to: name)
    }

    private func screenImage(of view: some View, style: UIUserInterfaceStyle, size: DynamicTypeSize?, height: CGFloat) -> UIImage {
        let frame = CGRect(x: 0, y: 0, width: Self.width, height: height)
        let controller = UIHostingController(rootView: AnyView(view.environment(\.dynamicTypeSize, size ?? .large)))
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

    private func write(_ image: UIImage, to name: String) throws {
        let url = outputDirectory.appendingPathComponent(name)
        try XCTUnwrap(image.pngData()).write(to: url)
        let cg = try XCTUnwrap(image.cgImage)
        print("RENDERED \(url.path) \(cg.width)×\(cg.height)px")
    }

    private static func styleName(_ style: UIUserInterfaceStyle) -> String { style == .dark ? "dark" : "light" }
}

/// Serves one detail and one thread page, synchronously, so the screen has content by its first layout.
@MainActor
private final class ThreadStubFetcher: IntakeFetching, ThreadFetching {
    let detail: WireIntakeDetail
    let page: WireThreadPage
    init(detail: WireIntakeDetail, page: WireThreadPage) { self.detail = detail; self.page = page }

    func intakeDetail(_ id: UUID, ifNot: String?, then: @escaping (Result<WireIntakeDetail?, FleetRequestError>) -> Void) {
        then(.success(ifNot == detail.etag ? nil : detail))
    }
    func intakePlan(_ id: UUID, checkpoint: Int?, changes: Bool, then: @escaping (Result<WireIntakePlan, FleetRequestError>) -> Void) {
        then(.failure(.disconnected))
    }
    func intakeThread(_ id: UUID, threadID: UUID, since: Int?, then: @escaping (Result<WireThreadPage, FleetRequestError>) -> Void) {
        then(.success(page))
    }
}
