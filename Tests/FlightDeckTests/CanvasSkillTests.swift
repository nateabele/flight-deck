import XCTest
@testable import FlightDeck

final class CanvasSkillTests: XCTestCase {
    private var root: URL!
    private var source: URL { root.appendingPathComponent("source") }
    private var skills: URL { root.appendingPathComponent("account/skills") }
    private func target(_ path: String = "SKILL.md", at skills: URL? = nil) -> URL {
        (skills ?? self.skills).appendingPathComponent("flightdeck-canvas/" + path)
    }
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("canvas-skill-" + UUID().uuidString)
        try put("v1", source.appendingPathComponent("SKILL.md"))
        try put("recipe1", source.appendingPathComponent("references/commands.md"))
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }
    private func put(_ value: String, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(value.utf8).write(to: url, options: .atomic)
    }
    private func text(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }
    @discardableResult private func sync(_ enabled: Bool = true, at skills: URL? = nil) throws -> Bool {
        try CanvasSkill.reconcile(source: source, skillsRoot: skills ?? self.skills, enabled: enabled)
    }
    func testDestinationIdentitySurvivesDirectoryCreation() throws {
        let before = skills.standardizedFileURL
        try FileManager.default.createDirectory(at: skills, withIntermediateDirectories: true)
        XCTAssertTrue(CanvasSkill.sameRoot(before, skills), "Foundation changes the directory hint after creation")
    }
    func testDisabledFreshInstallExposesNothing() throws {
        XCTAssertFalse(try sync(false))
        XCTAssertFalse(FileManager.default.fileExists(atPath: skills.path))
    }
    func testEnableDisableReenableDeliversReferencesAndRemovesOnlyOwnedBytes() throws {
        XCTAssertTrue(try sync())
        XCTAssertEqual(try text(target()), "v1")
        XCTAssertEqual(try text(target("references/commands.md")), "recipe1")
        XCTAssertTrue(try sync(false))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target().path))
        XCTAssertTrue(try sync())
        XCTAssertEqual(try text(target()), "v1")
    }
    func testUpdateAndRestoredLifecycleRefreshWithoutRewritingCurrentFiles() throws {
        try sync()
        XCTAssertFalse(try sync())
        try put("v2", source.appendingPathComponent("SKILL.md"))
        XCTAssertTrue(try sync())
        XCTAssertEqual(try text(target()), "v2")
    }
    func testUserEditSurvivesUpdateDisableAndReenablePerFile() throws {
        try sync()
        try put("my text", target())
        try put("my recipe", target("references/commands.md"))
        try put("v2", source.appendingPathComponent("SKILL.md"))
        try sync(); try sync(false); try sync()
        XCTAssertEqual(try text(target()), "my text")
        XCTAssertEqual(try text(target("references/commands.md")), "my recipe")
    }
    func testFileAndWholeDirectoryDeletionSurviveDisableReenableAndUpdate() throws {
        for whole in [false, true] {
            let destination = root.appendingPathComponent(whole ? "whole/skills" : "file/skills")
            try sync(at: destination)
            try FileManager.default.removeItem(at: whole ? target(at: destination).deletingLastPathComponent() : target(at: destination))
            try sync(false, at: destination)
            try put("v2", source.appendingPathComponent("SKILL.md"))
            try sync(at: destination)
            XCTAssertFalse(FileManager.default.fileExists(atPath: target(at: destination).path))
        }
    }
    func testWholeDirectoryDeletedWhileDisabledWithAnEditedReferenceStaysDeleted() throws {
        try sync()
        try put("my recipe", target("references/commands.md"))
        try sync(false)
        try FileManager.default.removeItem(at: target().deletingLastPathComponent())
        try sync()
        XCTAssertFalse(FileManager.default.fileExists(atPath: target().path))
    }
    func testReferenceDeletionAndSourceRemovalAreOwnedIndependently() throws {
        try sync()
        try FileManager.default.removeItem(at: target("references/commands.md"))
        try sync(); try sync(false); try sync()
        XCTAssertFalse(FileManager.default.fileExists(atPath: target("references/commands.md").path))
        try put("new", source.appendingPathComponent("references/new.md")); try sync()
        XCTAssertEqual(try text(target("references/new.md")), "new")
        try FileManager.default.removeItem(at: source.appendingPathComponent("references/new.md")); try sync()
        XCTAssertFalse(FileManager.default.fileExists(atPath: target("references/new.md").path))
    }
    func testSeparateAccountsAndUnrelatedSkillsAndConfigAreUntouched() throws {
        let other = root.appendingPathComponent("other/skills")
        let config = root.appendingPathComponent("account/config.toml")
        try put("user config", config)
        let delegate = skills.appendingPathComponent("flightdeck-delegate/SKILL.md")
        let peer = skills.appendingPathComponent("peer-messaging/SKILL.md")
        try put("delegate", delegate); try put("peer", peer)
        try sync(); try sync(at: other); try sync(false)
        XCTAssertEqual(try text(target(at: other)), "v1")
        XCTAssertEqual(try text(delegate), "delegate"); XCTAssertEqual(try text(peer), "peer")
        XCTAssertEqual(try text(config), "user config")
    }
    func testExistingUserSkillIsNeverAdoptedOrReplaced() throws {
        try put("user owned", target())
        try sync(); try sync(false)
        XCTAssertEqual(try text(target()), "user owned")
        XCTAssertFalse(FileManager.default.fileExists(atPath: target("references/commands.md").path))
    }
    func testCancellationImmediatelyAfterInitialMkdirRecoversAcrossDisableAndRestart() throws {
        let fm = FileManager.default
        let folder = target().deletingLastPathComponent()
        let marker = skills.appendingPathComponent(CanvasSkill.manifestName)
        _ = try CanvasSkill.reconcile(source: source, skillsRoot: skills, enabled: true,
                                      isCurrent: { !(fm.fileExists(atPath: folder.path) && !fm.fileExists(atPath: marker.path)) })
        // This predicate is the exact pre-intent interruption reproduced by review R1.
        XCTAssertFalse(fm.fileExists(atPath: folder.path) && !fm.fileExists(atPath: marker.path))
        try sync(false)
        // No in-memory owner is reused: recovery must rely only on the external manifest.
        try CanvasSkill.reconcile(source: source, skillsRoot: skills, enabled: true)
        XCTAssertEqual(try text(target()), "v1")
        XCTAssertEqual(try text(target("references/commands.md")), "recipe1")
    }
    func testInterruptedInitialIntentBeforeMkdirRecoversAfterRestart() throws {
        let fm = FileManager.default
        let folder = target().deletingLastPathComponent()
        let marker = skills.appendingPathComponent(CanvasSkill.manifestName)
        _ = try CanvasSkill.reconcile(source: source, skillsRoot: skills, enabled: true,
                                      isCurrent: { !(fm.fileExists(atPath: marker.path) && !fm.fileExists(atPath: folder.path)) })
        try sync(false)
        try CanvasSkill.reconcile(source: source, skillsRoot: skills, enabled: true)
        XCTAssertEqual(try text(target()), "v1")
    }
    func testUnmarkedEmptyUserFolderIsNeverAdoptedOrRemoved() throws {
        let folder = target().deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try sync(); try sync(false); try sync()
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: skills.appendingPathComponent(CanvasSkill.manifestName).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target().path))
    }
    func testRevokedGenerationCannotPublishFiles() throws {
        XCTAssertFalse(try CanvasSkill.reconcile(source: source, skillsRoot: skills, enabled: true, isCurrent: { false }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: skills.path))
    }
    func testDisableBetweenOwnershipIntentAndPublicationDoesNotCreateUserTombstone() throws {
        let marker = skills.appendingPathComponent(CanvasSkill.manifestName)
        _ = try CanvasSkill.reconcile(source: source, skillsRoot: skills, enabled: true,
                                      isCurrent: { !FileManager.default.fileExists(atPath: marker.path) })
        XCTAssertFalse(FileManager.default.fileExists(atPath: target().path))
        try sync(false); try sync()
        XCTAssertEqual(try text(target()), "v1")
    }
    func testInterruptedUpdateStillOwnsOldBytesForDisableAndReenable() throws {
        try sync()
        let marker = skills.appendingPathComponent(CanvasSkill.manifestName)
        let before = try Data(contentsOf: marker)
        try put("v2", source.appendingPathComponent("SKILL.md"))
        _ = try CanvasSkill.reconcile(source: source, skillsRoot: skills, enabled: true,
                                      isCurrent: { (try? Data(contentsOf: marker)) == before })
        try sync(false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target().path))
        try sync()
        XCTAssertEqual(try text(target()), "v2")
    }
    func testSymlinkedDestinationCannotMutateAnotherDirectory() throws {
        let outside = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: skills, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: target().deletingLastPathComponent(), withDestinationURL: outside)
        XCTAssertThrowsError(try sync())
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.appendingPathComponent("SKILL.md").path))
    }
}
