import XCTest
@testable import IntakeKit

/// The planner alone: facts in, steps out. `HookShapeTests` proves the steps on real git.
final class HookPlanTests: XCTestCase {
    private let repo = URL(fileURLWithPath: "/r")
    private var git: URL { repo.appendingPathComponent(".git") }
    private let scan = Data(HookRig.scan.utf8)
    private let lfs = Data(HookRig.lfs.utf8)
    private let check = Data("#!/usr/bin/env python3\n# mcp-agent-mail guard plugin (pre-commit)\n".utf8)

    private func runner(_ hook: String, _ dir: URL) -> Data { Data(HookRig.runner(hook, dir: dir, passArguments: false).utf8) }
    private func known(_ dir: URL) -> Set<String> {
        Set(["pre-commit", "pre-push"].map { AgentMailHooks.digest(runner($0, dir), hooksDir: dir) })
    }
    private func factsForA() -> HookFacts {
        let dir = repo.appendingPathComponent(".githooks")
        return HookFacts(commonDir: git, hooksDir: dir, hooksPath: dir.path, hooksPathScope: "local",
                         tracked: ["pre-commit"],
                         files: ["pre-commit": runner("pre-commit", dir), "pre-commit.orig": scan, "pre-push": runner("pre-push", dir),
                                 "hooks.d/pre-commit/50-agent-mail.py": check, "hooks.d/pre-push/50-agent-mail.py": check],
                         staged: ["pre-commit": .init(data: scan, mode: 0o755)], topLevel: repo)
    }
    private func factsForC() -> HookFacts {
        let dir = git.appendingPathComponent("hooks")
        return HookFacts(commonDir: git, hooksDir: dir, hooksPath: nil, hooksPathScope: nil, tracked: [],
                         files: ["pre-commit": runner("pre-commit", dir), "pre-push": runner("pre-push", dir), "pre-push.orig": lfs,
                                 "hooks.d/pre-commit/50-agent-mail.py": check, "hooks.d/pre-push/50-agent-mail.py": check,
                                 "hooks.d/pre-commit/60-beads-sync.sh": Data(HookRig.taskSync.utf8)], topLevel: repo)
    }

    func testTheDryRunNamesEveryChange() {
        let a = factsForA()
        XCTAssertEqual(HookPlan.make(a, mode: .cutover, knownRunners: known(a.hooksDir)).lines, [
            "write /r/.git/flight-deck-hooks/hooks.d/pre-commit/50-flight-deck-guard: the commit guard",
            "write /r/.git/flight-deck-hooks/original: what core.hooksPath was, so it can be put back",
            "write /r/.git/flight-deck-hooks/applypatch-msg: runs /r/.githooks/applypatch-msg",
            "write /r/.git/flight-deck-hooks/pre-applypatch: runs /r/.githooks/pre-applypatch",
            "write /r/.git/flight-deck-hooks/post-applypatch: runs /r/.githooks/post-applypatch",
            "write /r/.git/flight-deck-hooks/pre-commit: runs the commit guard, then /r/.githooks/pre-commit",
            "write /r/.git/flight-deck-hooks/pre-merge-commit: runs /r/.githooks/pre-merge-commit",
            "write /r/.git/flight-deck-hooks/prepare-commit-msg: runs /r/.githooks/prepare-commit-msg",
            "write /r/.git/flight-deck-hooks/commit-msg: runs /r/.githooks/commit-msg",
            "write /r/.git/flight-deck-hooks/post-commit: runs /r/.githooks/post-commit",
            "write /r/.git/flight-deck-hooks/pre-rebase: runs /r/.githooks/pre-rebase",
            "write /r/.git/flight-deck-hooks/post-checkout: runs /r/.githooks/post-checkout",
            "write /r/.git/flight-deck-hooks/post-merge: runs /r/.githooks/post-merge",
            "write /r/.git/flight-deck-hooks/pre-push: runs /r/.githooks/pre-push",
            "write /r/.git/flight-deck-hooks/pre-auto-gc: runs /r/.githooks/pre-auto-gc",
            "write /r/.git/flight-deck-hooks/post-rewrite: runs /r/.githooks/post-rewrite",
            "write /r/.git/flight-deck-hooks/sendemail-validate: runs /r/.githooks/sendemail-validate",
            "set core.hooksPath to /r/.git/flight-deck-hooks",
            "write /r/.git/flight-deck-installed: so that Flight Deck leaves alone what you change later",
            "restore /r/.githooks/pre-commit from git: Agent Mail's runner replaced it",
            "delete /r/.githooks/pre-push: Agent Mail's runner, with nothing else to run",
            "delete /r/.githooks/hooks.d/pre-commit/50-agent-mail.py: Agent Mail's check",
            "delete /r/.githooks/hooks.d/pre-push/50-agent-mail.py: Agent Mail's check",
            "delete /r/.githooks/pre-commit.orig: the same as pre-commit",
        ])
        let c = factsForC()
        XCTAssertEqual(HookPlan.make(c, mode: .cutover, knownRunners: known(c.hooksDir)).lines, [
            "write /r/.git/hooks/hooks.d/pre-commit/50-flight-deck-guard: the commit guard",
            "write /r/.git/hooks/pre-commit: Flight Deck's runner, in place of Agent Mail's",
            "write /r/.git/flight-deck-installed: so that Flight Deck leaves alone what you change later",
            "write /r/.git/hooks/pre-push: the hook in pre-push.orig, in place of Agent Mail's runner",
            "delete /r/.git/hooks/hooks.d/pre-commit/50-agent-mail.py: Agent Mail's check",
            "delete /r/.git/hooks/hooks.d/pre-push/50-agent-mail.py: Agent Mail's check",
            "delete /r/.git/hooks/pre-push.orig: the same as pre-push",
        ])
    }

