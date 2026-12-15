import XCTest
@testable import IntakeKit

/// Flight Deck's scripts as people and tools edit them: a `set -x` to debug a refused commit, a line at
/// the top, no comments. None may run itself without end, and a hook of the user's is never taken for one.
final class HookEditTests: XCTestCase {
    private var made: [HookRig] = []
    override func tearDown() { made.forEach { $0.cleanUp() }; made = [] }
    private func rig(_ shape: HookRig.Shape? = nil) throws -> HookRig {
        let r = try HookRig()
        made.append(r)
        guard let shape else { return r }
        try r.make(shape)
        // A hook that ran itself without end would start processes without end. So the first script of the
        // runner's fails once there have been a few, whatever else is in the folder by then.
        if shape != .a {
            try r.script(r.gitHooks.appendingPathComponent("hooks.d/pre-commit/00-bound"), "#!/bin/sh\necho bound >>\"$HOOK_LOG\"\n[ \"$(wc -l <\"$HOOK_LOG\")\" -lt 12 ]\n")
        }
        return r
    }
    private func moved(_ shape: HookRig.Shape) throws -> HookRig {
        let r = try rig(shape)
        _ = try r.hooks().apply(try cutover(r).plan, backup: r.backup)
        return r
    }
    private func cutover(_ r: HookRig, askedFor: Bool = false) throws -> CutoverPlan { try r.hooks().cutover(knownRunners: r.runners, askedFor: askedFor) }
    private let tab = ["FLIGHT_DECK_SESSION_ID": "x"]
    private func assertGuardedOnce(_ r: HookRig, _ what: String, times: Int = 1, line: UInt = #line) throws {
        r.clearLog()
        XCTAssertEqual(try r.commit(env: tab).status, 0, what, line: line)
        XCTAssertEqual(r.logged("flightdeck"), times, "\(what): \(r.log)", line: line)
    }

    private let edits: [(String, (String) -> String)] = [
        ("set -x", { $0.replacingOccurrences(of: "#!/bin/sh\n", with: "#!/bin/sh\nset -x\n") }),
        ("a blank line", { $0.replacingOccurrences(of: "#!/bin/sh\n", with: "#!/bin/sh\n\n") }),
        ("a line on top", { "\n" + $0 }),
        ("another shell", { $0.replacingOccurrences(of: "#!/bin/sh\n", with: "#!/usr/bin/env bash\n# Formatted.\n") }),
        ("no comments", { $0.components(separatedBy: "\n").filter { !$0.hasPrefix("#") || $0.hasPrefix("#!") }.joined(separator: "\n") }),
        ("a line at the end", { $0 + "# mine\n" }),
        ("no newline at the end", { String($0.dropLast()) }),
    ]

    func testAnEditedRunnerDoesNotRunItself() throws {
        for (what, edit) in edits {
            let r = try moved(.b), hook = r.gitHooks.appendingPathComponent("pre-commit")
            let text = edit(r.text(hook) ?? "")
            try r.script(hook, text)
            try assertGuardedOnce(r, what)
            XCTAssertEqual(r.logged("br"), 1, what)
            // Neither a start nor Remove takes it for another, and it still does not.
            _ = try r.hooks().apply(try cutover(r).plan, backup: r.backup)
            XCTAssertEqual(r.text(hook), text, what)
            try assertGuardedOnce(r, "\(what), after a start")
            try r.apply(.remove)
            r.clearLog()
            XCTAssertEqual(try r.commit(env: tab).status, 0, what)
            XCTAssertEqual(r.logged("br"), 1, "\(what), after Remove: \(r.log)")
        }
    }

