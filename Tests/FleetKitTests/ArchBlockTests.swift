import XCTest
@testable import FleetKit

/// Finding `fd-arch` fences in a plan, by the editor's fence rules (so the Mac and the phone draw the same blocks).
final class ArchBlockTests: XCTestCase {
    private func substring(_ s: String, _ r: NSRange) -> String { (s as NSString).substring(with: r) }

    func testAClosedBlockHasItsFenceRangeAndBody() throws {
        let plan = "# Plan\n\n```fd-arch\na.mts\n  + func f()\n```\n\nAfter."
        let blocks = ArchBlock.blocks(in: plan)
        XCTAssertEqual(blocks.count, 1)
        let b = try XCTUnwrap(blocks.first)
        XCTAssertEqual(b.body, "a.mts\n  + func f()")
        XCTAssertEqual(substring(plan, b.range), "```fd-arch\na.mts\n  + func f()\n```")
        XCTAssertEqual(substring(plan, b.bodyRange), "a.mts\n  + func f()")
        XCTAssertEqual(b.info, "fd-arch")
        XCTAssertTrue(b.isClosed)
    }

    func testAnUnclosedFenceRunsToTheEndOfThePlan() throws {
        let plan = "Intro\n```fd-arch\na.mts\n  + func f()\nmore text"
        let b = try XCTUnwrap(ArchBlock.blocks(in: plan).first)
        XCTAssertFalse(b.isClosed)
        XCTAssertEqual(b.body, "a.mts\n  + func f()\nmore text")
        XCTAssertEqual(substring(plan, b.range), "```fd-arch\na.mts\n  + func f()\nmore text")
        XCTAssertEqual(substring(plan, b.bodyRange), b.body)
    }

    func testAnUnclosedFenceAtTheVeryEndHasAnEmptyBody() throws {
        let plan = "x\n```fd-arch"
        let b = try XCTUnwrap(ArchBlock.blocks(in: plan).first)
        XCTAssertEqual(b.body, "")
        XCTAssertEqual(b.bodyRange.length, 0)
        XCTAssertEqual(substring(plan, b.range), "```fd-arch")
        XCTAssertEqual(ArchOutline.parse(b.body).roots.count, 0)
    }

    func testAnEmptyClosedBlock() throws {
        let plan = "```fd-arch\n```\n"
        let b = try XCTUnwrap(ArchBlock.blocks(in: plan).first)
        XCTAssertEqual(b.body, "")
        XCTAssertTrue(b.isClosed)
        XCTAssertEqual(substring(plan, b.range), "```fd-arch\n```")
    }

    func testOnlyTheFdArchInfoMakesABlock() {
        let plan = "```swift\nx\n```\n\n```fd-visual id=a\nc\n```\n\n```fd-archx\ny\n```\n\n```\nz\n```\n\n```FD-ARCH\nw\n```"
        XCTAssertTrue(ArchBlock.blocks(in: plan).isEmpty)
        XCTAssertTrue(ArchBlock.isArchInfo("fd-arch"))
        XCTAssertTrue(ArchBlock.isArchInfo("fd-arch extra words"))
        XCTAssertTrue(ArchBlock.isArchInfo("fd-arch\tx"))
        for no in ["", "swift", "fd-archx", "fd-arch-2", "FD-ARCH", "fd-visual", "x fd-arch"] { XCTAssertFalse(ArchBlock.isArchInfo(no), no) }
    }

    func testSeveralBlocksComeInPlanOrder() {
        let plan = "```fd-arch\na.mts\n```\ntext\n```fd-arch\nb.mts\n```"
        XCTAssertEqual(ArchBlock.blocks(in: plan).map(\.body), ["a.mts", "b.mts"])
    }

    func testABlockInsideAnotherFenceIsNotABlock() {
        let plan = "````markdown\n```fd-arch\na.mts\n```\n````\n\n~~~\n```fd-arch\nb.mts\n```\n~~~\n\n```fd-arch\nreal.mts\n```"
        XCTAssertEqual(ArchBlock.blocks(in: plan).map(\.body), ["real.mts"])
    }

    func testALongerOrTildeFenceMakesABlockAndOnlyAMatchingFenceCloses() throws {
        let plan = "````fd-arch\na.mts\n```\nstill inside\n````\n\n~~~fd-arch\nb.mts\n~~~"
        let blocks = ArchBlock.blocks(in: plan)
        XCTAssertEqual(blocks.map(\.body), ["a.mts\n```\nstill inside", "b.mts"])
        XCTAssertTrue(blocks.allSatisfy(\.isClosed))
    }

    func testACloserWithAnInfoStringDoesNotClose() throws {
        let plan = "```fd-arch\na.mts\n```swift\nb.mts\n```"
        XCTAssertEqual(ArchBlock.blocks(in: plan).map(\.body), ["a.mts\n```swift\nb.mts"])
    }

    func testABacktickOpenerWithABacktickInItsInfoIsNotAFence() {
        XCTAssertTrue(ArchBlock.blocks(in: "```fd-arch `x`\na.mts\n```").isEmpty)
    }

    func testAnOpenerIndentedMoreThanThreeSpacesIsNotAFence() {
        XCTAssertTrue(ArchBlock.blocks(in: "    ```fd-arch\na.mts\n```").isEmpty)
        XCTAssertEqual(ArchBlock.blocks(in: "   ```fd-arch\na.mts\n   ```").count, 1)
    }

    func testRangesAreUTF16AndSurviveCRLFAndNonBMPText() throws {
        let plan = "Caf\u{E9} \u{1F680}\r\n\r\n```fd-arch\r\na.mts\r\n  + func f() \u{2014} \u{1F680}\r\n```\r\nend"
        let b = try XCTUnwrap(ArchBlock.blocks(in: plan).first)
        XCTAssertEqual(b.body, "a.mts\n  + func f() \u{2014} \u{1F680}")
        XCTAssertEqual(substring(plan, b.range), "```fd-arch\r\na.mts\r\n  + func f() \u{2014} \u{1F680}\r\n```")
        XCTAssertEqual(substring(plan, b.bodyRange), "a.mts\r\n  + func f() \u{2014} \u{1F680}")
    }

    func testTheBodyParsesToTheSameTreeAsTheBareText() throws {
        let body = ArchOutlineTests.sample
        let plan = "# P\n\n```fd-arch\n\(body)\n```\n"
        let b = try XCTUnwrap(ArchBlock.blocks(in: plan).first)
        XCTAssertEqual(ArchOutline.parse(b.body), ArchOutline.parse(body))
    }

    func testAPlanWithNoBlocksOrNoText() {
        XCTAssertTrue(ArchBlock.blocks(in: "").isEmpty)
        XCTAssertTrue(ArchBlock.blocks(in: "just prose\n\n- a list").isEmpty)
    }
}
