import Foundation

/// Files and folders an intake's request names outside its project. Planning reads the project
/// and the intake's own files only, so a request that says "see ~/Notes/context.md" sent the
/// first round asking for an attachment. Submission refuses such a request unless the human
/// allows those paths, read-only (`Intake.namedPaths`).
public enum NamedPaths {
    /// Code of the refusal, on the wire and in the CLI's `--json`.
    public static let refusalCode = "named_paths_outside"

    /// Top-level folders whose grant would be the whole disk or a whole account; the container
    /// runtimes refuse to mount them, and naming one is never a file reference.
    private static let tooBroad: Set<String> = ["/", "/Users", "/Volumes", "/dev", "/private"]

    /// Characters a path stops at: whitespace, quotes, backticks and the closers of a markdown
    /// link, code span or angle bracket.
    private static let terminators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "`\"'<>()[]{}|"))
    /// Characters a path can start after: a path glued to a word (`and/or`, `https://host/x`) is not one.
    private static let openers = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "`\"'<>([{=,;*|"))
    private static let trailing = CharacterSet(charactersIn: ".,;:!?*")

    /// The real paths the request names that exist, are not the project or inside it, and are
    /// not too broad to grant — in the order named, each once. A path that does not exist
    /// (`/api/v1/users`), and any relative one, is no file reference we could grant.
    public static func outside(intent: String, project: String, home: String = NSHomeDirectory()) -> [String] {
        let root = real(project)
        var seen = Set<String>()
        var found: [String] = []
        for candidate in candidates(in: intent) {
            guard let path = existing(candidate, home: home) else { continue }
            let resolved = real(path)
            guard !tooBroad.contains(resolved), !resolved.hasPrefix("/dev/"),
                  resolved != root, !resolved.hasPrefix(root + "/"),
                  seen.insert(resolved).inserted else { continue }
            found.append(resolved)
        }
        return found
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

    /// `candidate` made absolute, if something is there: as written, or without a `:line` or
    /// `:line:column` suffix (`Sources/x.swift:42`).
    private static func existing(_ candidate: String, home: String) -> String? {
        let expanded = candidate.hasPrefix("~/") ? home + String(candidate.dropFirst(1)) : candidate
        var options = [expanded]
        if let range = expanded.range(of: #"(:\d+){1,2}$"#, options: .regularExpression) {
            options.append(String(expanded[..<range.lowerBound]))
        }
        return options.first { FileManager.default.fileExists(atPath: $0) }
    }

    static func real(_ path: String) -> String {
        // realpath(3), not Foundation's `resolvingSymlinksInPath`, which drops the `/private` of
        // `/private/var` and so names a folder differently from the sandbox and the mounts.
        guard let resolved = realpath(path, nil) else { return URL(fileURLWithPath: path).standardizedFileURL.path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// `paths` split into the folders to share and the single files, by what is on disk now.
    public static func split(_ paths: [String]) -> (folders: [URL], files: [URL]) {
        var folders: [URL] = [], files: [URL] = []
        for path in paths {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue { folders.append(URL(fileURLWithPath: path, isDirectory: true)) }
            else { files.append(URL(fileURLWithPath: path)) }
        }
        return (folders, files)
    }

    /// The refusal's sentence: each path, then how to resubmit.
    public static func refusalMessage(_ paths: [String]) -> String {
        "This request names files outside the project that planning cannot read:\n"
            + paths.map { "  \($0)" }.joined(separator: "\n")
            + "\nResubmit with --allow-named-paths to let planning read these paths read-only."
    }

    /// What the planning prompt says about the granted paths; "" when there are none.
    public static func promptSection(_ paths: [String]) -> String {
        guard !paths.isEmpty else { return "" }
        return "\nThe request names these paths outside the project. You may read them (read-only); do not ask for them as attachments:\n"
            + paths.map { "- \($0)" }.joined(separator: "\n") + "\n"
    }
}
