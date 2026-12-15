import Foundation
import IntakeKit

/// The git of a landing: a lane merged with main in the landing worktree, main fast-forwarded to that
/// merge inside the main checkout, and main brought back into a lane.
///
/// The main checkout and the lanes hold people's and agents' uncommitted edits. There, the only command
/// that writes files is a fast-forward that refuses to touch an edited, untracked or ignored file. Only the
/// landing worktree is ever cleaned.
///
/// Git does not refuse when a file was deleted or moved away without a commit: it writes the old name
/// again. `land` looks for that itself, as the last thing before the fast-forward, but the two are separate
/// commands. A file deleted in the moment between them comes back.
struct LandingGit: Sendable {
    enum Merge: Equatable { case built(String), conflicts([String]), nothingToLand, failed(String) }
    /// `inTheWay` says what is, mostly in git's own words. `busy`: another git command holds the checkout's
    /// index, so try again soon. `partly`: git stopped after it wrote these files, and main has not moved. A
    /// person has to look, since nothing tells the landing's files from an agent's there any more.
    enum Landed: Equatable { case landed, mainMoved, inTheWay(String), wrongBranch(String?), busy, partly([String]), failed(String) }
    enum Update: Equatable { case upToDate, updated(String), conflicts([String]), busy(String), partly([String]) }

    /// How long git may take to answer a question.
    static let patience: TimeInterval = 60
    /// How long a step that writes may take. The commit runs the project's own hooks.
    static let defaultLimit: TimeInterval = 30 * 60
    /// Main's copy of this folder always wins: the one task store is in the main checkout.
    private static let tasks = ".beads"
    private static let landingName = "_landing"
    private static let noAnswer = "git did not answer"
    /// How many paths one command is given, well inside the argument limit.
    private static let batch = 200

    private let runner: CommandRunner
    private let limit: TimeInterval
    private let environment: @Sendable () async -> [String: String]

    init(runner: CommandRunner = SystemCommandRunner(), limit: TimeInterval = LandingGit.defaultLimit,
         environment: @escaping @Sendable () async -> [String: String] = { await LandingGit.loginEnvironment() }) {
        self.runner = runner
        self.limit = limit
        self.environment = environment
    }

