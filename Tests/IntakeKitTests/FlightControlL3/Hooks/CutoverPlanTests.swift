import XCTest
@testable import IntakeKit

/// What the dry run says will happen, against what then does.
final class CutoverPlanTests: XCTestCase {
    private var made: [HookRig] = []
    override func tearDown() { made.forEach { $0.cleanUp() }; made = [] }
    private func rig(_ shape: HookRig.Shape? = nil, known: Bool = true) throws -> HookRig {
        let r = try HookRig()
        made.append(r)
        if let shape { try r.make(shape, known: known) }
        return r
    }
    private func cutover(_ r: HookRig) throws -> CutoverPlan { try r.hooks().cutover(knownRunners: r.runners) }
    private let tab = ["FLIGHT_DECK_SESSION_ID": "x"]

    func testProjectANamesTheSecretScanThatKeepsRunning() throws {
        let r = try rig(.a), plan = try cutover(r)
        XCTAssertEqual(Array(plan.lines.prefix { $0 != "What changes, in this order:" }), [
            "Keeps running:",
            "  pre-commit: secret scan (gitleaks), .githooks/pre-commit",
            "Will start to run:",
            "  pre-commit: the commit guard, .git/flight-deck-hooks/hooks.d/pre-commit/50-flight-deck-guard",
            "Will stop running:",
            "  pre-commit: Agent Mail's check, .githooks/hooks.d/pre-commit/50-agent-mail.py",
            "  pre-push: Agent Mail's check, .githooks/hooks.d/pre-push/50-agent-mail.py",
        ])
        XCTAssertTrue(plan.lines.contains("  restore .githooks/pre-commit from git: Agent Mail's runner replaced it"), "\(plan.lines)")
        XCTAssertTrue(plan.lines.contains("  set core.hooksPath to \(r.dispatcher.path): a script there runs the project's own hook of that name, if it has one"))
        XCTAssertFalse(plan.isDone)
    }

    func testProjectCNamesEveryHookItKeeps() throws {
        let r = try rig(.c), dir = ".git/hooks"
        XCTAssertEqual(Array(try cutover(r).lines.drop { $0 != "Keeps running:" }.prefix { $0 != "Will start to run:" }), [
            "Keeps running:",
            "  pre-commit: task sync, \(dir)/hooks.d/pre-commit/60-beads-sync.sh",
            "  commit-msg: \(dir)/commit-msg",
            "  post-commit: \(dir)/post-commit",
            "  pre-push: Git LFS, \(dir)/pre-push",
        ])
    }

    /// Nothing that will be done goes unsaid.
    func testEveryLineOfThePlanIsSaid() throws {
        for shape in HookRig.Shape.allCases {
            let r = try rig(shape), plan = try cutover(r)
            let steps = plan.plan.lines.map { $0.hasPrefix("set ") ? $0 : $0.replacingOccurrences(of: r.repo.path + "/", with: "") }
            XCTAssertEqual(steps.filter { step in plan.lines.contains { $0.hasPrefix("  " + step) } }, steps, "\(shape): \(plan.lines)")
            XCTAssertEqual(plan.plan.lines, try r.plan(.cutover).lines, shape.rawValue)
        }
    }

    /// What it says keeps running is what a commit then runs.
    func testWhatItSaysKeepsRunningRuns() throws {
        for shape in HookRig.Shape.allCases {
            let r = try rig(shape), plan = try cutover(r)
            XCTAssertTrue(plan.after.contains { $0.isGuard }, shape.rawValue)
            XCTAssertFalse(plan.after.contains { $0.isRetired }, shape.rawValue)
            _ = try r.hooks().apply(plan.plan, backup: r.backup)
            let then = try cutover(r)
            XCTAssertTrue(then.isDone, "\(shape): \(then.lines)")
            XCTAssertEqual(then.now, plan.after, shape.rawValue)
            XCTAssertEqual(then.lines.first, "Nothing to change.")
            r.clearLog()
            XCTAssertEqual(try r.commit(env: tab).status, 0, shape.rawValue)
            let ran = r.log.map { String($0.prefix { $0 != " " }) }
            XCTAssertEqual(ran.contains("gitleaks"), plan.after.contains { $0.line.contains("secret scan") }, shape.rawValue)
            XCTAssertEqual(ran.contains("br"), plan.after.contains { $0.line.contains("task sync") }, shape.rawValue)
            XCTAssertEqual(ran.contains("commit-msg"), plan.after.contains { $0.hook == "commit-msg" }, shape.rawValue)
            XCTAssertTrue(ran.contains("flightdeck"), shape.rawValue)
        }
    }

    /// The planner must never do this. If it did, nothing would be changed.
    func testAPlanThatWouldStopAHookIsRefused() throws {
        let r = try rig(.a), facts = try r.hooks().facts()
        var bad = HookPlan.make(facts, mode: .cutover, knownRunners: r.runners)
        bad.steps.removeAll { if case .restoreTracked = $0 { true } else { false } }
        bad.steps.append(.delete(r.treeHooks.appendingPathComponent("pre-commit"), why: "a mistake"))
        let plan = CutoverPlan(project: r.repo, facts: facts, plan: bad), before = r.tree(r.repo)
        XCTAssertEqual(plan.lines.first, "Will NOT be changed: It would stop a hook that runs now (pre-commit: secret scan (gitleaks), \(r.treeHooks.path)/pre-commit.orig).")
        XCTAssertTrue(plan.lines.contains { $0.hasPrefix("  pre-commit: secret scan (gitleaks)") }, "it keeps running")
        XCTAssertThrowsError(try r.hooks().apply(plan.plan, backup: r.backup))
        XCTAssertEqual(r.tree(r.repo), before)
        XCTAssertFalse(plan.isDone)
    }

