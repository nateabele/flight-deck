import Foundation

/// What is on disk. `RepoHooks.facts()` reads it, and reading it changes nothing.
public struct HookFacts: Equatable, Sendable {
    /// A tracked hook as the git index has it.
    public struct Copy: Equatable, Sendable {
        public var data: Data
        public var mode: Int
        public init(data: Data, mode: Int) { self.data = data; self.mode = mode }
    }

    public var commonDir: URL
    /// The repository's own hooks folder, with links resolved. Once Flight Deck dispatches, this is
    /// still the folder it passes through to, not Flight Deck's.
    public var hooksDir: URL
    /// `core.hooksPath` as configured, and where: "local", "global", "system" or "worktree".
    public var hooksPath: String?
    public var hooksPathScope: String?
    /// The files in `hooksDir` that git tracks, by name relative to it.
    public var tracked: Set<String>
    /// Each hook, its `.orig`, and what is in `hooks.d`, by name relative to `hooksDir`. A link's
    /// contents are the file it names.
    public var files: [String: Data]
    /// Permission bits by name; 0755 when absent.
    public var modes: [String: Int]
    /// Where each symlink points, by name.
    public var links: [String: String]
    /// The index's copy of each tracked hook that a retired runner sits on.
    public var staged: [String: Copy]
    /// What is in Flight Deck's folder in the git dir, whether or not git looks there.
    public var dispatcher: [String: Data]
    /// The top of the project's checkout.
    public var topLevel: URL
    /// The folder a dispatcher passes through to, as sh must see it: a relative hooks path stays
    /// relative, because it means each worktree's own folder.
    public var passThrough: String

    public init(commonDir: URL, hooksDir: URL, hooksPath: String?, hooksPathScope: String?, tracked: Set<String>,
                files: [String: Data], modes: [String: Int] = [:], links: [String: String] = [:], staged: [String: Copy] = [:],
                dispatcher: [String: Data] = [:], topLevel: URL, passThrough: String? = nil) {
        self.commonDir = commonDir; self.hooksDir = hooksDir
        self.hooksPath = hooksPath; self.hooksPathScope = hooksPathScope
        self.tracked = tracked; self.files = files; self.modes = modes; self.links = links
        self.staged = staged; self.dispatcher = dispatcher; self.topLevel = topLevel
        self.passThrough = passThrough ?? hooksDir.path
    }

    var dispatcherDir: URL { commonDir.appendingPathComponent("flight-deck-hooks") }
    /// git already runs Flight Deck's folder.
    var dispatching: Bool { hooksPath == dispatcherDir.path }
    /// Flight Deck must not write in `hooksDir`.
    var mustDispatch: Bool { dispatching || !tracked.isEmpty || !(hooksDir.isIn(topLevel) || hooksDir.isIn(commonDir)) }
    /// git would run it.
    func canRun(_ name: String) -> Bool { files[name] != nil && (modes[name] ?? 0o755) & 0o100 != 0 }

    /// The hook `twoExistingHooks` is about: the user's own pre-commit, when `pre-commit.orig` is
    /// taken. An identical `.orig` is an install that was interrupted.
    var hookWithNoRoom: String? {
        func exists(_ name: String) -> Bool { files[name] != nil || links[name] != nil }
        guard !mustDispatch, exists("pre-commit"), exists("pre-commit.orig") else { return nil }
        if links["pre-commit"] == nil, let hook = files["pre-commit"], HookScripts.isRunner(hook) || RetiredHooks.looksLikeRunner(hook) { return nil }
        let same = links["pre-commit"] == links["pre-commit.orig"] && files["pre-commit"] == files["pre-commit.orig"]
        return same ? nil : "pre-commit"
    }
}

extension URL {
    /// This folder is `other`, or is below it.
    fileprivate func isIn(_ other: URL) -> Bool { path == other.path || path.hasPrefix(other.path + "/") }
}

/// `install` adds the guard, `cutover` also takes out the retired tool's hooks, and `remove` undoes
/// `install`.
public enum HookMode: Sendable { case install, cutover, remove }

public enum HookStep: Equatable, Sendable {
    /// A mode of `symlink` makes a link, and the data is where it points.
    case write(URL, Data, mode: Int, why: String)
    case delete(URL, why: String)
    /// The git index's copy, by atomic rename.
    case restoreTracked(URL, why: String)
    case setHooksPath(String)
    case unsetHooksPath
    case leave(URL?, why: String)

    static let symlink = 0o120000

    /// One dry-run line.
    public var line: String {
        switch self {
        case .write(let url, _, mode: _, let why): "write \(url.path): \(why)"
        case .delete(let url, let why): "delete \(url.path): \(why)"
        case .restoreTracked(let url, let why): "restore \(url.path) from git: \(why)"
        case .setHooksPath(let path): "set core.hooksPath to \(path)"
        case .unsetHooksPath: "unset core.hooksPath"
        case .leave(let url, let why): url.map { "leave \($0.path): \(why)" } ?? why
        }
    }
}

