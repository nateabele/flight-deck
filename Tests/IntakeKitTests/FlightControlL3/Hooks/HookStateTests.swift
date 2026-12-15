import XCTest
@testable import IntakeKit

/// Reachable states in which a hook could be lost silently. The rule each test holds to: the hook
/// still runs, or nothing is changed and the reason is reported.
final class HookStateTests: XCTestCase {
    private var rigs: [HookRig] = []
    override func tearDown() { rigs.forEach { $0.cleanUp() }; rigs = [] }

    private func rig(_ shape: HookRig.Shape? = nil) throws -> HookRig {
        let r = try HookRig()
        rigs.append(r)
        if let shape { try r.make(shape) }
        return r
    }
    /// A repository whose tracked folder is named by a relative core.hooksPath.
    private func relativeRig(_ hook: String = "pre-commit") throws -> HookRig {
        let r = try rig()
        try r.script(r.treeHooks.appendingPathComponent(hook), HookRig.log("mine"))
        try r.git("add", ".githooks")
        try r.git("commit", "-q", "-m", "hooks")
        try r.git("config", "core.hooksPath", ".githooks")
        return r
    }
    private func assertCommits(_ out: HookRig.Out, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(out.status, 0, "\(message) \(out.err)", file: file, line: line)
    }
    private func assertRefused(_ r: HookRig, _ mode: HookMode = .install, at project: URL? = nil, _ message: String = "",
                               file: StaticString = #filePath, line: UInt = #line) {
        let before = r.tree(r.root.appendingPathComponent(project?.lastPathComponent ?? r.repo.lastPathComponent))
        XCTAssertThrowsError(try r.apply(mode, at: project), message, file: file, line: line)
        let after = r.tree(r.root.appendingPathComponent(project?.lastPathComponent ?? r.repo.lastPathComponent))
        XCTAssertEqual(after, before, "\(message): something changed", file: file, line: line)
    }
    private func localHooksPaths(_ r: HookRig, at project: URL? = nil) throws -> [String] {
        let config = (project ?? r.repo).appendingPathComponent(".git/config").path
        return try r.run("/usr/bin/git", ["config", "--file", config, "--get-all", "core.hooksPath"], cwd: r.root)
            .out.split(separator: "\n").map(String.init)
    }
    private let inATab = ["FLIGHT_DECK_SESSION_ID": "x"]
    private let guardRan = "flightdeck [lock] [check] [--staged]"

    // MARK: R1, the layout

    func testAHookThatReadsItsOwnNameStillRuns() throws {
        let r = try rig()
        try r.script(r.gitHooks.appendingPathComponent("pre-commit"), "#!/bin/sh\necho \"i am ${0##*/}\" >>\"$HOOK_LOG\"\n")
        let before = r.tree(r.gitHooks)
        try r.apply(.install)
        XCTAssertEqual(r.tree(r.gitHooks), before, "the user's folder is untouched")
        assertCommits(try r.commit(env: inATab))
        XCTAssertEqual(r.log, [guardRan, "i am pre-commit"])
    }

    func testAHookThatChainsToOrigDoesNotCallItself() throws {
        let r = try rig()
        // The depth limit only keeps a failing test from running forever.
        try r.script(r.gitHooks.appendingPathComponent("pre-commit"), HookRig.log("mine") + """
        DEPTH=${DEPTH:-0}; [ "$DEPTH" -gt 4 ] && exit 9; DEPTH=$((DEPTH + 1)); export DEPTH
        next=${0%/*}/pre-commit.orig
        if [ -x "$next" ]; then exec "$next"; fi

        """)
        try r.apply(.install)
        assertCommits(try r.commit())
        XCTAssertEqual(r.log, ["mine"])
    }

    /// Husky 9: core.hooksPath is an ignored folder whose one-line scripts find the real hook by name.
    func testHuskyStillRuns() throws {
        let r = try rig()
        let husky = r.repo.appendingPathComponent(".husky")
        try r.script(husky.appendingPathComponent("_/h"), """
        #!/usr/bin/env sh
        n=$(basename "$0")
        s=$(dirname "$(dirname "$0")")/$n
        [ ! -f "$s" ] && exit 0
        sh -e "$s" "$@"
        exit $?

        """, mode: 0o644)
        for hook in ["pre-commit", "commit-msg"] { try r.script(husky.appendingPathComponent("_/\(hook)"), "#!/usr/bin/env sh\n. \"$(dirname \"$0\")/h\"\n") }
        try r.script(husky.appendingPathComponent("_/.gitignore"), "*\n", mode: 0o644)
        try r.script(husky.appendingPathComponent("pre-commit"), "echo husky-pre-commit >>\"$HOOK_LOG\"\n", mode: 0o644)
        try r.git("add", ".husky")
        try r.git("commit", "-q", "-m", "husky")
        try r.git("config", "core.hooksPath", ".husky/_")
        try r.apply(.install)
        assertCommits(try r.commit(env: inATab))
        XCTAssertEqual(r.log, [guardRan, "husky-pre-commit"])
        try r.apply(.remove)
        XCTAssertEqual(try localHooksPaths(r), [".husky/_"])
    }

