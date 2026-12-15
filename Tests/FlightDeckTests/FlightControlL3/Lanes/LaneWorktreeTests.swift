import IntakeKit
import XCTest
@testable import FlightDeck

/// Runs real commands with the test's own HOME, so no git config of this Mac takes part.
private struct HomeRunner: CommandRunner {
    let home: URL
    /// A command to fail instead of running it.
    var refuses: @Sendable ([String]) -> Bool = { _ in false }
    func run(executable: String, arguments: [String], cwd: URL, environment: [String: String],
             processGroup: Bool, onSpawn: (@Sendable (Int32) -> Void)?) async throws -> CommandResult {
        if refuses(arguments) { return CommandResult(stdout: Data(), stderr: "fatal: refused by the test", exitCode: 128) }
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
        lanes = makeLanes()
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

    /// With a trash folder of the test's own: the default is the user's Trash.
    private func makeLanes(refuses: @escaping @Sendable ([String]) -> Bool = { _ in false },
                           trash: (@Sendable (URL) throws -> Void)? = nil) -> LaneWorktree {
        let folder = self.trash
        return LaneWorktree(runner: HomeRunner(home: base.appendingPathComponent("home"), refuses: refuses), loginPath: { nil },
                            trash: trash ?? { url in
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: url, to: folder.appendingPathComponent(url.lastPathComponent))
        })
    }

    private var trash: URL { base.appendingPathComponent("trash") }
    private var trashedLane: URL { trash.appendingPathComponent(lane.lastPathComponent) }

    /// The lane keeps everything: its folder, its place in git's list, its branch.
    private func assertUntouched(line: UInt = #line) async throws {
        XCTAssertTrue(FileManager.default.fileExists(atPath: lane.path), line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: trash.path), line: line)
        let listed = try await git("worktree", "list", "--porcelain")
        XCTAssertTrue(listed.contains("branch refs/heads/\(branch)"), listed, line: line)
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

    /// A project may keep its store elsewhere and link to it.
    func testATaskStoreBehindALinkIsNeverCopied() async throws {
        try await git("rm", "-rq", "--cached", ".beads")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("tools"), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: repo.appendingPathComponent(".beads"), to: repo.appendingPathComponent("tools/store"))
        try FileManager.default.createSymbolicLink(atPath: repo.appendingPathComponent(".beads").path, withDestinationPath: "tools/store")
        try write("kit", to: "tools/run.sh")
        try await create(["tools", "**/*.db", "tools/store/beads.db"])
        XCTAssertEqual(text("tools/run.sh"), "kit")
        XCTAssertFalse(FileManager.default.fileExists(atPath: lane.appendingPathComponent("tools/store").path))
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

