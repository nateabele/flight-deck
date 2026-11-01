import XCTest
import SwiftUI
import WebKit
@testable import FlightDeck

/// The SwiftUI `CanvasAttachmentView` itself, in a real window on the dedicated UI-test Mac, driven by clicks and typing (see
/// `GuiDriver.mode` for what the machine allowed): the representable, the Replace and Comment controls, the mode changes, and the
/// order in which SwiftUI calls `updateNSView` against the web view's navigation. The model, policy, picker and previews are covered
/// by CanvasAttachmentTests and the WebKit harness; nothing there instantiates the view.
@MainActor
final class CanvasAttachmentGuiTests: XCTestCase {
    /// Wraps the fixture engine so every command's kind is logged in order, and the edit preview is a real page with pickable elements.
    final class GuiEngine: CanvasAttachmentEngine {
        let inner: CanvasAttachmentTests.Engine
        var log: [String] = []
        var texts = ["title": "Welcome", "go": "Continue"]
        var comments: [String] = []
        init(folder: URL) { inner = CanvasAttachmentTests.Engine(folder: folder) }
        func exportFolder(canvasId: String, checkpointId: String) async throws -> URL { try await inner.exportFolder(canvasId: canvasId, checkpointId: checkpointId) }
        func send(canvasID: String, json: String) async throws -> String {
            let value = try CanvasJSON.parse(Data(json.utf8))
            let kind = value["kind"]?.text ?? "mutation"
            log.append(kind)
            if kind == "render.static" { return CanvasJSON.object([("html", .string(CanvasAttachmentGuiTests.page(texts))), ("path", .string("home@phone.html"))]).json }
            if kind == "mutation", let op = value["operations"]?.list?.first {
                let id = op["nodeId"]?.text ?? "?"
                texts[id] = op["text"]?.text ?? op["set"]?["text"]?.text ?? op["set"]?["title"]?.text ?? texts[id]
                log[log.count - 1] = "mutation:\(id)=\(texts[id] ?? "")"
            }
            if kind == "annotation.create" { comments.append("\(value["nodeId"]?.text ?? "?"):\(value["text"]?.text ?? "")"); log[log.count - 1] = "annotation.create:\(comments.last!)" }
            return try await inner.send(canvasID: canvasID, json: json)
        }
    }
    /// Absolute positions, so a click point is known without asking a page whose scripts may be off.
    static func page(_ texts: [String: String]) -> String {
        """
        <!doctype html><meta charset="utf-8"><body style="margin:0;font:16px -apple-system">
        <span data-node-id="title" id="t" style="position:absolute;left:40px;top:40px;width:300px;height:60px;display:block;background:#dde">\(texts["title"] ?? "")</span>
        <button data-node-id="go" id="g" style="position:absolute;left:40px;top:140px;width:300px;height:80px;font-size:20px">\(texts["go"] ?? "")</button>
        """
    }
    static let titlePoint = NSPoint(x: 190, y: 70), goPoint = NSPoint(x: 190, y: 180)

