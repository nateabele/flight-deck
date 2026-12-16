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
    /// Each sends the person to a page or an app to do something there.
    func testAStepForThePersonIsCaught() {
        for text in [
            "Go to vercel.com and click Sign up.",
            "Please click the link in your email.",
            "Open the Vercel dashboard and select the project.",
            "The build is ready.\n\n2. **Open** the Vercel dashboard, then select the project.",
            "Deployed the API. Now go to vercel.com and click Sign up. I will do the rest.",
            "You'll need to open the Vercel dashboard and press Deploy.",
        ] { XCTAssertEqual(v(text), .clickInstruction, text) }
    }
    /// Words such as "visit" and "select" also describe what was built. Blocking one of these reports
    /// makes the agent rewrite an ending that was right.
    func testAReportOfWhatPeopleCanDoIsNotAStep() {
        for text in [
            "Deployed. Visit https://acme.app to see it. Visitors can now sign in with Google.",
            "Fixed the menu: it stays open when people tap outside it, and they can now select two items.",
            "The form now says: please enter your email. Tests pass.",
            "To sign in to your app, go to https://acme.app and click Sign up.",
            "The help page reads:\n> Go to Settings and click Sign out.",
            "Added the steps to the README:\n```\nGo to Settings and click Sign out.\n```",
        ] { XCTAssertNil(v(text), text) }
    }
    /// How the turn ends is what counts, as for an offer.
    func testAStepFarFromTheEndIsNotCaught() {
        XCTAssertNil(v("Go to Settings and click Sign out. " + String(repeating: "That path has a test now. ", count: 20)))
    }
    /// A bug report about Flight Deck waits for the person's answer, and no agent may press Send. Sent
    /// back to "run it yourself" or "decide", the agent would be told to do the one thing it must not.
    func testSayingThatABugReportWaitsIsNeverRedirected() {
        for text in [
            "I drafted a report about this, and Flight Deck is asking in the sidebar whether to send it.",
            "The tab is back. I drafted a bug report about it, and Flight Deck is asking in the sidebar whether to send it. That's your call.",
            "Flight Deck is asking in the sidebar whether to send the report I drafted. Open the notice and press Send, or don't.",
            "A report about this is waiting in Flight Deck's sidebar.\n\nPlease click Review in the notice when you have a minute.",
            "Fixed the menu.\n\nI drafted a report, and Flight Deck is asking in the sidebar whether to send it, whenever you're ready.",
        ] { XCTAssertNil(v(text), text) }
    }
    /// The report excuses what is said about it and nothing else in the same reply.
    func testAWaitingReportExcusesNothingElse() {
        let report = "I drafted a report about this, and Flight Deck is asking in the sidebar whether to send it."
        XCTAssertEqual(v("\(report) Want me to deploy?"), .offer)
        XCTAssertEqual(v("Want me to deploy?\n\n\(report)"), .offer)
        XCTAssertEqual(v("\(report) Which database would you like?"), .question)
        XCTAssertEqual(v("\(report) Please run npm install yourself."), .handback)
        XCTAssertEqual(v("\(report) Now go to vercel.com and click Sign up."), .clickInstruction)
        // An agent does not ask about the report either: Flight Deck does.
        XCTAssertEqual(v("I drafted a report in Flight Deck. Should I send it?"), .question)
        XCTAssertEqual(v("Flight Deck has my report in the sidebar. Want me to send the report?"), .offer)
    }
    /// The same words about the person's own product are still a step.
    func testAReportOrASidebarOfTheirOwnIsStillAStep() {
        XCTAssertEqual(v("Open the sidebar and click Reports."), .clickInstruction)
        XCTAssertEqual(v("The sales report is done. Open the dashboard and press Send."), .clickInstruction)
    }
    /// `flightdeck need` does not exist yet, and an agent told to run it would only fail.
    func testNoReasonNamesACommandThatDoesNotExist() {
        for (rule, reason) in TurnJudge.reasons {
            XCTAssertFalse(reason.contains("flightdeck need"), rule.rawValue)
            XCTAssertFalse(reason.contains("Needs queue"), rule.rawValue)
        }
        XCTAssertTrue(TurnJudge.reasons[.clickInstruction]!.contains("in one line and stop"))
    }
    /// Told only to choose the answer itself, an agent that needs a code from the person's phone could
    /// make one up. The line it is told to write has to get through, or it is sent back once more.
    func testWhatOnlyThePersonKnowsIsStatedAndPasses() {
        let reason = TurnJudge.reasons[.question]!
        XCTAssertTrue(reason.contains("If only the person can know it (a code, a password), say what you need in one line, not as a question, and stop."), reason)
        XCTAssertEqual(v("What is the code Vercel sent to your phone?"), .question)
        for line in [
            "I need the 6-digit code Vercel sent to your phone.",
            "The site is built. To deploy it I need the password for your Vercel account.",
            "Waiting for the code in the email from GitHub.",
        ] { XCTAssertNil(v(line), line) }
    }
    /// What `guide-start` has the agent say when Flight Deck cannot open the new product's tab for it.
    func testTheMenuStepForANewProductPasses() {
        XCTAssertNil(v("Choose File > Add Project… and pick the folder Card shop in Products."))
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