    /// Another tool's installer renames the hook it finds.
    func testAnEditedRunnerThatAToolKeptAsOrigDoesNotRunItself() throws {
        for (what, edit) in edits {
            let r = try moved(.b), hook = r.gitHooks.appendingPathComponent("pre-commit"), orig = r.gitHooks.appendingPathComponent("pre-commit.orig")
            // Beside the runner.
            try r.script(orig, edit(r.text(hook) ?? ""))
            try assertGuardedOnce(r, "\(what), beside it")
            // Under the tool's own.
            try r.script(hook, HookRig.log("tool") + "exec \"${0%/*}/pre-commit.orig\" \"$@\"\n")
            try assertGuardedOnce(r, "\(what), under a tool's")
            XCTAssertEqual(r.logged("tool"), 1, what)
        }
    }

    /// Only Flight Deck's own has its mark; words about it are anybody's.
    func testAHookThatMentionsTheRunnerIsTheUsersAndRuns() throws {
        let words = String(decoding: HookScripts.runner("pre-commit"), as: UTF8.self).components(separatedBy: "\n").prefix(3).joined(separator: "\n")
        for mention in [words, "#!/bin/sh\n# Runs before Flight Deck's hook runner.\n# Flight Deck's hook runner. It runs each script.\n# flight-deck-hook-runner"] {
            let scan = HookRig.scan.replacingOccurrences(of: "#!/bin/sh", with: mention)
            // As the `.orig` that the runner runs.
            let r = try moved(.b)
            try r.script(r.gitHooks.appendingPathComponent("pre-commit.orig"), scan)
            try assertGuardedOnce(r, "orig")
            XCTAssertEqual(r.logged("gitleaks"), 1, "orig: \(r.log)")
            // As the hook.
            let own = try rig()
            try own.script(own.gitHooks.appendingPathComponent("pre-commit"), scan)
            XCTAssertNil(try cutover(own).plan.refusal)
            _ = try own.hooks().apply(try cutover(own).plan, backup: own.backup)
            try assertGuardedOnce(own, "hook")
            XCTAssertEqual(own.logged("gitleaks"), 1, "hook: \(own.log)")
            XCTAssertEqual(own.text(own.gitHooks.appendingPathComponent("pre-commit")), scan)
            XCTAssertEqual(try cutover(own).warnings(whenApplied: false), [])
        }
    }

    /// It is Flight Deck's own, not another tool's: it is not updated, Enable replaces it, and Remove takes it out.
    func testAnEditedDispatcherIsStillFlightDecks() throws {
        for (what, edit) in edits {
            let r = try moved(.a), hook = r.dispatcher.appendingPathComponent("pre-commit"), was = r.text(hook) ?? ""
            try r.script(hook, edit(was))
            try assertGuardedOnce(r, what)
            XCTAssertEqual(r.logged("gitleaks"), 1, what)
            XCTAssertEqual(try cutover(r).warnings(whenApplied: false).map(\.kind), [.edited], what)
            XCTAssertFalse(try r.plan(.cutover).lines.contains { $0.contains("another tool") }, what)
            _ = try r.hooks().apply(try cutover(r, askedFor: true).plan, backup: r.backup)
            XCTAssertEqual(r.text(hook), was, what)
            try r.script(hook, edit(was))
            try r.apply(.remove)
            XCTAssertEqual(try r.git("config", "core.hooksPath"), r.treeHooks.path + "\n", what)
        }
    }

    /// Not known well enough to be taken out, but well enough to be reported.
    func testAnEditedOldRunnerIsReported() throws {
        let r = try rig(.b), hook = r.gitHooks.appendingPathComponent("pre-commit")
        let text = (r.text(hook) ?? "").replacingOccurrences(of: "#!/usr/bin/env python3\n", with: "#!/usr/bin/env python3\n# Edited.\n")
        try r.script(hook, text)
        XCTAssertTrue(r.hooks().status().agentMailInstalled)
        _ = try r.hooks().apply(try cutover(r).plan, backup: r.backup)
        XCTAssertEqual(r.text(hook), text)
        XCTAssertFalse(try cutover(r).isDone)
        XCTAssertTrue(try cutover(r).plan.lines.contains("leave \(hook.path): Agent Mail's runner, in a version Flight Deck does not know"))
    }

