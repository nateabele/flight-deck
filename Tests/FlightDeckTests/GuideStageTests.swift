import FleetKit
import GuideKit
import XCTest
@testable import FlightDeck

/// The stage's own rules, with everything around it a stand-in. `GuideStageWiringTests` has the real store.
@MainActor
final class GuideStageTests: XCTestCase {
    private final class Seams: GuideStageSeams {
        var status: SessionStatus?
        var draft: String? = ""
        var setup = false, queued = false, gate = false, takes = true, asked = false
        var reply: String?
        var open: OpenPrompt?
        var root: URL?
        var said: [String] = [], answers: [PromptAnswer] = []
        var approvals = 0
        weak var stage: GuideStage?

        func status(of tab: UUID) -> SessionStatus? { status }
        func draft(of tab: UUID, fresh: Bool) -> String? { draft }
        func showsSetupScreen(_ tab: UUID) -> Bool { setup }
        var trouble: GuideStage.Trouble?
        func trouble(of tab: UUID) -> GuideStage.Trouble? { trouble }
        func hasQueuedPrompt(_ tab: UUID) -> Bool { queued }
        var newFolder = false, names: [String] = []
        func asksToTrustNewFolder(_ tab: UUID) -> Bool { newFolder }
        func planIsNamed(_ name: String, in tab: UUID) { names.append(name) }
        func lastReply(of tab: UUID) async -> String? { reply }
        func dialogCall(of tab: UUID) -> String? { open?.callID }
        func dialog(of tab: UUID) -> OpenPrompt? { open }
        func gateHasDialog(_ tab: UUID) -> Bool { gate }
        func answer(_ open: OpenPrompt, _ answer: PromptAnswer, in tab: UUID) -> Bool {
            if takes { answers.append(answer) }
            return takes
        }
        var stops = 0
        func stop(_ tab: UUID) -> Bool {
            if takes { stops += 1 }
            return takes
        }
        func say(_ text: String, to tab: UUID) -> Bool {
            guard takes else { return false }
            said.append(text)
            stage?.somethingWasSent()   // as the store reports every message
            return true
        }
        func projectRoot(of tab: UUID) -> URL? { root }
        func filesRoot(of tab: UUID) -> URL? { root }
        func isAsked(_ project: URL) -> Bool { asked }
        func approve(_ project: URL, digest: String, on tab: UUID) throws {
            approvals += 1
            try Brief.confirm(in: GuideProject(root: project), via: "stage", now: Date(), expecting: digest)
        }
        func keepOldPlan(_ project: URL, over digest: String, on tab: UUID) throws {
            try Brief.keepConfirmed(in: GuideProject(root: project), over: digest)
        }
    }

