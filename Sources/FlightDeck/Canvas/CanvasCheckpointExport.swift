import Foundation

// Export of one retained checkpoint. TypeScript decides what the pages are (`checkpoint.export`); this file only
// validates that plan and writes it, confined to the folder the caller chose. It never reads the live document, never
// follows a symlink out of that folder, never writes a name the plan did not list and never overwrites a folder that is
// not empty or not an earlier export of the same checkpoint.

/// The plan TypeScript returned, with every path and size checked before anything touches the disk.
struct CanvasCheckpointExportPlan {
    struct Page { let path: String; let html: String }
    struct Asset { let path: String; let blobHash: String; let byteLength: Int }
    static let maxPages = 256, maxHTMLBytes = 8 * 1024 * 1024, maxAssets = 64, maxAssetBytes = 32 * 1024 * 1024, maxManifestBytes = 32 * 1024 * 1024
    static let manifestName = "checkpoint.json"
    let checkpointId: String
    let treeHash: String
    let entry: String
    let pages: [Page]
    let assets: [Asset]
    let checkpointJSON: String
    /// Who and what this export is: the canvas it was asked of, its document and checkpoint, and its tree, read from the manifest it
    /// carries. Only another export with all four equal may replace this one in a non-empty folder.
    let identity: CanvasExportManifest.Identity
    /// Every relative path this plan writes, sorted, `checkpoint.json` included.
    var files: [String] { (pages.map(\.path) + assets.map(\.path) + [Self.manifestName]).sorted() }

    /// A relative path that is only ever a plain name or two plain folders and a name: letters, digits and . _ - @,
    /// no leading dot, no empty or `..` part. A part may be up to 200 bytes: the longest declared pair (64-byte screen and viewport)
    /// makes a 142-byte snapshot name.
    static func isSafe(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard path.utf8.count <= 300, (1...3).contains(parts.count) else { return false }
        return parts.allSatisfy { part in
            !part.isEmpty && part.utf8.count <= 200 && !part.hasPrefix(".") && part.utf8.allSatisfy { b in
                (48...57).contains(b) || (65...90).contains(b) || (97...122).contains(b) || [46, 45, 95, 64].contains(b)
            }
        }
    }
    init(reply: String, canvas: String) throws {
        func refuse(_ why: String) -> CanvasControlError { CanvasControlError(code: "export_invalid", message: "The engine's export plan was refused: \(why).") }
        let value = try CanvasJSON.parse(Data(reply.utf8), maxBytes: Self.maxHTMLBytes + Self.maxManifestBytes + 1024 * 1024)
        guard let id = value["checkpointId"]?.text, let tree = value["treeHash"]?.text, CanvasBlobStore.validHash(tree), let entry = value["entry"]?.text,
              let html = value["html"]?.list, let assets = value["assets"]?.list, let manifest = value["checkpointJson"]?.text else { throw refuse("fields") }
        guard !html.isEmpty, html.count <= Self.maxPages, assets.count <= Self.maxAssets, manifest.utf8.count <= Self.maxManifestBytes else { throw refuse("counts") }
        var total = 0
        pages = try html.map { page in
            guard let path = page["path"]?.text, let body = page["html"]?.text, Self.isSafe(path), !path.contains("/"), path.hasSuffix(".html"), path.contains("@") else { throw refuse("page name") }
            total += body.utf8.count
            return Page(path: path, html: body)
        }
        guard total <= Self.maxHTMLBytes else { throw refuse("page bytes") }
        var assetTotal = 0
        self.assets = try assets.map { asset in
            guard let path = asset["path"]?.text, path.hasPrefix("assets/"), Self.isSafe(path), let hash = asset["blobHash"]?.text, CanvasBlobStore.validHash(hash),
                  let length = asset["byteLength"]?.integer, length <= Int64(CanvasBlobStore.limit) else { throw refuse("asset") }
            assetTotal += Int(length)
            return Asset(path: path, blobHash: hash, byteLength: Int(length))
        }
        guard assetTotal <= Self.maxAssetBytes else { throw refuse("asset bytes") }
        // Names must stay unique on a case-insensitive disk too, and all of this is decided before the first byte is written.
        let names = (pages.map(\.path) + self.assets.map(\.path) + [Self.manifestName]).map { $0.lowercased() }
        guard Set(names).count == names.count, pages.contains(where: { $0.path == entry }) else { throw refuse("duplicate name (ignoring case) or entry") }
        // The manifest names its own identity. Swift checks it against the envelope and the canvas it asked; it never reads the document.
        guard let identity = try? CanvasExportManifest.identity(of: manifest), identity.canvasId == canvas, !identity.documentId.isEmpty, identity.checkpointId == id, identity.treeHash == tree else {
            throw refuse("the manifest does not name this canvas, checkpoint and tree")
        }
        checkpointId = id; treeHash = tree; self.entry = entry; checkpointJSON = manifest; self.identity = identity
    }
}

