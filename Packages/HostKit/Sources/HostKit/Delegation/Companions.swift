import Foundation

// Companion repos through delegation (`flightdeck run --include-repo`).
//
// A job sometimes needs a second repository next to the one it runs in: a sibling checkout the
// build reads at `../jsengine`, whose unpushed local commits the host cannot fetch. Each
// companion is synced exactly as the main tree is (`Snapshotter`, `sync.tips`/`sync.push`, its
// own root commit and `wtKey`), and its pin rides inside the main `SnapshotRef.companions`. On
// the host `Workspace` places it per pool slot, as a `git worktree` of the companion's own
// store, at `dest` relative to the main checkout. Nothing inside a companion comes back in the
// result (as with submodules); the run's output names each one it changed.

/// Where a companion lands, as `CompanionDest.place` resolves it.
public enum CompanionPlacement: Equatable, Sendable {
    /// Beside the main worktree, in the slot directory: components below it.
    case sibling([String])
    /// Inside the main worktree: components below its root.
    case inTree([String])

    /// The components below the slot directory, whichever side of the main worktree it is on:
    /// the one form in which two placements can be compared for overlap.
    func slotRelative(worktreeName: String) -> [String] {
        switch self {
        case .sibling(let parts): return parts
        case .inTree(let parts): return [worktreeName] + parts
        }
    }
}

/// The rules for a companion's `dest`, checked on the controller (`invalid_include_repo`) and
/// again on the host, which never trusts the wire: a `dest` is a path the host will create and
/// later delete, so one that escaped the slot directory would write or remove files anywhere.
public enum CompanionDest {
    /// Names the slot directory keeps for itself, beside the main worktree.
    static let reserved: Set<String> = [Workspace.lastUsedMarker, Workspace.companionRecord]

    /// What the controller sends for the default: the checkout's sibling, matching the local
    /// layout (`~/Projects/quarry` and `~/Projects/jsengine`), which is what a build reading
    /// `../../jsengine` expects.
    public static func defaultDest(forRepoNamed name: String) -> String { "../\(name)" }

    /// `dest` as the wire carries it: one trailing slash dropped.
    public static func canonical(_ dest: String) -> String {
        dest.hasSuffix("/") ? String(dest.dropLast()) : dest
    }

    /// Relative to the host checkout's root and `/`-separated; no empty or `.` component; at
    /// most one `..`, and only first; resolving inside the slot directory; and not the main
    /// worktree itself, anything inside `.git`, or a name the slot directory reserves.
    public static func place(_ dest: String, worktreeName: String) throws -> CompanionPlacement {
        func refuse(_ reason: String) -> SyncError { .includeRepo(dest: dest, reason: reason) }
        guard !dest.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) else {
            throw refuse("the destination has a control character")
        }
        var parts = canonical(dest).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty, !parts.contains(where: { $0.isEmpty }) else {
            throw refuse("the destination must be a relative path with no empty component")
        }
        guard !parts.contains(".") else { throw refuse("the destination must not contain a . component") }
        let up = parts.first == ".."
        if up { parts.removeFirst() }
        guard !parts.contains("..") else { throw refuse("the destination may start with one .. and has no other") }
        guard !parts.isEmpty else { throw refuse("the destination is the directory that holds the checkout") }
        guard !parts.contains(where: ResultApplier.isDotGit) else { throw refuse("the destination is inside .git") }
        let first = parts[0].lowercased()
        if up {
            if first == worktreeName.lowercased() {
                guard parts.count > 1 else { throw refuse("the destination is the worktree itself") }
                return .inTree(Array(parts.dropFirst()))
            }
            guard !reserved.contains(first) else { throw refuse("\(parts[0]) is reserved by Flight Deck") }
            return .sibling(parts)
        }
        return .inTree(parts)
    }

    /// Every destination of one snapshot: each valid, and no two the same place or one inside
    /// another (a worktree placed inside a worktree is a repo inside a repo, and the outer's
    /// `clean` or `add -A` would take it for its own).
    public static func validateSet(_ dests: [String], worktreeName: String) throws {
        var seen: [(dest: String, parts: [String])] = []
        for dest in dests {
            let parts = try place(dest, worktreeName: worktreeName).slotRelative(worktreeName: worktreeName)
                .map { $0.lowercased() }
            if let clash = seen.first(where: { $0.parts.starts(with: parts) || parts.starts(with: $0.parts) }) {
                throw SyncError.includeRepo(dest: dest, reason: "overlaps the include-repo at \(clash.dest)")
            }
            seen.append((dest, parts))
        }
    }
}

/// One `--include-repo` argument or `include_repos` entry: `<path>[:<dest>]`. `dest` is the
/// text after the last colon, so a path that itself holds a colon needs an explicit dest.
public struct CompanionSpec: Equatable, Sendable {
    public let path: String
    public let dest: String?

    public init(path: String, dest: String? = nil) {
        self.path = path
        self.dest = dest
    }

    public static func parse(_ text: String) throws -> CompanionSpec {
        guard let colon = text.lastIndex(of: ":") else {
            guard !text.isEmpty else { throw SyncError.includeRepo(dest: text, reason: "an empty path") }
            return CompanionSpec(path: text)
        }
        let path = String(text[..<colon]), dest = String(text[text.index(after: colon)...])
        guard !path.isEmpty, !dest.isEmpty else {
            throw SyncError.includeRepo(dest: text, reason: "expected <path> or <path>:<dest>")
        }
        return CompanionSpec(path: path, dest: dest)
    }
}
