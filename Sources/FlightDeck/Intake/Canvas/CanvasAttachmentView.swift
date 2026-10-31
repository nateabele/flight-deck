import SwiftUI
import WebKit

// A comp as an attachment: the standalone component Planning v2's `VisualBlockView` embeds for a comp revision. It holds a
// header (screen and viewport pickers, the mode) and a web view that loads ONLY the exported pages of the artifact's
// retained checkpoint: `loadFileURL(_:allowingReadAccessTo:)` scoped to that folder, no network, navigation outside it
// cancelled. The engine is reached through `CanvasAttachmentModel`, which enforces each mode's limits.

private struct CanvasAttachmentEngineKey: EnvironmentKey { static let defaultValue: CanvasAttachmentEngine? = nil }
extension EnvironmentValues {
    /// The app's canvas, for attachments. Without one an attachment says Canvas is not available and draws nothing.
    var canvasAttachmentEngine: CanvasAttachmentEngine? {
        get { self[CanvasAttachmentEngineKey.self] }
        set { self[CanvasAttachmentEngineKey.self] = newValue }
    }
}

struct CanvasAttachmentView: View {
    let artifact: CanvasArtifact
    @Binding var mode: CanvasAttachmentMode
    @Binding var screen: String
    @Binding var viewport: String
    let nextCheckpointID: String
    let onSave: (CanvasArtifact) -> Void
    @Environment(\.canvasAttachmentEngine) private var engine

    init(artifact: CanvasArtifact, mode: Binding<CanvasAttachmentMode>, screen: Binding<String>, viewport: Binding<String>, nextCheckpointID: String, onSave: @escaping (CanvasArtifact) -> Void) {
        self.artifact = artifact; _mode = mode; _screen = screen; _viewport = viewport; self.nextCheckpointID = nextCheckpointID; self.onSave = onSave
    }
    var body: some View {
        if let engine {
            CanvasAttachmentBody(model: CanvasAttachmentModel(artifact: artifact, mode: mode, nextCheckpointID: nextCheckpointID, engine: engine, onSave: onSave), mode: $mode, screen: $screen, viewport: $viewport)
                .id(artifact.checkpointID + nextCheckpointID)
        } else {
            Text("Open Flight Deck with Canvas on to see this comp.").font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 80)
        }
    }
}

private struct CanvasAttachmentBody: View {
    @StateObject var model: CanvasAttachmentModel
    @Binding var mode: CanvasAttachmentMode
    @Binding var screen: String
    @Binding var viewport: String
    @State private var picked: (id: String, text: String)?
    @State private var draft = ""
    @State private var note: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("Screen", selection: $screen) { ForEach(model.manifest?.screens ?? [], id: \.id) { Text($0.label).tag($0.id) } }.pickerStyle(.segmented).labelsHidden()
                Picker("Size", selection: $viewport) { ForEach(model.manifest?.viewports ?? [], id: \.id) { Text($0.id).tag($0.id) } }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 240)
                Spacer()
                Text(mode == .readOnly ? "Read only" : mode == .edit ? "Editing text" : "Comments").font(.caption).foregroundStyle(.secondary)
            }
            if let failure = model.failure ?? note { Text(failure).font(.caption).foregroundStyle(.red) }
            CanvasAttachmentWebView(page: model.pageURL, folder: model.pageURL?.deletingLastPathComponent(), interactive: mode != .readOnly) { picked = ($0, $1); draft = $1 }
                .frame(minHeight: 240)
            if mode != .readOnly, let picked {
                HStack {
                    TextField(mode == .edit ? "New text for \(picked.id)" : "Comment on \(picked.id)", text: $draft).textFieldStyle(.roundedBorder)
                    Button(mode == .edit ? "Replace" : "Comment") { Task { await apply(picked.id) } }.disabled(draft.isEmpty)
                }
            }
            if mode == .edit { Button("Save as \(model.nextCheckpointID)") { Task { await run { try await model.save() } } } }
        }
        .task(id: mode) { model.mode = mode; await prepare() }
        .onChange(of: screen) { _ in show() }
        .onChange(of: viewport) { _ in show() }
    }
    private func prepare() async {
        await run {
            if model.manifest == nil { try await model.mount() }
            if screen.isEmpty || model.manifest?.page(screen: screen, viewport: viewport) == nil { screen = model.manifest?.defaultScreen ?? ""; viewport = model.manifest?.defaultViewport ?? "" }
            if mode == .edit { try await model.beginEdit() }
            show()
        }
    }
    private func show() { Task { await run { mode == .edit ? try await model.refreshEditPreview(screen: screen, viewport: viewport) : try model.show(screen: screen, viewport: viewport) } } }
    private func apply(_ id: String) async {
        await run {
            if mode == .edit { try await model.setText(nodeId: id, draft); try await model.refreshEditPreview(screen: screen, viewport: viewport) }
            else { try await model.addComment(nodeId: id, draft) }
            draft = ""; picked = nil
        }
    }
    private func run(_ work: () async throws -> Void) async {
        do { try await work(); note = nil } catch { note = (error as? CanvasControlError)?.message ?? String(describing: error) }
    }
}

/// Loads one exported page from its folder. Edit and annotate also get a native click handler in an isolated content
/// world (the page cannot see it) that reports which element was clicked; read-only mode runs no script at all.
private struct CanvasAttachmentWebView: NSViewRepresentable {
    let page: URL?
    let folder: URL?
    let interactive: Bool
    let onPick: (String, String) -> Void

    static let pickScript = """
    document.addEventListener('click', e => { const el = e.target.closest('[data-node-id]'); if (!el) return; e.preventDefault();
      window.webkit.messageHandlers.fdPick.postMessage(JSON.stringify({ nodeId: el.dataset.nodeId, text: (el.textContent || '').slice(0, 200) })); }, true);
    """
    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }
    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = interactive
        if interactive {
            configuration.userContentController.addUserScript(WKUserScript(source: Self.pickScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
            configuration.userContentController.add(context.coordinator, contentWorld: .defaultClient, name: "fdPick")
        }
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        return view
    }
    func updateNSView(_ view: WKWebView, context: Context) {
        context.coordinator.folder = folder?.standardizedFileURL
        context.coordinator.onPick = onPick
        guard let page, let folder, context.coordinator.loaded != page else { return }
        context.coordinator.loaded = page
        view.loadFileURL(page, allowingReadAccessTo: folder)
    }
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var onPick: (String, String) -> Void
        var folder: URL?
        var loaded: URL?
        init(onPick: @escaping (String, String) -> Void) { self.onPick = onPick }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? String, let value = try? CanvasJSON.parse(Data(body.utf8), maxBytes: 4096), let id = value["nodeId"]?.text else { return }
            onPick(id, value["text"]?.text ?? "")
        }
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let url = action.request.url
            let inside = url.map { u in folder.map { u.isFileURL && u.standardizedFileURL.path.hasPrefix($0.path + "/") } ?? false } ?? false
            decisionHandler(inside || url?.absoluteString == "about:srcdoc" || url?.absoluteString == "about:blank" ? .allow : .cancel)
        }
    }
}
