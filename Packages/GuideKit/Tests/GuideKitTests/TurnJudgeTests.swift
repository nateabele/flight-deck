import XCTest
@testable import GuideKit

final class TurnJudgeTests: XCTestCase {
    func v(_ s: String, need: Bool = false) -> TurnVerdict.Rule? { TurnJudge.judge(finalText: s, raisedNeedThisTurn: need)?.rule }

    func testOffersFromTheAntiGoals() {
        XCTAssertEqual(v("Built the page. Want me to deploy?"), .offer)
        XCTAssertEqual(v("Tests pass. Should I commit this?"), .offer)
    }
    func testAPlainQuestionIsGated() { XCTAssertEqual(v("Which database would you like?"), .question) }
    func testHandBack() { XCTAssertEqual(v("Please run npm install yourself."), .handback) }
    func testClickInstructionUnlessANeedWasRaised() {
        XCTAssertEqual(v("Go to vercel.com and click Sign up."), .clickInstruction)
        XCTAssertNil(v("Go to vercel.com and click Sign up.", need: true))
    }
    func testAReportIsNotGated() { XCTAssertNil(v("Deployed. The site is live at https://acme.vercel.app.")) }
    func testAQuestionEarlierInTheReplyIsNotGated() { XCTAssertNil(v("Why was it slow? The index was missing. Fixed and deployed.")) }
    func testAQuestionMarkInsideACodeFenceIsNotAQuestion() { XCTAssertNil(v("Added the check:\n```\nif user?.id == nil {\n```")) }
    func testEmptyTextIsNotGated() { XCTAssertNil(v("   ")) }
    func testReasonsAreTheSpecCopy() { XCTAssertTrue(TurnJudge.reasons[.question]!.contains("fd-guide decide")) }

    func testPleaseClickAndTrailingMarkdownAreRecognised() {
        XCTAssertEqual(v("Please sign in to continue."), .clickInstruction)
        XCTAssertEqual(v("Which one do you prefer?**"), .question)
        XCTAssertEqual(v("Which one do you prefer? _(either works)_"), nil)
    }
    func testABlockquotedQuestionIsNotAQuestion() {
        XCTAssertNil(v("The error said:\n> why did this fail?"))
    }
    func testOfferOnlyLooksAtTheTail() {
        let long = "Want me to deploy? " + String(repeating: "x", count: 500) + " Done."
        XCTAssertNil(v(long))
    }
    func testHandbackLooksAtTheWholeText() {
        let long = "Please run it. " + String(repeating: "x", count: 500) + " Done."
        XCTAssertEqual(v(long), .handback)
    }
    func testAnUnterminatedCodeFenceIsStrippedToTheEnd() {
        XCTAssertNil(v("Added the check:\n```\nif user?.id == nil {\n  why?"))
        XCTAssertEqual(v("Added it.\n```\ncode\n```\nWhich do you prefer?"), .question)
    }
    func testChecksRunInOrder() {
        XCTAssertEqual(v("Go to vercel.com and click Sign up. Please run it. Want me to deploy?"), .clickInstruction)
        XCTAssertEqual(v("Please run it. Want me to deploy?"), .handback)
        XCTAssertEqual(v("Want me to deploy it?"), .offer)
    }
    func testVerdictCarriesTheReason() {
        XCTAssertEqual(TurnJudge.judge(finalText: "Say the word.", raisedNeedThisTurn: false)?.reason, TurnJudge.reasons[.offer])
    }
}
