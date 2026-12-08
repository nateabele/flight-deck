import XCTest
@testable import IntakeKit

/// Temp git repositories shaped like the five real ones, cut off from this Mac: no global or system
/// git config, a temp HOME and TMPDIR, and stub `gitleaks`, `br`, `git-lfs` and `flightdeck` that
/// log what they were given. The root's name has a space and a single quote, so every test also
/// proves the quoting.
final class HookRig {
    struct Out { var status: Int32; var out: String; var err: String }

    let root: URL
    let repo: URL
    let bin: URL
    let backup: URL
    let temp: URL
    private let logFile: URL
    private(set) var env: [String: String]
    /// The digests of the stand-in runners this rig wrote.
    private(set) var runners: Set<String> = []

    init() throws {
        let real = Darwin.realpath(FileManager.default.temporaryDirectory.path, nil)!
        defer { free(real) }
        root = URL(fileURLWithPath: String(cString: real)).appendingPathComponent("fd hooks it's \(UUID().uuidString)")
        repo = root.appendingPathComponent("my repo")
        bin = root.appendingPathComponent("bin")
        backup = root.appendingPathComponent("backup")
        temp = root.appendingPathComponent("tmp")
        logFile = root.appendingPathComponent("log")
        let home = root.appendingPathComponent("home")
        let config = root.appendingPathComponent("gitconfig")
        env = ["PATH": "\(bin.path):/usr/bin:/bin:/usr/sbin:/sbin", "HOME": home.path, "TMPDIR": temp.path,
               "GIT_CONFIG_GLOBAL": config.path, "GIT_CONFIG_SYSTEM": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
               "GIT_TERMINAL_PROMPT": "0", "HOOK_LOG": logFile.path, "LANG": "en_US.UTF-8"]
        if let dev = ProcessInfo.processInfo.environment["DEVELOPER_DIR"] { env["DEVELOPER_DIR"] = dev }

        for d in [repo, bin, temp, home] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        try """
        [user]
        \tname = T
        \temail = t@example.com
        [init]
        \tdefaultBranch = main
        [commit]
        \tgpgsign = false

        """.write(to: config, atomically: true, encoding: .utf8)

        try script(bin.appendingPathComponent("gitleaks"), Self.log("gitleaks") + """
        if [ -n "${SCAN_SLEEP:-}" ]; then sleep "$SCAN_SLEEP"; fi
        exit "${SCAN_STATUS:-0}"

        """)
        try script(bin.appendingPathComponent("br"), Self.log("br") + """
        mkdir -p .beads && echo flushed >>.beads/issues.jsonl

        """)
        try script(bin.appendingPathComponent("git-lfs"), Self.log("git-lfs", stdin: true))
        try script(bin.appendingPathComponent("flightdeck"), Self.log("flightdeck", stdin: true) + "exit \"${GUARD_STATUS:-0}\"\n")

        try git("init", "-q")
        try write("README.md", "hello\n")
        try git("add", "README.md")
        try git("commit", "-q", "-m", "init")
    }
    func cleanUp() { try? FileManager.default.removeItem(at: root) }

    // MARK: Running things

    /// A process that has started; `wait()` gives what it printed.
    final class Running {
        let process = Process()
        let out: URL, err: URL
        private let done = DispatchSemaphore(value: 0)
        init(_ exe: String, _ args: [String], cwd: URL, env: [String: String], scratch: URL) throws {
            let id = UUID().uuidString
            out = scratch.appendingPathComponent("out-\(id)"); err = scratch.appendingPathComponent("err-\(id)")
            for u in [out, err] { FileManager.default.createFile(atPath: u.path, contents: nil) }
            process.executableURL = URL(fileURLWithPath: exe)
            process.arguments = args
            process.currentDirectoryURL = cwd
            process.environment = env
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = try FileHandle(forWritingTo: out)
            process.standardError = try FileHandle(forWritingTo: err)
            process.terminationHandler = { [done] _ in done.signal() }
            try process.run()
        }
        func wait() -> Out {
            done.wait()
            return Out(status: process.terminationStatus,
                       out: (try? String(contentsOf: out, encoding: .utf8)) ?? "",
                       err: (try? String(contentsOf: err, encoding: .utf8)) ?? "")
        }
    }
    func start(_ exe: String, _ args: [String], cwd: URL? = nil, env extra: [String: String] = [:]) throws -> Running {
        try Running(exe, args, cwd: cwd ?? repo, env: env.merging(extra) { $1 }, scratch: root)
    }
    func run(_ exe: String, _ args: [String], cwd: URL? = nil, env extra: [String: String] = [:]) throws -> Out {
        try start(exe, args, cwd: cwd, env: extra).wait()
    }
    @discardableResult
    func git(_ args: String..., at cwd: URL? = nil, file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let r = try run("/usr/bin/git", args, cwd: cwd)
        XCTAssertEqual(r.status, 0, "git \(args): \(r.err)", file: file, line: line)
        return r.out
    }
    private var commits = 0
    /// Changes a file, stages it and starts a commit of it.
    func startCommit(at cwd: URL? = nil, env extra: [String: String] = [:], flags: [String] = []) throws -> Running {
        commits += 1
        let dir = cwd ?? repo
        try "change \(UUID().uuidString)\n".write(to: dir.appendingPathComponent("work.txt"), atomically: true, encoding: .utf8)
        try git("add", "work.txt", at: dir)
        return try start("/usr/bin/git", ["commit", "-q", "-m", "change \(commits)"] + flags, cwd: dir, env: extra)
    }
    func commit(at cwd: URL? = nil, env extra: [String: String] = [:], flags: [String] = []) throws -> Out {
        try startCommit(at: cwd, env: extra, flags: flags).wait()
    }
    /// Pushes to a new bare repository, and gives its remote's name and path.
    func push(env extra: [String: String] = [:]) throws -> (out: Out, name: String, path: String) {
        let bare = root.appendingPathComponent("remote-\(UUID().uuidString).git")
        try git("init", "-q", "--bare", bare.path)
        let name = bare.deletingPathExtension().lastPathComponent
        try git("remote", "add", name, bare.path)
        return (try run("/usr/bin/git", ["push", "-q", name, "HEAD:refs/heads/main"], env: extra), name, bare.path)
    }

