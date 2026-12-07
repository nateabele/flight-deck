import Foundation

/// Files that never take an edit lock: generated, or merged by tools.
public enum LockExemptions {
    static let lockfiles: Set<String> = [
        "Package.resolved", "package-lock.json", "yarn.lock", "pnpm-lock.yaml", "bun.lock", "Cargo.lock",
        "mix.lock", "go.sum", "Gemfile.lock", "poetry.lock", "uv.lock", "composer.lock",
    ]

    /// `path` is relative to the checkout; `exists` answers for a checkout-relative path.
    public static func isExempt(_ path: String, extra: [String], exists: (String) -> Bool) -> Bool {
        if path.hasPrefix(".beads/") { return true }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if let last = parts.last, lockfiles.contains(last) { return true }
        if let i = parts.firstIndex(where: { $0.hasSuffix(".xcodeproj") }), i < parts.count - 1 {
            let dir = parts[..<i].joined(separator: "/")
            let prefix = dir.isEmpty ? "" : dir + "/"
            if exists(prefix + "project.yml") || exists(prefix + "Project.swift") { return true }
        }
        return extra.contains { $0 == path || Glob.matches($0, path) }
    }
}
