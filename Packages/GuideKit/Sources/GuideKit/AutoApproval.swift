import Foundation

/// Which files and addresses an agent may use in a guided project with nobody asked.
///
/// **No command is ever on this list.** Four designs approved some, the last by matching whole lines word
/// for word, and each was broken (docs/FOLLOWUPS.md): in a project the agent can edit, `git status` and
/// `npm test` run what the agent wrote. For the same reason nothing here starts a program, git included.
///
/// `CommandPolicy` names what is worth refusing with a reason, and its silence is no yes. Anything not
/// allowed here is `.ask`: the dialog stays up for the person, so a gap costs a click.
public struct AutoApproval: Sendable {
    public enum Verdict: Equatable, Sendable { case allow, ask }

    private let bounds: ProjectBounds

    /// `projectRoot` is the project folder of the tab, or its worktree. `readable` folders may be read and
    /// not written. Nil when the project holds the home folder: then nothing is outside it, and every dialog
    /// is the person's.
    public init?(projectRoot: String, home: String = NSHomeDirectory(), readable: [String] = []) {
        guard let bounds = ProjectBounds(root: projectRoot, home: home, readable: readable) else { return nil }
        self.bounds = bounds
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
    ///
    /// The ending has to be a country's or a common one. Home and office networks make up their own
    /// (`.lan`, `.intra`, `.consul`, `fritz.box`), and there is no end to those.
    public static func isPublic(address: String) -> Bool {
        guard let match = address.wholeMatch(of: /https:\/\/([A-Za-z0-9.-]+)(:443)?([\/?#][!-\[\]-~]*)?/) else { return false }
        let host = match.1.lowercased(), labels = host.components(separatedBy: ".")
        guard labels.count > 1, let top = labels.last, labels.allSatisfy({ !$0.isEmpty && !$0.hasPrefix("-") && !$0.hasSuffix("-") }) else { return false }
        // Tailscale gives a tailnet's own machines names under a public ending.
        return !host.hasSuffix(".ts.net") && (top.wholeMatch(of: /[a-z]{2}/) != nil || Self.publicEndings.contains(top))
    }

    private static let publicEndings: Set<String> = [
        "com", "org", "net", "edu", "gov", "int", "info", "dev", "app", "page", "cloud", "tech", "xyz", "site", "online", "blog", "wiki", "news", "design", "tools",
    ]
}
