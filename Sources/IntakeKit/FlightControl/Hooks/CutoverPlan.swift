import Foundation

/// A script that git runs at a hook, by itself or through a runner or a dispatcher.
public struct HookRun: Equatable, Sendable {
    public var hook: String
    public var path: String
    var data: Data
    /// It runs only because a dispatcher names a folder where the repository's hooks are no more.
    var isStale = false

    var isGuard: Bool { path.hasSuffix("/" + HookScripts.guardPath) }
    /// A script of Flight Deck's that the user has edited. What it runs is not known.
    var isEdited: Bool { HookScripts.isDispatcher(data) || HookScripts.looksLikeRunner(data) }
    var isRetired: Bool { path.hasSuffix("/" + RetiredHooks.check(hook)) && RetiredHooks.isCheck(data) }

    public var line: String { "\(hook): \(what.map { "\($0), " } ?? "")\(path)" }

    /// What it is, in words: a tool it runs that people know by name, or else its first comment.
    fileprivate var what: String? {
        if isGuard { return "the commit guard" }
        if isRetired { return RetiredHooks.whyCheckDeleted }
        guard let text = String(data: data.prefix(64 << 10), encoding: .utf8) else { return nil }
        let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let code = lines.filter { !$0.hasPrefix("#") }.joined(separator: "\n")
        var tools: [String] = []
        for (word, name) in Self.tools where code.contains(word) && !tools.contains(name) { tools.append(name) }
        if !tools.isEmpty { return tools.joined(separator: " and ") }
        let comment = lines.lazy.filter { $0.hasPrefix("#") && !$0.hasPrefix("#!") }
            .map { String($0.drop { $0 == "#" || $0 == " " }.filter { !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }) }
            .first { $0.contains(where: \.isLetter) && !$0.hasPrefix("shellcheck") }
        return comment.map { "\"\($0.count > 60 ? $0.prefix(59) + "…" : $0)\"" }
    }

    private static let tools = [
        ("gitleaks", "secret scan (gitleaks)"), ("trufflehog", "secret scan (trufflehog)"),
        ("detect-secrets", "secret scan (detect-secrets)"), ("git-secrets", "secret scan (git-secrets)"),
        ("git lfs", "Git LFS"), ("git-lfs", "Git LFS"), ("br sync", "task sync"),
    ]
}

/// Something about a project's hooks that a person should know.
public struct HookWarning: Equatable, Sendable {
    public enum Kind: String, Sendable { case noHooks, ownHooksGone, otherFolder, replaced, unguarded, notExecutable, edited }
    public var kind: Kind
    /// What is wrong, then what to do.
    public var text: String
    public var fix: String
    public var sentence: String { "\(text) \(fix)" }
}

