import Darwin
import Foundation
import IntakeKit

/// A branch in its own worktree next to the repository, with the ignored files its builds need cloned in.
///
/// Nothing here overwrites a file that is already in a worktree, and nothing here deletes one: a removed lane
/// is in the Trash.
struct LaneWorktree: Sendable {
    enum Failure: Error, Equatable { case pathInUse(String), branchInUse(String), copyFailed(String, why: String), git(String) }
    /// `kept` says why.
    enum Removal: Equatable { case removed, kept(String) }

    private let runner: CommandRunner
    private let loginPath: @Sendable () -> String?
    private let trash: @Sendable (URL) throws -> Void

    /// `loginPath` is waited for: filling a worktree runs the project's filters, and an app opened from
    /// Finder has no git-lfs on its own PATH.
    init(runner: CommandRunner = SystemCommandRunner(), loginPath: @escaping @Sendable () -> String? = { LoginShellPath.resolve() },
         trash: @escaping @Sendable (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) {
        self.runner = runner
        self.loginPath = loginPath
        self.trash = trash
    }

    /// Adds `branch` from `base` at `path`, then clones each `copy` match. Finding its own finished or
    /// half-made lane there, it completes it. A failure removes nothing, so the next call goes on from it.
    func create(checkout: String, branch: String, path: String, base: String, copy: [String]) async throws {
        let ref = "refs/heads/" + branch
        if try await !adopt(path, on: ref, of: checkout) {
            guard try await !worktrees(of: checkout).contains(where: { $0.branch == ref }) else { throw Failure.branchInUse(branch) }
            let start = try await git(["rev-parse", "--verify", "--quiet", "--end-of-options", base + "^{commit}"], in: checkout,
                                      orSay: "\(base) does not name a commit")
            if try await run(["rev-parse", "--verify", "--quiet", ref], in: checkout).exitCode == 0 {
                // Its folder was deleted, or git stopped before it made one. Commits of its own stay; with
                // none, it starts where a new one would.
                if try await isAncestor(ref, of: start, in: checkout) {
                    try await git(["branch", "-q", "-f", "--no-track", branch, start], in: checkout)
                }
                try await git(["worktree", "add", "-q", path, branch], in: checkout)
            } else {
                try await git(["worktree", "add", "-q", "--no-track", "-b", branch, path, start], in: checkout)
            }
        }
        try makeTaskFolder(in: path, of: checkout)
        try await clone(copy, from: checkout, to: path)
    }

    /// A detached worktree for landings, made once and reused as it is.
    func createLanding(checkout: String, path: String, copy: [String]) async throws {
        if try await !adopt(path, on: nil, of: checkout) {
            try await git(["worktree", "add", "-q", "--detach", path, "HEAD"], in: checkout)
        }
        try makeTaskFolder(in: path, of: checkout)
        try await clone(copy, from: checkout, to: path)
    }

    /// Removes a landed lane: its folder goes to the Trash, then git forgets the worktree and the branch.
    /// Anything not on `main` keeps all three. Called again, it goes on from where it stopped.
    ///
    /// To the Trash, because no check sees everything: a repository of its own in an ignored folder, with
    /// commits nobody pushed, looks like build output (measured: `git worktree remove` deletes it).
    ///
    /// Commits made on a detached HEAD and left for the branch again are not looked for. git keeps them only
    /// until it cleans up.
    func remove(checkout: String, branch: String, path: String, main: String) async -> Removal {
        let ref = "refs/heads/" + branch
        var folderIsGone = false, submodules: String?
        func kept(_ why: String) -> Removal {
            .kept((folderIsGone ? "only its branch is left: \(why)" : why) + Self.inTrash(submodules))
        }
        do {
            let all = try await worktrees(of: checkout), real = CheckoutPath.real(path)
            let known = all.first { CheckoutPath.real($0.path) == real }
            let kind = FileKind.of(path)
            folderIsGone = kind == nil
            // The Trash would take the link, and git would then delete the folder it leads to.
            if kind == .link { return kept("\(path) is a link, not the worktree itself") }
            if !folderIsGone {
                guard kind == .folder, let known, !known.isMain, real != CheckoutPath.real(checkout),
                      try await isWorktree(path, as: known, of: checkout) else {
                    return kept("\(path) is not this branch's worktree")
                }
            }
            if let known, known.branch != ref {
                if try await isRebasing(ref, at: known, of: checkout) { return kept("a rebase of \(branch) is not finished there") }
                return kept("its worktree is not on \(branch)")
            }
            if try await run(["rev-parse", "--verify", "--quiet", ref], in: checkout).exitCode == 0 {
                guard try await isAncestor(ref, of: "refs/heads/" + main, in: checkout) else {
                    return kept("it has commits that are not on \(main)")
                }
            } else if known == nil {
                return .removed
            }
            if let known {
                if !folderIsGone {
                    if let why = try await reasonToKeep(known, at: path, among: all) { return kept(why) }
                    do { try trash(URL(fileURLWithPath: path, isDirectory: true)) } catch {
                        return kept("it could not be moved to the Trash: \(error.localizedDescription)")
                    }
                    // Asked, not assumed: git deletes a folder that is still there.
                    guard FileKind.of(path) == nil else { return kept("it could not be moved to the Trash") }
                }
                do { submodules = try await forget(known, of: checkout) } catch Failure.git(let why) {
                    return .kept("its folder is in the Trash or deleted, and git still lists its worktree: \(why)")
                }
                folderIsGone = true
            }
            do { try await git(["branch", "-q", "-d", branch], in: checkout) } catch let error as Failure {
                // git compares with what the main checkout is on, and then says "not fully merged".
                let on = try await run(["symbolic-ref", "--short", "-q", "HEAD"], in: checkout)
                let name = on.exitCode == 0 ? Self.line(on.stdout) : "no branch"
                guard name != main else { throw error }
                return kept("the main checkout is on \(name), not on \(main)")
            }
            return .removed
        } catch Failure.git(let why) {
            return kept(why)
        } catch {
            return kept(error.localizedDescription)
        }
    }

    /// What somebody could still want of a lane that has landed.
    private func reasonToKeep(_ lane: Known, at path: String, among all: [Known]) async throws -> String? {
        if lane.isLocked { return "its worktree is locked" }
        // Not in `git status`: it is in an ignored folder.
        if let real = CheckoutPath.real(path), let inner = all.first(where: {
            (CheckoutPath.real($0.path) ?? "").hasPrefix(real + "/") && FileKind.of($0.path) != nil
        }) { return "another worktree is inside it: \(inner.path)" }
        // With its own flags: a user's `status.showUntrackedFiles=no` hides new files.
        let status = try await git(["--no-optional-locks", "status", "--porcelain", "--untracked-files=all",
                                    "--ignore-submodules=none"], in: path)
        guard status.isEmpty else { return "it has uncommitted changes" }
        // "S" is --skip-worktree and a lowercase letter --assume-unchanged: git looks at neither file. A sparse
        // checkout marks the files it leaves out with "S" too, and those are not there.
        let marks = try await run(["ls-files", "-v", "-z"], in: path, mustSucceed: true)
        for record in marks.stdout.split(separator: 0) {
            guard let mark = record.first, mark == UInt8(ascii: "S") || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(mark) else { continue }
            let file = String(decoding: record.dropFirst(2), as: UTF8.self)
            if FileKind.of(path + "/" + file) != nil { return "git was told not to look for changes in \(file)" }
        }
        return nil
    }

    /// The paths git ignores in `checkout` that could be copied, with their sizes. `build` comes with its
    /// children: a project may need one of them and not the rest.
    func ignored(in checkout: String) async -> [LaneProposal.Ignored] {
        guard let roots = try? await ignoredPaths(in: checkout) else { return [] }
        let files = CheckoutFiles(root: checkout)
        return roots.flatMap { root in
            root == "build" ? [root] + files.children(of: root).map { root + "/" + $0 } : [root]
        }.compactMap { path in
            var bytes: Int64 = 0, count = 0
            files.visit(path, wanted: { _ in .all }, found: { bytes += $0.bytes; count += 1 }, unreadable: { _, _ in })
            return count == 0 ? nil : LaneProposal.Ignored(path: path, bytes: bytes)
        }
    }

    /// How much each of these entries of a copy list would bring, as `clone` reads them; one that matches nothing
    /// is left out.
    func sizes(of entries: [String], in checkout: String) async -> [String: Int64] {
        guard !entries.isEmpty, let roots = try? await ignoredPaths(in: checkout) else { return [:] }
        let files = CheckoutFiles(root: checkout)
        return entries.reduce(into: [:]) { sizes, entry in
            let wanted = CopyEntry(entry)
            for root in roots {
                files.visit(root, wanted: wanted.reach, found: { sizes[entry, default: 0] += $0.bytes }, unreadable: { _, _ in })
            }
        }
    }

    /// An empty `.beads`, where the project keeps its own out of git. With it `br` uses the main checkout's
    /// store; without it, the first one in a folder above, such as the home folder's. git does not show an
    /// empty folder. Never anything in it: that would be a second store.
    private func makeTaskFolder(in worktree: String, of checkout: String) throws {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: checkout + "/.beads", isDirectory: &isFolder), isFolder.boolValue,
              FileKind.of(worktree + "/.beads") == nil else { return }
        guard mkdir(worktree + "/.beads", 0o755) != 0, errno != EEXIST else { return }
        throw Failure.copyFailed(".beads", why: String(cString: strerror(errno)))
    }

