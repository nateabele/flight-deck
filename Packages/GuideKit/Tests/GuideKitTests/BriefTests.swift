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

    // MARK: The approved text

    /// "Keep the old plan" and "what changed" both need the words that were approved, and the brief no longer has them.
    func testTheApprovedTextIsKept() throws {
        let project = GuideProject(root: root)
        try write("old")
        XCTAssertEqual(try Brief.confirm(in: project, via: "stage", now: Date()).text, "old")
        try write("new")
        guard case .stale(let confirmation, let current) = Brief.state(in: project) else { return XCTFail() }
        XCTAssertEqual(confirmation.approvedText, "old")
        try Brief.keepConfirmed(in: project, over: current)
        XCTAssertTrue(Brief.state(in: project).isConfirmed)
        XCTAssertEqual(try String(contentsOf: project.briefURL, encoding: .utf8), "old")
    }

    /// The person chose against the text they saw, not against one written since.
    func testKeepingTheOldTextOverAnotherThanTheOneShownWritesNothing() throws {
        let project = GuideProject(root: root)
        try write("old"); try Brief.confirm(in: project, via: "stage", now: Date())
        try write("shown"); let shown = Brief.digest(of: Data("shown".utf8))
        try write("edited since")
        XCTAssertThrowsError(try Brief.keepConfirmed(in: project, over: shown)) { XCTAssertEqual($0 as? BriefError, .changed) }
        XCTAssertEqual(try String(contentsOf: project.briefURL, encoding: .utf8), "edited since")
    }

    /// A confirmation from before the text was kept, and one whose text somebody edited: putting that back would
    /// approve words the person never saw.
    func testOnlyTheVeryTextThatWasApprovedIsPutBack() throws {
        let project = GuideProject(root: root), digest = Brief.digest(of: Data("old".utf8))
        for text in ["", #","text":"forged""#] {
            try Data(#"{"digest":"\#(digest)","confirmedAt":"2026-12-15T10:00:00Z","via":"card"\#(text)}"#.utf8).write(to: project.confirmationURL)
            try write("new")
            guard case .stale(let confirmation, let current) = Brief.state(in: project) else { return XCTFail(text) }
            XCTAssertNil(confirmation.approvedText)
            XCTAssertThrowsError(try Brief.keepConfirmed(in: project, over: current)) { XCTAssertEqual($0 as? BriefError, .noApprovedText) }
            XCTAssertEqual(try String(contentsOf: project.briefURL, encoding: .utf8), "new")
        }
    }
}
