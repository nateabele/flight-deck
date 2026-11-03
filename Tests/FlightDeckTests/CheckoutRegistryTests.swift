// Tests/FlightDeckTests/CheckoutRegistryTests.swift
import Foundation
import XCTest
@testable import FlightDeck

final class CheckoutRegistryTests: XCTestCase {
    private struct FakeGit: GitRemoteReading {
        var remotes: [String: [String]]
        func remoteURLs(at path: String) -> [String] { remotes[path] ?? [] }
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

    func testRecordPersistsAcrossInstances() throws {
        let when = Date(timeIntervalSince1970: 1_000_000)
        KnownProjects(directory: temp).record("/some/project", at: when)
        let reloaded = KnownProjects(directory: temp).all
        XCTAssertEqual(reloaded.map(\.path), ["/some/project"])
        XCTAssertEqual(reloaded.first?.lastUsed, when)
    }
}