    // MARK: - Finding our own worktree

    private struct Known {
        var path = ""
        var branch: String?
        /// git locks a worktree with this reason until it has filled it.
        var isHalfMade = false
        var isLocked = false
        /// The repository's own checkout, which git lists first.
        var isMain = false
    }

    private func worktrees(of checkout: String) async throws -> [Known] {
        var found: [Known] = []
        for field in try await run(["worktree", "list", "--porcelain", "-z"], in: checkout, mustSucceed: true).stdout.split(separator: 0) {
            let line = String(decoding: field, as: UTF8.self)
            if line.hasPrefix("worktree ") {
                found.append(Known(path: String(line.dropFirst("worktree ".count)), isMain: found.isEmpty))
            } else if !found.isEmpty, line.hasPrefix("branch ") {
                found[found.count - 1].branch = String(line.dropFirst("branch ".count))
            } else if !found.isEmpty, line == "locked" || line.hasPrefix("locked ") {
                found[found.count - 1].isLocked = true
                found[found.count - 1].isHalfMade = line == "locked initializing"
            }
        }
        return found
    }

    /// Whether the worktree asked for is already at `path`, on `branch` (nil: detached), after completing
    /// one git did not finish. Anything else there is refused.
    private func adopt(_ path: String, on branch: String?, of checkout: String) async throws -> Bool {
        let real = CheckoutPath.real(path)
        let known = try await worktrees(of: checkout).first { CheckoutPath.real($0.path) == real }
        guard let kind = FileKind.of(path) else {
            guard let known else { return false }
            guard known.branch == branch else { throw Failure.pathInUse(path) }
            // Its folder was deleted. git refuses the path until it forgets the old one.
            try await forget(known, of: checkout)
            return false
        }
        guard let known else {
            if kind == .folder, (try? FileManager.default.contentsOfDirectory(atPath: path))?.isEmpty == true { return false }
            throw Failure.pathInUse(path)
        }
        guard kind == .folder, try await isWorktree(path, as: known, of: checkout) else { throw Failure.pathInUse(path) }
        if let branch, known.branch == nil, try await isRebasing(branch, at: known, of: checkout) {
            throw Failure.git("a rebase of \(branch.dropFirst("refs/heads/".count)) is not finished in \(path)")
        }
        guard known.branch == branch else { throw Failure.pathInUse(path) }
        if known.isHalfMade { try await finish(path, of: checkout) }
        return true
    }

