import Darwin
import Foundation

public enum HookError: Error, LocalizedError, Equatable {
    case notARepository
    /// The hook's name: it and its `.orig` both exist, and the runner can keep only one.
    case twoExistingHooks(String)
    case worktreeHooksPath
    /// git or a file operation failed.
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .notARepository: "This folder is not in a git repository."
        case .twoExistingHooks(let hook): "The git hooks folder has both \(hook) and \(hook).orig. Merge them into \(hook), then try again."
        case .worktreeHooksPath: "This worktree sets its own core.hooksPath. Unset it there, then try again."
        case .failed(let why): why
        }
    }
}

/// One repository's git hooks: what is there, and changing it.
///
/// Every hook must keep running at every moment, so a file is replaced by a rename, never in place
/// and never by a delete and a write. A commit may be running while this does.
public struct RepoHooks: Sendable {
    private let project: URL
    private let environment: [String: String]
    /// How long to wait for a runner that is still running before a delete that would hurt it.
    private let drain: TimeInterval

    public init(project: URL) {
        self.init(project: project, environment: ProcessInfo.processInfo.environment, drain: 10)
    }

    init(project: URL, environment: [String: String], drain: TimeInterval) {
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

    /// Throws when the hooks are in a state that Flight Deck must not change.
    public func facts() throws -> HookFacts {
        let f = try read()
        if f.hooksPathScope == "worktree" { throw HookError.worktreeHooksPath }
        if let hook = f.hookWithNoRoom { throw HookError.twoExistingHooks(hook) }
        return f
    }

    func read() throws -> HookFacts {
        guard let topPath = try line(["rev-parse", "--show-toplevel"], at: project),
              let common = try line(["rev-parse", "--path-format=absolute", "--git-common-dir"], at: project) else {
            throw HookError.notARepository
        }
        let top = URL(fileURLWithPath: Self.resolved(topPath)), commonDir = URL(fileURLWithPath: Self.resolved(common))
        var f = HookFacts(commonDir: commonDir, hooksDir: commonDir.appendingPathComponent("hooks"), hooksPath: nil, hooksPathScope: nil,
                          tracked: [], files: [:], topLevel: top)
        f.dispatcher = try readDispatcher(f.dispatcherDir)

        // What git looks at now; and, if that is Flight Deck's folder, what it looked at before.
        let configured = try hooksPaths(at: top)
        f.hooksPath = configured.last?.value
        f.hooksPathScope = configured.last?.scope
        var value = f.hooksPath
        if let set = value, Self.resolved(try folder(set, top: top)) == f.dispatcherDir.path {
            f.hooksPath = f.dispatcherDir.path
            guard let original = f.dispatcher["original"] else {
                throw HookError.failed("\(f.dispatcherDir.path)/original is missing, so the hooks folder it passes through to is not known.")
            }
            value = original.isEmpty ? configured.last { $0.scope == "global" || $0.scope == "system" }?.value
                                     : String(decoding: original, as: UTF8.self)
        }
        if let value {
            if value.isEmpty { throw HookError.failed("core.hooksPath is set but empty.") }
            let path = try folder(value, top: top)
            let relative = !path.hasPrefix("/")
            f.hooksDir = URL(fileURLWithPath: Self.resolved(relative ? "\(top.path)/\(path)" : path))
            f.passThrough = path
        } else {
            f.passThrough = f.hooksDir.path
            f.hooksDir = URL(fileURLWithPath: Self.resolved(f.hooksDir.path))
        }
        f.tracked = try tracked(f)
        try readFiles(&f)
        for name in f.tracked {
            guard f.files[name].map(RetiredHooks.looksLikeRunner) == true else { continue }
            f.staged[name] = try stagedCopy(f.hooksDir.appendingPathComponent(name))
        }
        return f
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

    /// The folder `core.hooksPath=value` means, with git's own rules for `~`. A relative one is
    /// relative to the top of whichever checkout the hook runs in.
    private func folder(_ value: String, top: URL) throws -> String {
        let r = try git(["-c", "core.hooksPath=\(value)", "rev-parse", "--git-path", "hooks"], at: top)
        guard r.status == 0 else { throw HookError.failed("git rev-parse: \(r.err)") }
        return Self.firstLine(r.out)
    }

    private func tracked(_ f: HookFacts) throws -> Set<String> {
        if f.hooksDir.path.hasPrefix(f.commonDir.path + "/") { return [] }
        let inside = f.hooksDir.path == f.topLevel.path || f.hooksDir.path.hasPrefix(f.topLevel.path + "/")
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: f.hooksDir.path, isDirectory: &isDir), isDir.boolValue else {
            // Not on disk, but a sparse checkout can still track it.
            guard inside else { return [] }
            let prefix = String(f.hooksDir.path.dropFirst(f.topLevel.path.count + 1)) + "/"
            let r = try git(["ls-files", "-z", "--", ":(literal)\(prefix)"], at: f.topLevel)
            guard r.status == 0 else { throw HookError.failed("git ls-files: \(r.err)") }
            return Set(Self.nul(r.out).map { String($0.dropFirst(prefix.count)) })
        }
        let r = try git(["ls-files", "-z"], at: f.hooksDir)
        // Guessing "nothing is tracked" would put Flight Deck's files over the user's.
        guard r.status == 0 || !inside else { throw HookError.failed("git ls-files: \(r.err)") }
        return r.status == 0 ? Set(Self.nul(r.out)) : []
    }

    /// Only the names that matter: a hooks folder can be any folder at all.
    private func readFiles(_ f: inout HookFacts) throws {
        var names: [String] = []
        for hook in HookScripts.clientHooks + HookScripts.rareHooks {
            names += [hook, hook + ".orig"]
            let scripts = f.hooksDir.appendingPathComponent("hooks.d/\(hook)").path
            names += ((try? FileManager.default.contentsOfDirectory(atPath: scripts)) ?? []).sorted().map { "hooks.d/\(hook)/\($0)" }
        }
        for name in names {
            let path = f.hooksDir.appendingPathComponent(name).path
            var st = stat()
            guard lstat(path, &st) == 0 else { continue }
            if st.st_mode & S_IFMT == S_IFLNK {
                f.links[name] = try? FileManager.default.destinationOfSymbolicLink(atPath: path)
                guard stat(path, &st) == 0 else { f.modes[name] = 0; continue }
            }
            guard st.st_mode & S_IFMT == S_IFREG else { continue }
            guard let data = FileManager.default.contents(atPath: path) else { throw HookError.failed("\(path) cannot be read.") }
            f.files[name] = data
            f.modes[name] = Int(st.st_mode & 0o7777)
        }
    }

    /// The scripts git could run, and `original`. One that has lost its mode reads as missing, so it
    /// is written again.
    private func readDispatcher(_ dir: URL) throws -> [String: Data] {
        var out: [String: Data] = [:]
        for name in HookScripts.clientHooks + HookScripts.rareHooks + [HookScripts.guardPath, "original"] {
            let path = dir.appendingPathComponent(name).path
            guard name == "original" || access(path, X_OK) == 0 else { continue }
            out[name] = FileManager.default.contents(atPath: path)
        }
        return out
    }

    /// The index's copy of a tracked file, as a checkout would write it. nil when it has none, or is
    /// in conflict, or is a link.
    private func stagedCopy(_ url: URL) throws -> HookFacts.Copy? {
        let dir = url.deletingLastPathComponent(), name = url.lastPathComponent
        let r = try git(["ls-files", "-s", "-z", "--", ":(literal)\(name)"], at: dir)
        let entries = Self.nul(r.out).map { $0.prefix { $0 != "\t" }.split(separator: " ") }
        guard r.status == 0, entries.count == 1, entries[0].count == 3, entries[0][2] == "0",
              entries[0][0] == "100755" || entries[0][0] == "100644" else { return nil }
        let blob = try git(["cat-file", "--filters", ":./\(name)"], at: dir)
        return blob.status == 0 ? HookFacts.Copy(data: blob.out, mode: entries[0][0] == "100755" ? 0o755 : 0o644) : nil
    }

    // MARK: Changing

    /// Runs the steps in order and returns a line for each. A file that a step changes is first
    /// copied to its own full path under `backup`; a copy from an earlier run is kept. Throws at the
    /// first step that fails, which leaves every hook running: plan again and apply that.
    /// `stopAfter` is the test seam.
    public func apply(_ plan: HookPlan, backup: URL, stopAfter: Int? = nil) throws -> [String] {
        var lines: [String] = []
        var deadline: Date?
        for step in plan.steps.prefix(stopAfter ?? .max) {
            switch step {
            case .leave: break
            case .write(let url, let data, let mode, _):
                try keep(url, in: backup)
                try put(data, mode: mode, at: url)
            case .restoreTracked(let url, _):
                guard let copy = try stagedCopy(url) else { throw HookError.failed("git has no copy of \(url.path) to restore.") }
                try keep(url, in: backup)
                try put(copy.data, mode: copy.mode, at: url)
            case .delete(let url, _):
                if let hook = Self.hook(using: url) {
                    deadline = deadline ?? Date().addingTimeInterval(drain)
                    if !RetiredHooks.waitForRunner(at: hook, until: deadline!), url.pathExtension == "orig" {
                        // Without this file that runner would skip the hook in it. The next run deletes it.
                        lines.append(HookStep.leave(url, why: "a commit or push that is still running needs it").line)
                        continue
                    }
                }
                try keep(url, in: backup)
                if unlink(url.path) != 0, errno != ENOENT { throw Self.failure("delete", url) }
                Self.removeEmptyFolders(above: url)
            case .setHooksPath(let path):
                try setHooksPath(path, backup: backup)
            case .unsetHooksPath:
                try keep(try config(), in: backup)
                let r = try git(["config", "--local", "--unset", "core.hooksPath"], at: project)
                // 5: it was not set.
                guard r.status == 0 || r.status == 5 else { throw HookError.failed("git config: \(r.err)") }
            }
            lines.append(step.line)
        }
        return lines
    }

    private func setHooksPath(_ path: String, backup: URL) throws {
        try keep(try config(), in: backup)
        let r = try git(["config", "--local", "core.hooksPath", path], at: project)
        guard r.status == 0 else { throw HookError.failed("git config: \(r.err)") }
        // An included file can override what was just set.
        guard try hooksPaths(at: project).last?.value == path else {
            throw HookError.failed("Another git config file overrides core.hooksPath in this repository.")
        }
    }

    private func config() throws -> URL {
        guard let common = try line(["rev-parse", "--path-format=absolute", "--git-common-dir"], at: project) else { throw HookError.notARepository }
        return URL(fileURLWithPath: Self.resolved(common)).appendingPathComponent("config")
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

    /// Copies a file, with its mode, or a link as a link. An earlier copy is never replaced: it is
    /// the one from before anything changed.
    private func keep(_ url: URL, in backup: URL) throws {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return }
        var to = URL(fileURLWithPath: backup.path + url.path)
        var n = 1
        while lstat(to.path, &st) == 0 {
            n += 1
            to = URL(fileURLWithPath: "\(backup.path)\(url.path).\(n)")
        }
        do {
            try FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: url, to: to)
        } catch {
            throw HookError.failed("\(url.path) could not be backed up: \(error.localizedDescription)")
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

    private static func nul(_ data: Data) -> [String] {
        data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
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
