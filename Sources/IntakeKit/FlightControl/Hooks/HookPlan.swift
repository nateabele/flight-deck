import Foundation

/// What is on disk. `RepoHooks.facts()` reads it, and reading it changes nothing.
public struct HookFacts: Equatable, Sendable {
    /// One file. A link's contents and mode are those of the file it names.
    public struct File: Equatable, Sendable {
        public var data: Data
        public var link: String?
        /// Permission bits.
        public var mode: Int
        public init(data: Data, link: String? = nil, mode: Int) { self.data = data; self.link = link; self.mode = mode }
        var canRun: Bool { mode & 0o100 != 0 }
    }
    /// A folder that one of Flight Deck's dispatchers names, with links resolved.
    public struct Folder: Equatable, Sendable { public var path: String; public var presence: Presence }
    /// A config file that git reads only on some condition, and that sets core.hooksPath, or may.
    public struct Conditional: Equatable, Sendable {
        public var file: String
        public var isSure: Bool
        var sentence: String {
            isSure ? "\(file) sets core.hooksPath in some checkouts only (includeIf)"
                : "Flight Deck cannot be sure that git's config sets no core.hooksPath in some checkouts only (includeIf): \(file) cannot be read"
        }
    }
    /// What `core.hooksPath` was before Flight Deck set it.
    public enum Previous: Equatable, Sendable { case unset, path(String) }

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
    public var staged: [String: File]
    /// What is in Flight Deck's folder in the git dir, whether or not git looks there.
    public var dispatcher: [String: File]
    /// The top of the project's checkout.
    public var topLevel: URL
    /// The folder a dispatcher passes through to, as sh must see it: a relative hooks path stays
    /// relative, because it means each worktree's own folder.
    public var passThrough: String
    /// `hooksDir` is not this repository's, so nothing may be written there.
    public var outside: Bool
    /// Folders in `hooksDir` that are links, so what is in them may be anywhere.
    public var linkedFolders: Set<String> = []
    /// Every `core.hooksPath` that applies, as "scope value"; and those in the repository's own config.
    public var configured: [String] = []
    public var local: [String] = []
    /// nil when it is not known, or it names a folder of Flight Deck's.
    public var previous: Previous?
    /// The folder `previous` names is there now. It may not be: the branch may not have it.
    public var previousIsThere = true
    /// By the text in the dispatcher.
    public var folders: [String: Folder] = [:]
    public var conditional: Conditional?
    /// Which scripts are Flight Deck's, as it wrote them.
    public var shipped = ShippedScripts.all
    /// Flight Deck's hooks have been put in here, whatever has become of them since.
    public var installed = false
    /// `core.hooksPath` names a folder that is not there.
    public var gitRunsNothing = false
    /// The folder that Flight Deck passes hooks on to is not there.
    public var ownHooksGone = false
    /// Flight Deck's runner under names that another tool gave it.
    public var renamedRunners: [String] = []
    /// A guard in `.git/hooks` when git looks elsewhere.
    public var unusedGuard: URL?
    /// Why nothing may be installed. Remove goes ahead.
    public var problem: HookError?
    /// Every executable file in `hooksDir`, by name.
    public var executables: [String] = []
    /// Every file that was looked at and found, by its full path: what `apply` expects to find.
    public var seen: [String: File] = [:]

    public init(commonDir: URL, hooksDir: URL, hooksPath: String?, hooksPathScope: String?, tracked: Set<String>,
                files: [String: Data], modes: [String: Int] = [:], links: [String: String] = [:], staged: [String: File] = [:],
                dispatcher: [String: File] = [:], topLevel: URL, passThrough: String? = nil) {
        self.commonDir = commonDir; self.hooksDir = hooksDir
        self.hooksPath = hooksPath; self.hooksPathScope = hooksPathScope
        self.tracked = tracked; self.files = files; self.modes = modes; self.links = links
        self.staged = staged; self.dispatcher = dispatcher; self.topLevel = topLevel
        self.passThrough = passThrough ?? hooksDir.path
        outside = !hooksDir.isIn(topLevel) && !hooksDir.isIn(commonDir)
    }

