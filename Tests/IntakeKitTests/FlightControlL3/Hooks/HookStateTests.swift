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

    // MARK: I5, a runner whose `.orig` goes while it runs

    private func runner(_ r: HookRig, orig: Bool, during: String) throws -> (dir: URL, out: HookRig.Out) {
        let dir = r.root.appendingPathComponent("runner dir")
        try r.script(dir.appendingPathComponent("pre-commit"), String(decoding: HookScripts.runner, as: UTF8.self))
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
}
