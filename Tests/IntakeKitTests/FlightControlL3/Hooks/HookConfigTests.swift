import XCTest
@testable import IntakeKit

/// Where git is told to look for hooks, by config files that come and go. A scan that runs must not stop.
final class HookConfigTests: XCTestCase {
    private var made: [HookRig] = []
    override func tearDown() { made.forEach { $0.cleanUp() }; made = [] }
    private func rig() throws -> HookRig {
        let r = try HookRig()
        made.append(r)
        return r
    }
    private let tab = ["FLIGHT_DECK_SESSION_ID": "x"]
    private func config(_ r: HookRig) -> URL { r.root.appendingPathComponent("gitconfig") }
    private func away(_ r: HookRig) -> URL { r.root.appendingPathComponent("away") }
    private func quoted(_ path: String) -> String { "\"" + path + "\"" }

    private func hook(_ dir: URL, _ text: String, _ r: HookRig) throws { try r.script(dir.appendingPathComponent("pre-commit"), text) }
    private func assertScanned(_ r: HookRig, at: URL? = nil, _ times: Int = 1, _ what: String = "", line: UInt = #line) throws {
        r.clearLog()
        XCTAssertEqual(try r.commit(at: at, env: tab).status, 0, what, line: line)
        XCTAssertEqual(r.logged("gitleaks"), times, "\(what): \(r.log)", line: line)
    }
    private func move(_ a: URL, _ b: URL) throws { try FileManager.default.moveItem(at: a, to: b) }

    /// Its own scan is in `.git/hooks`, and Flight Deck dispatches to it.
    private func own() throws -> HookRig {
        let r = try rig()
        try hook(r.gitHooks, HookRig.scan, r)
        _ = try r.hooks().apply(try r.hooks().cutover().plan, backup: r.backup)
        try assertScanned(r)
        XCTAssertTrue(try r.hooks().cutover().isDone)
        return r
    }
    /// The scan is in a folder that a global core.hooksPath names.
    private func sharing() throws -> (HookRig, URL) {
        let r = try rig(), shared = r.root.appendingPathComponent("shared")
        try hook(shared, HookRig.scan, r)
        try r.git("config", "--global", "core.hooksPath", shared.path)
        _ = try r.hooks().apply(try r.hooks().cutover().plan, backup: r.backup)
        try assertScanned(r)
        XCTAssertTrue(try r.hooks().cutover().isDone)
        return (r, shared)
    }

    /// A start changes nothing, the scan still runs, and the user is told so.
    private func assertLeft(_ r: HookRig, _ what: String, by hooks: RepoHooks? = nil, kind: HookWarning.Kind = .otherFolder, says: [String] = [],
                            then putBack: () throws -> Void = {}, line: UInt = #line) throws {
        let before = r.tree(r.repo.appendingPathComponent(".git")), hooks = hooks ?? r.hooks()
        let plan = try hooks.cutover()
        XCTAssertTrue(plan.plan.changesNothing, "\(what): \(plan.plan.lines)", line: line)
        XCTAssertEqual(plan.warnings(whenApplied: false).map(\.kind), [kind], what, line: line)
        XCTAssertEqual(plan.warnings(whenApplied: true).map(\.kind), [kind], what, line: line)
        let said = plan.warnings(whenApplied: false).first?.sentence ?? ""
        for words in says { XCTAssertTrue(said.contains(words), "\(what): \(said)", line: line) }
        XCTAssertFalse(said.contains("scan there is off"), "\(what): \(said)", line: line)
        if !plan.plan.changesNothing { _ = try? hooks.apply(plan.plan, backup: r.backup) }
        XCTAssertEqual(r.tree(r.repo.appendingPathComponent(".git")), before, what, line: line)
        try putBack()
        try assertScanned(r, what, line: line)
    }
    private func assertScanned(_ r: HookRig, _ what: String, line: UInt) throws { try assertScanned(r, at: nil, 1, what, line: line) }
    private func still(_ now: String, _ named: String) -> String { "Git's hooks folder is now \(now). Flight Deck still runs the hooks in \(named)." }
    private let toSwitch = "To switch, turn Flight Control off in my repo, then on again."

