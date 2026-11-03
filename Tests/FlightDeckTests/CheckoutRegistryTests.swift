// Tests/FlightDeckTests/CheckoutRegistryTests.swift
import Foundation
import XCTest
@testable import FlightDeck

final class CheckoutRegistryTests: XCTestCase {
    private struct FakeGit: GitRemoteReading {
        var remotes: [String: [String]]
        var mains: [String: String] = [:]
        func remoteURLs(at path: String) -> [String] { remotes[path] ?? [] }
        func mainCheckout(of path: String) -> String? { mains[path] }
    }

    private var temp: URL!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("CheckoutRegistryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: temp)
    }

    private func makeDir(_ name: String) throws -> String {
        let url = temp.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    func testNormalizesSSHAndHTTPS() {
        for remote in [
            "git@github.com:Orchard/beacon.git", "https://github.com/Orchard/Beacon",
            "ssh://git@github.com/orchard/beacon",
        ] {
            XCTAssertEqual(CheckoutRegistry.normalizedRepo(fromRemoteURL: remote), "orchard/beacon", remote)
        }
        XCTAssertNil(CheckoutRegistry.normalizedRepo(fromRemoteURL: "https://gitlab.com/x/y"))
    }

    func testMatchesAnyRemoteNotJustOrigin() async throws {
        let path = try makeDir("a")
        let known = KnownProjects(directory: temp)
        known.record(path, at: Date())
        let git = FakeGit(remotes: [path: [
            "https://github.com/nateabele/beacon", "git@github.com:Orchard/beacon.git",
        ]])
        let registry = CheckoutRegistry(known: known, git: git, transcriptCWDs: { [] })
        await registry.refresh()
        let found = await registry.checkout(forRepo: "orchard/beacon", sidebar: [])
        XCTAssertEqual(found, path)
    }

    func testSidebarBeatsRecency() async throws {
        let sidebar = try makeDir("sidebar")
        let recent = try makeDir("recent")
        let known = KnownProjects(directory: temp)
        known.record(sidebar, at: Date(timeIntervalSince1970: 1))
        known.record(recent, at: Date())
        let url = "git@github.com:o/r.git"
        let registry = CheckoutRegistry(
            known: known, git: FakeGit(remotes: [sidebar: [url], recent: [url]]), transcriptCWDs: { [] }
        )
        await registry.refresh()
        let withSidebar = await registry.checkout(forRepo: "o/r", sidebar: [sidebar])
        XCTAssertEqual(withSidebar, sidebar)
        let withoutSidebar = await registry.checkout(forRepo: "o/r", sidebar: [])
        XCTAssertEqual(withoutSidebar, recent)
    }

    func testMissingPathsAreSkipped() async throws {
        let live = try makeDir("live")
        let gone = temp.appendingPathComponent("gone").path
        let known = KnownProjects(directory: temp)
        known.record(live, at: Date(timeIntervalSince1970: 1))
        known.record(gone, at: Date())
        let url = "https://github.com/o/r"
        let registry = CheckoutRegistry(
            known: known, git: FakeGit(remotes: [live: [url], gone: [url]]), transcriptCWDs: { [gone] }
        )
        await registry.refresh()
        let found = await registry.checkout(forRepo: "o/r", sidebar: [gone])
        XCTAssertEqual(found, live)
    }

    func testTranscriptWorkingDirectoriesAreCandidates() async throws {
        let path = try makeDir("t")
        let registry = CheckoutRegistry(
            known: KnownProjects(directory: temp),
            git: FakeGit(remotes: [path: ["https://github.com/o/r"]]),
            transcriptCWDs: { [path] }
        )
        await registry.refresh()
        let found = await registry.checkout(forRepo: "O/R", sidebar: [])
        XCTAssertEqual(found, path)
    }

    // MARK: - Hardening (H2)

    /// A directory whose `.git` is a directory: a main checkout.
    private func makeCheckout(_ name: String) throws -> String {
        let path = try makeDir(name)
        _ = try makeDir(name + "/.git")
        return path
    }

    /// A directory whose `.git` is a file: a linked worktree.
    private func makeWorktree(_ name: String) throws -> String {
        let path = try makeDir(name)
        try "gitdir: /elsewhere\n".write(toFile: path + "/.git", atomically: true, encoding: .utf8)
        return path
    }

    func testMainCheckoutBeatsAMoreRecentLinkedWorktree() async throws {
        let main = try makeCheckout("main")
        let linked = try makeWorktree("linked")
        let known = KnownProjects(directory: temp)
        known.record(main, at: Date(timeIntervalSince1970: 1))
        known.record(linked, at: Date())
        let url = "git@github.com:o/r.git"
        let registry = CheckoutRegistry(
            known: known, git: FakeGit(remotes: [main: [url], linked: [url]], mains: [linked: main]),
            transcriptCWDs: { [] })
        await registry.refresh()
        let found = await registry.checkout(forRepo: "o/r", sidebar: [])
        XCTAssertEqual(found, main)
    }

    /// An old teleport's worktree is the only candidate: the teleport goes to its main checkout,
    /// never into a worktree inside a worktree.
    func testOnlyATeleportWorktreeResolvesToItsMainCheckout() async throws {
        let main = try makeCheckout("main")
        let teleport = try makeWorktree("main/.claude/worktrees/teleport-abc")
        let url = "https://github.com/o/r"
        let registry = CheckoutRegistry(
            known: KnownProjects(directory: temp),
            git: FakeGit(remotes: [main: [url], teleport: [url]], mains: [teleport: main]),
            transcriptCWDs: { [teleport] })
        await registry.refresh()
        let found = await registry.checkout(forRepo: "o/r", sidebar: [])
        XCTAssertEqual(found, main)
        let fromSidebar = await registry.checkout(forRepo: "o/r", sidebar: [teleport])
        XCTAssertEqual(fromSidebar, main, "an open teleport tab's directory is not the checkout either")
    }

    func testTeleportWorktreeWithoutAKnownMainIsNeverReturned() async throws {
        let teleport = try makeWorktree("gone/.claude/worktrees/teleport-abc")
        let url = "https://github.com/o/r"
        let registry = CheckoutRegistry(
            known: KnownProjects(directory: temp), git: FakeGit(remotes: [teleport: [url]]),
            transcriptCWDs: { [teleport] })
        await registry.refresh()
        let found = await registry.checkout(forRepo: "o/r", sidebar: [teleport])
        XCTAssertNil(found)
    }

    /// Real git: a linked worktree's main checkout is the parent of its common git dir.
    func testShellReaderFindsALinkedWorktreesMainCheckout() throws {
        let main = try makeDir("real")
        let git = ShellGit()
        _ = try git.run(["init", "-q", "-b", "main"], in: main)
        _ = try git.run(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "one"], in: main)
        let linked = temp.appendingPathComponent("real-linked").path
        _ = try git.run(["worktree", "add", "-q", "--detach", linked, "HEAD"], in: main)

        let reader = ShellGitRemoteReader()
        let resolved = URL(fileURLWithPath: main).resolvingSymlinksInPath().path
        XCTAssertEqual(reader.mainCheckout(of: linked).map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }, resolved)
        XCTAssertEqual(reader.mainCheckout(of: main).map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }, resolved)
    }

    /// M5. Real git: a linked worktree, a subfolder of one, and a subfolder of the main
    /// checkout all stand for the main checkout; a folder outside any repository for itself.
    func testMainCheckoutForAWorktreeOrSubfolder() throws {
        let main = try makeDir("picked")
        let git = ShellGit()
        _ = try git.run(["init", "-q", "-b", "main"], in: main)
        _ = try git.run(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "one"], in: main)
        let linked = main + "/.claude/worktrees/teleport-abc"
        _ = try git.run(["worktree", "add", "-q", "--detach", linked, "HEAD"], in: main)
        let sub = try makeDir("picked/src/deep")
        try FileManager.default.createDirectory(atPath: linked + "/lib", withIntermediateDirectories: true)
        let plain = try makeDir("plain")

        let reader = ShellGitRemoteReader()
        func resolved(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }
        for path in [main, linked, sub, linked + "/lib"] {
            XCTAssertEqual(resolved(CheckoutRegistry.mainCheckout(for: path, git: reader)), resolved(main), path)
        }
        XCTAssertEqual(CheckoutRegistry.mainCheckout(for: plain, git: reader), plain)
    }

    func testRecencyTieBreaksByPath() async throws {
        let b = try makeCheckout("b")
        let a = try makeCheckout("a")
        let when = Date(timeIntervalSince1970: 1_000)
        let known = KnownProjects(directory: temp)
        known.record(b, at: when)
        known.record(a, at: when)
        let url = "https://github.com/o/r"
        let registry = CheckoutRegistry(
            known: known, git: FakeGit(remotes: [a: [url], b: [url]]), transcriptCWDs: { [] })
        await registry.refresh()
        for _ in 0..<5 {
            let found = await registry.checkout(forRepo: "o/r", sidebar: [])
            XCTAssertEqual(found, a)
        }
    }

    func testRecordPersistsAcrossInstances() throws {
        let when = Date(timeIntervalSince1970: 1_000_000)
        KnownProjects(directory: temp).record("/some/project", at: when)
        let reloaded = KnownProjects(directory: temp).all
        XCTAssertEqual(reloaded.map(\.path), ["/some/project"])
        XCTAssertEqual(reloaded.first?.lastUsed, when)
    }
}