    func testTwoHooksOfTheUsersAreBothLeftAsTheyWere() throws {
        let r = try rig()
        try r.script(r.gitHooks.appendingPathComponent("pre-commit"), HookRig.log("mine"))
        try r.script(r.gitHooks.appendingPathComponent("pre-commit.orig"), HookRig.log("older"))
        let before = r.tree(r.gitHooks)
        try r.apply(.install)
        assertCommits(try r.commit(env: inATab))
        XCTAssertEqual(r.log, [guardRan, "mine"], ".orig did not run before, so it does not now")
        try r.apply(.remove)
        XCTAssertEqual(r.tree(r.gitHooks), before)
    }

    /// Someone turned the hook off by renaming it.
    func testAnOrigWithNoHookStaysOff() throws {
        let r = try rig()
        try r.script(r.gitHooks.appendingPathComponent("pre-commit.orig"), HookRig.log("off"))
        try r.apply(.install)
        assertCommits(try r.commit(env: inATab))
        XCTAssertEqual(r.log, [guardRan])
    }

    // MARK: C1, the executable bit

    func testAnIdenticalOrigThatIsNotExecutableDoesNotStopTheHook() throws {
        let r = try rig()
        try r.script(r.gitHooks.appendingPathComponent("pre-commit"), HookRig.scan)
        try r.script(r.gitHooks.appendingPathComponent("pre-commit.orig"), HookRig.scan, mode: 0o644)
        try r.apply(.install)
        assertCommits(try r.commit())
        XCTAssertEqual(r.logged("gitleaks"), 1)
        XCTAssertNotEqual(try r.commit(env: ["SCAN_STATUS": "1"]).status, 0)
    }

    /// The old runner fails on an `.orig` it cannot run, so the push or commit is refused. It must not
    /// become one that goes through unchecked.
    func testAnOrigTheOldRunnerCannotRunIsNotSilentlyDropped() throws {
        let c = try rig(.c)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: c.gitHooks.appendingPathComponent("pre-push.orig").path)
        XCTAssertNotEqual(try c.push().out.status, 0, "as it is today")
        try c.apply(.cutover)
        XCTAssertNotEqual(try c.push().out.status, 0)

