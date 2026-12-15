import IntakeKit
import XCTest
@testable import FlightDeck

/// Runs real commands with the test's own HOME, so no git config of this Mac takes part.
private struct HomeRunner: CommandRunner {
    let home: URL
    func run(executable: String, arguments: [String], cwd: URL, environment: [String: String],
             processGroup: Bool, onSpawn: (@Sendable (Int32) -> Void)?) async throws -> CommandResult {
        var environment = environment
        environment["HOME"] = home.path
        environment["XDG_CONFIG_HOME"] = nil
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        return try await SystemCommandRunner().run(executable: executable, arguments: arguments, cwd: cwd,
                                                   environment: environment, processGroup: processGroup, onSpawn: onSpawn)
    }
}

final class LaneWorktreeTests: XCTestCase {
    private var base: URL!
    private var repo: URL!
    private var lane: URL!
    private var lanes: LaneWorktree!
    private let branch = "fc/history-1a2b3c4d"

    override func setUp() async throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("lane-\(UUID().uuidString)")
        try await makeRepo(named: "repo")
    }

    override func tearDown() { try? FileManager.default.removeItem(at: base) }

    /// One commit on main, with a task store, and ignored files of every kind a project has.
    private func makeRepo(named name: String) async throws {
        repo = base.appendingPathComponent(name)
        lane = base.appendingPathComponent("\(name).fc/history-1a2b3c4d")
        let home = base.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try Data("[user]\n\tname = t\n\temail = t@t\n".utf8).write(to: home.appendingPathComponent(".gitconfig"))
        lanes = LaneWorktree(runner: HomeRunner(home: home), loginPath: { nil })
        try await git("init", "-q", "-b", "main")
        try write("*.env\n*.db\n/build/\n/vendor/*-artifacts/\n/tools/\n/.claude/\n", to: ".gitignore")
        try write("code", to: "src/a.swift")
        try write("{}", to: ".beads/issues.jsonl")
        try await git("add", "-A")
        try await git("commit", "-qm", "one")
        try write("secret", to: "scripts/local.env")
        try write("daemon", to: "build/hostd-release/arm64/hostd")
        try write("junk", to: "build/Debug/app")
        try write("lib", to: "vendor/ssl-artifacts/ssl.a")
        try write("lib", to: "vendor/zip-artifacts/zip.a")
        try write("tasks", to: ".beads/beads.db")
    }

    @discardableResult
    private func git(_ arguments: String..., in directory: URL? = nil) async throws -> String {
        let environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        let out = try await HomeRunner(home: base.appendingPathComponent("home"))
            .run(executable: "git", arguments: arguments, cwd: directory ?? repo, environment: environment)
        guard out.exitCode == 0 else {
            throw NSError(domain: "git", code: Int(out.exitCode), userInfo: [NSLocalizedDescriptionKey: "\(arguments): \(out.stderr)"])
        }
        return String(decoding: out.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func write(_ text: String, to path: String, in root: URL? = nil) throws {
        let url = (root ?? repo).appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func text(_ path: String, in root: URL? = nil) -> String? {
        try? String(contentsOf: (root ?? lane).appendingPathComponent(path), encoding: .utf8)
    }

    private func create(_ copy: [String] = []) async throws {
        try await lanes.create(checkout: repo.path, branch: branch, path: lane.path, base: "main", copy: copy)
    }

    private func remove() async -> LaneWorktree.Removal {
        await lanes.remove(checkout: repo.path, branch: branch, path: lane.path, main: "main")
    }

    private func failure(_ body: () async throws -> Void) async -> LaneWorktree.Failure? {
        do { try await body() } catch { return error as? LaneWorktree.Failure }
        return nil
    }

    private func assertKept(_ removal: LaneWorktree.Removal, because part: String, line: UInt = #line) async throws {
        guard case .kept(let why) = removal else { return XCTFail("removed", line: line) }
        XCTAssertTrue(why.contains(part), why, line: line)
        XCTAssertFalse(why.contains("force"), why, line: line)
        XCTAssertTrue(FileManager.default.fileExists(atPath: lane.path), line: line)
        try await git("rev-parse", "--verify", "refs/heads/\(branch)")
    }

    // MARK: - Making a lane

    func testALaneStartsAtMainsTipWithTheIgnoredFiles() async throws {
        try await create(["scripts/local.env", "build/hostd-release/", "vendor/*-artifacts"])
        let tip = try await git("rev-parse", "main"), head = try await git("rev-parse", "HEAD", in: lane)
        XCTAssertEqual(head, tip)
        let on = try await git("symbolic-ref", "--short", "HEAD", in: lane)
        XCTAssertEqual(on, branch)
        XCTAssertEqual(text("src/a.swift"), "code")
        XCTAssertEqual(text("scripts/local.env"), "secret")
        XCTAssertEqual(text("build/hostd-release/arm64/hostd"), "daemon")
        XCTAssertEqual(text("vendor/ssl-artifacts/ssl.a"), "lib")
        XCTAssertEqual(text("vendor/zip-artifacts/zip.a"), "lib")
        XCTAssertNil(text("build/Debug/app"), "nobody asked for it")
        let status = try await git("status", "--porcelain", in: lane)
        XCTAssertEqual(status, "")
    }

    func testTheTaskStoreIsNeverCopied() async throws {
        try write("inner", to: "tools/kit/.beads/beads.db")
        try write("inner", to: "tools/kit/.git/config")
        try write("kit", to: "tools/kit/run.sh")
        try write("data", to: "fixtures/sample.db")
        try await create(["**/*.db", ".beads", ".beads/beads.db", "**", "tools", ".git/config"])
        XCTAssertEqual(text("fixtures/sample.db"), "data")
        XCTAssertEqual(text("tools/kit/run.sh"), "kit")
        XCTAssertNil(text(".beads/beads.db"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: lane.appendingPathComponent("tools/kit/.beads").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: lane.appendingPathComponent("tools/kit/.git").path))
        XCTAssertEqual(text(".beads/issues.jsonl"), "{}", "the tracked file comes from git")
    }

    func testCreatingTwiceCompletesTheFirst() async throws {
        let copy = ["scripts/local.env", "vendor/*-artifacts"]
        try await create(copy)
        try FileManager.default.removeItem(at: lane.appendingPathComponent("vendor/ssl-artifacts/ssl.a"))
        try write("my own", to: "scripts/local.env", in: lane)
        try write("half done", to: "src/a.swift", in: lane)
        try await create(copy)
        XCTAssertEqual(text("vendor/ssl-artifacts/ssl.a"), "lib")
        XCTAssertEqual(text("scripts/local.env"), "my own", "what the lane has stays")
        XCTAssertEqual(text("src/a.swift"), "half done")
    }

    func testAFailedCopyRemovesNothingAndTheNextTryCompletesIt() async throws {
        let locked = repo.appendingPathComponent("vendor/zip-artifacts/zip.a")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        let why = await failure { try await self.create(["vendor/*-artifacts"]) }
        guard case .copyFailed("vendor/zip-artifacts/zip.a", _) = why else { return XCTFail("\(String(describing: why))") }
        XCTAssertEqual(text("vendor/ssl-artifacts/ssl.a"), "lib")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked.path)
        try await create(["vendor/*-artifacts"])
        XCTAssertEqual(text("vendor/zip-artifacts/zip.a"), "lib")
    }

    /// What a git killed while it filled the worktree leaves: locked by git itself, files missing.
    func testALaneGitDidNotFinishIsCompleted() async throws {
        try await git("worktree", "add", "-q", "--no-checkout", "-b", branch, lane.path, "main")
        try await git("worktree", "lock", "--reason", "initializing", lane.path)
        try await create(["scripts/local.env"])
        XCTAssertEqual(text("src/a.swift"), "code")
        XCTAssertEqual(text("scripts/local.env"), "secret")
        let status = try await git("status", "--porcelain", in: lane)
        XCTAssertEqual(status, "")
        let removal = await remove()
        XCTAssertEqual(removal, .removed, "the lock is gone")
    }

    func testAFolderThatIsNotOursIsRefused() async throws {
        try write("precious", to: "notes.txt", in: lane)
        let first = await failure { try await self.create() }
        XCTAssertEqual(first, .pathInUse(lane.path))
        XCTAssertEqual(text("notes.txt"), "precious")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: lane.path), ["notes.txt"])
        let branches = try await git("branch", "--list", branch)
        XCTAssertEqual(branches, "", "no branch is left behind")
        // A worktree of this repository on another branch is not ours either.
        try FileManager.default.removeItem(at: lane)
        try await git("worktree", "add", "-q", "-b", "other", lane.path, "main")
        let second = await failure { try await self.create(["scripts/local.env"]) }
        XCTAssertEqual(second, .pathInUse(lane.path))
        XCTAssertNil(text("scripts/local.env"))
    }

    /// git still lists a worktree whose folder was replaced by something else.
    func testAFolderPutInALanesPlaceIsRefused() async throws {
        try await create()
        try FileManager.default.removeItem(at: lane)
        try write("precious", to: "notes.txt", in: lane)
        let why = await failure { try await self.create(["scripts/local.env"]) }
        XCTAssertEqual(why, .pathInUse(lane.path))
        XCTAssertNil(text("scripts/local.env"))
        try await assertKept(await remove(), because: "not this branch's worktree")
        XCTAssertEqual(text("notes.txt"), "precious")
    }

    /// A clone may even be on a branch of the same name.
    func testACloneInALanesPlaceIsRefused() async throws {
        try await create()
        try FileManager.default.removeItem(at: lane)
        try await git("clone", "-q", repo.path, lane.path)
        try await git("checkout", "-q", "-B", branch, in: lane)
        let why = await failure { try await self.create(["scripts/local.env"]) }
        XCTAssertEqual(why, .pathInUse(lane.path))
        XCTAssertNil(text("scripts/local.env"))
        try await assertKept(await remove(), because: "not this branch's worktree")
    }

    func testABranchOpenElsewhereIsRefused() async throws {
        try await git("worktree", "add", "-q", "-b", branch, base.appendingPathComponent("elsewhere").path, "main")
        let why = await failure { try await self.create() }
        XCTAssertEqual(why, .branchInUse(branch))
        XCTAssertFalse(FileManager.default.fileExists(atPath: lane.path))
    }

    func testALaneWhoseFolderIsGoneComesBackWithItsCommits() async throws {
        try await create()
        try write("work", to: "src/b.swift", in: lane)
        try await git("add", "src/b.swift", in: lane)
        try await git("commit", "-qm", "work", in: lane)
        try FileManager.default.removeItem(at: lane)
        try await create(["scripts/local.env"])
        XCTAssertEqual(text("src/b.swift"), "work")
        XCTAssertEqual(text("scripts/local.env"), "secret")
    }

    func testABranchWithNothingOfItsOwnStartsAtMainsTip() async throws {
        try await git("branch", branch, "main")
        try write("two", to: "src/b.swift")
        try await git("add", "src/b.swift")
        try await git("commit", "-qm", "two")
        try await create()
        XCTAssertEqual(text("src/b.swift"), "two")
    }

    // MARK: - What is copied

    func testAFolderThatIsPartlyTrackedGetsItsMissingChildren() async throws {
        try write("tracked", to: "build/README")
        try await git("add", "-f", "build/README")
        try await git("commit", "-qm", "two")
        try write("changed in main's checkout", to: "build/README")
        try await create(["build"])
        XCTAssertEqual(text("build/README"), "tracked")
        XCTAssertEqual(text("build/hostd-release/arm64/hostd"), "daemon")
        let status = try await git("status", "--porcelain", in: lane)
        XCTAssertEqual(status, "")
    }

    /// git names only the folder: `build/`.
    func testAGlobReachesInsideAnIgnoredFolder() async throws {
        try await create(["build/*/arm64/host?"])
        XCTAssertEqual(text("build/hostd-release/arm64/hostd"), "daemon")
        XCTAssertNil(text("build/Debug/app"))
    }

    /// It would show as a new file there, for an agent to commit.
    func testAFileTheLaneDoesNotIgnoreIsNotCopied() async throws {
        try write("draft", to: "notes.txt")
        try write("token", to: "api.key")
        // Ignored in main's checkout only: the rule is not committed.
        try write("*.env\n*.db\n/build/\n*.key\n", to: ".gitignore")
        try await create(["notes.txt", "*.key", "scripts/local.env"])
        XCTAssertNil(text("notes.txt"))
        XCTAssertNil(text("api.key"))
        XCTAssertEqual(text("scripts/local.env"), "secret")
        let status = try await git("status", "--porcelain", in: lane)
        XCTAssertEqual(status, "")
    }

    func testOtherWorktreesAreNotCopied() async throws {
        try await git("worktree", "add", "-q", "-b", "side", repo.appendingPathComponent(".claude/worktrees/side").path, "main")
        try write("theirs", to: ".claude/worktrees/side/scripts/local.env")
        try write("mine", to: ".claude/settings.env")
        try await create(["**/*.env", ".claude"])
        XCTAssertEqual(text(".claude/settings.env"), "mine")
        XCTAssertNil(text(".claude/worktrees/side/scripts/local.env"))
        XCTAssertNil(text(".claude/worktrees/side/src/a.swift"))
    }

    /// The lane is at another depth, so a relative link out of the repository would dangle.
    func testLinksStillLeadWhereTheyDid() async throws {
        try write("shared", to: "shared/keys.env", in: base)
        try FileManager.default.createSymbolicLink(atPath: repo.appendingPathComponent("scripts/keys.env").path,
                                                   withDestinationPath: "../../shared/keys.env")
        try FileManager.default.createSymbolicLink(atPath: repo.appendingPathComponent("build/latest").path,
                                                   withDestinationPath: "hostd-release/arm64")
        try await create(["scripts/*.env", "build/hostd-release", "build/latest"])
        XCTAssertEqual(text("scripts/keys.env"), "shared")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: lane.appendingPathComponent("build/latest").path),
                       "hostd-release/arm64")
    }

    /// A folder the lane has as a link is not written through.
    func testNothingIsWrittenThroughALinkOfTheLane() async throws {
        try await create()
        let outside = base.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: lane.appendingPathComponent("build"), withDestinationURL: outside)
        try await create(["build/hostd-release", "scripts/local.env"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), [])
        XCTAssertEqual(text("scripts/local.env"), "secret")
    }

    func testIgnoredNamesEachPathWithItsSize() async throws {
        try await git("worktree", "add", "-q", "-b", "side", repo.appendingPathComponent(".claude/side").path, "main")
        let found = await lanes.ignored(in: repo.path)
        XCTAssertEqual(found.sorted { $0.path < $1.path }, [
            .init(path: "build", bytes: 10),
            .init(path: "build/Debug", bytes: 4),
            .init(path: "build/hostd-release", bytes: 6),
            .init(path: "scripts/local.env", bytes: 6),
            .init(path: "vendor/ssl-artifacts", bytes: 3),
            .init(path: "vendor/zip-artifacts", bytes: 3),
        ])
    }

    // MARK: - The landing worktree

    func testTheLandingWorktreeIsDetachedAndReused() async throws {
        let landing = base.appendingPathComponent("repo.fc/_landing")
        try await lanes.createLanding(checkout: repo.path, path: landing.path, copy: ["scripts/local.env"])
        let tip = try await git("rev-parse", "main"), head = try await git("rev-parse", "HEAD", in: landing)
        XCTAssertEqual(head, tip)
        let named = try await git("rev-parse", "--abbrev-ref", "HEAD", in: landing)
        XCTAssertEqual(named, "HEAD")
        XCTAssertEqual(text("scripts/local.env", in: landing), "secret")
        try await git("commit", "-q", "--allow-empty", "-m", "M", in: landing)
        let merge = try await git("rev-parse", "HEAD", in: landing)
        try await lanes.createLanding(checkout: repo.path, path: landing.path, copy: ["scripts/local.env", "vendor/*-artifacts"])
        let after = try await git("rev-parse", "HEAD", in: landing)
        XCTAssertEqual(after, merge, "reused as it is")
        XCTAssertEqual(text("vendor/ssl-artifacts/ssl.a", in: landing), "lib")
    }

    func testALandingFolderOnABranchIsRefused() async throws {
        try await create()
        let why = await failure { try await self.lanes.createLanding(checkout: self.repo.path, path: self.lane.path, copy: []) }
        XCTAssertEqual(why, .pathInUse(lane.path))
    }

    // MARK: - Removing a lane

    func testALaneWithUncommittedWorkIsKept() async throws {
        try await create(["scripts/local.env"])
        try write("new", to: "src/new.swift", in: lane)
        // A setting that hides new files from git's own check before a removal.
        try await git("config", "status.showUntrackedFiles", "no")
        try await assertKept(await remove(), because: "uncommitted")
        XCTAssertEqual(text("src/new.swift"), "new")
        try FileManager.default.removeItem(at: lane.appendingPathComponent("src/new.swift"))
        try write("edited", to: "src/a.swift", in: lane)
        try await assertKept(await remove(), because: "uncommitted")
        XCTAssertEqual(text("src/a.swift"), "edited")
    }

    func testALaneWithCommitsNotOnMainIsKept() async throws {
        try await create()
        try write("work", to: "src/b.swift", in: lane)
        try await git("add", "src/b.swift", in: lane)
        try await git("commit", "-qm", "work", in: lane)
        try await assertKept(await remove(), because: "commits that are not on main")
        // Nor is one whose last commits are on no branch at all.
        try await git("merge", "-q", "--ff-only", branch)
        try await git("checkout", "-q", "--detach", in: lane)
        try await git("commit", "-q", "--allow-empty", "-m", "loose", in: lane)
        try await assertKept(await remove(), because: "not on \(branch)")
    }

    /// An agent's own worktree in an ignored folder of the lane is invisible to `git status`.
    func testALaneWithAnotherWorktreeInsideIsKept() async throws {
        try await create()
        let inner = lane.appendingPathComponent(".claude/worktrees/side")
        try await git("worktree", "add", "-q", "-b", "side", inner.path, "main")
        try write("precious", to: "new.txt", in: inner)
        try await assertKept(await remove(), because: "another worktree is inside it")
        XCTAssertEqual(text("new.txt", in: inner), "precious")
    }

    func testALandedLaneIsRemoved() async throws {
        try await create(["scripts/local.env", "build/hostd-release"])
        try write("work", to: "src/b.swift", in: lane)
        try await git("add", "src/b.swift", in: lane)
        try await git("commit", "-qm", "work", in: lane)
        try await git("merge", "-q", "--no-ff", "-m", "land", branch)
        let removal = await remove()
        XCTAssertEqual(removal, .removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: lane.path))
        let branches = try await git("branch", "--list", branch)
        XCTAssertEqual(branches, "")
        XCTAssertEqual(text("scripts/local.env", in: repo), "secret")
        let again = await remove()
        XCTAssertEqual(again, .removed, "nothing is left to do")
    }

    func testARepositoryPathWithSpacesWorks() async throws {
        try await makeRepo(named: "my big repo")
        try write("q", to: "scripts/odd \"name\" ü.env")
        try await create(["scripts/*.env", "build/hostd-release"])
        XCTAssertEqual(text("scripts/local.env"), "secret")
        XCTAssertEqual(text("scripts/odd \"name\" ü.env"), "q")
        XCTAssertEqual(text("build/hostd-release/arm64/hostd"), "daemon")
        let removal = await remove()
        XCTAssertEqual(removal, .removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: lane.path))
    }
}