    // MARK: A start that misreads git's config

    func testAGlobalConfigThatIsMissingForAMoment() throws {
        let (r, shared) = try sharing()
        try move(config(r), away(r))
        try assertLeft(r, "no ~/.gitconfig", says: [still(r.gitHooks.path, shared.path), toSwitch]) { try move(away(r), config(r)) }
        XCTAssertEqual(try r.hooks().cutover().warnings(whenApplied: false), [])
    }

    func testAnIncludedFileThatIsMissing() throws {
        let (r, shared) = try sharing(), file = r.root.appendingPathComponent("hooks.inc")
        try r.git("config", "--global", "--unset", "core.hooksPath")
        try "[core]\n\thooksPath = \(quoted(shared.path))\n".write(to: file, atomically: true, encoding: .utf8)
        try r.git("config", "--global", "include.path", file.path)
        XCTAssertFalse(try r.hooks().cutover().isNeeded)
        try move(file, away(r))
        try assertLeft(r, "an included file", says: [still(r.gitHooks.path, shared.path)]) { try move(away(r), file) }
    }

    func testAnEnvironmentThatDoesNotSeeTheConfig() throws {
        let (r, shared) = try sharing()
        let blind = RepoHooks(project: r.repo, environment: r.env.merging(["GIT_CONFIG_GLOBAL": "/dev/null"]) { $1 }, drain: 1)
        try assertLeft(r, "the app's environment", by: blind, says: [still(r.gitHooks.path, shared.path)])
    }

    func testAConditionalIncludeOnAnotherBranch() throws {
        let (r, shared) = try sharing(), file = r.root.appendingPathComponent("hooks.inc")
        try r.git("config", "--global", "--unset", "core.hooksPath")
        try "[core]\n\thooksPath = \(quoted(shared.path))\n".write(to: file, atomically: true, encoding: .utf8)
        try r.git("config", "--global", "includeIf.onbranch:main.path", file.path)
        try r.git("checkout", "-q", "-b", "other")
        try assertLeft(r, "another branch", says: [still(r.gitHooks.path, shared.path)]) { try r.git("checkout", "-q", "main") }
    }

    // MARK: A config that the user changed

    func testAGlobalPathSetOverTheRepositorysOwnHook() throws {
        let r = try own(), shared = r.root.appendingPathComponent("shared")
        try hook(shared, HookRig.log("other"), r)
        try r.git("config", "--global", "core.hooksPath", shared.path)
        try assertLeft(r, "set", says: [still(shared.path, r.gitHooks.path), toSwitch])
        // The user asks for it.
        _ = try r.hooks().apply(try r.hooks().cutover(askedFor: true).plan, backup: r.backup)
        r.clearLog()
        XCTAssertEqual(try r.commit(env: tab).status, 0)
        XCTAssertEqual(r.log.last, "other")
        XCTAssertEqual(r.logged("gitleaks"), 0)
        XCTAssertEqual(try r.hooks().cutover().warnings(whenApplied: false), [])
    }

    func testAGlobalPathToAnEmptyFolder() throws {
        let r = try own(), empty = r.root.appendingPathComponent("empty")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        try r.git("config", "--global", "core.hooksPath", empty.path)
        try assertLeft(r, "empty", says: [still(empty.path, r.gitHooks.path), toSwitch])
    }

    func testAGlobalPathThatIsUnset() throws {
        let (r, shared) = try sharing()
        try r.git("config", "--global", "--unset", "core.hooksPath")
        try assertLeft(r, "unset", says: [still(r.gitHooks.path, shared.path), toSwitch])
    }

