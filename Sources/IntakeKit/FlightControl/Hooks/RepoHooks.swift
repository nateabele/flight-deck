import Darwin
import Foundation

public enum HookError: Error, LocalizedError, Equatable {
    case notARepository
    case worktreeHooksPath
    /// Something changed after the plan was made, so the rest of it was not done.
    case changed(String)
    /// git or a file operation failed.
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .notARepository: "This folder is not in a git repository."
        case .worktreeHooksPath: "This worktree sets its own core.hooksPath. Unset it there, then try again."
        case .changed(let what): "\(what) changed while Flight Deck was updating the git hooks. The rest was left for the next time."
        case .failed(let why): why
        }
    }
}

/// One repository's git hooks: what is there, and changing it.
///
/// Every hook must keep running at every moment, so a file is replaced by a rename, never in place
/// and never by a delete and a write. A commit may be running while this does.
public struct RepoHooks: Sendable {
    let project: URL
    private let environment: [String: String]
    /// How long to wait for a runner that is still running before a delete that would hurt it.
    private let drain: TimeInterval
    private let shipped: ShippedScripts
    /// What git's config says of core.hooksPath in a checkout, elsewhere than here: each value, or nil when
    /// there is no answer.
    public typealias Asking = @Sendable (URL) -> [String]?
    let asking: Asking?

    public init(project: URL) { self.init(project: project, asking: nil) }

    public init(project: URL, environment: [String: String] = ProcessInfo.processInfo.environment, asking: Asking?) {
        self.init(project: project, environment: environment, drain: 10, asking: asking)
    }

    init(project: URL, environment: [String: String], drain: TimeInterval, shipped: ShippedScripts = .all, asking: Asking? = nil) {
        self.shipped = shipped
        self.asking = asking
        self.project = project
        // `-C <folder>` must mean the repository it says, and the config the user's own git reads.
        var env = environment
        for k in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_COMMON_DIR", "GIT_PREFIX",
                  "GIT_LITERAL_PATHSPECS", "GIT_GLOB_PATHSPECS", "GIT_NOGLOB_PATHSPECS", "GIT_ICASE_PATHSPECS",
                  "GIT_CONFIG", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT"] { env[k] = nil }
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_OPTIONAL_LOCKS"] = "0"
        self.environment = env
        self.drain = drain
    }

    // MARK: Reading

    /// The git folder that every worktree of this repository shares, hooks included. nil when the
    /// project is not in a repository.
    public func repository() throws -> URL? {
        try line(["rev-parse", "--path-format=absolute", "--git-common-dir"], at: project).map { URL(fileURLWithPath: Self.resolved($0)) }
    }

    /// Each `core.hooksPath` that git sees here.
    public func hooksPathValues() throws -> [String] { try hooksPaths(at: project).map(\.value) }

    /// What is there. When it must not be changed, `problem` says why, the plan for it is a refusal, and
    /// Remove can still take out what is Flight Deck's.
    public func facts() throws -> HookFacts {
        guard let topPath = try line(["rev-parse", "--show-toplevel"], at: project), let commonDir = try repository() else {
            throw HookError.notARepository
        }
        let top = URL(fileURLWithPath: Self.resolved(topPath))
        var f = HookFacts(commonDir: commonDir, hooksDir: commonDir.appendingPathComponent("hooks"), hooksPath: nil, hooksPathScope: nil,
                          tracked: [], files: [:], topLevel: top)
        f.shipped = shipped
        let dir = f.dispatcherDir
        for name in HookScripts.clientHooks + HookScripts.rareHooks + [HookScripts.guardPath, "original"] {
            f.dispatcher[name] = try look(dir.appendingPathComponent(name), &f.seen)
        }
        // The retired tool's installer may have been here.
        for hook in RetiredHooks.hooks {
            let scripts = (try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("hooks.d/\(hook)").path)) ?? []
            for name in scripts.sorted().map({ "hooks.d/\(hook)/\($0)" }) + [hook + ".orig"] {
                f.dispatcher[name] = try look(dir.appendingPathComponent(name), &f.seen)
            }
        }

        f.installed = try look(f.mark, &f.seen) != nil

