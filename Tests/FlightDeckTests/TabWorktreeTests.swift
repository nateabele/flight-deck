// Tests/FlightDeckTests/TabWorktreeTests.swift
import Foundation
import XCTest
@testable import FlightDeck

/// Real `git` against a throwaway repository with two commits, so a default base (HEAD) and an
/// explicit one (the first commit) land on different commits.
final class TabWorktreeTests: XCTestCase {
    private var temp: URL!
    private var repo: String!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("TabWorktreeTests-\(UUID().uuidString)", isDirectory: true)
        repo = temp.appendingPathComponent("repo").path
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"], in: repo)
        try commit("one")
        try commit("two")
    }

    override func tearDown() { try? FileManager.default.removeItem(at: temp) }

    @discardableResult
    private func git(_ args: [String], in dir: String) throws -> String {
        try ShellGit().run(["-c", "user.name=t", "-c", "user.email=t@t"] + args, in: dir)
    }

    private func commit(_ name: String) throws {
        try name.write(toFile: repo + "/" + name, atomically: true, encoding: .utf8)
        try git(["add", name], in: repo)
        try git(["commit", "-q", "-m", name], in: repo)
    }

    private func head(_ dir: String) throws -> String {
        try git(["rev-parse", "HEAD"], in: dir).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func refuses(_ expected: TabWorktreeError, checkout: String? = nil, name: String, base: String? = nil,
                         file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try TabWorktree.create(checkout: checkout ?? repo, name: name, base: base),
                             file: file, line: line) {
            XCTAssertEqual($0 as? TabWorktreeError, expected, file: file, line: line)
        }
    }

    func testCreatesTheBranchAtTheCheckoutsHeadUnderClaudeWorktrees() throws {
        let path = try TabWorktree.create(checkout: repo, name: "job", base: nil)
        XCTAssertEqual(path, repo + "/.claude/worktrees/job")
        XCTAssertEqual(try git(["rev-parse", "--abbrev-ref", "HEAD"], in: path)
            .trimmingCharacters(in: .whitespacesAndNewlines), "job")
        XCTAssertEqual(try head(path), try head(repo))
        XCTAssertEqual(try git(["rev-parse", "--abbrev-ref", "HEAD"], in: repo)
            .trimmingCharacters(in: .whitespacesAndNewlines), "main", "the checkout is untouched")
    }

    func testAnExplicitBaseIsWhereTheBranchStarts() throws {
        let first = try git(["rev-parse", "HEAD~1"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines)
        let path = try TabWorktree.create(checkout: repo, name: "old", base: "HEAD~1")
        XCTAssertEqual(try head(path), first)
    }

    func testTheWorktreeIsKeptOutOfTheCheckoutsStatus() throws {
        _ = try TabWorktree.create(checkout: repo, name: "job", base: nil)
        XCTAssertEqual(try git(["status", "--porcelain"], in: repo), "")
    }

    func testANameWithASlashNestsUnderTheWorktreesDirectory() throws {
        let path = try TabWorktree.create(checkout: repo, name: "feat/x", base: nil)
        XCTAssertEqual(path, repo + "/.claude/worktrees/feat/x")
        XCTAssertTrue(FileManager.default.fileExists(atPath: path + "/one"))
    }

    func testAFolderThatIsNotARepoIsRefused() throws {
        let plain = temp.appendingPathComponent("plain").path
        try FileManager.default.createDirectory(atPath: plain, withIntermediateDirectories: true)
        refuses(.notARepo(plain), checkout: plain, name: "job")
    }

    func testAnInvalidBranchNameIsRefused() {
        for name in ["", "has space", "bad..name", "-dash", "@{-1}", "trail/", "x.lock"] {
            refuses(.invalidName(name), name: name)
        }
    }

    func testAnExistingBranchIsRefusedAndNothingIsCreated() throws {
        try git(["branch", "taken"], in: repo)
        refuses(.branchExists("taken"), name: "taken")
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo + "/.claude/worktrees/taken"))
    }

    func testAnExistingPathIsRefused() throws {
        let path = repo + "/.claude/worktrees/there"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        refuses(.pathExists(path), name: "there")
        XCTAssertThrowsError(try git(["rev-parse", "--verify", "refs/heads/there"], in: repo), "no branch was made")
    }

    func testAnUnknownBaseIsRefusedBeforeAnythingIsMade() {
        refuses(.unknownBase("nope"), name: "job", base: "nope")
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo + "/.claude/worktrees/job"))
    }

    func testAnEmptyRepoHasNoHeadToBranchFrom() throws {
        let empty = temp.appendingPathComponent("empty").path
        try FileManager.default.createDirectory(atPath: empty, withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"], in: empty)
        refuses(.unknownBase("HEAD"), checkout: empty, name: "job")
    }

    func testEachRefusalHasAWireCodeAndMessage() {
        XCTAssertEqual(TabWorktreeError.branchExists("b").code, "worktree_branch_exists")
        XCTAssertEqual(TabWorktreeError.branchExists("b").message, "branch \"b\" already exists")
        XCTAssertEqual(TabWorktreeError.gitFailed("boom").code, "worktree_failed")
    }
}
