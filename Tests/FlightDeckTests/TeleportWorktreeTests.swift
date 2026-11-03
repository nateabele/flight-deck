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
        // A test may have made `info/` read-only; removal needs it writable again.
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: main + "/.git/info")
        try? FileManager.default.removeItem(at: temp)
    }

    /// Real git, except that `rev-parse --verify` fails the way a corrupt `packed-refs` makes it.
    private struct BrokenRefLookup: GitRunning {
        func output(_ args: [String], in dir: String) throws -> GitProcess.Output {
            if args.starts(with: ["rev-parse", "--verify"]) {
                return GitProcess.Output(
                    status: 128, output: "", error: "fatal: unexpected line in .git/packed-refs: garbage")
            }
            return try ShellGit().output(args, in: dir)
        }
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

    // MARK: - Hardening (H3)

    /// The exclude entry is housekeeping: an unwritable `info/` must not cost the teleport.
    func testReadOnlyInfoDirectoryStillCreatesTheWorktree() throws {
        let info = main + "/.git/info"
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: info)

        let path = try TeleportWorktree.prepare(checkout: main, repo: "acme/widget", branch: "feature", shortID: "abc")

        XCTAssertEqual(try current(path), "feature")
        let exclude = (try? String(contentsOfFile: info + "/exclude", encoding: .utf8)) ?? ""
        XCTAssertFalse(exclude.contains(".claude/worktrees/"), "the write was refused, so the test proves nothing")
    }

    func testExcludeEntryIsWrittenOnce() throws {
        _ = try TeleportWorktree.prepare(checkout: main, repo: "acme/widget", branch: nil, shortID: "abc")
        _ = try TeleportWorktree.prepare(checkout: main, repo: "acme/widget", branch: nil, shortID: "abc")
        let exclude = try String(contentsOfFile: main + "/.git/info/exclude", encoding: .utf8)
        XCTAssertEqual(exclude.components(separatedBy: ".claude/worktrees/").count - 1, 1)
    }

    func testGitFailureCarriesStderr() {
        XCTAssertThrowsError(try ShellGit().run(["rev-parse", "--verify", "refs/heads/nope"], in: main)) { error in
            guard case .gitFailed(let message)? = error as? TeleportWorktreeError else {
                return XCTFail("expected gitFailed, got \(error)")
            }
            XCTAssertTrue(message.contains("exited 128"), message)
            XCTAssertTrue(message.contains("Needed a single revision"), message)
        }
    }

    func testStderrIsBoundedToItsTail() {
        let long = Data((String(repeating: "x", count: 5_000) + "the reason").utf8)
        let tail = GitProcess.tail(long)
        XCTAssertEqual(tail.utf8.count, GitProcess.errorLimit)
        XCTAssertTrue(tail.hasSuffix("the reason"))
    }

    /// A ref lookup git could not answer is an error, not "no such branch": reading it as
    /// absent would quietly teleport onto a detached default branch.
    func testBrokenRefLookupThrowsRatherThanDetaching() {
        XCTAssertThrowsError(try TeleportWorktree.prepare(
            checkout: main, repo: "acme/widget", branch: "feature", shortID: "abc", git: BrokenRefLookup()
        )) { error in
            guard case .gitFailed(let message)? = error as? TeleportWorktreeError else {
                return XCTFail("expected gitFailed, got \(error)")
            }
            XCTAssertTrue(message.contains("packed-refs"), message)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: main + "/.claude/worktrees/teleport-abc"))
    }

    /// A worktree whose directory was deleted (rm, Finder) stays registered, and `worktree add`
    /// refuses its path. A fresh teleport skips it; a rebuild of that very path (`preferredPath`)
    /// prunes the stale registration and gets it back — the path is what lets `--resume` find
    /// the transcript claude wrote there.
    func testDeletedButRegisteredPathIsSkippedUnlessPreferred() throws {
        let first = try TeleportWorktree.prepare(checkout: main, repo: "acme/widget", branch: nil, shortID: "abc")
        try FileManager.default.removeItem(atPath: first)

        let second = try TeleportWorktree.prepare(checkout: main, repo: "acme/widget", branch: nil, shortID: "abc")
        XCTAssertEqual(second, main + "/.claude/worktrees/teleport-abc-2")

        let rebuilt = try TeleportWorktree.prepare(
            checkout: main, repo: "acme/widget", branch: nil, shortID: "abc", preferredPath: first)
        XCTAssertEqual(rebuilt, first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first + "/.git"))
    }

    /// R1, end to end through the store: a teleport tab whose worktree was deleted by hand is
    /// restored into the same path and resumes the transcript written there — no `-2`, no second
    /// teleport under the same session id.
    @MainActor
    func testRestoreAfterAHandDeletedWorktreeResumesInTheSamePath() async throws {
        let cloudID = CloudSessionID(rawValue: "session_01FieldLevelEncrypt1")
        let worktree = try TeleportWorktree.prepare(
            checkout: main, repo: "acme/widget", branch: nil, shortID: cloudID.shortID)
        try FileManager.default.removeItem(atPath: worktree)

        let index = try SQLiteSearchIndex(at: temp.appendingPathComponent("index.sqlite"))
        try index.upsertCloudSessions([CloudSessionSummary(
            id: cloudID, title: "Encrypt", repo: "acme/widget", branch: nil, baseRevision: nil,
            state: .idle, createdAt: Date(timeIntervalSince1970: 0), updatedAt: Date(timeIntervalSince1970: 0),
            origin: nil)], account: SessionStore.builtInClaudeAccountID, listedAt: Date())
        let tab = UUID(), local = UUID()
        let persistence = TeleportLaunchTests.FakePersistence()
        persistence.stored = SessionSnapshot(
            sessions: [.init(
                id: tab, title: "Encrypt", workingDirectory: main, transcriptDirectory: worktree,
                pinnedConversationID: local, activity: "busy", agent: .claude, cloudSessionID: cloudID.rawValue
            )],
            selectedSessionID: tab, sessionCounter: 1
        )
        let provider = TeleportLaunchTests.CapturingProvider()
        let store = SessionStore(provider: provider, persistence: persistence)
        store.titleResolver = { _, _, done in done(nil) }
        store.searchIndex = index
        let written = ClaudeSession.encodedProjectDirName(for: worktree)
        store.transcriptFileExists = { $0.deletingLastPathComponent().lastPathComponent == written }

        XCTAssertTrue(store.restore())
        await store.settleTeardownsForTesting()

        let config = try XCTUnwrap(provider.configs.last)
        XCTAssertEqual(config.workingDirectory, worktree, "the same path, not teleport-…-2")
        let input = try XCTUnwrap(config.initialInput)
        XCTAssertTrue(input.hasPrefix("claude --resume \(local.uuidString.lowercased())"), input)
        XCTAssertFalse(FileManager.default.fileExists(atPath: worktree + "-2"))
    }

    func testPreferredPathIsUsedWhenFree() throws {
        _ = try TeleportWorktree.prepare(checkout: main, repo: "acme/widget", branch: nil, shortID: "abc")
        let lost = try TeleportWorktree.prepare(checkout: main, repo: "acme/widget", branch: nil, shortID: "abc")
        try git(["worktree", "remove", "--force", lost], in: main)

        let again = try TeleportWorktree.prepare(
            checkout: main, repo: "acme/widget", branch: nil, shortID: "abc", preferredPath: lost)
        XCTAssertEqual(again, lost)

        // Never a path outside `.claude/worktrees/`, whatever a persisted tab says.
        let elsewhere = try TeleportWorktree.prepare(
            checkout: main, repo: "acme/widget", branch: nil, shortID: "abc", preferredPath: temp.path + "/teleport-x")
        XCTAssertEqual(elsewhere, main + "/.claude/worktrees/teleport-abc-3")
    }

    // MARK: - I4: the network commands have a deadline

    /// A git that answers `config` like a checkout of acme/widget and hangs on `fetch` and
    /// `ls-remote` — through a child, so the hung process is not the one git itself started.
    static func hangingGit(in directory: URL) throws -> String {
        let path = directory.appendingPathComponent("hanging-git").path
        try """
        #!/bin/sh
        printf '%s\\n' "$*" >> "$0.log"
        env | grep -E '^GIT_(TERMINAL_PROMPT|SSH_COMMAND)=' >> "$0.log"
        case "$1" in
          config) [ "$2" = "--get-regexp" ] && echo "remote.gh.url https://github.com/acme/widget.git"; exit 0 ;;
          fetch|ls-remote) sleep 20 ;;
        esac
        exit 1
        """.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return path
    }

    func testAHungFetchTimesOut() throws {
        let fake = try Self.hangingGit(in: temp)
        let git = ShellGit(networkTimeout: 0.5, command: [fake])
        let started = Date()

        XCTAssertThrowsError(try TeleportWorktree.prepare(
            checkout: main, repo: "acme/widget", branch: nil, shortID: "abc", git: git
        )) { error in
            XCTAssertEqual(error as? TeleportWorktreeError, .gitFailed("git fetch timed out after 0.5 s"))
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "the hung child must not hold the call open")
        let log = try String(contentsOfFile: fake + ".log", encoding: .utf8)
        XCTAssertTrue(log.contains("GIT_TERMINAL_PROMPT=0"), log)
        XCTAssertTrue(log.contains("GIT_SSH_COMMAND=ssh -o BatchMode=yes"), log)
    }

    /// The production deadline reads as whole seconds.
    func testTimeoutMessageNamesTheWholeSecondsWhenWhole() {
        XCTAssertEqual(GitProcess.TimedOut(seconds: 120).message(for: ["fetch", "gh"]), "git fetch timed out after 120 s")
    }

    func testNoMatchingRemoteThrows() {
        XCTAssertThrowsError(
            try TeleportWorktree.prepare(checkout: main, repo: "nobody/nothing", branch: nil, shortID: "abc")
        ) { error in
            XCTAssertEqual(error as? TeleportWorktreeError, .noMatchingRemote("nobody/nothing"))
        }
    }
}
