import Foundation

/// A script that git runs at a hook, by itself or through a runner or a dispatcher.
public struct HookRun: Equatable, Sendable {
    public var hook: String
    public var path: String
    var data: Data

    var isGuard: Bool { path.hasSuffix("/" + HookScripts.guardPath) }
    var isRetired: Bool { path.hasSuffix("/" + RetiredHooks.check(hook)) }

    public var line: String { "\(hook): \(what.map { "\($0), " } ?? "")\(path)" }

    /// What it is, in words: a tool it runs that people know by name, or else its first comment.
    private var what: String? {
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

/// What git runs, worked out from the files: a second opinion on a plan, apart from the planner.
private struct HookModel {
    private let f: HookFacts
    private var files: [String: HookFacts.File]
    /// Where git looks for hooks; nil when it finds none, or finds another repository's.
    private var folder: String?

    init(_ facts: HookFacts) {
        f = facts
        files = facts.seen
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

    var runs: [HookRun] {
        guard let folder else { return [] }
        return (HookScripts.clientHooks + HookScripts.rareHooks).flatMap { runs($0, in: folder) }
    }

    private func runs(_ hook: String, in dir: String) -> [HookRun] {
        func run(_ path: String) -> [HookRun] {
            files[path].flatMap { $0.canRun ? [HookRun(hook: hook, path: path, data: $0.data)] : nil } ?? []
        }
        guard let file = files["\(dir)/\(hook)"], file.canRun else { return [] }
        if dir == f.dispatcherDir.path, file.link == nil, HookScripts.isDispatcher(file.data) {
            return (hook == "pre-commit" ? run("\(dir)/\(HookScripts.guardPath)") : []) + runs(hook, in: f.hooksDir.path)
        }
        guard HookScripts.looksLikeRunner(file.data) || RetiredHooks.isRunner(file.data, in: f.hooksDir) else { return run("\(dir)/\(hook)") }
        let scripts = files.keys.filter { $0.hasPrefix("\(dir)/hooks.d/\(hook)/") }.sorted()
        let orig = "\(dir)/\(hook).orig"
        let isRunner = files[orig].map { HookScripts.looksLikeRunner($0.data) } ?? true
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
    private let topLevel: URL
    private let status: HookStatus

    init(project: URL, facts: HookFacts, plan: HookPlan) {
        self.project = project
        repository = facts.commonDir
        topLevel = facts.topLevel
        status = HookStatus(facts)
        leftBehind = RetiredHooks.leftBehind(in: RepoHooks.resolved(project.path) == facts.topLevel.path ? [project] : [project, facts.topLevel])
        var plan = plan
        var model = HookModel(facts)
        let now = model.runs
        plan.steps.forEach { model.apply($0) }
        var after = model.runs
        // Every script of the user's must still run. The planner sees to that; if it ever did not, do nothing.
        let lost = now.filter { run in !run.isGuard && !run.isRetired && !after.contains { $0.hook == run.hook && $0.data == run.data } }
        if !lost.isEmpty {
            let refusal = HookError.failed("It would stop a hook that runs now (\(lost.map(\.line).joined(separator: "; "))).")
            plan = HookPlan(steps: [.leave(nil, why: refusal.localizedDescription)], refusal: refusal, facts: facts)
            after = now
        }
        self.plan = plan
        self.now = now
        self.after = after
    }

    /// The project is moved: nothing is left to change, and what runs is what should.
    public var isDone: Bool { plan.refusal == nil && plan.changesNothing && status.isMoved }

    /// What is planned, for a person to approve: what it means first, then each file. A path that does not
    /// start with `/` is in the checkout.
    public var lines: [String] {
        func short(_ line: String) -> String { line.replacingOccurrences(of: topLevel.path + "/", with: "") }
        func section(_ title: String, _ lines: [String]) -> [String] { lines.isEmpty ? [] : [title] + lines.map { "  " + $0 } }
        func isLeave(_ step: HookStep) -> Bool { if case .leave = step { true } else { false } }
        func change(_ step: HookStep) -> String {
            guard case .setHooksPath = step else { return short(step.line) }
            return step.line + ": a script there runs the project's own hook of that name, if it has one"
        }
        let added = after.filter { run in run.isGuard && !now.contains { $0.isGuard } }
        let kept = after.filter { !added.contains($0) }
        let stopped = now.filter { run in run.isRetired && !after.contains { $0.hook == run.hook && $0.data == run.data } }
        var out: [String] = []
        if let refusal = plan.refusal { out = ["Will NOT be changed: \(refusal.localizedDescription)"] }
        else if plan.changesNothing { out = ["Nothing to change."] }
        out += kept.isEmpty ? ["Keeps running: nothing, because no other hook runs here."] : section("Keeps running:", kept.map { short($0.line) })
        out += section("Will start to run:", added.map { short($0.line) })
        out += section("Will stop running:", stopped.map { short($0.line) })
        out += section("What changes, in this order:", plan.steps.filter { !isLeave($0) }.map(change))
        let leaves = plan.refusal == nil ? plan.steps.filter(isLeave).map { short($0.line) } : []
        return out + section("Left alone:", leaves + leftBehind.map(short))
    }

    /// The dry run of `projects`, in the order the app takes them.
    public static func dryRun(_ projects: [URL], hooks: (URL) -> RepoHooks = RepoHooks.init(project:),
                              knownRunners: Set<String> = RetiredHooks.knownRunners) -> [String] {
        var planned: [String: URL] = [:]
        var out: [String] = [], changed = 0, refused = 0
        for project in projects {
            out += ["", project.path]
            do {
                let hooks = hooks(project)
                if let first = try hooks.repository().flatMap({ planned[$0.path] }) {
                    out.append("  In the same repository as \(first.path), which is changed once.")
                    continue
                }
                let cutover = try hooks.cutover(knownRunners: knownRunners)
                if cutover.plan.refusal != nil { refused += 1 } else {
                    planned[cutover.repository.path] = project
                    if !cutover.plan.changesNothing { changed += 1 }
                }
                out += cutover.lines.map { "  " + $0 }
            } catch {
                refused += 1
                out.append("  Will NOT be changed: \(error.localizedDescription)")
            }
        }
        return ["Dry run: nothing was changed.",
                "When it starts, Flight Deck will change the git hooks of \(changed) \(changed == 1 ? "repository" : "repositories")."
                    + (refused == 0 ? "" : " \(refused) it will not change: look for NOT below."),
                "Each file is copied before it is changed. \(RetiredHooks.leftOnThisMac)",
                "A path that does not start with / is in the project's own folder."] + out
    }
}

extension RepoHooks {
    public func cutover(knownRunners: Set<String> = RetiredHooks.knownRunners) throws -> CutoverPlan {
        let facts = try facts()
        return CutoverPlan(project: project, facts: facts, plan: HookPlan.make(facts, mode: .cutover, knownRunners: knownRunners))
    }
}
