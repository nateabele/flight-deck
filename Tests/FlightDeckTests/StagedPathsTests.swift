import FleetKit
import XCTest

/// The files a commit would change, read from the index git is about to commit. Real repositories,
/// and where the index matters a real `git commit` whose pre-commit hook is the built CLI.
@MainActor
final class StagedPathsTests: XCTestCase {
    private var rig: LockCLIRig!

    override func setUp() async throws { rig = try LockCLIRig() }
    override func tearDown() async throws { rig.remove() }

    private func staged(in sub: String = "") throws -> [String] {
        try StagedPaths.read(in: rig.repo.appendingPathComponent(sub), environment: rig.gitEnvironment).paths.sorted()
    }

    func testAFirstCommitsFilesAreRead() throws {
        try rig.write("a.txt", "1")
        try rig.git("add", "a.txt")
        XCTAssertEqual(try staged(), ["a.txt"])
    }

    func testADeleteIsRead() throws {
        try rig.commit(["a.txt": "1", "b.txt": "1"])
        try rig.git("rm", "-q", "a.txt")
        XCTAssertEqual(try staged(), ["a.txt"])
    }

    func testARenameIsBothItsPaths() throws {
        try rig.commit(["old name.txt": String(repeating: "same\n", count: 50)])
        try rig.git("mv", "old name.txt", "né.txt")
        XCTAssertEqual(try staged().map(\.precomposedStringWithCanonicalMapping), ["né.txt", "old name.txt"].sorted())
    }

    /// Paths are from the top of the checkout whatever folder it runs in, even where the user's git
    /// is set to show them from that folder.
    func testASubdirectoryReadsTheWholeCheckout() throws {
        try rig.commit(["a.txt": "1", "sub/b.txt": "1"])
        try rig.git("config", "diff.relative", "true")
        try rig.write("a.txt", "2")
        try rig.write("sub/b.txt", "2")
        try rig.git("add", ".")
        XCTAssertEqual(try staged(in: "sub"), ["a.txt", "sub/b.txt"])
        let read = try StagedPaths.read(in: rig.repo.appendingPathComponent("sub"), environment: rig.gitEnvironment)
        XCTAssertEqual(read.checkout, rig.repo.path)
    }

    func testNoRepositoryIsAnError() {
        XCTAssertThrowsError(try StagedPaths.read(in: rig.root, environment: rig.gitEnvironment))
        XCTAssertThrowsError(try StagedPaths.read(in: rig.root.appendingPathComponent("gone"), environment: rig.gitEnvironment))
        XCTAssertNil(StagedPaths.checkout(of: rig.root, environment: rig.gitEnvironment))
    }

    // MARK: As git's hook

    func testCommitAllReadsTheIndexGitMadeForIt() async throws {
        try rig.commit(["a.txt": "1", "b.txt": "1", "c.txt": "1"])
        try rig.write("a.txt", "2")
        try rig.write("b.txt", "2")
        let request = try await rig.commitThroughTheGuard("commit", "-qam", "all")
        XCTAssertEqual(request?.op, "check")
        XCTAssertEqual(request?.paths.sorted(), ["a.txt", "b.txt"])
        XCTAssertEqual(request?.checkout, rig.repo.path)
    }

    func testCommittingOnePathReadsOnlyThatPath() async throws {
        try rig.commit(["a.txt": "1", "sub/b.txt": "1"])
        try rig.write("a.txt", "2")
        try rig.write("sub/b.txt", "2")
        try rig.git("add", "a.txt", "sub/b.txt")
        let request = try await rig.commitThroughTheGuard("commit", "-qm", "one", "--", "b.txt", in: "sub")
        XCTAssertEqual(request?.paths, ["sub/b.txt"])
    }

    func testAMergeReadsOnlyWhatItResolved() async throws {
        try rig.commit(["both.txt": "1", "theirs.txt": "1", "ours.txt": "1"])
        try rig.git("checkout", "-qb", "other")
        try rig.commit(["both.txt": "other", "theirs.txt": "2", "new.txt": "other's"])
        try rig.git("checkout", "-q", "main")
        try rig.commit(["both.txt": "main", "ours.txt": "2"])
        XCTAssertNotEqual(try rig.gitStatus("merge", "-q", "other"), 0, "it conflicts")
        try rig.write("both.txt", "resolved")
        try rig.git("add", "both.txt")
        XCTAssertEqual(try staged(), ["both.txt"])
        let request = try await rig.commitThroughTheGuard("commit", "-qm", "merge")
        XCTAssertEqual(request?.paths, ["both.txt"])
    }

    /// One side's version of a conflicted file is that side's change, already committed there.
    func testAMergeThatTakesOneSideReadsNothing() throws {
        try rig.commit(["both.txt": "1"])
        try rig.git("checkout", "-qb", "other")
        try rig.commit(["both.txt": "other"])
        try rig.git("checkout", "-q", "main")
        try rig.commit(["both.txt": "main"])
        XCTAssertNotEqual(try rig.gitStatus("merge", "-q", "other"), 0)
        try rig.git("checkout", "-q", "--theirs", "both.txt")
        try rig.git("add", "both.txt")
        XCTAssertEqual(try staged(), [])
    }

    func testARefusedCommitDoesNotHappen() async throws {
        try rig.commit(["a.txt": "1"])
        try rig.write("a.txt", "2")
        rig.reply = WireLockReply(status: "held", text: "Flight Deck refused this commit: a.txt is being edited by X.")
        let run = try await rig.guarded("commit", "-qam", "no")
        XCTAssertNotEqual(run.status, 0)
        XCTAssertTrue(run.stderr.contains("Flight Deck refused this commit: a.txt"), run.stderr)
        XCTAssertTrue(try rig.output("log", "--format=%s").contains("setup"))
        XCTAssertFalse(try rig.output("log", "--format=%s").contains("no"))
    }
}
