import Foundation
import IntakeKit

/// The git of a landing: a lane merged with main in the landing worktree, main fast-forwarded to that
/// merge inside the main checkout, and main brought back into a lane.
///
/// The main checkout and the lanes hold people's and agents' uncommitted edits. There, the only command
/// that writes files is a fast-forward that refuses to touch an edited, untracked or ignored file. Only the
/// landing worktree is ever cleaned.
struct LandingGit: Sendable {
    enum Merge: Equatable { case built(String), conflicts([String]), nothingToLand, failed(String) }
    /// `inTheWay` carries git's own words.
    enum Landed: Equatable { case landed, mainMoved, inTheWay(String), wrongBranch(String?), failed(String) }
    enum Update: Equatable { case upToDate, updated(String), conflicts([String]), busy(String) }

    /// How long git may take to answer a question.
    static let patience: TimeInterval = 60
    /// How long a step that writes may take. The commit runs the project's own hooks.
    static let defaultLimit: TimeInterval = 30 * 60
    /// Main's copy of this folder always wins: the one task store is in the main checkout.
    private static let tasks = ".beads"
    private static let noAnswer = "git did not answer"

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
        // `-f` also drops a merge that was left unfinished.
        if let why = await failure([["checkout", "-q", "-f", "--detach", main], ["clean", "-fdq"]], in: landing) { return .failed(why) }
        guard let merge = await git(["merge", "--no-ff", "--no-commit", lane], in: landing, within: limit) else { return .failed(Self.noAnswer) }
        // Exit 1 is a conflict, which may be in the task files only.
        guard merge.exitCode <= 1, await tip("MERGE_HEAD", in: landing) == lane else { return .failed(Self.words(merge)) }
        return await commit(onto: main, message: message, amend: false, in: landing)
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
        // An edit made after the file was added is part of the resolution.
        if let why = await failure([["add", "-u"]], in: landing) { return .failed(why) }
        return await commit(onto: base, message: message, amend: amend, in: landing)
    }

    /// Restoring the folder by `checkout` or `restore`, or a merge driver, each kept some lane change.
    private func commit(onto main: String, message: String, amend: Bool, in landing: String) async -> Merge {
        if let why = await failure([["reset", "-q", main, "--", Self.tasks], ["clean", "-fdq", "--", Self.tasks],
                                    ["checkout-index", "-fa"]], in: landing) { return .failed(why) }
        guard let conflicts = await unmerged(in: landing) else { return .failed(Self.noAnswer) }
        guard conflicts.isEmpty else { return .conflicts(conflicts) }
        if let why = await failure([["commit"] + (amend ? ["--amend"] : []) + ["-m", message]], in: landing) { return .failed(why) }
        // A hook can stage files.
        guard let same = await git(["diff", "--quiet", main, "HEAD", "--", Self.tasks], in: landing), same.exitCode <= 1 else {
            return .failed(Self.noAnswer)
        }
        guard same.exitCode == 0 else { return .failed("A commit hook changed the task files in the merge.") }
        guard let merge = await tip("HEAD", in: landing) else { return .failed(Self.noAnswer) }
        return .built(merge)
    }

    /// Why nothing may be built here, or nil. Building throws away every change in the folder, so it must
    /// be a worktree of its own with no branch. The main checkout, a lane, and a missing folder inside some
    /// other repository are none of these.
    private func notALandingWorktree(_ folder: String) async -> String? {
        guard let out = await git(["rev-parse", "--path-format=absolute", "--show-toplevel", "--absolute-git-dir", "--git-common-dir",
                                   "--symbolic-full-name", "HEAD"], in: folder), out.exitCode == 0 else {
            return "The landing worktree is missing."
        }
        let facts = Self.line(out).components(separatedBy: "\n")
        guard facts.count == 4, let top = CheckoutPath.real(facts[0]), top == CheckoutPath.real(folder),
              facts[1] != facts[2], facts[3] == "HEAD" else { return "This folder is not the landing worktree." }
        return nil
    }

    private func unmerged(in checkout: String) async -> [String]? {
        guard let out = await git(["diff", "--name-only", "-z", "--diff-filter=U"], in: checkout), out.exitCode == 0 else { return nil }
        return Set(Self.paths(out)).sorted()
    }

    /// Files with a conflict marker that neither side had: a lane may carry text that looks like one.
    private func leftoverMarkers(base: String, merged: String, in landing: String) async -> [String]? {
        // `-a`: git merges a file marked `-diff` as text, but would not search it.
        let pattern = "^(<{7}|>{7}|[|]{7})([[:space:]]|$)|^={7}[[:space:]]*$"
        guard let changed = await git(["diff", "--name-only", "-z", "--no-renames", "--diff-filter=d", base], in: landing), changed.exitCode == 0,
              let found = await git(["grep", "-a", "-l", "-z", "--no-recurse-submodules", "-E", "-e", pattern], in: landing), found.exitCode <= 1
        else { return nil }
        var left: [String] = []
        for path in Set(Self.paths(changed)).intersection(Self.paths(found)).sorted() {
            guard let file = try? Data(contentsOf: URL(fileURLWithPath: landing).appendingPathComponent(path)) else { return nil }
            var known: Set<String> = []
            for side in [base, merged] {
                guard let blob = await git(["cat-file", "blob", "\(side):\(path)"], in: landing) else { return nil }
                if blob.exitCode == 0 { known.formUnion(Self.markers(blob.stdout)) }
            }
            if !Self.markers(file).isSubset(of: known) { left.append(path) }
        }
        return left
    }

    private static func markers(_ file: Data) -> Set<String> {
        var found: Set<String> = []
        for line in file.split(separator: UInt8(ascii: "\n")) {
            guard let first = line.first, "<>|=".utf8.contains(first), line.prefix(7).count == 7,
                  line.prefix(7).allSatisfy({ $0 == first }) else { continue }
            let text = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let rest = text.dropFirst(7)
            if rest.isEmpty || (first != UInt8(ascii: "=") && rest.first?.isWhitespace == true) { found.insert(text) }
        }
        return found
    }

    // MARK: Fast-forwards, in a checkout people work in

    func land(_ merge: String, branch: String, checkout: String) async -> Landed {
        guard let head = await git(["symbolic-ref", "--short", "-q", "HEAD"], in: checkout) else { return .failed(Self.noAnswer) }
        switch head.exitCode {
        case 0: guard Self.line(head) == branch else { return .wrongBranch(Self.line(head)) }
        case 1: return .wrongBranch(nil)
        default: return .failed(Self.words(head))
        }
        // Git also answers 1, as for a file in the way, when there is no such commit.
        guard await tip(merge, in: checkout) != nil else { return .failed("There is no commit \(merge).") }
        // Never stopped: git killed while it writes the checkout leaves half a landing there.
        guard let out = await git(["merge", "--ff-only", "--no-autostash", "--no-overwrite-ignore", merge], in: checkout,
                                  within: limit, stop: false) else {
            return await isAncestor(merge, of: branch, in: checkout) == true ? .landed : .failed(Self.noAnswer)
        }
        switch out.exitCode {
        case 0:
            guard await isAncestor(merge, of: branch, in: checkout) == false else { return .landed }
            let now = await self.branch(of: checkout)
            return now == branch ? .failed(Self.words(out)) : .wrongBranch(now)
        case 1:
            return .inTheWay(Self.words(out))
        default:
            // Also the exit code of a merge somebody has open and of a filter that failed, and then building
            // again would go on for ever.
            switch await isAncestor("HEAD", of: merge, in: checkout) {
            case false: return .mainMoved
            case true: return await isMidMerge(checkout) ? .inTheWay(Self.words(out)) : .failed(Self.words(out))
            default: return .failed(Self.words(out))
            }
        }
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
    /// false. Cancelling the caller does neither.
    private func git(_ arguments: [String], in directory: String, index: String? = nil, within seconds: TimeInterval = patience,
                     stop: Bool = true) async -> CommandResult? {
        // Nothing inherited may re-aim git at another repository or change what a pathspec means.
        var environment = await environment().filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_TERMINAL_PROMPT"] = "0"
        // A question never takes `index.lock` from an agent.
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["GIT_INDEX_FILE"] = index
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
