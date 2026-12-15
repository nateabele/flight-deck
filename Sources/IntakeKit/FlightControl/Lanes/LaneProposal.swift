import Foundation

/// What Flight Deck proposes for a project's lane settings.
public enum LaneProposal {
    /// A path git ignores in the main checkout, and how much it holds.
    public struct Ignored: Equatable, Sendable {
        /// Relative to the checkout, with no trailing slash.
        public var path: String
        public var bytes: Int64
        public init(path: String, bytes: Int64) { self.path = path; self.bytes = bytes }
    }
}

extension LaneProposal {
    static let copyLimit: Int64 = 500_000_000

    /// Folders that rebuild, or that never travel (`.beads`, `.git`).
    private static let excluded: Set<String> = [
        ".beads", ".git", "node_modules", "DerivedData", "target", ".build", "build", "dist",
        "_build", "deps", ".venv", "__pycache__", ".DS_Store",
    ]

    /// `build/<child>` when a tracked file under `scripts/` names it: such a folder is an
    /// input a script reads, not output. `files` holds paths only, so "names it" is read as
    /// the child appearing in that script's path.
    private static func isScriptInput(_ path: String, files: Set<String>) -> Bool {
        let parts = path.split(separator: "/")
        guard parts.count == 2, parts[0] == "build", !excluded.contains(String(parts[1])) else { return false }
        let child = String(parts[1])
        return files.contains { $0.hasPrefix("scripts/") && $0.contains(child) }
    }

    private static func copyable(_ item: Ignored, files: Set<String>) -> Bool {
        guard item.bytes < copyLimit else { return false }
        if isScriptInput(item.path, files: files) { return true }
        let parts = item.path.split(separator: "/").map(String.init)
        if parts.contains(where: excluded.contains) { return false }
        if parts.last?.hasSuffix(".log") == true { return false }
        return true
    }

    /// `files` is the checkout's tracked paths. The gate is a guess the user confirms; `""`
    /// when nothing matches, so the project reads as not set up rather than running a guess.
    public static func propose(ignored: [Ignored], files: Set<String>) -> LaneSettings {
        let copy = ignored.filter { copyable($0, files: files) }.map(\.path).sorted()
        let gate: String
        if files.contains("scripts/test-unit.sh") { gate = "scripts/test-unit.sh" }
        else if files.contains("scripts/test.sh") { gate = "scripts/test.sh" }
        else if files.contains("Makefile") { gate = "make test" }
        else if files.contains("mix.exs") { gate = "mix test" }
        else if files.contains("Cargo.toml") { gate = "cargo test" }
        else if files.contains("package.json") { gate = "npm test" }
        else { gate = "" }
        return LaneSettings(copy: copy, gate: gate)
    }
}