    private let seams = Seams()
    private var stage: GuideStage!
    private var clock = Date(timeIntervalSince1970: 1_000_000)
    private var root: URL!
    private var project: GuideProject { GuideProject(root: root) }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("stage \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: project.guideDirectory, withIntermediateDirectories: true)
        seams.root = root
        stage = GuideStage(tab: UUID(), seams: seams, hold: .milliseconds(1), now: { [unowned self] in clock }, pause: {})
        seams.stage = stage
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private let regulars = GuideKey(label: "My regulars", says: "My regulars. They already know us."), all = GuideKey(label: "Anyone", says: "Anyone.")
    private static let asking = ["You decide", "Give me an example", "Why do you ask?"], telling = ["What’s next?", "Explain what you did"]
    private var labels: [String] { stage.keys.map(\.label) }

    private func be(_ activity: SessionActivity?, answerless: Bool = false) async {
        seams.status = activity.map { SessionStatus(activity: $0, answerless: answerless) }
        stage.refresh()
        await stage.settle()
    }

    private func press(_ at: Int) {
        guard stage.keys.indices.contains(at) else { return XCTFail("no key \(at)") }
        stage.press(stage.keys[at])
    }

    /// A turn that ends with `keys` on the stage, old enough to press.
    private func turn(sending keys: [GuideKey]? = nil) async {
        await be(.busy)
        if let keys { stage.receive(.keys(keys)) }
        await be(.idle)
        clock += 1
    }

    private func write(_ text: String) throws {
        try Data(text.utf8).write(to: project.briefURL, options: .atomic)
        stage.refresh()
    }

    private static let whole = "# Saturday Bread\n\n## What it is\nA page.\n\n## Who it's for\nRegulars.\n\n## In the first version\nOrders.\n\n## Not yet\nDelivery.\n\n## What it costs\nFree.\n"

    private func readToTheEnd() async throws {
        let reading = try XCTUnwrap(stage.reading)
        reading.appeared()
        reading.reachedEnd(of: reading.shown.digest)
        for _ in 0..<500 where !reading.canConfirm { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(reading.canConfirm)
    }

    // MARK: Rule 1, keys belong to one reply

    func testTheSkillsKeysAppearWhenTheTurnEnds() async {
        await be(.busy)
        XCTAssertEqual(stage.turn, .working)
        stage.receive(.keys([regulars, all]))
        XCTAssertEqual(stage.keys, [], "the reply they belong to is not finished")
        await be(.idle)
        XCTAssertEqual(stage.keys, [regulars, all])
        XCTAssertEqual(stage.turn, .theirs)
        await be(.busy)
        XCTAssertEqual(stage.keys, [])
        await be(.idle)
        XCTAssertEqual(labels, Self.telling, "they were the last reply's")
    }

    func testAReplyWithoutKeysGetsTheStandardOnes() async throws {
        try write("# Bread\n")   // past the opening question, which has its own
        seams.reply = "Who will be ordering?"
        await turn()
        XCTAssertEqual(labels, Self.asking)
        seams.reply = "I made the page."
        await turn()
        XCTAssertEqual(labels, Self.telling)
        seams.reply = "Who will be ordering?"
        await be(.busy)
        stage.receive(.keys([regulars]))
        stage.receive(.keys([]))
        await be(.idle)
        XCTAssertEqual(labels, Self.asking, "taken back is as good as never sent")
    }

    func testKeysGoTheMomentAnythingIsSent() async {
        await turn(sending: [regulars])
        stage.somethingWasSent()   // from the phone, say
        XCTAssertEqual(stage.keys, [])
        XCTAssertEqual(stage.turn, .working)
        stage.refresh()
        XCTAssertEqual(stage.keys, [], "the agent has not been seen to start on it")
        await be(.busy)
        await be(.idle)
        XCTAssertEqual(labels, Self.telling)
    }

    /// Too quick a turn is never seen as one, and a message can be lost. Either way the person gets their keys back.
    func testAMessageNoTurnWasSeenForGivesTheKeysBack() async {
        await turn(sending: [regulars])
        stage.press(regulars)
        seams.queued = true
        clock += 60
        await be(.idle)
        XCTAssertEqual(stage.saying, regulars.says, "still on its way")
        seams.queued = false
        clock += 60
        await be(.idle)
        await be(.idle)
        XCTAssertNil(stage.saying)
        XCTAssertEqual(stage.turn, .theirs)
        XCTAssertEqual(labels, Self.telling)
    }

    /// The order of the two is not certain: one comes over a socket and the other from a file that is polled.
    func testKeysThatArriveJustAfterTheTurnAreShownAtOnce() async {
        await turn()
        stage.receive(.keys([regulars]))
        XCTAssertEqual(stage.keys, [regulars])
    }

    // MARK: Pressing

    func testAPressSaysTheSentenceOnce() async {
        await turn(sending: [regulars, all])
        stage.press(regulars)
        stage.press(all)
        stage.press(regulars)
        XCTAssertEqual(seams.said, [regulars.says])
        XCTAssertEqual(stage.saying, regulars.says)
        XCTAssertEqual(stage.turn, .working)
        XCTAssertEqual(stage.keys, [])
        await be(.busy)
        XCTAssertNil(stage.saying)
    }

    func testNewKeysIgnoreAPressForHalfASecond() async {
        await be(.busy)
        stage.receive(.keys([regulars]))
        await be(.idle)
        XCTAssertTrue(stage.isSettling)
        for _ in 0..<2 {
            stage.press(regulars)
            XCTAssertEqual(seams.said, [])
            clock += 0.24
        }
        clock += 0.03
        stage.press(regulars)
        XCTAssertEqual(seams.said, [regulars.says])
    }

    func testAKeyThatIsNotUpSaysNothing() async {
        await turn(sending: [regulars])
        stage.press(all)
        XCTAssertEqual(seams.said, [])
        await be(.busy)
        stage.press(regulars)
        XCTAssertEqual(seams.said, [])
    }

    func testARefusedPressLeavesTheKeysUp() async {
        await turn(sending: [regulars])
        seams.takes = false
        stage.press(regulars)
        XCTAssertEqual(stage.keys, [regulars])
        XCTAssertNil(stage.saying)
        XCTAssertEqual(stage.turn, .theirs)
    }

    // MARK: Rule 2, never over the person's own words

    func testTextInThePromptDimsTheKeys() async {
        await turn(sending: [regulars])
        seams.draft = "Only reg"
        stage.press(regulars)
        XCTAssertEqual(seams.said, [], "typed since the last look")
        XCTAssertEqual(stage.turn, .typing)
        XCTAssertEqual(stage.keys, [regulars], "dimmed and not gone")
        seams.draft = ""
        await be(.idle)
        XCTAssertEqual(stage.turn, .typing, "an empty prompt may be one just sent")
        await be(.idle)
        XCTAssertEqual(stage.turn, .theirs)
        stage.press(regulars)
        XCTAssertEqual(seams.said, [regulars.says])
    }

    func testTheKeysGoWhenThePersonSendsTheirs() async {
        await turn(sending: [regulars])
        seams.draft = "Only regulars"
        await be(.idle)
        XCTAssertEqual(stage.turn, .typing)
        seams.draft = ""
        await be(.busy)
        XCTAssertEqual(stage.keys, [])
        XCTAssertEqual(stage.turn, .working)
    }

    // MARK: Files

    func testTheAgentIsToldOfFilesOnceItCanListen() async throws {
        let logo = FileManager.default.temporaryDirectory.appendingPathComponent("logo-\(UUID().uuidString).png")
        try Data("x".utf8).write(to: logo)
        defer { try? FileManager.default.removeItem(at: logo) }
        await be(.busy)
        stage.cargo.add([logo])
        await stage.cargo.settle()
        await be(.busy)
        XCTAssertEqual(seams.said, [], "in the middle of its work")
        seams.draft = "My own wo"
        await be(.idle)
        await be(.idle)
        XCTAssertEqual(seams.said, [], "over their own words")
        seams.draft = ""
        await be(.idle)
        await be(.idle)
        await be(.idle)
        XCTAssertEqual(seams.said, ["I added \(logo.lastPathComponent). It is in the your-files folder."])
        XCTAssertEqual(stage.cargo.told, 1)
        await be(.busy)
        await be(.idle)
        XCTAssertEqual(seams.said.count, 1, "once")
    }

    // MARK: Documents

    func testAFileOfTheProductOpensOverWhatIsThereUntilClosed() async throws {
        await be(.idle)
        let notes = project.root.appendingPathComponent("notes.md")
        try Data("# Notes".utf8).write(to: notes)
        XCTAssertTrue(stage.open(notes))
        XCTAssertEqual(stage.document?.url.lastPathComponent, "notes.md")
        let first = stage.document
        XCTAssertTrue(stage.open(notes))
        XCTAssertNotEqual(stage.document, first, "shown again is read again")
        stage.receive(.show(URL(string: "http://localhost:3000")!))
        XCTAssertNil(stage.document, "a product to look at comes forward")
        stage.open(notes)
        stage.closeDocument()
        XCTAssertNil(stage.document)
    }

    func testAFileFromElsewhereDoesNotOpen() async throws {
        await be(.idle)
        XCTAssertFalse(stage.open(URL(fileURLWithPath: "/etc/hosts")))
        let link = project.root.appendingPathComponent("link.md")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: "/etc/hosts"))
        XCTAssertFalse(stage.open(link), "wherever the link leads")
        XCTAssertNil(stage.document)
    }

