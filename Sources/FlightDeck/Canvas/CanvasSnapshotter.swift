import AppKit
import WebKit

// PNGs of one retained checkpoint, one per screen x viewport, from an offscreen WKWebView of its exported pages.
//
// Why a page folder and not the live canvas view: the pages are exactly what the phone and a release export load, so
// the snapshot shows what they show, and capturing never touches the live engine view, its editor, its lease or the
// branch head. The view is never in a window, and an offscreen WKWebView suspends requestAnimationFrame, so nothing
// here waits for a frame. Layout is PROVED final by measurement before each capture instead (see `CanvasLayoutProof`),
// and checked again after it; an image is written only for a layout that passed both.

/// One measurement of the loaded page, taken in an isolated content world. `layout` hashes the boxes of every node.
struct CanvasLayoutSample: Codable, Equatable {
    var fonts: String
    var ready: String
    var styles: Int
    var stylesLoaded: Int
    var nodes: Int
    var scrollWidth: Int
    var scrollHeight: Int
    var layout: String
}

enum CanvasLayoutProof {
    /// Consecutive identical samples needed. They are at least one sampling interval apart, so a change of fonts, styles
    /// or box geometry between them (a late font, a stylesheet that arrives after `load`) cannot go unseen.
    static let required = 3
    /// True when the last `required` samples agree and show a finished page: fonts loaded, document complete, every
    /// linked stylesheet applied, and something drawn.
    static func isFinal(_ samples: [CanvasLayoutSample]) -> Bool {
        guard samples.count >= required else { return false }
        let tail = samples.suffix(required)
        guard let first = tail.first, tail.allSatisfy({ $0 == first }) else { return false }
        return first.fonts == "loaded" && first.ready == "complete" && first.stylesLoaded == first.styles && first.nodes > 0
    }
}

protocol CanvasSnapshotRendering {
    @MainActor func render(folder: URL, screens: [String], viewports: [String], to out: URL) async throws -> [CanvasSnapshotResult]
}

struct CanvasSnapshotResult: Equatable {
    let screen: String, viewport: String, file: String
    let width: Int, height: Int
    let pixelWidth: Int, pixelHeight: Int
    /// Measurements taken before the capture, and capture attempts (a second one only if layout moved during the first).
    let samples: Int, attempts: Int
    let layout: String, fonts: String, scrollHeight: Int
    /// More than one color in the image. A page that drew nothing would be one.
    let nonBlank: Bool
}

@MainActor final class CanvasSnapshotter: CanvasSnapshotRendering {
    static let sampleInterval: TimeInterval = 0.05
    static let pageTimeout: TimeInterval = 8
    static let maxAttempts = 3
    private let exports: (CanvasArtifact) async throws -> URL
    init(exports: @escaping (CanvasArtifact) async throws -> URL = { _ in throw CanvasControlError(code: "checkpoint_missing", message: "No export source was given.") }) { self.exports = exports }

    /// The default set when nothing is asked for: every screen at the default viewport, plus the default screen at every other
    /// viewport. Screens alone mean those screens at the default viewport; viewports alone the default screen at those; both, their product.
    static func combinations(_ manifest: CanvasExportManifest, screens: [String], viewports: [String]) throws -> [(screen: String, viewport: String)] {
        var result: [(screen: String, viewport: String)]
        switch (screens.isEmpty, viewports.isEmpty) {
        case (true, true): result = manifest.defaultCombinations()
        case (false, true): result = screens.map { ($0, manifest.defaultViewport) }
        case (true, false): result = viewports.map { (manifest.defaultScreen, $0) }
        case (false, false): result = screens.flatMap { screen in viewports.map { (screen, $0) } }
        }
        var seen = Set<String>()
        result = result.filter { seen.insert("\($0.screen)@\($0.viewport)").inserted }
        // Two pairs must never write one file: `a-b` at `c` and `a` at `b-c` are both `snapshot@a-b-c.png`, and so are names that differ only
        // by case on a case-insensitive disk. The engine refuses such declarations; this refuses a selection of them before any page renders.
        var names = Set<String>()
        for pair in result where !names.insert("\(pair.screen)-\(pair.viewport)".lowercased()).inserted {
            throw CanvasControlError(code: "name_collision", message: "More than one selected page would be written as snapshot@\(pair.screen)-\(pair.viewport).png; select fewer screens or viewports.")
        }
        for pair in result where manifest.page(screen: pair.screen, viewport: pair.viewport) == nil {
            throw CanvasControlError(code: "unknown_page", message: "This checkpoint has no page \(pair.screen)@\(pair.viewport).")
        }
        return result
    }