    final class GateState: ObservableObject {
        @Published var mode = CanvasAttachmentMode.readOnly
        @Published var screen = ""
        @Published var viewport = ""
        var saved: [CanvasArtifact] = []
    }
    struct Host: View {
        @ObservedObject var state: GateState
        let artifact: CanvasArtifact
        let engine: CanvasAttachmentEngine
        var body: some View {
            CanvasAttachmentView(artifact: artifact, mode: $state.mode, screen: $state.screen, viewport: $state.viewport, nextCheckpointID: "pairing-r2", onSave: { state.saved.append($0) })
                .environment(\.canvasAttachmentEngine, engine).frame(width: 560, height: 760)
        }
    }
    private var dir: URL!
    private var window: NSWindow!
    private var engine: GuiEngine!
    private var state: GateState!
    private var evidence: [String] = []

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-attachment-gui-" + UUID().uuidString)
        let export = dir.appendingPathComponent("export")
        try CanvasAttachmentTests.writeFixture(into: export, page: Self.page(["title": "Welcome", "go": "Continue"]))
        engine = GuiEngine(folder: export); state = GateState()
        let artifact = CanvasArtifact(canvasID: "c", documentID: "d", branchID: "main", checkpointID: "pairing-r1", screens: ["home"], viewports: ["phone"], createdBy: "round", intakeID: UUID(), visualID: "pairing", revision: 1)
        window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 560, height: 760), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Attachment gate"; window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Host(state: state, artifact: artifact, engine: engine))
        DelegateProbe.install(on: CanvasAttachmentPicker.self)
        DelegateProbe.reset()
        await GuiDriver.front(window)
    }
    override func tearDown() async throws {
        window.orderOut(nil); window.close(); try? FileManager.default.removeItem(at: dir)
        print("ATTACHMENT GUI EVIDENCE (\(GuiDriver.mode)): " + evidence.joined(separator: " | "))
    }
    private var web: WKWebView? { find(WKWebView.self, in: window.contentView) }
    private func find<T: NSView>(_ type: T.Type, in view: NSView?) -> T? {
        guard let view else { return nil }
        if let hit = view as? T { return hit }
        for child in view.subviews { if let hit = find(type, in: child) { return hit } }
        return nil
    }
    private func fields() -> [NSTextField] {
        func walk(_ v: NSView) -> [NSTextField] { ((v as? NSTextField).map { [$0] } ?? []) + v.subviews.flatMap(walk) }
        return window.contentView.map(walk) ?? []
    }
    private func editable() -> NSTextField? { fields().first { $0.isEditable && ($0.placeholderString?.hasPrefix("New text for") == true || $0.placeholderString?.hasPrefix("Comment on") == true) } }
    /// SwiftUI's `Button` is not an `NSButton`, and an in-process client gets no accessibility tree from a SwiftUI hosting view (both tried), so the
    /// buttons are clicked where the layout puts them, derived from views that ARE found: the text field and the web view. Every click is
    /// verified by what the model sent, so a click that missed its button fails the test instead of passing silently.
    /// Replace and Comment: the same row as the text field, between its right edge and the right edge of the content.
    private func trailingButtonPoint() -> NSPoint? {
        guard let field = editable() else { return nil }
        let rect = field.convert(field.bounds, to: nil), width = window.contentView?.bounds.width ?? 0
        return NSPoint(x: (rect.maxX + 8 + width) / 2, y: rect.midY)
    }
    /// Save as ...: the last row, at the leading edge, under the pick row when there is one and under the web view when there is not.
    private func savePoint() -> NSPoint? {
        guard let web else { return nil }
        let bottom = editable().map { $0.convert($0.bounds, to: nil).minY } ?? web.convert(web.bounds, to: nil).minY
        return NSPoint(x: 70, y: bottom - 8 - 12)
    }
    private func clickElement(_ point: NSPoint) async {
        guard let web else { return XCTFail("no web view") }
        await GuiDriver.click(at: web.convert(point, to: nil), in: window)
    }
    private func domText(_ id: String) async -> String? {
        try? await web?.callAsyncJavaScript("return document.getElementById(id)?.textContent ?? null", arguments: ["id": id], in: nil, contentWorld: .page) as? String
    }
    private func setMode(_ mode: CanvasAttachmentMode) async -> Int {
        let mark = DelegateProbe.hits.count
        state.mode = mode
        // The load that follows a mode change must come, and every load made under the new mode must carry its JavaScript setting.
        _ = await GuiDriver.waitUntil(8) { DelegateProbe.hits.count > mark }
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        return mark
    }
    private func loads(since mark: Int) -> [DelegateProbe.Hit] { DelegateProbe.hits[mark...].filter { $0.selector == DelegateProbe.actionPrefs && $0.url.hasPrefix("file://") } }
    private func scripts() -> Int { web?.configuration.userContentController.userScripts.count ?? -1 }
    private func typeReplacing(_ text: String, in field: NSTextField) async {
        await GuiDriver.click(field)
        if window.firstResponder !== field.currentEditor() { window.makeFirstResponder(field) }
        (field.currentEditor() as? NSTextView)?.selectAll(nil)
        await GuiDriver.type(text, in: window)
    }

    func testTheAttachmentViewThroughEveryModeWithRealClicks() async throws {
        print("ATTACHMENT GUI: input mode = \(GuiDriver.mode); os \(ProcessInfo.processInfo.operatingSystemVersionString)")
        // READ ONLY: mounted, no edit controls, no picker script, a click on an element does nothing.
        _ = await GuiDriver.waitUntil(15) { self.web != nil && !DelegateProbe.hits.isEmpty }
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertNotNil(web, "the representable never made its web view")
        XCTAssertEqual(scripts(), 0, "read-only mode installed a script")
        let first = loads(since: 0)
        XCTAssertFalse(first.isEmpty, "the picker's navigation delegate was never called for the first load: \(DelegateProbe.hits)")
        XCTAssertTrue(first.allSatisfy { $0.javaScript == false }, "a read-only load allowed page JavaScript: \(first)")
        XCTAssertEqual(engine.log.filter { $0 != "checkpoint.list" && $0 != "checkpoint.inspect" && $0 != "scope.inspect" && $0 != "render.static" }, [], "read-only mode sent a non-query command")
        await clickElement(Self.titlePoint); await clickElement(Self.goPoint)
        XCTAssertNil(editable(), "a click picked an element in read-only mode")
        evidence.append("readOnly: scripts=0, loads=\(first.count) all JS=false, no controls after two clicks, window server windows=\(GuiDriver.onScreenWindows)")
        _ = GuiDriver.capture(window, name: "attachment-1-readonly")

        // EDIT: the mode change installs the picker and reloads under it; a click picks; Replace commits and the preview shows it.
        var mark = await setMode(.edit)
        var slice = loads(since: mark)
        XCTAssertFalse(slice.isEmpty, "the mode change did not reload the page"); XCTAssertTrue(slice.allSatisfy { $0.javaScript == true }, "a load after the switch to edit still ran with JavaScript off: \(slice)")
        XCTAssertEqual(scripts(), 1, "edit mode has \(scripts()) picker scripts")
        XCTAssertTrue(engine.log.contains("restore.apply"), "beginEdit did not restore the artifact's checkpoint before editing: \(engine.log)")
        await clickElement(Self.titlePoint)
        let field = try XCTUnwrap(editable(), "a click in edit mode did not pick an element (log \(engine.log))")
        XCTAssertEqual(field.placeholderString, "New text for title", "edit mode offers the Replace row, not the Comment row")
        XCTAssertEqual(field.stringValue, "Welcome", "the field is not filled from the picked element")
        _ = GuiDriver.capture(window, name: "attachment-2-edit-picked")
        await typeReplacing("Hello from the gate", in: field)
        XCTAssertEqual(editable()?.stringValue, "Hello from the gate", "typing did not reach the field")
        await GuiDriver.click(at: try XCTUnwrap(trailingButtonPoint(), "no Replace row"), in: window)
        expect(await GuiDriver.waitUntil(8) { self.engine.log.contains { $0.hasPrefix("mutation:title=Hello from the gate") } }, "Replace did not send the text edit: \(engine.log)")
        let edit = engine.log.firstIndex { $0.hasPrefix("mutation:title=") }!
        XCTAssertTrue(engine.log[..<edit].contains("restore.apply"), "the edit was sent before the artifact was restored"); XCTAssertEqual(engine.log[(edit + 1)...].first, "render.static", "a preview was not requested straight after the edit: \(engine.log)")
        expect(await GuiDriver.waitUntil(8) { self.editable() == nil }, "the pick UI did not clear after Replace")
        var shown: String?; for _ in 0..<40 { shown = await domText("t"); if shown == "Hello from the gate" { break }; try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertEqual(shown, "Hello from the gate", "the web view does not show the edited preview")
        XCTAssertFalse(engine.log.contains("checkpoint.create"), "an edit saved a checkpoint by itself")
        _ = GuiDriver.capture(window, name: "attachment-3-edit-replaced")
        await GuiDriver.click(at: try XCTUnwrap(savePoint(), "no Save row"), in: window)
        expect(await GuiDriver.waitUntil(8) { self.state.saved.count == 1 }, "Save did not report the new artifact: \(engine.log)")
        XCTAssertEqual(state.saved.first?.checkpointID, "pairing-r2"); XCTAssertTrue(engine.log.contains("checkpoint.create"))
        evidence.append("edit: picked title by click, typed, Replace -> \(engine.log.first { $0.hasPrefix("mutation:title=") } ?? "?"), preview shows it, Save -> pairing-r2; loads after switch=\(slice.count) all JS=true")

        // ANNOTATE: the mode change keeps one picker, Comment replaces Replace, and the design is untouched.
        let mutations = engine.log.filter { $0.hasPrefix("mutation") || $0 == "checkpoint.create" || $0 == "restore.apply" }.count
        mark = await setMode(.annotate)
        slice = loads(since: mark)
        XCTAssertEqual(scripts(), 1, "switching edit to annotate left \(scripts()) picker scripts")
        XCTAssertTrue(slice.allSatisfy { $0.javaScript == true }, "an annotate load ran with JavaScript off: \(slice)")
        await clickElement(Self.goPoint)
        let comment = try XCTUnwrap(editable(), "a click in annotate mode did not pick (log \(engine.log))")
        XCTAssertEqual(comment.placeholderString, "Comment on go", "annotate mode offers the Comment row, not the Replace row")
        let creates = engine.log.filter { $0 == "checkpoint.create" }.count
        await GuiDriver.click(at: try XCTUnwrap(savePoint(), "no Save row"), in: window)
        XCTAssertEqual(engine.log.filter { $0 == "checkpoint.create" }.count, creates, "a click where Save was in edit mode still saved in annotate mode")
        await typeReplacing("Needs more contrast", in: comment)
        await GuiDriver.click(at: try XCTUnwrap(trailingButtonPoint(), "no Comment row"), in: window)
        expect(await GuiDriver.waitUntil(8) { self.engine.comments == ["go:Needs more contrast"] }, "Comment did not create the annotation: \(engine.log)")
        XCTAssertEqual(engine.log.filter { $0.hasPrefix("mutation") || $0 == "checkpoint.create" || $0 == "restore.apply" }.count, mutations, "annotate mode changed the design")
        XCTAssertTrue(engine.log.contains("checkpoint.inspect"), "the comment did not name the retained revision first")
        evidence.append("annotate: picked go by click, Comment -> \(engine.comments), no design command after the switch")
        _ = GuiDriver.capture(window, name: "attachment-4-annotate")

        // BACK TO READ ONLY: controls gone, the script gone, JavaScript off again, a click does nothing.
        mark = await setMode(.readOnly)
        slice = loads(since: mark)
        XCTAssertEqual(scripts(), 0, "the picker survived the switch back to read-only")
        XCTAssertFalse(slice.isEmpty); XCTAssertTrue(slice.allSatisfy { $0.javaScript == false }, "a load after the switch back ran with JavaScript on: \(slice)")
        XCTAssertNil(editable(), "pick controls remained after the switch back to read-only")
        let before = engine.log.count
        if let point = savePoint() { await GuiDriver.click(at: point, in: window) }
        await clickElement(Self.goPoint)
        XCTAssertNil(editable(), "a click picked an element after the switch back to read-only"); XCTAssertEqual(engine.log.count, before, "a click in read-only sent a command")
        // Rapid flips: the final state must match the final mode whatever order SwiftUI ran its updates in.
        for mode in [CanvasAttachmentMode.edit, .readOnly, .annotate, .edit, .readOnly] { state.mode = mode; try await Task.sleep(nanoseconds: 120_000_000) }
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertEqual(scripts(), 0, "after rapid mode flips ending in read-only the picker is still installed")
        let last = DelegateProbe.hits.last { $0.selector == DelegateProbe.actionPrefs && $0.url.hasPrefix("file://") }
        XCTAssertEqual(last?.javaScript, false, "the last load did not follow the final mode (read-only)")
        evidence.append("readOnly again: scripts=0, loads after switch=\(slice.count) all JS=false; after 5 rapid flips ending read-only scripts=0 and last load JS=false; total picker loads=\(DelegateProbe.hits.filter { $0.selector == DelegateProbe.actionPrefs }.count)")
    }
}
