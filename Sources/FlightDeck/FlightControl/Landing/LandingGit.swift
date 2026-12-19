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
    /// Notes in a checkout's git directory, where no status shows them and an app restart does not lose them.
    private static let asCheckedOut = "flight-deck-landing", partlyWritten = "flight-deck-partly", asTested = "flight-deck-tested"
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

    /// Which branch of a project is main: what lanes are cut from, compared with and landed on.
    enum Main: Equatable {
        case branch(String)
        /// Why none is.
        case missing(String)
        case unknown
        /// No approved settings name one: they wait for the person's approval, or are gone (the file is deleted or
        /// `gate` is empty). Nobody chose a branch then, git's own default included, so nothing is cut from it,
        /// merged from it, compared with it or noted as landed on it. The text says why, and what to do.
        case unapproved(String)
    }

    /// `name` is the project's own setting. A wrong one is an error, and no other branch takes its place: a
    /// lane would land there. Without one: the branch that the remote calls its default, if it is here, then
    /// `main`, then `master`, then what the main checkout is on.
    func mainBranch(named name: String?, in checkout: String) async -> Main {
        guard let branches = await branches(in: checkout) else { return .unknown }
        return Self.mainBranch(named: name, among: branches)
    }

    static func mainBranch(named name: String?, among branches: Branches) -> Main {
        if let name {
            return branches.tips[name] == nil ? .missing("there is no branch \(name), which the project's settings name as main") : .branch(name)
        }
        for case let usual? in [branches.remoteDefault, "main", "master", branches.current] where branches.tips[usual] != nil {
            return .branch(usual)
        }
        return .missing("the main checkout is on no branch")
    }

    /// Local branches only. Nil when git could not say, which is not "none".
    struct Branches: Equatable {
        /// Branch → its commit.
        var tips: [String: String] = [:]
        /// The one checked out in the folder that was asked about.
        var current: String?
        /// What `origin/HEAD` names.
        var remoteDefault: String?
    }

    func branches(in checkout: String) async -> Branches? {
        guard let out = await git(["for-each-ref", "--format=%(HEAD)%(objectname) %(refname) %(symref)", "refs/heads", "refs/remotes/origin/HEAD"],
                                  in: checkout), out.exitCode == 0 else { return nil }
        var found = Branches()
        for line in String(decoding: out.stdout, as: UTF8.self).split(separator: "\n") {
            let parts = line.dropFirst().split(separator: " ", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 3 else { continue }
            if parts[1].hasPrefix("refs/heads/") {
                let name = String(parts[1].dropFirst("refs/heads/".count))
                found.tips[name] = parts[0]
                if line.hasPrefix("*") { found.current = name }
            } else if parts[2].hasPrefix("refs/remotes/origin/") {
                found.remoteDefault = String(parts[2].dropFirst("refs/remotes/origin/".count))
            }
        }
        return found
    }

    /// How a lane's worktree stands to its branch. Only what is committed on the branch ever lands.
    enum Place: Equatable {
        case clean
        /// On the branch, with these files changed or new. Ignored files do not count.
        case changed([String])
        /// On this branch instead, or on none.
        case elsewhere(String?)
    }

    /// Nil when git could not say.
    func place(of worktree: String, on branch: String) async -> Place? {
        // With its own flags: a user's `status.showUntrackedFiles=no` hides new files.
        guard let out = await git(["status", "--porcelain=v2", "--branch", "-z", "--untracked-files=all", "--ignore-submodules=none",
                                   "--no-renames"], in: worktree), out.exitCode == 0 else { return nil }
        var head: String?, files: [String] = []
        for record in out.stdout.split(separator: 0) {
            let line = String(decoding: record, as: UTF8.self)
            if line.hasPrefix("# branch.head ") { head = String(line.dropFirst("# branch.head ".count)) }
            // How many fields come before the path: a changed file, an unmerged one, a new one.
            guard let fields = ["1": 8, "u": 10, "?": 1][line.prefix(1)] else { continue }
            let parts = line.split(separator: " ", maxSplits: fields, omittingEmptySubsequences: false)
            if parts.count == fields + 1 { files.append(String(parts[fields])) }
        }
        guard let head else { return nil }
        if head != branch { return .elsewhere(head == "(detached)" ? nil : head) }
        return files.isEmpty ? .clean : .changed(files.sorted())
    }

    /// Both names of a rename, without the task files.
    func changed(from: String, to: String, in checkout: String) async -> Set<String>? {
        guard let from = await tip(from, in: checkout), let to = await tip(to, in: checkout),
              let out = await git(["diff-tree", "-r", "-z", "--name-only", "--no-renames", "--ignore-submodules=none", from, to], in: checkout),
              out.exitCode == 0 else { return nil }
        return Set(Self.paths(out))
    }

    /// The last commit that both have. Nil when git could not say, or they have none.
    func base(_ one: String, _ other: String, in checkout: String) async -> String? {
        guard let one = await tip(one, in: checkout), let other = await tip(other, in: checkout),
              let out = await git(["merge-base", one, other], in: checkout), out.exitCode == 0 else { return nil }
        return Self.line(out)
    }

    /// The commits of `to` that `from` lacks and that touch one of `files`, newest first and at most `most`.
    func commits(from: String, to: String, touching files: [String], most: Int, in checkout: String) async -> [String]? {
        guard let from = await tip(from, in: checkout), let to = await tip(to, in: checkout),
              let out = await git(["--literal-pathspecs", "rev-list", "--no-merges", "--max-count=\(most)", to, "^" + from, "--"] + files.prefix(Self.batch),
                                  in: checkout), out.exitCode == 0 else { return nil }
        return Self.line(out).split(separator: "\n").map(String.init)
    }

    /// Every commit of `to` that `from` lacks.
    func commits(from: String, to: String, in checkout: String) async -> Set<String>? {
        guard let from = await tip(from, in: checkout), let to = await tip(to, in: checkout),
              let out = await git(["rev-list", to, "^" + from], in: checkout), out.exitCode == 0 else { return nil }
        return Set(Self.line(out).split(separator: "\n").map(String.init))
    }

    /// What is open in the landing worktree: the commit it is on, and the two that this commit merged, if it
    /// is a merge.
    func merged(in landing: String) async -> (head: String, parents: [String])? {
        guard let out = await git(["rev-list", "--parents", "-n", "1", "HEAD"], in: landing), out.exitCode == 0 else { return nil }
        let ids = Self.line(out).split(separator: " ").map(String.init)
        return ids.first.map { ($0, Array(ids.dropFirst())) }
    }

    /// `contains`, for a commit that is known to be there.
    func isIn(_ commit: String, _ ref: String, in checkout: String) async -> Bool? { await isAncestor(commit, of: ref, in: checkout) }

    /// Commits of a branch whose changes are compared one by one.
    private static let mostCompared = 200

    /// Whether `tip` has the changes of `commit` and of every commit before it that `tip` lacks, under other ids:
    /// somebody rebased or cherry-picked them by hand and kept the branch. False for more than `mostCompared`.
    /// A squash of several commits into one is not seen. Nil when git could not say.
    func hasSameChanges(as commit: String, in tip: String, checkout: String) async -> Bool? {
        guard let count = await git(["rev-list", "--count", "--max-count=\(Self.mostCompared + 1)", commit, "^" + tip], in: checkout),
              count.exitCode == 0, let number = Int(Self.line(count)) else { return nil }
        guard number <= Self.mostCompared else { return false }
        guard let out = await git(["cherry", tip, commit], in: checkout), out.exitCode == 0 else { return nil }
        guard Self.line(out).split(separator: "\n").allSatisfy({ $0.hasPrefix("- ") }) else { return false }
        // Merges are not in that list. `--cc` shows what one has that neither of its sides had.
        guard let merges = await git(["log", "--merges", "--cc", "--format=", "--no-show-signature", "--no-ext-diff", "--no-textconv", "--no-color", commit, "^" + tip], in: checkout),
              merges.exitCode == 0 else { return nil }
        return Self.line(merges).isEmpty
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
        // Some files differ from their commit however they are checked out: CRLF in a `text` file, a raw file
        // under an LFS pattern, two names that differ only in case. Git will not merge over one. A missing file
        // it takes for an unchanged one, and the checkout at the end writes it again.
        guard let odd = await differing(in: landing) else { return .failed(Self.noAnswer) }
        for path in odd.keys where [S_IFREG, S_IFLNK].contains(Self.kind(landing + "/" + path)) {
            try? FileManager.default.removeItem(atPath: landing + "/" + path)
        }
        guard let merge = await git(["merge", "--no-ff", "--no-commit", lane], in: landing, within: limit) else { return .failed(Self.noAnswer) }
        // Exit 1 is a conflict, which may be in the task files only.
        guard merge.exitCode <= 1, await tip("MERGE_HEAD", in: landing) == lane else { return .failed(Self.words(merge)) }
        let built = await commit(onto: main, message: message, amend: false, fresh: true, in: landing)
        if case .conflicts = built {
            // `conclude` must tell the resolution from the files that always differ.
            guard let odd = await differing(in: landing), await note(odd, as: Self.asCheckedOut, in: landing) else { return .failed(Self.noAnswer) }
        }
        return built
    }

    /// Puts the landing worktree at `commit` as a test must find it: an earlier run can have left edits and new
    /// files, and after a run of main it is main that is there. Answers why it could not, or nil.
    func checkOut(_ commit: String, in landing: String) async -> String? {
        if let why = await notALandingWorktree(landing) { return why }
        guard let commit = await tip(commit, in: landing) else { return "There is no commit \(commit)." }
        if let why = await failure([["checkout", "-q", "-f", "--detach", commit], ["clean", "-ffdq"]], in: landing) { return why }
        if let why = await moveSubmodules(in: landing, force: true) { return why }
        // Some files differ from their commit however they are checked out (see `build`).
        guard let odd = await differing(in: landing), await note(odd, as: Self.asTested, in: landing) else { return Self.noAnswer }
        return nil
    }

    /// What is not as `checkOut` left it: another commit, and tracked files, staged or not, that changed since.
    struct Strayed: Equatable {
        var isElsewhere: Bool
        var files: [String]
        var isNothing: Bool { !isElsewhere && files.isEmpty }
    }

    /// Whether a test that ran after `checkOut(commit)` ran on that commit. Nil when git could not say.
    func strayed(from commit: String, in landing: String) async -> Strayed? {
        guard let commit = await tip(commit, in: landing), let head = await tip("HEAD", in: landing), let now = await differing(in: landing),
              let staged = await git(["diff", "--cached", "--name-only", "-z", "--no-renames", "--ignore-submodules=all", commit], in: landing),
              staged.exitCode == 0 else { return nil }
        let before = await noted(Self.asTested, in: landing)
        return Strayed(isElsewhere: head != commit, files: Set(Self.records(staged)).union(now.filter { before[$0.key] != $0.value }.keys).sorted())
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
        guard let edited = await differing(in: landing) else { return .failed(Self.noAnswer) }
        let untouched = await noted(Self.asCheckedOut, in: landing)
        for paths in Self.batches(edited.filter { !Self.isTask($0.key) && untouched[$0.key] != $0.value }.keys.sorted()) {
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
        guard let odd = await differing(in: landing) else { return .failed(Self.noAnswer) }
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
        let unlike = await fingerprints(Self.records(left).map { String($0.dropFirst(3)) }, in: landing)
            .filter { odd[$0.key] != $0.value }.keys.sorted()
        guard unlike.isEmpty else { return .failed("After the commit, these files differ from the merge: \(unlike.joined(separator: ", ")).") }
        guard let merge = await tip("HEAD", in: landing) else { return .failed(Self.noAnswer) }
        return .built(merge)
    }

    /// The files that are not as the index has them, each with what it holds now.
    private func differing(in landing: String) async -> [String: String]? {
        guard let out = await git(["diff", "--name-only", "-z", "--no-renames", "--ignore-submodules=all"], in: landing),
              out.exitCode == 0 else { return nil }
        return await fingerprints(Set(Self.records(out)).sorted(), in: landing)
    }

    private func fingerprints(_ paths: [String], in landing: String) async -> [String: String] {
        var found: [String: String] = [:]
        var files: [String] = []
        for path in paths {
            switch Self.kind(landing + "/" + path) {
            case S_IFREG: files.append(path)
            case S_IFLNK: found[path] = "link " + ((try? FileManager.default.destinationOfSymbolicLink(atPath: landing + "/" + path)) ?? "")
            case nil: found[path] = "nothing"
            default: found[path] = UUID().uuidString   // a folder equals nothing
            }
        }
        for some in Self.batches(files) {
            for (path, id) in zip(some, await contentIDs(some, filtered: false, in: landing)) { found[path] = id ?? UUID().uuidString }
        }
        return found
    }

    /// Puts every submodule that was ever checked out under `folder` at the commit it has there. Answers why
    /// it could not. Never `git submodule update`: it clones one that only another worktree has, and fetches.
    private func moveSubmodules(in folder: String, force: Bool) async -> String? {
        guard let listed = await git(["worktree", "list", "--porcelain", "-z"], in: folder), listed.exitCode == 0 else { return Self.noAnswer }
        // The main checkout comes first.
        let checkouts = Self.records(listed).filter { $0.hasPrefix("worktree ") }.map { String($0.dropFirst(9)) }
            .filter { CheckoutPath.real($0) != CheckoutPath.real(folder) }
        return await moveSubmodules(in: folder, copies: checkouts, force: force)
    }

    /// `copies`: where else on this disk the repository in `folder` is checked out.
    private func moveSubmodules(in folder: String, copies: [String], force: Bool) async -> String? {
        guard let index = await git(["ls-files", "-z", "--stage"], in: folder), index.exitCode == 0 else { return Self.noAnswer }
        for entry in Self.records(index) where entry.hasPrefix(Change.submodule + " ") {
            // "<mode> <commit> <stage>\t<path>"
            guard let tab = entry.firstIndex(of: "\t") else { continue }
            let path = String(entry[entry.index(after: tab)...]), commit = String(entry[..<tab].split(separator: " ")[1])
            let inside = folder + "/" + path
            var force = force
            if Self.kind(inside + "/.git") == nil {
                guard await bringBack(path, in: folder) else { continue }
                force = true
            }
            // One that was copied from the main checkout still has its files there, and they would be overwritten.
            guard let top = await git(["rev-parse", "--show-toplevel"], in: inside), top.exitCode == 0,
                  let real = CheckoutPath.real(inside), CheckoutPath.real(Self.line(top)) == real else {
                return "The submodule \(path) in the landing worktree is not a checkout of its own."
            }
            let others = copies.map { $0 + "/" + path }
            guard let known = await has(commit, in: inside, copies: others) else { return Self.noAnswer }
            guard known else { return "The submodule \(path) needs its commit \(commit.prefix(12)), which no checkout of this project has." }
            let steps = force ? [["checkout", "-q", "-f", "--detach", commit], ["clean", "-ffdq"]] : [["checkout", "-q", "--detach", commit]]
            for step in steps {
                guard let out = await git(step, in: inside, within: limit, offline: true) else { return Self.noAnswer }
                if out.exitCode != 0 { return "The submodule \(path): \(Self.words(out))" }
            }
            if let why = await moveSubmodules(in: inside, copies: others, force: force) { return why }
        }
        return nil
    }

    /// Whether the submodule in `folder` has `commit`, after looking for it in its other copies on this disk.
    private func has(_ commit: String, in folder: String, copies: [String]) async -> Bool? {
        for copy in [nil] + copies.map(Optional.some) {
            if let copy {
                guard Self.kind(copy + "/.git") != nil else { continue }
                // Only since version 2 may a commit that no branch has be asked for.
                guard await git(["fetch", "-q", "--no-tags", "--no-recurse-submodules", "--no-write-fetch-head", "--no-auto-maintenance", copy, commit],
                                in: folder, within: limit, config: ["protocol.version": "2"], offline: true) != nil else { return nil }
            }
            guard let known = await git(["cat-file", "-e", commit + "^{commit}"], in: folder, offline: true) else { return nil }
            if known.exitCode == 0 { return true }
        }
        return false
    }

    /// A lane that removes a submodule takes its folder away, and the next merge may have it again. Its
    /// repository is still there. False when it was never checked out here.
    private func bringBack(_ path: String, in folder: String) async -> Bool {
        guard let names = await git(["config", "-z", "-f", ".gitmodules", "--get-regexp", "^submodule\\..*\\.path$"], in: folder),
              let own = await git(["rev-parse", "--absolute-git-dir"], in: folder), own.exitCode == 0 else { return false }
        // "submodule.<name>.path\n<path>"
        guard let key = Self.records(names).first(where: { $0.hasSuffix("\n" + path) })?.dropLast(path.count + 1) else { return false }
        let name = key.dropFirst("submodule.".count).dropLast(".path".count)
        let repository = Self.line(own) + "/modules/" + name, inside = folder + "/" + path
        guard !name.split(separator: "/").contains(".."), Self.kind(repository + "/HEAD") == S_IFREG,
              (try? FileManager.default.contentsOfDirectory(atPath: inside))?.isEmpty != false,
              (try? FileManager.default.createDirectory(atPath: inside, withIntermediateDirectories: true)) != nil,
              (try? Data("gitdir: \(repository)\n".utf8).write(to: URL(fileURLWithPath: inside + "/.git"))) != nil else { return false }
        // It may come back in another place.
        return await git(["config", "-f", repository + "/config", "core.worktree", inside], in: folder)?.exitCode == 0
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
        if landed {
            await forget(Self.partlyWritten, in: top)
            return .landed
        }
        guard forward else { return .mainMoved }
        let changes = Self.changes(listed)
        let there = Set(changes.map(\.path).filter { Self.kind(top + "/" + $0) != nil })
        // An agent's edit may equal the merge. Only what git wrote, now or in an earlier try, is the landing's.
        let same = await holding(changes, in: top)
        let earlier = same.intersection(await noted(Self.partlyWritten, in: top).keys)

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
        let gone = changes.filter { $0.mode != Change.none }.map(\.path).filter { path in
            deleted.contains(path) || Self.linkAbove(path, in: top).map { !ownLinks.contains($0) } == true
        }
        guard gone.isEmpty else {
            return earlier.isEmpty ? .inTheWay("These files were deleted or moved here, without a commit: \(gone.joined(separator: ", ")).")
                : .partly(earlier.sorted())
        }
        // Never stopped: git killed while it writes the checkout leaves half a landing there.
        guard let out = await git(["merge", "--ff-only", "--no-autostash", "--no-overwrite-ignore", merge], in: top,
                                  within: limit, stop: false, config: Self.noMergeOptions(branch)) else {
            return await isAncestor(merge, of: "refs/heads/" + branch, in: top) == true ? .landed : .failed(Self.noAnswer)
        }
        if out.exitCode == 0 {
            await forget(Self.partlyWritten, in: top)
            return await arrived(merge, from: old, on: branch, words: Self.words(out), in: top)
        }
        // Also the exit code of a merge somebody has open and of a filter that failed, and then building
        // again would go on for ever.
        switch await isAncestor("HEAD", of: merge, in: top) {
        case false: return .mainMoved
        case nil: return .failed(Self.words(out))
        default: break
        }
        // Git removes a file before it writes the new one.
        let written = await holding(changes, in: top).subtracting(same).union(earlier)
            .union(there.filter { Self.kind(top + "/" + $0) == nil })
        guard written.isEmpty else {
            _ = await note(Dictionary(uniqueKeysWithValues: written.map { ($0, "") }), as: Self.partlyWritten, in: top)
            return .partly(written.sorted())
        }
        if out.stderr.contains(lock) { return .busy }
        if out.exitCode == 1 { return .inTheWay(Self.words(out)) }
        return await isMidMerge(top) ? .inTheWay(Self.words(out)) : .failed(Self.words(out))
    }

    /// What a look at the files of a half landing found.
    enum Looked: Equatable {
        case left(LandingLeft)
        /// Git did not answer in time.
        case silent
        /// Git answered with an error, in its own words.
        case failed(String)
        var list: LandingLeft? { if case .left(let left) = self { left } else { nil } }
    }

    /// The `index.lock` of the checkout, if it is there and has been for `age` seconds (an agent's own git takes it
    /// for a moment). Nil when it is not, or when git could not say.
    func indexLock(in checkout: String, olderThan age: TimeInterval = 0) async -> String? {
        guard let path = await place("index.lock", in: checkout)?.path, FileManager.default.fileExists(atPath: path) else { return nil }
        if let made = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date, Date().timeIntervalSince(made) < age { return nil }
        return path
    }

    /// Which of `files` are not in `checkout` as its commit has them, after an update to `merge` stopped halfway,
    /// sorted into what to do with each. Git says which are not (`halfState`); only those are compared with the
    /// branch's text, so that case, links in a path, modes and filters are git's to decide. When git cannot say, its
    /// own words if it gave any.
    func left(_ files: [String], of merge: String, in checkout: String) async -> Looked {
        do { return .left(try await look(files, of: merge, in: checkout)) } catch Unsaid.failed(let words) { return .failed(words) } catch { return .silent }
    }

    /// Git gave no answer in time, or an error.
    private enum Unsaid: Error { case silent, failed(String) }

    /// A question that has to have an answer: git's, when it exits well.
    private func asked(_ arguments: [String], in checkout: String, index: String? = nil, within seconds: TimeInterval = patience) async throws -> CommandResult {
        guard let out = await git(arguments, in: checkout, index: index, within: seconds) else { throw Unsaid.silent }
        guard out.exitCode == 0 else { throw Unsaid.failed(Self.words(out)) }
        return out
    }

    private func look(_ files: [String], of merge: String, in checkout: String) async throws -> LandingLeft {
        let mains = try await entries(files, of: "HEAD", in: checkout), branches = try await entries(files, of: merge, in: checkout)
        let state = try await halfState(files, in: checkout)
        // An ignored folder is named whole, whether or not the file is in it.
        func isOther(_ file: String) -> Bool { state.isOther(file) && Self.kind(checkout + "/" + file) != nil }
        // A volume that ignores case says that `Foo.swift` is there when git wrote `foo.swift`.
        let folded = CheckoutPath.ignoresCase(checkout) ? Dictionary(branches.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first }) : [:]
        // What is there now, for the paths that git named.
        let present = files.filter { file in state.changed[file].map { $0 != "D" } ?? isOther(file) }
        let regular = present.filter { Self.kind(checkout + "/" + $0) == S_IFREG }
        var ids: [String: Set<String>] = [:]
        // Either id will do: some files differ from their commit after git's filters, and some before them.
        for filtered in [true, false] {
            for some in Self.batches(regular) {
                for (file, id) in zip(some, await contentIDs(some, filtered: filtered, in: checkout)) { if let id { ids[file, default: []].insert(id) } }
            }
        }
        func isAs(_ entry: Entry?, _ file: String) async throws -> Bool {
            guard let entry else { return false }
            switch Self.kind(checkout + "/" + file) {
            case S_IFREG:
                return entry.mode.hasPrefix("100") && ids[file]?.contains(entry.id) == true
            case S_IFLNK:
                guard entry.mode == Change.link else { return false }
                let blob = try await asked(["cat-file", "blob", entry.id], in: checkout)
                return (try? FileManager.default.destinationOfSymbolicLink(atPath: checkout + "/" + file)).map { Data($0.utf8) == blob.stdout } ?? false
            default: return false
            }
        }
        /// What the file is on disk is main's own, bar what git's filters make of it: a status that has no file times
        /// names it, and the checkout's own index, which has them, does not.
        func hasMainsMode(_ entry: Entry?, _ file: String) -> Bool {
            var info = stat()
            guard let entry, lstat(checkout + "/" + file, &info) == 0 else { return false }
            return entry.mode == Change.link || (info.st_mode & 0o111 != 0) == (entry.mode == "100755")
        }
        var left = LandingLeft()
        for file in files {
            let main = mains[file], branch = branches[file] ?? folded[file.lowercased()]
            if main?.mode == Change.submodule || (main == nil && branch?.mode == Change.submodule) {
                // A folder of its own, which only git can compare. Git makes an empty one for a new submodule.
                let out = try await asked(["--literal-pathspecs", "status", "--porcelain", "--ignore-submodules=none", "--", file], in: checkout)
                if !Self.line(out).isEmpty { left.edited.append(file) }
                continue
            }
            var isEdit = false
            if let change = state.changed[file] {
                // Gone, or not as main has it. A sparse checkout leaves a file out, and that is no removal.
                if change == "D" {
                    if !state.skipped.contains(file) { left.mains.append(file) }
                } else {
                    let isMains = try await isAs(main, file), isBranchs = try await isAs(branch, file)
                    if isMains, hasMainsMode(main, file) {
                        // Main's own file, which git's filters would write in another way: nothing was left here.
                    } else if isMains || isBranchs { left.mains.append(file) } else { left.edited.append(file); isEdit = true }
                }
            } else if isOther(file) {
                // Main has no such path, though git may have written one there.
                if try await isAs(branch, file) { left.copies.append(file) } else { left.edited.append(file); isEdit = true }
            }
            // The index, which a commit goes by, whatever is on disk.
            if state.staged[file] != nil {
                if main == nil { left.staged.append(file) } else if !isEdit, !left.mains.contains(file) { left.mains.append(file) }
            }
        }
        return left
    }

    /// What git says of these paths in `checkout`, against its commit.
    private struct HalfState {
        /// In the commit, and not as it has them on disk: "M", "T" or "D". Judged against an index of its own.
        var changed: [String: Character] = [:]
        /// On disk, and not in the commit, ignored files too.
        var others: Set<String> = []
        /// A folder that is all ignored is named with its slash.
        var ignoredFolders: [String] = []
        /// In the checkout's own index, and not as the commit has them: "A", "M", "T" or "D".
        var staged: [String: Character] = [:]
        /// Left out by a sparse checkout.
        var skipped: Set<String> = []
        func isOther(_ file: String) -> Bool { others.contains(file) || ignoredFolders.contains { file.hasPrefix($0) } }
    }

    /// Git's own answers, none of which writes the checkout's index or takes a lock of it: the disk against an index
    /// that is made from the commit in a temporary place (`status`, which then sees case, links in a path, modes and
    /// filters as git does, and ignored files with `--ignored`), and the checkout's index against the commit.
    private func halfState(_ files: [String], in checkout: String) async throws -> HalfState {
        let aside = FileManager.default.temporaryDirectory.appendingPathComponent("landing-\(UUID().uuidString)")
        guard (try? FileManager.default.createDirectory(at: aside, withIntermediateDirectories: true)) != nil else { throw Unsaid.silent }
        defer { try? FileManager.default.removeItem(at: aside) }
        let index = aside.appendingPathComponent("index").path
        _ = try await asked(["read-tree", "HEAD"], in: checkout, index: index)
        var state = HalfState()
        for some in Self.batches(files) {
            // It runs the clean filter of every file, which can be slow: as long as a hash of the same files may take.
            let status = try await asked(["--literal-pathspecs", "status", "--porcelain=v1", "-z", "--no-renames", "--untracked-files=all", "--ignored=matching", "--"] + some,
                                         in: checkout, index: index, within: limit)
            for record in Self.records(status) where record.count > 3 {
                let kind = record.prefix(2), path = String(record.dropFirst(3))
                if kind == "??" || kind == "!!" {
                    if path.hasSuffix("/") { state.ignoredFolders.append(path) } else { state.others.insert(path) }
                } else if let change = record.dropFirst().first {
                    state.changed[path] = change
                }
            }
            let staged = try await asked(["--literal-pathspecs", "diff-index", "--cached", "--raw", "-z", "--no-renames", "--ignore-submodules=none", "HEAD", "--"] + some, in: checkout)
            for change in Self.changes(staged) { state.staged[change.path] = change.status.first }
            let flags = try await asked(["--literal-pathspecs", "ls-files", "-t", "-z", "--"] + some, in: checkout)
            for record in Self.records(flags) where record.hasPrefix("S ") { state.skipped.insert(String(record.dropFirst(2))) }
        }
        return state
    }

    private struct Entry: Equatable { var mode: String; var id: String }

    /// What a commit has at these paths.
    private func entries(_ files: [String], of commit: String, in checkout: String) async throws -> [String: Entry] {
        var entries: [String: Entry] = [:]
        for some in Self.batches(files) {
            let out = try await asked(["--literal-pathspecs", "ls-tree", "-r", "-z", "--full-tree", commit, "--"] + some, in: checkout)
            for record in Self.records(out) {
                guard let tab = record.firstIndex(of: "\t") else { continue }
                let fields = record[..<tab].split(separator: " ")
                if fields.count == 3 { entries[String(record[record.index(after: tab)...])] = Entry(mode: String(fields[0]), id: String(fields[2])) }
            }
        }
        return entries
    }

    /// Whether any branch has the commit. One that has none is what an amend or a rebase leaves behind.
    func isOnABranch(_ commit: String, in checkout: String) async -> Bool? {
        guard let out = await git(["for-each-ref", "--count=1", "--format=%(refname)", "--contains", commit, "refs/heads"], in: checkout), out.exitCode == 0 else { return nil }
        return !Self.line(out).isEmpty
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
        guard let now = await tip("refs/heads/" + branch, in: checkout),
              let since = await git(["rev-list", "--first-parent", now, "^" + old], in: checkout), since.exitCode == 0 else { return .failed(Self.noAnswer) }
        if Self.line(since).components(separatedBy: "\n").contains(merge) { return .landed }
        let current = await self.branch(of: checkout)
        return current == branch ? .failed(words) : .wrongBranch(current)
    }

    /// `branch.<name>.mergeOptions` is added to every merge on that branch: `--squash` would leave the landing
    /// staged, and `-s ours` would make another merge. In the environment, since a branch's name may hold a
    /// "=", where `-c` would end the key. Git's short name starts with "heads/" when a tag has the same one.
    private static func noMergeOptions(_ branch: String) -> [String: String] {
        var settings = ["branch.\(branch).mergeOptions": ""]
        if branch.hasPrefix("heads/") { settings["branch.\(branch.dropFirst(6)).mergeOptions"] = "" }
        return settings
    }

    /// The changed files that hold the merge's content now.
    private func holding(_ changes: [Change], in top: String) async -> Set<String> {
        var found: Set<String> = []
        let candidates = changes.filter { $0.id != $0.oldID && Self.linkAbove($0.path, in: top) == nil }
        let files = candidates.filter { $0.mode.hasPrefix("100") && Self.kind(top + "/" + $0.path) == S_IFREG }
        for some in Self.batches(files) {
            let ids = await contentIDs(some.map(\.path), filtered: true, in: top)
            for (change, id) in zip(some, ids) where change.id == id { found.insert(change.path) }
        }
        for link in candidates where link.mode == Change.link && Self.kind(top + "/" + link.path) == S_IFLNK {
            guard let blob = await git(["cat-file", "blob", link.id], in: top), blob.exitCode == 0,
                  let target = try? FileManager.default.destinationOfSymbolicLink(atPath: top + "/" + link.path) else { continue }
            if blob.stdout == Data(target.utf8) { found.insert(link.path) }
        }
        return found
    }

    /// The id git would give each file now, after its filters or of its bytes; nil for one that cannot be read.
    private func contentIDs(_ paths: [String], filtered: Bool, in top: String) async -> [String?] {
        if let out = await git(["hash-object"] + (filtered ? [] : ["--no-filters"]) + ["--"] + paths, in: top, within: limit), out.exitCode == 0 {
            let ids = Self.line(out).components(separatedBy: "\n")
            if ids.count == paths.count { return ids }
        }
        guard paths.count > 1 else { return [nil] }
        var ids: [String?] = []
        for path in paths { ids += await contentIDs([path], filtered: filtered, in: top) }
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
        // The full name: git takes a tag called `main` before the branch for a bare one, and the checks that let main
        // come in looked at the branch.
        guard let tip = await tip("refs/heads/" + main, in: worktree) else { return .busy("There is no commit \(main).") }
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

    private func place(_ note: String, in checkout: String) async -> URL? {
        guard let out = await git(["rev-parse", "--path-format=absolute", "--git-path", note], in: checkout), out.exitCode == 0 else { return nil }
        return URL(fileURLWithPath: Self.line(out))
    }

    private func note(_ files: [String: String], as name: String, in checkout: String) async -> Bool {
        guard let place = await place(name, in: checkout), let data = try? JSONEncoder().encode(files) else { return false }
        return (try? data.write(to: place, options: .atomic)) != nil
    }

    private func noted(_ name: String, in checkout: String) async -> [String: String] {
        guard let place = await place(name, in: checkout), let data = try? Data(contentsOf: place) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    private func forget(_ name: String, in checkout: String) async {
        guard let place = await place(name, in: checkout) else { return }
        try? FileManager.default.removeItem(at: place)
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
        records(out).filter { !isTask($0) }
    }

    private static func isTask(_ path: String) -> Bool { path == tasks || path.hasPrefix(tasks + "/") }

    /// Runs `steps` in order and answers what the first one that failed said.
    private func failure(_ steps: [[String]], in checkout: String, index: String? = nil) async -> String? {
        for step in steps {
            guard let out = await git(step, in: checkout, index: index, within: limit) else { return Self.noAnswer }
            if out.exitCode != 0 { return Self.words(out) }
        }
        return nil
    }

    /// Nil when git could not be started or has not finished in time. It is then stopped, unless `stop` is
    /// false. Cancelling the caller does neither. `config` adds settings. `offline`: nothing
    /// may use a network, not even for what a partial clone lacks.
    private func git(_ arguments: [String], in directory: String, index: String? = nil, within seconds: TimeInterval = patience,
                     stop: Bool = true, config: [String: String] = [:], offline: Bool = false) async -> CommandResult? {
        // Nothing inherited may re-aim git at another repository or change what a pathspec means.
        var environment = await environment().filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_TERMINAL_PROMPT"] = "0"
        // A question never takes `index.lock` from an agent.
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["GIT_INDEX_FILE"] = index
        if offline { (environment["GIT_NO_LAZY_FETCH"], environment["GIT_ALLOW_PROTOCOL"]) = ("1", "file") }
        // An index of its own is a question: it leaves no shared index file in the repository, and runs no hook of the person's.
        var config = config
        if index != nil { config["core.splitIndex"] = "false"; config["core.hooksPath"] = "/dev/null" }
        if !config.isEmpty { environment["GIT_CONFIG_COUNT"] = String(config.count) }
        for (number, setting) in config.enumerated() {
            environment["GIT_CONFIG_KEY_\(number)"] = setting.key
            environment["GIT_CONFIG_VALUE_\(number)"] = setting.value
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
