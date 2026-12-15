import XCTest
@testable import IntakeKit

/// Real git in temp repositories shaped like projects A–E (`HookRig`): what runs at each commit and
/// push, before, during and after the hooks change.
final class HookShapeTests: XCTestCase {
    private var rigs: [HookRig] = []
    override func tearDown() { rigs.forEach { $0.cleanUp() }; rigs = [] }

    private func rig(_ shape: HookRig.Shape? = nil, known: Bool = true) throws -> HookRig {
        let r = try HookRig()
        rigs.append(r)
        if let shape { try r.make(shape, known: known) }
        return r
    }
    private func assertCommits(_ out: HookRig.Out, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(out.status, 0, out.err, file: file, line: line)
    }
    private func modifiedTracked(_ r: HookRig) throws -> [String] {
        try r.git("status", "--porcelain").split(separator: "\n").map(String.init).filter { !$0.hasPrefix("??") }
    }

    /// What a plan would change: nothing, once the work is done.
    private func changes(_ r: HookRig, _ mode: HookMode, at project: URL? = nil) throws -> [String] {
        let plan = try r.plan(mode, at: project)
        return plan.changesNothing ? [] : plan.lines
    }

    // MARK: Project A

    func testProjectATheSecretScanStillRunsAndTheTreeIsClean() throws {
        let r = try rig(.a)
        XCTAssertEqual(try modifiedTracked(r), [" M .githooks/pre-commit"], "as it is today")
        try r.apply(.cutover)
        XCTAssertEqual(try modifiedTracked(r), [])
        XCTAssertEqual(try r.git("status", "--porcelain"), "", "nothing untracked is left either")

        assertCommits(try r.commit())
        XCTAssertEqual(r.log, ["gitleaks [git] [--pre-commit] [--staged] [.]"])

        r.clearLog()
        let before = try r.git("rev-parse", "HEAD")
        XCTAssertNotEqual(try r.commit(env: ["SCAN_STATUS": "1"]).status, 0)
        XCTAssertEqual(try r.git("rev-parse", "HEAD"), before, "a failing scan makes no commit")
        XCTAssertEqual(r.logged("gitleaks"), 1)
    }

    func testProjectAEveryHookPassesThrough() throws {
        let r = try rig()
        for (hook, stdin) in [("commit-msg", false), ("pre-push", true), ("post-commit", false)] {
            try r.script(r.treeHooks.appendingPathComponent(hook), HookRig.log(hook, stdin: stdin))
        }
        // pre-push too is tracked, and was overwritten: it comes back as pre-commit does.
        try FileManager.default.copyItem(at: r.treeHooks.appendingPathComponent("pre-push"), to: r.treeHooks.appendingPathComponent("pre-push.orig"))
        try r.git("add", ".githooks/commit-msg", ".githooks/pre-push", ".githooks/post-commit")
        try r.make(.a)
        XCTAssertEqual(Set(try modifiedTracked(r)), [" M .githooks/pre-commit", " M .githooks/pre-push"])
        try r.apply(.cutover)
        XCTAssertEqual(try modifiedTracked(r), [])

        assertCommits(try r.commit())
        XCTAssertEqual(r.log, ["gitleaks [git] [--pre-commit] [--staged] [.]", "commit-msg [.git/COMMIT_EDITMSG]", "post-commit"])

        r.clearLog()
        let push = try r.push()
        XCTAssertEqual(push.out.status, 0, push.out.err)
        let head = try r.git("rev-parse", "HEAD").trimmingCharacters(in: .newlines)
        XCTAssertEqual(r.log, ["pre-push [\(push.name)] [\(push.path)]",
                               "pre-push < HEAD \(head) refs/heads/main \(String(repeating: "0", count: 40))"])
    }

    func testProjectATaskSyncStaysOff() throws {
        let r = try rig(.a)
        try r.apply(.cutover)
        assertCommits(try r.commit())
        XCTAssertEqual(r.logged("gitleaks"), 1)
        XCTAssertEqual(r.logged("br"), 0)
        XCTAssertFalse(r.hooks().status().beadsSyncInstalled)
    }

    // MARK: Projects B–E

    func testProjectsBAndDKeepTheirTrackedYaml() throws {
        for shape in [HookRig.Shape.b, .d] {
            let r = try rig(shape)
            let yaml = r.repo.appendingPathComponent(".agent-mail.yaml")
            let before = try Data(contentsOf: yaml)
            try r.apply(.cutover)
            XCTAssertEqual(try Data(contentsOf: yaml), before)
            XCTAssertEqual(try r.git("status", "--porcelain"), "")
        }
    }

    func testProjectCTheLFSHookGetsItsArgumentsAndInput() throws {
        let r = try rig(.c)
        try r.apply(.cutover)
        let push = try r.push()
        XCTAssertEqual(push.out.status, 0, push.out.err)
        let head = try r.git("rev-parse", "HEAD").trimmingCharacters(in: .newlines)
        XCTAssertEqual(r.log, ["git-lfs [pre-push] [\(push.name)] [\(push.path)]",
                               "git-lfs < HEAD \(head) refs/heads/main \(String(repeating: "0", count: 40))"])
        XCTAssertEqual(r.text(r.gitHooks.appendingPathComponent("pre-push")), HookRig.lfs)
        XCTAssertFalse(r.exists(r.gitHooks.appendingPathComponent("pre-push.orig")))

        r.clearLog()
        assertCommits(try r.commit())
        XCTAssertEqual(r.log, ["br [sync] [--flush-only]", "commit-msg [.git/COMMIT_EDITMSG]", "post-commit"])
    }