    /// A build in the lane that writes through such a link would write into main's checkout.
    func testALinkIntoTheCheckoutLeadsToTheSamePlaceInTheLane() async throws {
        func link(_ path: String, to target: String) throws {
            try FileManager.default.createSymbolicLink(atPath: repo.appendingPathComponent(path).path, withDestinationPath: target)
        }
        func target(_ path: String) throws -> String {
            try FileManager.default.destinationOfSymbolicLink(atPath: lane.appendingPathComponent(path).path)
        }
        try write("shared", to: "shared/keys.env", in: base)
        let outside = base.appendingPathComponent("shared/keys.env").path
        try link("build/absolute", to: repo.appendingPathComponent("build/hostd-release").path)
        try link("build/around", to: "../../repo/build/hostd-release")
        try link("build/root", to: repo.path)
        try link("build/latest", to: "hostd-release/arm64")
        try link("build/outside", to: outside)
        try link("build/above", to: "../../shared/keys.env")
        try await create(["build"])
        for path in ["build/absolute", "build/around"] {
            XCTAssertEqual(CheckoutPath.real(lane.appendingPathComponent(path).path),
                           CheckoutPath.real(lane.appendingPathComponent("build/hostd-release").path), path)
        }
        XCTAssertEqual(CheckoutPath.real(lane.appendingPathComponent("build/root").path), CheckoutPath.real(lane.path))
        try write("rebuilt", to: "build/absolute/arm64/hostd", in: lane)
        XCTAssertEqual(text("build/hostd-release/arm64/hostd", in: repo), "daemon")
        XCTAssertEqual(try target("build/latest"), "hostd-release/arm64")
        XCTAssertEqual(try target("build/outside"), outside)
        XCTAssertEqual(try target("build/above"), "../../shared/keys.env")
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

    func testALaneInARebaseIsNamedAsOne() async throws {
        try await create()
        try write("lane", to: "src/a.swift", in: lane)
        try await git("add", "src/a.swift", in: lane)
        try await git("commit", "-q", "-m", "lane", in: lane)
        try write("main", to: "src/a.swift")
        try await git("add", "src/a.swift")
        try await git("commit", "-q", "-m", "main")
        _ = try? await git("rebase", "main", in: lane)
        let named = try await git("rev-parse", "--abbrev-ref", "HEAD", in: lane)
        XCTAssertEqual(named, "HEAD", "stopped on the conflict")
        let why = await failure { try await self.create() }
        guard case .git(let reason) = why else { return XCTFail("\(String(describing: why))") }
        XCTAssertTrue(reason.contains("rebase"), reason)
        try await assertKept(await remove(), because: "rebase")
    }

    func testAnEditGitWasToldToAssumeUnchangedKeepsTheLane() async throws {
        try await create()
        try await git("update-index", "--assume-unchanged", "src/a.swift", in: lane)
        try write("edited", to: "src/a.swift", in: lane)
        let status = try await git("status", "--porcelain", in: lane)
        XCTAssertEqual(status, "", "git says nothing about it")
        try await assertKept(await remove(), because: "src/a.swift")
        try await assertUntouched()
    }

    func testAnEditGitWasToldToSkipKeepsTheLane() async throws {
        try await create()
        try await git("update-index", "--skip-worktree", "src/a.swift", in: lane)
        try write("edited", to: "src/a.swift", in: lane)
        try await assertKept(await remove(), because: "src/a.swift")
        try await assertUntouched()
        // A file a sparse checkout leaves out has the same mark and nothing to lose.
        try FileManager.default.removeItem(at: lane.appendingPathComponent("src/a.swift"))
        let removal = await remove()
        XCTAssertEqual(removal, .removed)
    }

    /// What no check sees is in the Trash, whole.
    func testARepositoryInAnIgnoredFolderIsInTheTrash() async throws {
        try await create()
        let inner = lane.appendingPathComponent("tools/kit")
        try write("kit", to: "run.sh", in: inner)
        try await git("init", "-q", "-b", "main", in: inner)
        try await git("add", "-A", in: inner)
        try await git("commit", "-q", "-m", "unpushed", in: inner)
        try write("new", to: "new.txt", in: inner)
        let commit = try await git("rev-parse", "HEAD", in: inner)
        let removal = await remove()
        XCTAssertEqual(removal, .removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: lane.path))
        let kept = trashedLane.appendingPathComponent("tools/kit")
        let after = try await git("rev-parse", "HEAD", in: kept)
        XCTAssertEqual(after, commit)
        try await git("fsck", "--strict", in: kept)
        XCTAssertEqual(text("new.txt", in: kept), "new")
    }

    /// As on a disk that is not mounted. `prune` would forget it.
    func testAnotherWorktreeWhoseFolderIsMissingStaysRegistered() async throws {
        try await create()
        let disk = base.appendingPathComponent("disk"), away = base.appendingPathComponent("unmounted")
        let other = disk.appendingPathComponent("other")
        try await git("worktree", "add", "-q", "-b", "other", other.path, "main")
        try FileManager.default.moveItem(at: disk, to: away)
        let removal = await remove()
        XCTAssertEqual(removal, .removed)
        let listed = try await git("worktree", "list", "--porcelain")
        XCTAssertTrue(listed.contains("branch refs/heads/other"), listed)
        XCTAssertFalse(listed.contains(branch), listed)
        try FileManager.default.moveItem(at: away, to: disk)
        let status = try await git("status", "--porcelain", in: other)
        XCTAssertEqual(status, "")
    }

    func testAFailedMoveChangesNothing() async throws {
        try await create(["scripts/local.env"])
        lanes = makeLanes(trash: { _ in throw CocoaError(.featureUnsupported) })
        try await assertKept(await remove(), because: "could not be moved to the Trash")
        try await assertUntouched()
        XCTAssertEqual(text("scripts/local.env"), "secret")
        // A move that reports success and did nothing must not leave the folder to git, which deletes it.
        lanes = makeLanes(trash: { _ in })
        try await assertKept(await remove(), because: "could not be moved to the Trash")
        try await assertUntouched()
    }