    /// Drops git's record of a worktree whose folder is gone. Only this one: `prune` would also forget those
    /// on a disk that is not mounted. Returns the name its submodules' repositories have in the Trash.
    @discardableResult
    private func forget(_ known: Known, of checkout: String) async throws -> String? {
        // Both before anything is moved: git deletes a folder that is still there, and refuses a locked one.
        guard FileKind.of(known.path) == nil else { throw Failure.git("\(known.path) is still there") }
        guard !known.isLocked || known.isHalfMade else { throw Failure.git("it is locked") }
        guard let record = try await record(of: known, in: checkout) else {
            throw Failure.git("git has no single record of a worktree at \(known.path)")
        }
        let submodules = try trashSubmodules(of: known, record: record)
        do {
            if known.isHalfMade { try await git(["worktree", "unlock", known.path], in: checkout) }
            try await git(["worktree", "remove", known.path], in: checkout)
        } catch Failure.git(let why) {
            throw Failure.git(why + Self.inTrash(submodules))
        }
        return submodules
    }

    /// Submodules keep their repositories in the record, and git deletes them with it: a commit nobody pushed
    /// would be lost although the folder is in the Trash.
    private func trashSubmodules(of known: Known, record: String) throws -> String? {
        // `modules` would say nothing there. The new name is also looked for: an earlier call may have
        // stopped after it.
        let name = (known.path as NSString).lastPathComponent + " submodule repositories"
        let modules = record + "/modules", named = record + "/" + name
        var moved: String?
        for from in [named, modules] where FileKind.of(from) != nil {
            do {
                if from != named { try FileManager.default.moveItem(atPath: from, toPath: named) }
                try trash(URL(fileURLWithPath: named, isDirectory: true))
                guard FileKind.of(named) == nil else { throw CocoaError(.fileWriteUnknown) }
            } catch {
                if from != named, FileKind.of(from) == nil { try? FileManager.default.moveItem(atPath: named, toPath: from) }
                throw Failure.git("its submodule repositories could not be moved to the Trash: \(error.localizedDescription)")
            }
            moved = name
        }
        return moved
    }