    func testAScriptAtPushAndTheLFSHookBothGetTheSameInput() throws {
        let r = try rig(.c)
        try r.script(r.gitHooks.appendingPathComponent("hooks.d/pre-push/70 mine"), HookRig.log("mine", stdin: true))
        try r.apply(.cutover)
        let push = try r.push()
        XCTAssertEqual(push.out.status, 0, push.out.err)
        for name in ["mine", "git-lfs"] {
            XCTAssertTrue(r.log.contains { $0.hasPrefix("\(name) [") && $0.hasSuffix("[\(push.name)] [\(push.path)]") }, "\(r.log)")
            XCTAssertEqual(r.log.filter { $0.hasPrefix("\(name) < HEAD ") }.count, 1, "\(r.log)")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: r.temp.path), [], "the saved input is deleted")

        // The first one to refuse stops the push, and the rest do not run.
        try r.script(r.gitHooks.appendingPathComponent("hooks.d/pre-push/10-refuse"), "#!/bin/sh\nexit 3\n")
        r.clearLog()
        XCTAssertNotEqual(try r.push().out.status, 0)
        XCTAssertEqual(r.log, [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: r.temp.path), [])
    }

    func testProjectETaskSyncStillStagesTheTasks() throws {
        let r = try rig(.e)
        try r.apply(.cutover)
        assertCommits(try r.commit())
        XCTAssertEqual(r.log, ["br [sync] [--flush-only]"])
        XCTAssertTrue(try r.git("show", "--name-only", "--format=", "HEAD").contains(".beads/issues.jsonl"))
        XCTAssertTrue(r.hooks().status().beadsSyncInstalled)
    }

    // MARK: Every step

    /// Exactly once, at every intermediate step: zero is a lost scan, and two is a runner that calls itself.
    func testStoppingAfterAnyStepStillRunsEveryHook() throws {
        for shape in [HookRig.Shape.a, .c, .e] {
            let count = try rig(shape).plan(.cutover).steps.count
            XCTAssertGreaterThan(count, 3)
            for n in 0...count {
                let r = try rig(shape)
                let at = "\(shape) stopped after \(n)"
                try r.apply(.cutover, stopAfter: n)
                try checkHooksRun(r, shape, at)
                try r.apply(.cutover)
                XCTAssertEqual(try changes(r, .cutover), [], "\(at), then finished")
                try checkHooksRun(r, shape, at + ", then finished")
                XCTAssertFalse(r.hooks().status().agentMailInstalled, at)
                XCTAssertTrue(r.hooks().status().guardInstalled, at)
                r.cleanUp()
            }
        }
    }
    private func checkHooksRun(_ r: HookRig, _ shape: HookRig.Shape, _ at: String) throws {
        r.clearLog()
        let out = try r.commit()
        XCTAssertEqual(out.status, 0, "\(at): \(out.err)")
        XCTAssertEqual(r.logged(shape == .a ? "gitleaks" : "br"), 1, "\(at): \(r.log)")
        if shape == .a {
            XCTAssertNotEqual(try r.commit(env: ["SCAN_STATUS": "1"]).status, 0, "\(at): a failing scan")
        }
        if shape == .c {
            r.clearLog()
            let push = try r.push()
            XCTAssertEqual(push.out.status, 0, "\(at): \(push.out.err)")
            XCTAssertEqual(r.log.filter { $0.hasPrefix("git-lfs [") }, ["git-lfs [pre-push] [\(push.name)] [\(push.path)]"], at)
            XCTAssertEqual(r.log.filter { $0.hasPrefix("git-lfs < HEAD ") }.count, 1, at)
        }
    }

    func testStoppingARemoveAfterAnyStepStillRunsEveryHook() throws {
        for shape in [HookRig.Shape.a, .c] {
            func made() throws -> HookRig {
                let r = try rig(shape)
                try r.apply(.cutover)
                return r
            }
            let count = try made().plan(.remove).steps.count
            for n in 0...count {
                let r = try made()
                try r.apply(.remove, stopAfter: n)
                try checkHooksRun(r, shape, "\(shape) remove stopped after \(n)")
                try r.apply(.remove)
                XCTAssertTrue(try r.plan(.remove).changesNothing)
                try checkHooksRun(r, shape, "\(shape) remove stopped after \(n), then finished")
                XCTAssertFalse(r.hooks().status().guardInstalled)
                r.cleanUp()
            }
        }
    }

    func testRunningTwiceChangesNothing() throws {
        for shape in HookRig.Shape.allCases {
            let r = try rig(shape)
            try r.apply(.cutover)
            let before = r.tree(r.repo)
            let second = try r.plan(.cutover)
            XCTAssertTrue(second.changesNothing, "\(shape): \(second.lines)")
            XCTAssertTrue(try r.plan(.install).changesNothing, "\(shape)")
            XCTAssertEqual(try r.hooks().apply(second, backup: r.backup), second.lines)
            XCTAssertEqual(r.tree(r.repo), before)
        }
    }

    func testReadingChangesNothing() throws {
        for shape in HookRig.Shape.allCases {
            let r = try rig(shape)
            let before = r.tree(r.repo)
            for mode in [HookMode.install, .cutover, .remove] { _ = try r.plan(mode) }
            _ = r.hooks().status()
            XCTAssertEqual(r.tree(r.repo), before)
        }
    }

    // MARK: In flight

    func testACommitInFlightSurvivesTheSwap() throws {
        let r = try rig(.a)
        let commit = try r.startCommit(env: ["SCAN_SLEEP": "1"])
        r.waitFor("gitleaks")
        try r.apply(.cutover)
        assertCommits(commit.wait())
        XCTAssertEqual(r.logged("gitleaks"), 1)
        XCTAssertTrue(try r.plan(.cutover).changesNothing)
    }

    /// The old runner looks for `.orig` only after its other scripts. Deleting `.orig` under it would
    /// make it skip the scan, and the commit would succeed.
    func testACommitTheOldRunnerStartedStillRunsTheScan() throws {
        let r = try rig(.a)
        let commit = try r.startCommit(env: ["AM_SLEEP": "1"])
        r.waitFor("am-pre-commit")
        try r.apply(.cutover)
        assertCommits(commit.wait())
        XCTAssertEqual(r.logged("gitleaks"), 1)
        XCTAssertTrue(try r.plan(.cutover).changesNothing)
    }

    func testAPushTheOldRunnerStartedStillRunsTheLFSHook() throws {
        let r = try rig(.c)
        let bare = r.root.appendingPathComponent("slow.git")
        try r.git("init", "-q", "--bare", bare.path)
        let push = try r.start("/usr/bin/git", ["push", "-q", bare.path, "HEAD:refs/heads/main"], env: ["AM_SLEEP": "1"])
        r.waitFor("am-pre-push")
        try r.apply(.cutover)
        assertCommits(push.wait())
        XCTAssertEqual(r.log.filter { $0.hasPrefix("git-lfs [") }, ["git-lfs [pre-push] [\(bare.path)] [\(bare.path)]"])
        XCTAssertTrue(try r.plan(.cutover).changesNothing)
    }

    /// An old runner that outlasts the wait keeps its `.orig`; the next run deletes it.
    func testAnOldRunnerThatDoesNotFinishKeepsItsOrig() throws {
        let r = try rig(.a)
        let orig = r.treeHooks.appendingPathComponent("pre-commit.orig")
        let commit = try r.startCommit(env: ["AM_SLEEP": "3"])
        r.waitFor("am-pre-commit")
        let lines = try r.hooks(drain: 0.2).apply(r.plan(.cutover), backup: r.backup)
        XCTAssertEqual(lines.last, "leave \(orig.path): a commit or push that is still running needs it")
        XCTAssertTrue(r.exists(orig))
        assertCommits(commit.wait())
        XCTAssertEqual(r.logged("gitleaks"), 1)
        XCTAssertEqual(try r.apply(.cutover), ["delete \(orig.path): the same as pre-commit"])
    }

    /// Flight Deck's own runner, taken out while it runs, still runs the hook it was holding.
    func testAHookInFlightSurvivesRemove() throws {
        let r = try rig(.e)
        try r.script(r.gitHooks.appendingPathComponent("pre-commit.orig"), HookRig.log("mine"))
        try FileManager.default.removeItem(at: r.gitHooks.appendingPathComponent("hooks.d/pre-commit/60-beads-sync.sh"))
        try r.apply(.cutover)
        try r.script(r.bin.appendingPathComponent("flightdeck"), HookRig.log("flightdeck") + "sleep 1\n")
        let commit = try r.startCommit(env: ["FLIGHT_DECK_SESSION_ID": "x"])
        r.waitFor("flightdeck")
        try r.apply(.remove)
        XCTAssertFalse(r.exists(r.gitHooks.appendingPathComponent("pre-commit.orig")))
        XCTAssertEqual(r.logged("mine"), 0, "removed before the hook's turn came")
        assertCommits(commit.wait())
        XCTAssertEqual(r.logged("mine"), 1)
    }

    // MARK: Worktrees and hooks paths

    func testAWorktreeRunsTheSameHooks() throws {
        for shape in [HookRig.Shape.a, .e] {
            let r = try rig(shape)
            try r.apply(.cutover)
            let tree = r.root.appendingPathComponent("a worktree")
            try r.git("worktree", "add", "-q", "-b", "other", tree.path)
            r.clearLog()
            assertCommits(try r.commit(at: tree, env: ["FLIGHT_DECK_SESSION_ID": "x"]))
            XCTAssertEqual(r.log, ["flightdeck [lock] [check] [--staged]",
                                   shape == .a ? "gitleaks [git] [--pre-commit] [--staged] [.]" : "br [sync] [--flush-only]"])
            XCTAssertTrue(r.hooks(at: tree).status().guardInstalled)
            XCTAssertEqual(try changes(r, .install, at: tree), [])
        }
    }

    /// A relative hooks path means each worktree's own folder, so it must stay relative.
    func testARelativeHooksPathStillMeansEachWorktreesOwnFolder() throws {
        let r = try rig()
        try r.script(r.treeHooks.appendingPathComponent("pre-commit"), HookRig.log("main-hook"))
        try r.git("add", ".githooks")
        try r.git("commit", "-q", "-m", "hooks")
        try r.git("config", "core.hooksPath", ".githooks")
        let tree = r.root.appendingPathComponent("wt")
        try r.git("worktree", "add", "-q", tree.path)
        try r.script(tree.appendingPathComponent(".githooks/pre-commit"), HookRig.log("tree-hook"))
        let sub = r.repo.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)

        // The project is a folder below the top, which must not change what the path means.
        try r.apply(.install, at: sub)
        assertCommits(try r.commit())
        assertCommits(try r.commit(at: tree))
        XCTAssertEqual(r.log, ["main-hook", "tree-hook"])
        XCTAssertTrue(try r.plan(.install, at: sub).changesNothing)
        try r.apply(.remove)
        XCTAssertEqual(try r.git("config", "--local", "--get", "core.hooksPath"), ".githooks\n")
    }

    func testRemoveRestoresThePreviousHooksPath() throws {
        // Previously set.
        let a = try rig(.a)
        try a.apply(.cutover)
        XCTAssertEqual(try a.git("config", "--local", "--get", "core.hooksPath"), a.dispatcher.path + "\n")
        try a.apply(.remove)
        XCTAssertEqual(try a.git("config", "--local", "--get", "core.hooksPath"), a.treeHooks.path + "\n")
        assertCommits(try a.commit(env: ["FLIGHT_DECK_SESSION_ID": "x"]))
        XCTAssertEqual(a.log, ["gitleaks [git] [--pre-commit] [--staged] [.]"])
        XCTAssertFalse(a.hooks().status().guardInstalled)
        try a.apply(.install)
        XCTAssertTrue(a.hooks().status().guardInstalled, "and it can be installed again")

        // Previously unset here, and set for every repository.
        let g = try rig()
        let shared = g.root.appendingPathComponent("shared hooks")
        try g.script(shared.appendingPathComponent("pre-commit"), HookRig.log("shared"))
        try g.git("config", "--global", "core.hooksPath", shared.path)
        try g.apply(.install)
        XCTAssertEqual(try g.git("config", "--local", "--get", "core.hooksPath"), g.dispatcher.path + "\n")
        XCTAssertEqual(try changes(g, .install), [])
        assertCommits(try g.commit(env: ["FLIGHT_DECK_SESSION_ID": "x"]))
        XCTAssertEqual(g.log, ["flightdeck [lock] [check] [--staged]", "shared"])
        try g.apply(.remove)
        XCTAssertEqual(try g.run("/usr/bin/git", ["config", "--local", "--get", "core.hooksPath"]).status, 1)
        g.clearLog()
        assertCommits(try g.commit(env: ["FLIGHT_DECK_SESSION_ID": "x"]))
        XCTAssertEqual(g.log, ["shared"])
        XCTAssertEqual(g.tree(shared).count, 1, "the shared folder is untouched")
    }

    /// `.git/hooks` as a link into the tracked tree: nothing may be written there.
    func testAHooksFolderLinkedToTheTreeIsDispatched() throws {
        let r = try rig()
        try r.script(r.treeHooks.appendingPathComponent("pre-commit"), HookRig.scan)
        try r.git("add", ".githooks")
        try r.git("commit", "-q", "-m", "hooks")
        try FileManager.default.removeItem(at: r.gitHooks)
        try FileManager.default.createSymbolicLink(atPath: r.gitHooks.path, withDestinationPath: "../.githooks")
        try r.apply(.install)
        XCTAssertEqual(try r.git("status", "--porcelain"), "")
        let tree = r.root.appendingPathComponent("wt")
        try r.git("worktree", "add", "-q", tree.path)
        assertCommits(try r.commit())
        assertCommits(try r.commit(at: tree))
        XCTAssertEqual(r.logged("gitleaks"), 2)
        try r.apply(.remove)
        XCTAssertEqual(try r.run("/usr/bin/git", ["config", "--local", "--get", "core.hooksPath"]).status, 1)
        assertCommits(try r.commit())
        XCTAssertEqual(r.logged("gitleaks"), 3)
    }

    func testAWorktreeHooksPathIsRefused() throws {
        let r = try rig()
        try r.git("config", "extensions.worktreeConfig", "true")
        try r.git("config", "--worktree", "core.hooksPath", r.treeHooks.path)
        for mode in [HookMode.install, .cutover] {
            XCTAssertThrowsError(try r.apply(mode)) { XCTAssertEqual($0 as? HookError, .worktreeHooksPath) }
        }
        XCTAssertEqual(try r.plan(.install).lines, [HookError.worktreeHooksPath.localizedDescription], "the dry run says why")
        XCTAssertEqual(r.hooks().status(), HookStatus(guardInstalled: false, beadsSyncInstalled: false, agentMailInstalled: false, inPlace: false))
    }

    func testAFolderThatIsNotARepositoryIsRefused() throws {
        let r = try rig()
        XCTAssertThrowsError(try r.hooks(at: r.bin).facts()) { XCTAssertEqual($0 as? HookError, .notARepository) }
        XCTAssertThrowsError(try r.hooks(at: r.root.appendingPathComponent("missing")).facts()) { XCTAssertEqual($0 as? HookError, .notARepository) }
    }

    // MARK: A hook of the user's own

    func testTheUsersOwnHookStillRunsAndIsNeverTouched() throws {
        let r = try rig()
        try r.script(r.gitHooks.appendingPathComponent("pre-commit"), HookRig.log("mine"), mode: 0o700)
        let before = r.tree(r.gitHooks)
        try r.apply(.install)
        XCTAssertEqual(r.tree(r.gitHooks), before)
        XCTAssertTrue(r.hooks().status().guardInstalled)
        assertCommits(try r.commit(env: ["FLIGHT_DECK_SESSION_ID": "x"]))
        XCTAssertEqual(r.log, ["flightdeck [lock] [check] [--staged]", "mine"])
        XCTAssertEqual(try changes(r, .install), [])

        try r.apply(.remove)
        XCTAssertEqual(r.tree(r.gitHooks), before)
        XCTAssertEqual(try r.run("/usr/bin/git", ["config", "--local", "--get", "core.hooksPath"]).status, 1)
        r.clearLog()
        assertCommits(try r.commit(env: ["FLIGHT_DECK_SESSION_ID": "x"]))
        XCTAssertEqual(r.log, ["mine"])
    }

    func testStoppingAnInstallAfterAnyStepStillRunsTheUsersHook() throws {
        func made() throws -> HookRig {
            let r = try rig()
            try r.script(r.gitHooks.appendingPathComponent("pre-commit"), HookRig.log("mine"))
            return r
        }
        for n in 0...(try made().plan(.install).steps.count) {
            let r = try made()
            let before = r.tree(r.gitHooks)
            try r.apply(.install, stopAfter: n)
            assertCommits(try r.commit())
            try r.apply(.install)
            assertCommits(try r.commit())
            XCTAssertEqual(r.log, ["mine", "mine"], "stopped after \(n)")
            try r.apply(.remove)
            XCTAssertEqual(r.tree(r.gitHooks), before)
            r.cleanUp()
        }
    }

    /// With nothing of the user's in the way, Remove leaves the folder as it was.
    func testAnEmptyFolderGetsTheRunnerAndRemoveTakesItOut() throws {
        let r = try rig()
        let before = r.tree(r.gitHooks)
        try r.apply(.install)
        XCTAssertEqual(r.text(r.gitHooks.appendingPathComponent("pre-commit")), String(decoding: HookScripts.runner("pre-commit"), as: UTF8.self))
        XCTAssertEqual(try r.run("/usr/bin/git", ["config", "--get", "core.hooksPath"]).status, 1)
        XCTAssertEqual(try changes(r, .install), [])
        try r.apply(.remove)
        XCTAssertEqual(r.tree(r.gitHooks), before)
    }

    /// What the old runner kept as `.orig` still runs, and Remove puts it back.
    func testAHookTheOldRunnerKeptIsPutBackByRemove() throws {
        let r = try rig(.e)
        let hook = r.gitHooks.appendingPathComponent("pre-commit"), orig = r.gitHooks.appendingPathComponent("pre-commit.orig")
        try r.script(orig, HookRig.log("mine"), mode: 0o700)
        try r.apply(.cutover)
        assertCommits(try r.commit())
        XCTAssertEqual(r.log, ["br [sync] [--flush-only]", "mine"])
        try FileManager.default.removeItem(at: r.gitHooks.appendingPathComponent("hooks.d/pre-commit/60-beads-sync.sh"))
        try r.apply(.remove)
        XCTAssertEqual(r.text(hook), HookRig.log("mine"))
        XCTAssertEqual(r.mode(hook), 0o700)
        XCTAssertFalse(r.exists(orig))
    }

    func testASymlinkedHookStaysALink() throws {
        let r = try rig()
        try r.script(r.repo.appendingPathComponent("my scripts/check.sh"), HookRig.log("mine"))
        let hook = r.gitHooks.appendingPathComponent("pre-commit")
        try FileManager.default.createSymbolicLink(atPath: hook.path, withDestinationPath: "../../my scripts/check.sh")
        let before = r.tree(r.gitHooks)
        try r.apply(.install)
        XCTAssertEqual(r.tree(r.gitHooks), before)

        // It is a link, so an edit to the script is what runs.
        try r.script(r.repo.appendingPathComponent("my scripts/check.sh"), HookRig.log("edited"))
        assertCommits(try r.commit())
        XCTAssertEqual(r.log, ["edited"])
        try r.apply(.remove)
        XCTAssertEqual(r.tree(r.gitHooks), before)

        // A link to nothing is the user's too.
        try FileManager.default.removeItem(at: hook)
        try FileManager.default.createSymbolicLink(atPath: hook.path, withDestinationPath: "not there")
        try r.apply(.install)
        XCTAssertEqual(r.link(hook), "not there")
        XCTAssertFalse(r.exists(r.gitHooks.appendingPathComponent("pre-commit.orig")))
    }

    /// The push hook that was kept as a link comes back as one, and is backed up as one.
    func testASymlinkedOrigStaysALink() throws {
        let r = try rig(.c)
        let orig = r.gitHooks.appendingPathComponent("pre-push.orig")
        try FileManager.default.removeItem(at: orig)
        try r.script(r.repo.appendingPathComponent("my scripts/push.sh"), HookRig.lfs)
        try FileManager.default.createSymbolicLink(atPath: orig.path, withDestinationPath: "../../my scripts/push.sh")
        try r.apply(.cutover)
        XCTAssertEqual(r.link(r.gitHooks.appendingPathComponent("pre-push")), "../../my scripts/push.sh")
        XCTAssertEqual(r.link(r.backedUp(orig)), "../../my scripts/push.sh")
        XCTAssertFalse(r.exists(orig))
        XCTAssertEqual(try r.push().out.status, 0)
        XCTAssertEqual(r.logged("git-lfs"), 1)
    }

    /// git ignores a hook that is not executable, so Flight Deck must not turn it on.
    func testAHookThatIsNotExecutableStaysOff() throws {
        let r = try rig()
        try r.script(r.gitHooks.appendingPathComponent("pre-commit"), HookRig.log("off"), mode: 0o644)
        let before = r.tree(r.gitHooks)
        try r.apply(.install)
        assertCommits(try r.commit())
        XCTAssertEqual(r.log, [])
        try r.apply(.remove)
        XCTAssertEqual(r.tree(r.gitHooks), before)

        // The same for a tracked folder, and for a script beside the runner.
        let a = try rig()
        try a.script(a.treeHooks.appendingPathComponent("pre-commit"), HookRig.log("off"), mode: 0o644)
        try a.script(a.treeHooks.appendingPathComponent("commit-msg"), HookRig.log("off"), mode: 0o644)
        try a.git("add", ".githooks")
        try a.git("config", "core.hooksPath", a.treeHooks.path)
        try a.apply(.install)
        assertCommits(try a.commit())
        XCTAssertEqual(a.log, [])
        let e = try rig(.e)
        try e.script(e.gitHooks.appendingPathComponent("hooks.d/pre-commit/20-off"), HookRig.log("off"), mode: 0o644)
        try e.apply(.cutover)
        assertCommits(try e.commit())
        XCTAssertEqual(e.logged("off"), 0)
    }

    /// `commit --no-verify` skips pre-commit and commit-msg, and still runs the others.
    func testNoVerifySkipsTheSameHooks() throws {
        for shape in [HookRig.Shape.a, .c] {
            let r = try rig(shape)
            let dir = shape == .a ? r.treeHooks : r.gitHooks
            for hook in ["prepare-commit-msg", "commit-msg", "post-commit"] { try r.script(dir.appendingPathComponent(hook), HookRig.log(hook)) }
            assertCommits(try r.commit(flags: ["--no-verify"]))
            let before = r.log
            XCTAssertEqual(before, ["prepare-commit-msg [.git/COMMIT_EDITMSG] [message]", "post-commit"])
            try r.apply(.cutover)
            r.clearLog()
            assertCommits(try r.commit(env: ["FLIGHT_DECK_SESSION_ID": "x", "GUARD_STATUS": "1"], flags: ["--no-verify"]))
            XCTAssertEqual(r.log, before, "\(shape)")
        }
    }

    // MARK: Leaving and backing up

    func testAnUnknownRunnerIsLeftAndReported() throws {
        for shape in [HookRig.Shape.a, .c] {
            let r = try rig(shape, known: false)
            let dir = shape == .a ? r.treeHooks : r.gitHooks
            let names = ["pre-commit", "pre-push"]
            let before = names.map { r.text(dir.appendingPathComponent($0)) }
            let plan = try r.plan(.cutover)
            for name in names {
                let url = dir.appendingPathComponent(name)
                XCTAssertEqual(plan.steps.filter { if case .leave(url, _) = $0 { true } else { false } }.count, 1, "\(name): \(plan.lines)")
            }
            try r.apply(.cutover)
            XCTAssertEqual(names.map { r.text(dir.appendingPathComponent($0)) }, before)
            for name in names { XCTAssertFalse(r.exists(dir.appendingPathComponent("hooks.d/\(name)/50-agent-mail.py"))) }
            XCTAssertTrue(try r.plan(.cutover).changesNothing)
            // The runner that stayed still runs what it ran, and the guard.
            r.clearLog()
            assertCommits(try r.commit(env: ["FLIGHT_DECK_SESSION_ID": "x"]))
            XCTAssertEqual(r.logged(shape == .a ? "gitleaks" : "br"), 1)
            XCTAssertEqual(r.logged("flightdeck"), 1)
        }
    }

    func testEveryChangedFileIsBackedUp() throws {
        for shape in HookRig.Shape.allCases {
            let r = try rig(shape)
            // An odd mode, to see that it is kept.
            let dir = shape == .a ? r.treeHooks : r.gitHooks
            try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: dir.appendingPathComponent("pre-push").path)
            let before = r.tree(r.repo)
            try r.apply(.cutover)
            let after = r.tree(r.repo)
            var kept = r.tree(r.backedUp(r.repo))
            XCTAssertEqual(kept.removeValue(forKey: ".git/core.hooksPath") != nil, shape == .a, "\(shape): what core.hooksPath was")
            var changed = 0
            for (name, was) in before where was != "dir" && name != ".git/config" && after[name] != was {
                XCTAssertEqual(kept[name], was, "\(shape): \(name)")
                changed += 1
            }
            XCTAssertEqual(changed, kept.values.filter { $0 != "dir" }.count, "\(shape): only what changed")
            XCTAssertGreaterThanOrEqual(changed, 4, "\(shape)")
        }
    }

    /// git config can hold a password.
    func testNoBackupHoldsTheGitConfig() throws {
        let r = try rig()
        try r.script(r.treeHooks.appendingPathComponent("pre-commit"), HookRig.log("mine"))
        try r.git("config", "core.hooksPath", ".githooks")
        try r.git("config", "http.https://example.com/.extraheader", "AUTHORIZATION: secret-token")
        try r.apply(.install)
        try r.apply(.remove)
        let found = try r.run("/usr/bin/grep", ["-r", "secret-token", r.backup.path], cwd: r.root)
        XCTAssertEqual(found.out, "")
        let folder = r.backedUp(r.repo.appendingPathComponent(".git"))
        XCTAssertEqual(r.text(folder.appendingPathComponent("core.hooksPath")), "local .githooks\n")
        XCTAssertEqual(r.text(folder.appendingPathComponent("core.hooksPath.2")), "local \(r.dispatcher.path)\n")
        XCTAssertEqual(r.mode(r.backup), 0o700)
    }

    func testABackupSaysThatHooksPathWasNotSet() throws {
        let r = try rig()
        try r.script(r.gitHooks.appendingPathComponent("pre-commit"), HookRig.log("mine"))
        // One that others can read, from an earlier run.
        try FileManager.default.createDirectory(at: r.backup, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try r.apply(.install)
        XCTAssertEqual(r.text(r.backedUp(r.repo.appendingPathComponent(".git/core.hooksPath"))), "(unset)\n")
        XCTAssertEqual(r.mode(r.backup), 0o700)
    }

    func testEveryCheckoutAndFolderOfARepositoryIsTheSameOne() throws {
        let r = try rig(), other = try rig()
        let tree = r.root.appendingPathComponent("tree"), part = r.repo.appendingPathComponent("part")
        try r.git("worktree", "add", "-q", "-b", "side", tree.path)
        try FileManager.default.createDirectory(at: part, withIntermediateDirectories: true)
        let one = try XCTUnwrap(r.hooks().repository())
        XCTAssertEqual(try r.hooks(at: tree).repository(), one)
        XCTAssertEqual(try r.hooks(at: part).repository(), one)
        XCTAssertNotEqual(try other.hooks().repository(), one)
        XCTAssertNil(try r.hooks(at: r.bin).repository())
        XCTAssertNil(try r.hooks(at: r.root.appendingPathComponent("missing")).repository())
    }

    /// A run that resumes must not replace the true original in the backup.
    func testASecondBackupKeepsTheFirst() throws {
        let r = try rig(.c)
        let hook = r.gitHooks.appendingPathComponent("pre-push"), folder = r.backedUp(r.gitHooks)
        let first = r.text(hook)
        try r.apply(.cutover)
        try r.installRunner(r.gitHooks, passArguments: false)
        let second = r.text(hook)
        XCTAssertNotEqual(first, second)
        try r.apply(.cutover)
        XCTAssertEqual(r.text(r.backedUp(hook)), first)
        XCTAssertEqual(r.text(folder.appendingPathComponent("pre-push.2")), second)
    }

    func testNothingTemporaryIsLeftBehind() throws {
        for shape in HookRig.Shape.allCases {
            let r = try rig(shape)
            try r.apply(.cutover)
            XCTAssertEqual(r.tree(r.repo).keys.filter { $0.contains(".flight-deck-") }, [])
        }
    }

    func testStatus() throws {
        for shape in HookRig.Shape.allCases {
            let r = try rig(shape)
            // Not in place: the rig's runner is not one that Flight Deck knows.
            XCTAssertEqual(r.hooks().status(), HookStatus(guardInstalled: false, beadsSyncInstalled: shape != .a, agentMailInstalled: true, inPlace: false))
            try r.apply(.cutover)
            XCTAssertEqual(r.hooks().status(), HookStatus(guardInstalled: true, beadsSyncInstalled: shape != .a, agentMailInstalled: false, inPlace: shape != .a))
        }
    }

    func testStatusSaysWhetherTheRunnerGoesInTheRepositorysOwnFolder() throws {
        let r = try rig()
        XCTAssertTrue(r.hooks().status().inPlace, "before it is there")
        try r.apply(.install)
        XCTAssertTrue(r.hooks().status().inPlace)
        let own = try rig()
        try own.script(own.gitHooks.appendingPathComponent("pre-commit"), HookRig.log("mine"))
        XCTAssertFalse(own.hooks().status().inPlace)
        try own.apply(.install)
        XCTAssertFalse(own.hooks().status().inPlace)
    }

    // MARK: The scripts

    func testEveryScriptIsValidSh() throws {
        let r = try rig()
        var texts = [HookScripts.runner("pre-commit"), HookScripts.runner("pre-push"), HookScripts.commitGuard]
        for hook in HookScripts.clientHooks + HookScripts.rareHooks {
            texts.append(HookScripts.dispatcher(hook, original: "/it's a 'path'/with \"quotes\" $HOME `id`\\"))
        }
        for (n, text) in texts.enumerated() {
            let url = r.root.appendingPathComponent("script \(n)")
            try text.write(to: url)
            XCTAssertTrue(String(decoding: text, as: UTF8.self).hasPrefix("#!/bin/sh\n"))
            for shell in ["/bin/sh", "/bin/dash"] {
                let out = try r.run(shell, ["-n", url.path])
                XCTAssertEqual(out.status, 0, "\(shell): \(out.err)\n\(String(decoding: text, as: UTF8.self))")
                XCTAssertEqual(out.err, "")
            }
        }
    }

    func testTheScriptsRunUnderEitherShell() throws {
        for shell in ["/bin/sh", "/bin/dash"] {
            let r = try rig()
            let dir = r.root.appendingPathComponent("runner dir")
            let runner = dir.appendingPathComponent("pre-push")
            try r.script(runner, String(decoding: HookScripts.runner("pre-push"), as: UTF8.self))
            // C order: capitals first, whatever the locale.
            for name in ["a last", "B first"] { try r.script(dir.appendingPathComponent("hooks.d/pre-push/\(name)"), HookRig.log(name, stdin: true)) }
            try r.script(dir.appendingPathComponent("hooks.d/pre-push/off"), HookRig.log("off"), mode: 0o644)
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("hooks.d/pre-push/__pycache__"), withIntermediateDirectories: true)
            try r.script(dir.appendingPathComponent("pre-push.orig"), HookRig.log("orig", stdin: true) + "exit 7\n")
            let out = try r.run("/bin/sh", ["-c", "printf 'one\\ntwo\\n' | \"$@\"", "sh", shell, runner.path, "an arg", "", "*"])
            XCTAssertEqual(out.status, 7, out.err)
            XCTAssertEqual(r.log, ["B first", "a last", "orig"].flatMap { ["\($0) [an arg] [] [*]", "\($0) < one", "\($0) < two"] }, shell)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: r.temp.path), [])

            // The first failure stops it, with that script's status.
            r.clearLog()
            try r.script(dir.appendingPathComponent("hooks.d/pre-push/C middle"), HookRig.log("C middle") + "exit 3\n")
            XCTAssertEqual(try r.run(shell, [runner.path]).status, 3)
            XCTAssertEqual(r.log, ["B first", "C middle"])
        }
    }

    func testTheGuardRefusesOnlyOnExitStatusOne() throws {
        let r = try rig()
        let script = r.root.appendingPathComponent("the guard")
        try r.script(script, String(decoding: HookScripts.commitGuard, as: UTF8.self))
        XCTAssertEqual(try r.run("/bin/sh", [script.path], env: ["GUARD_STATUS": "1"]).status, 0, "not in a tab")
        XCTAssertEqual(r.log, [], "and the CLI did not run")
        for variable in ["FLIGHT_DECK_SESSION_ID", "CODEX_THREAD_ID"] {
            for status in [0, 1, 2, 69, 77, 126, 127, 139] {
                let out = try r.run("/bin/sh", [script.path], env: [variable: "x", "GUARD_STATUS": "\(status)"])
                XCTAssertEqual(out.status, status == 1 ? 1 : 0, "\(variable), \(status)")
            }
        }
        XCTAssertEqual(Set(r.log), ["flightdeck [lock] [check] [--staged]"])

        // FLIGHTDECK_CLI comes first; one that is not there falls through to PATH.
        let other = r.root.appendingPathComponent("other cli")
        try r.script(other, HookRig.log("other") + "exit 1\n")
        r.clearLog()
        XCTAssertEqual(try r.run("/bin/sh", [script.path], env: ["CODEX_THREAD_ID": "x", "FLIGHTDECK_CLI": other.path]).status, 1)
        XCTAssertEqual(try r.run("/bin/sh", [script.path], env: ["CODEX_THREAD_ID": "x", "FLIGHTDECK_CLI": "/no/such/cli"]).status, 0)
        XCTAssertEqual(r.log, ["other [lock] [check] [--staged]", "flightdeck [lock] [check] [--staged]"])
        XCTAssertTrue(String(decoding: HookScripts.commitGuard, as: UTF8.self).contains("/Applications/Flight Deck.app/Contents/MacOS/flightdeck"))
    }

    func testARefusedGuardStopsTheCommitBeforeTheOtherHooks() throws {
        for shape in [HookRig.Shape.a, .e] {
            let r = try rig(shape)
            try r.apply(.cutover)
            let before = try r.git("rev-parse", "HEAD")
            XCTAssertNotEqual(try r.commit(env: ["FLIGHT_DECK_SESSION_ID": "x", "GUARD_STATUS": "1"]).status, 0)
            XCTAssertEqual(try r.git("rev-parse", "HEAD"), before)
            XCTAssertEqual(r.log, ["flightdeck [lock] [check] [--staged]"])
        }
    }
}
