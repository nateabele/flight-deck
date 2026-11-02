import CryptoKit
import Darwin
import Foundation

/// Canvas has its own manifest OUTSIDE the skill folder. A user deleting that folder must
/// not lose the evidence of deletion and have the next app update silently resurrect it.
enum CanvasSkill {
    static let directoryName = "flightdeck-canvas"
    static let manifestName = ".flightdeck-canvas-managed.json"
    // URL equality includes a directory hint that Foundation changes after mkdir. Native
    // refresh routing must use the stable path, or first delivery misses its account/plugin.
    static func sameRoot(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.standardizedFileURL.path == rhs.standardizedFileURL.path
    }
    private struct Entry: Codable {
        var hash: String
        var state: String // pending publication, managed, removed by app, or user tombstone
        var previousHash: String?
    }
    private struct Manifest: Codable {
        var version = 1
        var files: [String: Entry] = [:]
        var directoryRemovedByApp: Bool?
        var directoryDeleted: Bool?
    }
    enum Failure: Error { case unsafePath, invalidPackage, invalidManifest }

    static func bundledSource(_ bundle: Bundle = .main) -> URL? {
        bundle.url(forResource: "CanvasSkill", withExtension: nil)
    }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    private static func valid(_ path: String) -> Bool {
        path == "SKILL.md" || (path.hasPrefix("references/") && path.hasSuffix(".md") &&
            path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
                !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\\")
            })
    }
    /// Refuse links in every existing ancestor, including a dangling leaf link. Otherwise
    /// an edited reference directory could redirect an owned-file refresh outside this root.
    private static func checkPath(_ url: URL) throws {
        var path = url.standardizedFileURL
        while path.path != "/" {
            // Foundation deliberately preserves these OS-owned aliases even after resolving
            // symlinks. Rejecting /var would reject every standard macOS temporary directory.
            if path.path == "/var" || path.path == "/tmp" { return }
            if let attributes = try? FileManager.default.attributesOfItem(atPath: path.path),
               attributes[.type] as? FileAttributeType == .typeSymbolicLink { throw Failure.unsafePath }
            path.deleteLastPathComponent()
        }
    }
    private static func read(_ url: URL, limit: Int = 262_144) throws -> Data? {
        try checkPath(url)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, (values.fileSize ?? Int.max) <= limit else { throw Failure.invalidPackage }
        let data = try Data(contentsOf: url)
        guard data.count <= limit else { throw Failure.invalidPackage }
        return data
    }
    private static func package(_ source: URL) throws -> [String: Data] {
        try checkPath(source)
        guard let walker = FileManager.default.enumerator(at: source, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { throw Failure.invalidPackage }
        var files: [String: Data] = [:]
        var count = 0, total = 0
        for case let file as URL in walker {
            count += 1
            guard count <= 64 else { throw Failure.invalidPackage }
            try checkPath(file)
            let values = try file.resourceValues(forKeys: [.isRegularFileKey])
            guard values.isRegularFile == true else { continue }
            let base = source.standardizedFileURL.path + "/"
            let full = file.standardizedFileURL.path
            guard full.hasPrefix(base) else { throw Failure.invalidPackage }
            let relative = String(full.dropFirst(base.count))
            guard valid(relative), let data = try read(file) else { throw Failure.invalidPackage }
            total += data.count
            guard total <= 1_048_576, files.count < 32 else { throw Failure.invalidPackage }
            files[relative] = data
        }
        guard files["SKILL.md"] != nil else { throw Failure.invalidPackage }
        return files
    }

    /// Synchronous only on the lifecycle's utility queue (or temporary filesystem tests).
    /// Generation is checked after reads and before publication; the queue serializes cleanup
    /// behind any already-started atomic write, so an old enable cannot finish after cleanup.
    @discardableResult
    static func reconcile(source: URL, skillsRoot: URL, enabled: Bool,
                          isCurrent: () -> Bool = { true }) throws -> Bool {
        guard isCurrent() else { return false }
        let fm = FileManager.default
        let folder = skillsRoot.appendingPathComponent(directoryName, isDirectory: true)
        let marker = skillsRoot.appendingPathComponent(manifestName)
        try checkPath(folder)
        let old = try read(marker)
        var manifest = Manifest()
        if let old {
            guard let decoded = try? JSONDecoder().decode(Manifest.self, from: old), decoded.version == 1,
                  decoded.files.count <= 64, decoded.files.keys.allSatisfy(valid),
                  decoded.files.values.allSatisfy({ ["pending", "managed", "removed", "deleted"].contains($0.state) && $0.hash.count == 64 && ($0.previousHash == nil || $0.previousHash?.count == 64) })
            else { throw Failure.invalidManifest }
            manifest = decoded
        }
        // A disabled fresh installation does not even create the skills directory.
        if !enabled && old == nil { return false }
        let shipped = enabled ? try package(source) : [:]
        if old == nil, fm.fileExists(atPath: folder.path) { return false }
        if old != nil, manifest.directoryRemovedByApp != true, !fm.fileExists(atPath: folder.path) {
            manifest.directoryDeleted = true
        }
        let entrypoint = folder.appendingPathComponent("SKILL.md")
        // Missing managed entrypoint also tombstones the DIRECTORY, including future refs.
        let deletedFolder = manifest.directoryDeleted == true || (manifest.files["SKILL.md"].map {
            $0.state == "deleted" || ($0.state == "managed" && !fm.fileExists(atPath: entrypoint.path))
        } ?? false)
        var changed = false
        for path in Set(manifest.files.keys).union(shipped.keys).sorted() {
            guard isCurrent() else { return changed }
            let file = folder.appendingPathComponent(path)
            let disk = try read(file)
            var entry = manifest.files[path]
            if let known = entry, disk == nil, known.state == "managed" {
                entry?.state = "deleted"
                manifest.files[path] = entry
            }
            if let disk, let known = entry {
                let digest = hash(disk)
                guard digest == known.hash || (known.state == "pending" && digest == known.previousHash) else { continue }
            }
            if entry?.state == "deleted" { continue }
            if enabled, let bytes = shipped[path], !deletedFolder {
                // Existing unowned files (including references added by the user) stay theirs.
                if entry == nil && disk != nil { continue }
                if disk != bytes {
                    guard isCurrent() else { return changed }
                    // Persist ownership BEFORE mkdir: cancellation at mkdir must not strand
                    // an unmarked app-created folder that later looks user-owned. The existing
                    // unmarked-folder refusal above still protects genuine user directories.
                    manifest.files[path] = Entry(hash: hash(bytes), state: "pending", previousHash: disk.map(hash))
                    // Missing while mkdir is pending is app absence, not a user tombstone.
                    manifest.directoryRemovedByApp = !fm.fileExists(atPath: folder.path)
                    try save(manifest, to: marker)
                    guard isCurrent() else { return changed }
                    try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                    guard isCurrent() else { return changed }
                    manifest.directoryRemovedByApp = false
                    try save(manifest, to: marker)
                    guard isCurrent() else { return changed }
                    try bytes.write(to: file, options: .atomic)
                    changed = true
                }
                manifest.files[path] = Entry(hash: hash(bytes), state: "managed")
            } else if let known = entry, known.state != "deleted" {
                // Record application removal BEFORE unlinking. A crash cannot turn our own
                // cleanup into a user tombstone, which would break the next enable.
                guard isCurrent() else { return changed }
                manifest.files[path]?.state = "removed"
                if let disk { manifest.files[path]?.hash = hash(disk) }
                manifest.files[path]?.previousHash = nil
                try save(manifest, to: marker)
                if disk != nil {
                    guard isCurrent() else { return changed }
                    if unlink(file.path) != 0 && errno != ENOENT {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    changed = true
                }
            }
        }
        guard isCurrent() else { return changed }
        if !manifest.files.isEmpty { try save(manifest, to: marker) }
        // Never remove a folder recursively: the user may have added other files.
        for directory in [folder.appendingPathComponent("references"), folder] {
            if let entries = fm.enumerator(at: directory, includingPropertiesForKeys: nil,
                                           options: [.skipsSubdirectoryDescendants]), entries.nextObject() == nil {
                guard isCurrent() else { return changed }
                if directory == folder {
                    manifest.directoryRemovedByApp = true
                    try save(manifest, to: marker)
                }
                // rmdir is atomic and empty-only. FileManager.removeItem is recursive: a user
                // adding a file after the emptiness check must never have that file deleted.
                guard isCurrent() else { return changed }
                if rmdir(directory.path) != 0 {
                    let code = errno
                    if directory == folder && code != ENOENT {
                        manifest.directoryRemovedByApp = false
                        try save(manifest, to: marker)
                    }
                    if code != ENOENT && code != ENOTEMPTY && code != EEXIST {
                        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
                    }
                }
            }
        }
        return changed
    }
    private static func save(_ manifest: Manifest, to url: URL) throws {
        try checkPath(url)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(manifest)
        if try read(url) != data { try data.write(to: url, options: .atomic) }
    }
}

/// Native enablement changes synchronously; slow user-controlled disks never block launch.
/// Jobs remain serial after a deadline, and every late job checks the current generation.
@MainActor final class CanvasSkillLifecycle {
    private let source: URL
    private let debugBuild: Bool
    private let temporaryRoot: URL?
    private let queue = DispatchQueue(label: "dev.flightdeck.canvas-skill", qos: .utility)
    private let generation = Generation()
    private var roots: Set<URL> = []
    private var pending = 0
    private var failures: [URL: String] = [:]
    private(set) var enabled: Bool
    private(set) var status = ""
    var onStatus: ((String) -> Void)?
    /// Deferred consumers must retain this epoch check across their own suspension points;
    /// native enabled state is separate, since a current disable must also refresh removals.
    struct Reconciliation {
        let isCurrent: () -> Bool
    }
    var onReconciled: ((URL, Bool, Reconciliation) -> Void)?
    // Tests can stop a read before publication without using a slow real network volume.
    var beforeReconcile: (() -> Void)?

    init(source: URL, enabled: Bool, debugBuild: Bool = SessionDaemon.isDebugBuild, temporaryRoot: URL? = nil) {
        self.source = source; self.enabled = enabled; self.debugBuild = debugBuild
        self.temporaryRoot = temporaryRoot?.standardizedFileURL.resolvingSymlinksInPath()
    }
    func setEnabled(_ value: Bool) {
        enabled = value; generation.advance()
        for root in roots { schedule(root, forceRefresh: true) }
    }
    func register(skillsRoot: URL) {
        let root = URL(fileURLWithPath: skillsRoot.standardizedFileURL.path, isDirectory: true)
        guard permitted(root), roots.insert(root).inserted else { return }
        // A prior process can exit after copying but before recording the tabs owed reload.
        // Reconcile adopted tabs even when this run finds the managed bytes already current.
        schedule(root, forceRefresh: true)
    }
    /// Account launch waits at most two seconds; completion still refreshes existing tabs
    /// if a stalled copy returns later. No daemon or model turn is created here.
    func prepare(skillsRoot: URL, timeout: Double = 2) async {
        let root = URL(fileURLWithPath: skillsRoot.standardizedFileURL.path, isDirectory: true)
        guard permitted(root) else { return }
        roots.insert(root)
        await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            schedule(root) { once.resume() }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { once.resume() }
        }
    }
    private func permitted(_ root: URL) -> Bool {
        if let temporaryRoot {
            let temp = FileManager.default.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath().path + "/"
            return temporaryRoot.path.hasPrefix(temp) && root.path.hasPrefix(temporaryRoot.path + "/")
        }
        return !debugBuild
    }
    private func report(_ value: String) { status = value; onStatus?(value) }
    private func schedule(_ root: URL, forceRefresh: Bool = false, completion: @escaping () -> Void = {}) {
        let generation = self.generation
        let token = generation.current
        let source = self.source, enabled = self.enabled, hook = beforeReconcile
        pending += 1
        report("Canvas skill delivery/cleanup pending.")
        queue.async { [weak self] in
            let current = { generation.matches(token) }
            let result = Result { () throws -> Bool in
                hook?()
                let managed = FileManager.default.fileExists(atPath: root.appendingPathComponent(CanvasSkill.manifestName).path)
                let changed = try CanvasSkill.reconcile(source: source, skillsRoot: root, enabled: enabled, isCurrent: current)
                return changed || (forceRefresh && (enabled || managed))
            }
            Task { @MainActor [weak self] in
                defer { completion() }
                guard let self else { return }
                self.pending -= 1
                if current() {
                    switch result {
                    case .success(let changed):
                        self.failures[root] = nil
                        self.onReconciled?(root, changed, Reconciliation(isCurrent: current))
                    case .failure(let error):
                        self.failures[root] = "Canvas skill delivery/cleanup failed: \(error). Retry by toggling Canvas or reopening a tab."
                    }
                }
                self.report(self.pending > 0 ? "Canvas skill delivery/cleanup pending." : (self.failures.values.first ?? ""))
            }
        }
    }
    private final class Generation: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var current: Int { lock.withLock { value } }
        func advance() { lock.withLock { value += 1 } }
        func matches(_ other: Int) -> Bool { lock.withLock { value == other } }
    }
    private final class ResumeOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?
        init(_ continuation: CheckedContinuation<Void, Never>) { self.continuation = continuation }
        func resume() {
            let pending = lock.withLock { let old = continuation; continuation = nil; return old }
            pending?.resume()
        }
    }
}

/// On >=0.163 the native client and --remote TUI use the SAME account daemon. Forced reload
/// changes the next turn's skill block even on a loaded thread (isolated 0.164 probe).
/// History can retain old text, so CanvasControl must still gate every mutation natively.
@MainActor enum CanvasSkillRefresh {
    @discardableResult
    static func codex(rpc: CodexRPC, shared: Bool, cwds: [String], timeout: Double = 2,
                      isCurrent: () -> Bool = { true }) async -> Bool {
        guard shared, !cwds.isEmpty, isCurrent() else { return false }
        do {
            _ = try await rpc.request("skills/list", ["cwds": Array(Set(cwds)).sorted(), "forceReload": true], timeoutSeconds: timeout)
            return true
        } catch { return false }
    }
}
