import CryptoKit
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
    init(reply: String, canvas: String, document: String) throws {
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
        guard let identity = try? CanvasExportManifest.identity(of: manifest), identity.canvasId == canvas, identity.documentId == document, identity.checkpointId == id, identity.treeHash == tree else {
            throw refuse("the manifest does not name this canvas, checkpoint and tree")
        }
        // The manifest's own hash map must cover every page and asset by the hash of the very bytes this plan will write, and nothing else.
        guard let claimed = try? JSONDecoder().decode(CanvasExportManifest.self, from: Data(manifest.utf8)).hashes.files else { throw refuse("manifest hashes") }
        var covered: [String: String] = [:]
        for page in pages { covered[page.path] = CanvasBlobStore.hash(Data(page.html.utf8)) }
        for asset in self.assets { covered[asset.path] = asset.blobHash }
        guard claimed == covered else { throw refuse("the manifest's hash map does not cover exactly the pages and assets of this plan") }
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
    let branchId: String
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

/// What native code vouches for once an export finished: the canvas, its REGISTERED document, the checkpoint and tree the engine named, and
/// the hash of every byte it wrote (the manifest as well, which is the source of everything else). It lives beside the folder, not in it,
/// and carries a MAC under a key only this app state holds, so a folder that is edited cannot also edit its own proof.
struct CanvasExportRecord: Codable {
    struct Body: Codable, Equatable {
        var version = 1
        var canvasId: String
        var documentId: String
        var checkpointId: String
        var treeHash: String
        var entry: String
        /// `<screen>@<viewport>` to page file, as the manifest declared.
        var pages: [String: String]
        /// Every file written, `checkpoint.json` included.
        var files: [String: String]
    }
    var body: Body
    var mac: String
}

/// Exports are immutable, so one folder per (canvas, checkpoint) is reused by the snapshotter and the attachment view, and a reused folder
/// does not run the engine again (an older checkpoint may be one this build can no longer draw). It is trusted only against the completion
/// record native code sealed, never against the folder's own manifest: the record must name the expected canvas, the registered document and
/// the checkpoint, and cover the manifest's bytes and every page and asset by hash.
struct CanvasExportCache {
    let root: URL
    func folder(canvasId: String, checkpointId: String) -> URL {
        root.appendingPathComponent(canvasId, isDirectory: true).appendingPathComponent(String(CanvasBlobStore.hash(Data(checkpointId.utf8)).prefix(24)), isDirectory: true)
    }
    func recordURL(for folder: URL) -> URL { folder.deletingLastPathComponent().appendingPathComponent(folder.lastPathComponent + ".record.json") }
    /// The key that signs completion records: random, made on first use, readable only by this user, never inside an export.
    private func key() throws -> SymmetricKey {
        let url = root.appendingPathComponent(".record-key")
        if let existing = try? Data(contentsOf: url), existing.count == 32 { return SymmetricKey(data: existing) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var bytes = Data(count: 32)
        guard bytes.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }) == errSecSuccess else { throw CanvasStorageError.invalid("record key") }
        try bytes.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return SymmetricKey(data: bytes)
    }
    private func mac(_ body: CanvasExportRecord.Body) throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return HMAC<SHA256>.authenticationCode(for: try encoder.encode(body), using: try key()).map { String(format: "%02x", $0) }.joined()
    }
    /// Records what is on disk now, by reading it back, once the writer has finished.
    func seal(_ plan: CanvasCheckpointExportPlan, in folder: URL, canvasId: String, documentId: String) throws {
        guard plan.identity.canvasId == canvasId, plan.identity.documentId == documentId else { throw CanvasStorageError.invalid("sealing another document's export") }
        var files: [String: String] = [:]
        for path in plan.files { files[path] = CanvasBlobStore.hash(try Data(contentsOf: folder.appendingPathComponent(path))) }
        let manifest = try CanvasExportManifest.read(folder)
        let body = CanvasExportRecord.Body(canvasId: canvasId, documentId: documentId, checkpointId: plan.checkpointId, treeHash: plan.treeHash, entry: plan.entry, pages: manifest.pages, files: files)
        let record = CanvasExportRecord(body: body, mac: try mac(body))
        let url = recordURL(for: folder)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(record).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    /// The manifest of `folder` if, and only if, the sealed record vouches for this canvas, registered document and checkpoint, and for every
    /// byte now on disk. Anything missing, extra-claimed, altered or unsigned is nil.
    func verified(_ folder: URL, canvasId: String, documentId: String, checkpointId: String) -> CanvasExportManifest? {
        guard let data = try? Data(contentsOf: recordURL(for: folder)), let record = try? JSONDecoder().decode(CanvasExportRecord.self, from: data),
              let expected = try? mac(record.body), expected == record.mac else { return nil }
        let body = record.body
        guard body.version == 1, body.canvasId == canvasId, body.documentId == documentId, body.checkpointId == checkpointId,
              body.files[CanvasCheckpointExportPlan.manifestName] != nil, !body.pages.isEmpty else { return nil }
        for (path, hash) in body.files {
            guard CanvasCheckpointExportPlan.isSafe(path), let bytes = try? Data(contentsOf: folder.appendingPathComponent(path)), CanvasBlobStore.hash(bytes) == hash else { return nil }
        }
        // The manifest is one of those hashed files, so its content is what was sealed; it must still agree with the record in every field.
        guard let manifest = try? CanvasExportManifest.read(folder), manifest.canvasId == canvasId, manifest.documentId == documentId, manifest.checkpointId == checkpointId,
              manifest.hashes.treeHash == body.treeHash, manifest.entry == body.entry, manifest.pages == body.pages,
              body.pages.values.allSatisfy({ body.files[$0] != nil }), body.files[body.entry] != nil else { return nil }
        var covered = body.files; covered[CanvasCheckpointExportPlan.manifestName] = nil
        guard manifest.hashes.files == covered else { return nil }
        return manifest
    }
}