    /// The file that says so, and where the repository was then.
    var mark: URL { commonDir.appendingPathComponent("flight-deck-installed") }
    var markText: Data { Data("Flight Deck has put its hooks in this repository, which was then at\n\(commonDir.path)\n".utf8) }
    private var installedAt: String? {
        seen[mark.path].flatMap { String(decoding: $0.data, as: UTF8.self).split(separator: "\n").last.map(String.init) }
    }
    static let dispatcherName = "flight-deck-hooks"
    var dispatcherDir: URL { commonDir.appendingPathComponent(Self.dispatcherName) }
    /// A `core.hooksPath` that Flight Deck set, here or in a repository this one was moved or copied from.
    static func isOurs(_ path: String) -> Bool { path.hasPrefix("/") && (path as NSString).lastPathComponent == dispatcherName }
    /// This repository's own config names Flight Deck's folder, though perhaps where it used to be.
    var ours: Bool { local.contains(where: Self.isOurs) }
    /// git runs Flight Deck's folder now.
    var dispatching: Bool { hooksPath == dispatcherDir.path }
    /// Hooks in Flight Deck's folder that another tool put there.
    var foreign: [String] {
        (HookScripts.clientHooks + HookScripts.rareHooks + others).filter {
            dispatcher[$0].map { $0.link != nil || !HookScripts.isDispatcher($0.data) } ?? false
        }
    }
    /// The executables in `hooksDir` that may be hooks, besides those git runs by itself.
    var others: [String] { executables.filter(HookScripts.mayBeHook) }
    /// Flight Deck's scripts that the user has edited.
    var edited: [URL] {
        guard installed else { return [] }
        var out: [URL] = []
        func check(_ file: File?, _ url: URL, isOurs: (Data) -> Bool, isShipped: (Data) -> Bool) {
            if let file, file.link == nil, isOurs(file.data), !isShipped(file.data) { out.append(url) }
        }
        func check(_ dir: URL, _ guardFile: File?) { check(guardFile, dir.appendingPathComponent(HookScripts.guardPath), isOurs: { _ in true }, isShipped: shipped.isGuard) }
        if !outside {
            check(hooksDir, seen[hooksDir.appendingPathComponent(HookScripts.guardPath).path])
            for hook in RetiredHooks.hooks {
                let url = hooksDir.appendingPathComponent(hook)
                check(seen[url.path], url, isOurs: HookScripts.looksLikeRunner, isShipped: shipped.isRunner)
            }
        }
        if ours {
            check(dispatcherDir, dispatcher[HookScripts.guardPath])
            for hook in dispatched {
                check(dispatcher[hook], dispatcherDir.appendingPathComponent(hook), isOurs: HookScripts.isDispatcher) { shipped.isDispatcher($0, hook: hook) }
            }
        }
        return out
    }
    /// What to do with Flight Deck's own runner in place, once it was edited. It may be all that runs a hook
    /// of the user's.
    var dropEditedRunner: String {
        let orig = hooksDir.appendingPathComponent("pre-commit.orig")
        guard let file = seen[orig.path], file.canRun, !HookScripts.looksLikeRunner(file.data), !shipped.isRunner(file.data) else { return "delete it" }
        return "move your own hook, \(orig.path), over it"
    }
    /// The hooks that Flight Deck's folder has a file for.
    var dispatched: [String] {
        let names = Set(dispatcher.keys), usual = HookScripts.clientHooks + HookScripts.rareHooks
        return usual.filter(names.contains) + names.filter { !$0.contains("/") && HookScripts.mayBeHook($0) }.sorted()
    }
    /// The folder that a dispatcher passes its hook on to, with links resolved; nil when it does not say.
    func target(_ data: Data, _ hook: String) -> String? {
        HookScripts.target(of: data, hook: hook).map {
            $0 == passThrough ? hooksDir.path : folders[$0]?.path ?? RepoHooks.resolved($0.hasPrefix("/") ? $0 : "\(topLevel.path)/\($0)")
        }
    }
    /// A folder that Flight Deck's scripts pass hooks on to, though git's config names another, as it was
    /// read now. It may have been misread: a file of it may be missing for a moment. So whatever runs from
    /// that folder is left to run. nil when it is gone for sure, and the right one is too: a config names it,
    /// or the one that is gone was this repository's own, before it was moved. That no config names one
    /// proves nothing: it may be away together with the folder.
    var elsewhere: (folder: String, isThere: Bool)? {
        guard ours, let hooksPath, Self.isOurs(hooksPath) else { return nil }
        let named = folders.filter { $0.value.path != hooksDir.path }.sorted { $0.key < $1.key }
        if let found = named.first(where: { $0.value.presence == .there }) { return (found.key, true) }
        let isNamed = previous == .unset && configured.contains { entry in
            !Self.isOurs(String(entry.drop { $0 != " " }.dropFirst()))
        }
        return named.first { $0.value.presence == .unknown || conditional != nil || !(isNamed || $0.key == installedAt.map { $0 + "/hooks" }) }
            .map { ($0.key, false) }
    }
    /// What to do when the folder that Flight Deck passes hooks on to is gone. Not "set core.hooksPath":
    /// that would take the guard out.
    var putBack: String {
        let checkouts = [topLevel, commonDir.deletingLastPathComponent()], value: String
        if case .path(let path) = previous { value = path } else { value = passThrough }
        let isInOne = !value.hasPrefix("/") && !value.hasPrefix("~") || checkouts.contains { URL(fileURLWithPath: value).isIn($0) }
        return isInOne ? "Put it back, or check out a branch that has it" : "Put it back"
    }
    /// git would run it.
    func canRun(_ name: String) -> Bool { files[name] != nil && (modes[name] ?? 0o755) & 0o100 != 0 }
}