    private static func inTrash(_ submodules: String?) -> String {
        submodules.map { " (in the Trash: \"\($0)\")" } ?? ""
    }

    /// The folder git keeps about a worktree, found without the worktree's own folder. Nil also when two lead
    /// to one path, as after a worktree was moved to another's place: which is meant is then a guess.
    private func record(of known: Known, in checkout: String) async throws -> String? {
        let store = try await git(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: checkout) + "/worktrees"
        let real = CheckoutPath.real(known.path + "/.git")
        let found = ((try? FileManager.default.contentsOfDirectory(atPath: store)) ?? []).map { store + "/" + $0 }.filter {
            guard let text = try? String(contentsOfFile: $0 + "/gitdir", encoding: .utf8) else { return false }
            let leads = text.trimmingCharacters(in: .newlines)
            return CheckoutPath.real(leads.hasPrefix("/") ? leads : $0 + "/" + leads) == real
        }
        return found.count == 1 ? found[0] : nil
    }

    /// During a rebase HEAD is on no branch, and git lists the worktree as detached.
    private func isRebasing(_ ref: String, at known: Known, of checkout: String) async throws -> Bool {
        guard let record = try await record(of: known, in: checkout) else { return false }
        return ["rebase-merge", "rebase-apply"].contains {
            let name = try? String(contentsOfFile: "\(record)/\($0)/head-name", encoding: .utf8)
            return name?.trimmingCharacters(in: .whitespacesAndNewlines) == ref
        }
    }

