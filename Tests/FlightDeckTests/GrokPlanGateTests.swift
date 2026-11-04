import FleetKit
import XCTest
@testable import FlightDeck

/// grok's plan review as a plan gate, against screens and transcripts captured from grok 1.0.30
/// (`Fixtures/Grok/plan-*.live.txt`, `updates-plan-*.live.jsonl`, `plan.live.md`): found,
/// read, and answered a verified key at a time.
@MainActor
final class GrokPlanGateTests: XCTestCase {
    private func screen(_ name: String) throws -> String { try GrokScreenTests.screen(name) }

    private func fixture(_ name: String, _ ext: String) throws -> URL {
        try XCTUnwrap(
            Bundle(for: GrokScreenTests.self).url(forResource: name, withExtension: ext, subdirectory: "Fixtures/Grok"),
            "missing fixture \(name)")
    }

    // MARK: The screen

    func testTheOverlayReadsAsAReviewWithNoComments() throws {
        let read = try XCTUnwrap(GrokPlanGate.screen(inViewport: screen("plan-review.live")))
        XCTAssertEqual(read, GrokPlanGate.Screen(mode: .review, comments: 0))
    }

    func testASavedCommentIsCountedOffTheActionBar() throws {
        let read = try XCTUnwrap(GrokPlanGate.screen(inViewport: screen("plan-review-comments.live")))
        XCTAssertEqual(read, GrokPlanGate.Screen(mode: .review, comments: 1))
    }

    func testRequestChangesIsTheOverlayWithTheKeyboardInThePrompt() throws {
        let read = try XCTUnwrap(GrokPlanGate.screen(inViewport: screen("plan-request-changes.live")))
        XCTAssertEqual(read.mode, .requestChanges(draft: "make it shorter"))
    }

    func testTheCommentEditorNamesItsLine() throws {
        let read = try XCTUnwrap(GrokPlanGate.screen(inViewport: screen("plan-comment-editor.live")))
        XCTAssertEqual(read.mode, .comment(line: 1, draft: "tighten step one"))
    }

    func testNoOtherScreenIsAPlanReview() throws {
        for name in ["tui-idle.synthetic", "tui-busy.synthetic", "permission-write.synthetic",
                     "question.synthetic", "permission-command.live"] {
            XCTAssertNil(GrokPlanGate.screen(inViewport: try screen(name)), name)
        }
    }

    /// A transcript line quoting the action bar is not the overlay: the prompt border must name
    /// the review too.
    func testAQuotedActionBarAloneIsNotAnOverlay() {
        let viewport = "  a approve  |  s request changes  |  c comment  |  y copy plan  |  q quit plan\n  │ ❯\n"
        XCTAssertNil(GrokPlanGate.screen(inViewport: viewport))
    }

    // MARK: The gate

    func testAnOpenExitPlanModeCallIsTheGate() throws {
        let text = try String(contentsOf: fixture("updates-plan-open.live", "jsonl"), encoding: .utf8)
        let lines = text.split(separator: "\n").enumerated().map { SourceLine(offset: $0.offset, text: String($0.element)) }
        XCTAssertEqual(GrokPlanGate.openCall(in: lines)?.id, "call-250a2711-5f38-409f-84fb-515b22120d4d-1")
    }

    func testACompletedCallIsNoGate() throws {
        let text = try String(contentsOf: fixture("updates-plan-closed.live", "jsonl"), encoding: .utf8)
        let lines = text.split(separator: "\n").enumerated().map { SourceLine(offset: $0.offset, text: String($0.element)) }
        XCTAssertNil(GrokPlanGate.openCall(in: lines))
    }

