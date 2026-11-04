import FleetKit
import SwiftUI
import UIKit
import WebKit
import XCTest
@testable import FlightDeckMobile

/// A plan with eight live visuals, scrolled end to end in a real window (wave 2 stream B): the pool
/// keeps at most its limit of web views mounted the whole way, and the scroll is timed per step.
///
/// `testMeasureMountTimeAndMemoryPerView` is the measurement behind `VisualLivePool.defaultLimit`
/// (report B). It is skipped unless `RENDER_INTAKE` names a host folder, because its memory half
/// is read from outside the simulator: each step writes the web content process ids it holds to
/// `<folder>/visual-measure-<n>.txt` and holds them for a while, so `ps` on the Mac can read them.
@MainActor
final class VisualLiveScrollTests: XCTestCase {
    private var dir: URL!
    private var fetchers: [EightFetcher] = []

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("VisualScroll-\(UUID())", isDirectory: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }

    private static func diagram(_ i: Int) -> String {
        i.isMultiple(of: 2)
            ? "sequenceDiagram\n  participant A as Phone \(i)\n  participant B as Mac\n  A->>B: hello \(i)\n  B-->>A: key \(i)\n  A->>B: ok"
            : "flowchart LR\n  A[Step \(i)] --> B{Check}\n  B -- yes --> C[Ship]\n  B -- no --> A"
    }

    private static func comp(_ i: Int) -> String {
        """
        <html><head><meta name="viewport" content="width=device-width"><style>body{font:16px -apple-system;margin:0;padding:24px;background:#f4f6fb}
        button{font:inherit;padding:10px 18px;border-radius:10px;border:0;background:#2b6de8;color:#fff}</style></head>
        <body><h2>Comp \(i)</h2><p id="t">idle</p><button onclick="document.getElementById('t').textContent='tapped'">Continue</button>
        <script>document.getElementById('t').textContent = 'ready ' + location.hash;</script></body></html>
        """
    }

    /// Eight visuals: four diagrams and four comps, alternating, with prose between them.
    private func plan() -> (markdown: String, refs: [WireVisualRef], files: [String: Data]) {
        var md = "## Eight visuals\n\n"
        var refs: [WireVisualRef] = []
        var files: [String: Data] = [:]
        for i in 0..<8 {
            let id = "v\(i)"
            let isDiagram = i.isMultiple(of: 2)
            let path = isDiagram ? "diagram.mmd" : "export/index.html"
            let data = Data((isDiagram ? Self.diagram(i) : Self.comp(i)).utf8)
            files["\(id)/\(path)"] = data
            refs.append(WireVisualRef(id: id, revision: 1, kinds: [isDiagram ? "sequence" : "comp"], states: ["default"],
                                      sizes: ["phone"], aspect: 1.6,
                                      files: [WireVisualFile(path: path, size: Int64(data.count), sha256: VisualCache.sha256Hex(data))]))
            md += "Paragraph \(i) about the plan, long enough to take a few lines on a phone so the cards are spaced as in a real plan.\n\n"
            md += "```fd-visual id=\(id)\nVisual \(i)\n```\n\n"
        }
        return (md, refs, files)
    }