    // MARK: What to do about it

    private func sentence(_ path: String, _ fix: String) -> String { "\(path) was edited, so Flight Deck does not update it. \(fix)" }

    func testTheAdviceForAnEditedRunnerIsRight() throws {
        for (what, edit) in edits {
            let r = try moved(.b), hook = r.gitHooks.appendingPathComponent("pre-commit")
            try r.script(hook, edit(r.text(hook) ?? ""))
            XCTAssertEqual(try cutover(r).warnings(whenApplied: false).map(\.sentence),
                           [sentence(hook.path, "To replace it, delete it, then turn Flight Control off in my repo, then on again.")], what)
            // Enable would set core.hooksPath and run the guard twice.
            let plan = try cutover(r, askedFor: true)
            XCTAssertEqual(plan.plan.refusal?.localizedDescription, "\(hook.path) is Flight Deck's own, and was edited. Delete it, then try again.", what)
            XCTAssertThrowsError(try r.hooks().apply(plan.plan, backup: r.backup))
            XCTAssertFalse(r.exists(r.dispatcher), what)
            // The advice, taken.
            try FileManager.default.removeItem(at: hook)
            _ = try r.hooks().apply(try cutover(r, askedFor: true).plan, backup: r.backup)
            try assertGuardedOnce(r, what)
            XCTAssertEqual(r.logged("br"), 1, what)
            XCTAssertFalse(r.exists(r.dispatcher), what)
            XCTAssertEqual(try cutover(r).warnings(whenApplied: false), [], what)
        }
    }

    /// A runner may be all that runs the user's own hook.
    func testTheAdviceLosesNoHookOfTheUsers() throws {
        let r = try moved(.b), hook = r.gitHooks.appendingPathComponent("pre-commit"), orig = r.gitHooks.appendingPathComponent("pre-commit.orig")
        try r.script(orig, HookRig.scan)
        try r.script(hook, (r.text(hook) ?? "") + "# mine\n")
        XCTAssertEqual(try cutover(r).warnings(whenApplied: false).map(\.sentence),
                       [sentence(hook.path, "To replace it, move your own hook, \(orig.path), over it, then turn Flight Control off in my repo, then on again.")])
        XCTAssertEqual(try cutover(r, askedFor: true).plan.refusal?.localizedDescription,
                       "\(hook.path) is Flight Deck's own, and was edited. Move your own hook, \(orig.path), over it, then try again.")
        try FileManager.default.removeItem(at: hook)
        try FileManager.default.moveItem(at: orig, to: hook)
        _ = try r.hooks().apply(try cutover(r, askedFor: true).plan, backup: r.backup)
        try assertGuardedOnce(r, "then")
        XCTAssertEqual(r.logged("gitleaks"), 1)

        // Nothing would put a push runner back.
        let c = try rig(.c), push = c.gitHooks.appendingPathComponent("pre-push")
        try c.script(c.gitHooks.appendingPathComponent("hooks.d/pre-push/70-mine"), HookRig.log("mine"))
        _ = try c.hooks().apply(try cutover(c).plan, backup: c.backup)
        try c.script(push, (c.text(push) ?? "") + "# mine\n")
        XCTAssertEqual(try cutover(c).warnings(whenApplied: false).map(\.sentence), [sentence(push.path, "It still runs your hooks.")])
        XCTAssertNil(try cutover(c, askedFor: true).plan.refusal)
    }

    // MARK: A hook in Flight Deck's folder that is not Flight Deck's

    private static let lfs = """
    #!/bin/sh
    command -v git-lfs >/dev/null 2>&1 || { printf >&2 "%s\\n" "Remove this hook by deleting the 'pre-push' file in the hooks directory (usually '.git/hooks')."; exit 2; }
    git lfs pre-push "$@"

    """