    func testAnEditOfOnlyTheFolderLine() throws {
        let r = try rig(), mine = r.root.appendingPathComponent("mine")
        try hook(r.gitHooks, HookRig.log("old"), r)
        _ = try r.hooks().apply(try r.hooks().cutover().plan, backup: r.backup)
        try hook(mine, HookRig.scan, r)
        try r.script(r.dispatcher.appendingPathComponent("pre-commit"), String(decoding: HookScripts.dispatcher("pre-commit", original: mine.path), as: UTF8.self))
        try assertLeft(r, "edited", says: [still(r.gitHooks.path, mine.path), toSwitch])
    }

    /// Ours still runs the scan, so nothing is off.
    func testAGlobalPathToNothingIsNoFalseAlarm() throws {
        for path in ["/dev/null", "missing"] {
            let r = try own(), full = path.hasPrefix("/") ? path : r.root.appendingPathComponent(path).path
            try r.git("config", "--global", "core.hooksPath", full)
            try assertLeft(r, path, says: [still(full, r.gitHooks.path), "\(full) is not a hooks folder, so there is nothing to switch to."])
            XCTAssertFalse(try r.hooks().cutover().lines.contains { $0.contains("NOT") }, path)
            XCTAssertTrue(try r.hooks().cutover().lines.contains { $0.contains("secret scan") }, path)
        }
    }

    // MARK: Gone, for sure