extension URL {
    /// This folder is `other`, or is below it.
    func isIn(_ other: URL) -> Bool { path == other.path || path.hasPrefix(other.path + "/") }
}

/// `install` adds the guard, `cutover` also takes out the retired tool's hooks, and `remove` undoes
/// `install`. `upkeep` is for a repository that they have been put in: it takes out the retired tool's
/// hooks, and does not put back what the user has taken out or changed since.
public enum HookMode: Sendable { case install, cutover, upkeep, remove }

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
    /// Why there is nothing to do but report: `apply` throws it, and changes nothing.
    public var refusal: HookError?
    /// What the steps were decided from.
    var facts: HookFacts?

    public var lines: [String] { steps.map(\.line) }
    public var changesNothing: Bool {
        steps.allSatisfy { if case .leave = $0 { true } else { false } }
    }

    public static func make(_ facts: HookFacts, mode: HookMode, knownRunners: Set<String> = RetiredHooks.knownRunners) -> HookPlan {
        if mode == .upkeep, let (folder, isThere) = facts.elsewhere {
            let why = isThere ? "it still runs the hooks in \(folder), and git's hooks folder is now \(facts.passThrough)"
                : "its scripts name \(folder), which cannot be read now"
            return HookPlan(steps: [.leave(facts.dispatcherDir, why: why)], facts: facts)
        }
        var p = Planner(facts, knownRunners, retiring: mode != .install)
        if mode == .remove {
            p.remove()
        } else if let refusal = mode == .upkeep ? facts.problem : p.refusal {
            return HookPlan(steps: [.leave(nil, why: refusal.localizedDescription)], refusal: refusal, facts: facts)
        } else {
            if mode == .upkeep { p.upkeep() } else { p.install() }
            if mode != .install { p.retire() }
        }
        p.reportRenamedRunners()
        return HookPlan(steps: p.steps, facts: facts)
    }
}

/// Builds the steps against a copy of the hooks folder that each step updates, so that a later step
/// decides from what the earlier ones will have left.
struct Planner {
    private typealias File = HookFacts.File
    private enum Kind { case none, ours, retired, retiredUnknown, users }

    private let f: HookFacts
    private let known: Set<String>
    private let retiring: Bool
    private var now: [String: File] = [:]
    private(set) var steps: [HookStep] = []

    init(_ facts: HookFacts, _ known: Set<String>, retiring: Bool = false) {
        f = facts
        self.known = known
        self.retiring = retiring
        for name in Set(facts.files.keys).union(facts.links.keys) {
            now[name] = File(data: facts.files[name] ?? Data(), link: facts.links[name], mode: facts.modes[name] ?? 0o755)
        }
    }

    // MARK: Modes

    /// Flight Deck's runner goes in the hooks folder only where nothing of the user's is in its way.
    /// A hook of the user's is never renamed: it may read its own name, or run `.orig` itself.
    var inPlace: Bool {
        guard f.hooksPath == nil, !f.ours, !f.outside, f.tracked.isEmpty,
              f.linkedFolders.isDisjoint(with: ["hooks.d", "hooks.d/pre-commit"]) else { return false }
        let orig = now["pre-commit.orig"]
        switch kind("pre-commit") {
        case .ours: return true
        // It fails on an `.orig` that it cannot run. Flight Deck's would skip that.
        case .retired: return orig?.canRun ?? true
        case .none: return orig == nil
        case .retiredUnknown, .users: return false
        }
    }

