import XCTest
@testable import FleetKit

final class VoiceGrammarTests: XCTestCase {
    private func q(_ labels: [String], multi: Bool = false, other: Bool = true,
                   freeText: Bool = false) -> PromptQuestion {
        PromptQuestion(question: "Which?", options: labels.map { .init(label: $0) },
                       multiSelect: multi, allowsOther: other, freeTextOnly: freeText)
    }

    private func ctx(_ questions: [PromptQuestion], index: Int = 0, typed: Bool = true) -> VoiceContext {
        VoiceContext(prompt: .question(callID: "c", questions), questionIndex: index,
                     acceptsTypedAnswers: typed)
    }

    private let permission = VoiceContext(prompt: .permission(callID: "c", tool: "Bash", summary: nil))
    private let gate = VoiceContext(
        planGate: WirePlanGate(callID: "p", tier: "verdict", plan: nil, startedAt: "", annotationCount: 0))
    private let idle = VoiceContext()

    private func parse(_ s: String, _ c: VoiceContext) -> VoiceIntent { VoiceGrammar.parse(s, in: c) }

    // MARK: global words

    func testGlobalWords() {
        let table: [(String, VoiceIntent)] = [
            ("stop", .stop), ("Quiet.", .stop), ("voice off", .voiceOff), ("Say again", .sayAgain),
            ("who's waiting?", .status), ("status", .status), ("next", .next),
            ("read it", .readIt), ("read more", .readMore), ("more", .readMore), ("open it", .openIt),
            ("please stop", .stop), ("stop, please", .stop),
        ]
        for (said, want) in table { XCTAssertEqual(parse(said, idle), want, said) }
    }

    func testGlobalsWinOverEverything() {
        XCTAssertEqual(parse("stop", permission), .stop)
        XCTAssertEqual(parse("next", ctx([q(["Next", "Go"])])), .next)
        XCTAssertEqual(parse("stop", VoiceContext(hasTarget: false)), .stop)
    }

    func testGlobalStopWinsDuringReadback() {
        var c = gate
        c.awaitingReadback = true
        XCTAssertEqual(parse("stop", c), .stop)
        XCTAssertEqual(parse("voice off", c), .voiceOff)
    }

    func testCommandWordsMatchTheWholeUtterance() {
        XCTAssertEqual(parse("what's the status of the build", idle), .prompt("what's the status of the build"))
        XCTAssertEqual(parse("read it again later", idle), .prompt("read it again later"))
    }

    // MARK: readback

    func testConfirmOnlyDuringReadback() {
        var c = gate
        c.awaitingReadback = true
        XCTAssertEqual(parse("confirm", c), .confirm)
        XCTAssertEqual(parse("Confirm.", c), .confirm)
        XCTAssertEqual(parse("approve", c), .noMatch)
        XCTAssertEqual(parse("anything else", c), .noMatch)
    }

    func testYesIsNotAReadback() {
        var c = gate
        c.awaitingReadback = true
        XCTAssertEqual(parse("yes", c), .noMatch)
        XCTAssertEqual(parse("roger", c), .noMatch)
    }

    // MARK: permission

    func testPermission() {
        for s in ["allow", "yes", "Approve"] { XCTAssertEqual(parse(s, permission), .allow, s) }
        for s in ["deny", "No."] { XCTAssertEqual(parse(s, permission), .deny, s) }
        XCTAssertEqual(parse("maybe", permission), .noMatch)
    }

    func testSignInAnswersNothingButGlobals() {
        let c = VoiceContext(prompt: .signIn(callID: "c", url: "https://x"))
        XCTAssertEqual(parse("yes", c), .noMatch)
        XCTAssertEqual(parse("hello there", c), .noMatch)
        XCTAssertEqual(parse("stop", c), .stop)
    }

    // MARK: question

    func testNumbersAndOrdinals() {
        let c = ctx([q(["Go", "Wait", "Cancel"])])
        XCTAssertEqual(parse("two", c), .select([1]))
        XCTAssertEqual(parse("3", c), .select([2]))
        XCTAssertEqual(parse("first", c), .select([0]))
        XCTAssertEqual(parse("option two", c), .select([1]))
    }

    func testLabelMatch() {
        let c = ctx([q(["Go", "Use SQLite", "Cancel"])])
        XCTAssertEqual(parse("Go", c), .select([0]))
        XCTAssertEqual(parse("use sqlite", c), .select([1]))
        XCTAssertEqual(parse("use sequel lite", c), .noMatch)
        XCTAssertEqual(parse("use sqlit", c), .select([1]))
    }

    func testShortLabelNeedsExactMatch() {
        let c = ctx([q(["Skip", "Go"])])
        XCTAssertEqual(parse("no", c), .noMatch)
        XCTAssertEqual(parse("go", c), .select([1]))
    }

    func testLabelMatchIgnoresTrailingParenthetical() {
        XCTAssertEqual(parse("go", ctx([q(["Go (Recommended)", "Skip"])])), .select([0]))
        XCTAssertEqual(parse("go", ctx([q(["Go (Recommended)", "Go fast"])])), .select([0]))
        XCTAssertEqual(parse("go", ctx([q(["Go (Recommended)", "Go (safe)"])])), .noMatch)
    }

    func testPayloadDropsTrailingPlease() {
        XCTAssertEqual(parse("send back add tests please", gate), .sendBack("add tests"))
        XCTAssertEqual(parse("something else use SQLite, please", ctx([q(["A", "B"])])), .other("use SQLite"))
    }