    /// git still lists a worktree whose folder was replaced, by a clone or by another lane's folder, so the
    /// folder itself is asked whose it is.
    private func isWorktree(_ path: String, as known: Known, of checkout: String) async throws -> Bool {
        func ask(_ question: String) async throws -> String? {
            let out = try await run(["rev-parse", "--path-format=absolute", question], in: path)
            return out.exitCode == 0 ? CheckoutPath.real(Self.line(out.stdout)) : nil
        }
        guard let record = try await record(of: known, in: checkout),
              let top = try await ask("--show-toplevel"), top == CheckoutPath.real(path) else { return false }
        return try await ask("--git-dir") == CheckoutPath.real(record)
    }

    /// Fills in a worktree whose `git worktree add` was killed. Nobody was given it yet, and still only
    /// missing files are written.
    private func finish(_ path: String, of checkout: String) async throws {
        try await git(["read-tree", "HEAD"], in: path)
        // Fails for each file that is already there; the next line is what decides.
        _ = try await run(["checkout-index", "-a", "-q"], in: path)
        try await git(["update-index", "-q", "--refresh"], in: path,
                      orSay: "git stopped while it made \(path), and a file there differs from the branch")
        try await git(["worktree", "unlock", path], in: checkout)
    }

    // MARK: - Copies

    /// Clones what `entries` match and the worktree lacks. Only files ignored on both sides: one that is
    /// not would show there as a new file, for an agent to commit.
    private func clone(_ entries: [String], from checkout: String, to worktree: String) async throws {
        let entries = entries.map(CopyEntry.init)
        guard !entries.isEmpty else { return }
        let source = CheckoutFiles(root: checkout), target = CheckoutFiles(root: worktree)
        var missing: [CheckoutFiles.Item] = [], failure: Failure?
        for root in try await ignoredPaths(in: checkout) {
            source.visit(root, wanted: { path in entries.reduce(.none) { max($0, $1.reach(path)) } },
                         found: { if target.hasRoom(for: $0.path) { missing.append($0) } },
                         unreadable: { failure = failure ?? .copyFailed($0, why: $1) })
        }
        let ignored = try await ignored(missing.filter { $0.kind != .folder }.map(\.path), in: worktree)
        for item in missing where item.kind == .folder || ignored.contains(item.path) {
            try Task.checkCancellation()
            do { try source.clone(item, to: target) } catch let error as Failure { failure = failure ?? error }
        }
        // Last, so that one bad file does not keep the others out.
        if let failure { throw failure }
    }

    /// What git ignores: a folder it ignores as a whole, or a single file.
    private func ignoredPaths(in checkout: String) async throws -> [String] {
        let out = try await run(["--no-optional-locks", "status", "--porcelain", "-z", "--ignored=matching", "--untracked-files=all",
                                 "--no-renames", "--ignore-submodules=all"], in: checkout, mustSucceed: true)
        return out.stdout.split(separator: 0).compactMap { record in
            guard record.starts(with: Data("!! ".utf8)) else { return nil }
            let path = String(decoding: record.dropFirst(3), as: UTF8.self)
            return path.hasSuffix("/") ? String(path.dropLast()) : path
        }
    }