/// The steps, in an order in which every hook that runs now still runs after each one.
public struct HookPlan: Equatable, Sendable {
    public var steps: [HookStep]
    public init(steps: [HookStep]) { self.steps = steps }

    public var lines: [String] { steps.map(\.line) }
    public var changesNothing: Bool {
        steps.allSatisfy { if case .leave = $0 { true } else { false } }
    }

    public static func make(_ facts: HookFacts, mode: HookMode, knownRunners: Set<String> = RetiredHooks.knownRunners) -> HookPlan {
        var p = Planner(facts, knownRunners)
        switch mode {
        case .install: p.install()
        case .cutover: p.install(); p.retire()
        case .remove: p.remove()
        }
        return HookPlan(steps: p.steps)
    }
}

/// Builds the steps against a copy of the hooks folder that each step updates, so that a later step
/// decides from what the earlier ones will have left.
private struct Planner {
    private struct File { var data: Data; var link: String?; var mode: Int }
    private enum Kind { case none, ours, retired, retiredUnknown, users }

    private let f: HookFacts
    private let known: Set<String>
    private var now: [String: File] = [:]
    private(set) var steps: [HookStep] = []

    init(_ facts: HookFacts, _ known: Set<String>) {
        f = facts
        self.known = known
        for name in Set(facts.files.keys).union(facts.links.keys) {
            now[name] = File(data: facts.files[name] ?? Data(), link: facts.links[name], mode: facts.modes[name] ?? 0o755)
        }
    }

    // MARK: Modes

    mutating func install() {
        if f.mustDispatch { return dispatch() }
        put(HookScripts.guardPath, HookScripts.commitGuard, "the commit guard")
        switch kind("pre-commit") {
        case .none, .ours: put("pre-commit", HookScripts.runner, "Flight Deck's runner")
        case .retired: put("pre-commit", HookScripts.runner, RetiredHooks.whyRunnerReplaced)
        // It runs `hooks.d` as Flight Deck's does, so the guard runs.
        case .retiredUnknown: leave("pre-commit", RetiredHooks.whyUnknown)
        case .users:
            // Copied, then replaced: at no point is there no hook.
            if !same("pre-commit", "pre-commit.orig") { copy("pre-commit", to: "pre-commit.orig", "your own hook, which the runner runs") }
            put("pre-commit", HookScripts.runner, "Flight Deck's runner")
        }
    }

    private mutating func dispatch() {
        let f = f, dir = f.dispatcherDir
        func write(_ name: String, _ data: Data, mode: Int = 0o755, _ why: String) -> [HookStep] {
            f.dispatcher[name] == data ? [] : [.write(dir.appendingPathComponent(name), data, mode: mode, why: why)]
        }
        steps += write(HookScripts.guardPath, HookScripts.commitGuard, "the commit guard")
        if !f.dispatching {
            let local = f.hooksPathScope == "local" ? f.hooksPath ?? "" : ""
            steps += write("original", Data(local.utf8), mode: 0o644, "what core.hooksPath was, so it can be put back")
        }
        for hook in HookScripts.clientHooks + HookScripts.rareHooks.filter({ now[$0] != nil }) {
            let first = hook == "pre-commit" ? "the commit guard, then " : ""
            steps += write(hook, HookScripts.dispatcher(hook, original: f.passThrough), "runs \(first)\(f.passThrough)/\(hook)")
        }
        if !f.dispatching { steps.append(.setHooksPath(dir.path)) }
    }

    /// After `install`: its runner is gone from pre-commit in place, and nothing else has changed.
    mutating func retire() {
        for hook in HookScripts.clientHooks + HookScripts.rareHooks where f.tracked.contains(hook) {
            switch kind(hook) {
            case .retired: restore(hook)
            case .retiredUnknown: leave(hook, RetiredHooks.whyUnknown)
            default: break
            }
        }
        for hook in RetiredHooks.hooks where !f.tracked.contains(hook) {
            switch kind(hook) {
            case .retired:
                if !otherScripts(hook).isEmpty { put(hook, HookScripts.runner, RetiredHooks.whyRunnerReplaced) }
                else if now[hook + ".orig"] != nil { copy(hook + ".orig", to: hook, RetiredHooks.whyOrigRestored(hook)) }
                else { delete(hook, RetiredHooks.whyRunnerDeleted) }
            case .retiredUnknown: leave(hook, RetiredHooks.whyUnknown)
            default: break
            }
        }
        for hook in RetiredHooks.hooks { delete(RetiredHooks.check(hook), RetiredHooks.whyCheckDeleted) }
        // Last: until here, a runner that is still running may need it.
        for hook in RetiredHooks.hooks where same(hook, hook + ".orig") && kind(hook) == .users {
            delete(hook + ".orig", "the same as \(hook)")
        }
    }

