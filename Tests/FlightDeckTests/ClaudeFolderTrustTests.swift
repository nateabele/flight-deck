import IntakeKit
import XCTest
@testable import FlightDeck

/// Folder trust carried between claude accounts — read side only. Exactly the folder asked
/// about; a trusted parent is a wider grant and carries nothing.
final class ClaudeFolderTrustTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("folder-trust-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func home(_ name: String, trusting projects: [String: Bool]) throws -> URL {
        let home = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let body = ["projects": projects.mapValues { ["hasTrustDialogAccepted": $0] }]
        try JSONSerialization.data(withJSONObject: body)
            .write(to: home.appendingPathComponent(".claude.json"))
        return home
    }

    func testTheExactFolderTrustedElsewhereCarries() throws {
        let other = try home(".claude-a", trusting: ["/work/tessera": true])
        let mine = try home(".claude-b", trusting: [:])
        XCTAssertTrue(ClaudeFolderTrust.anyTrusts("/work/tessera", homes: [mine, other]))
    }

    func testATrustedParentDoesNotCarry() throws {
        let other = try home(".claude-a", trusting: ["/work": true])
        XCTAssertFalse(ClaudeFolderTrust.anyTrusts("/work/tessera", homes: [other]))
    }

    // MARK: A branch's worktree

    private let lane = LaneRef(branch: "fc/a-1a2b3c4d", worktree: "/work/tessera.fc/a-1a2b3c4d", index: 1)

    private func carries(_ folder: String, repository: String?, lane: LaneRef?, trusting: [String]) throws -> Bool {
        let other = try home(".claude-\(UUID().uuidString)", trusting: Dictionary(uniqueKeysWithValues: trusting.map { ($0, true) }))
        return ClaudeFolderTrust.carries(to: folder, scope: repository.map { .repository($0) } ?? .folder,
                                         lane: lane, project: "/work/tessera", homes: [other])
    }

    func testALaneOfATrustedProjectIsTrusted() throws {
        XCTAssertTrue(try carries(lane.worktree, repository: "/work/tessera", lane: lane, trusting: ["/work/tessera"]))
        XCTAssertTrue(try carries(lane.worktree, repository: nil, lane: lane, trusting: ["/work/tessera"]),
                      "an older claude asks about the folder alone")
        XCTAssertFalse(try carries(lane.worktree, repository: "/work/tessera", lane: lane, trusting: ["/work"]),
                       "a parent of the project is still a wider grant")
        XCTAssertFalse(try carries(lane.worktree, repository: "/work/tessera", lane: lane, trusting: []))
    }

    /// Flight Deck made the lane's folder and no other. A yes there is a decision nobody made.
    func testASiblingFolderIsNot() throws {
        let trusting = ["/work/tessera"]
        for folder in ["/work/tessera.fc/other", "/work/tessera.fc", "/work/tessera/sub", lane.worktree + "/sub"] {
            XCTAssertFalse(try carries(folder, repository: "/work/tessera", lane: lane, trusting: trusting), folder)
            XCTAssertFalse(try carries(folder, repository: nil, lane: lane, trusting: trusting), folder)
        }
        XCTAssertFalse(try carries(lane.worktree, repository: "/work/tessera", lane: nil, trusting: trusting),
                       "a worktree the user made, in a tab that has no lane")
        XCTAssertFalse(try carries(lane.worktree, repository: "/work/another", lane: lane, trusting: trusting + ["/work/another"]),
                       "a yes would trust a repository that is not the project")
    }

    /// The longer yes trusts a whole repository, which nobody agreed to by trusting one folder in it.
    func testAYesToAWholeRepositoryIsNotCarriedFromAFolder() throws {
        XCTAssertFalse(try carries("/work/tessera/sub", repository: "/work/tessera", lane: nil, trusting: ["/work/tessera/sub"]))
        let home = try home(".claude-x", trusting: [lane.worktree: true, "/work/tessera": true])
        XCTAssertFalse(ClaudeFolderTrust.carries(to: lane.worktree, scope: .repository(nil), lane: lane,
                                                 project: "/work/tessera", homes: [home]), "a repository it could not read")
    }

    func testAnEntryWithoutAcceptanceDoesNotCarry() throws {
        let other = try home(".claude-a", trusting: ["/work/tessera": false])
        XCTAssertFalse(ClaudeFolderTrust.anyTrusts("/work/tessera", homes: [other]))
    }

    func testAMissingOrBrokenConfigTrustsNothing() throws {
        let broken = root.appendingPathComponent(".claude-broken", isDirectory: true)
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: broken.appendingPathComponent(".claude.json"))
        let missing = root.appendingPathComponent(".claude-missing", isDirectory: true)
        XCTAssertFalse(ClaudeFolderTrust.anyTrusts("/work/tessera", homes: [broken, missing]))
    }

    func testTheBuiltInHomeAlsoReadsTheConfigBesideIt() throws {
        let builtIn = root.appendingPathComponent(".claude", isDirectory: true)
        try FileManager.default.createDirectory(at: builtIn, withIntermediateDirectories: true)
        XCTAssertEqual(ClaudeFolderTrust.configs(forHome: builtIn, builtInHome: builtIn).map(\.path), [
            builtIn.appendingPathComponent(".claude.json").path,
            root.appendingPathComponent(".claude.json").path,
        ])
    }
}