    /// Which of `paths` the worktree's own rules ignore. They are not there yet, so only `check-ignore` can
    /// say. Through a file: the paths may be too many for arguments, and `-z` reads only its input.
    private func ignored(_ paths: [String], in worktree: String) async throws -> Set<String> {
        guard !paths.isEmpty else { return [] }
        let list = FileManager.default.temporaryDirectory.appendingPathComponent("lane-paths-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: list) }
        do { try Data(paths.joined(separator: "\0").utf8).write(to: list) } catch { throw Failure.git(error.localizedDescription) }
        let out = try await run(["-c", "exec git check-ignore -z --stdin < \"$0\"", list.path], in: worktree, executable: "sh")
        // Exit 1 is "none of them".
        guard out.exitCode <= 1 else { throw Failure.git(Self.reason(out)) }
        return Set(out.stdout.split(separator: 0).map { String(decoding: $0, as: UTF8.self) })
    }

    // MARK: - git

    private func isAncestor(_ commit: String, of other: String, in checkout: String) async throws -> Bool {
        let out = try await run(["merge-base", "--is-ancestor", commit, other], in: checkout)
        // Anything above 1 is a git that could not say, which is not "no".
        guard out.exitCode <= 1 else { throw Failure.git(Self.reason(out)) }
        return out.exitCode == 0
    }

    @discardableResult
    private func git(_ arguments: [String], in directory: String, orSay why: String? = nil) async throws -> String {
        let out = try await run(arguments, in: directory)
        guard out.exitCode == 0 else { throw Failure.git(why ?? Self.reason(out)) }
        return Self.line(out.stdout)
    }

    private func run(_ arguments: [String], in directory: String, executable: String = "git",
                     mustSucceed: Bool = false) async throws -> CommandResult {
        // Nothing inherited may re-aim git at another repository.
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment = LoginShellPath.repairing(environment, path: loginPath())
        let out: CommandResult
        do {
            // A process group: a hook may leave a process behind that holds the output open.
            out = try await runner.run(executable: executable, arguments: arguments, cwd: URL(fileURLWithPath: directory, isDirectory: true),
                                       environment: environment, processGroup: true, onSpawn: nil)
        } catch let error as CancellationError {
            throw error
        } catch {
            throw Failure.git(error.localizedDescription)
        }
        if mustSucceed, out.exitCode != 0 { throw Failure.git(Self.reason(out)) }
        return out
    }

    private static func line(_ data: Data) -> String {
        let text = String(decoding: data, as: UTF8.self)
        return text.hasSuffix("\n") ? String(text.dropLast()) : text
    }

    /// git's complaint without its advice, which is how to force the thing: an agent may read this.
    private static func reason(_ out: CommandResult) -> String {
        let lines = out.stderr.split(separator: "\n").map(String.init)
        for prefix in ["fatal: ", "error: "] {
            guard let line = lines.first(where: { $0.hasPrefix(prefix) })?.dropFirst(prefix.count) else { continue }
            return String(line.range(of: ", use ").map { line[..<$0.lowerBound] } ?? line)
        }
        return lines.last ?? "git stopped with exit code \(out.exitCode)"
    }
}

/// What is at a path, links not followed.
private enum FileKind {
    case file, link, folder, other

    static func of(_ path: String) -> FileKind? { stat(path).map { of($0) } }

    static func of(_ info: Darwin.stat) -> FileKind {
        switch info.st_mode & S_IFMT {
        case S_IFREG: .file
        case S_IFLNK: .link
        case S_IFDIR: .folder
        default: .other
        }
    }

    static func stat(_ path: String) -> Darwin.stat? {
        var info = Darwin.stat()
        return lstat(path, &info) == 0 ? info : nil
    }
}

/// One entry of a project's copy list: a path from the checkout's top, or a glob. `/`-separated, each part
/// an fnmatch pattern, `**` any number of folders. A matched folder brings what is in it.
private struct CopyEntry {
    /// How much of a path an entry wants: nothing, something deeper in it, or the whole.
    enum Reach: Comparable { case none, below, all }

    private let parts: [String]

    init(_ entry: String) { parts = entry.split(separator: "/").map(String.init).filter { $0 != "." } }

    func reach(_ path: String) -> Reach {
        let names = path.split(separator: "/").map(String.init)
        if (1...max(1, names.count)).contains(where: { Self.matches(parts[...], names.prefix($0)) }) { return .all }
        return Self.leadsBelow(parts[...], names[...]) ? .below : .none
    }

