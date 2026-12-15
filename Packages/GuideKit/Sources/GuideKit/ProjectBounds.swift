import Darwin
import Foundation

/// Which files an agent may touch with nobody asked: the project's and a temp folder's, less the ones
/// that hold secrets or run as hooks.
///
/// A path is judged by where it leads, after `~`, `..` and the links on disk, and by the names on the
/// way: `notes.txt` may be a link to `~/.zshrc`, and `.env` may be a link to anything.
struct ProjectBounds: Sendable {
    /// All three with their own links followed.
    private let root: String, home: String, temporary: [String], readable: [String]
    /// Each of those as it may be typed, and as it is: `/tmp` is `/private/tmp`.
    private let aliases: [(typed: String, real: String)]

    /// Nil when the project holds the home folder, since then everything is inside the project.
    init?(root: String, home: String, temporary: [String], readable: [String]) {
        guard root.hasPrefix("/"), home.hasPrefix("/"), let realRoot = Self.real(root), let realHome = Self.real(home),
              !Self.holds(realRoot, realHome) else { return nil }
        self.root = realRoot
        self.home = realHome
        self.temporary = temporary.compactMap { Self.real($0) }.filter { $0 != "/" }
        self.readable = readable.compactMap { Self.real($0) }
        aliases = ([root, home] + temporary).compactMap { typed in Self.real(typed).map { (Self.tidy(typed), $0) } }
            .sorted { $0.typed.count > $1.typed.count }
    }

    // MARK: Paths

    /// Whether `path`, typed in `cwd`, is somewhere the agent may read and write.
    func permits(_ path: String, from cwd: String, reading: Bool = false) -> Bool {
        guard let place = place(path, from: cwd), !typedNames(path, from: cwd).contains(where: Self.isPrivate) else { return false }
        // A link to the project or the temp folder itself is as good as its target: `/tmp` is one.
        let spots = ([root] + temporary).contains(place.target) ? [place.target] : [place.entry, place.target]
        return spots.allSatisfy { spot in
            if reading, readable.contains(where: { Self.holds($0, spot) }) { return true }
            guard let area = ([root] + temporary).first(where: { Self.holds($0, spot) }) else { return false }
            return !Self.names(String(spot.dropFirst(area.count))).contains(where: Self.isPrivate)
        }
    }

    func isInProject(_ path: String, from cwd: String) -> Bool {
        permits(path, from: cwd) && (place(path, from: cwd).map { Self.holds(root, $0.target) } ?? false)
    }

    /// Whether deleting `path` takes nothing but part of the project: never the project, its brief or
    /// a folder the project is in. A single file may also go from a temp folder, but not a tree: other
    /// programs keep theirs there too.
    func mayRemove(_ path: String, from cwd: String, recursively: Bool) -> Bool {
        guard permits(path, from: cwd), let place = place(path, from: cwd) else { return false }
        return [place.entry, place.target].allSatisfy { spot in
            guard !Self.holds(spot, root), !Self.names(spot).contains(".guide") else { return false }
            return Self.holds(root, spot) || (!recursively && !temporary.contains(spot))
        }
    }

    /// Where `cd path` ends up. Nil when a link is on the way: `..` then means one place to the shell
    /// and another to the programs it runs.
    func directory(_ path: String, from cwd: String) -> String? {
        guard permits(path, from: cwd), let target = place(path, from: cwd)?.target, let typed = absolute(path, from: cwd).map(Self.tidy) else { return nil }
        let alias = aliases.first { Self.holds($0.typed, typed) }
        return target == alias.map({ Self.tidy($0.real + typed.dropFirst($0.typed.count)) }) ?? typed ? target : nil
    }

    /// The real path of a directory commands may run in.
    func workingDirectory(_ path: String) -> String? {
        path.hasPrefix("/") && permits(path, from: "/") ? Self.real(path) : nil
    }

    func exists(_ path: String, from cwd: String) -> Bool {
        absolute(path, from: cwd).map(FileManager.default.fileExists(atPath:)) ?? false
    }

    private func absolute(_ path: String, from cwd: String) -> String? {
        guard !path.isEmpty, !path.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else { return nil }
        if path.hasPrefix("/") { return path }
        if path == "~" || path.hasPrefix("~/") { return home + path.dropFirst() }
        return "\(cwd)/\(path)"
    }