    // MARK: A product nobody showed

    func testAProductTheAgentOnlyNamedIsShown() async throws {
        seams.reply = "It runs at http://localhost:3000. Try it."
        try write("# Bread\n\n## What it is\nA page.\n")
        await turn()
        XCTAssertNil(stage.product, "before the plan is approved it is somebody else's page")
        try Brief.confirm(in: project, via: "stage", now: Date())
        stage.refresh()
        await turn(sending: [regulars])
        XCTAssertEqual(stage.product, URL(string: "http://localhost:3000"))
        XCTAssertEqual(stage.keys, [regulars])
        stage.receive(.show(URL(string: "http://localhost:4000")!))
        await turn()
        XCTAssertEqual(stage.product, URL(string: "http://localhost:4000"), "what the agent shows itself stays")
    }

    // MARK: Stop

    func testStopEndsTheTurnOnceAndSaysWhatCanBeDone() async {
        XCTAssertFalse(stage.canStop, "nothing is going on")
        stage.stop()
        XCTAssertEqual(seams.stops, 0)
        await be(.busy)
        XCTAssertTrue(stage.canStop)
        stage.receive(.keys([regulars]))
        stage.stop()
        stage.stop()
        await be(.busy)
        stage.stop()
        XCTAssertEqual(seams.stops, 1, "a second Escape would clear the prompt")
        XCTAssertEqual(StageFace(stage, agent: "Claude").line, "Stopping…")
        await be(.idle)
        XCTAssertEqual(stage.turn, .theirs)
        XCTAssertEqual(stage.keys, GuideStage.afterStop, "not the keys for a question it never asked")
        XCTAssertEqual(StageFace(stage, agent: "Claude").line, "Stopped")
        clock += 1
        press(0)
        XCTAssertEqual(seams.said, ["Carry on from where you stopped."])
        await be(.busy)
        XCTAssertFalse(stage.isStopped)
        XCTAssertTrue(stage.canStop)
    }