    private static func matches(_ parts: ArraySlice<String>, _ names: ArraySlice<String>) -> Bool {
        guard let part = parts.first else { return names.isEmpty }
        if part == "**" { return (names.startIndex...names.endIndex).contains { matches(parts.dropFirst(), names[$0...]) } }
        guard let name = names.first, fits(part, name) else { return false }
        return matches(parts.dropFirst(), names.dropFirst())
    }

    private static func leadsBelow(_ parts: ArraySlice<String>, _ names: ArraySlice<String>) -> Bool {
        guard let part = parts.first else { return false }
        guard let name = names.first, part != "**" else { return true }
        return fits(part, name) && leadsBelow(parts.dropFirst(), names.dropFirst())
    }

    /// Equal first: a folder may really be called `[id]`.
    private static func fits(_ part: String, _ name: String) -> Bool { part == name || fnmatch(part, name, 0) == 0 }
}

/// The files of one checkout, by their paths from its top.
private struct CheckoutFiles {
    /// A file, a link, or a folder with nothing in it.
    struct Item { var path: String; var kind: FileKind; var bytes: Int64 }

    /// A copied task store would be a second one, and agents would write to it.
    private static let never: Set<String> = [".beads", ".git"]

    let root: String
    /// Where the task store really is, from the top, when `.beads` is a link to a folder of the checkout.
    private let store: String?

    init(root: String) {
        self.root = root
        store = Self.inside(root, CheckoutPath.real(root + "/.beads"))
    }

    /// `path` from the checkout's top, "" for the top itself; nil when it is outside.
    private static func inside(_ root: String, _ path: String?) -> String? {
        guard let path, let top = CheckoutPath.real(root) else { return nil }
        if path == top { return "" }
        return path.hasPrefix(top + "/") ? String(path.dropFirst(top.count + 1)) : nil
    }

    private func full(_ path: String) -> String { root + "/" + path }

