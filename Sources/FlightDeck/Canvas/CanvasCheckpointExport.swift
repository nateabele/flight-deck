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
    /// With the player: exactly these four files join the pages (`index.html` is `player.html` under the name the phone viewer opens first), and the whole export holds at most this many files and bytes.
    static let playerNames = ["index.html", "player.html", "player.js", "document.json"], playerEntry = "player.html", playerIndex = "index.html", maxPlayerFiles = 64, maxPlayerBytes = 10 * 1024 * 1024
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
    init(reply: String, canvas: String, document: String, player: Bool = false) throws {
        func refuse(_ why: String) -> CanvasControlError { CanvasControlError(code: "export_invalid", message: "The engine's export plan was refused: \(why).") }
        let value = try CanvasJSON.parse(Data(reply.utf8), maxBytes: Self.maxHTMLBytes + Self.maxManifestBytes + 1024 * 1024)
        guard let id = value["checkpointId"]?.text, let tree = value["treeHash"]?.text, CanvasBlobStore.validHash(tree), let entry = value["entry"]?.text,
              let html = value["html"]?.list, let assets = value["assets"]?.list, let manifest = value["checkpointJson"]?.text else { throw refuse("fields") }
        guard !html.isEmpty, html.count <= Self.maxPages, assets.count <= Self.maxAssets, manifest.utf8.count <= Self.maxManifestBytes else { throw refuse("counts") }
        var total = 0
        pages = try html.map { page in
            guard let path = page["path"]?.text, let body = page["html"]?.text, Self.isSafe(path), !path.contains("/"),
                  (player && Self.playerNames.contains(path)) || (path.hasSuffix(".html") && path.contains("@")) else { throw refuse("page name") }
            total += body.utf8.count
            return Page(path: path, html: body)
        }
        guard total <= (player ? Self.maxPlayerBytes : Self.maxHTMLBytes) else { throw refuse("page bytes") }
        // The plan names its player exactly when this request asked for it, and then carries all three files and no other non-page file.
        guard value["player"]?.text == (player ? Self.playerEntry : nil), !player || Set(Self.playerNames).isSubset(of: pages.map(\.path)) else { throw refuse("the player files do not match the request") }
        if player {
            // The entry of a player export is index.html, and it is player.html's bytes exactly.
            guard entry == Self.playerIndex, pages.first(where: { $0.path == Self.playerIndex })?.html == pages.first(where: { $0.path == Self.playerEntry })?.html else { throw refuse("a player export's entry is index.html, identical to player.html") }
        }
        var assetTotal = 0
        self.assets = try assets.map { asset in
            guard let path = asset["path"]?.text, path.hasPrefix("assets/"), Self.isSafe(path), let hash = asset["blobHash"]?.text, CanvasBlobStore.validHash(hash),
                  let length = asset["byteLength"]?.integer, length <= Int64(CanvasBlobStore.limit) else { throw refuse("asset") }
            assetTotal += Int(length)
            return Asset(path: path, blobHash: hash, byteLength: Int(length))
        }
        guard assetTotal <= Self.maxAssetBytes else { throw refuse("asset bytes") }
        if player {
            guard pages.count + self.assets.count + 1 <= Self.maxPlayerFiles, total + assetTotal + manifest.utf8.count <= Self.maxPlayerBytes else { throw refuse("a player export holds at most \(Self.maxPlayerFiles) files and \(Self.maxPlayerBytes) bytes") }
        }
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
/// resolved and must still be inside the resolved root, and a name that is already taken is replaced only under an explicit `Authority`.
struct CanvasConfinedFolder {
    /// Who may be replaced, decided when the folder is admitted and never widened afterwards. Every publication is an exclusive,
    /// no-replace rename, so an entry that arrived after admission is refused and left untouched under every case.
    enum Authority {
        /// The folder was new or empty at admission, or the caller replaces nothing: any existing name is someone else's.
        case noReplace
        /// A validated earlier export: only the names it recorded, and only while the entry is still the very file (device and inode) seen at admission.
        case replaceOwned([String: (device: dev_t, inode: ino_t)])
        /// The caller's own earlier output by name (snapshots): only these names, and only while the entry is a plain file.
        case replacePlain(Set<String>)
    }
    let url: URL
    let authority: Authority
    private let resolved: String
    /// Which directory the checks were made on: a later open of the path must find this very directory, not whatever the path names by then.
    let identity: (device: dev_t, inode: ino_t)
    /// Whether this open made the folder itself (it was absent).
    let created: Bool
    /// Exactly what this folder's `place` calls made, by device and inode, so a rollback can remove those and nothing else.
    private final class Made { var directories: [(path: String, device: dev_t, inode: ino_t)] = [], files: [(path: String, device: dev_t, inode: ino_t)] = [] }
    private let made = Made()
    static func refuse(_ message: String) -> CanvasControlError { CanvasControlError(code: "out_unavailable", message: message) }
    private static func kind(_ url: URL) -> mode_t? { var info = stat(); return lstat(url.path, &info) == 0 ? info.st_mode & S_IFMT : nil }
    /// `out` as a standardized absolute path. A relative or NUL-bearing path is refused: the app's working directory is not the caller's.
    static func destination(_ out: String) throws -> URL {
        guard out.hasPrefix("/"), !out.contains("\0"), out.utf8.count <= 1024 else { throw refuse("--out must be an absolute folder path.") }
        return URL(fileURLWithPath: out, isDirectory: true).standardizedFileURL
    }
    /// The plain files among `names` directly under `folder`, by device and inode: what an earlier export or archive left there, as seen now.
    static func identities(of names: [String], in folder: URL) -> [String: (device: dev_t, inode: ino_t)] {
        var found: [String: (device: dev_t, inode: ino_t)] = [:]
        for name in names {
            var info = stat()
            if lstat(folder.appendingPathComponent(name).path, &info) == 0, info.st_mode & S_IFMT == S_IFREG { found[name] = (info.st_dev, info.st_ino) }
        }
        return found
    }
    /// Opens `out`, creating it when absent. A symbolic link or a plain file in its place is refused. `authority` is what may be replaced in a
    /// new or empty folder; `accepting` sees the names already inside a non-empty folder, refuses it or names the authority that applies there
    /// (without it, a non-empty folder is accepted under `authority`).
    init(_ out: String, authority: Authority = .noReplace, accepting: (([String]) throws -> Authority)? = nil) throws {
        let url = try Self.destination(out), fm = FileManager.default
        // The identity is taken from the directory `accepting` looks at, so a later open can prove it is the same one.
        var info = stat()
        let absent = Self.kind(url) == nil
        if absent { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw Self.refuse("--out is not a folder (symbolic links are not followed).") }
        let entries = (try? fm.contentsOfDirectory(atPath: url.path)) ?? []
        var applies = authority; if !entries.isEmpty, let accepting { applies = try accepting(entries) }
        self.authority = applies
        self.url = url; resolved = url.resolvingSymlinksInPath().path; identity = (info.st_dev, info.st_ino); created = absent
    }
    /// Opens the folder that was checked without following a link, and proves it is that very directory (device and inode), so a path that
    /// was swapped afterwards, `--out` itself or any ancestor of it, is refused instead of followed. `beforeOpen` is a test seam for that moment.
    /// The caller closes the descriptor and does everything after through it.
    func pin(beforeOpen: (() -> Void)? = nil) throws -> Int32 {
        beforeOpen?()
        let changed = Self.refuse("--out changed while it was being written; nothing was written through the new path.")
        let directory = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw changed }
        var info = stat()
        guard fstat(directory, &info) == 0, info.st_dev == identity.device, info.st_ino == identity.inode else { close(directory); throw changed }
        return directory
    }
    /// Writes one file, confined to the pinned folder: sub-folders are made (exclusively) and entered without following links, the bytes go to a
    /// temporary file beside the target and are published by `publish`, and a failure removes only that temporary file, so an earlier file survives.
    func place(_ relative: String, _ bytes: Data, beforeOpen: (() -> Void)? = nil) throws {
        guard CanvasCheckpointExportPlan.isSafe(relative) else { throw Self.refuse("unsafe file name") }
        guard url.appendingPathComponent(relative).standardizedFileURL.path.hasPrefix(url.path + "/") else { throw Self.refuse("a file would land outside --out") }
        let root = try pin(beforeOpen: beforeOpen); defer { close(root) }
        let parts = relative.split(separator: "/").map(String.init), name = parts[parts.count - 1]
        var parent = root
        defer { if parent != root { close(parent) } }
        for (depth, part) in parts.dropLast().enumerated() {
            let path = parts[...depth].joined(separator: "/")
            let made = mkdirat(parent, part, 0o777) == 0
            if !made, errno != EEXIST || !allowsExistingFolder(path) { throw Self.refuse(errno == EEXIST ? "\(path) already exists in --out and is not this export's; it was left untouched." : "could not create a folder inside --out") }
            let next = openat(parent, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw Self.refuse("a folder inside --out is a link or not a folder") }
            var folder = stat()
            if made, fstat(next, &folder) == 0 { self.made.directories.append((path, folder.st_dev, folder.st_ino)) }
            else if !made, fstat(next, &folder) != 0 || !ownsFolder(path, folder) { close(next); throw Self.refuse("\(path) is not a folder this export made or may reuse; it was left untouched.") }
            if parent != root { close(parent) }
            parent = next
        }
        let temporary = ".place-\(UUID().uuidString).partial"
        let descriptor = openat(parent, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { throw Self.refuse("could not create a file in --out") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            var file = stat()
            guard fstat(descriptor, &file) == 0 else { throw Self.refuse("could not create a file in --out") }
            try handle.write(contentsOf: bytes); try handle.synchronize(); try handle.close()
            try publish(in: parent, temporary: temporary, as: name, relative: relative)
            made.files.append((relative, file.st_dev, file.st_ino))
        } catch {
            try? handle.close(); unlinkat(parent, temporary, 0)
            throw error
        }
    }
    /// A folder that already exists under `path` may be entered only if this folder made it or the authority's earlier export recorded files in it.
    private func allowsExistingFolder(_ path: String) -> Bool {
        if made.directories.contains(where: { $0.path == path }) { return true }
        if case .replaceOwned(let owned) = authority { return owned.keys.contains { $0.hasPrefix(path + "/") } }
        return false
    }
    private func ownsFolder(_ path: String, _ info: stat) -> Bool {
        if let own = made.directories.first(where: { $0.path == path }) { return own.device == info.st_dev && own.inode == info.st_ino }
        return allowsExistingFolder(path)
    }
    /// A no-replace rename: `renameatx_np(RENAME_EXCL)`, or `linkat` then `unlinkat` where the filesystem has no such rename. An existing `to` fails with `EEXIST`.
    private static func renameExclusively(_ directory: Int32, _ from: String, _ to: String) -> Int32 {
        if renameatx_np(directory, from, directory, to, UInt32(RENAME_EXCL)) == 0 { return 0 }
        guard errno == ENOTSUP || errno == EINVAL else { return -1 }
        guard linkat(directory, from, directory, to, 0) == 0 else { return -1 }
        unlinkat(directory, from, 0)
        return 0
    }
    /// Whether the authority lets `relative` be replaced by what is now at that name.
    private func mayReplace(_ relative: String, _ info: stat) -> Bool {
        guard info.st_mode & S_IFMT == S_IFREG else { return false }
        switch authority {
        case .noReplace: return false
        case .replaceOwned(let owned): return owned[relative].map { $0.device == info.st_dev && $0.inode == info.st_ino } ?? false
        case .replacePlain(let names): return names.contains(relative)
        }
    }
    /// Publishes a finished temporary file under `name`, never replacing unconditionally. The first try is exclusive: a free name is taken and an
    /// existing one is not touched. Only where the authority names `relative` is the occupant moved aside (exclusively), checked to be what the
    /// authority allows, and then replaced; anything else is put back where it was and the export refuses. The caller removes the temporary on failure.
    func publish(in directory: Int32, temporary: String, as name: String, relative: String) throws {
        if Self.renameExclusively(directory, temporary, name) == 0 { return }
        guard errno == EEXIST else { throw Self.refuse("could not place \(relative) in --out") }
        let aside = ".place-\(UUID().uuidString).replaced"
        var info = stat()
        guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0, mayReplace(relative, info) else {
            throw Self.refuse("\(relative) already exists in --out and is not this export's to replace; it was left untouched.")
        }
        guard Self.renameExclusively(directory, name, aside) == 0 else { throw Self.refuse("could not replace \(relative) in --out; it was left untouched.") }
        let verified = fstatat(directory, aside, &info, AT_SYMLINK_NOFOLLOW) == 0 && mayReplace(relative, info)
        guard verified, Self.renameExclusively(directory, temporary, name) == 0 else {
            guard Self.renameExclusively(directory, aside, name) == 0 else { throw Self.refuse("\(relative) in --out changed while it was replaced and could not be put back; it is kept as \(aside).") }
            throw Self.refuse(verified ? "could not place \(relative) in --out; the earlier file was put back." : "\(relative) in --out changed while it was replaced; it was put back untouched.")
        }
        unlinkat(directory, aside, 0)
    }
    /// Undoes this folder's own work after a failed export, and nothing else. Each file and sub-folder `place` made is removed only if the entry now
    /// under that name is still the very one it made (device and inode), through the pinned folder, never by path; a sub-folder and the output folder
    /// itself (when this open created it) go only if they are empty by then. An entry someone else put there, a replaced folder or anything that
    /// cannot be proven ours is left in place: a partial result is better than a deletion that was not ours to make. Best effort.
    func rollBack() {
        if let root = try? pin() {
            defer { close(root) }
            for file in made.files.reversed() { Self.remove(file, from: root, directory: false) }
            for directory in made.directories.sorted(by: { $0.path.count > $1.path.count }) { Self.remove(directory, from: root, directory: true) }
        }
        guard created else { return }
        let parent = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parent >= 0 else { return }
        defer { close(parent) }
        var info = stat()
        guard fstatat(parent, url.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_dev == identity.device, info.st_ino == identity.inode else { return }
        unlinkat(parent, url.lastPathComponent, AT_REMOVEDIR)
    }
    /// Removes `entry` (a path inside the root) if it is still the entry that was made: the folders above it are entered without following a link.
    private static func remove(_ entry: (path: String, device: dev_t, inode: ino_t), from root: Int32, directory: Bool) {
        let parts = entry.path.split(separator: "/").map(String.init)
        var parent = root
        defer { if parent != root { close(parent) } }
        for part in parts.dropLast() {
            let next = openat(parent, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { return }
            if parent != root { close(parent) }
            parent = next
        }
        var info = stat()
        guard fstatat(parent, parts[parts.count - 1], &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_dev == entry.device, info.st_ino == entry.inode,
              info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG) else { return }
        unlinkat(parent, parts[parts.count - 1], directory ? AT_REMOVEDIR : 0)
    }
}

enum CanvasExportWriter {
    /// Writes `plan` into `out` and returns the relative paths written. Blob bytes come from `blob` and are verified again here.
    /// Every byte is read and checked before the first file is written, and a write that fails part way removes what it wrote (and only that, see `rollBack`) into
    /// a folder that was empty or absent, so a refusal never leaves a half-export that would block the retry.
    @discardableResult
    static func write(_ plan: CanvasCheckpointExportPlan, to out: String, beforeOpen: (() -> Void)? = nil, blob: (String) throws -> Data) throws -> [String] {
        let assets: [(path: String, bytes: Data)] = try plan.assets.map { asset in
            let bytes = try blob(asset.blobHash)
            guard bytes.count == asset.byteLength, CanvasBlobStore.hash(bytes) == asset.blobHash else { throw CanvasControlError(code: "version_missing", message: "A pinned resource's bytes are missing or differ (\(asset.path)); nothing was substituted.") }
            return (asset.path, bytes)
        }
        let url = try CanvasConfinedFolder.destination(out), fm = FileManager.default
        let wasEmpty = !fm.fileExists(atPath: url.path) || ((try? fm.contentsOfDirectory(atPath: url.path)) ?? ["?"]).isEmpty
        // A new or empty folder replaces nothing. Only an earlier export of this very checkpoint is replaced, and only the names it recorded
        // (its manifest and the files the manifest covers), each only while it is still the file seen here; anything else is someone's.
        let folder = try CanvasConfinedFolder(out) { _ in
            guard let previous = try? CanvasExportManifest.read(url), previous.identity == plan.identity else {
                throw CanvasConfinedFolder.refuse("--out is not empty and is not an earlier export of this same canvas, document, checkpoint and tree; nothing was written.")
            }
            let recorded = (Array(previous.hashes.files.keys) + [CanvasCheckpointExportPlan.manifestName]).filter(CanvasCheckpointExportPlan.isSafe)
            return .replaceOwned(CanvasConfinedFolder.identities(of: recorded, in: url))
        }
        do {
            for page in plan.pages { try folder.place(page.path, Data(page.html.utf8), beforeOpen: beforeOpen) }
            for asset in assets { try folder.place(asset.path, asset.bytes, beforeOpen: beforeOpen) }
            // The manifest is the completion marker: a folder without it is an interrupted export.
            try folder.place(CanvasCheckpointExportPlan.manifestName, Data(plan.checkpointJSON.utf8), beforeOpen: beforeOpen)
        } catch {
            if wasEmpty { folder.rollBack() }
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