    /// Left as it is, so it is not done: `changesNothing` alone would say it was.
    func testAnUnknownRunnerIsNotDone() throws {
        let r = try rig(.b, known: false)
        _ = try r.hooks().apply(try cutover(r).plan, backup: r.backup)
        let plan = try cutover(r)
        XCTAssertTrue(plan.plan.changesNothing)
        XCTAssertFalse(plan.isDone)
        XCTAssertTrue(plan.lines.contains { $0.contains("pre-commit: Agent Mail's runner, in a version Flight Deck does not know") }, "\(plan.lines)")
    }

    func testARefusalSaysWhyAndWhatKeepsRunning() throws {
        let r = try rig(.b)
        try r.git("config", "--add", "core.hooksPath", r.gitHooks.path)
        try r.git("config", "--add", "core.hooksPath", r.gitHooks.path)
        let plan = try cutover(r)
        XCTAssertEqual(plan.lines.first, "Will NOT be changed: core.hooksPath has several values in this repository's git config. Leave one, then try again.")
        XCTAssertTrue(plan.lines.contains("  pre-commit: task sync, .git/hooks/hooks.d/pre-commit/60-beads-sync.sh"), "\(plan.lines)")
        XCTAssertFalse(plan.lines.contains("Will stop running:"))
        XCTAssertFalse(plan.lines.contains("What changes, in this order:"))
        XCTAssertFalse(plan.isDone)
    }

    func testAHookIsNamedByItsFirstComment() throws {
        let r = try rig()
        try r.script(r.gitHooks.appendingPathComponent("pre-commit"), "#!/bin/sh\n# shellcheck disable=SC1\n#\n# Formats the \u{1b}[31mcode\n# gitleaks is not used\nexit 0\n")
        try r.script(r.gitHooks.appendingPathComponent("commit-msg"), "#!/bin/sh\n# \(String(repeating: "x", count: 70))\n")
        try r.script(r.gitHooks.appendingPathComponent("post-commit"), "#!/bin/sh\n# off\n", mode: 0o644)
        XCTAssertEqual(try cutover(r).now.map(\.line), [
            "pre-commit: \"Formats the [31mcode\", \(r.gitHooks.path)/pre-commit",
            "commit-msg: \"\(String(repeating: "x", count: 59))…\", \(r.gitHooks.path)/commit-msg",
        ])
    }

    func testWhatIsLeftBehindIsListed() throws {
        let r = try rig(.b)
        try r.write("AGENTS.md", "Use mcp_agent_mail to reserve files.\n")
        XCTAssertEqual(Array(try cutover(r).lines.suffix(3)),
                       ["Left alone:", "  .agent-mail.yaml", "  AGENTS.md, which still names Agent Mail"])
        try r.write("AGENTS.md", "Use the mail agents.\n")
        XCTAssertEqual(try cutover(r).leftBehind, ["\(r.repo.path)/.agent-mail.yaml"])
    }

    func testTheDryRunTakesOneRepositoryOnceAndGoesOnAfterAFailure() throws {
        let a = try rig(.a), b = try rig(.b)
        let tree = a.root.appendingPathComponent("tree"), none = a.root.appendingPathComponent("none")
        try a.git("worktree", "add", "-q", "-b", "side", tree.path)
        let runners = a.runners.union(b.runners)
        let lines = CutoverPlan.dryRun([a.repo, tree, none, b.repo], hooks: { a.hooks(at: $0) }, knownRunners: runners)
        XCTAssertEqual(Array(lines.prefix(6)), [
            "Dry run: nothing was changed.",
            "When it starts, Flight Deck will change the git hooks of 2 repositories. 1 it will not change: look for NOT below.",
            "Each file is copied before it is changed. Agent Mail's own program (am) and its data are left alone.",
            "A path that does not start with / is in the project's own folder.", "", a.repo.path])
        let plan = try cutover(a).lines.map { "  " + $0 }
        XCTAssertEqual(Array(lines.dropFirst(6).prefix(plan.count)), plan)
        XCTAssertEqual(Array(lines.dropFirst(6 + plan.count).prefix(7)), [
            "", tree.path, "  In the same repository as \(a.repo.path), which is changed once.",
            "", none.path, "  Will NOT be changed: This folder is not in a git repository.", ""])
        XCTAssertTrue(lines.contains(b.repo.path))
    }

    // MARK: A hook of any name

    private func run(_ hook: String, _ r: HookRig) throws -> Int { r.clearLog(); _ = try r.run("/usr/bin/git", ["hook", "run", hook]); return r.logged(hook) }

    /// git runs a hook of any name that a tool asks for, so any executable in the folder may be one.
    func testEveryExecutableInTheHooksFolderStillRuns() throws {
        let r = try rig(.a), names = ["p4-pre-submit", "nightly", "lint all", "it's-mine", "Pre-Rebase"]
        for name in names { try r.script(r.treeHooks.appendingPathComponent(name), HookRig.log(name.replacingOccurrences(of: "'", with: "'\\''"))) }
        for other in ["helper.sh", "post-merge.off"] { try r.script(r.treeHooks.appendingPathComponent(other), "#!/bin/sh\n") }
        try r.script(r.treeHooks.appendingPathComponent("notes"), "", mode: 0o644)
        for name in names { XCTAssertEqual(try run(name, r), 1, "\(name), before") }
        let plan = try cutover(r)
        XCTAssertNil(plan.plan.refusal)
        _ = try r.hooks().apply(plan.plan, backup: r.backup)
        for name in names { XCTAssertEqual(try run(name, r), 1, name) }
        for name in ["p4-pre-submit", "lint all"] { XCTAssertTrue(plan.lines.contains("  \(name): .githooks/\(name)"), "\(plan.lines)") }
        for other in ["helper.sh", "post-merge.off", "notes"] { XCTAssertFalse(r.exists(r.dispatcher.appendingPathComponent(other)), other) }
        XCTAssertTrue(try cutover(r).isDone)
        XCTAssertFalse(try cutover(r).isNeeded)
        // One that is added later is hidden until Flight Deck looks again.
        try r.script(r.treeHooks.appendingPathComponent("later"), HookRig.log("later"))
        XCTAssertTrue(try cutover(r).isNeeded)
        _ = try r.hooks().apply(try cutover(r).plan, backup: r.backup)
        XCTAssertEqual(try run("later", r), 1)
        XCTAssertFalse(try cutover(r).isNeeded)
    }