        let configured = try hooksPaths(at: top)
        f.configured = configured.map { "\($0.scope) \($0.value)" }
        f.hooksPath = configured.last?.value
        f.hooksPathScope = configured.last?.scope
        f.local = try localHooksPaths(commonDir)
        if f.hooksPathScope == "worktree" { f.problem = .worktreeHooksPath }
        if f.local.count > 1 { f.problem = .failed("core.hooksPath has several values in this repository's git config. Leave one, then try again.") }
        if Self.resolved(dir.path) != dir.path { f.problem = .failed("\(dir.path) is a link. Delete it, then try again.") }

        // The folder git looks at now; or, if that is Flight Deck's, the one it looked at before.
        var value = f.hooksPath
        if let value, !value.isEmpty { f.gitRunsNothing = !Self.isFolder(try fullPath(value, top)) }
        let untilThen = f.gitRunsNothing ? " Until then git runs no hooks here." : ""
        if f.ours {
            f.previous = Planner.previous(f.dispatcher["original"]?.data)
            if case .path(let path) = f.previous {
                let full = try fullPath(path, top)
                f.previousIsThere = Self.isFolder(full)
                if HookFacts.isOurs(full) { f.previous = nil }
            }
            if f.previous == nil {
                f.problem = .failed("\(dir.path)/original does not name a hooks folder, so where the hooks were is not known. Set core.hooksPath to that folder, then try again.\(untilThen)")
            }
        }
        if let set = value, HookFacts.isOurs(set) {
            if Self.resolved(set) == dir.path { f.hooksPath = dir.path }
            switch f.previous {
            case .path(let path): value = path
            case .unset: value = configured.last { !HookFacts.isOurs($0.value) }?.value
            case nil: value = nil
            }
            if !f.ours { f.problem = .failed("core.hooksPath names Flight Deck's folder, but not in this repository's own git config.") }
        }
        if let value {
            let full = value.isEmpty ? top.path : try fullPath(value, top)
            f.ownHooksGone = f.ours && !Self.isFolder(full)
            if value.isEmpty || !Self.isFolder(full) || HookFacts.isOurs(full) {
                f.problem = f.problem ?? .failed(f.dispatching
                    ? "The repository's own hooks folder, \(value), is not there now. \(f.putBack), then try again." : f.ours
                    ? "The repository's own hooks folder, \(value), is not there now. Put it back, or set core.hooksPath to the right folder, then try again.\(untilThen)"
                    : "core.hooksPath is \"\(value)\", which is not a hooks folder. Change or unset it, then try again.")
            }
            f.hooksDir = URL(fileURLWithPath: full)
            f.passThrough = value.isEmpty ? "" : try folder(value, top: top)
        } else {
            f.passThrough = f.hooksDir.path
            // Missing is fine for a runner, which goes in a new one, but not for a dispatcher.
            let missing = access(f.passThrough, F_OK) != 0 && !Self.isLink(f.passThrough)
            if missing ? f.ours : !Self.isFolder(f.passThrough) {
                f.problem = f.problem ?? .failed("\(f.passThrough) is not a folder.")
            }
            f.hooksDir = URL(fileURLWithPath: Self.resolved(f.hooksDir.path))
        }
        // core.hooksPath may have been set since the guard went in there.
        let unused = commonDir.appendingPathComponent("hooks").appendingPathComponent(HookScripts.guardPath)
        if !unused.isIn(f.hooksDir), Self.resolved(unused.path) == unused.path, try look(unused, &f.seen) != nil { f.unusedGuard = unused }
        f.outside = try isOutside(f)
        f.tracked = try tracked(f)
        try readFiles(&f)
        let mine = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        // A hook there, and what another tool may have renamed one to.
        let usual = Set(HookScripts.clientHooks + HookScripts.rareHooks)
        for name in Set(f.others + mine.filter { HookScripts.mayBeHook($0) || ($0.contains(".") && usual.contains(String($0.prefix { $0 != "." }))) }) { f.dispatcher[name] = try look(dir.appendingPathComponent(name), &f.seen) }
        // A dispatcher may name a folder that is not the one git's config does.
        if f.ours {
            for (name, file) in f.dispatcher where file.link == nil && HookScripts.isDispatcher(file.data) {
                let hook = name.hasSuffix(".orig") ? String(name.dropLast(5)) : name
                guard let named = HookScripts.target(of: file.data, hook: hook), named != f.passThrough else { continue }
                let folder = f.folders[named] ?? Self.folder(named, top)
                f.folders[named] = folder
                if folder.presence == .there, folder.path != f.hooksDir.path {
                    _ = try? look(URL(fileURLWithPath: folder.path).appendingPathComponent(hook), &f.seen)
                }
            }
        }
        f.conditional = try conditional(top)
        for name in f.tracked {
            guard f.files[name].map(RetiredHooks.looksLikeRunner) == true else { continue }
            f.staged[name] = try stagedCopy(f.hooksDir.appendingPathComponent(name))
        }
        return f
    }

    /// The folder that a dispatcher names, which may be on a disk or a server that is away.
    private static func folder(_ named: String, _ top: URL) -> HookFacts.Folder {
        let full = named.hasPrefix("/") ? named : "\(top.path)/\(named)"
        let presence = Presence.of(full)
        guard presence == .there else { return HookFacts.Folder(path: full, presence: presence) }
        let found = Presence.inTime { (resolved(full), isFolder(full)) }
        return HookFacts.Folder(path: found?.0 ?? full, presence: found?.1 == true ? .there : .unknown)
    }

    // MARK: Conditional includes

    /// The first file that an `includeIf` names, met here or not, that sets core.hooksPath. Every config
    /// file that git reads lists its own.
    private func conditional(_ top: URL) throws -> HookFacts.Conditional? {
        let r = try git(["config", "--show-origin", "-z", "--type=path", "--get-regexp", #"^includeif\..*\.path$"#], at: top)
        if r.status == 1, r.err.isEmpty { return nil }
        func unsure(_ file: String) -> HookFacts.Conditional { HookFacts.Conditional(file: file, isSure: false) }
        var fields = Self.nul(r.out, keepingEmpty: true)
        if fields.last == "" { fields.removeLast() }
        guard r.status == 0, r.err.isEmpty, fields.count % 2 == 0 else { return unsure("a path in an includeIf") }
        var read: Set<String> = []
        var doubt: HookFacts.Conditional?
        for i in stride(from: 0, to: fields.count, by: 2) {
            guard fields[i].hasPrefix("file:"), let path = Self.value(fields[i + 1]) else { return unsure(fields[i]) }
            let origin = String(fields[i].dropFirst(5)), from = origin.hasPrefix("/") ? origin : "\(top.path)/\(origin)"
            switch try hooksPath(in: Self.path(path, namedIn: from), top, &read) {
            case let found? where found.isSure: return found
            case let found: doubt = doubt ?? found
            }
        }
        return doubt
    }

    /// The same for one file, and those it includes. A file that is not there sets nothing.
    private func hooksPath(in file: String, _ top: URL, _ read: inout Set<String>) throws -> HookFacts.Conditional? {
        let unsure = HookFacts.Conditional(file: file, isSure: false)
        switch Presence.of(file) {
        case .gone: return nil
        case .unknown: return unsure
        case .there: break
        }
        guard read.insert(Self.resolved(file)).inserted else { return nil }
        var st = stat()
        guard stat(file, &st) == 0, st.st_mode & S_IFMT == S_IFREG, access(file, R_OK) == 0 else { return unsure }
        let r = try git(["config", "--file", file, "--no-includes", "-z", "--type=path", "--get-regexp",
                         #"^(core\.hookspath|include\.path|includeif\..*\.path)$"#], at: top)
        if r.status == 1, r.err.isEmpty { return nil }
        guard r.status == 0, r.err.isEmpty else { return unsure }
        let entries = Self.nul(r.out)
        if entries.contains(where: { $0.lowercased().hasPrefix("core.hookspath") }) { return HookFacts.Conditional(file: file, isSure: true) }
        var doubt: HookFacts.Conditional?
        for entry in entries {
            guard let path = Self.value(entry) else { return unsure }
            switch try hooksPath(in: Self.path(path, namedIn: file), top, &read) {
            case let found? where found.isSure: return found
            case let found: doubt = doubt ?? found
            }
        }
        return doubt
    }

    /// `key\nvalue`.
    private static func value(_ entry: String) -> String? {
        entry.firstIndex(of: "\n").map { String(entry[entry.index(after: $0)...]) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// A relative one is relative to the file that names it.
    private static func path(_ path: String, namedIn file: String) -> String {
        path.hasPrefix("/") ? path : (file as NSString).deletingLastPathComponent + "/" + path
    }

    private static func isLink(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0 && st.st_mode & S_IFMT == S_IFLNK
    }

    private static func isFolder(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    /// The folder `core.hooksPath=value` means in this checkout, with links resolved.
    private func fullPath(_ value: String, _ top: URL) throws -> String {
        let path = try folder(value, top: top)
        return Self.resolved(path.hasPrefix("/") ? path : "\(top.path)/\(path)")
    }

    /// Another checkout of this repository is inside it; a repository nested in this one is not.
    private func isOutside(_ f: HookFacts) throws -> Bool {
        if f.hooksDir.isIn(f.commonDir) { return false }
        guard Self.isFolder(f.hooksDir.path) else { return !f.hooksDir.isIn(f.topLevel) }
        guard let common = try line(["rev-parse", "--path-format=absolute", "--git-common-dir"], at: f.hooksDir) else { return true }
        return Self.resolved(common) != f.commonDir.path
    }

    /// Each `core.hooksPath` that applies here; the last one wins.
    private func hooksPaths(at top: URL) throws -> [(scope: String, value: String)] {
        let r = try git(["config", "--show-scope", "-z", "--get-all", "core.hooksPath"], at: top)
        if r.status == 1 { return [] }
        guard r.status == 0 else { throw HookError.failed("git config: \(r.err)") }
        var fields = String(decoding: r.out, as: UTF8.self).components(separatedBy: "\0")
        if fields.last == "" { fields.removeLast() }
        return stride(from: 0, to: fields.count - 1, by: 2).map { (fields[$0], fields[$0 + 1]) }
    }

    /// The values in the repository's own config file, and not in a file it includes.
    private func localHooksPaths(_ commonDir: URL) throws -> [String] {
        let r = try git(["config", "--file", commonDir.appendingPathComponent("config").path, "-z", "--get-all", "core.hooksPath"], at: commonDir)
        guard r.status == 0 || r.status == 1 else { throw HookError.failed("git config: \(r.err)") }
        return Self.nul(r.out)
    }

    /// The folder `core.hooksPath=value` means, with git's own rules for `~`. A relative one is
    /// relative to the top of whichever checkout the hook runs in.
    private func folder(_ value: String, top: URL) throws -> String {
        let r = try git(["-c", "core.hooksPath=\(value)", "rev-parse", "--git-path", "hooks"], at: top)
        guard r.status == 0 else { throw HookError.failed("git rev-parse: \(r.err)") }
        return Self.firstLine(r.out)
    }

    private func tracked(_ f: HookFacts) throws -> Set<String> {
        if f.hooksDir.isIn(f.commonDir) { return [] }
        guard Self.isFolder(f.hooksDir.path) else {
            // Not on disk, but a sparse checkout can still track it.
            if f.outside { return [] }
            let prefix = String(f.hooksDir.path.dropFirst(f.topLevel.path.count + 1)) + "/"
            let r = try git(["ls-files", "-z", "--", ":(literal)\(prefix)"], at: f.topLevel)
            guard r.status == 0 else { throw HookError.failed("git ls-files: \(r.err)") }
            return Set(Self.nul(r.out).map { String($0.dropFirst(prefix.count)) })
        }
        let r = try git(["ls-files", "-z"], at: f.hooksDir)
        // Guessing "nothing is tracked" would put Flight Deck's files over the user's.
        guard r.status == 0 || f.outside else { throw HookError.failed("git ls-files: \(r.err)") }
        return r.status == 0 ? Set(Self.nul(r.out)) : []
    }

    /// Only the names that matter: a hooks folder can be any folder at all.
    private func readFiles(_ f: inout HookFacts) throws {
        func isLink(_ name: String) -> Bool { Self.isLink(f.hooksDir.appendingPathComponent(name).path) }
        var names: [String] = []
        if isLink("hooks.d") { f.linkedFolders.insert("hooks.d") }
        for hook in HookScripts.clientHooks + HookScripts.rareHooks {
            names += [hook, hook + ".orig"]
            if isLink("hooks.d/\(hook)") { f.linkedFolders.insert("hooks.d/\(hook)") }
            let scripts = f.hooksDir.appendingPathComponent("hooks.d/\(hook)").path
            names += ((try? FileManager.default.contentsOfDirectory(atPath: scripts)) ?? []).sorted().map { "hooks.d/\(hook)/\($0)" }
        }
        let here = (try? FileManager.default.contentsOfDirectory(atPath: f.hooksDir.path)) ?? []
        f.executables = here.sorted().filter { name in
            var st = stat()
            return stat(f.hooksDir.appendingPathComponent(name).path, &st) == 0 && st.st_mode & S_IFMT == S_IFREG && st.st_mode & 0o100 != 0
        }
        f.renamedRunners = try here.sorted().filter { name in
            guard RetiredHooks.hooks.contains(where: { name != $0 && name.hasPrefix($0) }), !name.hasSuffix(".sample") else { return false }
            return try look(f.hooksDir.appendingPathComponent(name)).map { HookScripts.looksLikeRunner($0.data) || f.shipped.isRunner($0.data) } ?? false
        }
        for name in names {
            guard let file = try look(f.hooksDir.appendingPathComponent(name), &f.seen) else { continue }
            f.links[name] = file.link
            f.modes[name] = file.mode
            // A link to nothing has no contents.
            if file.link == nil || access(f.hooksDir.appendingPathComponent(name).path, F_OK) == 0 { f.files[name] = file.data }
        }
    }

    /// The file at `url`, also put in `seen`; nil when there is none, or it is a folder.
    private func look(_ url: URL, _ seen: inout [String: HookFacts.File]) throws -> HookFacts.File? {
        let file = try look(url)
        seen[url.path] = file
        return file
    }

    private func look(_ url: URL) throws -> HookFacts.File? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        var link: String?
        if st.st_mode & S_IFMT == S_IFLNK {
            link = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)
            guard stat(url.path, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { return HookFacts.File(data: Data(), link: link ?? "", mode: 0) }
        }
        guard st.st_mode & S_IFMT == S_IFREG else { return nil }
        guard let data = FileManager.default.contents(atPath: url.path) else { throw HookError.failed("\(url.path) cannot be read.") }
        return HookFacts.File(data: data, link: link, mode: Int(st.st_mode & 0o7777))
    }

    /// The index's copy of a tracked file, as a checkout would write it. nil when it has none, or is
    /// in conflict, or is a link.
    private func stagedCopy(_ url: URL) throws -> HookFacts.File? {
        let dir = url.deletingLastPathComponent(), name = url.lastPathComponent
        let r = try git(["ls-files", "-s", "-z", "--", ":(literal)\(name)"], at: dir)
        let entries = Self.nul(r.out).map { $0.prefix { $0 != "\t" }.split(separator: " ") }
        guard r.status == 0, entries.count == 1, entries[0].count == 3, entries[0][2] == "0",
              entries[0][0] == "100755" || entries[0][0] == "100644" else { return nil }
        let blob = try git(["cat-file", "--filters", ":./\(name)"], at: dir)
        return blob.status == 0 ? HookFacts.File(data: blob.out, mode: entries[0][0] == "100755" ? 0o755 : 0o644) : nil
    }

    // MARK: Changing

    /// Runs the steps in order and returns a line for each. A file that a step changes is first
    /// copied to its own full path under `backup`; a copy from an earlier run is kept. Throws at the
    /// first step that fails, or whose file is no longer what the plan was made from. That leaves
    /// every hook running: plan again and apply that. `stopAfter` is the test seam.
    public func apply(_ plan: HookPlan, backup: URL, stopAfter: Int? = nil) throws -> [String] {
        if let refusal = plan.refusal { throw refusal }
        var lines: [String] = []
        var deadline: Date?
        var expected = plan.facts?.seen ?? [:]
        func check(_ url: URL) throws {
            guard try look(url) == expected[url.path] else { throw HookError.changed(url.path) }
        }
        for step in plan.steps.prefix(stopAfter ?? .max) {
            switch step {
            case .leave: break
            case .write(let url, let data, let mode, _):
                try check(url)
                try keep(url, in: backup)
                try put(data, mode: mode, at: url)
                expected[url.path] = try look(url)
            case .restoreTracked(let url, _):
                // Still exactly the runner, and git's copy still the one that was checked.
                try check(url)
                guard let copy = try stagedCopy(url), copy == plan.facts?.staged[url.lastPathComponent] else {
                    throw HookError.changed("git's copy of \(url.path)")
                }
                try keep(url, in: backup)
                try put(copy.data, mode: copy.mode, at: url)
                expected[url.path] = try look(url)
            case .delete(let url, _):
                if let hook = Self.hook(using: url) {
                    deadline = deadline ?? Date().addingTimeInterval(drain)
                    if !RetiredHooks.waitForRunner(at: hook, until: deadline!), url.pathExtension == "orig" {
                        // Without this file that runner would skip the hook in it. The next run deletes it.
                        lines.append(HookStep.leave(url, why: "a commit or push that is still running needs it").line)
                        continue
                    }
                }
                try check(url)
                try keep(url, in: backup)
                if unlink(url.path) != 0 { throw Self.failure("delete", url) }
                expected[url.path] = nil
                Self.removeEmptyFolders(above: url)
            case .setHooksPath(let path):
                try changeHooksPath(to: path, plan, backup: backup)
            case .unsetHooksPath:
                try changeHooksPath(to: nil, plan, backup: backup)
            }
            lines.append(step.line)
        }
        return lines
    }

    /// Changes Flight Deck's own value, or the one the plan was made from, and no other.
    private func changeHooksPath(to path: String?, _ plan: HookPlan, backup: URL) throws {
        guard let commonDir = try repository() else { throw HookError.notARepository }
        guard try hooksPaths(at: project).map({ "\($0.scope) \($0.value)" }) == plan.facts?.configured else { throw HookError.changed("core.hooksPath") }
        let local = try localHooksPaths(commonDir)
        guard local == plan.facts?.local else { throw HookError.changed("core.hooksPath") }
        // Not the config file itself, which can hold a password.
        let was = plan.facts?.configured ?? []
        try save(as: commonDir.appendingPathComponent("core.hooksPath"), in: backup) {
            try Data((was.isEmpty ? "(unset)" : was.joined(separator: "\n")).appending("\n").utf8).write(to: $0)
        }

        func set(_ new: String?, inPlaceOf old: String?) throws {
            let arguments: [String]
            switch (new, old) {
            case (let new?, let old?): arguments = ["--replace-all", "--fixed-value", "core.hooksPath", new, old]
            case (let new?, nil): arguments = ["core.hooksPath", new]
            case (nil, let old?): arguments = ["--unset-all", "--fixed-value", "core.hooksPath", old]
            case (nil, nil): return
            }
            let r = try git(["config", "--local"] + arguments, at: project)
            guard r.status == 0 else { throw HookError.failed("git config: \(r.err)") }
        }
        let installing = path.map(HookFacts.isOurs) ?? false
        let old = local.last(where: HookFacts.isOurs) ?? (installing ? local.last : nil)
        try set(path, inPlaceOf: old)
        // A file that the config includes can override what was just set.
        if installing, try hooksPaths(at: project).last?.value != path {
            try set(old, inPlaceOf: path)
            throw HookError.failed("Another git config file overrides core.hooksPath in this repository.")
        }
    }

    /// The hook whose runner reads `url` while it runs.
    private static func hook(using url: URL) -> URL? {
        if url.pathExtension == "orig" { return url.deletingPathExtension() }
        let folder = url.deletingLastPathComponent(), parent = folder.deletingLastPathComponent()
        guard parent.lastPathComponent == "hooks.d" else { return nil }
        return parent.deletingLastPathComponent().appendingPathComponent(folder.lastPathComponent)
    }

    /// `hooks.d/<hook>` and `hooks.d`, once nothing is in them.
    private static func removeEmptyFolders(above url: URL) {
        let folder = url.deletingLastPathComponent(), parent = folder.deletingLastPathComponent()
        guard parent.lastPathComponent == "hooks.d" else { return }
        if rmdir(folder.path) == 0 { rmdir(parent.path) }
    }

    /// Copies a file, with its mode, or a link as a link. The copy gets its name only once it is
    /// known to be whole. An earlier copy is never replaced: it is the one from before anything changed.
    private func keep(_ url: URL, in backup: URL) throws {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return }
        try save(as: url, in: backup) { temp in
            try FileManager.default.copyItem(at: url, to: temp)
            let was = try look(url), copy = try look(temp)
            // A relative link names something else from here; that it is the same link is enough.
            guard was?.link == copy?.link, was?.link != nil || was == copy else { throw HookError.failed("the copy is not the same.") }
        }
    }

    /// Has `make` write a file, and gives it the name `url` has under `backup`, which only this user can open.
    private func save(as url: URL, in backup: URL, _ make: (URL) throws -> Void) throws {
        var st = stat()
        var to = backup.path + url.path
        var n = 1
        while lstat(to, &st) == 0 {
            n += 1
            to = "\(backup.path)\(url.path).\(n)"
        }
        let folder = URL(fileURLWithPath: to).deletingLastPathComponent()
        let temp = folder.appendingPathComponent(".partial-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            guard chmod(backup.path, 0o700) == 0 else { throw Self.failure("protect", backup) }
            try make(temp)
            guard rename(temp.path, to) == 0 else { throw Self.failure("rename", temp) }
        } catch {
            unlink(temp.path)
            throw HookError.failed("\(url.path) could not be backed up, so it was not changed: \(error.localizedDescription)")
        }
    }

    /// Writes a new file and renames it over `url`, so that anyone who opens `url` gets the whole old
    /// file or the whole new one.
    private func put(_ data: Data, mode: Int, at url: URL) throws {
        let folder = url.deletingLastPathComponent()
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) } catch {
            throw HookError.failed("\(folder.path) could not be made: \(error.localizedDescription)")
        }
        // Not beside a script in hooks.d/<hook>: a runner runs whatever it finds there.
        let parent = folder.deletingLastPathComponent()
        let scratch = parent.lastPathComponent == "hooks.d" ? parent : folder
        let temp = scratch.appendingPathComponent(".flight-deck-\(UUID().uuidString)").path
        do {
            if mode == HookStep.symlink {
                guard symlink(String(decoding: data, as: UTF8.self), temp) == 0 else { throw Self.failure("write", url) }
            } else {
                let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL, 0o600)
                guard fd >= 0 else { throw Self.failure("write", url) }
                let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                try handle.write(contentsOf: data)
                guard fchmod(fd, mode_t(mode & 0o7777)) == 0, fsync(fd) == 0 else { throw Self.failure("write", url) }
                try handle.close()
            }
            guard rename(temp, url.path) == 0 else { throw Self.failure("replace", url) }
        } catch {
            unlink(temp)
            throw error as? HookError ?? HookError.failed("\(url.path) could not be written: \(error.localizedDescription)")
        }
    }

    private static func failure(_ what: String, _ url: URL) -> HookError {
        .failed("Could not \(what) \(url.path): \(String(cString: strerror(errno)))")
    }

    // MARK: git

    /// The path with links resolved. The last part may not exist yet.
    static func resolved(_ path: String) -> String {
        if let p = realpath(path, nil) {
            defer { free(p) }
            return String(cString: p)
        }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        guard url.path != "/" else { return "/" }
        let parent = resolved(url.deletingLastPathComponent().path)
        return (parent == "/" ? "" : parent) + "/" + url.lastPathComponent
    }

    private static func nul(_ data: Data, keepingEmpty: Bool = false) -> [String] {
        data.split(separator: 0, omittingEmptySubsequences: !keepingEmpty).map { String(decoding: $0, as: UTF8.self) }
    }

    /// git ends a path with one newline; the rest of it is the path's own.
    private static func firstLine(_ data: Data) -> String {
        String(decoding: data.last == 0x0A ? data.dropLast() : data, as: UTF8.self)
    }

    /// nil when git refuses.
    private func line(_ arguments: [String], at folder: URL) throws -> String? {
        let r = try git(arguments, at: folder)
        return r.status == 0 ? Self.firstLine(r.out) : nil
    }

    /// Runs `git -C folder` for at most 2 s. Its output goes to unlinked files, not pipes, so nothing
    /// has to be drained while it runs.
    private func git(_ arguments: [String], at folder: URL) throws -> (status: Int32, out: Data, err: String) {
        let out = try Self.scratchFile(), err = try Self.scratchFile()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git", "-C", folder.path] + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = err
        // Never `waitUntilExit`: off the main thread it can miss the exit (see `CommandRunner`).
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { throw HookError.failed("git could not be run: \(error.localizedDescription)") }
        if exited.wait(timeout: .now() + 2) == .timedOut {
            // SIGTERM first: git deletes its lock file on that, and not on SIGKILL.
            process.terminate()
            if exited.wait(timeout: .now() + 1) == .timedOut { kill(process.processIdentifier, SIGKILL) }
            throw HookError.failed("git \(arguments.first { !$0.hasPrefix("-") && !$0.contains("=") } ?? "") did not finish in 2 seconds.")
        }
        try out.seek(toOffset: 0)
        try err.seek(toOffset: 0)
        return (process.terminationStatus, try out.readToEnd() ?? Data(),
                String(decoding: try err.readToEnd() ?? Data(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func scratchFile() throws -> FileHandle {
        var path = Array("\(NSTemporaryDirectory())flight-deck-git.XXXXXX".utf8CString)
        let fd = mkstemp(&path)
        guard fd >= 0 else { throw HookError.failed("A temporary file could not be made: \(String(cString: strerror(errno)))") }
        unlink(path)
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
}
