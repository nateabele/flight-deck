import XCTest
@testable import GuideKit

final class BriefTests: XCTestCase {
    var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("brief-\(UUID())")
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".guide"), withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }
    func write(_ s: String) throws { try Data(s.utf8).write(to: GuideProject(root: root).briefURL) }

    func testNoBriefIsAbsent() { XCTAssertEqual(Brief.state(in: GuideProject(root: root)), .absent) }
    func testAnUnconfirmedBriefIsADraft() throws {
        try write("# Direction\n")
        XCTAssertEqual(Brief.state(in: GuideProject(root: root)), .draft(digest: Brief.digest(of: Data("# Direction\n".utf8))))
    }
    func testConfirmingRecordsTheDigestAndCloses() throws {
        try write("# Direction\n")
        let c = try Brief.confirm(in: GuideProject(root: root), via: "card", now: Date(timeIntervalSince1970: 0))
        XCTAssertEqual(Brief.state(in: GuideProject(root: root)), .confirmed(c))
        XCTAssertTrue(Brief.state(in: GuideProject(root: root)).isConfirmed)
        XCTAssertEqual(c.via, "card")
    }
    func testConfirmingWithAFractionalSecondDateReadsBackEqual() throws {
        try write("# Direction\n")
        let c = try Brief.confirm(in: GuideProject(root: root), via: "card", now: Date(timeIntervalSince1970: 1_700_000_000.789))
        XCTAssertEqual(Brief.state(in: GuideProject(root: root)), .confirmed(c))
    }
    func testEditingAConfirmedBriefMakesItStale() throws {
        try write("# Direction\n"); let c = try Brief.confirm(in: GuideProject(root: root), via: "card", now: Date(timeIntervalSince1970: 0))
        try write("# Direction\n ")   // whitespace-only edit still counts
        XCTAssertEqual(Brief.state(in: GuideProject(root: root)), .stale(c, currentDigest: Brief.digest(of: Data("# Direction\n ".utf8))))
        XCTAssertFalse(Brief.state(in: GuideProject(root: root)).isConfirmed)
    }
    func testConfirmingWithNoBriefThrows() {
        XCTAssertThrowsError(try Brief.confirm(in: GuideProject(root: root), via: "card", now: Date(timeIntervalSince1970: 0))) {
            XCTAssertEqual($0 as? BriefError, .noBrief) }
    }
    /// The card confirms the text it shows, so a brief edited since is refused and nothing is written.
    func testConfirmingAnotherTextThanTheOneShownWritesNothing() throws {
        let project = GuideProject(root: root)
        try write("shown")
        let shown = Brief.digest(of: Data("shown".utf8))
        try write("edited since")
        XCTAssertThrowsError(try Brief.confirm(in: project, via: "card", now: Date(), expecting: shown)) {
            XCTAssertEqual($0 as? BriefError, .changed) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.confirmationURL.path))
        try write("shown")
        XCTAssertEqual(try Brief.confirm(in: project, via: "card", now: Date(), expecting: shown).digest, shown)
    }
    func testAnUnreadableConfirmationIsTreatedAsADraft() throws {
        try write("x"); try Data("not json".utf8).write(to: GuideProject(root: root).confirmationURL)
        XCTAssertEqual(Brief.state(in: GuideProject(root: root)).label, "draft")
    }
}