    func testTheSafeguardDoesNotUseTheKitsLists() throws {
        let r = try rig(.a)
        try r.script(r.treeHooks.appendingPathComponent("p4-pre-submit"), HookRig.log("p4"))
        let facts = try r.hooks().facts()
        var bad = HookPlan.make(facts, mode: .cutover, knownRunners: r.runners)
        bad.steps.removeAll { if case .write(let url, _, _, _) = $0 { url.lastPathComponent == "p4-pre-submit" } else { false } }
        let refusal = CutoverPlan(project: r.repo, facts: facts, plan: bad).plan.refusal?.localizedDescription ?? ""
        XCTAssertEqual(refusal, "It would stop a hook that runs now (p4-pre-submit: \(r.treeHooks.path)/p4-pre-submit).")
    }

    /// Flight Deck keeps a file of that name in its own folder.
    func testAHookThatCannotBeDispatchedIsRefused() throws {
        let r = try rig(.a)
        try r.script(r.treeHooks.appendingPathComponent("original"), HookRig.log("original"))
        XCTAssertEqual(try cutover(r).lines.first, "Will NOT be changed: It would stop a hook that runs now (original: \(r.treeHooks.path)/original).")
    }

    // MARK: The old tool, back again

    /// As its installer does: what is there becomes `.orig`.
    private func installOldTool(_ r: HookRig, in dir: URL) throws {
        for hook in ["pre-commit", "pre-push"] where r.exists(dir.appendingPathComponent(hook)) {
            try FileManager.default.moveItem(at: dir.appendingPathComponent(hook), to: dir.appendingPathComponent(hook + ".orig"))
        }
        try r.installRunner(dir)
    }

    func testTheOldToolInFlightDecksOwnFolderIsTakenOut() throws {
        let r = try rig(.a)
        try r.apply(.cutover)
        let before = r.tree(r.dispatcher)
        try installOldTool(r, in: r.dispatcher)
        func assertScanned(_ what: String) throws {
            r.clearLog()
            XCTAssertEqual(try r.commit(env: tab).status, 0, what)
            XCTAssertEqual(r.logged("gitleaks"), 1, "\(what): \(r.log)")
            XCTAssertGreaterThan(r.logged("flightdeck"), 0, "\(what): \(r.log)")
        }
        try assertScanned("as it is")
        XCTAssertTrue(r.hooks().status().agentMailInstalled)
        let plan = try cutover(r)
        XCTAssertFalse(plan.isDone)
        XCTAssertTrue(plan.isNeeded)
        XCTAssertEqual(plan.plan.lines, [
            "write \(r.dispatcher.path)/pre-commit: runs the commit guard, then \(r.treeHooks.path)/pre-commit, in place of Agent Mail's runner",
            "write \(r.dispatcher.path)/pre-push: runs \(r.treeHooks.path)/pre-push, in place of Agent Mail's runner",
            "delete \(r.dispatcher.path)/hooks.d/pre-commit/50-agent-mail.py: Agent Mail's check",
            "delete \(r.dispatcher.path)/hooks.d/pre-push/50-agent-mail.py: Agent Mail's check",
            "delete \(r.dispatcher.path)/pre-commit.orig: Flight Deck's own",
            "delete \(r.dispatcher.path)/pre-push.orig: Flight Deck's own",
        ])
        for n in 0...plan.plan.steps.count {
            try r.apply(.cutover, stopAfter: n)
            try assertScanned("after \(n)")
        }
        try r.apply(.cutover)
        XCTAssertEqual(r.tree(r.dispatcher), before)
        XCTAssertTrue(try cutover(r).isDone)
        XCTAssertFalse(r.hooks().status().agentMailInstalled)
    }

    func testACommitInThatRunnerIsStillScanned() throws {
        let r = try rig(.a)
        try r.apply(.cutover)
        try installOldTool(r, in: r.dispatcher)
        r.clearLog()
        let commit = try r.startCommit(env: ["AM_SLEEP": "1"])
        r.waitFor("am-pre-commit")
        try r.apply(.cutover)
        XCTAssertEqual(commit.wait().status, 0)
        XCTAssertEqual(r.logged("gitleaks"), 1)
        XCTAssertTrue(try cutover(r).isDone)
    }

    /// The dispatcher would not run what it runs.
    func testAnOldRunnerThatRunsSomethingElseIsLeft() throws {
        for what in ["script", "orig", "unknown"] {
            let r = try rig(.a)
            try r.apply(.cutover)
            if what == "orig" { try r.script(r.dispatcher.appendingPathComponent("pre-commit"), HookRig.log("mine") + "exec '\(r.treeHooks.path.replacingOccurrences(of: "'", with: "'\\''"))/pre-commit'\n") }
            try installOldTool(r, in: r.dispatcher)
            if what == "unknown" { let hook = r.dispatcher.appendingPathComponent("pre-commit"); try r.script(hook, (r.text(hook) ?? "") + "# a newer one\n") }
            if what == "script" { try r.script(r.dispatcher.appendingPathComponent("hooks.d/pre-commit/70-mine"), HookRig.log("mine")) }
            try r.apply(.cutover)
            r.clearLog()
            XCTAssertEqual(try r.commit(env: tab).status, 0, what)
            XCTAssertEqual(r.logged("gitleaks"), 1, what)
            XCTAssertEqual(r.logged("mine"), what == "unknown" ? 0 : 1, "\(what): \(r.log)")
            XCTAssertFalse(try cutover(r).isDone, what)
            XCTAssertTrue(try cutover(r).lines.contains { $0.hasPrefix("  leave .git/flight-deck-hooks/pre-commit: ") }, what)
            XCTAssertEqual(try cutover(r).warnings(whenApplied: false), [], "\(what): the guard still runs")
        }
    }

