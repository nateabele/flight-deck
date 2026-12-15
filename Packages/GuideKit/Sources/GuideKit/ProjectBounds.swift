import Darwin
import Foundation

/// Which files an agent may touch with nobody asked: the project's and a temp folder's, less the ones
/// that hold secrets, run as hooks or decide what may be merged.
///
/// A path is judged by where it leads, after the links on disk, and by the names on the way: `notes.txt`
/// may be a link to `~/.zshrc`, and `.env` may be a link to anything.
struct ProjectBounds: Sendable {
    /// All in the disk's own spelling (`real`).
    private let root: String, temporary: [String], readable: [String]

    /// Nil when the project is, or holds, the home folder, since then everything is inside the project.
    init?(root: String, home: String, temporary: [String], readable: [String]) {
        guard root.hasPrefix("/"), home.hasPrefix("/"), let realRoot = Self.real(root), let realHome = Self.real(home),
              let rootID = Self.identity(realRoot), !Self.holds(realRoot, realHome),
              // And by device and inode, for a second mount of the same disk: its paths share no text.
              !(Self.foldersAbove(realHome) + [realHome]).contains(where: { Self.identity($0) == rootID }) else { return nil }
        self.root = realRoot
        self.temporary = temporary.compactMap(Self.real).filter { $0 != "/" }
        self.readable = readable.compactMap(Self.real)
    }

    // MARK: Paths

    func permits(_ path: String, from cwd: String, writing: Bool) -> Bool {
        guard let place = place(path, from: cwd), !Self.isPrivate(typedNames(path), writing: writing) else { return false }
        // A link to the project or the temp folder itself is as good as its target: `/tmp` is one.
        let spots = ([root] + temporary).contains(place.target) ? [place.target] : [place.entry, place.target]
        return spots.allSatisfy { spot in
            if !writing, readable.contains(where: { Self.holds($0, spot) }) { return true }
            guard let area = ([root] + temporary).first(where: { Self.holds($0, spot) }) else { return false }
            return !Self.isPrivate(Self.names(String(spot.dropFirst(area.count))), writing: writing)
        }
    }

    /// For commands: not a temp folder, where other programs write too, and always as if the path were
    /// written to, since most commands do.
    func isInProject(_ path: String, from cwd: String) -> Bool {
        guard permits(path, from: cwd, writing: true), let target = place(path, from: cwd)?.target, Self.holds(root, target) else { return false }
        return !(Self.names(path) + Self.names(String(target.dropFirst(root.count)))).contains { Self.folded($0) == ".guide" }
    }

    /// Whether `folder`, as another program names it, is the project's own or inside it.
    func holds(folder: String) -> Bool { Self.real(folder).map { Self.holds(root, $0) } ?? false }

    /// The folders that hold the project, for tools that look for their settings there too.
    var foldersAbove: [String] { Self.foldersAbove(root) }

    /// `entry` is the name itself, and `target` is what it leads to. Nil for a path with `..` in it: after
    /// a link, some programs take that by name and others by what is on the disk.
    private func place(_ path: String, from cwd: String) -> (entry: String, target: String)? {
        guard !path.isEmpty, !path.hasPrefix("~"), Self.isLegible(path), !Self.names(path).contains("..") else { return nil }
        let full = path.hasPrefix("/") ? path : "\(cwd)/\(path)"
        let names = Self.names(full).filter { $0 != "." }
        guard let target = Self.real(full), let folder = Self.real(Self.path(names.dropLast())) else { return nil }
        return (Self.path(Self.names(folder) + names.suffix(1)), target)
    }

    /// Without control characters, or a `/` that Swift takes together with the accent behind it: to the disk
    /// that is a `/` like any other, and `hasPrefix` and `split` would not see it.
    private static func isLegible(_ path: String) -> Bool {
        !path.unicodeScalars.contains { $0.properties.generalCategory == .control } && path.count { $0 == "/" } == path.utf8.count { $0 == UInt8(ascii: "/") }
    }

    /// The names the agent wrote, without those that only lead to the project.
    private func typedNames(_ path: String) -> [String] {
        let names = Self.names(path), areas = [root] + temporary + readable
        guard path.hasPrefix("/") else { return names }
        let count = (0...names.count).first { Self.real(Self.path(names.prefix($0))).map(areas.contains) ?? false }
        return Array(names.dropFirst(count ?? 0))
    }