    /// The session directory as grok lays it out: transcript, plan and the approval flag.
    private func sessionDirectory(transcript: String, awaiting: Bool?) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("GrokPlanGateTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.copyItem(at: fixture(transcript, "jsonl"), to: dir.appendingPathComponent("updates.jsonl"))
        try FileManager.default.copyItem(at: fixture("plan.live", "md"), to: dir.appendingPathComponent("plan.md"))
        if let awaiting {
            try Data(#"{"state":"Active","awaiting_plan_approval":\#(awaiting)}"#.utf8)
                .write(to: dir.appendingPathComponent("plan_mode.json"))
        }
        return dir
    }

    func testTheGateCarriesThePlanFileAndWhenItWasRaised() throws {
        let dir = try sessionDirectory(transcript: "updates-plan-open.live", awaiting: true)
        let open = try XCTUnwrap(GrokPlanGate.openSync(transcriptAt: dir.appendingPathComponent("updates.jsonl")))
        XCTAssertEqual(open.callID, "call-250a2711-5f38-409f-84fb-515b22120d4d-1")
        XCTAssertTrue(open.plan.hasPrefix("# Add a README\n"))
        XCTAssertEqual(open.startedAt, "2026-11-04T16:02:47Z")
    }

    /// A call left open by a process that died stands as a gate for ever unless grok's own
    /// `awaiting_plan_approval` flag is part of the test.
    func testAnOpenCallGrokIsNoLongerAwaitingIsNoGate() throws {
        for awaiting in [false, nil] as [Bool?] {
            let dir = try sessionDirectory(transcript: "updates-plan-open.live", awaiting: awaiting)
            XCTAssertNil(GrokPlanGate.openSync(transcriptAt: dir.appendingPathComponent("updates.jsonl")))
        }
    }

    func testABlockMapsToThePlanLineItStartsOn() throws {
        let plan = try String(contentsOf: fixture("plan.live", "md"), encoding: .utf8)
        XCTAssertEqual(GrokPlanGate.line(ofBlock: "# Add a README", inPlan: plan), 1)
        XCTAssertEqual(GrokPlanGate.line(ofBlock: "2. Add a one-line description of the project and how to run it.", inPlan: plan), 4)
        XCTAssertNil(GrokPlanGate.line(ofBlock: "not in the plan", inPlan: plan))
    }

    // MARK: The drive

    private func driver(_ overlay: OverlayInjector) -> GrokPlanDriver {
        GrokPlanDriver(injector: overlay, settle: {})
    }

    /// Measured live (2026-11-04): the phone's surface read a 222-column grok as 93 columns, which
    /// cut off the action bar and the border. The overlay must still read as the review.
    func testAClippedReviewStillReadsAsTheReview() throws {
        let read = try XCTUnwrap(GrokPlanGate.screen(inViewport: screen("plan-review-clipped.live")))
        XCTAssertEqual(read, GrokPlanGate.Screen(mode: .review, comments: nil))
    }

    func testOnAClippedScreenApproveAndRequestChangesStillDrive() async throws {
        let approving = try OverlayInjector()
        approving.clipTo = 60
        let approved = await driver(approving).perform(.approve)
        XCTAssertNil(approved.failureCode)
        XCTAssertEqual(approving.keys, ["a"])

        let revising = try OverlayInjector()
        revising.clipTo = 60
        let revised = await driver(revising).perform(.requestChanges("make it shorter"))
        XCTAssertNil(revised.failureCode)
        XCTAssertEqual(revising.log, ["s", "text:make it shorter", "return"])
    }

    /// The line a comment lands on is named only by the right-aligned border. Cut off, the driver
    /// will not move the selection blind; with no line asked for, the comment still goes in.
    func testOnAClippedScreenACommentOnALineIsRefusedAndOneWithoutALineIsSaved() async throws {
        let targeted = try OverlayInjector()
        targeted.clipTo = 60
        let refused = await driver(targeted).perform(.comment("tighten", line: 3))
        XCTAssertEqual(refused.failureCode, "unreadable_screen")
        XCTAssertFalse(targeted.log.contains { $0.hasPrefix("text:") }, "nothing typed on the wrong line")

        let anywhere = try OverlayInjector()
        anywhere.clipTo = 60
        let saved = await driver(anywhere).perform(.comment("tighten", line: nil))
        XCTAssertNil(saved.failureCode)
        XCTAssertEqual(anywhere.comments, 1)
    }

    func testApproveSendsAAndWaitsForTheOverlayToClose() async throws {
        let overlay = try OverlayInjector()
        let result = await driver(overlay).perform(.approve)
        XCTAssertNil(result.failureCode)
        XCTAssertEqual(overlay.keys, ["a"])
    }

    /// A key the TUI did not take is reported, not assumed.
    func testApproveThatNeverClosesTheOverlayFails() async throws {
        let overlay = try OverlayInjector()
        overlay.deaf = true
        let result = await driver(overlay).perform(.approve)
        XCTAssertEqual(result.failureCode, "unreadable_screen")
    }

    func testRequestChangesTypesOnlyOnceThePromptHoldsTheKeyboard() async throws {
        let overlay = try OverlayInjector()
        let result = await driver(overlay).perform(.requestChanges("make it shorter"))
        XCTAssertNil(result.failureCode)
        XCTAssertEqual(overlay.log, ["s", "text:make it shorter", "return"])
    }

    /// The hazard the driver exists for: with the overlay holding the keyboard, typed letters are
    /// commands, and the note's first `a` would approve.
    func testNothingIsTypedWhenSDidNotLand() async throws {
        let overlay = try OverlayInjector()
        overlay.deaf = true
        let result = await driver(overlay).perform(.requestChanges("add tests"))
        XCTAssertEqual(result.failureCode, "unreadable_screen")
        XCTAssertEqual(overlay.log, ["s"])
    }

    func testANoteIsOneLine() async throws {
        let overlay = try OverlayInjector()
        _ = await driver(overlay).perform(.requestChanges("first\nsecond"))
        XCTAssertEqual(overlay.log, ["s", "text:first second", "return"])
    }

    func testACommentIsSavedAndCounted() async throws {
        let overlay = try OverlayInjector()
        let result = await driver(overlay).perform(.comment("tighten step one", line: nil))
        XCTAssertNil(result.failureCode)
        XCTAssertEqual(overlay.log, ["c", "text:tighten step one", "return"])
        XCTAssertEqual(overlay.comments, 1)
    }

    /// The selected line is drawn in colour only, so it is learned by opening the editor and
    /// reading `commenting L<n>`, then moved by the difference.
    func testACommentOnALineMovesTheSelectionThere() async throws {
        let overlay = try OverlayInjector()
        let result = await driver(overlay).perform(.comment("why", line: 4))
        XCTAssertNil(result.failureCode)
        XCTAssertEqual(overlay.log, ["c", "escape", "j", "j", "j", "c", "text:why", "return"])
        XCTAssertEqual(overlay.commentedLine, 4)
    }

    func testNothingIsSentToAScreenWithNoOverlay() async throws {
        let overlay = try OverlayInjector()
        overlay.gone = true
        let result = await driver(overlay).perform(.approve)
        XCTAssertEqual(result.failureCode, "not_waiting")
        XCTAssertEqual(overlay.log, [])
    }

    func testAnEditorLeftOpenIsNotDrivenOver() async throws {
        let overlay = try OverlayInjector()
        overlay.mode = .comment
        let result = await driver(overlay).perform(.approve)
        XCTAssertEqual(result.failureCode, "unreadable_screen")
        XCTAssertEqual(overlay.log, [])
    }

    // MARK: The service

    private func makeService(
        drive: @escaping (GrokPlanDriver.Action) -> Result<Void, TimelineErrorCode>
    ) throws -> (service: PlanGateService, session: UUID, actions: ActionLog) {
        let dir = try sessionDirectory(transcript: "updates-plan-open.live", awaiting: true)
        let session = UUID()
        let log = ActionLog()
        let service = PlanGateService(callID: { _ in nil }, pid: { _ in nil }, sessions: { [session] })
        service.registryDirectory = dir.appendingPathComponent("no-registry")
        service.grokTranscript = { _ in dir.appendingPathComponent("updates.jsonl") }
        service.grokDrive = { _, action in
            log.actions.append(action)
            return drive(action)
        }
        return (service, session, log)
    }

    final class ActionLog { var actions: [GrokPlanDriver.Action] = [] }

    /// Measured live (2026-11-04): a deck of grok tabs only has no claude registry beat, so
    /// nothing polled plan gates and a plan under review never became one.
    func testAFleetWithNoClaudeTabStillPollsItsPlanGates() async throws {
        let (service, session, _) = try makeService { _ in .success(()) }
        let store = SessionStore(provider: nil, persistence: nil)
        store.planGates = service
        store.maintenanceTickForTesting()
        for _ in 0..<200 where service.gate(for: session) == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNotNil(service.gate(for: session))
    }

    func testAGrokPlanReviewIsAPlanGateOnTheWire() async throws {
        let (service, session, _) = try makeService { _ in .success(()) }
        await service.refresh()
        let gate = try XCTUnwrap(service.gate(for: session))
        XCTAssertEqual(gate.callID, "call-250a2711-5f38-409f-84fb-515b22120d4d-1")
        XCTAssertEqual(gate.tier, "annotate")
        XCTAssertTrue(gate.plan?.contains("3. Commit the new file.") == true)
    }

    func testApprovingSendsTheApprovalAndClosesTheGate() async throws {
        let (service, session, log) = try makeService { _ in .success(()) }
        await service.refresh()
        let call = try XCTUnwrap(service.gate(for: session)?.callID)
        let result = await service.resolve(session: session, call: call, approve: true, feedback: nil, token: UUID())
        XCTAssertNil(result.failureCode)
        XCTAssertEqual(log.actions, [.approve])
        XCTAssertNil(service.gate(for: session))
        await service.refresh()
        XCTAssertNil(service.gate(for: session), "the transcript has not closed the call yet; the tombstone holds")
    }

    func testRejectingSendsTheNoteAndAStockOneWhenThereIsNone() async throws {
        let (service, session, log) = try makeService { _ in .success(()) }
        await service.refresh()
        let call = try XCTUnwrap(service.gate(for: session)?.callID)
        _ = await service.resolve(session: session, call: call, approve: false, feedback: "too long", token: UUID())
        XCTAssertEqual(log.actions, [.requestChanges("too long")])

        let (bare, bareSession, bareLog) = try makeService { _ in .success(()) }
        await bare.refresh()
        let bareCall = try XCTUnwrap(bare.gate(for: bareSession)?.callID)
        _ = await bare.resolve(session: bareSession, call: bareCall, approve: false, feedback: nil, token: UUID())
        XCTAssertEqual(bareLog.actions, [.requestChanges("Please revise this plan.")])
    }

    func testANoteOnAnApprovalIsSavedAsACommentFirst() async throws {
        let (service, session, log) = try makeService { _ in .success(()) }
        await service.refresh()
        let call = try XCTUnwrap(service.gate(for: session)?.callID)
        _ = await service.resolve(session: session, call: call, approve: true, feedback: "ship it", token: UUID())
        XCTAssertEqual(log.actions, [.comment("ship it", line: nil), .approve])
    }

    func testARefusedKeyLeavesTheGateOpenAndTheTokenReusable() async throws {
        var refuse = true
        let (service, session, log) = try makeService { _ in refuse ? .failure("unreadable_screen") : .success(()) }
        await service.refresh()
        let call = try XCTUnwrap(service.gate(for: session)?.callID)
        let token = UUID()
        let first = await service.resolve(session: session, call: call, approve: true, feedback: nil, token: token)
        XCTAssertEqual(first.failureCode, "unreadable_screen")
        XCTAssertNotNil(service.gate(for: session))
        refuse = false
        let retry = await service.resolve(session: session, call: call, approve: true, feedback: nil, token: token)
        XCTAssertNil(retry.failureCode)
        XCTAssertEqual(log.actions, [.approve, .approve])
    }

    func testAnAnnotationOnABlockPinsToItsPlanLine() async throws {
        let (service, session, log) = try makeService { _ in .success(()) }
        await service.refresh()
        let gate = try XCTUnwrap(service.gate(for: session))
        let blocks = PlanBlocks.split(try XCTUnwrap(gate.plan))
        let block = try XCTUnwrap(blocks.blocks.first { $0.text.hasPrefix("2. Add") })
        let result = await service.annotate(session: session, call: gate.callID, text: "why", block: block.index, token: UUID())
        XCTAssertNil(result.failureCode)
        XCTAssertEqual(log.actions, [.comment("why", line: 4)])
        XCTAssertEqual(service.gate(for: session)?.annotationCount, 1)
    }
}

/// The plan overlay as a state machine, drawn with the captured screens: what grok did to each
/// key in the probe, nothing it did not.
@MainActor
final class OverlayInjector: TextInjecting {
    enum Mode { case review, request, comment }