/// What git runs, worked out from the files: a second opinion on a plan, apart from the planner.
fileprivate struct HookModel {
    private let f: HookFacts
    private var files: [String: HookFacts.File]
    /// What may be a hook, from the folder itself: were the planner's list short, this would show it.
    private let names: [String]
    /// Where git looks for hooks; nil when it finds none, or finds another repository's.
    private var folder: String?

    init(_ facts: HookFacts) {
        f = facts
        files = facts.seen
        let usual = HookScripts.clientHooks + HookScripts.rareHooks
        let others = facts.executables.filter { !$0.contains(".") && !usual.contains($0.lowercased()) }
        names = usual + others
        // Their contents were not read; they are not changed either.
        for name in others { files["\(facts.hooksDir.path)/\(name)"] = HookFacts.File(data: Data(), mode: 0o755) }
        if facts.dispatching { folder = facts.dispatcherDir.path }
        else if !facts.ours, !facts.gitRunsNothing { folder = facts.hooksDir.path }
    }

    mutating func apply(_ step: HookStep) {
        switch step {
        case .leave: break
        case .write(let url, let data, HookStep.symlink, _):
            // The only link a plan writes is a copy of `.orig`, and works the same from beside it.
            let orig = files[url.path + ".orig"]
            files[url.path] = HookFacts.File(data: orig?.data ?? Data(), link: String(decoding: data, as: UTF8.self), mode: orig?.mode ?? 0)
        case .write(let url, let data, let mode, _): files[url.path] = HookFacts.File(data: data, mode: mode)
        case .delete(let url, _): files[url.path] = nil
        case .restoreTracked(let url, _): files[url.path] = f.staged[url.lastPathComponent]
        case .setHooksPath(let path): folder = path
        case .unsetHooksPath: folder = f.commonDir.appendingPathComponent("hooks").path
        }
    }

    /// What the repository's own hooks folder has that git does not run, because a dispatcher passes it on
    /// to another folder.
    func misses(_ runs: [HookRun]) -> Bool {
        guard folder == f.dispatcherDir.path, !f.ownHooksGone else { return false }
        return f.dispatched.contains { hook in
            guard let file = files["\(f.dispatcherDir.path)/\(hook)"], file.canRun, HookScripts.isDispatcher(file.data),
                  let target = f.target(file.data, hook), target != f.hooksDir.path else { return false }
            return self.runs(hook, in: f.hooksDir.path).contains { own in !runs.contains { $0.hook == hook && $0.data == own.data } }
        }
    }

    /// A hook of the repository's own that does not run because of what is, or is not, in Flight Deck's folder.
    struct Stopped { var hook: String; var own: String; var how: How }
    enum How { case replaced, missing, off }

    var stopped: [Stopped] {
        guard folder == f.dispatcherDir.path, !f.ownHooksGone, f.elsewhere == nil else { return [] }
        return names.compactMap { hook in
            let own = runs(hook, in: f.hooksDir.path).filter { !$0.isRetired && !$0.isGuard }
            guard let first = own.first else { return nil }
            func stopped(_ how: How) -> Stopped { Stopped(hook: hook, own: first.path, how: how) }
            guard let file = files["\(f.dispatcherDir.path)/\(hook)"] else { return stopped(.missing) }
            if file.link == nil, HookScripts.isDispatcher(file.data) { return file.canRun ? nil : stopped(.off) }
            let now = runs(hook, in: f.dispatcherDir.path)
            return runsOriginal(hook, file) || own.allSatisfy { own in now.contains { $0.data == own.data } } ? nil : stopped(.replaced)
        }
    }

    /// Another tool's hook says that it runs the repository's own, or the dispatcher, which it has renamed.
    private func runsOriginal(_ hook: String, _ file: HookFacts.File) -> Bool {
        func code(_ data: Data) -> String {
            String(decoding: data, as: UTF8.self).components(separatedBy: "\n").filter { !$0.hasPrefix("#") }.joined(separator: "\n")
        }
        let text = code(file.data), original = "\(f.hooksDir.lastPathComponent)/\(hook)"
        return file.canRun && (text.contains(original) || f.dispatcher.contains { name, other in
            name.hasPrefix(hook + ".") && other.canRun && text.contains(name) && (HookScripts.isDispatcher(other.data) || code(other.data).contains(original))
        })
    }

    var runs: [HookRun] {
        guard let folder else { return [] }
        return names.flatMap { runs($0, in: folder) }
    }

    private func runs(_ hook: String, in dir: String) -> [HookRun] {
        func run(_ path: String) -> [HookRun] {
            files[path].flatMap { $0.canRun ? [HookRun(hook: hook, path: path, data: $0.data)] : nil } ?? []
        }
        func dispatches(_ file: HookFacts.File) -> Bool { dir == f.dispatcherDir.path && file.link == nil && f.shipped.isDispatcher(file.data, hook: hook) }
        func dispatched(_ file: HookFacts.File) -> [HookRun] {
            let first = hook == "pre-commit" ? run("\(dir)/\(HookScripts.guardPath)") : []
            guard let target = f.target(file.data, hook), target != dir else { return first }
            return first + runs(hook, in: target).map { run in
                var run = run
                run.isStale = target != f.hooksDir.path
                return run
            }
        }
        guard let file = files["\(dir)/\(hook)"], file.canRun else { return [] }
        if dispatches(file) { return dispatched(file) }
        guard f.shipped.isRunner(file.data) || RetiredHooks.isRunner(file.data, in: f.hooksDir) else { return run("\(dir)/\(hook)") }
        let scripts = files.keys.filter { $0.hasPrefix("\(dir)/hooks.d/\(hook)/") }.sorted()
        let orig = "\(dir)/\(hook).orig"
        let isRunner = files[orig].map { HookScripts.looksLikeRunner($0.data) || f.shipped.isRunner($0.data) } ?? true
        if let file = files[orig], file.canRun, dispatches(file) { return scripts.flatMap(run) + dispatched(file) }
        return scripts.flatMap(run) + (isRunner ? [] : run(orig))
    }
}