    /// A, with a pre-push of its own, and what `change` then did to a file of Flight Deck's.
    private func pushing(_ name: String = "pre-push", _ change: (HookRig, URL) throws -> Void) throws -> (HookRig, CutoverPlan) {
        let r = try moved(.a)
        try r.script(r.treeHooks.appendingPathComponent("pre-push"), HookRig.log("own"))
        XCTAssertEqual(try cutover(r).warnings(whenApplied: false), [], "an untouched one")
        try change(r, r.dispatcher.appendingPathComponent(name))
        return (r, try cutover(r))
    }
    private func pushes(_ r: HookRig) throws -> Int {
        r.clearLog()
        XCTAssertEqual(try r.push().out.status, 0)
        return r.logged("own")
    }

    func testAnyHookThatIsReplacedIsWarnedOf() throws {
        let (r, plan) = try pushing { try $0.script($1, Self.lfs) }
        let path = r.dispatcher.path + "/pre-push", own = r.treeHooks.path + "/pre-push"
        XCTAssertEqual(try pushes(r), 0, "it does not run")
        XCTAssertTrue(plan.plan.changesNothing)
        for applied in [false, true] {
            XCTAssertEqual(plan.warnings(whenApplied: applied).map(\.sentence), [
                "pre-push in my repo was replaced, so my repo's own pre-push does not run. Another tool's is in \(path). Have that one run \(own) too. Or delete it, then turn Flight Control off in my repo, then on again."])
        }
        XCTAssertEqual(plan.warnings(whenApplied: false).map(\.kind), [.replaced])
        // The advice, taken: each way.
        try r.script(URL(fileURLWithPath: path), Self.lfs + "exec \(HookScripts.quoted(own)) \"$@\"\n")
        XCTAssertEqual(try cutover(r).warnings(whenApplied: false), [])
        XCTAssertEqual(try pushes(r), 1)
        try FileManager.default.removeItem(atPath: path)
        _ = try r.hooks().apply(try cutover(r, askedFor: true).plan, backup: r.backup)
        XCTAssertEqual(try cutover(r).warnings(whenApplied: false), [])
        XCTAssertEqual(try pushes(r), 1)
    }

    func testAHookThatIsMissingOrOffIsWarnedOf() throws {
        let changes: [(String, (HookRig, URL) throws -> Void)] = [
            ("is missing", { _, url in try FileManager.default.removeItem(at: url) }),
            ("is not executable", { _, url in chmod(url.path, 0o644) }),
        ]
        for (what, change) in changes {
            let (r, plan) = try pushing { try change($0, $1) }
            XCTAssertEqual(try pushes(r), 0, what)
            XCTAssertTrue(plan.plan.changesNothing, what)
            XCTAssertEqual(plan.warnings(whenApplied: false).map(\.sentence), [
                "Flight Deck's pre-push in my repo \(what), so my repo's own pre-push does not run. Turn Flight Control off in my repo, then on again."])
            _ = try r.hooks().apply(try cutover(r, askedFor: true).plan, backup: r.backup)
            XCTAssertEqual(try pushes(r), 1, what)
        }
    }

    func testEachReplacedHookIsNamed() throws {
        let (_, plan) = try pushing { r, _ in
            for name in ["pre-push", "pre-commit"] { try r.script(r.dispatcher.appendingPathComponent(name), HookRig.log("tool")) }
        }
        XCTAssertEqual(plan.warnings(whenApplied: false).map(\.kind), [.replaced, .replaced, .unguarded])
        XCTAssertEqual(plan.warnings(whenApplied: false).prefix(2).map { String($0.text.prefix { $0 != " " }) }, ["pre-commit", "pre-push"])
    }