    func testAFolderThatMayOnlyBeOutOfReachIsNotGone() throws {
        let r = try own(), locked = r.root.appendingPathComponent("locked"), mount = r.root.appendingPathComponent("mount")
        try hook(locked.appendingPathComponent("in/hooks"), HookRig.scan, r)
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        let link = r.root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: r.root.path + "/not/there")
        chmod(locked.appendingPathComponent("in").path, 0)
        defer { chmod(locked.appendingPathComponent("in").path, 0o755) }
        for path in ["/Volumes/fd no such volume/hooks", "/fd-no-such-folder/hooks", locked.path + "/in/hooks", mount.path + "/hooks", link.path, link.path + "/hooks"] {
            try r.script(r.dispatcher.appendingPathComponent("pre-commit"), String(decoding: HookScripts.dispatcher("pre-commit", original: path), as: UTF8.self))
            let plan = try r.hooks().cutover()
            XCTAssertTrue(plan.plan.changesNothing, "\(path): \(plan.plan.lines)")
            XCTAssertEqual(plan.warnings(whenApplied: true).map(\.sentence),
                           ["Flight Deck cannot tell whether my repo's own hooks run. Its scripts name \(path), which cannot be read now."], path)
            XCTAssertFalse(plan.lines.contains { $0.contains("secret scan") }, path)
        }
    }

    func testTheSafeguardCoversAStart() throws {
        let r = try own(), empty = r.root.appendingPathComponent("empty")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        try r.git("config", "--global", "core.hooksPath", empty.path)
        let facts = try r.hooks().facts(), switching = HookPlan.make(facts, mode: .cutover)
        XCTAssertEqual(CutoverPlan(project: r.repo, facts: facts, plan: switching).plan.refusal?.localizedDescription,
                       "It would stop a hook that runs now (pre-commit: secret scan (gitleaks), \(r.gitHooks.path)/pre-commit).")
        XCTAssertNil(CutoverPlan(project: r.repo, facts: facts, plan: switching, askedFor: true).plan.refusal)
    }

    // MARK: A hooks folder for some checkouts only

    /// A repository that would be dispatched, with a worktree.
    private func conditional(inPlace: Bool = false) throws -> (HookRig, worktree: URL, shared: URL) {
        let r = try rig(), tree = r.root.appendingPathComponent("tree"), shared = r.root.appendingPathComponent("shared")
        try r.git("worktree", "add", "-q", "-b", "side", tree.path)
        try hook(shared, HookRig.scan, r)
        if !inPlace { try hook(r.gitHooks, HookRig.log("mine"), r) }
        return (r, tree, shared)
    }
    private func set(_ file: URL, _ shared: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "[core]\n\thooksPath = \(quoted(shared.path))\n".write(to: file, atomically: true, encoding: .utf8)
    }
    private func include(_ path: String, in file: URL, when: String) throws {
        let old = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (old + "[includeIf \"\(when)\"]\n\tpath = \(quoted(path))\n").write(to: file, atomically: true, encoding: .utf8)
    }
    private func refusal(_ file: String) -> String {
        "\(file) sets core.hooksPath in some checkouts only (includeIf). Flight Deck's would replace it there, and those hooks would stop. Take it out of that file, then try again."
    }

    func testAWorktreeWhoseHooksComeFromAConditionalIncludeKeepsItsScan() throws {
        let (r, tree, shared) = try conditional(), file = r.root.appendingPathComponent("home/side.inc")
        try set(file, shared)
        try include("~/side.inc", in: config(r), when: "gitdir:**/worktrees/tree")
        try assertScanned(r, at: tree)
        let before = r.tree(r.repo.appendingPathComponent(".git/hooks"))
        // Met in the one, and not in the other.
        for project in [r.repo, tree] {
            for askedFor in [false, true] {
                let plan = try r.hooks(at: project).cutover(askedFor: askedFor)
                XCTAssertEqual(plan.plan.refusal?.localizedDescription, refusal(file.path), project.lastPathComponent)
                XCTAssertEqual(plan.lines.first, "Will NOT be changed: " + refusal(file.path))
                XCTAssertThrowsError(try r.hooks(at: project).apply(plan.plan, backup: r.backup))
            }
        }
        XCTAssertFalse(r.exists(r.dispatcher))
        XCTAssertEqual(r.tree(r.repo.appendingPathComponent(".git/hooks")), before)
        try assertScanned(r, at: tree)
    }

    /// Every file that git reads, and every way that one names another.
    func testEveryConditionalIncludeIsFollowed() throws {
        let when = "gitdir:/nowhere/"
        typealias Case = (String, (HookRig, URL) throws -> (file: URL, env: [String: String?]))
        let cases: [Case] = [
            ("global", { r, s in let f = r.root.appendingPathComponent("a.inc"); try self.set(f, s); try self.include(f.path, in: self.config(r), when: when); return (f, [:]) }),
            ("relative", { r, s in let f = r.root.appendingPathComponent("d/a.inc"); try self.set(f, s); try self.include("d/a.inc", in: self.config(r), when: when); return (f, [:]) }),
            ("branch", { r, s in let f = r.root.appendingPathComponent("a.inc"); try self.set(f, s); try self.include(f.path, in: self.config(r), when: "onbranch:x/**"); return (f, [:]) }),
            ("remote", { r, s in let f = r.root.appendingPathComponent("a.inc"); try self.set(f, s); try self.include(f.path, in: self.config(r), when: "hasconfig:remote.*.url:https://x/**"); return (f, [:]) }),
            ("nested", { r, s in
                let f = r.root.appendingPathComponent("d/e/c.inc"), b = r.root.appendingPathComponent("d/b.inc")
                try self.set(f, s)
                try "[include]\n\tpath = e/c.inc\n".write(to: b, atomically: true, encoding: .utf8)
                try self.include(b.path, in: self.config(r), when: when)
                return (f, [:]) }),
            ("nested conditions", { r, s in
                let f = r.root.appendingPathComponent("c.inc"), b = r.root.appendingPathComponent("b.inc")
                try self.set(f, s)
                try self.include("c.inc", in: b, when: "onbranch:never")
                try self.include(b.path, in: self.config(r), when: when)
                return (f, [:]) }),
            ("inside a plain include", { r, s in
                let f = r.root.appendingPathComponent("c.inc"), b = r.root.appendingPathComponent("b.inc")
                try self.set(f, s)
                try self.include("c.inc", in: b, when: when)
                try r.git("config", "--global", "include.path", b.path)
                return (f, [:]) }),
            ("local", { r, s in let f = r.repo.appendingPathComponent(".git/a.inc"); try self.set(f, s); try self.include("a.inc", in: r.repo.appendingPathComponent(".git/config"), when: when); return (f, [:]) }),
            ("worktree", { r, s in
                let f = r.root.appendingPathComponent("a.inc")
                try self.set(f, s)
                try r.git("config", "extensions.worktreeConfig", "true")
                try self.include(f.path, in: r.repo.appendingPathComponent(".git/config.worktree"), when: when)
                return (f, [:]) }),
            ("system", { r, s in
                let f = r.root.appendingPathComponent("a.inc"), system = r.root.appendingPathComponent("system")
                try self.set(f, s)
                try self.include(f.path, in: system, when: when)
                return (f, ["GIT_CONFIG_SYSTEM": system.path, "GIT_CONFIG_NOSYSTEM": nil]) }),
            ("XDG", { r, s in
                let f = r.root.appendingPathComponent("home/xdg/git/a.inc")
                try self.set(f, s)
                try self.include("a.inc", in: r.root.appendingPathComponent("home/xdg/git/config"), when: when)
                return (f, ["GIT_CONFIG_GLOBAL": nil, "XDG_CONFIG_HOME": r.root.path + "/home/xdg"]) }),
        ]
        for (what, make) in cases {
            let (r, _, shared) = try conditional(), (file, change) = try make(r, shared)
            var env = r.env
            for (key, value) in change { env[key] = value }
            let plan = try RepoHooks(project: r.repo, environment: env, drain: 1).cutover()
            let why = plan.plan.refusal?.localizedDescription ?? "not refused"
            XCTAssertTrue(why.hasSuffix(String(refusal(file.lastPathComponent).dropFirst(file.lastPathComponent.count))) && why.contains(file.lastPathComponent), "\(what): \(why)")
        }
    }

    func testAnIncludeThatCannotBeReadForCertainIsRefused() throws {
        let when = "gitdir:/nowhere/"
        for what in ["no permission", "a folder", "not a config", "a volume", "a loop", "no such user"] {
            let (r, _, _) = try conditional(), file = r.root.appendingPathComponent("a.inc")
            var path = file.path
            switch what {
            case "no permission": try "[core]\n".write(to: file, atomically: true, encoding: .utf8); chmod(file.path, 0)
            case "a folder": try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
            case "not a config": try "[core\n".write(to: file, atomically: true, encoding: .utf8)
            case "a volume": path = "/Volumes/fd no such volume/a.inc"
            case "a loop": try "[include]\n\tpath = a.inc\n".write(to: file, atomically: true, encoding: .utf8)
            default: path = "~fd-no-such-user/a.inc"
            }
            try include(path, in: config(r), when: when)
            let plan = try r.hooks().cutover()
            if what == "a loop" { XCTAssertNil(plan.plan.refusal, "each file is read once, and none sets it"); continue }
            let why = plan.plan.refusal?.localizedDescription ?? "not refused"
            XCTAssertTrue(why.contains("cannot be sure") && why.contains("includeIf"), "\(what): \(why)")
            XCTAssertThrowsError(try r.hooks().apply(plan.plan, backup: r.backup))
        }
    }

    func testAConditionalIncludeThatSetsNoHooksPathIsNoReason() throws {
        let (r, _, _) = try conditional(), file = r.root.appendingPathComponent("a.inc")
        try "[user]\n\temail = other@example.com\n".write(to: file, atomically: true, encoding: .utf8)
        try include(file.path, in: config(r), when: "gitdir:**/worktrees/tree")
        try include(r.root.path + "/gone.inc", in: config(r), when: "gitdir:/nowhere/")
        let plan = try r.hooks().cutover()
        XCTAssertNil(plan.plan.refusal)
        _ = try r.hooks().apply(plan.plan, backup: r.backup)
        XCTAssertTrue(try r.hooks().cutover().isDone)
    }

    /// Flight Deck sets no core.hooksPath there.
    func testARepositoryInPlaceIsNotRefused() throws {
        let (r, tree, shared) = try conditional(inPlace: true), file = r.root.appendingPathComponent("side.inc")
        try set(file, shared)
        try include(file.path, in: config(r), when: "gitdir:**/worktrees/tree")
        let plan = try r.hooks().cutover()
        XCTAssertNil(plan.plan.refusal)
        _ = try r.hooks().apply(plan.plan, backup: r.backup)
        XCTAssertFalse(r.exists(r.dispatcher))
        XCTAssertTrue(r.hooks().status().guardInstalled)
        try assertScanned(r, at: tree)
    }

    /// It came after Flight Deck, whose core.hooksPath replaces it: nothing is changed, but it is said.
    func testAConditionalIncludeThatIsAddedLaterIsWarnedOf() throws {
        let r = try own(), file = r.root.appendingPathComponent("side.inc")
        try set(file, r.root.appendingPathComponent("shared"))
        try include(file.path, in: config(r), when: "gitdir:**/worktrees/tree")
        let plan = try r.hooks().cutover()
        XCTAssertTrue(plan.plan.changesNothing)
        XCTAssertEqual(plan.warnings(whenApplied: false).map(\.sentence),
                       ["\(file.path) sets core.hooksPath in some checkouts only (includeIf), and Flight Deck's replaces it there. To use those hooks, remove Flight Control from my repo."])
    }

    // MARK: Gone together, and back together

    /// The hooks and the config that names them are in `folder`, as on a disk that is away for a moment.
    private func assertComesBack(_ r: HookRig, _ folder: URL, hooks: URL, _ what: String, hide: () throws -> Void, show: () throws -> Void) throws {
        let file = folder.appendingPathComponent("hooks.inc")
        try hook(hooks, HookRig.scan, r)
        try set(file, hooks)
        try r.git("config", "--global", "include.path", file.path)
        _ = try r.hooks().apply(try r.hooks().cutover().plan, backup: r.backup)
        try assertScanned(r)
        try hide()
        let plan = try r.hooks().cutover()
        XCTAssertTrue(plan.plan.changesNothing, "\(what): \(plan.plan.lines)")
        XCTAssertEqual(plan.warnings(whenApplied: true).map(\.kind), [.otherFolder], what)
        if !plan.plan.changesNothing { _ = try? r.hooks().apply(plan.plan, backup: r.backup) }
        try show()
        try assertScanned(r, at: nil, 1, what)
        XCTAssertEqual(try r.hooks().cutover().warnings(whenApplied: false), [], what)
    }

    func testAMountThatGoesFromBesideOthersAndComesBack() throws {
        for name in ["hooks", ".git/hooks"] {
            let r = try rig(), mounts = r.root.appendingPathComponent("mounts"), disk = mounts.appendingPathComponent("disk")
            try FileManager.default.createDirectory(at: mounts.appendingPathComponent("other disk"), withIntermediateDirectories: true)
            try assertComesBack(r, disk, hooks: disk.appendingPathComponent(name), name) { try move(disk, away(r)) } show: { try move(away(r), disk) }
        }
    }

    func testALinkThatGoesAndComesBack() throws {
        let r = try rig(), real = r.root.appendingPathComponent("real"), link = r.root.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        func make() throws { try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real) }
        try make()
        try assertComesBack(r, link, hooks: link.appendingPathComponent("hooks"), "link") { try FileManager.default.removeItem(at: link) } show: { try make() }
    }

    /// Its scripts name its own `.git/hooks` where it was, so there is no doubt: once, and again.
    func testARepositoryThatMovesTwiceIsMendedTwice() throws {
        let r = try own()
        var at = r.repo
        for n in 1...2 {
            let to = r.root.appendingPathComponent("place \(n)")
            try move(at, to)
            at = to
            let hooks = r.hooks(at: at)
            XCTAssertTrue(try hooks.cutover().isNeeded, "\(n)")
            _ = try hooks.apply(try hooks.cutover().plan, backup: r.backup)
            try assertScanned(r, at: at, 1, "\(n)")
            XCTAssertTrue(try hooks.cutover().isDone, "\(n)")
        }
    }

    // MARK: What only the user's shell sees

    /// A repository with a hook of its own, and a global hooks path that the app does not see.
    private func unseen() throws -> (HookRig, user: [String: String], shared: URL) {
        let r = try rig(), shared = r.root.appendingPathComponent("shared"), file = r.root.appendingPathComponent("user config")
        try hook(r.gitHooks, HookRig.log("mine"), r)
        try hook(shared, HookRig.scan, r)
        try FileManager.default.copyItem(at: config(r), to: file)
        let user = ["GIT_CONFIG_GLOBAL": file.path]
        XCTAssertEqual(try r.run("/usr/bin/git", ["config", "--global", "core.hooksPath", shared.path], env: user).status, 0)
        return (r, user, shared)
    }
    private func assertScannedByUser(_ r: HookRig, _ user: [String: String], line: UInt = #line) throws {
        r.clearLog()
        XCTAssertEqual(try r.commit(env: user).status, 0, line: line)
        XCTAssertEqual(r.logged("gitleaks"), 1, "\(r.log)", line: line)
    }
    private func assertRefused(_ r: HookRig, _ user: [String: String], _ why: String, line: UInt = #line) throws {
        try assertScannedByUser(r, user, line: line)
        for askedFor in [false, true] {
            let plan = try r.hooks().cutover(askedFor: askedFor)
            XCTAssertEqual(plan.plan.refusal?.localizedDescription, why, line: line)
            XCTAssertEqual(plan.lines.first, "Will NOT be changed: " + why, line: line)
            if plan.plan.refusal == nil { _ = try? r.hooks().apply(plan.plan, backup: r.backup) }
        }
        XCTAssertFalse(r.exists(r.dispatcher), line: line)
        try assertScannedByUser(r, user, line: line)
    }

    func testAHooksPathThatOnlyTheShellSeesIsRefused() throws {
        let (r, user, shared) = try unseen(), path = shared.path
        r.asking = { _ in [path] }
        try assertRefused(r, user, "In your shell, git's core.hooksPath is \(path). Flight Deck sees that it is not set. Its own would replace yours, and those hooks would stop. Set it in this repository, or where Flight Deck sees it too (~/.gitconfig), then try again.")
    }

    func testAShellThatDoesNotAnswerIsRefused() throws {
        let (r, user, _) = try unseen()
        r.asking = { _ in nil }
        try assertRefused(r, user, "Flight Deck could not ask your shell which hooks git runs here, so it does not change them. Try again.")
    }

    func testAShellThatSeesTheSameIsFine() throws {
        let (r, _, shared) = try unseen(), seen = LockedList()
        r.asking = { seen.add($0.path); return [] }
        _ = try r.hooks().apply(try r.hooks().cutover().plan, backup: r.backup)
        XCTAssertTrue(try r.hooks().cutover().isDone)
        XCTAssertEqual(seen.all, [r.repo.path], "it was asked once, of the checkout")
        // The same path in both.
        let s = try rig()
        try s.git("config", "--global", "core.hooksPath", shared.path)
        let path = shared.path
        s.asking = { _ in [path] }
        XCTAssertNil(try s.hooks().cutover().plan.refusal)
        s.asking = { _ in [] }
        XCTAssertEqual(try s.hooks().cutover().plan.refusal?.localizedDescription, "In your shell, git's core.hooksPath is not set. Flight Deck sees that it is \(path). Its own would replace yours, and those hooks would stop. Set it in this repository, or where Flight Deck sees it too (~/.gitconfig), then try again.")
    }

    func testTheShellIsNotAskedWhereItDoesNotMatter() throws {
        for shape in HookRig.Shape.allCases {
            let r = try rig()
            try r.make(shape)
            r.asking = { _ in XCTFail("\(shape)"); return nil }
            for _ in 1...2 {
                for askedFor in [true, false] { _ = try r.hooks().apply(try r.hooks().cutover(knownRunners: r.runners, askedFor: askedFor).plan, backup: r.backup) }
            }
            XCTAssertTrue(r.hooks().status().guardInstalled, shape.rawValue)
        }
        // An ordinary start, and one that looks only.
        let r = try own()
        r.asking = { _ in XCTFail("an ordinary start"); return nil }
        XCTAssertTrue(try r.hooks().cutover().isDone)
        XCTAssertNil(try r.hooks().cutover(askedFor: true).plan.refusal)
        let (s, _, _) = try unseen()
        s.asking = { _ in XCTFail("a look"); return nil }
        XCTAssertTrue(try s.hooks().cutover(asks: false).isNeeded)
    }

    private final class LockedList: @unchecked Sendable {
        private let lock = NSLock()
        private var paths: [String] = []
        func add(_ path: String) { lock.withLock { paths.append(path) } }
        var all: [String] { lock.withLock { paths } }
    }

    /// The shells themselves, with none of the user's own files.
    func testEachLoginShellAnswersThroughTheNoise() throws {
        let (r, user, shared) = try unseen(), home = r.root.appendingPathComponent("shell home"), file = user["GIT_CONFIG_GLOBAL"]!
        func q(_ s: String) -> String { HookScripts.quoted(s) }
        // It says things that look like an answer, first and last, and prints the environment.
        let noise = "echo hello; echo /evil/hooks; /usr/bin/env; echo core.hooksPath"
        try r.script(home.appendingPathComponent(".zprofile"), "\(noise)\nexport GIT_CONFIG_GLOBAL=\(q(file))\n")
        try r.script(home.appendingPathComponent(".zlogout"), "echo /evil/hooks\n")
        try r.script(home.appendingPathComponent(".bash_profile"), "\(noise)\nexport GIT_CONFIG_GLOBAL=\(q(file))\ntrap 'echo /evil/hooks' EXIT\n")
        try r.script(home.appendingPathComponent(".config/fish/config.fish"), "\(noise)\nset -gx GIT_CONFIG_GLOBAL \(q(file))\n")
        var env = r.env
        env["HOME"] = home.path
        env["GIT_CONFIG_GLOBAL"] = nil
        let shells = ["/bin/zsh", "/bin/bash", "/opt/homebrew/bin/fish", "/usr/local/bin/fish"].filter { FileManager.default.isExecutableFile(atPath: $0) }
        XCTAssertTrue(shells.contains("/bin/zsh") && shells.contains("/bin/bash"))
        for shell in shells {
            XCTAssertEqual(HooksPathQuestion.loginShell(shell, environment: env, at: r.repo, seconds: 20), [shared.path], shell)
            XCTAssertNil(HooksPathQuestion.loginShell(shell, environment: env, at: r.root.appendingPathComponent("none"), seconds: 20), "\(shell): no repository")
        }
        _ = try r.run("/usr/bin/git", ["config", "--global", "--unset", "core.hooksPath"], env: user)
        for shell in shells { XCTAssertEqual(HooksPathQuestion.loginShell(shell, environment: env, at: r.repo, seconds: 20), [], shell) }
    }

    func testALoginShellThatHangsOrFailsIsNoAnswer() throws {
        let r = try rig(), home = r.root.appendingPathComponent("shell home")
        var env = r.env
        env["HOME"] = home.path
        func ask(_ profile: String, _ shell: String = "/bin/bash", seconds: Double = 20) throws -> [String]? {
            try r.script(home.appendingPathComponent(".bash_profile"), profile)
            return HooksPathQuestion.loginShell(shell, environment: env, at: r.repo, seconds: seconds)
        }
        XCTAssertEqual(try ask(""), [])
        let began = Date()
        XCTAssertNil(try ask("sleep 60\n", seconds: 1))
        // Something that it left running holds its output open.
        XCTAssertEqual(try ask("sleep 60 &\n"), [])
        XCTAssertLessThan(Date().timeIntervalSince(began), 20)
        XCTAssertNil(try ask("exit 0\n"))
        XCTAssertNil(try ask("git() { echo /evil; }; exec /usr/bin/false\n"))
        XCTAssertNil(try ask("", "/no/such/shell"))
    }
}