    /// Stopped before its first word, claude puts the person's message back into the prompt.
    func testWordsThatComeBackAfterAStopAreExplained() async {
        await be(.busy)
        stage.stop()
        seams.draft = "Compare every bakery"
        await be(.idle)
        XCTAssertEqual(stage.turn, .typing)
        let face = StageFace(stage, agent: "Claude")
        XCTAssertEqual(face.line, "Stopped")
        XCTAssertEqual(face.detail?.hasPrefix("Your words are back in the terminal."), true)
        XCTAssertEqual(face.keys, [], "a key would type over them")
        seams.draft = ""
        await be(.idle)
        await be(.idle)
        XCTAssertEqual(StageFace(stage, agent: "Claude").keys, GuideStage.afterStop)
    }

    func testAStopThatDidNotTakeCanBePressedAgain() async {
        await be(.busy)
        seams.takes = false
        stage.stop()
        XCTAssertFalse(stage.isStopped, "refused, so nothing says Stopping")
        seams.takes = true
        stage.stop()
        clock += 6
        await be(.busy)
        XCTAssertTrue(stage.canStop)
        XCTAssertEqual(StageFace(stage, agent: "Claude").line, "Claude is working")
    }

    func testThereIsNothingToStopAtADialogOrWhileItStarts() async {
        await be(nil)
        XCTAssertEqual(stage.turn, .working)
        XCTAssertFalse(stage.canStop)
        await be(.waiting)
        XCTAssertFalse(stage.canStop)
    }

    // MARK: Whose turn

    // MARK: The first question, the folder, the name

    /// Claude asks "What would you like to make?" with no command before it, so the stage has the keys.
    func testTheOpeningQuestionHasKeysOfItsOwn() async throws {
        seams.reply = "Good to meet you. What would you like to make?"
        await turn()
        XCTAssertEqual(stage.keys, StageRules.openingKeys)
        seams.reply = "What would it do?"
        await turn()
        XCTAssertEqual(stage.keys, StageRules.openingKeys, "still no idea to choose anything about")
        try write("# Bread\n\n## What it is\nA page.\n")
        await turn()
        XCTAssertEqual(labels, Self.asking)
    }