    var mode = Mode.review
    var gone = false
    /// A TUI that takes no key.
    var deaf = false
    var comments = 0
    var cursor = 1
    /// Cut every line at this column, as a surface narrower than grok's pty reads it.
    var clipTo: Int?
    private(set) var commentedLine: Int?
    private var draft = ""
    /// Every key and paste, in order.
    private(set) var log: [String] = []
    var keys: [String] { log }

    private let review, withComments, request, editor, idle: String

    init() throws {
        review = try GrokScreenTests.screen("plan-review.live")
        withComments = try GrokScreenTests.screen("plan-review-comments.live")
        request = try GrokScreenTests.screen("plan-request-changes.live")
        editor = try GrokScreenTests.screen("plan-comment-editor.live")
        idle = try GrokScreenTests.screen("tui-idle.synthetic")
    }

    func readViewport() -> String? {
        guard let clipTo, let full = unclipped() else { return unclipped() }
        return full.components(separatedBy: "\n").map { String($0.prefix(clipTo)) }.joined(separator: "\n")
    }

    private func unclipped() -> String? {
        if gone { return idle }
        switch mode {
        case .review: return comments > 0 ? withComments : review
        case .request: return request.replacingOccurrences(of: "make it shorter", with: draft)
        case .comment:
            return editor.replacingOccurrences(of: "tighten step one", with: draft)
                .replacingOccurrences(of: "commenting L1", with: "commenting L\(cursor)")
        }
    }

    func sendCharacterKey(_ character: Character) {
        log.append(String(character))
        guard !deaf, mode == .review else { return }
        switch character {
        case "a": gone = true
        case "s": mode = .request; draft = ""
        case "c": mode = .comment; draft = ""
        case "j": cursor += 1
        case "k": cursor -= 1
        default: break
        }
    }

    func sendEscape() {
        log.append("escape")
        if !deaf, mode == .comment { mode = .review }
    }

    func sendText(_ text: String) {
        log.append("text:\(text)")
        if !deaf, mode != .review { draft = text }
    }

    func sendReturn() {
        log.append("return")
        guard !deaf else { return }
        switch mode {
        case .request: gone = true
        case .comment: comments += 1; commentedLine = cursor; mode = .review
        case .review: break
        }
    }

    func sendKillLine() {}
    func sendYank() {}
    func sendArrowDown() {}
    func sendArrowUp() {}
    func sendTab() {}
    func sendControlKey(_ letter: Character) {}
}