    /// `entry` is the name itself, which is what `rm` and `mv` act on; `target` is what it leads to.
    private func place(_ path: String, from cwd: String) -> (entry: String, target: String)? {
        guard let path = absolute(path, from: cwd), let entry = Self.real(path, followsLast: false), let target = Self.real(path) else { return nil }
        return (entry, target)
    }

    /// The names the agent wrote, without those that only lead to the project.
    private func typedNames(_ path: String, from cwd: String) -> [String] {
        guard path.hasPrefix("/") || path.hasPrefix("~"), let typed = absolute(path, from: cwd) else { return Self.names(path) }
        let alias = (aliases + aliases.map { ($0.real, $0.real) }).filter { Self.holds($0.0, typed) }.max { $0.0.count < $1.0.count }
        return Self.names(String(typed.dropFirst(alias?.0.count ?? 0)))
    }

    // MARK: Patterns

    /// Whether a pattern can only name permitted files. `onDisk` is for one the shell will expand, where
    /// every file it finds now is looked at too. Otherwise a tool expands it, and may look in hidden files.
    func permits(pattern: String, from cwd: String, onDisk: Bool) -> Bool {
        let parts = pattern.components(separatedBy: "/")
        let start = parts.firstIndex(where: Self.isWild) ?? parts.count
        guard start < parts.count else { return permits(Self.unescaped(pattern), from: cwd) }
        // Without a fixed part it starts where it is typed, and with only the slash at the root.
        let fixed = start == 0 ? "." : Self.unescaped(parts[..<start].joined(separator: "/")) + "/"
        guard permits(fixed, from: cwd) else { return false }
        for part in parts[start...] {
            if part == ".." { return false }
            if Self.isWild(part) ? Self.mayMatchPrivate(part) : Self.isPrivate(Self.unescaped(part)) { return false }
        }
        guard onDisk else { return true }
        if pattern.contains("**"), holdsSecrets(fixed, from: cwd, hidden: true) { return false }
        return permitsMatches(of: pattern, from: cwd, isFirstWild: start == 0)
    }

    /// The folder a pattern starts from, for `rm`, which is judged by what it could take.
    static func fixedPart(of pattern: String) -> String {
        let parts = pattern.components(separatedBy: "/"), start = parts.firstIndex(where: isWild) ?? parts.count
        return start == 0 ? "." : unescaped(parts[..<start].joined(separator: "/")) + "/"
    }

    private func permitsMatches(of pattern: String, from cwd: String, isFirstWild: Bool) -> Bool {
        let escapedCwd = cwd.map { "*?[]\\".contains($0) ? "\\\($0)" : "\($0)" }.joined()
        let isTyped = pattern.hasPrefix("/") || pattern.hasPrefix("~/")
        let full = pattern.hasPrefix("~/") ? home + pattern.dropFirst() : isTyped ? pattern : "\(escapedCwd)/\(pattern)"
        var found = glob_t()
        defer { globfree(&found) }
        let status = glob(full, GLOB_NOSORT, nil, &found)
        if status == GLOB_NOMATCH { return true }
        // A cap, because each match costs a walk of its path on the main thread.
        guard status == 0, found.gl_matchc <= 5000 else { return false }
        for index in 0..<Int(found.gl_matchc) {
            guard let match = found.gl_pathv[index].map({ String(cString: $0) }), permits(match, from: cwd) else { return false }
            // `*` finds a file called `-rf`, and `rm` reads that as an option.
            if isFirstWild, match.dropFirst(cwd.count + 1).hasPrefix("-") { return false }
        }
        return true
    }

    private static func isWild(_ part: String) -> Bool {
        var isEscaped = false
        for c in part {
            if isEscaped { isEscaped = false } else if c == "\\" { isEscaped = true } else if "*?[".contains(c) { return true }
        }
        return false
    }

    private static func unescaped(_ text: String) -> String {
        var result = "", isEscaped = false
        for c in text {
            if c == "\\", !isEscaped { isEscaped = true } else { result.append(c); isEscaped = false }
        }
        return result
    }

    /// Whether a name pattern was written to find private files. A bare `*` was not.
    private static func mayMatchPrivate(_ part: String) -> Bool {
        !part.allSatisfy { $0 == "*" } && samples.contains { fnmatch(part, $0, FNM_CASEFOLD) == 0 }
    }

    // MARK: Trees