    func testAnOpeningIsNotOneWhenThereIsAPlanOrNoQuestionOrKeysOfItsOwn() async throws {
        seams.reply = "Welcome."
        await turn()
        XCTAssertEqual(labels, Self.telling)
        stage = GuideStage(tab: UUID(), seams: seams, hold: .milliseconds(1), now: { [unowned self] in clock }, pause: {})
        seams.reply = "What would you like to make?"
        await turn(sending: [regulars])
        XCTAssertEqual(stage.keys, [regulars])
        stage = GuideStage(tab: UUID(), seams: seams, hold: .milliseconds(1), now: { [unowned self] in clock }, pause: {})
        try write("# Bread\n\n## What it is\nA page.\n")
        await turn()
        XCTAssertEqual(labels, Self.asking)
    }

    private static let trust = OpenPrompt.question(callID: "trust", [PromptQuestion(
        question: "Trust /Users/me/Products/First product?",
        options: [PromptQuestion.Option(label: "No, exit"), PromptQuestion.Option(label: "Yes, I trust this folder")])])

    /// "No, exit" came first, in the colour of the answer the agent expects, for a folder Flight Deck had
    /// made a second before. The answer stays the person's.
    func testAFolderFlightDeckHasJustMadeOffersYesFirst() async {
        seams.open = Self.trust
        seams.newFolder = true
        await be(.waiting)
        XCTAssertEqual(labels, ["Yes, I trust this folder", "No, exit"])
        XCTAssertEqual(stage.keys.map(\.note), ["Flight Deck just made this empty folder for you.", nil])
        XCTAssertEqual(seams.answers, [], "nobody has answered")
        clock += 1
        press(0)
        XCTAssertEqual(seams.answers, [.option(index: 1, label: "Yes, I trust this folder")], "the row it has on the screen")
    }

    func testEveryOtherFolderKeepsClaudesOrder() async {
        seams.open = Self.trust
        await be(.waiting)
        XCTAssertEqual(labels, ["No, exit", "Yes, I trust this folder"])
        XCTAssertEqual(stage.keys.compactMap(\.note), [])
    }

    func testThePlansNameIsPassedOnWhenItChanges() throws {
        try write("## What it is\nA page.\n")
        XCTAssertEqual(seams.names, [])
        try write(Self.whole)
        try write(Self.whole + "\nMore.\n")
        XCTAssertEqual(seams.names, ["Saturday Bread"])
        try write(Self.whole.replacingOccurrences(of: "Saturday", with: "Sunday"))
        XCTAssertEqual(seams.names, ["Saturday Bread", "Sunday Bread"])
    }

    /// Seen live: signed out, claude failed every turn in a second, and "What's next?" was offered after each.
    func testATurnThatFailedOffersNothingThatFailsAgain() async {
        await be(.busy)
        await be(.idle)
        XCTAssertFalse(stage.keys.isEmpty)
        seams.trouble = .signedOut   // read from the transcript a moment after the turn ended
        await be(.idle)
        XCTAssertEqual(stage.trouble, .signedOut)
        XCTAssertEqual(stage.keys, [])
        stage.somethingWasSent()
        XCTAssertNil(stage.trouble)
        await be(.busy)
        seams.trouble = .failed
        await be(.idle)
        XCTAssertEqual(stage.keys.map(\.label), ["Try again"])
        seams.trouble = nil
        await be(.busy)
        await be(.idle)
        XCTAssertNil(stage.trouble)
        XCTAssertNotEqual(stage.keys.map(\.label), ["Try again"])
    }

