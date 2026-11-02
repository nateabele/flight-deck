import AppKit
import WebKit
import Foundation

// The attachment's element picker follows the CURRENT mode on one mounted web view: readOnly -> edit -> annotate -> readOnly.
// Real WebKit, no window. The page is the checked-in export fixture; a click is dispatched from native code, as a user's would arrive.
extension CanvasWebKitHarness {
    @MainActor static func attachmentModes() async throws {
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath), fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("canvas-attachment-" + UUID().uuidString)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let folder = work.appendingPathComponent("export")
        try fm.copyItem(at: cwd.appendingPathComponent("Tests/CanvasWebKit/comp-export-sample"), to: folder)
        try fm.createDirectory(at: folder.appendingPathComponent("assets"), withIntermediateDirectories: true)
        try fm.copyItem(at: cwd.appendingPathComponent("Resources/Canvas/production/kit.css"), to: folder.appendingPathComponent("assets/kit.css"))

        var picks: [String] = []
        let picker = CanvasAttachmentPicker { id, _ in picks.append(id) }
        picker.folder = folder.standardizedFileURL
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: { let c = WKWebViewConfiguration(); c.websiteDataStore = .nonPersistent(); return c }())
        view.navigationDelegate = picker
        func load(_ page: URL) async throws {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                var done = false
                picker.didFinish = { if !done { done = true; continuation.resume() } }
                view.loadFileURL(page, allowingReadAccessTo: folder)
                DispatchQueue.main.asyncAfter(deadline: .now() + 10) { if !done { done = true; continuation.resume(throwing: Failure(description: "page did not load")) } }
            }
        }
        func click() async throws -> [String] {
            let before = picks.count
            // With page JavaScript off (read-only) nothing can be run in the page at all, which is also "nothing picked".
            do { _ = try await view.callAsyncJavaScript("document.querySelector('[data-node-id=home-go]').click(); return true;", arguments: [:], in: nil, contentWorld: .defaultClient) } catch { return [] }
            for _ in 0..<40 where picks.count == before { try await Task.sleep(nanoseconds: 25_000_000) }
            return Array(picks[before...])
        }
        let page = folder.appendingPathComponent("home@phone.html")
        var current = false
        /// What the view's binding does on every update: configure for the mode, and reload when that changed the view.
        func apply(_ mode: String) async throws {
            let interactive = mode != "readOnly"
            let changed = picker.configure(view, interactive: interactive)
            if changed || !current { try await load(page); current = true }
        }
        try await apply("readOnly")
        try require(try await click().isEmpty, "read-only mode picked an element")
        try require(view.configuration.userContentController.userScripts.isEmpty, "read-only mode has a script installed")
        try await apply("edit")
        let edit = try await click()
        try require(edit == ["home-go"], "edit mode did not install the picker after a read-only mount (picked \(edit))")
        try require(view.configuration.userContentController.userScripts.count == 1, "edit mode has \(view.configuration.userContentController.userScripts.count) scripts")
        try await apply("annotate")
        let annotate = try await click()
        try require(annotate == ["home-go"], "annotate mode lost the picker (picked \(annotate))")
        try require(view.configuration.userContentController.userScripts.count == 1, "switching edit to annotate duplicated the picker")
        try await apply("readOnly")
        try require(try await click().isEmpty, "the picker survived the switch back to read-only")
        try require(view.configuration.userContentController.userScripts.isEmpty, "read-only mode left a script installed")
        try await apply("edit")
        let again = try await click()
        try require(again == ["home-go"], "edit mode after read-only did not pick (picked \(again))")
        try require(NSApp.activationPolicy() == .prohibited && !NSApp.windows.contains(where: { $0.isVisible }), "the attachment check showed a window")
        print("ATTACHMENT WK PASS: picker installed, removed and re-installed with the mode on one mounted view (picks: \(picks)); zero windows; " + ProcessInfo.processInfo.operatingSystemVersionString)
    }
}