/// One project's move to Flight Deck's hooks: what the dry run prints, and the app applies.
public struct CutoverPlan: Sendable {
    public let project: URL
    /// The git folder that every worktree shares.
    public let repository: URL
    public let plan: HookPlan
    /// What git runs today, and will when the plan has been applied.
    public let now: [HookRun]
    public let after: [HookRun]
    /// What the retired tool has in the project that the move leaves there.
    public let leftBehind: [String]
    public let facts: HookFacts
    /// Whether the user's shell agrees is not known, because it was not asked.
    public internal(set) var isUnasked = false
    /// Some of the repository's own hooks are not run, now or when the plan has been applied.
    private let missesNow: Bool, missesAfter: Bool
    private let stoppedNow: [HookModel.Stopped], stoppedAfter: [HookModel.Stopped]
    private var topLevel: URL { facts.topLevel }
    let status: HookStatus

    init(project: URL, facts: HookFacts, plan: HookPlan, askedFor: Bool = false) {
        self.project = project
        repository = facts.commonDir
        self.facts = facts
        status = HookStatus(facts)
        leftBehind = RetiredHooks.leftBehind(in: RepoHooks.resolved(project.path) == facts.topLevel.path ? [project] : [project, facts.topLevel])
        var plan = plan
        var model = HookModel(facts)
        let now = model.runs
        missesNow = model.misses(now)
        stoppedNow = model.stopped
        plan.steps.forEach { model.apply($0) }
        var after = model.runs
        missesAfter = model.misses(after)
        stoppedAfter = model.stopped
        // Every script of the user's must still run, unless the user wants the hooks from another folder. The planner sees to that; if it ever did not, do nothing.
        let lost = now.filter { run in !run.isGuard && !run.isRetired && !(run.isStale && askedFor) && !run.isEdited && !after.contains { $0.hook == run.hook && $0.data == run.data } }
        if !lost.isEmpty {
            let refusal = HookError.failed("It would stop a hook that runs now (\(lost.map(\.line).joined(separator: "; "))).")
            plan = HookPlan(steps: [.leave(nil, why: refusal.localizedDescription)], refusal: refusal, facts: facts)
            after = now
        }
        self.plan = plan
        self.now = now
        self.after = after
    }

    /// Flight Deck's hooks have been put in, and the retired tool's are all gone. Whether the user has
    /// changed Flight Deck's since is another matter: see `warnings`.
    public var isDone: Bool { facts.installed && plan.refusal == nil && plan.changesNothing && !status.hasRetired }

    /// Flight Deck has something to do here.
    public var isNeeded: Bool { !facts.installed || !plan.changesNothing }
    public var hasRetired: Bool { status.hasRetired }