    func testTurns() async {
        await be(nil)
        XCTAssertEqual(stage.turn, .working, "starting up")
        seams.setup = true
        await be(nil)
        XCTAssertEqual(stage.turn, .dialog, "claude's own setup asks first")
        XCTAssertEqual(stage.keys, [])
        await be(.waiting, answerless: true)
        XCTAssertEqual(stage.turn, .working, "waiting on its own subagents, not on the person")
        await be(.idle)
        XCTAssertEqual(stage.turn, .theirs)
    }

    // MARK: Rule 4, dialogs

    private func question(_ id: String, _ options: [String], multi: Bool = false) -> OpenPrompt {
        .question(callID: id, [PromptQuestion(question: "Which?", options: options.map { .init(label: $0, detail: "About \($0)") }, multiSelect: multi)])
    }

    func testADialogsChoicesBecomeTheKeys() async {
        await be(.busy)
        stage.receive(.keys([regulars]))
        seams.open = question("q1", ["Blue", "Green, with a label longer than any key may have"])
        await be(.waiting)
        XCTAssertEqual(stage.turn, .dialog)
        XCTAssertEqual(labels, ["Blue", "Green, with a label longer than any key may have"])
        press(1)
        XCTAssertEqual(seams.answers, [], "they settle too")
        clock += 1
        press(1)
        XCTAssertEqual(seams.answers, [.option(index: 1, label: "Green, with a label longer than any key may have")])
        XCTAssertEqual(seams.said, [], "an answer is not a sentence")
        XCTAssertEqual(stage.keys, [])
        seams.open = nil
        await be(.busy)
        await be(.idle)
        XCTAssertEqual(stage.keys, [regulars], "the same turn, and the same reply's keys")
    }

    func testAPermissionIsAllowedOnceOrRefused() async {
        seams.open = .permission(callID: "p1", tool: "Bash", summary: "ls")
        await be(.waiting)
        clock += 1
        XCTAssertEqual(stage.keys.count, 2)
        press(0)
        seams.open = .permission(callID: "p2", tool: "Bash", summary: "rm")
        await be(.waiting)
        clock += 1
        press(1)
        XCTAssertEqual(seams.answers, [.allow, .deny])
    }

    /// Showing some of a question's choices would hide the rest.
    func testADialogThatCannotBeShownWholeHasNoKeys() async {
        let unreadable: [OpenPrompt?] = [
            nil, question("a", ["1", "2", "3", "4", "5"]), question("b", ["1", "2"], multi: true),
            .question(callID: "c", [PromptQuestion(question: "One?", options: [.init(label: "x")]), PromptQuestion(question: "Two?", options: [.init(label: "y")])]),
            .question(callID: "d", [PromptQuestion(question: "Name?", options: [], freeTextOnly: true)]), .signIn(callID: "e", url: "https://claude.ai/oauth"),
        ]
        for open in unreadable {
            await turn(sending: [regulars])
            seams.open = open
            await be(.waiting)
            XCTAssertEqual(stage.turn, .dialog)
            XCTAssertEqual(stage.keys, [], "\(String(describing: open))")
        }
    }

    func testADialogNamedLateIsPickedUpAndOneThatReplacesItToo() async {
        await be(.waiting)
        XCTAssertEqual(stage.keys, [])
        seams.open = question("q1", ["Blue", "Green"])
        await be(.waiting)
        XCTAssertEqual(labels, ["Blue", "Green"])
        seams.open = question("q2", ["Big", "Small"])
        await be(.waiting)
        XCTAssertEqual(labels, ["Big", "Small"])
    }

    func testTheGatesDialogIsNotThePersons() async {
        (seams.gate, seams.open) = (true, question("q1", ["Blue", "Green"]))
        await be(.waiting)
        XCTAssertEqual(stage.turn, .working)
        XCTAssertEqual(stage.keys, [])
        seams.gate = false
        await be(.waiting)
        XCTAssertEqual(labels, ["Blue", "Green"])
    }

    /// Accepted is not landed. A dialog that is still up is asked about in the terminal, not with keys that did nothing.
    func testAnAnswerThatDidNotTakeSaysSo() async {
        seams.open = question("q1", ["Blue", "Green"])
        await be(.waiting)
        clock += 1
        press(0)
        await be(.waiting)
        XCTAssertEqual(stage.turn, .working)
        clock += 10
        await be(.waiting)
        XCTAssertEqual(stage.turn, .dialog)
        XCTAssertEqual(stage.keys, [])
    }

