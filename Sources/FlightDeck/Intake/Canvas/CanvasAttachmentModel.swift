import Foundation
import FleetKit

// What an attachment of a comp may do, enforced where the engine commands are sent, not by hiding controls.
//   readOnly  mounts the EXACT retained checkpoint from its export folder. It sends queries only, so it can never move a
//             branch head, whatever the caller asks of it.
//   edit      replaces text and nothing else (screen and viewport switching is local). Saving creates `nextCheckpointID`.
//   annotate  adds and answers comments with the canvas's own annotations; the design is untouched.
enum CanvasAttachmentMode: String, Equatable { case readOnly, edit, annotate }

/// What the model needs of the app: one engine JSON at a time for one canvas, and the verified export folder of a checkpoint.
@MainActor protocol CanvasAttachmentEngine: AnyObject {
    func send(canvasID: String, json: String) async throws -> String
    func exportFolder(canvasId: String, checkpointId: String) async throws -> URL
}
extension CanvasControl: CanvasAttachmentEngine {
    func send(canvasID: String, json: String) async throws -> String { try await appRequest(WireCanvasRequest(operation: "apply", canvasId: canvasID, json: json)) }
}

enum CanvasAttachmentPolicy {
    /// The props a text edit may set. Anything else is structure or style, which edit mode refuses.
    static let textKeys: [String] = ["text", "title", "label"]
    private static let queries: Set<String> = ["checkpoint.list", "checkpoint.inspect", "annotation.list", "feedback.list", "scope.inspect", "render.static"]
    private static let annotations: Set<String> = ["annotation.create", "annotation.reply", "annotation.resolve", "annotation.reopen"]

    static func permits(_ json: String, mode: CanvasAttachmentMode, artifact: CanvasArtifact, nextCheckpointID: String) -> Bool {
        guard let value = try? CanvasJSON.parse(Data(json.utf8), maxBytes: 1024 * 1024), case .object = value else { return false }
        guard let kind = value["kind"]?.text else {
            // A mutation: edit mode only, text operations only, in the document scope.
            guard mode == .edit, value["scopeId"]?.text == "root", let operations = value["operations"]?.list, !operations.isEmpty, operations.count <= 64 else { return false }
            return operations.allSatisfy(isTextOperation)
        }
        if queries.contains(kind) { return true }
        if kind == "checkpoint.export" { return value["checkpointId"]?.text == artifact.checkpointID }
        switch mode {
        case .readOnly: return false
        case .annotate: return annotations.contains(kind)
        case .edit:
            switch kind {
            case "checkpoint.create":
                return value["checkpointId"]?.text == nextCheckpointID && value["scopeId"]?.text == "root" && value["parentCheckpointId"]?.isNull == true
            case "restore.preview": return isRestoreOfArtifact(value, artifact)
            case "restore.apply": return value["request"].map { isRestoreOfArtifact($0, artifact, wrapped: true) } ?? false
            default: return false
            }
        }
    }
    private static func isTextOperation(_ op: CanvasJSON) -> Bool {
        switch op["op"]?.text {
        case "text": return op["nodeId"]?.text != nil && op["text"]?.text != nil
        case "setProps":
            guard op["nodeId"]?.text != nil, op["unset"]?.list?.isEmpty == true, case .object(let set)? = op["set"], !set.isEmpty else { return false }
            return set.allSatisfy { textKeys.contains($0.0) && $0.1.text != nil }
        default: return false
        }
    }
    // The restore that brings the document to the artifact's own checkpoint, so an edit starts from exactly what is shown.
    private static func isRestoreOfArtifact(_ value: CanvasJSON, _ artifact: CanvasArtifact, wrapped: Bool = false) -> Bool {
        let request = wrapped ? value : value["request"]
        guard let request else { return false }
        return request["checkpointId"]?.text == artifact.checkpointID && request["scopeId"]?.text == "root" && request["statePolicy"]?.text == "preserve-compatible" && request["insertion"]?.isNull == true
    }
}

