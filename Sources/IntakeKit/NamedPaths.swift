import Foundation

/// Files and folders an intake's request names outside its project. Planning reads the project
/// and the intake's own files only, so a request that says "see ~/Notes/context.md" sent the
/// first round asking for an attachment. Submission refuses such a request unless the human
/// allows those paths, read-only (`Intake.namedPaths`).
public enum NamedPaths {
    /// Code of the refusal, on the wire and in the CLI's `--json`.
    public static let refusalCode = "named_paths_outside"

    /// Code of the refusal for a path that is never granted, on the wire and in the CLI's `--json`.
    public static let deniedCode = "named_path_denied"
    /// Code when a path could not be looked at in time (a stalled network volume): nothing is guessed.
    public static let uncheckedCode = "named_path_unchecked"

    /// Top-level folders whose grant would be the whole disk or a whole account; the container
    /// runtimes refuse to mount them, and naming one is never a file reference. The user's home
    /// folder and every folder above it are added at use (`isTooBroad`).
    private static let tooBroad: Set<String> = ["/", "/Users", "/Volumes", "/dev", "/private"]

    /// Folders and files under the home folder that hold credentials or Flight Deck's own state.
    /// Never granted, even with the human's yes: a request that names one (or a folder holding one)
    /// is refused with the reason.
    static let denied: [(path: String, label: String)] = [
        (".ssh", "your SSH keys"), (".aws", "your AWS credentials"), (".gnupg", "your GPG keys"),
        (".config/gh", "your GitHub CLI login"), (".docker", "your Docker credentials"), (".kube", "your Kubernetes credentials"),
        (".netrc", "your stored network logins"), ("Library/Keychains", "your keychains"),
        ("Library/Preferences", "your apps' preferences"), ("Library/Cookies", "your browser cookies"),
        ("Library/Application Support/Flight Deck", "Flight Deck's own data"),
    ]

    public struct Denial: Equatable, Sendable {
        public var path: String
        public var reason: String
        public init(path: String, reason: String) { self.path = path; self.reason = reason }
    }

    /// What a request names outside its project, sorted by what can be done with it.
    public struct Detection: Equatable, Sendable {
        /// Existing, grantable paths outside the project, in the order named.
        public var outside: [String] = []
        /// Paths that are never granted, with why.
        public var denied: [Denial] = []
        /// Paths that could not be looked at in time: refused rather than guessed at.
        public var unchecked: [String] = []
        public init(outside: [String] = [], denied: [Denial] = [], unchecked: [String] = []) {
            self.outside = outside; self.denied = denied; self.unchecked = unchecked
        }
        public var isEmpty: Bool { outside.isEmpty && denied.isEmpty && unchecked.isEmpty }
    }

    /// Whether `path` is the user's home, or a folder above it: granting it would grant the account.
    static func isTooBroad(_ path: String, home: String) -> Bool {
        let home = real(home)
        return tooBroad.contains(path) || path == home || home.hasPrefix(path + "/")
    }

    /// Why `path` is never granted: it is, is inside, or holds one of `denied`'s; nil when it may be.
    public static func denial(of path: String, home: String = NSHomeDirectory()) -> Denial? {
        let resolved = real(path)
        let homes = Set([home, real(home)])
        for entry in denied {
            for h in homes {
                let folder = h + "/" + entry.path
                for candidate in Set([folder, real(folder)]) where
                    resolved == candidate || resolved.hasPrefix(candidate + "/") || candidate.hasPrefix(resolved + "/") {
                    return Denial(path: resolved, reason: entry.label)
                }
            }
        }
        return nil
    }

