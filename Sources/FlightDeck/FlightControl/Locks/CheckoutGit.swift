import Foundation
import IntakeKit

/// What the locks ask of git. Every call runs off the main actor and is bounded: a git that does not
/// answer in time reads as one that could not be read.
struct CheckoutGit: Sendable {
    private let runner: CommandRunner
    private let loginPath: @Sendable () -> String?

    init(runner: CommandRunner = SystemCommandRunner(), loginPath: @escaping @Sendable () -> String? = { CheckoutGit.loginShellPath() }) {
        self.runner = runner
        self.loginPath = loginPath
    }

    /// The login shell's PATH, if it is known. The lookup can take seconds, so no call waits for it: until
    /// it is done, git runs on the app's own PATH.
    static func loginShellPath() -> String? {
        if let known = LoginShellPath.resolvedIfReady() { return known }
        DispatchQueue.global(qos: .utility).async { _ = LoginShellPath.resolve() }
        return nil
    }

    /// How long a call may take when nobody is waiting on the answer.
    static let patience: TimeInterval = 10
    /// How many paths one `git status` is given, well inside the argument limit.
    private static let batch = 200

    /// The real path of the checkout `project` is in; nil when there is none or git cannot say.
    func topLevel(of project: String) async -> String? {
        guard let out = await git(["rev-parse", "--show-toplevel"], in: project, within: Self.patience),
              out.exitCode == 0 else { return nil }
        var path = String(decoding: out.stdout, as: UTF8.self)
        if path.hasSuffix("\n") { path.removeLast() }
        return CheckoutPath.real(path)
    }

    /// Which of `paths` (checkout-relative) have uncommitted changes, untracked and deleted ones
    /// included, in the caller's spelling. Nil when git could not be read, which is not "clean".
    ///
    /// `--no-optional-locks`: never takes `index.lock` from an agent. `--no-renames`: both names of a
    /// rename are listed. `icase` where the volume ignores case: git lists a tracked file under the
    /// case it was added with, which need not be the one on disk.
    func dirty(_ paths: [String], in checkout: String, within seconds: TimeInterval = patience) async -> Set<String>? {
        let ignoresCase = CheckoutPath.ignoresCase(checkout)
        func fold(_ path: some StringProtocol) -> String { ignoresCase ? path.lowercased() : String(path) }
        let magic = ignoresCase ? ":(top,literal,icase)" : ":(top,literal)"
        var found: Set<String> = []
        for start in stride(from: 0, to: paths.count, by: Self.batch) {
            let some = paths[start..<min(start + Self.batch, paths.count)]
            let arguments = ["--no-optional-locks", "status", "--porcelain", "-z", "--untracked-files=all", "--no-renames", "--"]
            guard let out = await git(arguments + some.map { magic + $0 }, in: checkout, within: seconds),
                  out.exitCode == 0 else { return nil }
            var listed: Set<String> = []
            // "XY <path>", NUL-terminated. A directory is dirty while a file in it is.
            for record in out.stdout.split(separator: 0) where record.count > 3 {
                var path = fold(String(decoding: record.dropFirst(3), as: UTF8.self))[...]
                while !path.isEmpty {
                    listed.insert(String(path))
                    path = path.lastIndex(of: "/").map { path[..<$0] } ?? ""
                }
            }
            found.formUnion(some.filter { listed.contains(fold($0)) })
        }
        return found
    }

    /// The project's own never-locked patterns: `git config --add flightdeck.lockExempt '<glob>'`.
    func exemptGlobs(in checkout: String) async -> [String] { await readExemptGlobs(in: checkout) ?? [] }

    /// Nil when git could not be read. Exit 1 is "no such key".
    func readExemptGlobs(in checkout: String) async -> [String]? {
        guard let out = await git(["config", "-z", "--get-all", "flightdeck.lockExempt"], in: checkout, within: Self.patience),
              out.exitCode <= 1 else { return nil }
        return out.stdout.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Nil at the deadline, without waiting for the process to die: a git stuck in the kernel must not
    /// hold up the caller.
    private func git(_ arguments: [String], in directory: String, within seconds: TimeInterval) async -> CommandResult? {
        // Nothing inherited may re-aim git at another repository or change what a pathspec means.
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_TERMINAL_PROMPT"] = "0"
        // `status` runs a file's filter when only that can say whether it changed. An app opened from Finder
        // has no git-lfs on its PATH, and where the filter is required, git then fails.
        environment = LoginShellPath.repairing(environment, path: loginPath())
        let runner = runner, cwd = URL(fileURLWithPath: directory, isDirectory: true)
        let run = Task.detached { [environment] in
            try? await runner.run(executable: "git", arguments: arguments, cwd: cwd, environment: environment,
                                  processGroup: true, onSpawn: nil)
        }
        let (answers, answer) = AsyncStream.makeStream(of: CommandResult?.self)
        let timer = Task.detached {
            guard (try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))) != nil else { return }
            answer.yield(nil)
            run.cancel()
        }
        Task.detached {
            answer.yield(await run.value)
            timer.cancel()
        }
        for await first in answers { return first }
        return nil
    }
}

/// Paths as the lock table spells them. Files are looked at, git is not asked.
enum CheckoutPath {
    /// The absolute path with every link followed and, for what exists, the case it has on disk. What
    /// does not exist yet keeps its spelling under its nearest existing folder. Nil for a path that is
    /// not absolute or that no file could have.
    static func real(_ path: String) -> String? {
        guard path.hasPrefix("/"), path.utf8.count <= 4096, !path.utf8.contains(0) else { return nil }
        let parts = path.split(separator: "/")
        for count in stride(from: parts.count, through: 0, by: -1) {
            guard let found = realpath("/" + parts[..<count].joined(separator: "/"), nil) else { continue }
            defer { free(found) }
            var out = String(cString: found).split(separator: "/")[...]
            for part in parts[count...] where part != "." {
                if part == ".." { out = out.dropLast() } else { out.append(part) }
            }
            return "/" + out.joined(separator: "/")
        }
        return nil
    }

    /// `path` relative to `checkout` (a real path), or nil when it is not a file of that checkout:
    /// outside it, in `.git`, or in a worktree or repository nested in it.
    static func relative(_ path: String, to checkout: String) -> String? { real(path).flatMap { relative(real: $0, to: checkout) } }

    /// Whether a real path is below `checkout`, also in a worktree or repository nested there.
    static func isBelow(_ checkout: String, real full: String) -> Bool { below(checkout, full) != nil }

    private static func below(_ checkout: String, _ full: String) -> String? {
        let prefix = checkout.hasSuffix("/") ? checkout : checkout + "/"
        return full.hasPrefix(prefix) && full.count > prefix.count ? String(full.dropFirst(prefix.count)) : nil
    }

    /// The same for a path that is already real, which can be tried against several checkouts.
    static func relative(real full: String, to checkout: String) -> String? {
        guard let relative = below(checkout, full) else { return nil }
        var folder = checkout
        let parts = relative.split(separator: "/")
        if parts.first?.lowercased() == ".git" { return nil }
        for part in parts.dropLast() {
            folder += "/" + part
            var info = stat()
            if lstat(folder + "/.git", &info) == 0 { return nil }
        }
        return relative
    }

    /// Whether two spellings that differ only in case name one file there.
    static func ignoresCase(_ directory: String) -> Bool { pathconf(directory, _PC_CASE_SENSITIVE) == 0 }
}