    // MARK: Patterns

    /// Whether a name pattern stays in the project, and was not written to find private files.
    func permits(pattern: String, from cwd: String) -> Bool {
        // What `\` does differs from one tool to the next.
        guard !pattern.contains("\\"), Self.isLegible(pattern) else { return false }
        let parts = pattern.components(separatedBy: "/")
        guard let start = parts.firstIndex(where: Self.isWild) else { return permits(pattern, from: cwd, writing: false) }
        // Without a fixed part it starts where it is typed, and with only the slash at the root.
        let fixed = start == 0 ? "." : parts[..<start].joined(separator: "/") + "/"
        return permits(fixed, from: cwd, writing: false) && !parts[start...].contains { part in
            part == ".." || Self.isPrivate([part], writing: false) || Self.isWild(part) && Self.mayMatchPrivate(part)
        }
    }

    private static func isWild(_ part: String) -> Bool { part.contains { "*?[".contains($0) } }

    /// A bare `*` was not written to find anything.
    private static func mayMatchPrivate(_ part: String) -> Bool {
        !part.allSatisfy { $0 == "*" } && samples.contains { fnmatch(part, $0, FNM_CASEFOLD) == 0 }
    }

    /// Whether a pattern fits files in `.git`. Its `config` can carry the password of a remote.
    static func fitsGitFiles(_ pattern: String) -> Bool {
        fnmatch(pattern.components(separatedBy: "/").last ?? "", "config", FNM_CASEFOLD) == 0
    }

    // MARK: Trees