    func testListOnMultiSelect() {
        let c = ctx([q(["A", "B", "C"], multi: true)])
        XCTAssertEqual(parse("one and three", c), .select([0, 2]))
        XCTAssertEqual(parse("one, three", c), .select([0, 2]))
    }

    func testListOnSingleSelectIsNoMatch() {
        let c = ctx([q(["A", "B", "C"])])
        XCTAssertEqual(parse("one and three", c), .noMatch)
        XCTAssertEqual(parse("one, three", c), .noMatch)
    }

    func testOutOfRangeNumberIsNoMatch() {
        let c = ctx([q(["A", "B", "C"])])
        XCTAssertEqual(parse("four", c), .noMatch)
        XCTAssertEqual(parse("0", c), .noMatch)
        XCTAssertEqual(parse("twelve", c), .noMatch)
    }

    func testAmbiguousLabelIsNoMatch() {
        let c = ctx([q(["Use Redis cache", "Use Redis queue", "Skip"])])
        XCTAssertEqual(parse("use redis", c), .noMatch)
        let dup = ctx([q(["Go ahead now", "Go ahead nov"])])
        XCTAssertEqual(parse("go ahead nox", dup), .noMatch)
    }

    func testSomethingElseOnlyWhenSupported() {
        XCTAssertEqual(parse("something else: use SQLite", ctx([q(["A", "B"])])), .other("use SQLite"))
        XCTAssertEqual(parse("Something else, use SQLite", ctx([q(["A", "B"])])), .other("use SQLite"))
        XCTAssertEqual(parse("something else: use SQLite", ctx([q(["A", "B"])], typed: false)), .noMatch)
        XCTAssertEqual(parse("something else: use SQLite", ctx([q(["A", "B"], other: false)])), .noMatch)
    }

    func testFreeTextOnlyQuestion() {
        let c = ctx([q([], freeText: true)])
        XCTAssertEqual(parse("my answer is blue", c), .other("my answer is blue"))
        XCTAssertEqual(parse("my answer is blue", ctx([q([], freeText: true)], typed: false)), .noMatch)
    }

    func testQuestionIndexPicksTheQuestion() {
        let c = ctx([q(["A", "B"]), q(["X", "Y", "Z"])], index: 1)
        XCTAssertEqual(parse("three", c), .select([2]))
        XCTAssertEqual(parse("three", ctx([q(["A", "B"]), q(["X", "Y", "Z"])], index: 0)), .noMatch)
        XCTAssertEqual(parse("one", ctx([q(["A"])], index: 5)), .noMatch)
    }

    func testFreeTextWithOpenQuestionIsNoMatchNotPrompt() {
        XCTAssertEqual(parse("please refactor the parser", ctx([q(["A", "B"])])), .noMatch)
        XCTAssertEqual(parse("please refactor the parser", permission), .noMatch)
        XCTAssertEqual(parse("please refactor the parser", gate), .noMatch)
    }

    // MARK: plan gate

    func testPlanGate() {
        XCTAssertEqual(parse("approve", gate), .approvePlan)
        XCTAssertEqual(parse("send back, Add tests first", gate), .sendBack("Add tests first"))
        XCTAssertEqual(parse("Send back: add tests", gate), .sendBack("add tests"))
        XCTAssertEqual(parse("send back", gate), .noMatch)
        XCTAssertEqual(parse("approve", idle), .prompt("approve"))
    }

    // MARK: interrupt, prompt

    func testInterrupt() {
        XCTAssertEqual(parse("interrupt", idle), .interrupt)
        XCTAssertEqual(parse("cancel that", idle), .interrupt)
    }

    func testFreeTextWithNoPromptIsPrompt() {
        XCTAssertEqual(parse("Refactor the parser, please.", idle), .prompt("Refactor the parser, please."))
        XCTAssertEqual(parse("anything", VoiceContext(hasTarget: false)), .noMatch)
        XCTAssertEqual(parse("   ", idle), .noMatch)
    }

    // MARK: Picking a session by name

    private let a = UUID(), b = UUID(), c = UUID()
    private var named: [(id: UUID, title: String)] {
        [(a, "Seed"), (b, "Fix the login bug in auth"), (c, "Fix the logout bug")]
    }

    func testWholeTitleMatches() {
        XCTAssertEqual(VoiceGrammar.matchSession("Seed.", among: named), .one(a))
    }

    func testLeadInsAndTailWordsAreIgnored() {
        XCTAssertEqual(VoiceGrammar.matchSession("talk to the seed session", among: named), .one(a))
        XCTAssertEqual(VoiceGrammar.matchSession("switch to seed", among: named), .one(a))
    }

    func testRunOfWordsInsideTitleMatches() {
        XCTAssertEqual(VoiceGrammar.matchSession("login bug", among: named), .one(b))
    }

    func testSharedWordsAreMany() {
        XCTAssertEqual(VoiceGrammar.matchSession("fix the", among: named), .many([b, c]))
    }

    func testSmallMishearingStillMatches() {
        XCTAssertEqual(VoiceGrammar.matchSession("loggin bug", among: named), .one(b))
    }

    func testShortNamesNeedExactWords() {
        XCTAssertEqual(VoiceGrammar.matchSession("seat", among: named), .none)
    }

    func testUnknownNameIsNone() {
        XCTAssertEqual(VoiceGrammar.matchSession("deploy pipeline", among: named), .none)
        XCTAssertEqual(VoiceGrammar.matchSession("talk to", among: named), .none)
    }

    func testEmojiOnlyTitleNeverMatches() {
        XCTAssertEqual(VoiceGrammar.matchSession("rocket", among: [(a, "🚀")]), .none)
    }
}