/// What the written `checkpoint.json` declares, for the snapshotter and the attachment view.
struct CanvasExportManifest: Codable {
    struct Screen: Codable, Equatable { let id: String; let label: String }
    struct Viewport: Codable, Equatable { let id: String; let profile: String; let width: Int; let height: Int }
    struct Hashes: Codable { let treeHash: String; let files: [String: String] }
    struct Identity: Equatable { let canvasId: String; let documentId: String; let checkpointId: String; let treeHash: String }
    let format: String
    let canvasId: String
    let documentId: String
    let checkpointId: String
    let screens: [Screen]
    let viewports: [Viewport]
    let defaultScreen: String
    let defaultViewport: String
    let pages: [String: String]
    let entry: String
    let hashes: Hashes
    static let format = "flightdeck-checkpoint-export"
    static func read(_ folder: URL) throws -> CanvasExportManifest {
        let data = try Data(contentsOf: folder.appendingPathComponent(CanvasCheckpointExportPlan.manifestName))
        guard data.count <= CanvasCheckpointExportPlan.maxManifestBytes else { throw CanvasStorageError.invalid("export manifest size") }
        let manifest = try JSONDecoder().decode(CanvasExportManifest.self, from: data)
        guard manifest.format == Self.format else { throw CanvasStorageError.invalid("not a checkpoint export") }
        return manifest
    }
    var identity: Identity { Identity(canvasId: canvasId, documentId: documentId, checkpointId: checkpointId, treeHash: hashes.treeHash) }
    static func identity(of json: String) throws -> Identity {
        let data = Data(json.utf8)
        guard data.count <= CanvasCheckpointExportPlan.maxManifestBytes else { throw CanvasStorageError.invalid("export manifest size") }
        let manifest = try JSONDecoder().decode(CanvasExportManifest.self, from: data)
        guard manifest.format == Self.format else { throw CanvasStorageError.invalid("not a checkpoint export") }
        return manifest.identity
    }
    /// The page file of a screen at a viewport, only if the export lists it.
    func page(screen: String, viewport: String) -> String? { pages["\(screen)@\(viewport)"] }
    /// The default capture set: every screen at the default viewport, then the default screen at every other viewport.
    func defaultCombinations() -> [(screen: String, viewport: String)] {
        screens.map { ($0.id, defaultViewport) } + viewports.filter { $0.id != defaultViewport }.map { (defaultScreen, $0.id) }
    }
}

/// A folder the caller named, and the only place a write may land. Every file name is checked, every parent folder is
/// resolved and must still be inside the resolved root, and an existing destination must be a plain file.
struct CanvasConfinedFolder {
    let url: URL
    private let resolved: String
    static func refuse(_ message: String) -> CanvasControlError { CanvasControlError(code: "out_unavailable", message: message) }
    private static func kind(_ url: URL) -> mode_t? { var info = stat(); return lstat(url.path, &info) == 0 ? info.st_mode & S_IFMT : nil }
    /// `out` as a standardized absolute path. A relative or NUL-bearing path is refused: the app's working directory is not the caller's.
    static func destination(_ out: String) throws -> URL {
        guard out.hasPrefix("/"), !out.contains("\0"), out.utf8.count <= 1024 else { throw refuse("--out must be an absolute folder path.") }
        return URL(fileURLWithPath: out, isDirectory: true).standardizedFileURL
    }
    /// Opens `out`, creating it when absent. A symbolic link or a plain file in its place is refused. `accepting` sees the
    /// names already inside a non-empty folder and decides whether writing into it is allowed.
    init(_ out: String, accepting: ([String]) throws -> Void = { _ in }) throws {
        let url = try Self.destination(out), fm = FileManager.default
        switch Self.kind(url) {
        case nil: try fm.createDirectory(at: url, withIntermediateDirectories: true)
        case S_IFDIR?: let entries = (try? fm.contentsOfDirectory(atPath: url.path)) ?? []; if !entries.isEmpty { try accepting(entries) }
        default: throw Self.refuse("--out is not a folder (symbolic links are not followed).")
        }
        self.url = url; resolved = url.resolvingSymlinksInPath().path
    }
    func place(_ relative: String, _ bytes: Data) throws {
        guard CanvasCheckpointExportPlan.isSafe(relative) else { throw Self.refuse("unsafe file name") }
        let target = url.appendingPathComponent(relative).standardizedFileURL
        guard target.path.hasPrefix(url.path + "/") else { throw Self.refuse("a file would land outside --out") }
        let parent = target.deletingLastPathComponent()
        if Self.kind(parent) == nil { try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false) }
        // The resolved parent must still be inside the resolved root: a symlinked sub-folder cannot redirect a write.
        guard Self.kind(parent) == S_IFDIR, parent.resolvingSymlinksInPath().path.hasPrefix(resolved) else { throw Self.refuse("a folder inside --out is a link or not a folder") }
        if let existing = Self.kind(target), existing != S_IFREG { throw Self.refuse("\(relative) exists and is not a plain file") }
        try bytes.write(to: target, options: .atomic)
    }
}

