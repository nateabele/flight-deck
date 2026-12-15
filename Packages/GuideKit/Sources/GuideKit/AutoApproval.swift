import Foundation

/// What an agent may do in a guided project with nobody asked.
///
/// **A list of what is safe, and not of what is not.** `CommandPolicy` names the commands worth
/// refusing with a reason. Its silence was once taken for a yes, and `(rm -rf ~)`, `find ~ -delete` and
/// `git push --mirror` were all approved by it. Here a command has to be one of `CommandTemplates`, and
/// a file inside the project (`ProjectBounds`). Anything else is `.ask`: the dialog stays up for the
/// person, so a gap costs a click.
public struct AutoApproval: Sendable {
    public enum Verdict: Equatable, Sendable { case allow, ask }

    private let bounds: ProjectBounds
    private let git: @Sendable ([String], String) -> String?

    /// `projectRoot` is the project folder of the tab, or its worktree. `readable` folders may be read and
    /// not written. `git` runs git with these arguments in that folder, and answers its output, or nil when
    /// it failed. Nil when the project holds the home folder: then nothing is outside it, and every dialog
    /// is the person's.
    public init?(projectRoot: String, home: String = NSHomeDirectory(), temporary: [String] = ["/tmp", NSTemporaryDirectory()], readable: [String] = [],
                 git: @escaping @Sendable (_ arguments: [String], _ folder: String) -> String?) {
        guard let bounds = ProjectBounds(root: projectRoot, home: home, temporary: temporary, readable: readable) else { return nil }
        self.bounds = bounds
        self.git = git
    }

    public func judge(command: String, from cwd: String) -> Verdict {
        CommandTemplates(bounds: bounds, git: git, folder: cwd).allow(command) ? .allow : .ask
    }

    public func judge(path: String, from cwd: String, writing: Bool) -> Verdict {
        bounds.permits(path, from: cwd, writing: writing) ? .allow : .ask
    }

    /// A name pattern that a tool will expand. `{a,b}` is taken apart, since `{.env,x}` is after `.env`. One
    /// inside another is not.
    public func judge(pattern: String, from cwd: String) -> Verdict {
        // `!dist/**` only leaves files out.
        if pattern.hasPrefix("!") { return .allow }
        guard let patterns = Self.alternatives(in: pattern) else { return .ask }
        return patterns.allSatisfy { bounds.permits(pattern: $0, from: cwd) } ? .allow : .ask
    }

    /// A search through the text of the files under `path`, or of those that fit `patterns`.
    public func judge(searching path: String, patterns: [String], from cwd: String) -> Verdict {
        // A pattern starts from the folder that was named.
        let folder = path.hasPrefix("/") ? path : "\(cwd)/\(path)"
        guard patterns.allSatisfy({ judge(pattern: $0, from: folder) == .allow }) else { return .ask }
        let readsGit = patterns.contains { (Self.alternatives(in: $0) ?? ["*"]).contains(where: ProjectBounds.fitsGitFiles) }
        return bounds.permits(path, from: cwd, writing: false) && !bounds.holdsSecrets(path, from: cwd, git: readsGit) ? .allow : .ask
    }

    private static func alternatives(in pattern: String) -> [String]? {
        guard let open = pattern.firstIndex(of: "{") else { return pattern.contains("}") ? nil : [pattern] }
        guard let close = pattern[open...].firstIndex(of: "}") else { return nil }
        let inside = pattern[pattern.index(after: open)..<close]
        guard !inside.contains("{"), let rest = alternatives(in: String(pattern[pattern.index(after: close)...])) else { return nil }
        let expanded = inside.split(separator: ",", omittingEmptySubsequences: false).flatMap { choice in
            rest.map { String(pattern[..<open]) + choice + $0 }
        }
        return expanded.count <= 64 ? expanded : nil
    }

    /// Whether an address is a page on the public web, by name. Not a number: a fetch of `169.254.169.254` or
    /// of the router answers with what only this Mac may see. A public name can still lead to a private
    /// address, which nothing but looking it up at the moment of the fetch would show.
    public static func isPublic(address: String) -> Bool {
        guard let match = address.wholeMatch(of: /https:\/\/([A-Za-z0-9.-]+)(:443)?([\/?#][!-\[\]-~]*)?/) else { return false }
        let labels = match.1.lowercased().components(separatedBy: ".")
        guard labels.count > 1, let top = labels.last, labels.allSatisfy({ !$0.isEmpty && !$0.hasPrefix("-") && !$0.hasSuffix("-") }) else { return false }
        return (top.wholeMatch(of: /[a-z]{2,}/) != nil || top.hasPrefix("xn--"))
            && !["local", "localhost", "localdomain", "internal", "intranet", "private", "corp", "home", "lan", "arpa", "test", "invalid"].contains(top)
    }
}