    // MARK: The log

    var log: [String] {
        ((try? String(contentsOf: logFile, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }
    func clearLog() { try? FileManager.default.removeItem(at: logFile) }
    /// How many times `name` ran. Its input lines are `name < …` and do not count.
    func logged(_ name: String) -> Int { log.filter { $0 == name || $0.hasPrefix(name + " [") }.count }
    func waitFor(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        let end = Date().addingTimeInterval(20)
        while logged(name) == 0, Date() < end { usleep(10_000) }
        XCTAssertGreaterThan(logged(name), 0, "\(name) never ran", file: file, line: line)
    }

    /// sh that logs `name [arg] [arg]`, then each line of its input as `name < line`.
    static func log(_ name: String, stdin: Bool = false) -> String {
        """
        #!/bin/sh
        { printf '%s' '\(name)'; for a in "$@"; do printf ' [%s]' "$a"; done; echo; } >>"$HOOK_LOG"
        \(stdin ? "while IFS= read -r l; do printf '%s\\n' \"\(name) < $l\" >>\"$HOOK_LOG\"; done" : ":")

        """
    }

    // MARK: Files

    func script(_ url: URL, _ text: String, mode: Int = 0o755) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }
    func write(_ rel: String, _ text: String) throws {
        let u = repo.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: u, atomically: true, encoding: .utf8)
    }
    func text(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }
    func exists(_ url: URL) -> Bool { var st = stat(); return lstat(url.path, &st) == 0 }
    /// The permission bits, not following a link.
    func mode(_ url: URL) -> Int { var st = stat(); return lstat(url.path, &st) == 0 ? Int(st.st_mode & 0o7777) : -1 }
    func link(_ url: URL) -> String? { try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) }
    /// Every file under `dir`: its mode, and its contents or link target.
    func tree(_ dir: URL) -> [String: String] {
        var out: [String: String] = [:]
        guard let names = FileManager.default.enumerator(atPath: dir.path) else { return [:] }
        for case let name as String in names {
            let u = dir.appendingPathComponent(name)
            if let to = link(u) { out[name] = "link \(to)"; continue }
            var isDir: ObjCBool = false
            _ = FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir)
            out[name] = isDir.boolValue ? "dir" : "\(String(mode(u), radix: 8)) \((try? Data(contentsOf: u).base64EncodedString()) ?? "?")"
        }
        return out
    }
    /// Where `apply` keeps the copy of `url`.
    func backedUp(_ url: URL) -> URL { URL(fileURLWithPath: backup.path + url.path) }

    // MARK: Shapes

    var gitHooks: URL { repo.appendingPathComponent(".git/hooks") }
    var treeHooks: URL { repo.appendingPathComponent(".githooks") }
    var dispatcher: URL { repo.appendingPathComponent(".git/flight-deck-hooks") }

    static let scan = """
    #!/bin/sh
    if command -v gitleaks >/dev/null 2>&1; then
      exec gitleaks git --pre-commit --staged .
    fi
    exit 1

    """
    static let lfs = "#!/bin/sh\ncommand -v git-lfs >/dev/null 2>&1 || exit 2\ngit lfs pre-push \"$@\"\n"
    static let taskSync = "#!/bin/sh\nbr sync --flush-only\ngit add -A .beads\n"

    /// Behaves as the real runner does: lists the scripts when it starts, runs every one even after a
    /// failure, and looks for `.orig` only when it gets there.
    static func runner(_ hook: String, dir: URL, passArguments: Bool) -> String {
        """
        #!/usr/bin/env python3
        # mcp-agent-mail chain-runner (\(hook)): a stand-in
        # folder: \(dir.path)
        import os, subprocess, sys
        here = os.path.dirname(os.path.abspath(__file__))
        run = os.path.join(here, "hooks.d", "\(hook)")
        orig = os.path.join(here, "\(hook).orig")
        names = sorted(os.listdir(run)) if os.path.isdir(run) else []
        paths = [os.path.join(run, n) for n in names]
        paths = [p for p in paths if os.path.isfile(p) and os.access(p, os.X_OK)]
        data = sys.stdin.buffer.read() if "\(hook)" == "pre-push" else None
        first = 0
        def go(path):
            global first
            try:
                code = subprocess.run([path] + \(passArguments ? "sys.argv[1:]" : "[]"), input=data).returncode
            except OSError:
                code = 126
            first = first or code
        for p in paths:
            go(p)
        if os.path.exists(orig):
            go(orig)
        sys.exit(first)

        """
    }
    /// Starts as the real one does.
    static func check(_ hook: String) -> String {
        log("am-\(hook)").replacingOccurrences(of: "#!/bin/sh\n", with: "#!/bin/sh\n# mcp-agent-mail guard plugin (\(hook))\n")
    }
    func installRunner(_ dir: URL, passArguments: Bool = false, known: Bool = true) throws {
        for hook in ["pre-commit", "pre-push"] {
            let body = Self.runner(hook, dir: dir, passArguments: passArguments)
            try script(dir.appendingPathComponent(hook), body)
            if known { runners.insert(AgentMailHooks.digest(Data(body.utf8), hooksDir: dir)) }
            try script(dir.appendingPathComponent("hooks.d/\(hook)/50-agent-mail.py"), Self.check(hook) + """
            if [ -n "${AM_SLEEP:-}" ]; then sleep "$AM_SLEEP"; fi

            """)
        }
    }

    enum Shape: String, CaseIterable { case a, b, c, d, e }
    func make(_ shape: Shape, known: Bool = true) throws {
        switch shape {
        case .a:
            try script(treeHooks.appendingPathComponent("pre-commit"), Self.scan)
            try git("add", ".githooks")
            try git("commit", "-q", "-m", "hooks")
            try git("config", "core.hooksPath", treeHooks.path)
            try FileManager.default.copyItem(at: treeHooks.appendingPathComponent("pre-commit"),
                                             to: treeHooks.appendingPathComponent("pre-commit.orig"))
            try installRunner(treeHooks, known: known)
            // Installed where git no longer looks, so it never runs.
            try script(gitHooks.appendingPathComponent("hooks.d/pre-commit/60-beads-sync.sh"), Self.taskSync)
        case .b, .c, .d, .e:
            if shape == .b || shape == .d {
                try write(".agent-mail.yaml", "project: x\n")
                try git("add", ".agent-mail.yaml")
                try git("commit", "-q", "-m", "yaml")
            } else if shape == .e { try write(".agent-mail.yaml", "project: x\n") }
            if shape == .c {
                try script(gitHooks.appendingPathComponent("pre-push.orig"), Self.lfs)
                try script(gitHooks.appendingPathComponent("commit-msg"), Self.log("commit-msg"))
                try script(gitHooks.appendingPathComponent("post-commit"), Self.log("post-commit"))
            }
            try installRunner(gitHooks, passArguments: shape == .c, known: known)
            try script(gitHooks.appendingPathComponent("hooks.d/pre-commit/60-beads-sync.sh"), Self.taskSync)
        }
        clearLog()
    }

    // MARK: The code under test

    /// Which scripts count as Flight Deck's own.
    var shipped = ShippedScripts.all
    /// Stands in for the user's shell.
    var asking: RepoHooks.Asking?
    func hooks(at project: URL? = nil, drain: TimeInterval = 10) -> RepoHooks {
        RepoHooks(project: project ?? repo, environment: env, drain: drain, shipped: shipped, asking: asking)
    }
    func plan(_ mode: HookMode, at project: URL? = nil) throws -> HookPlan {
        HookPlan.make(try hooks(at: project).facts(), mode: mode, knownRunners: runners)
    }
    @discardableResult
    func apply(_ mode: HookMode, stopAfter: Int? = nil, at project: URL? = nil) throws -> [String] {
        try hooks(at: project).apply(plan(mode, at: project), backup: backup, stopAfter: stopAfter)
    }
}