    func render(artifact: CanvasArtifact, screens: [String], viewports: [String], to out: URL) async throws -> [CanvasSnapshotResult] {
        try artifact.validate()
        return try await render(folder: try await exports(artifact), screens: screens, viewports: viewports, to: out)
    }

    func render(folder: URL, screens: [String], viewports: [String], to out: URL) async throws -> [CanvasSnapshotResult] {
        let manifest = try CanvasExportManifest.read(folder)
        let plan = try Self.combinations(manifest, screens: screens, viewports: viewports)
        // Snapshots replace their own earlier files of the same name and nothing else in the folder.
        let target = try CanvasConfinedFolder(out.path, authority: .replacePlain(Set(plan.map { "snapshot@\($0.screen)-\($0.viewport).png" })))
        var results: [CanvasSnapshotResult] = []
        for pair in plan {
            let viewport = manifest.viewports.first { $0.id == pair.viewport }!
            let page = folder.appendingPathComponent(manifest.page(screen: pair.screen, viewport: pair.viewport)!)
            let (png, proof) = try await capture(page: page, folder: folder, width: viewport.width, height: viewport.height, label: "\(pair.screen)@\(pair.viewport)")
            let name = "snapshot@\(pair.screen)-\(pair.viewport).png"
            try target.place(name, png.data)
            results.append(CanvasSnapshotResult(screen: pair.screen, viewport: pair.viewport, file: name, width: viewport.width, height: viewport.height,
                pixelWidth: png.pixelWidth, pixelHeight: png.pixelHeight, samples: proof.samples, attempts: proof.attempts, layout: proof.sample.layout,
                fonts: proof.sample.fonts, scrollHeight: proof.sample.scrollHeight, nonBlank: png.nonBlank))
        }
        return results
    }

    private struct Image { let data: Data; let pixelWidth: Int; let pixelHeight: Int; let nonBlank: Bool }
    private struct Proof { let sample: CanvasLayoutSample; let samples: Int; let attempts: Int }

    // callAsyncJavaScript in the default client world: DOM access without the page's world, and forced layout from the box reads.
    private static let measure = """
    await document.fonts.ready;
    const nodes = [...document.querySelectorAll('[data-node-id]')];
    let h = 2166136261;
    for (const e of nodes) { const r = e.getBoundingClientRect(); for (const c of [e.dataset.nodeId, Math.round(r.x*100), Math.round(r.y*100), Math.round(r.width*100), Math.round(r.height*100)].join(':') + '|') { h ^= c.charCodeAt(0); h = Math.imul(h, 16777619) >>> 0; } }
    const links = [...document.querySelectorAll('link[rel=stylesheet]')];
    return JSON.stringify({ fonts: document.fonts.status, ready: document.readyState, styles: links.length, stylesLoaded: links.filter(l => l.sheet).length, nodes: nodes.length,
      scrollWidth: document.documentElement.scrollWidth, scrollHeight: document.documentElement.scrollHeight, layout: h.toString(16) });
    """

    private func sample(_ view: WKWebView) async throws -> CanvasLayoutSample {
        guard let text = try await view.callAsyncJavaScript(Self.measure, arguments: [:], in: nil, contentWorld: .defaultClient) as? String else {
            throw CanvasControlError(code: "layout_not_final", message: "The page could not be measured.")
        }
        return try JSONDecoder().decode(CanvasLayoutSample.self, from: Data(text.utf8))
    }