    /// What a person should know: as things are, or as they will be once the plan has been applied.
    public func warnings(whenApplied: Bool) -> [HookWarning] {
        // Hooks that were switched off on purpose.
        if facts.hooksPath == "/dev/null" { return [] }
        let name = project.lastPathComponent, changes = whenApplied && plan.refusal == nil && !plan.changesNothing
        let gone = "which is not there. Put it back, or set core.hooksPath to the right folder."
        var out: [HookWarning] = []
        if facts.gitRunsNothing {
            out.append(HookWarning(kind: .noHooks, text: "Git runs no hooks in \(name), so any secret scan there is off.",
                                   fix: changes ? "Flight Deck will repair that." : "Git looks for hooks in \(facts.hooksPath ?? ""), \(gone)"))
        } else {
            if let (folder, isThere) = facts.elsewhere {
                let now = facts.passThrough
                let fix = facts.ownHooksGone ? "\(now) is not a hooks folder, so there is nothing to switch to."
                    : facts.conditional.map { "\($0.sentence)." } ?? facts.problem?.localizedDescription
                    ?? "To switch, turn Flight Control off in \(name), then on again."
                out.append(isThere
                    ? HookWarning(kind: .otherFolder, text: "Git's hooks folder is now \(now). Flight Deck still runs the hooks in \(folder).", fix: fix)
                    : HookWarning(kind: .otherFolder, text: "Flight Deck cannot tell whether \(name)'s own hooks run.", fix: "Its scripts name \(folder), which cannot be read now."))
            } else if facts.ownHooksGone {
                out.append(HookWarning(kind: .ownHooksGone, text: "Git does not run \(name)'s own hooks, so any secret scan there is off.",
                                       fix: "They were in \(facts.passThrough), which is not there. \(facts.putBack)."))
            } else if changes ? missesAfter : missesNow {
                out.append(HookWarning(kind: .ownHooksGone, text: "Git does not run \(name)'s own hooks, so any secret scan there is off.",
                                       fix: "They are in \(facts.hooksDir.path), and Flight Deck's scripts name another folder. Turn Flight Control off in \(name), then on again."))
            }
            if facts.elsewhere == nil, facts.dispatching, let conditional = facts.conditional, conditional.isSure {
                out.append(HookWarning(kind: .otherFolder, text: "\(conditional.sentence), and Flight Deck's replaces it there.",
                                       fix: "To use those hooks, remove Flight Control from \(name)."))
            }
            out += (changes ? stoppedAfter : stoppedNow).map { stopped in
                let hook = stopped.hook, end = "so \(name)'s own \(hook) does not run.", again = "turn Flight Control off in \(name), then on again."
                let path = facts.dispatcherDir.appendingPathComponent(hook).path
                switch stopped.how {
                case .replaced: return HookWarning(kind: .replaced, text: "\(hook) in \(name) was replaced, \(end)",
                                                   fix: "Another tool's is in \(path). Have that one run \(stopped.own) too. Or delete it, then \(again)")
                case .missing: return HookWarning(kind: .replaced, text: "Flight Deck's \(hook) in \(name) is missing, \(end)", fix: "T" + again.dropFirst())
                case .off: return HookWarning(kind: .replaced, text: "Flight Deck's \(hook) in \(name) is not executable, \(end)", fix: "T" + again.dropFirst())
                }
            }
            // Whether an edited script runs the guard is not known.
            let runs = changes ? after : now
            let isGuarded = !changes && status.guardInstalled || runs.contains { $0.isGuard || $0.hook == "pre-commit" && $0.isEdited }
            if !isGuarded {
                let hook = facts.dispatcherDir.appendingPathComponent("pre-commit")
                let inTheWay = facts.dispatching && facts.foreign.contains("pre-commit")
                let fix = plan.refusal?.localizedDescription
                    ?? (inTheWay ? "Another tool's hook is in the way: \(hook.path). Move it away, then turn Flight Control off and on again."
                        : "Turn Flight Control off in \(name), then on again.")
                out.append(HookWarning(kind: .unguarded, text: "Commits in \(name) are not guarded: an agent can commit a file that another agent is editing.", fix: fix))
            }
        }
        for hook in HookScripts.clientHooks + HookScripts.rareHooks {
            let path = facts.hooksDir.appendingPathComponent(hook).path
            guard let file = facts.seen[path], !file.canRun, !file.data.isEmpty else { continue }
            let what = HookRun(hook: hook, path: path, data: file.data).what.map { ", \($0)," } ?? ""
            out.append(HookWarning(kind: .notExecutable, text: "\(name)'s \(hook) hook\(what) is not executable, so git skips it.",
                                   fix: "To turn it on, run: chmod +x \(HookScripts.quoted(path))"))
        }
        return out + facts.edited.map { url in
            let again = "turn Flight Control off in \(name), then on again."
            let fix = switch url {
            case facts.hooksDir.appendingPathComponent("pre-commit"): "To replace it, \(facts.dropEditedRunner), then \(again)"
            // Nothing would put it back.
            case facts.hooksDir.appendingPathComponent("pre-push"): "It still runs your hooks."
            default: "To replace it, \(again)"
            }
            return HookWarning(kind: .edited, text: "\(url.path) was edited, so Flight Deck does not update it.", fix: fix)
        }
    }

    /// What is planned, for a person to approve.
    public var lines: [String] { lines(isLeft: false) }

    /// What it means first, then each file. A path that does not start with `/` is in the checkout.
    private func lines(isLeft: Bool) -> [String] {
        func short(_ line: String) -> String { line.replacingOccurrences(of: topLevel.path + "/", with: "") }
        func section(_ title: String, _ lines: [String]) -> [String] { lines.isEmpty ? [] : [title] + lines.map { "  " + $0 } }
        func isLeave(_ step: HookStep) -> Bool { if case .leave = step { true } else { false } }
        func change(_ step: HookStep) -> String {
            guard case .setHooksPath = step else { return short(step.line) }
            return step.line + ": a script there runs the project's own hook of that name, if it has one"
        }
        let after = isLeft ? now : after, steps = plan.refusal != nil ? [] : plan.steps
        let added = after.filter { run in run.isGuard && !now.contains { $0.isGuard } }
        let kept = after.filter { !added.contains($0) }
        let stopped = now.filter { run in (run.isRetired || run.isStale) && !after.contains { $0.hook == run.hook && $0.data == run.data } }
        var out: [String] = []
        if isLeft { out = ["Done already, so it is left as it is."] }
        else if let refusal = plan.refusal { out = ["Will NOT be changed: \(refusal.localizedDescription)"] }
        else if plan.changesNothing { out = ["Nothing to change."] }
        out += kept.isEmpty ? ["Keeps running: nothing, because no other hook runs here."] : section("Keeps running:", kept.map { short($0.line) })
        out += section("Will start to run:", added.map { short($0.line) })
        out += section("Will stop running:", stopped.map { short($0.line) })
        out += section("What changes, in this order:", steps.filter { !isLeave($0) }.map(change))
        return out + section("Left alone:", steps.filter(isLeave).map { short($0.line) } + leftBehind.map(short))
    }