    /// Why nothing may be installed.
    var refusal: HookError? {
        if let problem = f.problem { return problem }
        // Taken for the user's hook, it would be passed on to, and run the guard a second time.
        if !inPlace, !f.ours, let n = now["pre-commit"], n.link == nil, HookScripts.looksLikeRunner(n.data), !f.shipped.isRunner(n.data) {
            let todo = f.dropEditedRunner
            return .failed("\(url("pre-commit").path) is Flight Deck's own, and was edited. \(todo.prefix(1).uppercased() + todo.dropFirst()), then try again.")
        }
        // A core.hooksPath in the repository's own config goes before it, in every checkout.
        if !inPlace, let conditional = f.conditional {
            return .failed("\(conditional.sentence). Flight Deck's would replace it there, and those hooks would stop. "
                + (conditional.isSure ? "Take it out of that file, then try again." : "Put that right, then try again."))
        }
        // Pointing git at that folder would turn this hook on, and the repository's own off.
        if !inPlace, !f.ours, let hook = foreign.first {
            return .failed("\(f.dispatcherDir.appendingPathComponent(hook).path) is not Flight Deck's. Move it away, then try again.")
        }
        return nil
    }

    mutating func install() {
        if inPlace {
            let why = kind("pre-commit") == .retired ? RetiredHooks.whyRunnerReplaced : "Flight Deck's runner"
            put(HookScripts.guardPath, HookScripts.commitGuard, "the commit guard")
            put("pre-commit", HookScripts.runner("pre-commit"), why)
        } else {
            let f = f
            writeOurs(HookScripts.guardPath, HookScripts.commitGuard, "the commit guard")
            if !f.ours {
                let path = f.local.last.map { $0 + "\n" } ?? Self.unset
                writeOurs("original", Data(path.utf8), mode: 0o644, "what core.hooksPath was, so it can be put back")
            }
            dispatch(dispatchable)
            if !f.dispatching { steps.append(.setHooksPath(f.dispatcherDir.path)) }
        }
        // From here on, what the user changes is left as it is.
        if f.seen[f.mark.path]?.data != f.markText {
            steps.append(.write(f.mark, f.markText, mode: 0o644, why: "so that Flight Deck leaves alone what you change later"))
        }
    }

    /// The hooks were put in before. A missing guard, dispatcher or core.hooksPath is the user's doing;
    /// what it mends is Flight Deck's own: a path that came along when the repository was moved or copied,
    /// a script as an earlier version wrote it, or that names a folder where the hooks are no more, and a
    /// hook, added since, that its folder hides. A script that is off stays off.
    mutating func upkeep() {
        let f = f, newer = "a newer version"
        func update(_ name: String, _ data: Data, _ isShipped: (Data) -> Bool) {
            guard let n = now[name], n.link == nil, n.data != data, isShipped(n.data) else { return }
            write(name, File(data: data, mode: n.mode), newer)
        }
        update(HookScripts.guardPath, HookScripts.commitGuard, f.shipped.isGuard)
        for hook in RetiredHooks.hooks { update(hook, HookScripts.runner(hook), f.shipped.isRunner) }
        if f.ours, let path = f.hooksPath, HookFacts.isOurs(path) {
            func updateOurs(_ name: String, _ file: File, _ data: Data, _ why: String) {
                if file.link == nil, file.data != data { steps.append(.write(f.dispatcherDir.appendingPathComponent(name), data, mode: file.mode, why: why)) }
            }
            if let file = f.dispatcher[HookScripts.guardPath], f.shipped.isGuard(file.data) {
                updateOurs(HookScripts.guardPath, file, HookScripts.commitGuard, newer)
            }
            let retired = retiredInOurs, foreign = foreign, dispatchable = dispatchable
            for hook in dispatchable + f.dispatched.filter({ !dispatchable.contains($0) }) {
                if retired.contains(hook) || foreign.contains(hook) {
                    dispatch([hook])
                } else if let file = f.dispatcher[hook] {
                    if f.shipped.isDispatcher(file.data, hook: hook) { updateOurs(hook, file, HookScripts.dispatcher(hook, original: f.passThrough), "runs \(runs(hook))") }
                } else if !HookScripts.clientHooks.contains(hook) {
                    dispatch([hook])
                }
            }
            if !f.dispatching { steps.append(.setHooksPath(f.dispatcherDir.path)) }
            // Last: until the scripts are right, this is what they are known by.
            if f.seen[f.mark.path]?.data != f.markText { steps.append(.write(f.mark, f.markText, mode: 0o644, why: "where the repository is now")) }
        }
        for url in f.edited { steps.append(.leave(url, why: "it was edited, so it is not updated")) }
    }