enum CanvasExportWriter {
    /// Writes `plan` into `out` and returns the relative paths written. Blob bytes come from `blob` and are verified again here.
    /// Every byte is read and checked before the first file is written, and a write that fails part way removes what it wrote into
    /// a folder that was empty or absent, so a refusal never leaves a half-export that would block the retry.
    @discardableResult
    static func write(_ plan: CanvasCheckpointExportPlan, to out: String, blob: (String) throws -> Data) throws -> [String] {
        let assets: [(path: String, bytes: Data)] = try plan.assets.map { asset in
            let bytes = try blob(asset.blobHash)
            guard bytes.count == asset.byteLength, CanvasBlobStore.hash(bytes) == asset.blobHash else { throw CanvasControlError(code: "version_missing", message: "A pinned resource's bytes are missing or differ (\(asset.path)); nothing was substituted.") }
            return (asset.path, bytes)
        }
        let url = try CanvasConfinedFolder.destination(out), fm = FileManager.default
        let existed = fm.fileExists(atPath: url.path), wasEmpty = !existed || ((try? fm.contentsOfDirectory(atPath: url.path)) ?? ["?"]).isEmpty
        // Only an earlier export of this very checkpoint is replaced; anything else already in the folder is someone's.
        let folder = try CanvasConfinedFolder(out) { _ in
            guard let previous = try? CanvasExportManifest.read(url), previous.identity == plan.identity else {
                throw CanvasConfinedFolder.refuse("--out is not empty and is not an earlier export of this same canvas, document, checkpoint and tree; nothing was written.")
            }
        }
        do {
            for page in plan.pages { try folder.place(page.path, Data(page.html.utf8)) }
            for asset in assets { try folder.place(asset.path, asset.bytes) }
            // The manifest is the completion marker: a folder without it is an interrupted export.
            try folder.place(CanvasCheckpointExportPlan.manifestName, Data(plan.checkpointJSON.utf8))
        } catch {
            if wasEmpty {
                if existed { for entry in (try? fm.contentsOfDirectory(atPath: url.path)) ?? [] { try? fm.removeItem(at: url.appendingPathComponent(entry)) } }
                else { try? fm.removeItem(at: url) }
            }
            throw error
        }
        return plan.files
    }
}

/// Exports are immutable, so one folder per (canvas, checkpoint) is reused by the snapshotter and the attachment view.
/// A folder counts only if its manifest names this checkpoint and tree and every listed file still has its recorded hash.
struct CanvasExportCache {
    let root: URL
    func folder(canvasId: String, checkpointId: String) -> URL {
        root.appendingPathComponent(canvasId, isDirectory: true).appendingPathComponent(String(CanvasBlobStore.hash(Data(checkpointId.utf8)).prefix(24)), isDirectory: true)
    }
    func verified(_ folder: URL, checkpointId: String, canvasId: String? = nil) -> CanvasExportManifest? {
        guard let manifest = try? CanvasExportManifest.read(folder), manifest.checkpointId == checkpointId, canvasId == nil || manifest.canvasId == canvasId else { return nil }
        for (path, hash) in manifest.hashes.files {
            guard CanvasCheckpointExportPlan.isSafe(path), let bytes = try? Data(contentsOf: folder.appendingPathComponent(path)), CanvasBlobStore.hash(bytes) == hash else { return nil }
        }
        return manifest
    }
}
