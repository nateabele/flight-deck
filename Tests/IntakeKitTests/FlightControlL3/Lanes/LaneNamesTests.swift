import XCTest
import IntakeKit

final class LaneNamesTests: XCTestCase {
    func testSlugFoldsAccentsAndPunctuation() {
        XCTAssertEqual(LaneNames.slug("History: über-list & more!"), "history-uber-list-more")
    }

    func testALongTitleIsCutWithoutATrailingDash() {
        let slug = LaneNames.slug(String(repeating: "abcdefg ", count: 10))
        XCTAssertLessThanOrEqual(slug.count, 32)
        XCTAssertFalse(slug.hasSuffix("-"))
        XCTAssertFalse(slug.isEmpty)
        // 7 letters + dash = 8 per word, so the 32nd character is the dash after word 4.
        XCTAssertEqual(slug, "abcdefg-abcdefg-abcdefg-abcdefg")
    }

    func testNothingLeftGivesIntake() {
        XCTAssertEqual(LaneNames.slug("🚀🔥"), "intake")
        XCTAssertEqual(LaneNames.slug(""), "intake")
    }

    func testTwoIntakesWithOneTitleDiffer() {
        let a = UUID(), b = UUID()
        XCTAssertNotEqual(LaneNames.branch(title: "Same", intake: a), LaneNames.branch(title: "Same", intake: b))
    }

    func testBranchAndWorktreeShapes() {
        let id = UUID(uuidString: "ABCDEF12-3456-7890-ABCD-EF1234567890")!
        XCTAssertEqual(LaneNames.branch(title: "Fix it", intake: id), "fc/fix-it-abcdef12")
        XCTAssertEqual(LaneNames.worktree(checkout: "/w/projA", title: "Fix it", intake: id), "/w/projA.fc/fix-it-abcdef12")
        XCTAssertEqual(LaneNames.worktree(checkout: "/w/projA/", title: "Fix it", intake: id), "/w/projA.fc/fix-it-abcdef12")
        XCTAssertEqual(LaneNames.landing(checkout: "/w/projA"), "/w/projA.fc/_landing")
        XCTAssertTrue(LaneNames.isOwn(worktree: "/w/projA.fc/fix-it-abcdef12", branch: "fc/fix-it-abcdef12"))
        XCTAssertTrue(LaneNames.isOwn(worktree: "/w/projA.fc/_landing", branch: nil))
        XCTAssertTrue(LaneNames.isOwn(worktree: "/moved/fix-it", branch: "fc/fix-it-abcdef12"), "a person moved it")
        XCTAssertFalse(LaneNames.isOwn(worktree: "/w/projA/.worktrees/fd-1", branch: "task/fd-1"))
        XCTAssertFalse(LaneNames.isOwn(worktree: "/w/fd-1", branch: nil))
    }
}