    /// What a dispatcher runs at `hook`, in words.
    private func runs(_ hook: String) -> String { "\(hook == "pre-commit" ? "the commit guard, then " : "")\(f.passThrough)/\(hook)" }

    private var dispatchable: [String] { HookScripts.clientHooks + HookScripts.rareHooks.filter { now[$0] != nil } + f.others }

    private mutating func dispatch(_ hooks: [String]) {
        let f = f, foreign = foreign, retired = retiredInOurs
        for hook in hooks {
            let runs = runs(hook)
            if foreign.contains(hook) {
                steps.append(.leave(f.dispatcherDir.appendingPathComponent(hook), why: "another tool put it here, where Flight Deck runs \(runs)"))
            } else {
                writeOurs(hook, HookScripts.dispatcher(hook, original: f.passThrough), "runs \(runs)\(retired.contains(hook) ? RetiredHooks.inPlaceOfRunner : "")")
            }
        }
    }

    /// Writes a file in Flight Deck's own folder, unless it is there.
    private mutating func writeOurs(_ name: String, _ data: Data, mode: Int = 0o755, _ why: String) {
        if let file = f.dispatcher[name], file.link == nil, file.data == data, file.canRun || mode & 0o100 == 0 { return }
        steps.append(.write(f.dispatcherDir.appendingPathComponent(name), data, mode: mode, why: why))
    }

    /// What `original` says when core.hooksPath was not set.
    private static let unset = "(unset)\n"
    /// Reads `original`. An empty one says nothing: guessing could turn off every hook.
    static func previous(_ original: Data?) -> HookFacts.Previous? {
        guard let original else { return nil }
        var text = String(decoding: original, as: UTF8.self)
        if text + "\n" == unset || text == unset { return .unset }
        if text.hasSuffix("\n") { text.removeLast() }
        return text.isEmpty ? nil : .path(text)
    }

