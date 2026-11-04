import Foundation

// The files of a canvas comp revision (spec §8 "Comps", P2b). A comp's design lives in the app's canvas storage; the
// revision folder holds a durable reference to one retained checkpoint of it (`canvas.ref.json`), the checkpoint's
// static export (`export/`, which release and the phone read and never re-export, §18) and its snapshots. Every shape
// here is a storage format from the day it lands.

/// The names a comp revision's folder uses.
public enum CanvasCompFiles {
    /// The agent's canvas NDJSON: the `fd.comp.canvas` kinds' `entry` (`provider.toml`). A draft for a human edit has
    /// none, because the edit is already a retained checkpoint.
    public static let source = "comp.ndjson"
    /// The durable reference, `CanvasCompRef`.
    public static let ref = "canvas.ref.json"
    /// `export-checkpoint`'s output, relative to the revision folder.
    public static let export = "export"
    /// The canvas annotations on the revision, mirrored by ThreadRunner from the app's `annotation.list` (§7 "Pins").
    /// Not in the manifest's file list: the files the manifest lists never change, and pins arrive after the revision is
    /// final. Read through `VisualStoreReading.pins`.
    public static let pins = "pins.json"
    /// The provider id of the bundled comp provider.
    public static let provider = "fd.comp.canvas"

    /// The checkpoint id of revision `n` of a visual: `<visualID>-r<n>` (spec §8, agreed with the canvas session).
    public static func checkpointID(visualID: String, revision: Int) -> String { "\(visualID)-r\(revision)" }

    /// Where a human's saved edit is staged (wave 2, NEW-1): `<visualID>-edit-r<parent>-<token>`. The app
    /// can't know the number the edit will get, so it saves under this id, and ThreadRunner retains
    /// it as `<visualID>-r<n>` once it gives the edit its number.
    public static func stagingCheckpointID(visualID: String, parent: Int, token: String) -> String { "\(visualID)-edit-r\(parent)-\(token)" }
    /// The revision a staging checkpoint of `visualID` was made from; nil for any other id.
    public static func stagingParent(_ checkpointID: String, visualID: String) -> Int? {
        let prefix = "\(visualID)-edit-r"
        guard checkpointID.hasPrefix(prefix) else { return nil }
        let rest = checkpointID.dropFirst(prefix.count)
        guard let dash = rest.firstIndex(of: "-"), let parent = Int(rest[..<dash]), parent >= 1, rest.index(after: dash) < rest.endIndex else { return nil }
        return parent
    }

    /// True for a revision a canvas draws: the comp provider's, or one whose folder carries a canvas reference.
    public static func isCanvas(_ manifest: VisualManifest) -> Bool {
        manifest.provider == provider || manifest.kind.hasPrefix("comp.") || manifest.files.contains { $0.path == ref }
    }

    /// The export page of one state (a canvas screen) at one size (a viewport profile): `export/<screen>@<viewport>.html`.
    public static func page(state: String, size: String) -> String { "\(export)/\(state)@\(size).html" }
}

/// `canvas.ref.json`: the native model of the comp's canvas reference, the same keys as the app's `CanvasArtifact` (the
/// shape agreed in spec §8). A durable reference, never a URL: which canvas document, on which branch, at which checkpoint.
public struct CanvasCompRef: Codable, Equatable, Sendable {
    public static let authors: Set<String> = ["thread", "round", "you"]
    public var canvasID: String
    public var documentID: String
    public var branchID: String
    public var checkpointID: String
    /// The comp's states: the screen-scope node ids, the default first.
    public var screens: [String]
    /// The comp's sizes: kit viewport profiles, the default first.
    public var viewports: [String]
    /// `thread`, `round` or `you`.
    public var createdBy: String
    public var intakeID: UUID
    public var visualID: String
    public var revision: Int
    /// The canvas player's entry page, relative to the revision folder (`export/player.html`), when the export has the
    /// player (`export-checkpoint --player`, its `checkpoint.json` `player.entry`); nil for a static export, and absent
    /// from a reference written before the player (wave 2 stream E).
    public var player: String?