    mutating func remove() {
        if f.dispatching {
            let previous = String(decoding: f.dispatcher["original"] ?? Data(), as: UTF8.self)
            steps.append(previous.isEmpty ? .unsetHooksPath : .setHooksPath(previous))
        }
        if f.dispatcher[HookScripts.guardPath] != nil {
            steps.append(.delete(f.dispatcherDir.appendingPathComponent(HookScripts.guardPath), why: "the commit guard"))
        }
        if f.dispatching {
            // A `git commit` waiting on its editor read core.hooksPath already: without these
            // scripts it would skip commit-msg.
            steps.append(.leave(f.dispatcherDir, why: "a git command that is still running may use it; it now only passes hooks through"))
        }
        for hook in RetiredHooks.hooks {
            let orig = hook + ".orig"
            var putBack = hook == "pre-commit" && now[HookScripts.guardPath] != nil
            if kind(hook) == .ours {
                if !otherScripts(hook).isEmpty {
                    leave(hook, "it runs the other scripts in hooks.d/\(hook)")
                } else if now[orig] != nil {
                    copy(orig, to: hook, "your own hook, put back")
                    putBack = true
                } else {
                    delete(hook, "Flight Deck's runner")
                }
            }
            if putBack, same(hook, orig), kind(hook) == .users { delete(orig, "the same as \(hook)") }
        }
        // Last, because it is how an interrupted Remove is known.
        delete(HookScripts.guardPath, "the commit guard")
    }

    // MARK: Steps

    /// Restored only if git's copy runs all that the runner runs today: what it chains to is git's
    /// own copy, kept as `.orig`, and nothing else.
    private mutating func restore(_ hook: String) {
        let orig = now[hook + ".orig"]
        guard let copy = f.staged[hook], copy.mode & 0o100 != 0, !RetiredHooks.looksLikeRunner(copy.data),
              otherScripts(hook).isEmpty, orig == nil || orig?.data == copy.data else {
            return leave(hook, RetiredHooks.whyNotRestored)
        }
        steps.append(.restoreTracked(url(hook), why: RetiredHooks.whyRestored))
        now[hook] = File(data: copy.data, link: nil, mode: copy.mode)
    }

    private mutating func put(_ name: String, _ data: Data, _ why: String) {
        if let n = now[name], n.link == nil, n.data == data, n.mode & 0o100 != 0 { return }
        write(name, File(data: data, link: nil, mode: 0o755), why)
    }

    /// `name` as it is: its mode, and a link as a link.
    private mutating func copy(_ name: String, to: String, _ why: String) {
        guard let file = now[name] else { return }
        write(to, file, why)
    }

    private mutating func write(_ name: String, _ file: File, _ why: String) {
        if f.tracked.contains(name) { return leave(name, "git tracks it") }
        if let link = file.link {
            steps.append(.write(url(name), Data(link.utf8), mode: HookStep.symlink, why: why))
        } else {
            steps.append(.write(url(name), file.data, mode: file.mode, why: why))
        }
        now[name] = file
    }

    private mutating func delete(_ name: String, _ why: String) {
        guard now[name] != nil else { return }
        if f.tracked.contains(name) { return leave(name, "git tracks it") }
        steps.append(.delete(url(name), why: why))
        now[name] = nil
    }

    private mutating func leave(_ name: String, _ why: String) {
        let step = HookStep.leave(url(name), why: why)
        if !steps.contains(step) { steps.append(step) }
    }

    // MARK: Questions

    private func url(_ name: String) -> URL { f.hooksDir.appendingPathComponent(name) }

    /// A link is the user's own, unless what it names is a runner that would call itself as `.orig`.
    private func kind(_ name: String) -> Kind {
        guard let n = now[name] else { return .none }
        let isKnown = known.contains(RetiredHooks.digest(n.data, hooksDir: f.hooksDir))
        if isKnown || RetiredHooks.looksLikeRunner(n.data) { return isKnown && n.link == nil ? .retired : .retiredUnknown }
        return n.link == nil && HookScripts.isRunner(n.data) ? .ours : .users
    }

    private func same(_ a: String, _ b: String) -> Bool {
        guard let a = now[a], let b = now[b], a.link == b.link else { return false }
        return a.link != nil || a.data == b.data
    }

    /// What a runner at `hook` runs, besides the guard and the retired check.
    private func otherScripts(_ hook: String) -> [String] {
        now.keys.filter {
            $0.hasPrefix("hooks.d/\(hook)/") && now[$0]!.mode & 0o100 != 0 && $0 != HookScripts.guardPath && $0 != RetiredHooks.check(hook)
        }
    }
}