@MainActor final class CanvasAttachmentModel: ObservableObject {
    let artifact: CanvasArtifact
    let nextCheckpointID: String
    private let engine: CanvasAttachmentEngine
    private let onSave: (CanvasArtifact) -> Void
    @Published var mode: CanvasAttachmentMode
    @Published private(set) var pageURL: URL?
    @Published private(set) var manifest: CanvasExportManifest?
    @Published private(set) var failure: String?
    private var folder: URL?
    private var document: CanvasJSON?
    private var head: (revision: String, branch: String)?
    private var editing = false
    private var working: URL?
    private var previewCount = 0

    init(artifact: CanvasArtifact, mode: CanvasAttachmentMode, nextCheckpointID: String, engine: CanvasAttachmentEngine, onSave: @escaping (CanvasArtifact) -> Void) {
        self.artifact = artifact; self.mode = mode; self.nextCheckpointID = nextCheckpointID; self.engine = engine; self.onSave = onSave
    }

    private static func refuse(_ code: String, _ message: String) -> CanvasControlError { CanvasControlError(code: code, message: message) }
    /// Every engine JSON this model sends goes through here, so a mode's limits hold whoever calls.
    @discardableResult
    func send(_ json: String) async throws -> String {
        guard CanvasAttachmentPolicy.permits(json, mode: mode, artifact: artifact, nextCheckpointID: nextCheckpointID) else {
            throw Self.refuse("mode_refused", "\(mode.rawValue) mode does not allow that command.")
        }
        return try await engine.send(canvasID: artifact.canvasID, json: json)
    }
    private func parse(_ json: String) throws -> CanvasJSON { try CanvasJSON.parse(Data(json.utf8), maxBytes: 32 * 1024 * 1024) }

    /// Mounts the exact checkpoint: its own export folder, verified, and nothing from the live document.
    func mount() async throws {
        do {
            try artifact.validate()
            let folder = try await engine.exportFolder(canvasId: artifact.canvasID, checkpointId: artifact.checkpointID)
            let manifest = try CanvasExportManifest.read(folder)
            // The retained export must be of this artifact's own canvas, document and branch, not merely have the same checkpoint name.
            guard manifest.checkpointId == artifact.checkpointID, manifest.canvasId == artifact.canvasID, manifest.documentId == artifact.documentID, manifest.branchId == artifact.branchID,
                  artifact.screens.allSatisfy({ id in manifest.screens.contains { $0.id == id } }), artifact.viewports.allSatisfy({ id in manifest.viewports.contains { $0.id == id } }) else {
                throw Self.refuse("checkpoint_missing", "The retained checkpoint does not match this artifact.")
            }
            self.folder = folder; self.manifest = manifest; failure = nil
            document = try parse(String(decoding: try Data(contentsOf: folder.appendingPathComponent(CanvasCheckpointExportPlan.manifestName)), as: UTF8.self))["document"]
        } catch { failure = String(describing: error); throw error }
    }
    /// The page of a screen at a viewport, for the web view. Switching is local: it needs no engine command.
    func show(screen: String, viewport: String) throws {
        guard let folder, let manifest, let page = manifest.page(screen: screen, viewport: viewport) else { throw Self.refuse("unknown_page", "This checkpoint has no page \(screen)@\(viewport).") }
        pageURL = folder.appendingPathComponent(page)
    }