    /// The name alone does not make it Agent Mail's.
    func testAScriptNamedLikeTheOldCheckIsKept() throws {
        let r = try rig(.b)
        for hook in ["pre-commit", "pre-push"] { try r.script(r.gitHooks.appendingPathComponent("hooks.d/\(hook)/50-agent-mail.py"), HookRig.log("mine")) }
        let plan = try cutover(r)
        XCTAssertTrue(plan.lines.contains("  pre-commit: .git/hooks/hooks.d/pre-commit/50-agent-mail.py"), "it keeps running: \(plan.lines)")
        XCTAssertTrue(plan.lines.contains("  leave .git/hooks/hooks.d/pre-commit/50-agent-mail.py: it has the name of Agent Mail's check, but is another script"), "\(plan.lines)")
        XCTAssertFalse(plan.lines.contains("Will stop running:"))
        _ = try r.hooks().apply(plan.plan, backup: r.backup)
        XCTAssertEqual(try r.commit(env: tab).status, 0)
        XCTAssertEqual(try r.push().out.status, 0)
        XCTAssertEqual(r.logged("mine"), 2)
        XCTAssertTrue(try cutover(r).isDone)
    }

    // MARK: Warnings

    private func warned(_ r: HookRig, whenApplied: Bool = false) throws -> [String] {
        try cutover(r).warnings(whenApplied: whenApplied).map { $0.text + " " + $0.fix }
    }
    private let unguarded = "Commits in my repo are not guarded: an agent can commit a file that another agent is editing."

    func testAHooksFolderThatIsGone() throws {
        for (path, folder) in [(".gone", ".gone"), ("~/gone", "~/gone"), ("/nowhere/hooks", "/nowhere/hooks")] {
            let r = try rig()
            try r.git("config", "core.hooksPath", path)
            let said = "Git runs no hooks in my repo, so any secret scan there is off. Git looks for hooks in \(folder), which is not there. Put it back, or set core.hooksPath to the right folder."
            XCTAssertEqual(try warned(r), [said], path)
            XCTAssertEqual(try warned(r, whenApplied: true), [said], path)
        }
        // Switched off on purpose.
        let r = try rig()
        try r.git("config", "core.hooksPath", "/dev/null")
        XCTAssertEqual(try warned(r), [])
        XCTAssertEqual(try warned(r, whenApplied: true), [])
    }

    func testTheProjectsOwnHooksFolderIsGone() throws {
        let r = try rig(.a)
        try r.apply(.cutover)
        XCTAssertEqual(try warned(r), [])
        try FileManager.default.moveItem(at: r.treeHooks, to: r.root.appendingPathComponent("away"))
        XCTAssertEqual(try warned(r), ["Git does not run my repo's own hooks, so any secret scan there is off. They were in \(r.treeHooks.path), which is not there. Put it back, or check out a branch that has it."])
        // Nothing that would take the guard out is suggested.
        XCTAssertFalse(try cutover(r).lines.joined().contains("set core.hooksPath"))
    }

    func testARelativeHooksFolderThatTheBranchDoesNotHave() throws {
        let r = try rig()
        try r.script(r.treeHooks.appendingPathComponent("pre-commit"), HookRig.log("mine"))
        try r.git("add", ".githooks")
        try r.git("commit", "-q", "-m", "hooks")
        try r.git("config", "core.hooksPath", ".githooks")
        try r.git("branch", "without", "HEAD~1")
        try r.apply(.cutover)
        XCTAssertEqual(try warned(r), [])
        try r.git("checkout", "-q", "without")
        XCTAssertEqual(try warned(r), ["Git does not run my repo's own hooks, so any secret scan there is off. They were in .githooks, which is not there. Put it back, or check out a branch that has it."])
        try r.git("checkout", "-q", "main")
        XCTAssertEqual(try warned(r), [])
    }

    func testAHooksFolderElsewhereThatIsGone() throws {
        let r = try rig(), shared = r.root.appendingPathComponent("shared")
        try r.script(shared.appendingPathComponent("pre-commit"), HookRig.log("mine"))
        try r.git("config", "core.hooksPath", shared.path)
        try r.apply(.cutover)
        try FileManager.default.removeItem(at: shared)
        XCTAssertEqual(try warned(r), ["Git does not run my repo's own hooks, so any secret scan there is off. They were in \(shared.path), which is not there. Put it back."])
    }

    /// With no hooks of its own there is nothing to lose.
    func testAGitHooksFolderThatWasDeletedIsNoAlarm() throws {
        let r = try rig()
        try r.script(r.gitHooks.appendingPathComponent("pre-commit"), HookRig.log("mine"))
        try r.apply(.cutover)
        XCTAssertTrue(r.exists(r.dispatcher), "it is dispatched")
        try FileManager.default.removeItem(at: r.gitHooks)
        XCTAssertEqual(try warned(r), [])
        XCTAssertEqual(try r.commit(env: tab).status, 0)
        XCTAssertEqual(r.logged("flightdeck"), 1)
    }

    func testCommitsThatAreNotGuarded() throws {
        // Refused.
        let refused = try rig(.b)
        for _ in 1...2 { try refused.git("config", "--add", "core.hooksPath", refused.gitHooks.path) }
        for applied in [false, true] {
            XCTAssertEqual(try warned(refused, whenApplied: applied), [unguarded + " core.hooksPath has several values in this repository's git config. Leave one, then try again."])
        }
        // Not yet done, and then done.
        for shape in HookRig.Shape.allCases {
            let r = try rig(shape)
            XCTAssertEqual(try warned(r), [unguarded + " Turn Flight Control off in my repo, then on again."], shape.rawValue)
            XCTAssertEqual(try warned(r, whenApplied: true), [], shape.rawValue)
            try r.apply(.cutover)
            XCTAssertEqual(try warned(r), [], shape.rawValue)
        }
        // Done, and then undone.
        for lost in ["pre-commit", "hooks.d/pre-commit/50-flight-deck-guard"] {
            let r = try rig(.b)
            try r.apply(.cutover)
            try FileManager.default.removeItem(at: r.gitHooks.appendingPathComponent(lost))
            XCTAssertEqual(try warned(r), [unguarded + " Turn Flight Control off in my repo, then on again."], lost)
        }
        // Another tool's hook is where the guard was.
        let r = try rig(.a)
        try r.apply(.cutover)
        try r.script(r.dispatcher.appendingPathComponent("pre-commit"), HookRig.log("tool"))
        XCTAssertEqual(try warned(r), [unguarded + " Another tool's hook is in the way: \(r.dispatcher.path)/pre-commit. Move it away, then turn Flight Control off and on again."])
    }

