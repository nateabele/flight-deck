import Foundation
import Darwin

/// Read-only, bounded access to one project directory, for TypeScript discovery.
///
/// Native code authorizes and bounds; it never interprets what it reads. Tokens, components,
/// assets, provenance and hashes are the TS engine's job. Every call re-checks the caller's
/// authority, resolves the path one component at a time without following any symlink,
/// refuses anything but regular files and directories, and spends from a per-instance budget
/// (one instance per engine lease). There is no write, create, rename or delete here.
@MainActor final class CanvasProjectAccess {
    struct Limits {
        var maxFileBytes = 1 << 20
        var maxListEntries = 1000
        var maxReads = 512
        var maxTotalBytes = 16 << 20
        var maxPathBytes = 1024
        var maxComponents = 32
        /// A project build is many more and larger files than discovery reads.
        static let adapter = Limits(maxFileBytes: 8 << 20, maxListEntries: 1000, maxReads: 4096, maxTotalBytes: 128 << 20, maxPathBytes: 1024, maxComponents: 32)
    }
    /// `modified` is milliseconds since the epoch, so TS can tell an unchanged file without reading it.
    /// Deterministic seams for filesystem races. Production leaves them nil.
    struct Hooks {
        var afterRootResolved: ((String) -> Void)?
        var afterStat: ((String) -> Void)?
        init(afterRootResolved: ((String) -> Void)? = nil, afterStat: ((String) -> Void)? = nil) { self.afterRootResolved = afterRootResolved; self.afterStat = afterStat }
    }
    struct Entry: Equatable { let name: String; let kind: String; let size: Int64; let modified: Int64 }
    private let rootProvider: () -> URL?
    private let limits: Limits
    private let authorize: () throws -> Void
    private let hooks: Hooks
    private let prefix: String
    private var reads = 0
    private var totalBytes = 0
    /// `prefix` confines every call to a subfolder of the project (a build output), through the same
    /// no-follow walk. `authorize` throws unless Canvas is enabled and the originating tab still lives in the
    /// canvas's project. `root` is resolved on every call, because the project can go away.
    init(root: @escaping () -> URL?, limits: Limits = Limits(), hooks: Hooks = Hooks(), prefix: String = "", authorize: @escaping () throws -> Void) {
        self.rootProvider = root; self.limits = limits; self.hooks = hooks; self.prefix = prefix; self.authorize = authorize
    }
    private func refuse(_ code: String, _ message: String) -> CanvasControlError { CanvasControlError(code: code, message: message) }

    func read(_ path: String) throws -> Data {
        try authorize()
        let parts = try components(prefix, allowEmpty: true) + components(path, allowEmpty: false)
        let fd = try open(parts, directory: false)
        defer { close(fd) }
        var status = stat()
        guard fstat(fd, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG else { throw refuse("project_not_regular", "Only regular project files can be read.") }
        hooks.afterStat?(path)
        let size = Int(status.st_size)
        guard size <= limits.maxFileBytes else { throw refuse("project_too_large", "Project file exceeds \(limits.maxFileBytes) bytes.") }
        let remaining = max(0, limits.maxTotalBytes - totalBytes)
        guard reads < limits.maxReads, size <= remaining else { throw refuse("project_limit", "Project read budget is spent for this canvas engine.") }
        var data = Data(capacity: size)
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 { throw refuse("project_unreadable", "Project file could not be read.") }
            if count == 0 { break }
            data.append(contentsOf: buffer[0..<count])
            // A file that grew while it was read is still bounded by the per-file cap.
            if data.count > limits.maxFileBytes { throw refuse("project_too_large", "Project file exceeds \(limits.maxFileBytes) bytes.") }
            // The budget covers the bytes actually read, whatever the metadata said. A refused read spends nothing.
            if data.count > remaining { throw refuse("project_limit", "Project read budget is spent for this canvas engine.") }
        }
        reads += 1; totalBytes += data.count
        return data
    }