        let e = try rig(.e)
        try e.script(e.gitHooks.appendingPathComponent("pre-commit.orig"), HookRig.scan, mode: 0o644)
        XCTAssertNotEqual(try e.commit().status, 0, "as it is today")
        try e.apply(.cutover)
        XCTAssertNotEqual(try e.commit().status, 0)
    }

    // MARK: C3, a repository that moved

    func testAMovedRepositoryIsRepaired() throws {
        let r = try relativeRig()
        try r.apply(.install)
        let moved = r.root.appendingPathComponent("moved here")
        try FileManager.default.moveItem(at: r.repo, to: moved)
        XCTAssertFalse(r.hooks(at: moved).status().guardInstalled)
        try r.apply(.install, at: moved)
        XCTAssertEqual(try localHooksPaths(r, at: moved), [moved.path + "/.git/flight-deck-hooks"])
        assertCommits(try r.commit(at: moved, env: inATab))
        XCTAssertEqual(r.log, [guardRan, "mine"])
        XCTAssertTrue(r.hooks(at: moved).status().guardInstalled)
        XCTAssertTrue(try r.plan(.install, at: moved).changesNothing)
        try r.apply(.remove, at: moved)
        XCTAssertEqual(try localHooksPaths(r, at: moved), [".githooks"], "what the user had, not the dead path")
    }

    /// The copy must not run the first one's hooks, and the first must be untouched.
    func testACopiedRepositoryIsRepaired() throws {
        let r = try relativeRig()
        try r.apply(.install)
        let copy = r.root.appendingPathComponent("a copy")
        try FileManager.default.copyItem(at: r.repo, to: copy)
        let first = r.tree(r.repo)
        try r.apply(.install, at: copy)
        XCTAssertEqual(try localHooksPaths(r, at: copy), [copy.path + "/.git/flight-deck-hooks"])
        assertCommits(try r.commit(at: copy, env: inATab))
        XCTAssertEqual(r.log, [guardRan, "mine"], "each once")
        XCTAssertEqual(r.tree(r.repo), first)
        try r.apply(.remove, at: copy)
        XCTAssertEqual(try localHooksPaths(r, at: copy), [".githooks"])
    }

    /// Project A's path is absolute. Its folder is not where it was, so there is nowhere to pass to.
    func testAMovedRepositoryWhoseFolderIsGoneIsRefused() throws {
        let r = try rig(.a)
        try r.apply(.cutover)
        let moved = r.root.appendingPathComponent("moved here")
        try FileManager.default.moveItem(at: r.repo, to: moved)
        assertRefused(r, .install, at: moved)
        assertRefused(r, .cutover, at: moved)
    }

    func testAMissingHooksFolderIsRefused() throws {
        for path in [".nowhere", "/no/such/folder", "/dev/null"] {
            let r = try rig()
            try r.git("config", "core.hooksPath", path)
            assertRefused(r, .install, path)
        }
    }

    func testADispatcherIsNeverPointedAtItself() throws {
        let r = try rig(.a)
        try r.apply(.cutover)
        try r.script(r.dispatcher.appendingPathComponent("original"), r.dispatcher.path + "\n", mode: 0o644)
        assertRefused(r)
        assertCommits(try r.commit())
        XCTAssertEqual(r.logged("gitleaks"), 1)

        // Another repository's, named for every repository.
        let other = try rig()
        try other.git("config", "--global", "core.hooksPath", r.dispatcher.path)
        assertRefused(other)
    }

    // MARK: I1, a plan that is out of date

    func testAHookEditedAfterThePlanIsKept() throws {
        let edit = HookRig.log("edited")
        for (shape, name) in [(HookRig.Shape.c, "pre-commit"), (.c, "pre-push"), (.c, "pre-push.orig"), (.a, "pre-commit"), (.a, "pre-push"), (.a, "pre-commit.orig")] {
            let r = try rig(shape)
            let file = (shape == .a ? r.treeHooks : r.gitHooks).appendingPathComponent(name)
            let plan = try r.plan(.cutover)
            try r.script(file, edit)
            XCTAssertThrowsError(try r.hooks().apply(plan, backup: r.backup), "\(shape) \(name)")
            XCTAssertEqual(r.text(file), edit, "\(shape) \(name)")
        }
    }

    func testAHookAddedAfterThePlanIsKept() throws {
        let r = try rig()
        let plan = try r.plan(.install)
        let hook = r.gitHooks.appendingPathComponent("pre-commit")
        try r.script(hook, HookRig.log("mine"))
        XCTAssertThrowsError(try r.hooks().apply(plan, backup: r.backup))
        XCTAssertEqual(r.text(hook), HookRig.log("mine"))
        assertCommits(try r.commit())
        XCTAssertEqual(r.log, ["mine"])
    }

    func testAModeChangedAfterThePlanStopsIt() throws {
        let r = try rig(.c)
        let plan = try r.plan(.cutover)
        let orig = r.gitHooks.appendingPathComponent("pre-push.orig")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: orig.path)
        XCTAssertThrowsError(try r.hooks().apply(plan, backup: r.backup))
        XCTAssertTrue(r.exists(orig))
    }

    func testAHooksPathSetAfterThePlanIsKept() throws {
        let r = try rig(.a)
        let plan = try r.plan(.cutover)
        let other = r.root.appendingPathComponent("other hooks")
        try r.script(other.appendingPathComponent("pre-commit"), HookRig.log("other"))
        try r.git("config", "core.hooksPath", other.path)
        XCTAssertThrowsError(try r.hooks().apply(plan, backup: r.backup))
        XCTAssertEqual(try localHooksPaths(r), [other.path])
        assertCommits(try r.commit())
        XCTAssertEqual(r.log, ["other"])

        // And at Remove.
        let a = try rig(.a)
        try a.apply(.cutover)
        let remove = try a.plan(.remove)
        try a.git("config", "core.hooksPath", other.path)
        XCTAssertThrowsError(try a.hooks().apply(remove, backup: a.backup))
        XCTAssertEqual(try localHooksPaths(a), [other.path])
    }

    /// git's copy changed: what the plan would restore is not what it checked.
    func testATrackedHookStagedAfterThePlanIsNotRestored() throws {
        let r = try rig(.a)
        let plan = try r.plan(.cutover)
        let hook = r.treeHooks.appendingPathComponent("pre-commit"), runner = try XCTUnwrap(r.text(hook))
        try r.git("add", ".githooks/pre-commit")
        XCTAssertThrowsError(try r.hooks().apply(plan, backup: r.backup))
        XCTAssertEqual(r.text(hook), runner)
        XCTAssertTrue(r.exists(r.treeHooks.appendingPathComponent("pre-commit.orig")))
        r.clearLog()
        assertCommits(try r.commit())
        XCTAssertEqual(r.logged("gitleaks"), 1)
    }

    // MARK: I2, another tool's hook in Flight Deck's folder

    func testAHookAnotherToolInstalledIsKeptAndStillRuns() throws {
        let r = try rig(.a)
        try r.apply(.cutover)
        let hook = r.dispatcher.appendingPathComponent("pre-push")
        try r.script(hook, HookRig.log("tool"))
        let plan = try r.plan(.cutover)
        XCTAssertTrue(plan.steps.contains { if case .leave(hook, _) = $0 { true } else { false } }, "\(plan.lines)")
        XCTAssertTrue(plan.changesNothing)
        try r.apply(.cutover)
        XCTAssertEqual(r.text(hook), HookRig.log("tool"))
        XCTAssertEqual(try r.push().out.status, 0)
        XCTAssertEqual(r.logged("tool"), 1)
        // Remove must not turn it off either.
        try r.apply(.remove)
        r.clearLog()
        XCTAssertEqual(try r.push().out.status, 0)
        XCTAssertEqual(r.logged("tool"), 1)
        assertCommits(try r.commit(env: inATab))
        XCTAssertEqual(r.logged("gitleaks"), 1)
        XCTAssertEqual(r.logged("flightdeck"), 0, "but the guard is out")
    }

    /// Left over from before: pointing git at it would turn the repository's own hook off.
    func testAnotherToolsHookStopsAnInstallThatWouldTurnItOn() throws {
        let r = try rig(.a)
        try r.script(r.dispatcher.appendingPathComponent("pre-commit"), HookRig.log("tool"))
        assertRefused(r, .cutover)
        r.clearLog()
        assertCommits(try r.commit())
        XCTAssertEqual(r.logged("gitleaks"), 1)
    }

    // MARK: I3, `original`

    func testOriginalSaysUnsetInWords() throws {
        let r = try rig()
        let shared = r.root.appendingPathComponent("shared")
        try r.script(shared.appendingPathComponent("pre-commit"), HookRig.log("shared"))
        try r.git("config", "--global", "core.hooksPath", shared.path)
        try r.apply(.install)
        XCTAssertNotEqual(r.text(r.dispatcher.appendingPathComponent("original"))?.trimmingCharacters(in: .whitespacesAndNewlines), "")
        try r.apply(.remove)
        XCTAssertEqual(try localHooksPaths(r), [])
    }

    func testATrailingNewlineInOriginalIsNotPartOfThePath() throws {
        for end in ["", "\n"] {
            let r = try rig(.a)
            try r.apply(.cutover)
            try r.script(r.dispatcher.appendingPathComponent("original"), r.treeHooks.path + end, mode: 0o644)
            XCTAssertTrue(try r.plan(.cutover).changesNothing)
            assertCommits(try r.commit())
            XCTAssertEqual(r.logged("gitleaks"), 1)
            try r.apply(.remove)
            XCTAssertEqual(try localHooksPaths(r), [r.treeHooks.path])
            assertCommits(try r.commit())
            XCTAssertEqual(r.logged("gitleaks"), 2)
        }
    }

    /// Install is refused; Remove takes the guard out and leaves the scripts passing hooks through. One
    /// that names a folder is put back, there or not: see N3.
    func testAnOriginalThatCannotBeUsedIsRefused() throws {
        for bad in [nil, "", "\n"] as [String?] {
            let r = try rig(.a)
            try r.apply(.cutover)
            let original = r.dispatcher.appendingPathComponent("original")
            if let bad { try r.script(original, bad, mode: 0o644) } else { try FileManager.default.removeItem(at: original) }
            assertRefused(r, .install, "\(bad ?? "missing")")
            assertRefused(r, .cutover, "\(bad ?? "missing")")
            try r.apply(.remove)
            XCTAssertEqual(try localHooksPaths(r), [r.dispatcher.path], "\(bad ?? "missing")")
            assertCommits(try r.commit(env: inATab))
            XCTAssertEqual(r.log, ["gitleaks [git] [--pre-commit] [--staged] [.]"], "\(bad ?? "missing")")
        }
    }

    func testAnOriginalWhoseFolderIsMissingStopsInstallAndNotRemove() throws {
        let r = try rig(.a)
        try r.apply(.cutover)
        try r.script(r.dispatcher.appendingPathComponent("original"), "/no/such/folder\n", mode: 0o644)
        assertRefused(r, .install)
        assertRefused(r, .cutover)
        try r.apply(.remove)
        XCTAssertEqual(try localHooksPaths(r), ["/no/such/folder"])
    }

    // MARK: I4, backups

    /// A nearly full APFS disk, where a copy that fails leaves an empty file with the right name and mode.
    func testABackupThatFailsChangesNothingAndLeavesNoCopy() throws {
        let r = try rig()
        let hook = r.gitHooks.appendingPathComponent("pre-commit")
        let body = HookRig.runner("pre-commit", dir: r.gitHooks, passArguments: false) + "# " + String(repeating: "x", count: 600_000) + "\n"
        try r.script(hook, body)
        let image = r.root.appendingPathComponent("small.dmg"), mount = r.root.appendingPathComponent("small")
        guard try r.run("/usr/bin/hdiutil", ["create", "-quiet", "-size", "20m", "-fs", "APFS", "-volname", "small", image.path], cwd: r.root).status == 0,
              try r.run("/usr/bin/hdiutil", ["attach", "-quiet", "-nobrowse", "-mountpoint", mount.path, image.path], cwd: r.root).status == 0 else {
            throw XCTSkip("no disk image here")
        }
        defer { _ = try? r.run("/usr/bin/hdiutil", ["detach", "-quiet", "-force", mount.path], cwd: r.root) }
        // Full but for room to start a copy, with the folders already there.
        let backup = mount.appendingPathComponent("backup")
        try FileManager.default.createDirectory(atPath: backup.path + r.gitHooks.path, withIntermediateDirectories: true)
        _ = try r.run("/bin/dd", ["if=/dev/zero", "of=\(mount.path)/room", "bs=1k", "count=100"], cwd: r.root)
        _ = try r.run("/bin/dd", ["if=/dev/zero", "of=\(mount.path)/filler", "bs=1k", "count=30000"], cwd: r.root)
        _ = try r.run("/bin/dd", ["if=/dev/zero", "of=\(mount.path)/filler 2", "bs=512", "count=3000"], cwd: r.root)
        try FileManager.default.removeItem(at: mount.appendingPathComponent("room"))

        let known: Set = [AgentMailHooks.digest(Data(body.utf8), hooksDir: r.gitHooks)]
        let plan = HookPlan.make(try r.hooks().facts(), mode: .cutover, knownRunners: known)
        XCTAssertThrowsError(try r.hooks().apply(plan, backup: backup))
        XCTAssertEqual(r.text(hook), body)
        let left = r.tree(backup).filter { $0.value != "dir" }
        XCTAssertEqual(left.keys.sorted(), [], "no partial copy")
    }

    func testABackupFolderThatCannotBeMadeChangesNothing() throws {
        let r = try rig(.a)
        try "a file".write(to: r.backup, atomically: true, encoding: .utf8)
        let before = r.tree(r.treeHooks), config = try localHooksPaths(r)
        XCTAssertThrowsError(try r.apply(.cutover))
        XCTAssertEqual(r.tree(r.treeHooks), before)
        XCTAssertEqual(try localHooksPaths(r), config)
    }

    // MARK: I5, a runner whose `.orig` goes while it runs

    private func runner(_ r: HookRig, orig: Bool, during: String) throws -> (dir: URL, out: HookRig.Out) {
        let dir = r.root.appendingPathComponent("runner dir")
        try r.script(dir.appendingPathComponent("pre-commit"), String(decoding: HookScripts.runner("pre-commit"), as: UTF8.self))
        if orig { try r.script(dir.appendingPathComponent("pre-commit.orig"), HookRig.log("mine") + "exit 4\n") }
        try r.script(dir.appendingPathComponent("hooks.d/pre-commit/10-change"), "#!/bin/sh\ncd \"${0%/*}/../..\" || exit 9\n\(during)\n")
        return (dir, try r.run("/bin/sh", [dir.appendingPathComponent("pre-commit").path]))
    }

    func testARunnerThatLosesItsOrigFails() throws {
        let gone = try rig()
        XCTAssertNotEqual(try runner(gone, orig: true, during: "rm -f pre-commit.orig").out.status, 0)
        let both = try rig()
        XCTAssertNotEqual(try runner(both, orig: true, during: "rm -f pre-commit.orig pre-commit").out.status, 0)
        XCTAssertEqual(gone.log + both.log, [])
    }

    func testARunnerRunsTheHookThatReplacedIt() throws {
        let r = try rig()
        XCTAssertEqual(try runner(r, orig: true, during: "mv -f pre-commit.orig pre-commit").out.status, 4)
        XCTAssertEqual(r.log, ["mine"])

        // Remove got to `.orig` before the runner had looked for it.
        let early = try rig()
        let hook = HookRig.log("mine") + "exit 4\n"
        try early.script(early.root.appendingPathComponent("put back"), hook)
        XCTAssertEqual(try runner(early, orig: false, during: "mv -f '../put back' pre-commit").out.status, 4)
        XCTAssertEqual(early.log, ["mine"])

        // Taken out, with nothing to put back.
        let none = try rig()
        XCTAssertEqual(try runner(none, orig: false, during: "rm -f pre-commit").out.status, 0)
    }

    // MARK: P1, a relative folder and a new worktree

    /// git runs the copy in the checkout that `worktree add` ran in, whatever the new one has.
    func testANewWorktreeRunsTheSamePostCheckoutAsWithoutFlightDeck() throws {
        for branch in ["none", "different"] {
            let r = try rig()
            try r.git("branch", "none")
            try r.script(r.treeHooks.appendingPathComponent("post-checkout"), HookRig.log("different"))
            try r.git("add", ".githooks")
            try r.git("commit", "-q", "-m", "one")
            try r.git("branch", "different")
            try r.script(r.treeHooks.appendingPathComponent("post-checkout"), HookRig.log("main"))
            try r.git("commit", "-q", "-a", "-m", "two")
            try r.git("config", "core.hooksPath", ".githooks")

            func add(_ name: String) throws -> [String] {
                r.clearLog()
                let tree = r.root.appendingPathComponent(name)
                try r.git("worktree", "add", "-q", "--detach", tree.path, branch)
                // An ordinary checkout there runs its own copy.
                try r.git("checkout", "-q", "--detach", "main", at: tree)
                try r.git("checkout", "-q", "--detach", "different", at: tree)
                return r.log
            }
            let without = try add("without")
            try r.apply(.install)
            XCTAssertEqual(try add("with"), without, branch)
            XCTAssertTrue(without.first?.hasPrefix("main [000000") == true, "\(without)")
        }
    }

    // MARK: N1, a runner that another tool renamed

    /// What `pre-commit install`, lefthook and others do: keep the hook they find under another name, and
    /// run it from their own.
    private func takeOver(_ r: HookRig, _ hook: String, as name: String) throws {
        let file = r.gitHooks.appendingPathComponent(hook)
        try FileManager.default.moveItem(at: file, to: r.gitHooks.appendingPathComponent(name))
        // The depth limit only keeps a failing test from running forever.
        try r.script(file, HookRig.log("tool") + """
        DEPTH=${DEPTH:-0}; [ "$DEPTH" -gt 4 ] && exit 9; DEPTH=$((DEPTH + 1)); export DEPTH
        exec "${0%/*}/\(name)" "$@"

        """)
    }

    func testARenamedRunnerStillRunsItsScripts() throws {
        for name in ["pre-commit.legacy", "pre-commit.old", "pre-commit.orig"] {
            let r = try rig(.e)
            try r.apply(.cutover)
            try takeOver(r, "pre-commit", as: name)
            func check(_ at: String) throws {
                r.clearLog()
                assertCommits(try r.commit(env: inATab), "\(name) \(at)")
                XCTAssertEqual(r.logged("tool"), 1, "\(name) \(at): \(r.log)")
                XCTAssertEqual(r.logged("br"), 1, "\(name) \(at): \(r.log)")
                XCTAssertTrue(r.log.contains(guardRan), "\(name) \(at): \(r.log)")
                XCTAssertNotEqual(try r.commit(env: inATab.merging(["GUARD_STATUS": "1"]) { $1 }).status, 0, "\(name) \(at)")
            }
            try check("before a plan")
            // The next plan says so, and changes nothing that runs.
            let runner = r.gitHooks.appendingPathComponent(name)
            let before = r.tree(r.gitHooks)
            for mode in [HookMode.cutover, .install, .remove] {
                XCTAssertTrue(try r.plan(mode).lines.contains { $0.hasPrefix("leave \(runner.path): Flight Deck's runner") }, "\(name): \(mode)")
            }
            for n in 0...(try r.plan(.cutover).steps.count) {
                try r.apply(.cutover, stopAfter: n)
                if n % 6 == 0 { try check("after \(n)") }
            }
            try r.apply(.cutover)
            try check("after a plan")
            XCTAssertEqual(r.tree(r.gitHooks), before)
            XCTAssertTrue(try r.plan(.cutover).changesNothing)
            XCTAssertTrue(r.hooks().status().guardInstalled)

            try r.apply(.remove)
            r.clearLog()
            assertCommits(try r.commit(env: inATab))
            XCTAssertEqual(r.log, ["tool", "br [sync] [--flush-only]"], "\(name) after Remove")
        }
    }

    func testARenamedPushRunnerStillPassesArgumentsAndInput() throws {
        let r = try rig(.c)
        try r.script(r.gitHooks.appendingPathComponent("hooks.d/pre-push/70-mine"), HookRig.log("mine", stdin: true))
        try r.apply(.cutover)
        try takeOver(r, "pre-push", as: "pre-push.legacy")
        for _ in 0..<2 {
            r.clearLog()
            let push = try r.push()
            XCTAssertEqual(push.out.status, 0, push.out.err)
            for name in ["mine", "git-lfs"] {
                XCTAssertTrue(r.log.contains { $0.hasPrefix("\(name) [") && $0.hasSuffix("[\(push.name)] [\(push.path)]") }, "\(r.log)")
                XCTAssertEqual(r.log.filter { $0.hasPrefix("\(name) < HEAD ") }.count, 1, "\(r.log)")
            }
            XCTAssertTrue(try r.plan(.cutover).lines.contains { $0.hasPrefix("leave \(r.gitHooks.path)/pre-push.legacy: Flight Deck's runner") })
            try r.apply(.cutover)
        }
    }

    /// Installed again after the cutover, the old tool keeps Flight Deck's runner as `.orig`.
    func testTheOldToolInstalledAgainOverTheRunner() throws {
        let r = try rig(.e)
        try r.apply(.cutover)
        let hook = r.gitHooks.appendingPathComponent("pre-commit"), orig = r.gitHooks.appendingPathComponent("pre-commit.orig")
        try FileManager.default.moveItem(at: hook, to: orig)
        try r.installRunner(r.gitHooks)
        func runs(_ at: String) throws {
            r.clearLog()
            assertCommits(try r.commit(env: inATab), at)
            XCTAssertGreaterThan(r.logged("br"), 0, "\(at): \(r.log)")
            XCTAssertGreaterThan(r.logged("flightdeck"), 0, "\(at): \(r.log)")
        }
        try runs("as it is")
        for n in 0...(try r.plan(.cutover).steps.count) {
            try r.apply(.cutover, stopAfter: n)
            try runs("after \(n)")
        }
        try r.apply(.cutover)
        XCTAssertFalse(r.exists(orig), "it is Flight Deck's own, not a hook to keep")
        XCTAssertTrue(try r.plan(.cutover).changesNothing)
        r.clearLog()
        assertCommits(try r.commit(env: inATab))
        XCTAssertEqual(r.log, [guardRan, "br [sync] [--flush-only]"], "each once")

        // Remove must not put Flight Deck's runner back as if it were the user's.
        try FileManager.default.copyItem(at: hook, to: orig)
        try FileManager.default.removeItem(at: r.gitHooks.appendingPathComponent("hooks.d/pre-commit/60-beads-sync.sh"))
        try r.apply(.remove)
        XCTAssertFalse(r.exists(hook))
        XCTAssertFalse(r.exists(orig))
    }

    // MARK: N3 and N4, Remove when the hooks folder is not there

    /// On a branch without the folder. Remove must not leave git pointed at Flight Deck's.
    func testRemoveOnABranchWithoutTheHooksFolder() throws {
        let r = try rig()
        try r.git("branch", "without")
        try r.script(r.treeHooks.appendingPathComponent("pre-commit"), HookRig.scan)
        try r.git("add", ".githooks")
        try r.git("commit", "-q", "-m", "hooks")
        try r.git("config", "core.hooksPath", ".githooks")
        try r.apply(.install)
        try r.git("checkout", "-q", "without")
        assertRefused(r)
        let lines = try r.apply(.remove)
        XCTAssertTrue(lines.contains("set core.hooksPath to .githooks"), "\(lines)")
        XCTAssertFalse(lines.contains { $0.contains("not known") }, "\(lines)")
        XCTAssertEqual(try localHooksPaths(r), [".githooks"])
        // The leftover folder is deleted by hand, and the branch with the hooks comes back.
        try FileManager.default.removeItem(at: r.dispatcher)
        try r.git("checkout", "-q", "main")
        assertCommits(try r.commit())
        XCTAssertEqual(r.logged("gitleaks"), 1)
    }

    /// git runs nothing here, and the report must not say that hooks are passed through.
    func testWhatRemoveSaysOfAMovedRepositoryIsTrue() throws {
        let r = try rig(.a)
        try r.apply(.cutover)
        let moved = r.root.appendingPathComponent("moved here")
        try FileManager.default.moveItem(at: r.repo, to: moved)
        assertCommits(try r.commit(at: moved))
        XCTAssertEqual(r.log, [], "git runs no hooks here now")
        let refusal = try r.plan(.install, at: moved).lines.joined()
        XCTAssertTrue(refusal.contains("git runs no hooks"), refusal)

        let lines = try r.apply(.remove, at: moved)
        XCTAssertEqual(try localHooksPaths(r, at: moved), [r.treeHooks.path], "as it was before Flight Deck")
        XCTAssertFalse(lines.contains { $0.contains("passes hooks through") }, "\(lines)")
        XCTAssertTrue(lines.contains { $0.contains("\(r.treeHooks.path), which is not there, so git runs no hooks") }, "\(lines)")

        // With `original` lost as well, that is all that can be said.
        let l = try rig(.a)
        try l.apply(.cutover)
        try FileManager.default.removeItem(at: l.dispatcher.appendingPathComponent("original"))
        let gone = l.root.appendingPathComponent("moved here")
        try FileManager.default.moveItem(at: l.repo, to: gone)
        let said = try l.apply(.remove, at: gone)
        XCTAssertFalse(said.contains { $0.contains("passes hooks through") }, "\(said)")
        XCTAssertTrue(said.contains { $0.contains("git runs no hooks") }, "\(said)")
    }

    // MARK: N2, a moved repository

    /// What Task 16 relies on at launch: not installed, a plan that changes something, and it is the repair.
    func testInstallIsTheRepairForAMovedRepository() throws {
        for keepFirst in [false, true] {
            let r = try rig()
            try r.script(r.gitHooks.appendingPathComponent("pre-commit"), HookRig.log("mine"))
            try r.apply(.install)
            let moved = r.root.appendingPathComponent("moved here")
            if keepFirst { try FileManager.default.copyItem(at: r.repo, to: moved) } else { try FileManager.default.moveItem(at: r.repo, to: moved) }
            XCTAssertFalse(r.hooks(at: moved).status().guardInstalled)
            let plan = try r.plan(.install, at: moved)
            XCTAssertFalse(plan.changesNothing)
            XCTAssertNil(plan.refusal)
            try r.apply(.install, at: moved)
            XCTAssertTrue(r.hooks(at: moved).status().guardInstalled)
            assertCommits(try r.commit(at: moved, env: inATab))
            XCTAssertEqual(r.log, [guardRan, "mine"])
            try r.apply(.remove, at: moved)
            XCTAssertEqual(try localHooksPaths(r, at: moved), [])
        }
    }

    // MARK: The rest

    /// Not being able to tell is not the same as nothing running.
    func testARunnerThatCannotBeRuledOutCountsAsRunning() {
        let hook = URL(fileURLWithPath: "/r/.git/hooks/pre-commit")
        func done(_ processes: [AgentMailHooks.Candidate]?) -> Bool { AgentMailHooks.waitForRunner(at: hook, until: Date(), processes: { processes }) }
        XCTAssertTrue(done([]))
        XCTAssertFalse(done(nil), "the list could not be read")
        // Process 1 is another user's, so its arguments cannot be read.
        XCTAssertFalse(done([.init(pid: 1, name: "Python")]))
        XCTAssertFalse(done([.init(pid: 1, name: "env")]))
        XCTAssertTrue(done([.init(pid: 1, name: "launchd")]), "it could not be the runner")
        XCTAssertTrue(done([.init(pid: 1 << 30, name: "python3")]), "it has gone")
        XCTAssertTrue(AgentMailHooks.processes()?.contains { $0.pid == getpid() } == true)
    }

    /// The guard went in place; then the user set core.hooksPath.
    func testRemoveFindsAGuardThatGitNoLongerLooksAt() throws {
        let r = try rig(.e)
        try r.apply(.cutover)
        try r.script(r.treeHooks.appendingPathComponent("pre-commit"), HookRig.log("mine"))
        try r.git("config", "core.hooksPath", ".githooks")
        XCTAssertFalse(r.hooks().status().guardInstalled)
        try r.apply(.remove)
        XCTAssertFalse(r.exists(r.gitHooks.appendingPathComponent(HookScripts.guardPath)))
        XCTAssertTrue(try r.plan(.remove).changesNothing)
    }

    func testRemoveTakesOutOnlyFlightDecksValue() throws {
        let r = try rig()
        let shared = r.root.appendingPathComponent("shared")
        try r.script(shared.appendingPathComponent("pre-commit"), HookRig.log("shared"))
        try r.git("config", "--global", "core.hooksPath", shared.path)
        try r.apply(.install)
        // The user's own value ahead of ours; ours still wins.
        try r.git("config", "core.hooksPath", shared.path)
        try r.git("config", "--add", "core.hooksPath", r.dispatcher.path)
        try r.apply(.remove)
        XCTAssertEqual(try localHooksPaths(r), [shared.path])
        assertCommits(try r.commit(env: inATab))
        XCTAssertEqual(r.log, ["shared"])
    }

    func testAnIncludedConfigThatOverridesOursIsUndone() throws {
        let r = try rig()
        let theirs = r.root.appendingPathComponent("theirs")
        try r.script(theirs.appendingPathComponent("pre-commit"), HookRig.log("theirs"))
        try "[core]\n\thooksPath = \"\(theirs.path)\"\n".write(to: r.root.appendingPathComponent("extra"), atomically: true, encoding: .utf8)
        try r.git("config", "include.path", r.root.appendingPathComponent("extra").path)
        let config = r.text(r.repo.appendingPathComponent(".git/config"))
        XCTAssertThrowsError(try r.apply(.install))
        XCTAssertEqual(r.text(r.repo.appendingPathComponent(".git/config")), config)
        assertCommits(try r.commit())
        XCTAssertEqual(r.log, ["theirs"])
    }

    func testStatusIsFalseWhenTheGuardCannotRun() throws {
        func broken(_ shape: HookRig.Shape, _ change: (HookRig) throws -> Void) throws -> Bool {
            let r = try rig(shape)
            try r.apply(.cutover)
            XCTAssertTrue(r.hooks().status().guardInstalled)
            try change(r)
            return r.hooks().status().guardInstalled
        }
        XCTAssertFalse(try broken(.a) { try $0.script($0.dispatcher.appendingPathComponent("pre-commit"), HookRig.log("tool")) })
        XCTAssertFalse(try broken(.a) { try $0.script($0.dispatcher.appendingPathComponent(HookScripts.guardPath), "#!/bin/sh\nexit 0\n") })
        XCTAssertFalse(try broken(.e) { try $0.script($0.gitHooks.appendingPathComponent(HookScripts.guardPath), "#!/bin/sh\nexit 0\n") })
        XCTAssertFalse(try broken(.e) { try $0.script($0.gitHooks.appendingPathComponent("pre-commit"), "#!/bin/sh\n# Not the mcp-agent-mail chain-runner.\n") })
        let mentions = String(decoding: HookScripts.runner("pre-commit"), as: UTF8.self).split(separator: "\n").prefix(2).joined(separator: "\n") + "\nexit 0\n"
        XCTAssertFalse(try broken(.e) { try $0.script($0.gitHooks.appendingPathComponent("pre-commit"), mentions) })
    }

    /// A user's hook that starts like the runner is still the user's.
    func testAHookThatStartsLikeTheRunnerIsNotReplaced() throws {
        let r = try rig()
        let mine = String(decoding: HookScripts.runner("pre-commit"), as: UTF8.self).split(separator: "\n").prefix(2).joined(separator: "\n")
            + "\necho mine >>\"$HOOK_LOG\"\n"
        try r.script(r.gitHooks.appendingPathComponent("pre-commit"), mine)
        try r.apply(.install)
        XCTAssertEqual(r.text(r.gitHooks.appendingPathComponent("pre-commit")), mine)
        assertCommits(try r.commit())
        XCTAssertEqual(r.log, ["mine"])
    }

    func testRemoveIsNeverBlocked() throws {
        // A worktree's own path, set after the install.
        let a = try rig(.a)
        try a.apply(.cutover)
        try a.git("config", "extensions.worktreeConfig", "true")
        try a.git("config", "--worktree", "core.hooksPath", a.treeHooks.path)
        assertRefused(a)
        try a.apply(.remove)
        XCTAssertEqual(try localHooksPaths(a), [a.treeHooks.path])
        XCTAssertFalse(a.exists(a.dispatcher.appendingPathComponent(HookScripts.guardPath)))

        // Two hooks of the user's, where the runner was.
        let e = try rig(.e)
        try e.apply(.cutover)
        let hook = e.gitHooks.appendingPathComponent("pre-commit"), orig = e.gitHooks.appendingPathComponent("pre-commit.orig")
        try e.script(hook, HookRig.log("mine"))
        try e.script(orig, HookRig.log("older"))
        try e.apply(.remove)
        XCTAssertEqual(e.text(hook), HookRig.log("mine"))
        XCTAssertEqual(e.text(orig), HookRig.log("older"))
        XCTAssertFalse(e.exists(e.gitHooks.appendingPathComponent(HookScripts.guardPath)))
    }

    func testAHooksFolderOutsideTheRepositoryIsNeverWritten() throws {
        let r = try rig()
        let shared = r.root.appendingPathComponent("shared")
        try r.installRunner(shared)
        try r.script(shared.appendingPathComponent("pre-push.orig"), HookRig.lfs)
        try r.git("config", "--global", "core.hooksPath", shared.path)
        let before = r.tree(shared)
        let plan = try r.plan(.cutover)
        XCTAssertTrue(plan.lines.contains { $0.hasPrefix("leave \(shared.path):") }, "\(plan.lines)")
        try r.apply(.cutover)
        XCTAssertEqual(r.tree(shared), before)
        XCTAssertTrue(try r.plan(.cutover).changesNothing)
        try r.apply(.remove)
        XCTAssertEqual(r.tree(shared), before)

        // Inside, but with its scripts folder linked to somewhere else.
        let l = try rig()
        let linked = l.root.appendingPathComponent("linked")
        try l.script(linked.appendingPathComponent("pre-commit/50-agent-mail.py"), HookRig.log("theirs"))
        try FileManager.default.createSymbolicLink(atPath: l.gitHooks.appendingPathComponent("hooks.d").path, withDestinationPath: linked.path)
        let was = l.tree(linked)
        try l.apply(.cutover)
        XCTAssertEqual(l.tree(linked), was)
        assertCommits(try l.commit(env: inATab))
        XCTAssertEqual(l.log, [guardRan])
    }
}