    func testInstallLeavesAgentMailsOwnFiles() {
        let c = factsForC()
        XCTAssertEqual(HookPlan.make(c, mode: .install, knownRunners: known(c.hooksDir)).lines, [
            "write /r/.git/hooks/hooks.d/pre-commit/50-flight-deck-guard: the commit guard",
            "write /r/.git/hooks/pre-commit: Flight Deck's runner, in place of Agent Mail's",
            "write /r/.git/flight-deck-installed: so that Flight Deck leaves alone what you change later",
        ])
    }

    func testAnotherScriptAtPushKeepsARunner() {
        var c = factsForC()
        c.files["hooks.d/pre-push/70-mine"] = Data("#!/bin/sh\n".utf8)
        let steps = HookPlan.make(c, mode: .cutover, knownRunners: known(c.hooksDir)).steps
        let push = c.hooksDir.appendingPathComponent("pre-push")
        XCTAssertTrue(steps.contains { if case .write(push, HookScripts.runner("pre-push"), mode: 0o755, _) = $0 { true } else { false } }, "\(steps)")
        XCTAssertFalse(steps.contains { if case .delete(let u, _) = $0 { u.lastPathComponent == "pre-push.orig" } else { false } }, "the runner runs it")
    }

    /// What the runner ran must not stop running because the tracked hook came back.
    func testATrackedRunnerIsLeftWhenRestoringItWouldStopSomething() {
        func lines(_ change: (inout HookFacts) -> Void) -> [String] {
            var a = factsForA(); change(&a)
            return HookPlan.make(a, mode: .cutover, knownRunners: known(a.hooksDir)).lines
        }
        let cases: [(String, (inout HookFacts) -> Void)] = [
            ("a different .orig", { $0.files["pre-commit.orig"] = Data("#!/bin/sh\necho mine\n".utf8) }),
            ("another script", { $0.files["hooks.d/pre-commit/70-mine"] = Data("#!/bin/sh\n".utf8) }),
            ("git's copy is not executable", { $0.staged["pre-commit"]?.mode = 0o644 }),
            ("git's copy is the runner", { [self] in $0.staged["pre-commit"]?.data = runner("pre-commit", $0.hooksDir) }),
            ("git has no copy to give", { $0.staged = [:] }),
        ]
        for (name, change) in cases {
            let l = lines(change)
            XCTAssertFalse(l.contains { $0.hasPrefix("restore") }, name)
            XCTAssertTrue(l.contains { $0.hasPrefix("leave /r/.githooks/pre-commit:") }, "\(name): \(l)")
            XCTAssertFalse(l.contains { $0.hasPrefix("delete /r/.githooks/pre-commit.orig") }, name)
        }
    }