    func list(_ path: String) throws -> [Entry] {
        try authorize()
        let parts = try components(prefix, allowEmpty: true) + components(path, allowEmpty: true)
        let fd = try open(parts, directory: true)
        guard let directory = fdopendir(fd) else { close(fd); throw refuse("project_unreadable", "Project directory could not be read.") }
        defer { closedir(directory) }
        let directoryFD = dirfd(directory)
        var entries: [Entry] = []
        while let item = readdir(directory) {
            let name = withUnsafePointer(to: &item.pointee.d_name) { $0.withMemoryRebound(to: CChar.self, capacity: 1024) { String(cString: $0) } }
            if name == "." || name == ".." || Self.denied(name) { continue }
            var status = stat()
            guard fstatat(directoryFD, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let kind: String, size: Int64
            switch status.st_mode & S_IFMT {
            case S_IFREG: kind = "file"; size = Int64(status.st_size)
            case S_IFDIR: kind = "directory"; size = 0
            case S_IFLNK: kind = "symlink"; size = 0
            default: kind = "other"; size = 0
            }
            let modified = Int64(status.st_mtimespec.tv_sec) * 1000 + Int64(status.st_mtimespec.tv_nsec) / 1_000_000
            entries.append(Entry(name: name, kind: kind, size: size, modified: max(0, modified)))
            if entries.count > limits.maxListEntries { throw refuse("project_limit", "Project directory has more than \(limits.maxListEntries) entries.") }
        }
        return entries.sorted { $0.name < $1.name }
    }

    /// Relative, no `.`/`..`/empty components, bounded. Nothing else is ever joined to the root.
    private func components(_ path: String, allowEmpty: Bool) throws -> [String] {
        let bad = refuse("project_path", "Project paths must be relative, without '.', '..' or empty parts.")
        guard path.utf8.count <= limits.maxPathBytes, !path.utf8.contains(0), !path.hasPrefix("/"), !path.contains("\\") else { throw bad }
        if path.isEmpty { guard allowEmpty else { throw bad }; return [] }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count <= limits.maxComponents, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { throw bad }
        return parts
    }

    private var authorizedRoot: (path: String, device: dev_t, inode: ino_t)?
    /// Resolves the root once, then opens it from `/` one component at a time with O_NOFOLLOW. A configured
    /// alias is followed exactly once, by `realpath`. A link substituted for the root or any ancestor after
    /// that fails the open, and a different directory at the same path fails the identity check against the
    /// device and inode recorded when this canvas's access first opened it.
    private func openRoot() throws -> Int32 {
        guard let url = rootProvider(), let resolved = realpath(url.path, nil) else { throw refuse("project_unavailable", "The canvas's project folder is not available.") }
        let path = String(cString: resolved); free(resolved)
        hooks.afterRootResolved?(path)
        var fd = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw refuse("project_unavailable", "The canvas's project folder is not available.") }
        for name in path.split(separator: "/") {
            let next = openat(fd, String(name), O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
            let code = errno
            close(fd)
            guard next >= 0 else { throw code == ELOOP || code == ENOTDIR ? refuse("project_symlink", "The project folder changed while it was being opened.") : refuse("project_unavailable", "The canvas's project folder is not available.") }
            fd = next
        }
        var status = stat()
        guard fstat(fd, &status) == 0 else { close(fd); throw refuse("project_unavailable", "The canvas's project folder is not available.") }
        if let known = authorizedRoot, known.path == path {
            guard known.device == status.st_dev, known.inode == status.st_ino else { close(fd); throw refuse("project_unavailable", "The project folder was replaced since this canvas opened it.") }
        } else { authorizedRoot = (path, status.st_dev, status.st_ino) }
        return fd
    }

    /// Walks from a directory handle on the resolved root, one component at a time. Each step
    /// classifies the entry without following links, then opens it with O_NOFOLLOW so a swap
    /// after the check cannot redirect the walk.
    private func open(_ parts: [String], directory: Bool) throws -> Int32 {
        var fd = try openRoot()
        for (index, name) in parts.enumerated() {
            let last = index == parts.count - 1
            guard !Self.denied(name) else { close(fd); throw refuse("project_denied", "That project path is not available to Canvas.") }
            var status = stat()
            guard fstatat(fd, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else {
                let code = errno; close(fd)
                throw code == ENOENT ? refuse("project_not_found", "No such project file.") : refuse("project_unreadable", "Project path could not be read.")
            }
            let type = status.st_mode & S_IFMT
            if type == S_IFLNK { close(fd); throw refuse("project_symlink", "Symbolic links are never followed.") }
            let wantDirectory = !last || directory
            // Regular files and directories only; a FIFO or device is never opened.
            guard type == (wantDirectory ? S_IFDIR : S_IFREG) else { close(fd); throw refuse("project_not_regular", "Only regular project files and folders are available.") }
            let next = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | (wantDirectory ? O_DIRECTORY : 0))
            let code = errno
            close(fd)
            guard next >= 0 else { throw code == ELOOP ? refuse("project_symlink", "Symbolic links are never followed.") : refuse("project_unreadable", "Project path could not be opened.") }
            fd = next
        }
        return fd
    }

    /// Credentials and repository internals are not design inputs.
    static func denied(_ name: String) -> Bool {
        let lower = name.lowercased()
        if [".git", ".ssh", ".aws", ".gnupg", ".npmrc", ".netrc", ".pypirc", ".docker", ".kube"].contains(lower) { return true }
        if lower == ".env" || lower.hasPrefix(".env.") || lower.hasPrefix("id_rsa") || lower.hasPrefix("id_ed25519") || lower.hasPrefix("id_ecdsa") { return true }
        return ["pem", "key", "p12", "pfx", "keychain", "keystore", "jks"].contains((lower as NSString).pathExtension)
    }
}