    public init(canvasID: String, documentID: String, branchID: String, checkpointID: String, screens: [String], viewports: [String],
                createdBy: String, intakeID: UUID, visualID: String, revision: Int, player: String? = nil) {
        self.canvasID = canvasID; self.documentID = documentID; self.branchID = branchID; self.checkpointID = checkpointID
        self.screens = screens; self.viewports = viewports; self.createdBy = createdBy; self.intakeID = intakeID
        self.visualID = visualID; self.revision = revision; self.player = player
    }

    /// Consistent: a known author, and a checkpoint named for its revision.
    public var isConsistent: Bool {
        Self.authors.contains(createdBy) && revision >= 1 && !canvasID.isEmpty && !documentID.isEmpty && !branchID.isEmpty
            && checkpointID == CanvasCompFiles.checkpointID(visualID: visualID, revision: revision)
    }
}

/// One pin on a comp revision (§7 "Pins"): a canvas annotation, anchored to an element id. `{revision, target, note}`
/// plus what a reader needs to tell pins apart and see whether one is settled.
public struct VisualPin: Codable, Equatable, Sendable {
    /// Where the pin points, in order of preference: a node id (diagrams), a canvas element id (comps), or a position as
    /// fractions of the block.
    public struct Target: Codable, Equatable, Sendable {
        public var node: String?
        public var element: String?
        public var x: Double?
        public var y: Double?
        public init(node: String? = nil, element: String? = nil, x: Double? = nil, y: Double? = nil) {
            self.node = node; self.element = element; self.x = x; self.y = y
        }
    }
    public var revision: Int
    public var target: Target
    public var note: String
    /// The canvas annotation thread it mirrors.
    public var id: String?
    /// `open` or `resolved`.
    public var status: String?
    /// Replies on the annotation, in order.
    public var replies: [String]?
    public init(revision: Int, target: Target, note: String, id: String? = nil, status: String? = nil, replies: [String]? = nil) {
        self.revision = revision; self.target = target; self.note = note; self.id = id; self.status = status; self.replies = replies
    }
}

/// `pins.json`.
public struct VisualPins: Codable, Equatable, Sendable {
    public var pins: [VisualPin]
    public init(pins: [VisualPin]) { self.pins = pins }

    /// The annotations of `annotation.list` (the canvas engine's reply) made on document revision `subjectRevision` (the
    /// revision the comp revision's checkpoint captured), as pins of comp revision `revision`. Each annotation is
    /// `{threadId, nodeId, subjectRevision, text, status, replies:[{text}]}`; one without a node or text is skipped, and so
    /// is one made on another revision: it is that revision's pin, never moved to a guessed one (§7).
    public static func fromAnnotationList(_ reply: Data, revision: Int, subjectRevision: String) -> VisualPins? {
        guard let object = try? JSONSerialization.jsonObject(with: reply) as? [String: Any],
              let annotations = object["annotations"] as? [[String: Any]] else { return nil }
        let pins = annotations.compactMap { a -> VisualPin? in
            guard let node = a["nodeId"] as? String, let text = a["text"] as? String,
                  a["subjectRevision"] as? String == subjectRevision else { return nil }
            let replies = (a["replies"] as? [[String: Any]])?.compactMap { $0["text"] as? String }
            return VisualPin(revision: revision, target: .init(element: node), note: text, id: a["threadId"] as? String,
                             status: a["status"] as? String, replies: replies?.isEmpty == false ? replies : nil)
        }
        return VisualPins(pins: pins)
    }
}

extension DiskVisualStore {
    /// What a comp job builds on: the block's primary when it is a canvas comp (NEW-8), else the newest
    /// comp in the block (a comp alternate of a Mermaid primary, NEW-6); nil when the block holds no comp.
    public func compBase(_ id: VisualID) -> Int? {
        guard let state = blockState(id) else { return nil }
        let isComp = { (r: Int) in revision(id, r: r).map { CanvasCompFiles.isCanvas($0.manifest) } ?? false }
        if isComp(state.primary.r) { return state.primary.r }
        return state.representations.map(\.r).filter(isComp).max()
    }
}
