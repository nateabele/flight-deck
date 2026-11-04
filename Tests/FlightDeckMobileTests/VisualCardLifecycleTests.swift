import FleetKit
import Observation
import SwiftUI
import UIKit
import WebKit
import XCTest
@testable import FlightDeckMobile

/// A live card over its life on screen (wave 2 stream B, review round 1): a visual that lands while
/// its card is showing goes live, a card that cannot run holds no web view, a diagram keeps its
/// placeholder until Mermaid has drawn, and a web view whose content process is killed reloads.
@MainActor
final class VisualCardLifecycleTests: XCTestCase {
    private var dirs: [URL] = []
    private var fetchers: [FileFetcher] = []
    private var coordinators: [VisualWebView.Coordinator] = []

    override func tearDown() async throws {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
    }

    private func temp() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VisualCardLife-\(UUID())", isDirectory: true)
        dirs.append(dir)
        return dir
    }

    private static let source = "sequenceDiagram\n  participant P as Phone\n  participant M as Mac\n  P->>M: hello\n  M-->>P: key"

    private func diagramRef(_ id: String = "flow") -> (WireVisualRef, Data) {
        let data = Data(Self.source.utf8)
        return (WireVisualRef(id: id, revision: 1, kinds: ["sequence"], states: ["default"], aspect: 1.6,
                              files: [WireVisualFile(path: "diagram.mmd", size: Int64(data.count), sha256: VisualCache.sha256Hex(data))]), data)
    }

    @Observable final class Box {
        var ref: WireVisualRef?
        init(ref: WireVisualRef?) { self.ref = ref }
    }

    struct Host: View {
        let box: Box
        var body: some View { VisualBlockCard(intake: UUID(), id: "flow", caption: "Flow", ref: box.ref) }
    }

    /// The card shown in a window of the app's scene, with its own pool and a loader over `files`.
    private func show(_ box: Box, files: [String: Data]) throws -> (UIWindow, VisualLivePool) {
        let fetcher = FileFetcher(files: files)
        fetchers.append(fetcher)
        let loader = VisualLoader(fetcher: fetcher, cache: VisualCache(directory: temp(), budget: 10_000_000))
        let pool = VisualLivePool(limit: 4)
        let root = Host(box: box).frame(width: 361).environment(\.visualLoader, loader).environment(\.visualLivePool, pool)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = UIHostingController(rootView: root)
        window.makeKeyAndVisible()
        spin(window, 1)
        return (window, pool)
    }

    private func spin(_ window: UIWindow, _ seconds: TimeInterval, until done: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !done() {
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    // MARK: - I1: a visual that lands while its card is on screen

    func testACardWhoseVisualLandsWhileOnScreenGoesLive() throws {
        let (ref, data) = diagramRef()
        let box = Box(ref: nil)
        let (window, pool) = try show(box, files: ["flow/diagram.mmd": data])
        defer { window.isHidden = true }
        XCTAssertEqual(pool.liveCount, 0, "Waiting for flow: nothing to run yet")
        box.ref = ref
        spin(window, 5) { pool.liveCount == 1 }
        XCTAssertEqual(pool.liveCount, 1, "the visual landed while its card was showing, and the card took a web view")
    }

    // MARK: - M1: a card that will never run holds no slot

    func testOnlyACardThatCanRunAndIsNotFailedWantsASlot() {
        let (ref, _) = diagramRef()
        let pictures = WireVisualRef(id: "x", revision: 1, files: [WireVisualFile(path: "snapshot@a-b.png", size: 1, sha256: String(repeating: "a", count: 64))])
        XCTAssertTrue(VisualBlockStyle.wantsSlot(ref: ref, bytes: .loading))
        XCTAssertTrue(VisualBlockStyle.wantsSlot(ref: ref, bytes: .ready))
        XCTAssertFalse(VisualBlockStyle.wantsSlot(ref: ref, bytes: .failed), "a failed card gives its slot back")
        XCTAssertFalse(VisualBlockStyle.wantsSlot(ref: pictures, bytes: .ready), "nothing to run: never a slot")
        XCTAssertFalse(VisualBlockStyle.wantsSlot(ref: nil, bytes: .ready))
    }

    func testAnUnsupportedCardOnScreenHoldsNoSlot() throws {
        let pictures = WireVisualRef(id: "flow", revision: 1, files: [WireVisualFile(path: "snapshot@a-b.png", size: 1, sha256: String(repeating: "a", count: 64))])
        let (window, pool) = try show(Box(ref: pictures), files: [:])
        defer { window.isHidden = true }
        spin(window, 1)
        XCTAssertEqual(pool.liveCount, 0, "This visual opens on the Mac: it never mounts a web view, so it takes no slot")
    }

    func testACardWhoseBytesFailGivesItsSlotBack() throws {
        let (ref, _) = diagramRef()
        let (window, pool) = try show(Box(ref: ref), files: [:])
        defer { window.isHidden = true }
        spin(window, 3) { pool.liveCount == 0 }
        XCTAssertEqual(pool.liveCount, 0, "the Mac refused the file; the failed card gives its slot to one that can run")
    }

    // MARK: - M2 and I2: the web view

    private func view(_ files: [String: String], waitsForDrawing: Bool) throws -> (WKWebView, VisualWebView.Coordinator, URL, UIWindow) {
        let cache = VisualCache(directory: temp(), budget: 1_000_000)
        var wire: [WireVisualFile] = []
        for (path, text) in files {
            let data = Data(text.utf8)
            XCTAssertTrue(cache.store(data, for: VisualKey(visualID: "flow", revision: 1, path: path), sha256: VisualCache.sha256Hex(data)))
            wire.append(WireVisualFile(path: path, size: Int64(data.count), sha256: VisualCache.sha256Hex(data)))
        }
        let coordinator = VisualWebView.Coordinator()
        coordinator.waitsForDrawing = waitsForDrawing
        coordinators.append(coordinator)
        let web = VisualWebView.make(handler: VisualSchemeHandler(cache: cache, visualID: "flow", revision: 1, files: wire),
                                     rules: nil, interactive: false, coordinator: coordinator)
        web.frame = CGRect(x: 0, y: 0, width: 361, height: 226)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let host = UIViewController()
        host.view.addSubview(web)
        window.rootViewController = host
        window.makeKeyAndVisible()
        let url = try XCTUnwrap(VisualLiveEntry.url(for: WireVisualRef(id: "flow", revision: 1, files: wire), state: nil, size: nil))
        coordinator.shown = url
        return (web, coordinator, url, window)
    }

    func testADiagramCardKeepsItsPlaceholderUntilTheDrawingExists() throws {
        let (web, coordinator, url, window) = try view(["diagram.mmd": Self.source], waitsForDrawing: true)
        defer { window.isHidden = true }
        var atLoad: String?
        coordinator.onLoad = {
            // Asked the moment the card would take its placeholder away.
            web.evaluateJavaScript("document.body.querySelector('#out svg') ? 'drawn' : 'blank'") { r, _ in atLoad = r as? String }
        }
        web.load(URLRequest(url: url))
        spin(window, 15) { atLoad != nil }
        XCTAssertEqual(atLoad, "drawn", "the placeholder lifts only once Mermaid has drawn, never onto blank paper")
    }

    func testAKilledContentProcessReloadsAndPutsThePlaceholderBack() throws {
        let (web, coordinator, url, window) = try view(["export/index.html": "<h1>comp</h1>"], waitsForDrawing: false)
        defer { window.isHidden = true }
        var loads = 0, resets = 0
        coordinator.onLoad = { loads += 1 }
        coordinator.onReset = { resets += 1 }
        web.load(URLRequest(url: url))
        spin(window, 10) { loads == 1 }
        XCTAssertEqual(loads, 1)
        coordinator.webViewWebContentProcessDidTerminate(web)
        XCTAssertEqual(resets, 1, "the card shows its placeholder again while the page comes back")
        spin(window, 10) { loads == 2 }
        XCTAssertEqual(loads, 2, "the page was loaded again")
        XCTAssertEqual(web.url, url)
    }
}

/// Serves `<visual>/<path>` whole; anything else is refused.
@MainActor
private final class FileFetcher: VisualFetching {
    let files: [String: Data]
    init(files: [String: Data]) { self.files = files }

    func fetchVisual(intake: UUID, visualID: String, revision: Int, part: String, offset: Int64, limit: Int,
                     then completion: @escaping (Result<WireFileChunk, FleetRequestError>) -> Void) -> () -> Void {
        guard let path = WireVisualPart.filePath(in: part), let bytes = files["\(visualID)/\(path)"] else {
            completion(.failure(.server(code: "unknown_file"))); return {}
        }
        let start = min(Int(offset), bytes.count), end = min(bytes.count, start + limit)
        completion(.success(WireFileChunk(path: path, size: Int64(bytes.count), offset: offset, data: bytes.subdata(in: start..<end))))
        return {}
    }
}
