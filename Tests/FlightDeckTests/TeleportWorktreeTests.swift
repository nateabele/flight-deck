// Tests/FlightDeckTests/TeleportWorktreeTests.swift
import Foundation
import XCTest
@testable import FlightDeck

/// Real `git` against a bare repo standing in for GitHub and a clone standing in for the main
/// checkout. The clone's `origin` URL is a local path, so tests add a second remote carrying a
/// GitHub-shaped URL with `url.<base>.insteadOf` rewriting it to the bare repo: no network.
final class TeleportWorktreeTests: XCTestCase {
    private var temp: URL!
    private var bare: String!
    private var main: String!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("TeleportWorktreeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        bare = temp.appendingPathComponent("remote.git").path
        main = temp.appendingPathComponent("main").path

        let seed = temp.appendingPathComponent("seed").path
        try FileManager.default.createDirectory(atPath: seed, withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"], in: seed)
        try commit("one", in: seed)
        try git(["branch", "feature"], in: seed)
        try git(["init", "-q", "--bare", "-b", "main", bare], in: temp.path)
        try git(["push", "-q", bare, "main", "feature"], in: seed)
        try git(["clone", "-q", bare, main], in: temp.path)
        // GitHub-shaped remote URL rewritten to the local bare repo.
        try git(["remote", "add", "gh", "https://github.com/Acme/Widget.git"], in: main)
        try git(["config", "url.\(bare!).insteadOf", "https://github.com/Acme/Widget.git"], in: main)
        // `origin` is a decoy pointing at some other GitHub repo.
        try git(["remote", "set-url", "origin", "https://github.com/other/thing.git"], in: main)
        try git(["config", "--add", "url.\(bare!).insteadOf", "https://github.com/other/thing.git"], in: main)
        try git(["fetch", "-q", "gh"], in: main)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: temp)
    }

    @discardableResult
    private func git(_ args: [String], in dir: String) throws -> String {
        try ShellGit().run(["-c", "user.name=t", "-c", "user.email=t@t"] + args, in: dir)
    }

    private func commit(_ name: String, in dir: String) throws {
        try name.write(toFile: (dir as NSString).appendingPathComponent(name), atomically: true, encoding: .utf8)
        try git(["add", name], in: dir)
        try git(["commit", "-q", "-m", name], in: dir)
    }

    private func current(_ path: String) throws -> String {
        try git(["rev-parse", "--abbrev-ref", "HEAD"], in: path).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func testCreatesBranchWorktreeWhenFree() throws {
        let path = try TeleportWorktree.prepare(checkout: main, repo: "acme/widget", branch: "feature", shortID: "abc")
        XCTAssertEqual(path, main + "/.claude/worktrees/teleport-abc")
        XCTAssertEqual(try current(path), "feature")
        XCTAssertEqual(try current(main), "main")
    }

    func testUsesTeleportBranchWhenMainHasSessionBranch() throws {
        try git(["checkout", "-q", "-b", "feature", "gh/feature"], in: main)
        try "dirty".write(toFile: main + "/one", atomically: true, encoding: .utf8)
        try "new".write(toFile: main + "/untracked", atomically: true, encoding: .utf8)
        let before = try snapshot(main)

        let path = try TeleportWorktree.prepare(checkout: main, repo: "acme/widget", branch: "feature", shortID: "abc")

        XCTAssertEqual(try current(path), "teleport/abc")
        XCTAssertEqual(try snapshot(main), before)
        XCTAssertEqual(try current(main), "feature")
    }

    /// HEAD, branch and `status --porcelain`, the three things a teleport must not move.
    private func snapshot(_ dir: String) throws -> [String] {
        [
            try git(["rev-parse", "HEAD"], in: dir),
            try git(["symbolic-ref", "HEAD"], in: dir),
            try git(["status", "--porcelain"], in: dir),
        ]
    }

    func testDetachedWhenNoBranch() throws {
        let path = try TeleportWorktree.prepare(checkout: main, repo: "acme/widget", branch: nil, shortID: "abc")
        XCTAssertEqual(try current(path), "HEAD")
        XCTAssertEqual(
            try git(["rev-parse", "HEAD"], in: path),
            try git(["rev-parse", "gh/main"], in: main)
        )
    }

    func testDetachedWhenBranchNotOnRemote() throws {
        let path = try TeleportWorktree.prepare(checkout: main, repo: "acme/widget", branch: "gone", shortID: "abc")
        XCTAssertEqual(try current(path), "HEAD")
    }

    func testSuffixesWhenPathTaken() throws {
        let first = try TeleportWorktree.prepare(checkout: main, repo: "acme/widget", branch: nil, shortID: "abc")
        let second = try TeleportWorktree.prepare(checkout: main, repo: "acme/widget", branch: "feature", shortID: "abc")
        let third = try TeleportWorktree.prepare(checkout: main, repo: "acme/widget", branch: "feature", shortID: "abc")
        XCTAssertEqual(first, main + "/.claude/worktrees/teleport-abc")
        XCTAssertEqual(second, main + "/.claude/worktrees/teleport-abc-2")
        XCTAssertEqual(third, main + "/.claude/worktrees/teleport-abc-3")
        XCTAssertEqual(try current(second), "feature")
        XCTAssertEqual(try current(third), "teleport/abc")
    }

    func testPicksMatchingRemoteNotOrigin() throws {
        let path = try TeleportWorktree.prepare(checkout: main, repo: "Acme/Widget", branch: "feature", shortID: "abc")
        XCTAssertEqual(try current(path), "feature")
    }

    func testNoMatchingRemoteThrows() {
        XCTAssertThrowsError(
            try TeleportWorktree.prepare(checkout: main, repo: "nobody/nothing", branch: nil, shortID: "abc")
        ) { error in
            XCTAssertEqual(error as? TeleportWorktreeError, .noMatchingRemote("nobody/nothing"))
        }
    }
}