    func testAMovedRepositoryIsWarnedOfUnlessItWillBeRepaired() throws {
        let r = try rig(), moved = r.root.appendingPathComponent("my repo 2")
        try r.script(r.treeHooks.appendingPathComponent("pre-commit"), HookRig.log("mine"))
        try r.git("config", "core.hooksPath", ".githooks")
        try r.apply(.cutover)
        try FileManager.default.moveItem(at: r.repo, to: moved)
        let plan = try r.hooks(at: moved).cutover()
        XCTAssertTrue(plan.isNeeded)
        XCTAssertEqual(plan.warnings(whenApplied: true).map(\.fix), ["Flight Deck will repair that."])
        XCTAssertEqual(plan.warnings(whenApplied: true).map(\.kind), [.noHooks])
        XCTAssertEqual(plan.warnings(whenApplied: false).map(\.kind), [.noHooks])
        _ = try r.hooks(at: moved).apply(plan.plan, backup: r.backup)
        XCTAssertEqual(try r.hooks(at: moved).cutover().warnings(whenApplied: false), [])
    }

    func testAHookThatIsNotExecutable() throws {
        let r = try rig()
        try r.script(r.treeHooks.appendingPathComponent("pre-commit"), HookRig.scan, mode: 0o644)
        try r.git("config", "core.hooksPath", ".githooks")
        XCTAssertEqual(try warned(r, whenApplied: true), ["my repo's pre-commit hook, secret scan (gitleaks), is not executable, so git skips it. To turn it on, run: chmod +x \(HookScripts.quoted(r.treeHooks.path + "/pre-commit"))"])
        XCTAssertEqual(try cutover(r).warnings(whenApplied: false).map(\.kind), [.unguarded, .notExecutable])
    }

    // MARK: The dry run, in words

    func testTheDryRunWarnsFirst() throws {
        let r = try rig()
        try r.git("config", "core.hooksPath", ".gone")
        let lines = CutoverPlan.dryRun([r.repo], hooks: { r.hooks(at: $0) })
        XCTAssertEqual(Array(lines.drop { $0 != r.repo.path }.prefix(3)), [
            r.repo.path,
            "  WARNING: Git runs no hooks in my repo, so any secret scan there is off. Git looks for hooks in .gone, which is not there. Put it back, or set core.hooksPath to the right folder.",
            "  Will NOT be changed: core.hooksPath is \".gone\", which is not a hooks folder. Change or unset it, then try again.",
        ])
    }

    func testTheDryRunLeavesOutWhatIsDone() throws {
        let a = try rig(.a), b = try rig(.b)
        try a.apply(.cutover)
        let lines = CutoverPlan.dryRun([a.repo, b.repo], hooks: { a.hooks(at: $0) }, knownRunners: a.runners.union(b.runners))
        XCTAssertEqual(lines[1], "When it starts, Flight Deck will change the git hooks of 1 repository. 1 is done already.")
        XCTAssertEqual(Array(lines.drop { $0 != a.repo.path }.prefix(2)), [a.repo.path, "  Done already, so it is left as it is."])
        // Done, but it would look different now: still left as it is.
        try FileManager.default.removeItem(at: a.dispatcher.appendingPathComponent("hooks.d/pre-commit/50-flight-deck-guard"))
        let again = CutoverPlan.dryRun([a.repo], hooks: { a.hooks(at: $0) }, knownRunners: a.runners)
        XCTAssertEqual(Array(again.drop { $0 != a.repo.path }.prefix(3)), [
            a.repo.path, "  WARNING: \(unguarded) Turn Flight Control off in my repo, then on again.", "  Done already, so it is left as it is."])
        XCTAssertFalse(again.contains { $0.contains("What changes") })
    }

    func testTheDryRunSaysWhenNothingWillBeDone() throws {
        let r = try rig(.b)
        let lines = CutoverPlan.dryRun([r.repo], hooks: { r.hooks(at: $0) }, knownRunners: r.runners, stopped: "It is switched off.")
        XCTAssertEqual(Array(lines.prefix(3)), ["Dry run: nothing was changed.", "Flight Deck will change NOTHING when it starts. It is switched off.",
                                                "Otherwise, Flight Deck would change the git hooks of 1 repository."])
        XCTAssertTrue(lines.contains("  WARNING: \(unguarded) Turn Flight Control off in my repo, then on again."), "\(lines)")
        XCTAssertTrue(lines.contains("  What changes, in this order:"))
    }

    // MARK: What the user changes afterwards

    private func moved(_ shape: HookRig.Shape) throws -> HookRig {
        let r = try rig(shape)
        _ = try r.hooks().apply(try cutover(r).plan, backup: r.backup)
        XCTAssertTrue(try cutover(r).isDone)
        return r
    }

