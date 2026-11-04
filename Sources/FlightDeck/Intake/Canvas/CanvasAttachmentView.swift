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
    /// False where the host already shows screen and size controls (a plan's visual block header does).
    var showsPickers = true
    /// After a comment is added, so the host can mirror the pins (P2b).
    var onComment: (() -> Void)?
    @Environment(\.canvasAttachmentEngine) private var engine

    init(artifact: CanvasArtifact, mode: Binding<CanvasAttachmentMode>, screen: Binding<String>, viewport: Binding<String>, nextCheckpointID: String, onSave: @escaping (CanvasArtifact) -> Void,
         showsPickers: Bool = true, onComment: (() -> Void)? = nil) {
        self.artifact = artifact; _mode = mode; _screen = screen; _viewport = viewport; self.nextCheckpointID = nextCheckpointID; self.onSave = onSave
        self.showsPickers = showsPickers; self.onComment = onComment
    }
    var body: some View {
        if let engine {
            CanvasAttachmentBody(model: CanvasAttachmentModel(artifact: artifact, mode: mode, nextCheckpointID: nextCheckpointID, engine: engine, onSave: onSave), mode: $mode, screen: $screen, viewport: $viewport, showsPickers: showsPickers, onComment: onComment)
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
    var showsPickers = true
    var onComment: (() -> Void)?
    @State private var picked: (id: String, text: String)?
    @State private var draft = ""
    @State private var note: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if showsPickers {
                    Picker("Screen", selection: $screen) { ForEach(model.manifest?.screens ?? [], id: \.id) { Text($0.label).tag($0.id) } }.pickerStyle(.segmented).labelsHidden()
                    Picker("Size", selection: $viewport) { ForEach(model.manifest?.viewports ?? [], id: \.id) { Text($0.id).tag($0.id) } }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 240)
                }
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
            else { try await model.addComment(nodeId: id, draft); onComment?() }
            draft = ""; picked = nil
        }
    }
    private func run(_ work: () async throws -> Void) async {
        do { try await work(); note = nil } catch { note = (error as? CanvasControlError)?.message ?? String(describing: error) }
    }
}

/// Loads one page from its folder. The picker is configured from the CURRENT mode on every update, not only when the view is made.
private struct CanvasAttachmentWebView: NSViewRepresentable {
    let page: URL?
    let folder: URL?
    let interactive: Bool
    let onPick: (String, String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> WKWebView {
        // The comp pages are agent-written: the planning rule list blocks every load but the export folder's files (§18).
        let view = WKWebView(frame: .zero, configuration: CanvasAttachmentWebConfig.make(rules: CanvasAttachmentRules.cached))
        view.navigationDelegate = context.coordinator.picker
        context.coordinator.hasRules = CanvasAttachmentRules.cached != nil
        return view
    }
    func updateNSView(_ view: WKWebView, context: Context) {
        let coordinator = context.coordinator
        coordinator.picker.folder = folder?.standardizedFileURL
        coordinator.picker.onPick = onPick
        let changed = coordinator.picker.configure(view, interactive: interactive)
        guard let page, let folder else { return }
        // Fail closed: no page loads before the rule list is on the view.
        guard coordinator.hasRules else {
            Task { @MainActor in
                guard let rules = await CanvasAttachmentRules.compile(), !coordinator.hasRules else { return }
                view.configuration.userContentController.add(rules)
                coordinator.hasRules = true
                coordinator.loaded = page
                view.loadFileURL(page, allowingReadAccessTo: folder)
            }
            return
        }
        if coordinator.loaded != page { coordinator.loaded = page; view.loadFileURL(page, allowingReadAccessTo: folder) }
        else if changed { view.reload() }
    }
    @MainActor final class Coordinator { let picker = CanvasAttachmentPicker(); var loaded: URL?; var hasRules = false }
}