    // MARK: Building, and the product

    func testBuildingAndTheProduct() async throws {
        let page = try XCTUnwrap(URL(string: "http://localhost:3000"))
        await be(.busy)
        stage.receive(.building("Adding your prices"))
        XCTAssertEqual(stage.building, "Adding your prices")
        stage.receive(.show(page))
        XCTAssertEqual(stage.product, page)
        XCTAssertNil(stage.building, "there is something to look at")
        stage.receive(.building("Making it blue"))
        XCTAssertEqual(stage.product, page)
        await be(.idle)
        XCTAssertNil(stage.building, "nobody is building once the turn is over")
        XCTAssertEqual(stage.product, page)
    }

    // MARK: The plan

    func testThePlanFollowsTheFile() throws {
        try FileManager.default.removeItem(at: project.guideDirectory)
        stage.refresh()
        XCTAssertEqual(stage.plan, Plan.empty.sections)
        try FileManager.default.createDirectory(at: project.guideDirectory, withIntermediateDirectories: true)
        try write("# Saturday Bread\n\n## What it is\nA page.\n")
        XCTAssertEqual(stage.name, "Saturday Bread")
        XCTAssertEqual(stage.plan.map(\.text), ["A page.", "", "", "", ""])
        try Data("# Saturday Bread\n\n## What it is\nAn app.\n".utf8).write(to: project.briefURL)   // in place
        stage.refresh()
        XCTAssertEqual(stage.plan[0].text, "An app.")
        try FileManager.default.removeItem(at: project.briefURL)
        stage.refresh()
        XCTAssertEqual(stage.plan[0].text, "An app.", "an agent may save by deleting and writing again")
        stage.refresh()
        XCTAssertEqual(stage.plan, Plan.empty.sections)
        XCTAssertNil(stage.name)
    }

    func testHiddenCharactersAreSpelledOut() throws {
        try write("# Br\u{200B}ead\n\n## What it is\nA\u{202E} page.\nTwo lines.\n")
        XCTAssertEqual(stage.name, "Br‹U+200B›ead")
        XCTAssertEqual(stage.plan[0].text, "A‹U+202E› page.\nTwo lines.")
    }

    func testABriefTooLongToReadIsNotOffered() throws {
        try write(Self.whole + String(repeating: "x", count: BriefRequest.maxBytes))
        XCTAssertEqual(stage.approval, .notReady)
        XCTAssertNil(stage.reading)
    }

    // MARK: Rule 3, approval

    private func digest(_ text: String) -> String { Brief.digest(of: Data(text.utf8)) }

    func testAPlanIsReadyWhenItIsWholeOrItsAgentAsks() throws {
        XCTAssertEqual(stage.approval, .notReady)
        try write("# Bread\n\n## What it is\nA page.\n")
        XCTAssertEqual(stage.approval, .notReady)
        XCTAssertNil(stage.reading)
        seams.asked = true
        stage.refresh()
        XCTAssertEqual(stage.approval, .ready(digest: digest("# Bread\n\n## What it is\nA page.\n")))
        seams.asked = false
        stage.refresh()
        XCTAssertEqual(stage.approval, .notReady)
        try write(Self.whole)
        XCTAssertEqual(stage.approval, .ready(digest: digest(Self.whole)))
        XCTAssertEqual(stage.reading?.shown.markdown, Self.whole)
    }

    func testApprovingNeedsTheTextHeldAndReadToItsEnd() async throws {
        try write(Self.whole)
        let digest = digest(Self.whole)
        stage.approve(digest: digest)
        XCTAssertEqual(seams.approvals, 0, "not on screen yet")
        let reading = try XCTUnwrap(stage.reading)
        reading.reachedEnd(of: digest)
        stage.approve(digest: digest)
        XCTAssertEqual(seams.approvals, 0, "read, and not up for long enough")
        try await readToTheEnd()
        stage.approve(digest: self.digest("other"))
        XCTAssertEqual(seams.approvals, 0, "not this text")
        stage.approve(digest: digest)
        XCTAssertEqual(stage.approval, .approved)
        XCTAssertNil(stage.reading)
        XCTAssertEqual(Brief.state(in: project).isConfirmed, true)
        stage.approve(digest: digest)
        XCTAssertEqual(seams.approvals, 1)
    }

