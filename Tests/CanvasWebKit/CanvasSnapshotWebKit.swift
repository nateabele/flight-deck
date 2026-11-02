import AppKit
import WebKit
import Foundation

// Real WebKit, no window: PNGs of an exported checkpoint, and the evidence that layout is proved final without
// requestAnimationFrame. The fixture is a checked-in export made by the real engine over the production kit
// (Resources/Canvas/test/fixtures/make-comp-export.ts); the kit stylesheet is copied beside it from production.
extension CanvasWebKitHarness {
    @MainActor static func snapshots() async throws {
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath), fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("canvas-snapshots-" + UUID().uuidString)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let folder = work.appendingPathComponent("export"), out = work.appendingPathComponent("out")
        try fm.copyItem(at: cwd.appendingPathComponent("Tests/CanvasWebKit/comp-export-sample"), to: folder)
        try fm.createDirectory(at: folder.appendingPathComponent("assets"), withIntermediateDirectories: true)
        try fm.copyItem(at: cwd.appendingPathComponent("Resources/Canvas/production/kit.css"), to: folder.appendingPathComponent("assets/kit.css"))

        // 1. Offscreen WebKit does not run requestAnimationFrame. Measure it, because the proof below must not depend on it.
        let probe = WKWebView(frame: CGRect(x: 0, y: 0, width: 200, height: 200), configuration: WKWebViewConfiguration())
        probe.loadHTMLString("<body><script>window.frames_seen = 0; requestAnimationFrame(function tick(){ window.frames_seen++; requestAnimationFrame(tick); });</script></body>", baseURL: nil)
        try await Task.sleep(nanoseconds: 800_000_000)
        let seen = try await probe.callAsyncJavaScript("return window.frames_seen;", arguments: [:], in: nil, contentWorld: .page) as? Int ?? -1
        print("RAF EVIDENCE: requestAnimationFrame callbacks in 0.8 s on an offscreen view = \(seen) (os \(ProcessInfo.processInfo.operatingSystemVersionString))")

        // 2. The default set: every screen at the default viewport, plus the default screen at every viewport.
        let snapshotter = CanvasSnapshotter()
        let results = try await snapshotter.render(folder: folder, screens: [], viewports: [], to: out)
        try require(results.map { "\($0.screen)@\($0.viewport)" } == ["home@phone", "settings@phone", "home@desktop"], "default set wrong: \(results.map { "\($0.screen)@\($0.viewport)" })")
        var hashes = Set<String>()
        for result in results {
            let url = out.appendingPathComponent(result.file)
            try require(result.file == "snapshot@\(result.screen)-\(result.viewport).png", "file name \(result.file)")
            let data = try Data(contentsOf: url)
            try require(data.prefix(8) == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]), "\(result.file) is not a PNG")
            let scale = result.pixelWidth / result.width
            try require(scale >= 1 && result.pixelWidth == result.width * scale && result.pixelHeight == result.height * scale, "\(result.file): \(result.pixelWidth)x\(result.pixelHeight) is not \(result.width)x\(result.height) at a whole scale")
            try require(result.nonBlank, "\(result.file) drew nothing")
            try require(result.samples >= CanvasLayoutProof.required && result.fonts == "loaded" && result.attempts == 1, "\(result.file): layout proof \(result)")
            hashes.insert(CanvasBlobStore.hash(data))
            print("SNAPSHOT EVIDENCE: \(result.file) \(result.pixelWidth)x\(result.pixelHeight) bytes=\(data.count) samples=\(result.samples) layout=\(result.layout) fonts=\(result.fonts) scrollHeight=\(result.scrollHeight) attempts=\(result.attempts)")
        }
        try require(hashes.count == 3, "different screens and sizes produced identical images")
        print("SNAPSHOT DEFAULT SET PASS: 3 PNGs, none depended on requestAnimationFrame (callbacks seen: \(seen))")

        // 3. A selection, and the confinement of the output folder.
        let one = try await snapshotter.render(folder: folder, screens: ["settings"], viewports: ["desktop"], to: work.appendingPathComponent("one"))
        try require(one.map(\.file) == ["snapshot@settings-desktop.png"], "selection \(one.map(\.file))")
        let foreign = work.appendingPathComponent("rev"); try fm.createDirectory(at: foreign, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: foreign.appendingPathComponent("manifest.json"))
        _ = try await snapshotter.render(folder: folder, screens: ["home"], viewports: ["phone"], to: foreign)
        try require(String(decoding: try Data(contentsOf: foreign.appendingPathComponent("manifest.json")), as: UTF8.self) == "keep", "snapshot touched a foreign file in the revision folder")
        let target = work.appendingPathComponent("target"); try fm.createDirectory(at: target, withIntermediateDirectories: true)
        let link = work.appendingPathComponent("link"); try fm.createSymbolicLink(at: link, withDestinationURL: target)
        do { _ = try await snapshotter.render(folder: folder, screens: ["home"], viewports: ["phone"], to: link); throw Failure(description: "wrote through a symlink") } catch is CanvasControlError {}
        try require(try fm.contentsOfDirectory(atPath: target.path).isEmpty, "a PNG landed behind a symlink")
        do { _ = try await snapshotter.render(folder: folder, screens: ["ghost"], viewports: [], to: work.appendingPathComponent("none")); throw Failure(description: "unknown screen rendered") }
        catch let error as CanvasControlError { try require(error.code == "unknown_page", "code \(error.code)") }
        try require(!fm.fileExists(atPath: work.appendingPathComponent("none").path), "a refused selection created the folder")

        // 4. A page whose stylesheet never loaded is not a final layout: nothing is written.
        try fm.removeItem(at: folder.appendingPathComponent("assets/kit.css"))
        let started = Date()
        do { _ = try await snapshotter.render(folder: folder, screens: ["home"], viewports: ["phone"], to: work.appendingPathComponent("unstyled")); throw Failure(description: "an unstyled page was captured") }
        catch let error as CanvasControlError {
            try require(error.code == "layout_not_final", "code \(error.code)")
            print("LAYOUT NOT FINAL PASS: missing stylesheet refused after \(Int(Date().timeIntervalSince(started))) s: \(error.message)")
        }
        try require(!fm.fileExists(atPath: work.appendingPathComponent("unstyled/snapshot@home-phone.png").path), "a PNG was written for a layout that never finished")

        try require(NSApp.activationPolicy() == .prohibited && !NSApp.windows.contains(where: { $0.isVisible }), "snapshotting showed a window")
        print("SNAPSHOT WK PASS: default set, selection, confinement, unfinished layout refused; zero windows; " + ProcessInfo.processInfo.operatingSystemVersionString)
    }
}