    func testALaneGitCouldNotForgetIsFinishedLater() async throws {
        try await create()
        lanes = makeLanes(refuses: { $0.contains("worktree") && $0.contains("remove") })
        guard case .kept(let why) = await remove() else { return XCTFail("removed") }
        XCTAssertTrue(why.contains("Trash") && why.contains("refused by the test"), why)
        XCTAssertEqual(text("src/a.swift", in: trashedLane), "code")
        lanes = makeLanes()
        let removal = await remove()
        XCTAssertEqual(removal, .removed)
        let listed = try await git("worktree", "list", "--porcelain"), branches = try await git("branch", "--list", branch)
        XCTAssertFalse(listed.contains(branch), listed)
        XCTAssertEqual(branches, "")
    }

    func testALockedLaneIsKept() async throws {
        try await create()
        try await git("worktree", "lock", "--reason", "mine", lane.path)
        try await assertKept(await remove(), because: "locked")
        try await assertUntouched()
    }

    /// git itself refused this one; a move to the Trash would not.
    func testTheMainCheckoutIsNeverRemoved() async throws {
        let removal = await lanes.remove(checkout: repo.path, branch: "main", path: repo.path, main: "main")
        guard case .kept = removal else { return XCTFail("removed") }
        XCTAssertEqual(text("src/a.swift", in: repo), "code")
        XCTAssertFalse(FileManager.default.fileExists(atPath: trash.path))
    }

    func testWhenOnlyTheBranchIsLeftItSaysSo() async throws {
        try await create()
        try await git("checkout", "-q", "-b", "side")
        try await git("checkout", "-q", "main")
        try await git("commit", "-q", "--allow-empty", "-m", "two")
        try await git("merge", "-q", "--ff-only", "main", in: lane)
        // The lane is merged into main, and main is not what the main checkout is on.
        try await git("checkout", "-q", "side")
        for _ in 0..<2 {
            guard case .kept(let why) = await remove() else { return XCTFail("removed") }
            XCTAssertTrue(why.contains("only its branch") && why.contains("is on side, not on main"), why)
            XCTAssertFalse(FileManager.default.fileExists(atPath: lane.path))
        }
        try await git("checkout", "-q", "main")
        let removal = await remove()
        XCTAssertEqual(removal, .removed)
    }

    func testABranchLeftWithCommitsNotOnMainSaysSo() async throws {
        try await create()
        try await git("commit", "-q", "--allow-empty", "-m", "work", in: lane)
        try FileManager.default.removeItem(at: lane)
        guard case .kept(let why) = await remove() else { return XCTFail("removed") }
        XCTAssertTrue(why.contains("only its branch") && why.contains("commits that are not on main"), why)
        try await git("rev-parse", "--verify", "refs/heads/\(branch)")
    }

    /// git keeps a submodule's own repository with the worktree's record, and deletes it with that.
    func testALaneWithSubmodulesIsRemovedAndTheirCommitsAreInTheTrash() async throws {
        let library = base.appendingPathComponent("library")
        try write("lib", to: "lib.c", in: library)
        try await git("init", "-q", "-b", "main", in: library)
        try await git("add", "-A", in: library)
        try await git("commit", "-q", "-m", "lib", in: library)
        try await git("-c", "protocol.file.allow=always", "submodule", "add", "-q", library.path, "vendor/lib")
        try await git("commit", "-q", "-m", "submodule")
        try await create()
        try await git("-c", "protocol.file.allow=always", "submodule", "update", "-q", "--init", in: lane)
        let inner = lane.appendingPathComponent("vendor/lib")
        try await git("commit", "-q", "--allow-empty", "-m", "unpushed", in: inner)
        let commit = try await git("rev-parse", "HEAD", in: inner)
        try await git("add", "vendor/lib", in: lane)
        try await git("commit", "-q", "-m", "bump", in: lane)
        try await git("merge", "-q", "--ff-only", branch)
        let removal = await remove()
        XCTAssertEqual(removal, .removed)
        XCTAssertEqual(text("vendor/lib/lib.c", in: trashedLane), "lib")
        let store = trash.appendingPathComponent("modules/vendor/lib")
        let found = try await git("--git-dir", store.path, "--work-tree", base.path, "cat-file", "-t", commit, in: base)
        XCTAssertEqual(found, "commit")
        let listed = try await git("worktree", "list", "--porcelain")
        XCTAssertFalse(listed.contains(branch), listed)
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