    /// After `install`: its runner is gone from pre-commit in place, and nothing else has changed.
    mutating func retire() {
        if f.ours { retireInOurs() }
        if f.outside {
            // Other repositories may use it.
            let here = RetiredHooks.hooks.contains { [.retired, .retiredUnknown].contains(kind($0)) || isCheck($0) }
            if here { steps.append(.leave(f.hooksDir, why: RetiredHooks.whyOutside)) }
            return
        }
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
                // It fails on that one, and nothing else here would.
                if now[hook + ".orig"]?.canRun == false { leave(hook, RetiredHooks.whyOrigOff(hook)) }
                else if !otherScripts(hook).isEmpty || runsGuard(hook) { put(hook, HookScripts.runner(hook), RetiredHooks.whyRunnerReplaced) }
                else if now[hook + ".orig"] != nil, !origIsRunner(hook) { copy(hook + ".orig", to: hook, RetiredHooks.whyOrigRestored(hook)) }
                else { delete(hook, RetiredHooks.whyRunnerDeleted) }
            case .retiredUnknown: leave(hook, RetiredHooks.whyUnknown)
            default: break
            }
        }
        for hook in RetiredHooks.hooks {
            let name = RetiredHooks.check(hook)
            if isCheck(hook) { delete(name, RetiredHooks.whyCheckDeleted) }
            else if now[name] != nil { leave(name, RetiredHooks.whyNotCheck) }
        }
        // Last: until here, a runner that is still running may need it.
        for hook in RetiredHooks.hooks where same(hook, hook + ".orig") && kind(hook) == .users {
            delete(hook + ".orig", "the same as \(hook)")
        }
        for hook in RetiredHooks.hooks { deleteRunnerKeptAsOrig(hook) }
    }

    /// Its installer follows core.hooksPath into Flight Deck's own folder, and keeps the dispatcher as
    /// `.orig`. `dispatch` has put a dispatcher back.
    private mutating func retireInOurs() {
        func delete(_ name: String, _ why: String) { steps.append(.delete(f.dispatcherDir.appendingPathComponent(name), why: why)) }
        for hook in RetiredHooks.hooks where RetiredHooks.isCheck(f.dispatcher[RetiredHooks.check(hook)]?.data) {
            delete(RetiredHooks.check(hook), RetiredHooks.whyCheckDeleted)
        }
        for hook in RetiredHooks.hooks where !foreign.contains(hook) {
            if let orig = f.dispatcher[hook + ".orig"], orig.link == nil, HookScripts.isDispatcher(orig.data) { delete(hook + ".orig", "Flight Deck's own") }
        }
    }

    /// Where its runner is in Flight Deck's own folder, and runs nothing that a dispatcher would not.
    private var retiredInOurs: [String] {
        guard retiring else { return [] }
        return RetiredHooks.hooks.filter { hook in
            guard let file = f.dispatcher[hook], file.link == nil,
                  known.contains(RetiredHooks.digest(file.data, hooksDir: f.dispatcherDir)) else { return false }
            if let orig = f.dispatcher[hook + ".orig"], orig.link != nil || !HookScripts.isDispatcher(orig.data) { return false }
            return !f.dispatcher.contains { name, script in
                name.hasPrefix("hooks.d/\(hook)/") && script.canRun && name != HookScripts.guardPath
                    && !(name == RetiredHooks.check(hook) && RetiredHooks.isCheck(script.data))
            }
        }
    }
    private var foreign: [String] { f.foreign.filter { !retiredInOurs.contains($0) } }

    /// The retired tool, installed again, keeps Flight Deck's runner as `.orig`. Where a hook of the user's
    /// is, that hook may run it, so it stays.
    private mutating func deleteRunnerKeptAsOrig(_ hook: String) {
        if origIsRunner(hook), [.ours, .none].contains(kind(hook)) { delete(hook + ".orig", "Flight Deck's runner") }
    }

    /// Another tool renamed it, and may run it from its own hook.
    mutating func reportRenamedRunners() {
        let deleted = Set(steps.compactMap { if case .delete(let url, _) = $0 { url } else { nil } })
        for name in f.renamedRunners where !deleted.contains(url(name)) {
            leave(name, "Flight Deck's runner, which another tool renamed; it still runs the same scripts")
        }
    }

    mutating func remove() {
        if f.ours {
            let tools = foreign.filter { f.dispatcher[$0]?.canRun == true }
            if f.dispatching, !tools.isEmpty {
                steps.append(.leave(f.dispatcherDir, why: "core.hooksPath still names it, for the hooks another tool put there: \(tools.joined(separator: ", "))"))
            } else if let previous = f.previous {
                switch previous {
                case .unset: steps.append(.unsetHooksPath)
                case .path(let path): steps.append(.setHooksPath(path))
                }
                let why: String
                if case .path(let path) = previous, !f.previousIsThere {
                    why = "core.hooksPath goes back to \(path), which is not there, so git runs no hooks until it is"
                } else if f.dispatching {
                    // A `git commit` waiting on its editor read core.hooksPath already: without these
                    // scripts it would skip commit-msg.
                    why = "a git command that is still running may use it; it now only passes hooks through"
                } else {
                    why = "git does not look here"
                }
                steps.append(.leave(f.dispatcherDir, why: why + (tools.isEmpty ? "" : "; it holds another tool's \(tools.joined(separator: ", "))")))
            } else if f.gitRunsNothing {
                steps.append(.leave(f.dispatcherDir, why: "core.hooksPath names \(f.hooksPath ?? ""), which is not there, so git runs no hooks; what it was before is not known"))
            } else {
                steps.append(.leave(f.dispatcherDir, why: "core.hooksPath still names it, because what it was before is not known; it now only passes hooks through"))
            }
        }
        if f.dispatcher[HookScripts.guardPath] != nil {
            steps.append(.delete(f.dispatcherDir.appendingPathComponent(HookScripts.guardPath), why: "the commit guard"))
        }
        if let url = f.unusedGuard { steps.append(.delete(url, why: "the commit guard")) }
        if f.outside { return }
        for hook in RetiredHooks.hooks {
            let orig = hook + ".orig"
            var putBack = hook == "pre-commit" && now[HookScripts.guardPath] != nil
            if kind(hook) == .ours {
                if !otherScripts(hook).isEmpty {
                    leave(hook, "it runs the other scripts in hooks.d/\(hook)")
                } else if now[orig] != nil, !origIsRunner(hook) {
                    copy(orig, to: hook, "your own hook, put back")
                    putBack = true
                } else {
                    delete(hook, "Flight Deck's runner")
                }
            }
            if putBack, same(hook, orig), kind(hook) == .users { delete(orig, "the same as \(hook)") }
            deleteRunnerKeptAsOrig(hook)
        }
        // Last, because it is how an interrupted Remove is known.
        delete(HookScripts.guardPath, "the commit guard")
    }

    // MARK: Steps

    /// Restored only if git's copy runs all that the runner runs today: what it chains to is git's
    /// own copy, kept as `.orig`, and nothing else.
    private mutating func restore(_ hook: String) {
        let orig = now[hook + ".orig"]
        guard let copy = f.staged[hook], copy.canRun, !RetiredHooks.looksLikeRunner(copy.data),
              otherScripts(hook).isEmpty, orig == nil || orig?.data == copy.data else {
            return leave(hook, RetiredHooks.whyNotRestored)
        }
        steps.append(.restoreTracked(url(hook), why: RetiredHooks.whyRestored))
        now[hook] = copy
    }

    private mutating func put(_ name: String, _ data: Data, _ why: String) {
        if let n = now[name], n.link == nil, n.data == data, n.canRun { return }
        write(name, File(data: data, mode: 0o755), why)
    }

    /// `name` as it is: its mode, and a link as a link.
    private mutating func copy(_ name: String, to: String, _ why: String) {
        guard let file = now[name] else { return }
        write(to, file, why)
    }

    private mutating func write(_ name: String, _ file: File, _ why: String) {
        if let reason = untouchable(name) { return leave(name, reason) }
        if let link = file.link {
            steps.append(.write(url(name), Data(link.utf8), mode: HookStep.symlink, why: why))
        } else {
            steps.append(.write(url(name), file.data, mode: file.mode, why: why))
        }
        now[name] = file
    }

    private mutating func delete(_ name: String, _ why: String) {
        guard now[name] != nil else { return }
        if let reason = untouchable(name) { return leave(name, reason) }
        steps.append(.delete(url(name), why: why))
        now[name] = nil
    }

    private mutating func leave(_ name: String, _ why: String) {
        let step = HookStep.leave(url(name), why: why)
        if !steps.contains(step) { steps.append(step) }
    }

    // MARK: Questions

    private func url(_ name: String) -> URL { f.hooksDir.appendingPathComponent(name) }

    private func untouchable(_ name: String) -> String? {
        if f.tracked.contains(name) { return "git tracks it" }
        if f.outside || f.linkedFolders.contains(where: { name.hasPrefix($0 + "/") }) { return "it is outside this repository" }
        return nil
    }

    /// A link is the user's own, unless what it names is a runner that would call itself as `.orig`.
    private func kind(_ name: String) -> Kind {
        guard let n = now[name] else { return .none }
        let isKnown = known.contains(RetiredHooks.digest(n.data, hooksDir: f.hooksDir))
        if isKnown || RetiredHooks.looksLikeRunner(n.data) { return isKnown && n.link == nil ? .retired : .retiredUnknown }
        return n.link == nil && f.shipped.isRunner(n.data) ? .ours : .users
    }

    private func origIsRunner(_ hook: String) -> Bool {
        now[hook + ".orig"].map { $0.link == nil && f.shipped.isRunner($0.data) } ?? false
    }

    /// The guard is there for a runner at `hook` to run.
    private func runsGuard(_ hook: String) -> Bool { hook == "pre-commit" && !f.ours && now[HookScripts.guardPath]?.canRun == true }

    private func isCheck(_ hook: String) -> Bool { RetiredHooks.isCheck(now[RetiredHooks.check(hook)]?.data) }

    /// One can stand in for the other: git ignores a hook that is not executable.
    private func same(_ a: String, _ b: String) -> Bool {
        guard let a = now[a], let b = now[b], a.link == b.link, a.canRun == b.canRun else { return false }
        return a.link != nil || a.data == b.data
    }

    /// What a runner at `hook` runs, besides the guard and the retired check.
    private func otherScripts(_ hook: String) -> [String] {
        now.keys.filter {
            $0.hasPrefix("hooks.d/\(hook)/") && now[$0]!.canRun && $0 != HookScripts.guardPath && !($0 == RetiredHooks.check(hook) && isCheck(hook))
        }
    }
}
