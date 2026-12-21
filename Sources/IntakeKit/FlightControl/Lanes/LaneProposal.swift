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

    /// `build/<child>` when the text of a tracked script names it: such a folder is an input
    /// a script reads, not output. The name must end there, so `build/a` is not named by
    /// `build/abc` or `build/a.tar`.
    private static func isScriptInput(_ path: String, scripts: [String]) -> Bool {
        let parts = path.split(separator: "/")
        guard parts.count == 2, parts[0] == "build", !excluded.contains(String(parts[1])) else { return false }
        let needle = path
        let more = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-."))
        return scripts.contains { text in
            var rest = text[...]
            while let r = rest.range(of: needle) {
                if let next = text[r.upperBound...].unicodeScalars.first, more.contains(next) { rest = text[r.upperBound...]; continue }
                return true
            }
            return false
        }
    }

    private static func copyable(_ item: Ignored, scripts: [String]) -> Bool {
        guard item.bytes < copyLimit else { return false }
        if isScriptInput(item.path, scripts: scripts) { return true }
        let parts = item.path.split(separator: "/").map(String.init)
        if parts.contains(where: excluded.contains) { return false }
        if parts.last?.hasSuffix(".log") == true { return false }
        return true
    }

    /// `files` is the checkout's tracked paths; `scripts` the text of those under `scripts/`. The gate is a guess the user confirms; `""`
    /// when nothing matches, so the project reads as not set up rather than running a guess.
    /// `main` is the branch that the main checkout is on: whoever sets lanes up is working there.
    public static func propose(ignored: [Ignored], files: Set<String>, scripts: [String], main: String? = nil) -> LaneSettings {
        let copy = ignored.filter { copyable($0, scripts: scripts) }.map(\.path).sorted()
        let gate: String
        if files.contains("scripts/test-unit.sh") { gate = "scripts/test-unit.sh" }
        else if files.contains("scripts/test.sh") { gate = "scripts/test.sh" }
        else if files.contains("Makefile") { gate = "make test" }
        else if files.contains("mix.exs") { gate = "mix test" }
        else if files.contains("Cargo.toml") { gate = "cargo test" }
        else if files.contains("package.json") { gate = "npm test" }
        else { gate = "" }
        return LaneSettings(copy: copy, gate: gate, main: main)
    }
}