    /// With the login shell's PATH, and waiting for it: hooks need their tools, and a fast-forward that
    /// cannot find a file's filter (Git LFS) stops halfway through the checkout.
    static func loginEnvironment() async -> [String: String] {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .utility).async { done.resume(returning: LoginShellPath.repairing()) }
        }
    }

    // MARK: Questions

    /// Nil when no branch is checked out, or git cannot say.
    func branch(of checkout: String) async -> String? {
        guard let out = await git(["symbolic-ref", "--short", "-q", "HEAD"], in: checkout), out.exitCode == 0 else { return nil }
        return Self.line(out)
    }

    func tip(_ ref: String, in checkout: String) async -> String? {
        guard let out = await git(["rev-parse", "--verify", "-q", "--end-of-options", "\(ref)^{commit}"], in: checkout),
              out.exitCode == 0 else { return nil }
        return Self.line(out)
    }

    /// true / false; nil = could not tell. An unknown commit is `.some(true)`: it can never arrive, so
    /// nothing may wait for it.
    func contains(_ commit: String, in ref: String, checkout: String) async -> Bool? {
        // The ref first: when it cannot be read either, the commit is not what is missing.
        guard let tip = await tip(ref, in: checkout),
              let known = await git(["rev-parse", "--verify", "-q", "--end-of-options", "\(commit)^{commit}"], in: checkout)
        else { return nil }
        switch known.exitCode {
        case 0: return await isAncestor(Self.line(known), of: tip, in: checkout)
        case 1: return true
        default: return nil
        }
    }

    /// Both names of a rename, without the task files.
    func changed(from: String, to: String, in checkout: String) async -> Set<String>? {
        guard let from = await tip(from, in: checkout), let to = await tip(to, in: checkout),
              let out = await git(["diff-tree", "-r", "-z", "--name-only", "--no-renames", "--ignore-submodules=none", from, to], in: checkout),
              out.exitCode == 0 else { return nil }
        return Set(Self.paths(out))
    }

    private func isAncestor(_ commit: String, of other: String, in checkout: String) async -> Bool? {
        switch await git(["merge-base", "--is-ancestor", commit, other], in: checkout)?.exitCode {
        case 0: true
        case 1: false
        default: nil
        }
    }

    // MARK: Building a merge, in the landing worktree

    func build(main: String, lane: String, message: String, in landing: String) async -> Merge {
        if let why = await notALandingWorktree(landing) { return .failed(why) }
        // Commits from here on: agents move main at any moment, and every step must mean the same one.
        guard let main = await tip(main, in: landing) else { return .failed("There is no commit \(main).") }
        guard let lane = await tip(lane, in: landing) else { return .failed("There is no commit \(lane).") }
        switch await isAncestor(lane, of: main, in: landing) {
        case true: return .nothingToLand
        case nil: return .failed(Self.noAnswer)
        default: break
        }
        // `-f` also drops a merge that was left unfinished; `-ff` a submodule that main does not have.
        if let why = await failure([["checkout", "-q", "-f", "--detach", main], ["clean", "-ffdq"]], in: landing) { return .failed(why) }
        guard let merge = await git(["merge", "--no-ff", "--no-commit", lane], in: landing, within: limit) else { return .failed(Self.noAnswer) }
        // Exit 1 is a conflict, which may be in the task files only.
        guard merge.exitCode <= 1, await tip("MERGE_HEAD", in: landing) == lane else { return .failed(Self.words(merge)) }
        return await commit(onto: main, message: message, amend: false, fresh: true, in: landing)
    }

    /// Commits the merge once its conflicts are resolved. It is the merge that is open in `landing`, which
    /// may be of an older main: `land` then says that main moved.
    func conclude(main: String, lane: String, message: String, in landing: String) async -> Merge {
        if let why = await notALandingWorktree(landing) { return .failed(why) }
        guard let mainTip = await tip(main, in: landing), let laneTip = await tip(lane, in: landing),
              let head = await tip("HEAD", in: landing) else { return .failed(Self.noAnswer) }
        var base = head, merged = await tip("MERGE_HEAD", in: landing)
        let amend = merged == nil
        if amend {
            // An agent may have committed the merge itself.
            guard let out = await git(["rev-list", "--parents", "-n", "1", head], in: landing), out.exitCode == 0 else { return .failed(Self.noAnswer) }
            let parents = Self.line(out).split(separator: " ").dropFirst().map(String.init)
            if parents.count == 2, await isAncestor(head, of: mainTip, in: landing) == false { (base, merged) = (parents[0], parents[1]) }
        }
        guard let merged, await isAncestor(base, of: mainTip, in: landing) == true,
              await isAncestor(merged, of: laneTip, in: landing) == true else {
            return .failed("The merge of \(lane) is no longer open.")
        }

        guard let unmerged = await unmerged(in: landing),
              let marked = await leftoverMarkers(base: base, merged: merged, in: landing) else { return .failed(Self.noAnswer) }
        let unresolved = Set(unmerged).union(marked)
        guard unresolved.isEmpty else { return .conflicts(unresolved.sorted()) }
        // Such a file would be there for the tests and missing from the merge.
        guard let others = await git(["ls-files", "-z", "--others", "--exclude-standard"], in: landing), others.exitCode == 0 else {
            return .failed(Self.noAnswer)
        }
        let unknown = Self.paths(others)
        guard unknown.isEmpty else { return .failed("These new files are not in the merge: \(unknown.joined(separator: ", ")).") }
        // An edit made after the file was added is part of the resolution. A submodule is not: its folder is
        // still at main's commit, and adding it would undo the lane's.
        guard let edited = await git(["diff", "--name-only", "-z", "--no-renames", "--ignore-submodules=all"], in: landing),
              edited.exitCode == 0 else { return .failed(Self.noAnswer) }
        for paths in Self.batches(Set(Self.paths(edited)).sorted()) {
            if let why = await failure([["--literal-pathspecs", "add", "-u", "--"] + paths], in: landing) { return .failed(why) }
        }
        return await commit(onto: base, message: message, amend: amend, fresh: false, in: landing)
    }

    /// Restoring the folder by `checkout` or `restore`, or a merge driver, each kept some lane change.
    /// `-x`: a `beads.db` that the lane committed is ignored once main's files are back, and would stay as a
    /// second task store. `fresh`: nobody has worked in the folder, so what its submodules hold is left over.
    private func commit(onto main: String, message: String, amend: Bool, fresh: Bool, in landing: String) async -> Merge {
        if let why = await failure([["reset", "-q", main, "--", Self.tasks], ["clean", "-ffdxq", "--", Self.tasks],
                                    ["checkout-index", "-fa"]], in: landing) { return .failed(why) }
        guard let conflicts = await unmerged(in: landing),
              let staged = await git(["diff", "--cached", "--raw", "--no-abbrev", "-z", "--no-renames", "--ignore-submodules=none", main], in: landing),
              staged.exitCode == 0 else { return .failed(Self.noAnswer) }
        // Git leaves the folder of a submodule that the merge removes.
        for gone in Self.changes(staged) where gone.was == Change.submodule && gone.status == "D" {
            if let why = await failure([["--literal-pathspecs", "clean", "-ffdq", "--", gone.path]], in: landing) { return .failed(why) }
        }
        guard conflicts.isEmpty else { return .conflicts(conflicts) }
        if let why = await failure([["commit"] + (amend ? ["--amend"] : []) + ["-m", message]], in: landing) { return .failed(why) }
        // A hook can stage files.
        guard let same = await git(["diff", "--quiet", main, "HEAD", "--", Self.tasks], in: landing), same.exitCode <= 1 else {
            return .failed(Self.noAnswer)
        }
        guard same.exitCode == 0 else { return .failed("A commit hook changed the task files in the merge.") }
        if let why = await moveSubmodules(in: landing, force: fresh) { return .failed(why) }
        // The tests run on this folder, so it must be the merge: a hook may have written files and not staged them.
        guard let left = await git(["status", "--porcelain", "-z", "--no-renames", "--untracked-files=all", "--ignore-submodules=none"], in: landing),
              left.exitCode == 0 else { return .failed(Self.noAnswer) }
        let unlike = Self.records(left).map { String($0.dropFirst(3)) }
        guard unlike.isEmpty else { return .failed("After the commit, these files differ from the merge: \(unlike.joined(separator: ", ")).") }
        guard let merge = await tip("HEAD", in: landing) else { return .failed(Self.noAnswer) }
        return .built(merge)
    }

    /// Puts every submodule that is checked out under `folder` at the commit it has there. Answers why it
    /// could not. Never `git submodule update`: it clones one that only another worktree has, and fetches.
    private func moveSubmodules(in folder: String, force: Bool) async -> String? {
        guard let index = await git(["ls-files", "-z", "--stage"], in: folder), index.exitCode == 0 else { return Self.noAnswer }
        for entry in Self.records(index) where entry.hasPrefix(Change.submodule + " ") {
            // "<mode> <commit> <stage>\t<path>"
            guard let tab = entry.firstIndex(of: "\t") else { continue }
            let path = String(entry[entry.index(after: tab)...]), commit = String(entry[..<tab].split(separator: " ")[1])
            let inside = folder + "/" + path
            guard Self.kind(inside + "/.git") != nil else { continue }
            // One that was copied from the main checkout still has its files there, and they would be overwritten.
            guard let top = await git(["rev-parse", "--show-toplevel"], in: inside), top.exitCode == 0,
                  let real = CheckoutPath.real(inside), CheckoutPath.real(Self.line(top)) == real else {
                return "The submodule \(path) in the landing worktree is not a checkout of its own."
            }
            guard let known = await git(["cat-file", "-e", commit + "^{commit}"], in: inside, offline: true) else { return Self.noAnswer }
            guard known.exitCode == 0 else {
                return "The submodule \(path) needs its commit \(commit.prefix(12)), which the landing worktree does not have."
            }
            let steps = force ? [["checkout", "-q", "-f", "--detach", commit], ["clean", "-ffdq"]] : [["checkout", "-q", "--detach", commit]]
            for step in steps {
                guard let out = await git(step, in: inside, within: limit, offline: true) else { return Self.noAnswer }
                if out.exitCode != 0 { return "The submodule \(path): \(Self.words(out))" }
            }
            if let why = await moveSubmodules(in: inside, force: force) { return why }
        }
        return nil
    }

    /// Why nothing may be built here, or nil. Building throws away every change in the folder, so it must
    /// be a worktree of its own, with no branch and with the landing worktree's name. The main checkout, a
    /// lane (which has no branch during a rebase), and a missing folder inside some other repository are not.
    private func notALandingWorktree(_ folder: String) async -> String? {
        guard let out = await git(["rev-parse", "--path-format=absolute", "--show-toplevel", "--absolute-git-dir", "--git-common-dir",
                                   "--symbolic-full-name", "HEAD"], in: folder), out.exitCode == 0 else {
            return "The landing worktree is missing."
        }
        let facts = Self.line(out).components(separatedBy: "\n")
        guard facts.count == 4, let top = CheckoutPath.real(facts[0]), top == CheckoutPath.real(folder),
              top.hasSuffix("/" + Self.landingName), facts[1] != facts[2], facts[3] == "HEAD" else { return "This folder is not the landing worktree." }
        return nil
    }

    private func unmerged(in checkout: String) async -> [String]? {
        guard let out = await git(["diff", "--name-only", "-z", "--diff-filter=U"], in: checkout), out.exitCode == 0 else { return nil }
        return Set(Self.paths(out)).sorted()
    }

    /// Files with a conflict marker that neither side had: a lane may carry text that looks like one.
    private func leftoverMarkers(base: String, merged: String, in landing: String) async -> [String]? {
        guard let changed = await git(["diff", "--name-only", "-z", "--no-renames", "--diff-filter=d", base], in: landing),
              changed.exitCode == 0 else { return nil }
        var left: [String] = []
        for paths in Self.batches(Set(Self.paths(changed)).filter { Self.kind(landing + "/" + $0) == S_IFREG }.sorted()) {
            // A project can ask for markers of another length.
            guard let attributes = await git(["check-attr", "-z", "conflict-marker-size", "--"] + paths, in: landing),
                  attributes.exitCode == 0 else { return nil }
            let fields = attributes.stdout.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
            guard fields.count >= paths.count * 3 else { return nil }
            for (index, path) in paths.enumerated() {
                let size = Int(fields[index * 3 + 2]).flatMap { $0 > 0 ? $0 : nil } ?? 7
                guard let file = try? Data(contentsOf: URL(fileURLWithPath: landing + "/" + path), options: .mappedIfSafe) else { return nil }
                let found = Self.markers(file, size: size)
                if found.isEmpty { continue }
                var known: Set<String> = []
                for side in [base, merged] {
                    guard let blob = await git(["cat-file", "blob", "\(side):\(path)"], in: landing) else { return nil }
                    if blob.exitCode == 0 { known.formUnion(Self.markers(blob.stdout, size: size)) }
                }
                if !found.isSubset(of: known) { left.append(path) }
            }
        }
        return left
    }

    private static func markers(_ file: Data, size: Int) -> Set<String> {
        var found: Set<String> = []
        file.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            guard let base = bytes.baseAddress else { return }
            var start = 0
            while start < bytes.count {
                let end = memchr(base + start, 0x0A, bytes.count - start).map { base.distance(to: UnsafeRawPointer($0)) } ?? bytes.count
                defer { start = end + 1 }
                let first = bytes[start]
                guard end - start >= size, "<>|=".utf8.contains(first), bytes[start..<(start + size)].allSatisfy({ $0 == first }) else { continue }
                let text = String(decoding: bytes[start..<end], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                let rest = text.dropFirst(size)
                if rest.isEmpty || (first != UInt8(ascii: "=") && rest.first?.isWhitespace == true) { found.insert(text) }
            }
        }
        return found
    }

    // MARK: Fast-forwards, in a checkout people work in

    func land(_ merge: String, branch: String, checkout: String) async -> Landed {
        if let elsewhere = await notOn(branch, in: checkout) { return elsewhere }
        guard let facts = await git(["rev-parse", "--path-format=absolute", "--show-toplevel", "--git-path", "index.lock"], in: checkout),
              facts.exitCode == 0, let old = await tip("HEAD", in: checkout) else { return .failed(Self.noAnswer) }
        let places = Self.line(facts).components(separatedBy: "\n")
        guard places.count == 2 else { return .failed("This folder's name cannot be used.") }
        let top = places[0], lock = places[1]
        // Git also answers 1, as for a file in the way, when there is no such commit.
        guard let merge = await tip(merge, in: top) else { return .failed("There is no commit \(merge).") }
        guard let landed = await isAncestor(merge, of: old, in: top), let forward = await isAncestor(old, of: merge, in: top),
              let listed = await git(["diff-tree", "-r", "-z", "--no-renames", "--ignore-submodules=none", old, merge], in: top),
              listed.exitCode == 0 else { return .failed(Self.noAnswer) }
        if landed { return .landed }
        guard forward else { return .mainMoved }
        let changes = Self.changes(listed)
        let there = Set(changes.map(\.path).filter { Self.kind(top + "/" + $0) != nil })

        // Git empties a submodule's folder to put a file there, edits and all.
        let replaced = changes.filter { $0.was == Change.submodule && $0.mode != Change.none && $0.mode != Change.submodule }.map(\.path)
            .filter { (try? FileManager.default.contentsOfDirectory(atPath: top + "/" + $0))?.isEmpty == false }
        guard replaced.isEmpty else {
            return .inTheWay("These submodules are checked out here, and would be replaced: \(replaced.joined(separator: ", ")).")
        }
        if let elsewhere = await notOn(branch, in: top) { return elsewhere }
        // Nothing may come between this and the fast-forward.
        guard let missing = await git(["ls-files", "-d", "-z"], in: top), missing.exitCode == 0 else { return .failed(Self.noAnswer) }
        let deleted = Set(Self.records(missing))
        let ownLinks = Set(changes.filter { $0.was == Change.link }.map(\.path))
        let gone = changes.map(\.path).filter { path in
            deleted.contains(path) || Self.linkAbove(path, in: top).map { !ownLinks.contains($0) } == true
        }
        guard gone.isEmpty else {
            let written = await halfWritten(changes, before: nil, in: top)
            return written.isEmpty ? .inTheWay("These files were deleted or moved here, without a commit: \(gone.joined(separator: ", ")).")
                : .partly(written)
        }
        // Never stopped: git killed while it writes the checkout leaves half a landing there.
        guard let out = await git(["merge", "--ff-only", "--no-autostash", "--no-overwrite-ignore", merge], in: top,
                                  within: limit, stop: false, config: Self.noMergeOptions(branch)) else {
            return await isAncestor(merge, of: branch, in: top) == true ? .landed : .failed(Self.noAnswer)
        }
        if out.exitCode == 0 { return await arrived(merge, from: old, on: branch, words: Self.words(out), in: top) }
        // Also the exit code of a merge somebody has open and of a filter that failed, and then building
        // again would go on for ever.
        switch await isAncestor("HEAD", of: merge, in: top) {
        case false: return .mainMoved
        case nil: return .failed(Self.words(out))
        default: break
        }
        let written = await halfWritten(changes, before: there, in: top)
        guard written.isEmpty else { return .partly(written) }
        if out.stderr.contains(lock) { return .busy }
        if out.exitCode == 1 { return .inTheWay(Self.words(out)) }
        return await isMidMerge(top) ? .inTheWay(Self.words(out)) : .failed(Self.words(out))
    }

    /// Nil when `branch` is checked out there.
    private func notOn(_ branch: String, in checkout: String) async -> Landed? {
        guard let head = await git(["symbolic-ref", "--short", "-q", "HEAD"], in: checkout) else { return .failed(Self.noAnswer) }
        switch head.exitCode {
        case 0: return Self.line(head) == branch ? nil : .wrongBranch(Self.line(head))
        case 1: return .wrongBranch(nil)
        default: return .failed(Self.words(head))
        }
    }

    /// After a fast-forward that git calls done: the branch is at the merge, or an agent has committed on top
    /// of it. The merge as a second parent would be a merge that nobody tested.
    private func arrived(_ merge: String, from old: String, on branch: String, words: String, in checkout: String) async -> Landed {
        guard let now = await tip(branch, in: checkout),
              let since = await git(["rev-list", "--first-parent", now, "^" + old], in: checkout), since.exitCode == 0 else { return .failed(Self.noAnswer) }
        if Self.line(since).components(separatedBy: "\n").contains(merge) { return .landed }
        let current = await self.branch(of: checkout)
        return current == branch ? .failed(words) : .wrongBranch(current)
    }

    /// `branch.<name>.mergeOptions` is added to every merge on that branch: `--squash` would leave the landing
    /// staged, and `-s ours` would make another merge. In the environment, since a branch's name may hold a
    /// "=", where `-c` would end the key. Git's short name starts with "heads/" when a tag has the same one.
    private static func noMergeOptions(_ branch: String) -> [String] {
        ([branch] + (branch.hasPrefix("heads/") ? [String(branch.dropFirst(6))] : [])).map { "branch.\($0).mergeOptions" }
    }

    /// What a fast-forward that failed left behind, when the branch has not moved: files that hold the
    /// merge's content, and files that were there `before` and are gone. Asked again later, without `before`,
    /// the written files still tell; an uncommitted edit that is the same to the byte reads as one of them.
    private func halfWritten(_ changes: [Change], before: Set<String>?, in top: String) async -> [String] {
        var found: Set<String> = []
        let candidates = changes.filter { $0.id != $0.oldID && Self.linkAbove($0.path, in: top) == nil }
        let files = candidates.filter { $0.mode.hasPrefix("100") && Self.kind(top + "/" + $0.path) == S_IFREG }
        for some in Self.batches(files) {
            let ids = await contentIDs(some.map(\.path), in: top)
            for (change, id) in zip(some, ids) where change.id == id { found.insert(change.path) }
        }
        for link in candidates where link.mode == Change.link && Self.kind(top + "/" + link.path) == S_IFLNK {
            guard let blob = await git(["cat-file", "blob", link.id], in: top), blob.exitCode == 0,
                  let target = try? FileManager.default.destinationOfSymbolicLink(atPath: top + "/" + link.path) else { continue }
            if blob.stdout == Data(target.utf8) { found.insert(link.path) }
        }
        let gone = changes.filter { Self.kind(top + "/" + $0.path) == nil }
        if let before { found.formUnion(gone.map(\.path).filter(before.contains)) }
        // A file missing on its own may be somebody's deletion. Next to written ones, it is the merge's.
        if !found.isEmpty { found.formUnion(gone.filter { $0.mode == Change.none }.map(\.path)) }
        return found.sorted()
    }

    /// The id git would give each file now, after its filters; nil for one that cannot be read.
    private func contentIDs(_ paths: [String], in top: String) async -> [String?] {
        if let out = await git(["hash-object", "--"] + paths, in: top, within: limit), out.exitCode == 0 {
            let ids = Self.line(out).components(separatedBy: "\n")
            if ids.count == paths.count { return ids }
        }
        guard paths.count > 1 else { return [nil] }
        var ids: [String?] = []
        for path in paths { ids += await contentIDs([path], in: top) }
        return ids
    }

    private func isMidMerge(_ checkout: String) async -> Bool {
        for ref in ["MERGE_HEAD", "CHERRY_PICK_HEAD"] where await tip(ref, in: checkout) != nil { return true }
        guard let out = await git(["ls-files", "-z", "--unmerged"], in: checkout) else { return false }
        return out.exitCode == 0 && !out.stdout.isEmpty
    }

    /// Main into a lane, without stopping its agents: the merge is built away from the checkout, then
    /// fast-forwarded. `git merge` there would refuse while anything is staged, and an agent's commit
    /// would conclude it.
    func update(lane worktree: String, branch: String, main: String) async -> Update {
        guard let tip = await tip(main, in: worktree) else { return .busy("There is no commit \(main).") }
        // Again when an agent commits in between, but not for ever.
        for _ in 0..<3 {
            guard let mine = await self.tip("HEAD", in: worktree), let current = await isAncestor(tip, of: mine, in: worktree),
                  let behind = await isAncestor(mine, of: tip, in: worktree) else { return .busy(Self.noAnswer) }
            if current { return .upToDate }
            var target = tip
            if !behind {
                switch await mergeAside(mine, tip, message: "Merge \(main) into \(branch)", in: worktree) {
                case .built(let commit): target = commit
                case .conflicts(let paths): return .conflicts(paths)
                case .failed(let why): return .busy(why)
                case .nothingToLand: return .upToDate
                }
            }
            switch await land(target, branch: branch, checkout: worktree) {
            case .landed: return .updated(target)
            case .mainMoved: continue
            case .inTheWay(let why), .failed(let why): return .busy(why)
            case .busy: return .busy("Another git command is running there.")
            case .partly(let paths): return .partly(paths)
            case .wrongBranch(let other): return .busy("\(other ?? "No branch") is checked out there, not \(branch).")
            }
        }
        return .busy("\(branch) got a new commit each time.")
    }

    /// The merge of `main` into `lane` as a commit, with main's task files. No file, index or ref of the
    /// checkout changes.
    private func mergeAside(_ lane: String, _ main: String, message: String, in checkout: String) async -> Merge {
        guard let out = await git(["merge-tree", "--write-tree", "-z", "--name-only", "--no-messages", lane, main], in: checkout, within: limit),
              out.exitCode <= 1, let merged = Self.records(out).first else { return .failed(Self.noAnswer) }
        let conflicts = Set(Self.paths(out).dropFirst()).sorted()
        guard conflicts.isEmpty else { return .conflicts(conflicts) }

        let aside = FileManager.default.temporaryDirectory.appendingPathComponent("landing-\(UUID().uuidString)")
        guard (try? FileManager.default.createDirectory(at: aside, withIntermediateDirectories: true)) != nil else {
            return .failed("No temporary folder could be made.")
        }
        defer { try? FileManager.default.removeItem(at: aside) }
        let index = aside.appendingPathComponent("index").path
        if let why = await failure([["read-tree", merged], ["reset", "-q", main, "--", Self.tasks]], in: checkout, index: index) { return .failed(why) }
        guard let tree = await git(["write-tree"], in: checkout, index: index, within: limit) else { return .failed(Self.noAnswer) }
        guard tree.exitCode == 0 else { return .failed(Self.words(tree)) }
        guard let commit = await git(["commit-tree", "-p", lane, "-p", main, "-m", message, Self.line(tree)], in: checkout) else {
            return .failed(Self.noAnswer)
        }
        return commit.exitCode == 0 ? .built(Self.line(commit)) : .failed(Self.words(commit))
    }

    // MARK: Files

    /// One path that differs between two commits.
    private struct Change {
        static let none = "000000", link = "120000", submodule = "160000"
        let was: String, mode: String, oldID: String, id: String, status: String, path: String
    }

    /// `--raw -z`: ":<old mode> <mode> <old id> <id> <status>", NUL, path, NUL.
    private static func changes(_ out: CommandResult) -> [Change] {
        let fields = records(out)
        return stride(from: 0, to: fields.count - 1, by: 2).compactMap { index in
            let facts = fields[index].dropFirst().split(separator: " ").map(String.init)
            guard facts.count == 5 else { return nil }
            return Change(was: facts[0], mode: facts[1], oldID: facts[2], id: facts[3], status: facts[4], path: fields[index + 1])
        }
    }

    /// The type of what is at `path`, without following a link there; nil when there is nothing.
    private static func kind(_ path: String) -> mode_t? {
        var info = stat()
        return lstat(path, &info) == 0 ? info.st_mode & S_IFMT : nil
    }

    /// The first folder of `path` that is a link. Git looks through it, finds the file unchanged, and then
    /// replaces the link with a folder.
    private static func linkAbove(_ path: String, in top: String) -> String? {
        var folder = ""
        for part in path.split(separator: "/").dropLast() {
            folder += (folder.isEmpty ? "" : "/") + part
            if kind(top + "/" + folder) == S_IFLNK { return folder }
        }
        return nil
    }

    private static func batches<T>(_ all: [T]) -> [[T]] {
        stride(from: 0, to: all.count, by: batch).map { Array(all[$0..<min($0 + batch, all.count)]) }
    }

    // MARK: Running git

    private static func line(_ out: CommandResult) -> String {
        String(decoding: out.stdout, as: UTF8.self).trimmingCharacters(in: .newlines)
    }

    private static func words(_ out: CommandResult) -> String {
        for text in [out.stderr, String(decoding: out.stdout, as: UTF8.self)] {
            let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return text }
        }
        return "git stopped with code \(out.exitCode)"
    }

    private static func records(_ out: CommandResult) -> [String] {
        out.stdout.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
    }

    /// NUL-separated paths, without the task files.
    private static func paths(_ out: CommandResult) -> [String] {
        records(out).filter { $0 != tasks && !$0.hasPrefix(tasks + "/") }
    }

    /// Runs `steps` in order and answers what the first one that failed said.
    private func failure(_ steps: [[String]], in checkout: String, index: String? = nil) async -> String? {
        for step in steps {
            guard let out = await git(step, in: checkout, index: index, within: limit) else { return Self.noAnswer }
            if out.exitCode != 0 { return Self.words(out) }
        }
        return nil
    }

    /// Nil when git could not be started or has not finished in time. It is then stopped, unless `stop` is
    /// false. Cancelling the caller does neither. `config` names settings to empty. `offline`: a commit that a
    /// partial clone lacks is missing, not fetched.
    private func git(_ arguments: [String], in directory: String, index: String? = nil, within seconds: TimeInterval = patience,
                     stop: Bool = true, config: [String] = [], offline: Bool = false) async -> CommandResult? {
        // Nothing inherited may re-aim git at another repository or change what a pathspec means.
        var environment = await environment().filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_TERMINAL_PROMPT"] = "0"
        // A question never takes `index.lock` from an agent.
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["GIT_INDEX_FILE"] = index
        if offline { environment["GIT_NO_LAZY_FETCH"] = "1" }
        if !config.isEmpty { environment["GIT_CONFIG_COUNT"] = String(config.count) }
        for (number, key) in config.enumerated() {
            environment["GIT_CONFIG_KEY_\(number)"] = key
            environment["GIT_CONFIG_VALUE_\(number)"] = ""
        }
        let runner = runner, cwd = URL(fileURLWithPath: directory, isDirectory: true)
        let run = Task.detached { [environment] in
            try? await runner.run(executable: "git", arguments: arguments, cwd: cwd, environment: environment,
                                  processGroup: true, onSpawn: nil)
        }
        let (answers, answer) = AsyncStream.makeStream(of: CommandResult?.self)
        let timer = Task.detached {
            guard (try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))) != nil else { return }
            answer.yield(nil)
            if stop { run.cancel() }
        }
        Task.detached {
            answer.yield(await run.value)
            timer.cancel()
        }
        // Detached, so that a cancelled caller still gets the answer.
        return await Task.detached { () -> CommandResult? in
            for await first in answers { return first }
            return nil
        }.value
    }
}