    // MARK: edit
    /// Starts an edit from exactly this artifact. If the document has moved on, it is restored to the artifact's checkpoint
    /// first; the engine does that on a new branch, so nothing newer is lost.
    func beginEdit() async throws {
        guard mode == .edit else { throw Self.refuse("mode_refused", "Not in edit mode.") }
        var list = try parse(try await send(#"{"kind":"checkpoint.list"}"#))
        guard let entry = list["checkpoints"]?.list?.first(where: { $0["id"]?.text == artifact.checkpointID }), let revision = entry["revision"]?.text else { throw Self.refuse("checkpoint_missing", "No checkpoint named \(artifact.checkpointID).") }
        if list["revision"]?.text != revision {
            guard let current = list["revision"]?.text else { throw Self.refuse("engine_not_ready", "The engine did not report its head.") }
            let scope = try parse(try await send(#"{"kind":"scope.inspect","scopeId":"root"}"#))
            guard let scopeHash = scope["scopeHash"]?.text else { throw Self.refuse("engine_not_ready", "No scope hash.") }
            let request = CanvasJSON.object([("eventId", .string("edit-\(artifact.checkpointID)-\(UUID().uuidString.lowercased())")), ("actorId", .string("you")), ("checkpointId", .string(artifact.checkpointID)),
                ("scopeId", .string("root")), ("expectedRevision", .string(current)), ("expectedScopeHash", .string(scopeHash)), ("statePolicy", .string("preserve-compatible")), ("insertion", .null)])
            let preview = try parse(try await send(CanvasJSON.object([("kind", .string("restore.preview")), ("request", request)]).json))
            guard let planHash = preview["plan"]?["planHash"]?.text else { throw Self.refuse("restore_conflict", "The engine could not plan the restore.") }
            try await send(CanvasJSON.object([("kind", .string("restore.apply")), ("request", request), ("planHash", .string(planHash))]).json)
            list = try parse(try await send(#"{"kind":"checkpoint.list"}"#))
        }
        guard let revision = list["revision"]?.text, let branch = list["branchId"]?.text else { throw Self.refuse("engine_not_ready", "The engine did not report its head.") }
        head = (revision, branch); editing = true
    }
    /// Replaces the text of one element. Only a `text` node's text, or a `text`, `title` or `label` prop, can change.
    func setText(nodeId: String, _ text: String) async throws {
        guard editing, let head else { throw Self.refuse("mode_refused", "Begin the edit first.") }
        guard text.utf8.count <= 8192, let node = document?["nodes"]?[nodeId], let props = node["props"] else { throw Self.refuse("not_editable", "No such element.") }
        let operation: CanvasJSON
        if node["type"]?.text == "text" { operation = .object([("op", .string("text")), ("nodeId", .string(nodeId)), ("text", .string(text))]) }
        else if let key = CanvasAttachmentPolicy.textKeys.first(where: { props[$0]?.text != nil }) {
            operation = .object([("op", .string("setProps")), ("nodeId", .string(nodeId)), ("set", .object([(key, .string(text))])), ("unset", .array([]))])
        } else { throw Self.refuse("not_editable", "That element has no text to replace.") }
        let eventId = "edit-" + UUID().uuidString.lowercased()
        let command = CanvasJSON.object([("eventId", .string(eventId)), ("actorId", .string("you")), ("scopeId", .string("root")), ("branchId", .string(head.branch)), ("baseRevision", .string(head.revision)),
            ("transactionId", .string(eventId)), ("operations", .array([operation]))])
        let ack = try parse(try await send(command.json))
        if let revision = ack["revision"]?.text, let branch = ack["branchId"]?.text { self.head = (revision, branch) }
    }
    /// The current state of one page, as the same static markup an export holds, for the edit preview. It never writes a checkpoint, and it
    /// never writes into the shared immutable export: each preview is a new file with its own URL in this attachment's own working folder,
    /// beside a copy of the pinned stylesheet, so the web view always loads the latest and the export stays byte-for-byte what it was.
    func refreshEditPreview(screen: String, viewport: String) async throws {
        guard editing, let folder else { throw Self.refuse("mode_refused", "Begin the edit first.") }
        let reply = try parse(try await send(CanvasJSON.object([("kind", .string("render.static")), ("screen", .string(screen)), ("viewport", .string(viewport))]).json))
        guard let html = reply["html"]?.text, html.utf8.count <= CanvasCheckpointExportPlan.maxHTMLBytes else { throw Self.refuse("unknown_page", "No preview for \(screen)@\(viewport).") }
        let work = try workingFolder(beside: folder)
        previewCount += 1
        let name = "edit-\(screen)@\(viewport)-\(previewCount).html"
        try CanvasConfinedFolder(work.path).place(name, Data(html.utf8))   // default authority: each preview name is new and nothing is replaced
        if let old = pageURL, old.deletingLastPathComponent().standardizedFileURL == work.standardizedFileURL { try? FileManager.default.removeItem(at: old) }
        pageURL = work.appendingPathComponent(name)
    }
    private func workingFolder(beside export: URL) throws -> URL {
        if let working { return working }
        let work = export.deletingLastPathComponent().appendingPathComponent("work-" + UUID().uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let assets = export.appendingPathComponent("assets")
        if FileManager.default.fileExists(atPath: assets.path) { try FileManager.default.copyItem(at: assets, to: work.appendingPathComponent("assets")) }
        working = work
        return work
    }
    deinit { if let working { try? FileManager.default.removeItem(at: working) } }
    /// Creates `nextCheckpointID` from exactly the revision and branch the user is looking at (the last acknowledged edit), and reports
    /// the new artifact. The engine owns every decision: it refuses a moved head (`stale`), another branch (`branch`) and an existing
    /// checkpoint ID made by anything else (`identity`), and it answers a repeat of this same save with the original. The event ID is
    /// derived from that identity, so a retry after a lost acknowledgment is the same command and a different edit is a different one.
    @discardableResult
    func save() async throws -> CanvasArtifact {
        guard mode == .edit, editing, let head else { throw Self.refuse("mode_refused", "Nothing is being edited.") }
        // A staging id (NEW-1): the edit's revision is given later, by ThreadRunner. The next
        // revision's own id is still taken, from a caller that knows it is free.
        let staged = CanvasArtifact.isStaging(nextCheckpointID, visualID: artifact.visualID, parent: artifact.revision)
        guard staged || nextCheckpointID == CanvasArtifact.checkpointID(visualID: artifact.visualID, revision: artifact.revision + 1) else {
            throw Self.refuse("artifact_invalid", "nextCheckpointID is not a staging id or the next revision of this visual.")
        }
        let identity = CanvasBlobStore.hash(Data("\(head.branch)|\(head.revision)".utf8)).prefix(16)
        let eventId = "save-\(nextCheckpointID)-\(identity)"
        try await send(CanvasJSON.object([("kind", .string("checkpoint.create")), ("eventId", .string(eventId)), ("actorId", .string("you")), ("checkpointId", .string(nextCheckpointID)),
            ("scopeId", .string("root")), ("expectedRevision", .string(head.revision)), ("expectedBranchId", .string(head.branch)), ("label", .string(nextCheckpointID)), ("parentCheckpointId", .null), ("capture", .null)]).json)
        let list = try parse(try await send(#"{"kind":"checkpoint.list"}"#))
        // Belt and braces: what was retained under that ID is the displayed edit, or this is not a save of it.
        guard let entry = list["checkpoints"]?.list?.first(where: { $0["id"]?.text == nextCheckpointID }), entry["revision"]?.text == head.revision, let branch = entry["branchId"]?.text, branch == head.branch else {
            throw Self.refuse("identity", "The checkpoint retained as \(nextCheckpointID) is not the edit that was displayed.")
        }
        let saved = CanvasArtifact(canvasID: artifact.canvasID, documentID: artifact.documentID, branchID: branch, checkpointID: nextCheckpointID,
            screens: entry["screens"]?.list?.compactMap { $0["id"]?.text } ?? artifact.screens, viewports: entry["viewports"]?.list?.compactMap { $0["id"]?.text } ?? artifact.viewports,
            createdBy: "you", intakeID: artifact.intakeID, visualID: artifact.visualID, revision: staged ? artifact.revision : artifact.revision + 1)
        try saved.validate()
        onSave(saved)
        return saved
    }

    // MARK: annotate
    /// A comment on one element of the mounted revision. It is a canvas annotation: it never changes the design.
    func addComment(nodeId: String, _ text: String) async throws {
        guard mode == .annotate else { throw Self.refuse("mode_refused", "Not in annotate mode.") }
        let inspected = try parse(try await send(CanvasJSON.object([("kind", .string("checkpoint.inspect")), ("checkpointId", .string(artifact.checkpointID))]).json))
        guard let revision = inspected["checkpoint"]?["revision"]?.text else { throw Self.refuse("checkpoint_missing", "No checkpoint named \(artifact.checkpointID).") }
        let eventId = "comment-" + UUID().uuidString.lowercased()
        try await send(CanvasJSON.object([("kind", .string("annotation.create")), ("eventId", .string(eventId)), ("actorId", .string("canvas-user")), ("threadId", .string("thread-" + UUID().uuidString.lowercased())),
            ("nodeId", .string(nodeId)), ("subjectRevision", .string(revision)), ("text", .string(text)), ("cropHash", .null)]).json)
    }
    func comments() async throws -> [CanvasJSON] { try parse(try await send(#"{"kind":"annotation.list"}"#))["annotations"]?.list ?? [] }
}