    /// Whether a search through `path`, or a copy of it, would take in a secret. `hidden` for one that looks in hidden
    /// files; `git` for one that looks in `.git` as well.
    ///
    /// Installed packages are passed over. They carry test certificates of their own, and everybody has them.
    func holdsSecrets(_ path: String, from cwd: String, hidden: Bool, git: Bool = false) -> Bool {
        guard let top = place(path, from: cwd)?.target else { return true }
        let keys: [URLResourceKey] = [.isSymbolicLinkKey]
        guard let walk = FileManager.default.enumerator(at: URL(fileURLWithPath: top), includingPropertiesForKeys: keys,
                                                        options: hidden ? [] : [.skipsHiddenFiles]) else { return true }
        var seen = 0
        for case let url as URL in walk {
            let name = url.lastPathComponent
            seen += 1
            if seen > 20_000 { return true }
            if ["node_modules", ".venv", "venv"].contains(name) || (name == ".git" && !git) { walk.skipDescendants(); continue }
            if name == ".git" || Self.isSecret(name) { return true }
            // Some searches follow links, and then read whatever they lead to.
            if (try? url.resourceValues(forKeys: Set(keys)))?.isSymbolicLink ?? true, !permits(url.path, from: cwd) { return true }
        }
        return false
    }

    // MARK: Names

    private static let secretNames: Set<String> = [
        ".git-credentials", ".ssh", ".aws", ".azure", ".gnupg", ".kube", ".docker", ".netrc", ".npmrc", ".yarnrc.yml", ".pypirc", ".pgpass", ".htpasswd",
        ".dev.vars", ".secrets", "credentials", "credentials.json", "secrets.json",
    ]
    /// Files that run by themselves, or say what an agent may do. No secret, so a search may pass through.
    private static let guardedNames: Set<String> = [
        ".git", ".gitconfig", ".husky", ".githooks", ".yarnrc", ".claude", ".codex", ".grok", ".gemini", ".opencode", ".mcp.json", "opencode.json",
        "opencode.jsonc", ".vercel", ".direnv", ".zshrc", ".zshenv", ".zprofile", ".bashrc", ".bash_profile", ".profile",
        // The person's word that the brief is right. An agent that writes it has confirmed its own.
        "direction.confirmed.json",
    ]
    private static let secretSuffixes = [".pem", ".key", ".p8", ".p12", ".pfx", ".jks", ".keystore", ".keychain-db"]
    /// One name for each rule, to try a pattern on. Not the plain names: `*.json` is after source files.
    private static let samples = secretNames.union(guardedNames).filter { $0.hasPrefix(".") } + [".env", ".env.local", "id_rsa", "id_ed25519"] + secretSuffixes.map { "server\($0)" }

    private static func isPrivate(_ name: String) -> Bool { guardedNames.contains(name.lowercased()) || isSecret(name) }

    private static func isSecret(_ name: String) -> Bool {
        // The disk does not tell `.ENV` from `.env`.
        let name = name.lowercased()
        if name == ".env.example" { return false }
        return name.hasPrefix(".env") || name.hasPrefix("id_") || secretNames.contains(name) || secretSuffixes.contains(where: name.hasSuffix)
    }

    private static func names(_ path: String) -> [String] { path.split(separator: "/").map(String.init) }

    // MARK: Plumbing

    private static func holds(_ folder: String, _ path: String) -> Bool { folder == "/" || path == folder || path.hasPrefix(folder + "/") }

    /// `.` and `..` taken out by name alone, as `cd` does it.
    private static func tidy(_ path: String) -> String {
        var names: [String] = []
        for name in Self.names(path) where name != "." {
            if name == ".." { _ = names.popLast() } else { names.append(name) }
        }
        return "/" + names.joined(separator: "/")
    }

    /// `path` with every link followed, whether or not the end of it exists yet. `realpath` gives up at
    /// the first missing name, and the file an agent is about to write is always missing.
    private static func real(_ path: String, followsLast: Bool = true) -> String? {
        var pending = Array(names(path).filter { $0 != "." }.reversed()), result: [String] = [], links = 0
        while let name = pending.popLast() {
            if name == "." { continue }
            if name == ".." { _ = result.popLast(); continue }
            let candidate = "/" + (result + [name]).joined(separator: "/")
            guard followsLast || !pending.isEmpty, let target = try? FileManager.default.destinationOfSymbolicLink(atPath: candidate) else {
                result.append(name)
                continue
            }
            links += 1
            guard links <= 40 else { return nil }
            if target.hasPrefix("/") { result = [] }
            pending += names(target).reversed()
        }
        return "/" + result.joined(separator: "/")
    }
}