    func testTextEditedUnderTheButtonIsShownAgainAndNotApproved() async throws {
        try write(Self.whole)
        try await readToTheEnd()
        let edited = Self.whole + "\n500 a month.\n"
        try Data(edited.utf8).write(to: project.briefURL)   // and no look at it since
        stage.approve(digest: digest(Self.whole))
        XCTAssertFalse(Brief.state(in: project).isConfirmed)
        XCTAssertEqual(stage.approval, .ready(digest: digest(edited)))
        let reading = try XCTUnwrap(stage.reading)
        XCTAssertEqual(reading.shown.markdown, edited)
        XCTAssertNotNil(reading.shown.notice)
        XCTAssertFalse(reading.canConfirm)
    }

    /// Out of sight the second does not count: the text was not up.
    func testTextTakenOffTheScreenIsHeldAgain() async throws {
        try write(Self.whole)
        try await readToTheEnd()
        stage.reading?.disappeared()
        XCTAssertEqual(stage.reading?.canConfirm, false)
        stage.reading?.appeared()
        for _ in 0..<500 where stage.reading?.canConfirm == false { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(stage.reading?.canConfirm, true)
    }

    func testAChangeAfterApprovalShowsWhatChanged() async throws {
        try write(Self.whole)
        try Brief.confirm(in: project, via: "stage", now: Date())
        stage.refresh()
        XCTAssertEqual(stage.approval, .approved)
        let changed = Self.whole.replacingOccurrences(of: "Delivery.", with: "Nothing.")
        try write(changed)
        XCTAssertEqual(stage.approval, .changed(digest: digest(changed)))
        XCTAssertEqual(stage.changes.map(\.before.text), ["Delivery."])
        XCTAssertEqual(stage.changes.map(\.after.text), ["Nothing."])
        XCTAssertTrue(stage.canKeepOldPlan)
        try await readToTheEnd()
        stage.approve(digest: digest(changed))
        XCTAssertEqual(stage.approval, .approved)
        XCTAssertEqual(stage.changes, [])
        XCTAssertFalse(stage.canKeepOldPlan)
    }

    func testKeepingTheOldPlanPutsItBack() async throws {
        try write(Self.whole)
        try Brief.confirm(in: project, via: "stage", now: Date())
        try write("# Something else\n")
        stage.keepOldPlan(digest: digest("# Something else\n"))
        XCTAssertFalse(Brief.state(in: project).isConfirmed, "a press in the first second was meant for something else")
        stage.reading?.appeared()
        for _ in 0..<500 where stage.reading?.isHeld == true { try await Task.sleep(for: .milliseconds(2)) }
        stage.keepOldPlan(digest: digest("other"))
        XCTAssertFalse(Brief.state(in: project).isConfirmed)
        stage.keepOldPlan(digest: digest("# Something else\n"))   // the change need not be read to be turned down
        XCTAssertEqual(try String(contentsOf: project.briefURL, encoding: .utf8), Self.whole)
        XCTAssertEqual(stage.approval, .approved)
        XCTAssertEqual(stage.name, "Saturday Bread")
    }

    func testAnApprovalFromBeforeTheTextWasKeptOffersNoOldPlan() throws {
        try Data(#"{"digest":"00","confirmedAt":"2026-12-15T10:00:00Z","via":"card"}"#.utf8).write(to: project.confirmationURL)
        try write(Self.whole)
        XCTAssertEqual(stage.approval, .changed(digest: digest(Self.whole)))
        XCTAssertEqual(stage.changes, [])
        XCTAssertFalse(stage.canKeepOldPlan)
    }
}
