import Foundation

/// Whether a project's agents already work in git worktrees of their own: at least two worktrees that were
/// used in the last week each name a different task of the project.
///
/// A guess, and wrong only to the safe side: a project that is not recognised is offered separate branches,
/// which a person has to approve.
public enum OwnWorktrees {
    /// Older ones are leftovers. In the projects this was chosen from, the worktrees in use were at most 2 days
    /// old, and the next one that names a task was 11.
    public static let recent: TimeInterval = 7 * 86_400
    /// One can be somebody who moved a single task out of the way.
    public static let needed = 2

    public struct Entry: Equatable, Sendable {
        public var folder: String
        public var branch: String?
        public var commit: String

        public init(folder: String, branch: String?, commit: String) {
            self.folder = folder; self.branch = branch; self.commit = commit
        }
    }

    /// What `git worktree list --porcelain -z` says, without the main checkout and Flight Deck's own.
    public static func entries(_ list: Data) -> [Entry] {
        var found: [(folder: String, branch: String?, commit: String?)] = []
        for field in list.split(separator: 0) {
            let line = String(decoding: field, as: UTF8.self)
            if line.hasPrefix("worktree ") {
                found.append((String(line.dropFirst("worktree ".count)), nil, nil))
            } else if !found.isEmpty, line.hasPrefix("HEAD ") {
                found[found.count - 1].commit = String(line.dropFirst("HEAD ".count))
            } else if !found.isEmpty, line.hasPrefix("branch refs/heads/") {
                found[found.count - 1].branch = String(line.dropFirst("branch refs/heads/".count))
            }
        }
        // Git lists the main checkout first.
        return found.dropFirst().compactMap { worktree in
            // All zeros: a branch with no commit yet.
            guard let commit = worktree.commit, commit.contains(where: { $0 != "0" }),
                  !LaneNames.isOwn(worktree: worktree.folder, branch: worktree.branch) else { return nil }
            return Entry(folder: worktree.folder, branch: worktree.branch, commit: commit)
        }
    }

    /// Those whose commit is recent. `times` is `git rev-list --no-walk --timestamp` of their commits. No file's
    /// date is asked: git's own housekeeping touches the files of every worktree at once.
    public static func used(_ entries: [Entry], times: Data, now: Date) -> [Entry] {
        var made: [String: Date] = [:]
        for line in String(decoding: times, as: UTF8.self).split(separator: "\n") {
            let parts = line.split(separator: " ")
            guard parts.count == 2, let seconds = TimeInterval(parts[0]) else { continue }
            made[String(parts[1])] = Date(timeIntervalSince1970: seconds)
        }
        return entries.filter { made[$0.commit].map { now.timeIntervalSince($0) < recent } ?? false }
    }

    public static func isDetected(_ used: [Entry], tasks: Set<String>) -> Bool {
        // The longest first: one id can be the beginning of another.
        let ids = tasks.lazy.filter { !$0.isEmpty }.map { $0.lowercased() }.sorted { $0.utf8.count > $1.utf8.count }
        let named = Set(used.compactMap { entry -> String? in
            let names = names(entry)
            return ids.first { id in names.contains { has(id, in: $0) } }
        })
        return named.count >= needed
    }

    /// The worktrees that name one task, whenever they were used.
    public static func folders(of task: String, in entries: [Entry]) -> [String] {
        guard !task.isEmpty else { return [] }
        return entries.filter { names($0).contains { has(task.lowercased(), in: $0) } }.map(\.folder)
    }

    private static func names(_ entry: Entry) -> [String] {
        [(entry.folder as NSString).lastPathComponent, entry.branch ?? ""].map { $0.lowercased() }
    }

    /// Whether `id` is in `name`, whole, and not part of a longer word or of the id of the task's part ("fd-3x9.2").
    ///
    /// Only the end of an id ("app-lt-3x9") does not count, although some agents name their worktrees so: it is
    /// three or four letters or digits, as many ordinary words are, and a worktree somebody named for another
    /// reason would count as one for a task. A project that only does that is offered separate branches, which
    /// a person still has to approve.
    private static func has(_ id: String, in name: String) -> Bool {
        var start = name.startIndex
        while let range = name.range(of: id, range: start..<name.endIndex) {
            let before = name[..<range.lowerBound].last, rest = name[range.upperBound...], after = rest.first
            let isPart = after == "." && rest.dropFirst().first?.isNumber == true
            if !isPart, [before, after].allSatisfy({ $0.map { !$0.isLetter && !$0.isNumber } ?? true }) { return true }
            start = name.index(after: range.lowerBound)
        }
        return false
    }

    /// The ids in `.beads/issues.jsonl`.
    public static func tasks(_ store: Data) -> Set<String> {
        struct Task: Decodable { var id: String }
        let decoder = JSONDecoder()
        return Set(store.split(separator: UInt8(ascii: "\n")).compactMap { try? decoder.decode(Task.self, from: $0).id })
    }
}