    private func capture(page: URL, folder: URL, width: Int, height: Int, label: String) async throws -> (Image, Proof) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        // The page is script-less and its policy refuses scripts; page JavaScript is off as well. Measuring runs from native code.
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: width, height: height), configuration: configuration)
        let loader = Loader(folder: folder)
        view.navigationDelegate = loader
        defer { view.stopLoading(); view.navigationDelegate = nil }
        try await loader.load(view, page: page, timeout: Self.pageTimeout)
        let deadline = Date().addingTimeInterval(Self.pageTimeout)
        var samples: [CanvasLayoutSample] = []
        for attempt in 1...Self.maxAttempts {
            // Measure until the layout is proved final. No requestAnimationFrame: it does not run in a view without a window.
            while !CanvasLayoutProof.isFinal(samples) {
                guard Date() < deadline else { throw CanvasControlError(code: "layout_not_final", message: "\(label): layout did not settle within \(Int(Self.pageTimeout)) s (last: \(samples.last.map { "fonts=\($0.fonts) ready=\($0.ready) styles=\($0.stylesLoaded)/\($0.styles)" } ?? "none")); nothing was written.") }
                try await Task.sleep(nanoseconds: UInt64(Self.sampleInterval * 1_000_000_000))
                samples.append(try await sample(view))
            }
            let proven = samples.last!
            let configuration = WKSnapshotConfiguration()
            configuration.rect = CGRect(x: 0, y: 0, width: width, height: height)
            configuration.snapshotWidth = NSNumber(value: width)
            let image = try await view.takeSnapshot(configuration: configuration)
            // The capture counts only if the same layout is still there once it is taken.
            let after = try await sample(view)
            if after == proven, let png = Self.png(image) { return (png, Proof(sample: proven, samples: samples.count, attempts: attempt)) }
            samples = [after]
        }
        throw CanvasControlError(code: "layout_not_final", message: "\(label): layout kept changing while capturing; nothing was written.")
    }

    private static func png(_ image: NSImage) -> Image? {
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff), let data = bitmap.representation(using: .png, properties: [:]),
              let pixels = bitmap.bitmapData else { return nil }
        var first: [UInt8]?
        var varied = false
        let width = max(1, bitmap.bitsPerPixel / 8), step = width * 7
        for offset in stride(from: 0, to: bitmap.bytesPerRow * bitmap.pixelsHigh - width, by: step) {
            let pixel = Array(UnsafeBufferPointer(start: pixels + offset, count: width))
            if let first { if first != pixel { varied = true; break } } else { first = pixel }
        }
        return Image(data: data, pixelWidth: bitmap.pixelsWide, pixelHeight: bitmap.pixelsHigh, nonBlank: varied)
    }

    /// Loads one file page and refuses every other navigation: nothing outside the exported folder is ever read.
    @MainActor private final class Loader: NSObject, WKNavigationDelegate {
        let folder: URL
        private var continuation: CheckedContinuation<Void, Error>?
        init(folder: URL) { self.folder = folder.standardizedFileURL }
        func load(_ view: WKWebView, page: URL, timeout: TimeInterval) async throws {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                view.loadFileURL(page, allowingReadAccessTo: folder)
                DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in self?.finish(CanvasControlError(code: "layout_not_final", message: "The page did not load in time.")) }
            }
        }
        private func finish(_ error: Error?) {
            guard let continuation else { return }; self.continuation = nil
            if let error { continuation.resume(throwing: error) } else { continuation.resume() }
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(nil) }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(error) }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish(error) }
        private func allows(_ url: URL?) -> Bool {
            if url?.absoluteString == "about:srcdoc" || url?.absoluteString == "about:blank" { return true }   // a managed-HTML frame: sandboxed, no script, no network
            guard let url else { return false }
            return url.isFileURL && url.standardizedFileURL.path.hasPrefix(folder.path + "/")
        }
        // The Xcode 26 SDKs changed this requirement's closure type; the other spelling only "nearly matches" and is never called.
        #if compiler(>=6.2)
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
            decisionHandler(allows(navigationAction.request.url) ? .allow : .cancel)
        }
        #else
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            decisionHandler(allows(navigationAction.request.url) ? .allow : .cancel)
        }
        #endif
    }
}