    /// The dry run of `projects`, in the order the app takes them. `stopped` is why it will do nothing.
    public static func dryRun(_ projects: [URL], hooks: (URL) -> RepoHooks = RepoHooks.init(project:),
                              knownRunners: Set<String> = RetiredHooks.knownRunners,
                              stopped: String? = nil) -> [String] {
        var planned: [String: URL] = [:]
        var out: [String] = [], changed = 0, refused = 0, done = 0
        for project in projects {
            out += ["", project.path]
            do {
                let hooks = hooks(project)
                if let first = try hooks.repository().flatMap({ planned[$0.path] }) {
                    out.append("  In the same repository as \(first.path), which is changed once.")
                    continue
                }
                let cutover = try hooks.cutover(knownRunners: knownRunners)
                if cutover.plan.refusal == nil { planned[cutover.repository.path] = project }
                if cutover.isDone { done += 1 }
                else if cutover.plan.refusal != nil { refused += 1 }
                else if !cutover.plan.changesNothing { changed += 1 }
                out += cutover.warnings(whenApplied: stopped == nil).filter { $0.kind != .edited }.map { "  WARNING: \($0.sentence)" }
                out += cutover.lines(isLeft: cutover.isDone).map { "  " + $0 }
            } catch {
                refused += 1
                out.append("  Will NOT be changed: \(error.localizedDescription)")
            }
        }
        let what = "change the git hooks of \(changed) \(changed == 1 ? "repository" : "repositories")."
            + (refused == 0 ? "" : " \(refused) it will not change: look for NOT below.")
            + (done == 0 ? "" : " \(done) \(done == 1 ? "is" : "are") done already.")
        let start = stopped.map { ["Flight Deck will change NOTHING when it starts. \($0)", "Otherwise, Flight Deck would \(what)"] }
            ?? ["When it starts, Flight Deck will \(what)"]
        return ["Dry run: nothing was changed."] + start
            + ["Each file is copied before it is changed. \(RetiredHooks.leftOnThisMac)",
               "A path that does not start with / is in the project's own folder."] + out
    }
}

extension RepoHooks {
    /// Once the hooks have been put in, only the upkeep, unless it is the user who asks for it (`askedFor`).
    /// Where it would set the repository's first core.hooksPath, it asks the user's shell first, which can
    /// take 5 seconds; with `asks` false it does not, and `isUnasked` says that it would.
    public func cutover(knownRunners: Set<String> = RetiredHooks.knownRunners, askedFor: Bool = false, asks: Bool = true) throws -> CutoverPlan {
        let facts = try facts()
        var plan = HookPlan.make(facts, mode: facts.installed && !askedFor ? .upkeep : .cutover, knownRunners: knownRunners)
        // A core.hooksPath in this repository's own config replaces every other, and the user's own git may
        // see one that this one does not.
        let replaces = facts.local.isEmpty && plan.refusal == nil && plan.steps.contains { if case .setHooksPath = $0 { true } else { false } }
        if replaces, asks, let asking, let refusal = Self.disagreement(asking(facts.topLevel), facts) {
            plan = HookPlan(steps: [.leave(nil, why: refusal.localizedDescription)], refusal: refusal, facts: facts)
        }
        var cutover = CutoverPlan(project: project, facts: facts, plan: plan, askedFor: askedFor)
        cutover.isUnasked = replaces && !asks && asking != nil
        return cutover
    }

    private static func disagreement(_ shell: [String]?, _ facts: HookFacts) -> HookError? {
        guard let shell else { return .failed("Flight Deck could not ask your shell which hooks git runs here, so it does not change them. Try again.") }
        let mine = facts.configured.map { String($0.drop { $0 != " " }.dropFirst()) }
        func said(_ values: [String]) -> String { values.isEmpty ? "not set" : values.joined(separator: ", ") }
        return shell == mine ? nil : .failed("In your shell, git's core.hooksPath is \(said(shell)). Flight Deck sees that it is \(said(mine)). "
            + "Its own would replace yours, and those hooks would stop. Set it in this repository, or where Flight Deck sees it too (~/.gitconfig), then try again.")
    }
}