    func testWhatTheUserChangesAfterwardsIsLeft() throws {
        let changes: [(String, HookRig.Shape, (HookRig) throws -> Void)] = [
            ("hooks path, dispatched", .a, { try $0.git("config", "core.hooksPath", $0.treeHooks.path) }),
            ("hooks path unset", .a, { try $0.git("config", "--unset", "core.hooksPath") }),
            ("hooks path, in place", .b, { try $0.git("config", "core.hooksPath", $0.gitHooks.path) }),
            ("guard, dispatched", .a, { try FileManager.default.removeItem(at: $0.dispatcher.appendingPathComponent("hooks.d/pre-commit/50-flight-deck-guard")) }),
            ("guard off, dispatched", .a, { chmod($0.dispatcher.appendingPathComponent("hooks.d/pre-commit/50-flight-deck-guard").path, 0o644) }),
            ("dispatcher", .a, { try FileManager.default.removeItem(at: $0.dispatcher.appendingPathComponent("pre-commit")) }),
            ("guard, in place", .b, { try FileManager.default.removeItem(at: $0.gitHooks.appendingPathComponent("hooks.d/pre-commit/50-flight-deck-guard")) }),
            ("guard edited", .c, { try $0.script($0.gitHooks.appendingPathComponent("hooks.d/pre-commit/50-flight-deck-guard"), "#!/bin/sh\nexit 0\n") }),
            ("runner", .b, { try FileManager.default.removeItem(at: $0.gitHooks.appendingPathComponent("pre-commit")) }),
            ("runner replaced", .c, { try $0.script($0.gitHooks.appendingPathComponent("pre-commit"), HookRig.log("mine")) }),
        ]
        for (what, shape, change) in changes {
            let r = try moved(shape)
            try change(r)
            let plan = try cutover(r)
            XCTAssertTrue(plan.plan.changesNothing, "\(what): \(plan.plan.lines)")
            XCTAssertFalse(plan.isNeeded, what)
            // Enable is the user's own wish, and puts it all in.
            XCTAssertFalse(try r.plan(.cutover).changesNothing, what)
        }
    }

    func testAnAddedHookDoesNotBringTheGuardBack() throws {
        let r = try moved(.a), guardFile = r.dispatcher.appendingPathComponent("hooks.d/pre-commit/50-flight-deck-guard")
        try FileManager.default.removeItem(at: guardFile)
        try r.script(r.treeHooks.appendingPathComponent("later"), HookRig.log("later"))
        try r.script(r.treeHooks.appendingPathComponent("reference-transaction"), "#!/bin/sh\nexit 0\n")
        XCTAssertEqual(try cutover(r).plan.lines, ["reference-transaction", "later"].map { "write \(r.dispatcher.path)/\($0): runs \(r.treeHooks.path)/\($0)" })
        _ = try r.hooks().apply(try cutover(r).plan, backup: r.backup)
        XCTAssertFalse(r.exists(guardFile))
        XCTAssertEqual(try run("later", r), 1)
        XCTAssertFalse(try cutover(r).isNeeded)
    }

    /// The old tool goes, but the guard that the user took out stays out.
    func testTheOldToolIsTakenOutWithoutTheGuardComingBack() throws {
        for (shape, dir) in [(HookRig.Shape.a, ".git/flight-deck-hooks"), (.b, ".git/hooks")] {
            let r = try moved(shape), folder = r.repo.appendingPathComponent(dir)
            let guardFile = folder.appendingPathComponent("hooks.d/pre-commit/50-flight-deck-guard")
            try FileManager.default.removeItem(at: guardFile)
            try installOldTool(r, in: folder)
            XCTAssertTrue(try cutover(r).isNeeded, shape.rawValue)
            for n in 0...(try cutover(r).plan.steps.count) {
                _ = try r.hooks().apply(try cutover(r).plan, backup: r.backup, stopAfter: n)
                r.clearLog()
                XCTAssertEqual(try r.commit(env: tab).status, 0, "\(shape) after \(n)")
                XCTAssertGreaterThan(r.logged(shape == .a ? "gitleaks" : "br"), 0, "\(shape) after \(n): \(r.log)")
                XCTAssertEqual(r.logged("flightdeck"), 0, "\(shape) after \(n): \(r.log)")
            }
            _ = try r.hooks().apply(try cutover(r).plan, backup: r.backup)
            XCTAssertFalse(r.hooks().status().agentMailInstalled, shape.rawValue)
            XCTAssertFalse(r.exists(guardFile), shape.rawValue)
            XCTAssertFalse(try cutover(r).isNeeded, shape.rawValue)
        }
    }

    /// With the guard still there, the runner that runs it comes back.
    func testTheOldToolOverTheRunnerGivesTheGuardBack() throws {
        let r = try moved(.b)
        try installOldTool(r, in: r.gitHooks)
        _ = try r.hooks().apply(try cutover(r).plan, backup: r.backup)
        r.clearLog()
        XCTAssertEqual(try r.commit(env: tab).status, 0)
        XCTAssertEqual(r.log, ["flightdeck [lock] [check] [--staged]", "br [sync] [--flush-only]"])
        XCTAssertTrue(try cutover(r).isDone)
    }

    /// Nothing that git tracks is changed, so it can never be all gone.
    func testAnOldToolThatGitTracks() throws {
        let r = try rig()
        try r.script(r.treeHooks.appendingPathComponent("commit-msg"), HookRig.log("mine"))
        try r.installRunner(r.treeHooks)
        try r.git("add", ".githooks")
        try r.git("commit", "-q", "-m", "hooks")
        try r.git("config", "core.hooksPath", ".githooks")
        XCTAssertTrue(try cutover(r).isNeeded)
        _ = try r.hooks().apply(try cutover(r).plan, backup: r.backup)
        XCTAssertTrue(r.hooks().status().guardInstalled)
        XCTAssertFalse(try cutover(r).isDone)
        XCTAssertFalse(try cutover(r).isNeeded)
        try r.git("config", "core.hooksPath", ".githooks")
        XCTAssertFalse(try cutover(r).isNeeded)
        XCTAssertEqual(try r.git("status", "--porcelain"), "")
    }

    // MARK: Where a dispatcher passes hooks on to

