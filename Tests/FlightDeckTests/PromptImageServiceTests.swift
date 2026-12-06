import FleetKit
import XCTest
@testable import FlightDeck

/// `session.image` on the Mac: `PromptImageService` writes a phone's image into the tab's
/// directory, ignored by git, and refuses what is not an image. And its scope: a write to one
/// tab, ruled like `prompt`.
final class PromptImageServiceTests: XCTestCase {
    private var root: URL!

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PromptImage-\(UUID())", isDirectory: true)
            .resolvingSymlinksInPath()
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func png() -> Data {
        PromptImages.encode(Self.tinyPNG)!.data
    }

    /// A 1×1 PNG.
    private static let tinyPNG = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")!

    func testAnImageIsWrittenUnderTheTabsDirectoryAndIgnoredByGit() throws {
        let path = try PromptImageService.write(png(), under: root, now: Date()).get()
        let folder = root.appendingPathComponent(PromptImageService.folder)
        XCTAssertTrue(path.hasPrefix(folder.path + "/"), path)
        XCTAssertTrue(path.hasSuffix(".png"), path)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), png())
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent(".gitignore"), encoding: .utf8), "*\n")
    }

    func testTwoImagesInOneSecondGetTwoFiles() throws {
        let now = Date()
        let a = try PromptImageService.write(png(), under: root, now: now).get()
        let b = try PromptImageService.write(png(), under: root, now: now).get()
        XCTAssertNotEqual(a, b)
    }

    func testBytesThatAreNotAnImageAreRefused() {
        XCTAssertEqual(PromptImageService.write(Data("hello".utf8), under: root, now: Date()),
                       .failure("not_an_image"))
    }

    func testAnImageOverTheLimitIsRefused() {
        XCTAssertEqual(PromptImageService.write(Data(count: PromptImageLimits.maxBytes + 1), under: root, now: Date()),
                       .failure("image_too_large"))
    }

    func testAMissingDirectoryIsRefused() {
        XCTAssertEqual(PromptImageService.write(png(), under: root.appendingPathComponent("gone"), now: Date()),
                       .failure("not_found"))
    }

    func testImagesOlderThanAWeekAreClearedOnTheNextSave() throws {
        let old = try PromptImageService.write(png(), under: root, now: Date()).get()
        let eightDaysAgo = Date().addingTimeInterval(-8 * 24 * 60 * 60)
        try FileManager.default.setAttributes([.modificationDate: eightDaysAgo], ofItemAtPath: old)
        let new = try PromptImageService.write(png(), under: root, now: Date()).get()
        XCTAssertFalse(FileManager.default.fileExists(atPath: old))
        XCTAssertTrue(FileManager.default.fileExists(atPath: new))
        let ignore = root.appendingPathComponent(PromptImageService.folder).appendingPathComponent(".gitignore")
        XCTAssertTrue(FileManager.default.fileExists(atPath: ignore.path))
    }

    // MARK: Scope

    func testScopedLikeAPromptToOneTab() {
        let me = UUID(), other = UUID()
        let mine = FleetRequest.imageUpload(session: me, data: Data(), format: "png")
        let theirs = FleetRequest.imageUpload(session: other, data: Data(), format: "png")
        XCTAssertTrue(ControlScope.permits(theirs, level: .full, caller: .session(me)))
        XCTAssertTrue(ControlScope.permits(theirs, level: .readOnly, caller: .human))
        XCTAssertTrue(ControlScope.permits(mine, level: .ownSession, caller: .session(me)))
        XCTAssertFalse(ControlScope.permits(theirs, level: .ownSession, caller: .session(me)))
        XCTAssertFalse(ControlScope.permits(mine, level: .readOnly, caller: .session(me)))
        XCTAssertFalse(ControlScope.permits(mine, level: .ownSession, caller: .invalid))
    }
}
