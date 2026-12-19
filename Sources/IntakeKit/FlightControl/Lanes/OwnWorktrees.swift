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
        let made = dates(times)
        return entries.filter { made[$0.commit].map { now.timeIntervalSince($0) < recent } ?? false }
    }

    /// Commit → when it was made.
    private static func dates(_ times: Data) -> [String: Date] {
        var made: [String: Date] = [:]
        for line in String(decoding: times, as: UTF8.self).split(separator: "\n") {
            let parts = line.split(separator: " ")
            guard parts.count == 2, let seconds = TimeInterval(parts[0]) else { continue }
            made[String(parts[1])] = Date(timeIntervalSince1970: seconds)
        }
        return made
    }

    /// By the date of their commits, as `used` reads it. Those that git does not know come last.
    public static func newestFirst(_ entries: [Entry], times: Data) -> [Entry] {
        let made = dates(times)
        func date(_ place: Int) -> Date { made[entries[place].commit] ?? .distantPast }
        // By their places too: a sort need not keep the order of two with one date.
        let places = entries.indices.sorted { a, b in
            let first = date(a), second = date(b)
            return first == second ? a < b : first > second
        }
        return places.map { entries[$0] }
    }

    public static func isDetected(_ used: [Entry], tasks: Set<String>) -> Bool {
        let ids = tasks.map { $0.lowercased() }
        return Set(used.compactMap { entry in names(entry).lazy.compactMap { self.task(of: $0, ids: ids) }.first }).count >= needed
    }

    /// The worktrees that are for one task, whenever they were used: first those whose folder or branch is just its
    /// id, then the others, each in the order of `entries`. `tasks`: the project's, as far as they are known.
    public static func folders(of task: String, in entries: [Entry], tasks: Set<String> = []) -> [String] {
        let id = task.lowercased(), ids = tasks.union([task]).map { $0.lowercased() }
        let own = entries.filter { names($0).contains { self.task(of: $0, ids: ids) == id } }
        // "task/fd-3x9" is just the id too.
        let exact = own.filter { names($0).contains { ($0 as NSString).lastPathComponent == id } }
        return (exact + own.filter { !exact.contains($0) }).map(\.folder)
    }

    private static func names(_ entry: Entry) -> [String] {
        [(entry.folder as NSString).lastPathComponent, entry.branch ?? ""].map { $0.lowercased() }
    }

    /// The task that a name is about: the first one in it. Another after that is what it follows or replaces, or
    /// whatever else the person meant to say. Of two that begin at one place, the longer.
    private static func task(of name: String, ids: [String]) -> String? {
        var found: (id: String, place: String.Index)?
        for id in ids {
            guard let place = place(of: id, in: name) else { continue }
            if let found, found.place < place || (found.place == place && found.id.count >= id.count) { continue }
            found = (id, place)
        }
        return found?.id
    }

    /// Where `id` is in `name`, whole, and not part of a longer word or of the id of the task's part ("fd-3x9.2").
    ///
    /// Only the end of an id ("app-lt-3x9") does not count, although some agents name their worktrees so: it is
    /// three or four letters or digits, as many ordinary words are, and a worktree somebody named for another
    /// reason would count as one for a task. A project that only does that is offered separate branches, which
    /// a person still has to approve.
    private static func place(of id: String, in name: String) -> String.Index? {
        guard !id.isEmpty else { return nil }
        var start = name.startIndex
        while let range = name.range(of: id, range: start..<name.endIndex) {
            let before = name[..<range.lowerBound].last, rest = name[range.upperBound...], after = rest.first
            let isPart = after == "." && rest.dropFirst().first?.isNumber == true
            if !isPart, [before, after].allSatisfy({ $0.map { !$0.isLetter && !$0.isNumber } ?? true }) { return range.lowerBound }
            start = name.index(after: range.lowerBound)
        }
        return nil
    }

    /// The ids in `.beads/issues.jsonl`.
    public static func tasks(_ store: Data) -> Set<String> {
        struct Task: Decodable { var id: String }
        let decoder = JSONDecoder()
        return Set(store.split(separator: UInt8(ascii: "\n")).compactMap { try? decoder.decode(Task.self, from: $0).id })
    }
}