    private func scan(_ dir: URL) throws { try r(dir, HookRig.scan) }
    private func r(_ dir: URL, _ text: String) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let hook = dir.appendingPathComponent("pre-commit")
        try text.write(to: hook, atomically: true, encoding: .utf8)
        chmod(hook.path, 0o755)
    }
    private func assertScanned(_ rig: HookRig, at: URL? = nil, _ times: Int = 1, _ what: String = "", line: UInt = #line) throws {
        rig.clearLog()
        XCTAssertEqual(try rig.commit(at: at, env: tab).status, 0, what, line: line)
        XCTAssertEqual(rig.logged("gitleaks"), times, what, line: line)
    }
    private func claimsScan(_ plan: CutoverPlan) -> Bool { plan.lines.contains { $0.contains("secret scan") } }

    /// Its hooks come from a folder that every repository of the user's shares.
    private func sharing() throws -> (HookRig, URL) {
        let rig = try rig(), shared = rig.root.appendingPathComponent("shared")
        try scan(shared)
        try rig.git("config", "--global", "core.hooksPath", shared.path)
        _ = try rig.hooks().apply(try cutover(rig).plan, backup: rig.backup)
        XCTAssertTrue(try cutover(rig).isDone)
        try assertScanned(rig)
        return (rig, shared)
    }

    func testASharedHooksFolderThatMovedIsFollowed() throws {
        let (rig, shared) = try sharing(), new = rig.root.appendingPathComponent("new shared")
        try FileManager.default.moveItem(at: shared, to: new)
        try rig.git("config", "--global", "core.hooksPath", new.path)
        try assertScanned(rig, 0, "it is off")
        var plan = try cutover(rig)
        XCTAssertFalse(plan.now.contains { $0.line.contains("secret scan") })
        XCTAssertTrue(plan.isNeeded)
        XCTAssertEqual(plan.warnings(whenApplied: true), [])
        XCTAssertEqual(plan.warnings(whenApplied: false).map(\.kind), [.ownHooksGone])
        XCTAssertTrue(plan.lines.contains("  pre-commit: secret scan (gitleaks), \(new.path)/pre-commit"), "\(plan.lines)")
        XCTAssertFalse(plan.plan.lines.contains { $0.contains("core.hooksPath") }, "\(plan.plan.lines)")
        _ = try rig.hooks().apply(plan.plan, backup: rig.backup)
        plan = try cutover(rig)
        XCTAssertTrue(plan.isDone)
        XCTAssertTrue(plan.now.contains { $0.line.contains("secret scan") })
        try assertScanned(rig)
    }

    /// It is still there, and other hooks are where git is told to look now.
    func testAnotherSharedHooksFolderIsFollowed() throws {
        let (rig, _) = try sharing(), new = rig.root.appendingPathComponent("new shared")
        try r(new, HookRig.log("other"))
        try rig.git("config", "--global", "core.hooksPath", new.path)
        let plan = try cutover(rig)
        XCTAssertNil(plan.plan.refusal)
        XCTAssertTrue(plan.lines.contains { $0.hasPrefix("  pre-commit: secret scan (gitleaks), ") }, "it says that it will stop: \(plan.lines)")
        XCTAssertTrue(plan.lines.contains("Will stop running:"), "\(plan.lines)")
        _ = try rig.hooks().apply(plan.plan, backup: rig.backup)
        rig.clearLog()
        XCTAssertEqual(try rig.commit().status, 0)
        XCTAssertEqual(rig.log, ["other"])
    }

    func testASharedHooksFolderThatIsGoneIsWarnedOf() throws {
        let (rig, shared) = try sharing()
        try FileManager.default.moveItem(at: shared, to: rig.root.appendingPathComponent("away"))
        let plan = try cutover(rig)
        XCTAssertTrue(plan.plan.changesNothing)
        XCTAssertFalse(claimsScan(plan), "\(plan.lines)")
        XCTAssertEqual(plan.warnings(whenApplied: false).map(\.kind), [.ownHooksGone])
        XCTAssertEqual(plan.warnings(whenApplied: true).map(\.kind), [.ownHooksGone])
    }

    func testAMovedRepositoryThatTheUserPointedAtTheNewFolderIsMended() throws {
        let rig = try rig(), moved = rig.root.appendingPathComponent("my repo 2")
        try scan(rig.gitHooks)
        _ = try rig.hooks().apply(try cutover(rig).plan, backup: rig.backup)
        try assertScanned(rig)
        try FileManager.default.moveItem(at: rig.repo, to: moved)
        try rig.git("config", "core.hooksPath", moved.path + "/.git/flight-deck-hooks", at: moved)
        try assertScanned(rig, at: moved, 0, "it is off")
        let plan = try rig.hooks(at: moved).cutover()
        XCTAssertFalse(plan.now.contains { $0.line.contains("secret scan") })
        XCTAssertTrue(plan.isNeeded)
        _ = try rig.hooks(at: moved).apply(plan.plan, backup: rig.backup)
        try assertScanned(rig, at: moved)
        XCTAssertTrue(try rig.hooks(at: moved).cutover().isDone)
    }

    /// To follow the folder is not to turn on what the user turned off.
    func testWhatTheUserTurnedOffStaysOffWhenTheFolderIsFollowed() throws {
        let (rig, shared) = try sharing(), new = rig.root.appendingPathComponent("new shared")
        try FileManager.default.moveItem(at: shared, to: new)
        try rig.git("config", "--global", "core.hooksPath", new.path)
        let push = rig.dispatcher.appendingPathComponent("pre-push"), commit = rig.dispatcher.appendingPathComponent("pre-commit")
        let guardFile = rig.dispatcher.appendingPathComponent("hooks.d/pre-commit/50-flight-deck-guard")
        try FileManager.default.removeItem(at: push)
        try FileManager.default.removeItem(at: guardFile)
        chmod(commit.path, 0o644)
        _ = try rig.hooks().apply(try cutover(rig).plan, backup: rig.backup)
        XCTAssertFalse(rig.exists(push))
        XCTAssertFalse(rig.exists(guardFile))
        XCTAssertEqual(rig.mode(commit), 0o644)
        XCTAssertTrue(rig.text(commit)?.contains("new shared") == true)
        XCTAssertFalse(try cutover(rig).isNeeded)
    }

    func testAnEditedDispatcherIsLeftAndNothingIsClaimedOfIt() throws {
        let (rig, shared) = try sharing(), new = rig.root.appendingPathComponent("new shared")
        let hook = rig.dispatcher.appendingPathComponent("pre-commit"), text = (rig.text(hook) ?? "") + "# mine\n"
        try rig.script(hook, text)
        var plan = try cutover(rig)
        XCTAssertEqual(plan.warnings(whenApplied: false).map(\.kind), [.edited])
        XCTAssertFalse(claimsScan(plan), "\(plan.lines)")
        try FileManager.default.moveItem(at: shared, to: new)
        try rig.git("config", "--global", "core.hooksPath", new.path)
        plan = try cutover(rig)
        _ = try rig.hooks().apply(plan.plan, backup: rig.backup)
        XCTAssertEqual(rig.text(hook), text)
        plan = try cutover(rig)
        XCTAssertFalse(plan.isNeeded)
        XCTAssertFalse(claimsScan(plan), "\(plan.lines)")
        XCTAssertEqual(plan.warnings(whenApplied: false).map(\.kind), [.ownHooksGone, .edited])
        XCTAssertTrue(plan.lines.contains { $0.hasPrefix("  leave .git/flight-deck-hooks/pre-commit: it was edited") }, "\(plan.lines)")
        // The user asks for it.
        _ = try rig.hooks().apply(try rig.hooks().cutover(askedFor: true).plan, backup: rig.backup)
        try assertScanned(rig)
    }

    // MARK: A newer Flight Deck

    /// Makes `file` an earlier version of itself, which Flight Deck shipped.
    private func age(_ file: URL, _ rig: HookRig, _ kind: WritableKeyPath<ShippedScripts, Set<String>>) throws {
        let mode = rig.mode(file), old = (rig.text(file) ?? "") + "# an earlier version\n"
        try rig.script(file, old, mode: mode)
        let digest = kind == \.dispatchers ? ShippedScripts.dispatcherDigest(Data(old.utf8), hook: file.lastPathComponent) : ShippedScripts.digest(Data(old.utf8))
        rig.shipped[keyPath: kind].insert(try XCTUnwrap(digest))
    }

    func testAnEarlierScriptIsReplacedByTheNewer() throws {
        for shape in [HookRig.Shape.a, .b, .c] {
            let rig = try moved(shape), guardName = "hooks.d/pre-commit/50-flight-deck-guard"
            let dir = shape == .a ? rig.dispatcher : rig.gitHooks, before = rig.tree(rig.repo)
            let files = [guardName, "pre-commit"] + (shape == .a ? ["commit-msg"] : [])
            for name in files {
                try age(dir.appendingPathComponent(name), rig, name == guardName ? \.guards : shape == .a ? \.dispatchers : \.runners)
            }
            XCTAssertTrue(rig.hooks().status().guardInstalled, "\(shape): an earlier one does its work")
            let plan = try cutover(rig)
            XCTAssertEqual(plan.warnings(whenApplied: false), [], shape.rawValue)
            XCTAssertEqual(Set(plan.plan.steps.compactMap { if case .write(let url, _, _, _) = $0 { url.path } else { nil } }),
                           Set(files.map { dir.appendingPathComponent($0).path }), shape.rawValue)
            XCTAssertEqual(plan.plan.steps.count, files.count, shape.rawValue)
            for n in 0...files.count {
                _ = try rig.hooks().apply(try cutover(rig).plan, backup: rig.backup, stopAfter: n)
                rig.clearLog()
                XCTAssertEqual(try rig.commit(env: tab).status, 0, "\(shape) after \(n)")
                XCTAssertEqual(rig.logged("flightdeck"), 1, "\(shape) after \(n)")
            }
            XCTAssertTrue(try cutover(rig).isDone, shape.rawValue)
            let after = rig.tree(rig.repo)
            for name in before.keys where name.hasPrefix(".git/hooks") || name.hasPrefix(".git/flight-deck-hooks/") { XCTAssertEqual(after[name], before[name], name) }
        }
    }

    func testAnEditedScriptIsNotReplaced() throws {
        for (shape, name) in [(HookRig.Shape.a, "hooks.d/pre-commit/50-flight-deck-guard"), (.a, "commit-msg"), (.b, "hooks.d/pre-commit/50-flight-deck-guard"), (.b, "pre-commit")] {
            let rig = try moved(shape), file = (shape == .a ? rig.dispatcher : rig.gitHooks).appendingPathComponent(name)
            let text = (rig.text(file) ?? "") + "# mine\n"
            try rig.script(file, text)
            let plan = try cutover(rig)
            XCTAssertTrue(plan.plan.changesNothing, "\(shape) \(name): \(plan.plan.lines)")
            XCTAssertFalse(plan.isNeeded, "\(shape) \(name)")
            XCTAssertEqual(plan.warnings(whenApplied: false).map(\.kind), [.edited], "\(shape) \(name)")
            XCTAssertEqual(plan.warnings(whenApplied: false).first?.sentence,
                           "\(file.path) was edited, so Flight Deck does not update it. To replace it, turn Flight Control off in my repo, then on again.")
            XCTAssertEqual(plan.plan.lines, ["leave \(file.path): it was edited, so it is not updated"], "\(shape) \(name)")
            _ = try rig.hooks().apply(plan.plan, backup: rig.backup)
            XCTAssertEqual(rig.text(file), text)
        }
    }

    func testAnEarlierScriptThatTheUserTurnedOffStaysOff() throws {
        let rig = try moved(.b), file = rig.gitHooks.appendingPathComponent("hooks.d/pre-commit/50-flight-deck-guard")
        chmod(file.path, 0o644)
        try age(file, rig, \.guards)
        _ = try rig.hooks().apply(try cutover(rig).plan, backup: rig.backup)
        XCTAssertEqual(rig.mode(file), 0o644)
        XCTAssertEqual(rig.text(file), String(decoding: HookScripts.commitGuard, as: UTF8.self))
    }
}