    func children(of path: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: full(path))) ?? []).sorted()
    }

    /// Reports what `wanted` takes at and below `path`. Never the task store, git's own files or another
    /// worktree, at any depth and however they were asked for.
    func visit(_ path: String, wanted: @escaping (String) -> CopyEntry.Reach, found: (Item) -> Void, unreadable: (String, String) -> Void) {
        // Lowercased: where the volume ignores case, `.Beads` is the same folder.
        guard !path.split(separator: "/").contains(where: { Self.never.contains($0.lowercased()) }) else { return }
        if let store, (path.lowercased() + "/").hasPrefix(store.lowercased() + "/") { return }
        let reach = wanted(path)
        guard reach != .none, let info = FileKind.stat(full(path)) else { return }
        switch FileKind.of(info) {
        case .file, .link:
            if reach == .all { found(Item(path: path, kind: FileKind.of(info), bytes: Int64(info.st_size))) }
        case .folder:
            guard !isOtherWorktree(path) else { return }
            let names: [String]
            do { names = try FileManager.default.contentsOfDirectory(atPath: full(path)).sorted() } catch {
                // Only a folder that was asked for: `**` also passes folders that belong to another user. And a
                // build may have deleted it meanwhile.
                if reach == .all, FileKind.of(full(path)) != nil { unreadable(path, error.localizedDescription) }
                return
            }
            if names.isEmpty, reach == .all { found(Item(path: path, kind: .folder, bytes: 0)) }
            for name in names {
                visit(path + "/" + name, wanted: reach == .all ? { _ in .all } : wanted, found: found, unreadable: unreadable)
            }
        case .other:
            return   // a socket or a pipe holds nothing to copy
        }
    }

    /// Somebody's checkout, as agents keep them in ignored folders. Its `.git` is a file that names
    /// `<store>/worktrees/<name>`; a submodule's names `<store>/modules/<name>`.
    private func isOtherWorktree(_ path: String) -> Bool {
        let git = full(path) + "/.git"
        guard FileKind.of(git) == .file, let text = try? String(contentsOfFile: git, encoding: .utf8) else { return false }
        let store = text.trimmingCharacters(in: .whitespacesAndNewlines) as NSString
        return (store.deletingLastPathComponent as NSString).lastPathComponent == "worktrees"
    }

    /// Nothing is at `path`, and every folder on the way is a folder or missing. What a checkout has stays,
    /// and a link in it may lead out of it.
    func hasRoom(for path: String) -> Bool {
        var folder = root
        for part in path.split(separator: "/") {
            folder += "/" + part
            guard let kind = FileKind.of(folder) else { return true }
            guard kind == .folder else { return false }
        }
        return false
    }

    func clone(_ item: Item, to target: CheckoutFiles) throws {
        let parts = item.path.split(separator: "/").map(String.init)
        try makeFolders(item.kind == .folder ? parts[...] : parts.dropLast(), in: target)
        let from = full(item.path), to = target.full(item.path)
        switch item.kind {
        case .folder: return
        case .link where try aimedLink(parts, to: to, in: target): return
        default: break
        }
        // A clone takes no space and no time; elsewhere than on APFS this copies. Never over a file.
        guard copyfile(from, to, nil, copyfile_flags_t(COPYFILE_CLONE)) != 0 else { return }
        let why = errno
        if why == EEXIST || FileKind.of(from) == nil { return }
        throw LaneWorktree.Failure.copyFailed(item.path, why: String(cString: strerror(why)))
    }

    private func makeFolders(_ parts: ArraySlice<String>, in target: CheckoutFiles) throws {
        for count in stride(from: 1, through: parts.count, by: 1) {
            let path = parts.prefix(count).joined(separator: "/")
            // Always writable: a read-only folder could be neither completed nor removed.
            let mode = (FileKind.stat(full(path))?.st_mode ?? 0o755) & 0o777 | 0o700
            guard mkdir(target.full(path), mode) != 0, errno != EEXIST else { continue }
            throw LaneWorktree.Failure.copyFailed(path, why: String(cString: strerror(errno)))
        }
    }

    /// A link to a place in this checkout is aimed at the same place in `target`: through a copy of it, a build
    /// there would write here. A relative one that leaves the checkout is made absolute: from another folder it
    /// would lead elsewhere. False for a link that is right as it is.
    private func aimedLink(_ parts: [String], to: String, in target: CheckoutFiles) throws -> Bool {
        let path = parts.joined(separator: "/")
        guard let leads = try? FileManager.default.destinationOfSymbolicLink(atPath: full(path)) else { return false }
        if !leads.hasPrefix("/") {
            var depth = parts.count - 1, leaves = false
            for part in leads.split(separator: "/") where part != "." {
                depth += part == ".." ? -1 : 1
                leaves = leaves || depth < 0
            }
            guard leaves else { return false }
        }
        let place = leads.hasPrefix("/") ? leads : ([root] + parts.dropLast() + [leads]).joined(separator: "/")
        // Only its folder is resolved: a link that leads to another link still does.
        let name = (place as NSString).lastPathComponent, folder = (place as NSString).deletingLastPathComponent
        let real = Self.inside(root, CheckoutPath.real(place)) == "" || name == ".." || name == "."
            ? CheckoutPath.real(place) : CheckoutPath.real(folder).map { ($0 == "/" ? "" : $0) + "/" + name }
        let aim: String
        if let inside = Self.inside(root, real) {
            aim = inside.isEmpty ? target.root : target.full(inside)
        } else {
            guard !leads.hasPrefix("/") else { return false }
            aim = real ?? place
        }
        guard symlink(aim, to) != 0, errno != EEXIST else { return true }
        throw LaneWorktree.Failure.copyFailed(path, why: String(cString: strerror(errno)))
    }
}
