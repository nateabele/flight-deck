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

    // MARK: A hooks path that is stale

    private func dispatched() throws -> HookRig {
        let r = try rig()
        try r.script(r.treeHooks.appendingPathComponent("pre-commit"), HookRig.log("mine"))
        try r.git("config", "core.hooksPath", ".githooks")
        try r.apply(.install)
        return r
    }

    func testOnlyAMovedOrCopiedRepositoryIsStale() throws {
        let r = try dispatched()
        XCTAssertFalse(try r.hooks().hooksPathIsStale())
        let copy = r.root.appendingPathComponent("copy"), moved = r.root.appendingPathComponent("moved")
        let tree = r.root.appendingPathComponent("tree")
        try r.git("worktree", "add", "-q", "-b", "side", tree.path)
        XCTAssertFalse(try r.hooks(at: tree).hooksPathIsStale())
        try FileManager.default.copyItem(at: r.repo, to: copy)
        XCTAssertTrue(try r.hooks(at: copy).hooksPathIsStale())
        XCTAssertFalse(try r.hooks().hooksPathIsStale())
        try FileManager.default.moveItem(at: r.repo, to: moved)
        XCTAssertTrue(try r.hooks(at: moved).hooksPathIsStale())
        XCTAssertFalse(try r.hooks().hooksPathIsStale(), "a folder that is gone")
    }

    func testEveryOtherHooksPathIsNot() throws {
        for shape in HookRig.Shape.allCases {
            let r = try rig(shape)
            XCTAssertFalse(try r.hooks().hooksPathIsStale(), shape.rawValue)
            try r.apply(.cutover)
            XCTAssertFalse(try r.hooks().hooksPathIsStale(), "\(shape) after")
        }
        let r = try rig()
        XCTAssertFalse(try r.hooks(at: r.root).hooksPathIsStale(), "not a repository")
        try r.git("config", "core.hooksPath", ".husky/_")
        XCTAssertFalse(try r.hooks().hooksPathIsStale(), "relative, as each worktree's own")
        try r.git("config", "core.hooksPath", r.root.path + "/gone")
        XCTAssertTrue(try r.hooks().hooksPathIsStale())
    }
}