    func testTrackedFilesAreNeverWrittenOrDeleted() {
        var a = factsForA()
        a.tracked = Set(a.files.keys)
        a.staged["pre-push"] = .init(data: lfs, mode: 0o755)
        for mode in [HookMode.install, .cutover, .remove] {
            for step in HookPlan.make(a, mode: mode, knownRunners: known(a.hooksDir)).steps {
                switch step {
                case .write(let u, _, mode: _, _), .delete(let u, _):
                    XCTAssertFalse(u.path.hasPrefix(a.hooksDir.path + "/"), step.line)
                default: break
                }
            }
        }
    }

    /// git runs these on every ref or index write, or changes what it does when they exist.
    func testCostlyAndServerHooksAreDispatchedOnlyWhenTheFolderHasThem() {
        func written(_ facts: HookFacts) -> Set<String> {
            Set(HookPlan.make(facts, mode: .install).steps.compactMap { if case .write(let u, _, mode: _, _) = $0 { u.lastPathComponent } else { nil } })
        }
        var a = factsForA()
        let rare: Set = ["reference-transaction", "post-index-change", "push-to-checkout", "update", "pre-receive"]
        XCTAssertTrue(written(a).isDisjoint(with: rare))
        for h in rare { a.files[h] = Data("#!/bin/sh\n".utf8) }
        XCTAssertTrue(written(a).isSuperset(of: rare))
    }

    /// In place only with no core.hooksPath, and nothing of the user's in the way.
    func testTheLayout() {
        func dispatches(_ dir: String, set: Bool = true, _ files: [String: Data] = [:], links: [String: String] = [:], tracked: Set<String> = []) -> Bool {
            let url = URL(fileURLWithPath: dir)
            let f = HookFacts(commonDir: git, hooksDir: url, hooksPath: set ? dir : nil, hooksPathScope: set ? "global" : nil,
                              tracked: tracked, files: files, links: links, topLevel: repo)
            return HookPlan.make(f, mode: .install, knownRunners: known(url)).steps.contains(.setHooksPath("/r/.git/flight-deck-hooks"))
        }
        for dir in ["/elsewhere", "/r-other/hooks", "/r/hooks", "/r/.git/hooks"] { XCTAssertTrue(dispatches(dir), "set to \(dir)") }
        let dir = "/r/.git/hooks", theirs = runner("pre-commit", URL(fileURLWithPath: dir)), mine = Data("#!/bin/sh\n".utf8)
        XCTAssertFalse(dispatches(dir, set: false))
        XCTAssertFalse(dispatches(dir, set: false, ["pre-commit": HookScripts.runner("pre-commit")]))
        XCTAssertFalse(dispatches(dir, set: false, ["pre-commit": theirs, "pre-commit.orig": mine]))
        XCTAssertTrue(dispatches(dir, set: false, ["pre-commit": mine]))
        XCTAssertTrue(dispatches(dir, set: false, ["pre-commit.orig": mine]))
        XCTAssertTrue(dispatches(dir, set: false, links: ["pre-commit": "nowhere"]))
        XCTAssertTrue(dispatches(dir, set: false, ["pre-commit": theirs + Data("# changed\n".utf8)]))
        // `.git/hooks` linked to somewhere else.
        XCTAssertTrue(dispatches("/r/.githooks", set: false, tracked: ["commit-msg"]))
        XCTAssertTrue(dispatches("/elsewhere", set: false))
    }

    func testTheKnownRunnersAreDigests() {
        XCTAssertFalse(AgentMailHooks.knownRunners.isEmpty)
        for d in AgentMailHooks.knownRunners { XCTAssertNotNil(d.range(of: "^[0-9a-f]{64}$", options: .regularExpression), d) }
    }

    func testTheDigestIgnoresWhereTheFolderIs() {
        let x = URL(fileURLWithPath: "/one place/hooks"), y = URL(fileURLWithPath: "/two/hooks")
        XCTAssertEqual(AgentMailHooks.digest(runner("pre-commit", x), hooksDir: x), AgentMailHooks.digest(runner("pre-commit", y), hooksDir: y))
        XCTAssertNotEqual(AgentMailHooks.digest(runner("pre-commit", x), hooksDir: x), AgentMailHooks.digest(runner("pre-push", x), hooksDir: x))
    }
}