    /// Whether a search through `path` would print a secret. `git` for one that looks in `.git` as well.
    ///
    /// **Hidden and ignored files count**, because the searches do read them: grok's as soon as it is given
    /// a `glob` (probed on 1.0.30), and OpenCode's always reads hidden ones (1.18.34). Installed packages
    /// are passed over: they are public, carry test certificates of their own, and everybody has them.
    func holdsSecrets(_ path: String, from cwd: String, git: Bool) -> Bool {
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey]
        guard let top = place(path, from: cwd)?.target,
              let walk = FileManager.default.enumerator(at: URL(fileURLWithPath: top), includingPropertiesForKeys: Array(keys)) else { return true }
        var seen = 0
        for case let url as URL in walk {
            let name = url.lastPathComponent
            seen += 1
            if seen > 20_000 { return true }
            // Some searches follow links, and then read whatever they lead to.
            if (try? url.resourceValues(forKeys: keys))?.isSymbolicLink ?? true, !permits(url.path, from: cwd, writing: false) { return true }
            if ["node_modules", ".venv", "venv"].contains(name) || (name == ".git" && !git) { walk.skipDescendants(); continue }
            if name == ".git" || Self.isSecret(name) { return true }
        }
        return false
    }

    // MARK: Names

    private static let secretNames: Set<String> = [
        ".git-credentials", ".ssh", ".aws", ".azure", ".gnupg", ".kube", ".docker", ".netrc", ".npmrc", ".yarnrc.yml", ".pypirc", ".pgpass", ".htpasswd",
        ".dev.vars",
    ]
    /// Files that run by themselves, or say what an agent may do. No secret, so a search may pass through.
    private static let guardedNames: Set<String> = [
        ".git", ".gitconfig", ".husky", ".githooks", ".yarnrc", ".claude", ".codex", ".grok", ".gemini", ".opencode", ".mcp.json", "opencode.json",
        "opencode.jsonc", ".vercel", ".direnv", ".zshrc", ".zshenv", ".zprofile", ".bashrc", ".bash_profile", ".profile",
        // The person's word that the brief is right. An agent that writes it has confirmed its own.
        "direction.confirmed.json",
    ]
    private static let secretSuffixes = [".env", ".pem", ".key", ".p8", ".p12", ".pfx", ".jks", ".keystore", ".keychain-db"]
    private static let secretParts = ["secret", "credentials", "serviceaccount", "kubeconfig", ".tfstate"]
    /// One name for each rule, to try a pattern on. Not the plain names: `*.json` is after source files.
    private static let samples = secretNames.union(guardedNames).filter { $0.hasPrefix(".") } + [".env", ".env.local", "id_rsa", "id_ed25519"] + secretSuffixes.map { "server\($0)" }

    private static func isPrivate(_ names: [String], writing: Bool) -> Bool {
        names.contains { isDisguised($0) || isSecret($0) || guardedNames.contains(folded($0)) || (writing && isGate(folded($0))) }
    }

    static func isSecret(_ name: String) -> Bool {
        let name = folded(name)
        if name == ".env.example" { return false }
        let letters = name.filter { $0 != "-" && $0 != "_" }   // `service-account.json`
        return name.hasPrefix(".env") || name.hasPrefix("id_") || secretNames.contains(name)
            || secretSuffixes.contains(where: name.hasSuffix) || secretParts.contains(where: letters.contains)
    }

    /// What checks the work before it goes in. Reading it is fine. The whole of `.github`, because a
    /// workflow runs the actions kept beside it.
    private static func isGate(_ name: String) -> Bool {
        name == ".github" || name.hasPrefix("lefthook") || name.hasPrefix(".lefthook") || name.hasPrefix(".pre-commit-config.")
    }

    /// `name` as the disk compares it, and a little further. APFS takes `.huſky` for `.husky` and `ﬁ` for
    /// `fi`, so comparing in lower case alone let an agent write the hooks.
    private static func folded(_ name: String) -> String {
        var name = name
        name.unicodeScalars.removeAll { $0.properties.isDefaultIgnorableCodePoint }
        return name.uppercased().precomposedStringWithCompatibilityMapping.lowercased()
    }

    /// Whether a letter of `name` could be taken for an ASCII one. Hardly anybody names a file that way, and
    /// a program may fold it in a way that `folded` does not know. `é` and `日` stay themselves.
    private static func isDisguised(_ name: String) -> Bool {
        name.unicodeScalars.contains { c in
            guard !c.isASCII else { return false }
            return c.properties.isDefaultIgnorableCodePoint || [String(c), c.properties.lowercaseMapping, c.properties.uppercaseMapping].contains {
                $0.precomposedStringWithCompatibilityMapping.unicodeScalars.contains(where: \.isASCII)
            }
        }
    }

    // MARK: The disk

    static func names(_ path: String) -> [String] { path.utf8.split(separator: UInt8(ascii: "/")).map { String(decoding: $0, as: UTF8.self) } }
    private static func path(_ names: some Sequence<String>) -> String { "/" + names.joined(separator: "/") }
    private static func holds(_ folder: String, _ path: String) -> Bool { folder == "/" || path == folder || path.hasPrefix(folder + "/") }

    private static func foldersAbove(_ path: String) -> [String] {
        let names = names(path)
        return names.indices.map { Self.path(names[..<$0]) }
    }

    private static func identity(_ path: String) -> [UInt64]? {
        var info = stat()
        return stat(path, &info) == 0 ? [UInt64(bitPattern: Int64(info.st_dev)), info.st_ino] : nil
    }

    /// `path` with every link followed and spelled as the disk spells it, whether or not the end of it
    /// exists yet. `realpath` gives up at the first missing name, and the file an agent is about to write
    /// is always missing. It also keeps `/System/Volumes/Data/Users/x` apart from `/Users/x`, and those are
    /// one folder.
    private static func real(_ path: String) -> String? {
        var pending = Array(names(path).reversed()), known: [String] = [], links = 0
        while let name = pending.popLast() {
            if name == "." { continue }
            if name == ".." { _ = known.popLast(); continue }
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: self.path(known + [name])) else {
                known.append(name)
                continue
            }
            links += 1
            guard links <= 40 else { return nil }
            if target.hasPrefix("/") { known = [] }
            pending += names(target).reversed()
        }
        var missing: [String] = []
        while true {
            switch spelled(self.path(known)) {
            case .success(let there): return self.path(names(there) + missing.reversed())
            // Anything else is there, and not to be looked at.
            case .failure(let error) where [.ENOENT, .ENOTDIR].contains(error.code) && !known.isEmpty: missing.append(known.removeLast())
            case .failure: return nil
            }
        }
    }

    private static func spelled(_ path: String) -> Result<String, POSIXError> {
        func failure() -> Result<String, POSIXError> { .failure(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)) }
        let file = open(path, O_EVTONLY | O_CLOEXEC)
        guard file >= 0 else { return failure() }
        defer { close(file) }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(file, F_GETPATH_NOFIRMLINK, &buffer) == 0 else { return .failure(POSIXError(.EIO)) }
        return .success(String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self))
    }
}