    func testScrollingAPlanWithEightVisualsKeepsAtMostTheLimitLive() throws {
        let (markdown, refs, files) = plan()
        let fetcher = EightFetcher(files: files)
        fetchers.append(fetcher)
        let loader = VisualLoader(fetcher: fetcher, cache: VisualCache(directory: dir, budget: 50_000_000))
        let pool = VisualLivePool(limit: VisualLivePool.defaultLimit)
        let segments = PlanReaderStyle.segments(of: markdown, visuals: true)
        let intake = UUID()
        let root = ScrollView {
            LazyVStack(alignment: .leading, spacing: PlanReaderStyle.blockSpacing) {
                ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                    PlanSegmentView(segment: segment, intake: intake, visuals: refs)
                }
            }
            .padding(16)
        }
        .environment(\.visualLoader, loader)
        .environment(\.visualLivePool, pool)
        let controller = UIHostingController(rootView: root)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        spin(window, 3)
        let scroll = try XCTUnwrap(scrollView(in: controller.view))
        XCTAssertGreaterThan(scroll.contentSize.height, 852 * 3, "eight cards make a plan several screens long")
        var maxLive = pool.liveCount
        var steps: [Double] = []
        var offset: CGFloat = 0
        let bottom = scroll.contentSize.height - scroll.bounds.height
        while offset < bottom {
            offset = min(bottom, offset + 40)
            let start = CACurrentMediaTime()
            scroll.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
            window.layoutIfNeeded()
            steps.append((CACurrentMediaTime() - start) * 1000)
            spin(window, 0.03)
            maxLive = max(maxLive, pool.liveCount)
            XCTAssertLessThanOrEqual(pool.liveCount, VisualLivePool.defaultLimit)
        }
        spin(window, 2)
        maxLive = max(maxLive, pool.liveCount)
        let webViews = count(WKWebView.self, in: controller.view)
        XCTAssertLessThanOrEqual(webViews, VisualLivePool.defaultLimit, "off-screen cards gave their views back")
        XCTAssertGreaterThan(webViews, 0, "the cards on screen at the bottom are live")
        XCTAssertGreaterThan(fetcher.parts.count, 0)
        XCTAssertFalse(fetcher.parts.contains { $0.contains("snapshot") }, "no card asked for a picture")
        let sorted = steps.sorted()
        print("VISUAL-SCROLL steps=\(steps.count) maxLive=\(maxLive) webViewsAtBottom=\(webViews) "
              + String(format: "layoutMs p50=%.2f p95=%.2f max=%.2f", sorted[sorted.count / 2],
                       sorted[Int(Double(sorted.count) * 0.95)], sorted.last ?? 0))
    }

    func testMeasureMountTimeAndMemoryPerView() async throws {
        let value = ProcessInfo.processInfo.environment["RENDER_INTAKE"]
        try XCTSkipUnless(value?.hasPrefix("/") == true, "set RENDER_INTAKE to a host folder to measure")
        let out = URL(fileURLWithPath: value!, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let compiled = await VisualWebConfig.compileRules()
        let rules = try XCTUnwrap(compiled)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        var held: [(WKWebView, VisualWebView.Coordinator)] = []
        var lines: [String] = ["baseline footprintMB=\(String(format: "%.1f", footprintMB()))"]
        try lines.joined(separator: "\n").write(to: out.appendingPathComponent("visual-measure-0.txt"), atomically: true, encoding: .utf8)
        try await Task.sleep(for: .seconds(4))
        for i in 0..<6 {
            let isDiagram = i.isMultiple(of: 2)
            let path = isDiagram ? "diagram.mmd" : "export/index.html"
            let data = Data((isDiagram ? Self.diagram(i) : Self.comp(i)).utf8)
            let cache = VisualCache(directory: dir.appendingPathComponent("m\(i)"), budget: 1_000_000)
            let file = WireVisualFile(path: path, size: Int64(data.count), sha256: VisualCache.sha256Hex(data))
            XCTAssertTrue(cache.store(data, for: VisualKey(visualID: "v\(i)", revision: 1, path: path), sha256: file.sha256))
            let ref = WireVisualRef(id: "v\(i)", revision: 1, files: [file])
            let coordinator = VisualWebView.Coordinator()
            let start = CACurrentMediaTime()
            let web = VisualWebView.make(handler: VisualSchemeHandler(cache: cache, visualID: "v\(i)", revision: 1, files: [file]),
                                         rules: rules, interactive: false, coordinator: coordinator)
            web.frame = CGRect(x: 0, y: CGFloat(i) * 140, width: 390, height: 244)
            host.view.addSubview(web)
            web.load(URLRequest(url: try XCTUnwrap(VisualLiveEntry.url(for: ref, state: nil, size: "phone"))))
            var loadedAt: Double?
            let until = Date().addingTimeInterval(20)
            var drawn = false
            while Date() < until {
                if loadedAt == nil, coordinator.finished { loadedAt = CACurrentMediaTime() }
                if isDiagram {
                    if let fd = try? await web.evaluateJavaScript("document.body ? (document.body.dataset.fd || '') : ''") as? String,
                       fd == "rendered" { drawn = true; break }
                } else if coordinator.finished { drawn = true; break }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(drawn, "view \(i) drew")
            let total = (CACurrentMediaTime() - start) * 1000
            let pid = (web.value(forKey: "_webProcessIdentifier") as? NSNumber)?.intValue ?? -1
            held.append((web, coordinator))
            lines.append("view=\(i + 1) kind=\(isDiagram ? "diagram" : "comp") mountMs=\(String(format: "%.0f", total)) "
                         + "loadMs=\(String(format: "%.0f", ((loadedAt ?? start) - start) * 1000)) pid=\(pid) "
                         + "footprintMB=\(String(format: "%.1f", footprintMB()))")
            try lines.joined(separator: "\n").write(to: out.appendingPathComponent("visual-measure-\(i + 1).txt"), atomically: true, encoding: .utf8)
            try await Task.sleep(for: .seconds(4))
        }
        print("VISUAL-MEASURE\n" + lines.joined(separator: "\n"))
        for (web, _) in held { web.removeFromSuperview() }
    }

    // MARK: - Helpers

    private func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
    }

    private func spin(_ window: UIWindow, _ seconds: TimeInterval) {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    private func scrollView(in view: UIView) -> UIScrollView? {
        if let s = view as? UIScrollView, !(view is WKWebView), !(s.superview is WKWebView), s.contentSize.height > view.bounds.height {
            return s
        }
        for sub in view.subviews { if let found = scrollView(in: sub) { return found } }
        return nil
    }

    private func count<T: UIView>(_ type: T.Type, in view: UIView) -> Int {
        (view is T ? 1 : 0) + view.subviews.reduce(0) { $0 + count(type, in: $1) }
    }
}

/// Serves the eight visuals' files by `<visual>/<path>`, whole, as one chunk.
@MainActor
private final class EightFetcher: VisualFetching {
    let files: [String: Data]
    var parts: [String] = []
    init(files: [String: Data]) { self.files = files }

    func fetchVisual(intake: UUID, visualID: String, revision: Int, part: String, offset: Int64, limit: Int,
                     then completion: @escaping (Result<WireFileChunk, FleetRequestError>) -> Void) -> () -> Void {
        parts.append(part)
        guard let path = WireVisualPart.filePath(in: part), let bytes = files["\(visualID)/\(path)"] else {
            completion(.failure(.server(code: "unknown_file"))); return {}
        }
        let start = min(Int(offset), bytes.count)
        let end = min(bytes.count, start + limit)
        completion(.success(WireFileChunk(path: path, size: Int64(bytes.count), offset: offset, data: bytes.subdata(in: start..<end))))
        return {}
    }
}