    func testAReplacedHookThatStopsNothingIsNotWarnedOf() throws {
        let changes: [(String, String, (HookRig, URL) throws -> Void)] = [
            ("no hook of its own", "post-merge", { r, url in try r.script(url, HookRig.log("tool")) }),
            ("one of its own that git would not run", "commit-msg", { r, url in
                try r.script(r.treeHooks.appendingPathComponent("commit-msg"), "", mode: 0o644)
                try r.script(url, HookRig.log("tool"))
            }),
            ("the same hook", "pre-push", { r, url in try r.script(url, HookRig.log("own")) }),
            ("it runs the original", "pre-push", { r, url in try r.script(url, HookRig.log("tool") + "exec .githooks/pre-push \"$@\"\n") }),
            ("it runs what it renamed", "pre-push", { r, url in
                try FileManager.default.moveItem(at: url, to: url.appendingPathExtension("old"))
                try r.script(url, HookRig.log("tool") + "exec \"${0%/*}/pre-push.old\" \"$@\"\n")
            }),
        ]
        for (what, name, change) in changes {
            let (_, plan) = try pushing(name) { try change($0, $1) }
            XCTAssertEqual(plan.warnings(whenApplied: false), [], what)
        }
    }

    /// A project that has what an earlier Flight Deck wrote gets the new text.
    func testTheEarlierRunnerIsReplaced() throws {
        let r = try moved(.b), hook = r.gitHooks.appendingPathComponent("pre-commit"), now = r.text(hook)
        try r.script(hook, Self.firstRunner)
        XCTAssertEqual(ShippedScripts.digest(Data(Self.firstRunner.utf8)), "db8b3508efef6daf1f6dae6ccd07d7b898453f75b207af7d00ed8cfcc30c8f8b")
        XCTAssertTrue(r.hooks().status().guardInstalled)
        _ = try r.hooks().apply(try cutover(r).plan, backup: r.backup)
        XCTAssertEqual(r.text(hook), now)
        XCTAssertNotEqual(now, Self.firstRunner)
    }
    private static let firstRunner = #"""
    #!/bin/sh
    # Flight Deck's hook runner. It runs each script in hooks.d/pre-commit, in name order,
    # then pre-commit.orig, and stops at the first that fails.
    hook=pre-commit
    case $0 in
    */*) dir=${0%/*} ;;
    *) dir=. ;;
    esac
    orig=$dir/$hook.orig

    can_run() { [ -f "$1" ] && [ -x "$1" ]; }
    is_runner() {
      { IFS= read -r line && IFS= read -r line; } 2>/dev/null <"$1" || return 1
      case $line in
      "# Flight Deck's hook runner."*) return 0 ;;
      esac
      return 1
    }
    has_orig() { can_run "$orig" && ! is_runner "$orig"; }
    had=
    if has_orig; then had=1; fi

    input=
    case $hook in
    pre-push | post-rewrite)
      input=$(mktemp "${TMPDIR:-/tmp}/flight-deck-hook.XXXXXX" 2>/dev/null) ||
        input=$(mktemp /tmp/flight-deck-hook.XXXXXX) || exit 1
      trap 'rm -f "$input"' EXIT
      trap 'exit 129' HUP
      trap 'exit 130' INT
      trap 'exit 143' TERM
      cat >"$input" || exit 1
      ;;
    esac
    run() {
      if [ -n "$input" ]; then "$@" <"$input"; else "$@"; fi
    }

    names=$(
      LC_ALL=C
      export LC_ALL
      for f in "$dir/hooks.d/$hook"/*; do
        if can_run "$f"; then printf '%s\n' "${f##*/}"; fi
      done
    )
    IFS='
    '
    set -f
    for name in $names; do
      if can_run "$dir/hooks.d/$hook/$name"; then
        run "$dir/hooks.d/$hook/$name" "$@" || exit $?
      fi
    done

    if has_orig; then
      run "$orig" "$@"
      exit $?
    fi
    if ! is_runner "$0" && can_run "$0"; then
      run "$0" "$@"
      exit $?
    fi
    if [ -n "$had" ]; then
      echo "Flight Deck: the git hooks changed while they were running. Try again." >&2
      exit 1
    fi
    exit 0

    """#
}