    /// Characters a path stops at: whitespace, quotes, backticks and the closers of a markdown
    /// link, code span or angle bracket.
    private static let terminators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "`\"'<>()[]{}|"))
    /// Characters a path can start after: a path glued to a word (`and/or`, `https://host/x`) is not one.
    private static let openers = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "`\"'<>([{=,;*|"))
    private static let trailing = CharacterSet(charactersIn: ".,;:!?*")

    /// The real paths the request names that exist, are not the project or inside it, and are
    /// not too broad or denied to grant — in the order named, each once. A path that does not
    /// exist (`/api/v1/users`), and any relative one, is no file reference we could grant.
    public static func outside(intent: String, project: String, home: String = NSHomeDirectory()) -> [String] {
        check(intent: intent, project: project, home: home).outside
    }

    /// The whole answer, on this thread: `exists` is the file check and `mounted` says whether a
    /// path under `/Volumes` or `/net` is on a mounted volume (one that is not is skipped, as
    /// looking at it can stall). `checkBounded` is the one that must not hold up the main actor.
    public static func check(
        intent: String, project: String, home: String = NSHomeDirectory(),
        exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        mounted: (String) -> Bool = isMounted
    ) -> Detection {
        let cands = candidates(in: intent)
        return assemble(cands, project: project, home: home,
                        resolutions: Dictionary(cands.map { ($0, resolve($0, home: home, exists: exists, mounted: mounted)) },
                                                uniquingKeysWith: { first, _ in first }))
    }

    /// `check` off the calling thread, within `timeout`: a path still being looked at when time
    /// runs out is `unchecked`, so a stalled network volume costs a sentence, not a frozen window.
    public static func checkBounded(
        intent: String, project: String, home: String = NSHomeDirectory(), timeout: TimeInterval = 2,
        exists: @escaping @Sendable (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        mounted: @escaping @Sendable (String) -> Bool = isMounted
    ) async -> Detection {
        let cands = candidates(in: intent)
        let progress = Progress()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Detection, Never>) in
            let once = Once()
            func finish() {
                guard once.first() else { return }
                let resolutions = progress.snapshot()
                var detection = assemble(cands.filter { resolutions[$0] != nil }, project: project, home: home, resolutions: resolutions.mapValues { $0 })
                detection.unchecked = cands.filter { resolutions[$0] == nil }.map { expand($0, home: home) }.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
                continuation.resume(returning: detection)
            }
            DispatchQueue.global(qos: .userInitiated).async {
                for c in cands { progress.set(c, resolve(c, home: home, exists: exists, mounted: mounted)) }
                finish()
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout) { finish() }
        }
    }

    private final class Progress: @unchecked Sendable {
        private let lock = NSLock()
        private var done: [String: String?] = [:]
        func set(_ candidate: String, _ resolution: String?) { lock.lock(); done[candidate] = .some(resolution); lock.unlock() }
        func snapshot() -> [String: String?] { lock.lock(); defer { lock.unlock() }; return done }
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var fired = false
        func first() -> Bool { lock.lock(); defer { lock.unlock() }; if fired { return false }; fired = true; return true }
    }

    /// The real path `candidate` names, when something is there and it can be looked at safely.
    private static func resolve(_ candidate: String, home: String, exists: (String) -> Bool, mounted: (String) -> Bool) -> String? {
        guard let path = existing(candidate, home: home, exists: exists, mounted: mounted) else { return nil }
        return real(path)
    }

    private static func assemble(_ cands: [String], project: String, home: String, resolutions: [String: String?]) -> Detection {
        let root = real(project)
        var seen = Set<String>()
        var detection = Detection()
        for candidate in cands {
            guard let entry = resolutions[candidate], let resolved = entry else { continue }
            guard !isTooBroad(resolved, home: home), !resolved.hasPrefix("/dev/"),
                  resolved != root, !resolved.hasPrefix(root + "/"),
                  seen.insert(resolved).inserted else { continue }
            if let denial = denial(of: resolved, home: home) { detection.denied.append(Denial(path: resolved, reason: denial.reason)) }
            else { detection.outside.append(resolved) }
        }
        return detection
    }

    /// Absolute and `~/` paths as written, trailing punctuation removed. Not yet checked on disk.
    static func candidates(in text: String) -> [String] {
        var found: [String] = []
        let scalars = Array(text.unicodeScalars)
        var i = 0
        while i < scalars.count {
            let scalar = scalars[i]
            let startsPath = scalar == "/" || (scalar == "~" && i + 1 < scalars.count && scalars[i + 1] == "/")
            let atBoundary = i == 0 || openers.contains(scalars[i - 1])
            guard startsPath, atBoundary else { i += 1; continue }
            var j = i
            while j < scalars.count, !terminators.contains(scalars[j]) { j += 1 }
            var token = String(String.UnicodeScalarView(scalars[i..<j]))
            while let last = token.unicodeScalars.last, trailing.contains(last), token.count > 1 { token.removeLast() }
            if token.count > 1 { found.append(token) }
            i = max(j, i + 1)
        }
        return found
    }

    private static func expand(_ candidate: String, home: String) -> String {
        candidate.hasPrefix("~/") ? home + String(candidate.dropFirst(1)) : candidate
    }

    /// `candidate` made absolute, if something is there: as written, or without a `:line` or
    /// `:line:column` suffix (`Sources/x.swift:42`). A path on a volume that is not mounted is
    /// nothing: looking at it could stall.
    private static func existing(_ candidate: String, home: String, exists: (String) -> Bool, mounted: (String) -> Bool) -> String? {
        let expanded = expand(candidate, home: home)
        var options = [expanded]
        if let range = expanded.range(of: #"(:\d+){1,2}$"#, options: .regularExpression) {
            options.append(String(expanded[..<range.lowerBound]))
        }
        return options.first { mounted($0) && exists($0) }
    }

    /// Whether `path` is somewhere that can be looked at without waiting on a volume: anything
    /// outside `/Volumes` and `/net`, and under those only a mount point (or a link, like the
    /// boot volume's) the system lists now.
    public static func isMounted(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 2, parts[0] == "Volumes" || parts[0] == "net" else { return true }
        let volume = "/" + parts[0] + "/" + parts[1]
        if parts[0] == "Volumes" {
            var info = stat()
            if lstat(volume, &info) == 0, (info.st_mode & S_IFMT) == S_IFLNK { return true }
        }
        return mountPoints().contains(volume)
    }

    private static func mountPoints() -> Set<String> {
        var list: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&list, MNT_NOWAIT)
        guard count > 0, let list else { return [] }
        return Set((0..<Int(count)).map { i in withUnsafePointer(to: list[i].f_mntonname) { $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) } } })
    }

    static func real(_ path: String) -> String {
        // realpath(3), not Foundation's `resolvingSymlinksInPath`, which drops the `/private` of
        // `/private/var` and so names a folder differently from the sandbox and the mounts.
        guard let resolved = realpath(path, nil) else { return URL(fileURLWithPath: path).standardizedFileURL.path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// `paths` split into the folders to share and the single files, by what is on disk now.
    /// A denied or too-broad path is dropped here, whatever was stored: this is the grant, and it is
    /// made for every runtime from this list.
    public static func split(_ paths: [String], home: String = NSHomeDirectory()) -> (folders: [URL], files: [URL]) {
        var folders: [URL] = [], files: [URL] = []
        for path in paths where grantable(path, home: home) {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue { folders.append(URL(fileURLWithPath: path, isDirectory: true)) }
            else { files.append(URL(fileURLWithPath: path)) }
        }
        return (folders, files)
    }

    /// Whether `path` may be granted at all, on any runtime.
    public static func grantable(_ path: String, home: String = NSHomeDirectory()) -> Bool {
        !isTooBroad(real(path), home: home) && denial(of: path, home: home) == nil
    }

    /// `urls` without the denied ones: what a runtime may mount or allow, whatever it was handed.
    public static func grantable(urls: [URL], home: String = NSHomeDirectory()) -> [URL] {
        urls.filter { denial(of: $0.path, home: home) == nil }
    }

    /// The line a refusal ends with: the paths as a JSON array, for a client that must send them back.
    public static let pathsLinePrefix = "paths: "

    /// The refusal's sentence: each path, then how to resubmit, then the paths machine-readably
    /// (`pathsLinePrefix` and a JSON array), the form a client sends back as the list it approved.
    public static func refusalMessage(_ paths: [String]) -> String {
        "This request names files outside the project that planning cannot read:\n"
            + paths.map { "  \($0)" }.joined(separator: "\n")
            + "\nResubmit with --allow-named-paths to let planning read these paths read-only."
            + "\n" + pathsLine(paths)
    }

    /// Refused whatever was approved: each path and why, with the same last line.
    public static func deniedMessage(_ denials: [Denial]) -> String {
        "This request names paths that are never shared with planning:\n"
            + denials.map { "  \($0.path): it is \($0.reason)" }.joined(separator: "\n")
            + "\nRemove them from the request, or copy what is needed into the project."
            + "\n" + pathsLine(denials.map(\.path))
    }

    public static func uncheckedMessage(_ paths: [String]) -> String {
        "This request names paths that could not be checked in time (is the volume stalled?):\n"
            + paths.map { "  \($0)" }.joined(separator: "\n")
            + "\nTry again once they respond, or remove them from the request."
            + "\n" + pathsLine(paths)
    }

    private static func pathsLine(_ paths: [String]) -> String {
        let data = (try? JSONEncoder().encode(paths)) ?? Data("[]".utf8)
        return pathsLinePrefix + String(decoding: data, as: UTF8.self)
    }

    /// The paths a refusal message carries on its last line, or nil without one.
    public static func paths(inMessage message: String) -> [String]? {
        guard let line = message.split(separator: "\n").last, line.hasPrefix(pathsLinePrefix) else { return nil }
        return try? JSONDecoder().decode([String].self, from: Data(line.dropFirst(pathsLinePrefix.count).utf8))
    }

    /// `message` without its machine-readable last line, for a person.
    public static func sentence(of message: String) -> String {
        var lines = message.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.last?.hasPrefix(pathsLinePrefix) == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    /// What the planning prompt says about the granted paths; "" when there are none.
    public static func promptSection(_ paths: [String]) -> String {
        guard !paths.isEmpty else { return "" }
        return "\nThe request names these paths outside the project. You may read them (read-only); do not ask for them as attachments:\n"
            + paths.map { "- \($0)" }.joined(separator: "\n") + "\n"
    }
}
