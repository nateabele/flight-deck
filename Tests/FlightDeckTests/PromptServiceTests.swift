import FleetKit
import XCTest
@testable import FlightDeck

/// The type that turns "a phone tapped a button" into "the Mac drove its own terminal".
///
/// **Its entire job is the re-derivation**, and that is the property most of this file asserts:
/// the open call is recomputed from the transcript on every answer, and a call that is no
/// longer the newest unanswered one is refused. A cache would be faster and would not close
/// the race this exists for.
///
/// **Every fixture that must refuse puts a live dialog on the spy's screen**, and that is not
/// decoration. With no list up, `SessionStore.answerPrompt` refuses on its own — so a test
/// whose service dropped the call-id comparison would still be green, and `spy.events.isEmpty`
/// would be asserting the screen rather than the guard. With the list up, a service that
/// answered the wrong call types.
@MainActor
final class PromptServiceTests: XCTestCase {
    private final class StubProvider: SurfaceProvider {
        func makeSurface(_ config: Ghostty.SurfaceConfiguration) -> Ghostty.SurfaceView? { nil }
        func tick() {}
        var defaultFontSize: Float { 12 }
    }

    private struct SilentReporter: AgentLaunchFailureReporting {
        func report(_ error: AgentLaunchError) {}
    }

    /// Answers `thread/name/set` so a codex tab can be created at all. Lifted from
    /// `AnswerPromptTests`, which needs a real codex tab for the same reason.
    private final class ScriptedCodexTransport: CodexTransport {
        var onLine: ((String) -> Void)?
        func send(_ line: String) {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let method = obj["method"] as? String, let id = obj["id"] as? Int else { return }
            switch method {
            case "thread/start":
                onLine?(#"{"id":\#(id),"result":{"thread":{"id":"01a01269-baa6-7493-8d15-8fa21bcb602b","cwd":"/w/a","path":"/r/x.jsonl"}}}"#)
            default:
                onLine?(#"{"id":\#(id),"result":{}}"#)
            }
        }
    }

    /// Thrown after an `XCTFail`, so a helper that cannot build its fixture stops the test it
    /// was building it for rather than returning a service nothing was set up on.
    private struct CodexTabUnavailable: Error {}

    /// Counts the reads the seam performed. `PromptService.tail` is `@Sendable`, so a captured
    /// `var` cannot be mutated from inside one; every call arrives on the main actor, inline
    /// from `answer`, which is what `@unchecked` records here.
    private final class ReadCount: @unchecked Sendable {
        var value = 0
    }

    private var projectsRoot: URL!
    private var tmp: URL { URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true) }

    override func setUpWithError() throws {
        projectsRoot = tmp.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: projectsRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: projectsRoot)
    }

    private func entry(_ sid: UUID, _ activity: SessionActivity, cwd: String)
        -> ClaudeStatusFile.Entry {
        .init(pid: 1, sessionID: sid, activity: activity, waitingFor: nil,
              startedAt: 1, cwd: cwd, procStart: "start-a")
    }

    /// A claude tab whose injection settles synchronously, so the tests read as straight-line
    /// code — `AnswerPromptTests.makeStore`, plus the service under test.
    private func makeService(activity: SessionActivity)
        -> (PromptService, SessionStore, SpyInjector, UUID) {
        let store = SessionStore(provider: StubProvider(), persistence: nil)
        store.transcriptsRootOverride = projectsRoot
        store.codexIndexURLOverride = projectsRoot.appendingPathComponent("session_index.jsonl")
        let spy = SpyInjector()
        store.injectorOverride = spy
        store.injectionSettle = { $0() }
        let session = store.newSession(in: tmp)
        store.applyRegistry([1: entry(session.pinnedConversationID, activity, cwd: tmp.path)])
        spy.events.removeAll()
        // Silenced: the production sink appends to the developer's own
        // `~/Library/Logs/flight-deck-prompt.log`, and every refusal these tests provoke on
        // purpose would land in it. `PromptLifecycleTests` is where the records are asserted.
        let service = PromptService(store: store)
        service.lifecycleSink = { _ in }
        return (service, store, spy, session.id)
    }

    /// A codex tab, given a status directly because no claude registry describes one.
    private func makeCodexService(activity: SessionActivity) async throws
        -> (PromptService, SessionStore, SpyInjector, UUID) {
        let store = SessionStore(provider: StubProvider(), persistence: nil)
        store.transcriptsRootOverride = projectsRoot
        store.codexIndexURLOverride = projectsRoot.appendingPathComponent("session_index.jsonl")
        store.launchFailureReporter = SilentReporter()
        // The fixture's rollout path does not exist on disk; stubbed true so creation reaches
        // success rather than tripping `prepare`'s history-contract check.
        store.overrideAdapter(
            CodexAdapter(rpc: CodexRPC(transport: ScriptedCodexTransport()), rolloutExists: { _ in true }),
            for: .codex, account: nil
        )
        let spy = SpyInjector()
        store.injectorOverride = spy
        store.injectionSettle = { $0() }
        guard case .success(let id) = await store.createSession(agent: .codex, in: tmp.path) else {
            XCTFail("codex tab creation must succeed against a scripted transport")
            throw CodexTabUnavailable()
        }
        store.applyRegistryForTesting([id: SessionStatus(activity: activity)])
        spy.events.removeAll()
        // Silenced: the production sink appends to the developer's own
        // `~/Library/Logs/flight-deck-prompt.log`, and every refusal these tests provoke on
        // purpose would land in it. `PromptLifecycleTests` is where the records are asserted.
        let service = PromptService(store: store)
        service.lifecycleSink = { _ in }
        return (service, store, spy, id)
    }

    /// The wire code an answer came back with, or `nil` for success.
    ///
    /// `Result<Void, _>` is not `Equatable` — `Void` is not — so the assertions read the code
    /// out rather than comparing whole results. `nil` for success is the spelling
    /// `AnswerDispatch.errorCode` already uses, and the one `FleetService`'s command arm
    /// reads.
    private func code(_ result: Result<Void, TimelineErrorCode>) -> String? {
        guard case .failure(let error) = result else { return nil }
        return error.code
    }

    private func askLine(_ id: String, multiSelect: Bool = false) -> String {
        """
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use",\
        "id":"\(id)","name":"AskUserQuestion","input":{"questions":[{"question":"Which?",\
        "multiSelect":\(multiSelect),"options":[{"label":"Yes"},{"label":"No"}]}]}}]}}
        """
    }

    private func bashLine(_ id: String) -> String {
        """
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use",\
        "id":"\(id)","name":"Bash","input":{"command":"rm -rf build"}}]}}
        """
    }

    private func resultLine(_ id: String) -> String {
        """
        {"type":"user","message":{"role":"user","content":[{"type":"tool_result",\
        "tool_use_id":"\(id)","content":"done"}]}}
        """
    }

    /// A Claude Code bookkeeping record — `last-prompt`, `custom-title`, `mode`, and the like —
    /// interleaved into the same transcript file as the conversation. `ClaudeTimelineMapper`
    /// maps every one of these to no items (its `switch` on `type` only produces items for
    /// `"user"`/`"assistant"`), which is exactly what lets a run of them crowd a real dialog out
    /// of a small fixed-size tail. The type name itself does not matter to the widen loop —
    /// that is the whole point of noticing "nothing found" rather than naming suspect types —
    /// so one fixed name stands in for the whole family here.
    private func bookkeepingLine(_ type: String = "custom-title") -> String {
        #"{"type":"\#(type)"}"#
    }

    func testAnsweringTheOpenQuestionDrivesTheTerminal() {
        let (service, _, spy, id) = makeService(activity: .waiting)
        let lines = [SourceLine(offset: 0, text: askLine("toolu_A"))]
        service.tail = { _, _ in (lines, false) }
        spy.showOptions(["Yes", "No"], selected: 0)
        XCTAssertNil(
            code(service.answer(session: id, agent: nil, call: "toolu_A",
                                answer: .option(index: 1, label: "No"), token: UUID()))
        )
        XCTAssertEqual(spy.events, [.arrow(1), .ret])
    }

    /// **Racing the Mac, the simple case.** The user answered in the terminal, so the call the
    /// phone named now has a result and there is no open call at all — while the dialog the
    /// terminal has moved on to is still up on screen, which is what makes "nothing was typed"
    /// mean something here.
    func testAnAnswerToACallThatHasSinceBeenAnsweredIsRefused() {
        let (service, _, spy, id) = makeService(activity: .waiting)
        let lines = [
            SourceLine(offset: 0, text: askLine("toolu_A")),
            SourceLine(offset: 100, text: resultLine("toolu_A")),
        ]
        service.tail = { _, _ in (lines, false) }
        spy.showOptions(["Yes", "No"], selected: 0)
        XCTAssertEqual(
            code(service.answer(session: id, agent: nil, call: "toolu_A",
                                answer: .option(index: 0, label: "Yes"), token: UUID())),
            "prompt_changed"
        )
        XCTAssertTrue(spy.events.isEmpty, "an answered call is not answered a second time")
    }

    /// **Racing the Mac, the hard case — and the one a cache would not have caught.** The user
    /// approves prompt 1 in the terminal, claude raises prompt 2 immediately, and the session
    /// NEVER leaves `waiting`, so the phone's card can still be showing prompt 1 when a thumb
    /// comes down. A stale tap must not approve prompt 2, which nobody read.
    ///
    /// `WireSession.openPromptCall` pushes that supersede now, so the card should be gone by
    /// the time a finger reaches it — which makes this rarer and not one bit less necessary.
    /// The frame can be in flight, dropped, or ignored; this refusal is what stands between
    /// any of those and a keystroke at a real terminal.
    ///
    /// The spy is showing prompt 2's dialog, so the refusal has to come from the call-id
    /// comparison: a service that dropped it would find prompt 2, be handed a screen it can
    /// read perfectly well, and press Return on it.
    func testAnAnswerToASupersededCallIsRefusedEvenWhileStillWaiting() {
        let (service, _, spy, id) = makeService(activity: .waiting)
        let lines = [
            SourceLine(offset: 0, text: bashLine("toolu_ONE")),
            SourceLine(offset: 100, text: resultLine("toolu_ONE")),
            SourceLine(offset: 200, text: bashLine("toolu_TWO")),
        ]
        service.tail = { _, _ in (lines, false) }
        spy.showOptions(["Yes", "No"], selected: 0)
        XCTAssertEqual(
            code(service.answer(session: id, agent: nil, call: "toolu_ONE", answer: .allow, token: UUID())),
            "prompt_changed"
        )
        XCTAssertTrue(spy.events.isEmpty, "nothing may be typed at a dialog nobody read")
    }

    /// **The same race, from the phone's second tap** — and the sequence a cache is built
    /// out of. The phone answers prompt 1 and it lands; the terminal moves to prompt 2 with
    /// the session never leaving `waiting`, so the card is never torn down; the phone's
    /// deadline elapses and a thumb comes down on it again. A service holding what it last
    /// served would still match prompt 1 and would press Return on prompt 2 — which is up on
    /// screen here, so a mutation that answers it types rather than merely returning the
    /// wrong code.
    func testASecondTapOnTheSameCardIsRefusedOnceTheDialogHasMovedOn() {
        let (service, _, spy, id) = makeService(activity: .waiting)
        let one = [SourceLine(offset: 0, text: bashLine("toolu_ONE"))]
        let two = one + [
            SourceLine(offset: 100, text: resultLine("toolu_ONE")),
            SourceLine(offset: 200, text: bashLine("toolu_TWO")),
        ]
        spy.showOptions(["Yes", "No"], selected: 0)

        service.tail = { _, _ in (one, false) }
        XCTAssertNil(code(service.answer(session: id, agent: nil, call: "toolu_ONE", answer: .allow,
                                         token: UUID())))
        XCTAssertEqual(spy.events, [.ret], "the first tap is the one that lands")

        spy.events.removeAll()
        service.tail = { _, _ in (two, false) }
        XCTAssertEqual(
            code(service.answer(session: id, agent: nil, call: "toolu_ONE", answer: .allow, token: UUID())),
            "prompt_changed"
        )
        XCTAssertTrue(spy.events.isEmpty, "the card is stale; prompt 2 is not what was read")
    }

    /// **The refusal that has to be its own sentence.** `OpenPrompt.find` gates on `waiting`
    /// too, and `SessionStore.answerPrompt` gates on it a third time, so an idle session is
    /// refused three ways over — but only this service's guard can say *why*. Without it the
    /// phone is told the prompt changed when what happened is that nothing is blocked.
    func testAnAnswerWhileNothingIsOpenIsRefused() {
        let (service, _, spy, id) = makeService(activity: .idle)
        let lines = [SourceLine(offset: 0, text: bashLine("toolu_A"))]
        service.tail = { _, _ in (lines, false) }
        XCTAssertEqual(
            code(service.answer(session: id, agent: nil, call: "toolu_A", answer: .deny, token: UUID())),
            "not_waiting"
        )
        XCTAssertTrue(spy.events.isEmpty)
    }

    func testAnUnknownSessionIsRefused() {
        let (service, _, _, _) = makeService(activity: .waiting)
        XCTAssertEqual(
            code(service.answer(session: UUID(), agent: nil, call: "toolu_A", answer: .deny, token: UUID())),
            "unknown_session"
        )
    }

    /// **The re-derivation happens on every answer, not once.** Two answers, two reads. A
    /// service that cached the first derivation would read once and would then be answering
    /// from a picture of the past — which is the whole failure the hard-race test above
    /// describes.
    func testTheOpenCallIsRederivedOnEveryAnswer() {
        let (service, _, spy, id) = makeService(activity: .waiting)
        let lines = [SourceLine(offset: 0, text: bashLine("toolu_A"))]
        let reads = ReadCount()
        service.tail = { _, _ in
            reads.value += 1
            return (lines, false)
        }
        XCTAssertNil(code(service.answer(session: id, agent: nil, call: "toolu_A", answer: .deny,
                                         token: UUID())))
        XCTAssertNil(code(service.answer(session: id, agent: nil, call: "toolu_A", answer: .deny,
                                         token: UUID())))
        XCTAssertEqual(reads.value, 2)
        XCTAssertEqual(spy.events, [.escape, .escape], "both answers were carried out")
    }

    /// **A refusal the store makes is forwarded verbatim, not flattened into this service's
    /// own.** `unanswerable` sends a reader somewhere entirely different from
    /// `prompt_changed`: the dialog is exactly the one they are looking at, and it has to be
    /// answered at the Mac. The shape is a multi-select question, which is the real thing
    /// `PromptQuestion` refuses.
    func testARefusalFromTheStoreKeepsItsOwnCode() {
        let (service, _, spy, id) = makeService(activity: .waiting)
        let lines = [SourceLine(offset: 0, text: askLine("toolu_A", multiSelect: true))]
        service.tail = { _, _ in (lines, false) }
        spy.showOptions(["Yes", "No"], selected: 0)
        XCTAssertEqual(
            code(service.answer(session: id, agent: nil, call: "toolu_A",
                                answer: .option(index: 0, label: "Yes"), token: UUID())),
            "unanswerable"
        )
        XCTAssertTrue(spy.events.isEmpty)
    }

    /// A retry of an answer that already landed is a success, not an error. The phone re-sends
    /// on its own deadline (`SessionTimelineModel.noConfirmation`), and `AnswerDispatch`
    /// deliberately calls that `duplicate` with no error code — a refusal here would draw an
    /// error over an answer that worked.
    func testARetryOfAnAnswerThatLandedIsNotAnError() {
        let (service, _, spy, id) = makeService(activity: .waiting)
        let lines = [SourceLine(offset: 0, text: bashLine("toolu_A"))]
        service.tail = { _, _ in (lines, false) }
        let token = UUID()
        XCTAssertNil(code(service.answer(session: id, agent: nil, call: "toolu_A", answer: .deny,
                                         token: token)))
        XCTAssertNil(code(service.answer(session: id, agent: nil, call: "toolu_A", answer: .deny,
                                         token: token)))
        XCTAssertEqual(spy.events, [.escape], "the retry is answered, not carried out twice")
    }

    /// Codex now has native and screen offers. Claude-shaped transcript text is still
    /// insufficient evidence of a Codex dialog, and must never cause a terminal keystroke.
    func testCodexCannotAnswerAClaudeTranscriptCallWithoutANativeOffer() async throws {
        let (service, _, spy, id) = try await makeCodexService(activity: .waiting)
        let lines = [SourceLine(offset: 0, text: bashLine("toolu_A"))]
        service.tail = { _, _ in (lines, false) }
        XCTAssertEqual(
            code(service.answer(session: id, agent: nil, call: "toolu_A", answer: .deny, token: UUID())),
            "prompt_changed"
        )
        XCTAssertTrue(
            spy.events.isEmpty,
            "no Escape at a dialog this build cannot identify — the driver could press the "
            + "key, which is exactly why the second half of the question has to be asked"
        )
    }

    func testNativeCodexOfferReachesThePhoneAndAnswersWithoutTerminalKeys() async throws {
        let (service, store, spy, id) = try await makeCodexService(activity: .waiting)
        let transport = ScriptedCodexTransport()
        let rpc = CodexRPC(transport: transport)
        let dialogs = CodexNativeDialogs(rpc: rpc)
        store.overrideAdapter(CodexAdapter(rpc: rpc, nativeDialogs: dialogs, rolloutExists: { _ in true }), for: .codex, account: nil)
        let thread = try XCTUnwrap(store.repos.flatMap(\.sessions).first { $0.id == id }?.pinnedConversationID)
        dialogs.receive(id: "native-approval", method: "item/commandExecution/requestApproval", params: [
            "threadId": thread.uuidString, "command": "git status", "availableDecisions": ["accept", "cancel"]])
        let open = try service.pushedOpenPrompt(inSession: id).get()
        XCTAssertEqual(service.offeredOpenPrompt(inSession: id), open)
        XCTAssertNil(code(service.answer(session: id, agent: nil, call: open.callID,
            answer: .option(index: 0, label: "Allow once"), token: UUID())))
        XCTAssertTrue(spy.events.isEmpty, "native answers must not type into the terminal")
        dialogs.notify("serverRequest/resolved", params: ["threadId": thread.uuidString, "requestId": "native-approval"])
        XCTAssertEqual(code(service.answer(session: id, agent: nil, call: open.callID, answer: .deny, token: UUID())), "prompt_changed")
    }

    /// A sign-in tab has no rollout. Only a current native or screen offer may be answered.
    func testCodexSignInWithoutAScreenOfferDoesNotType() {
        let store = SessionStore(provider: StubProvider(), persistence: nil)
        store.transcriptsRootOverride = projectsRoot
        store.codexIndexURLOverride = projectsRoot.appendingPathComponent("session_index.jsonl")
        store.launchFailureReporter = SilentReporter()
        // A store with no `PreferencesStore` resolves every tab to the nil account, whatever
        // the sign-in account's own id is — which is the key this override has to be filed
        // under, and for codex a miss means building a real stack.
        store.overrideAdapter(
            CodexAdapter(rpc: CodexRPC(transport: ScriptedCodexTransport())),
            for: .codex, account: nil
        )
        let spy = SpyInjector()
        store.injectorOverride = spy
        store.injectionSettle = { $0() }
        let account = AgentAccount(
            agent: .codex, displayName: "signing in",
            home: projectsRoot.appendingPathComponent("codex-home", isDirectory: true)
        )
        let session = store.openSignInSession(
            for: account, in: tmp.path,
            using: LoginInvocation(command: "codex login", inject: nil)
        )
        // The tab has to be waiting, or `not_waiting` refuses first and this proves nothing.
        store.applyRegistryForTesting([session.id: SessionStatus(activity: .waiting)])
        spy.events.removeAll()

        let service = PromptService(store: store)
        service.lifecycleSink = { _ in }
        // Non-empty, so a service that reached the read would find a call rather than being
        // saved by an empty tail — the distinction `prompt_changed` would otherwise hide.
        // Built out here rather than inside the `@Sendable` seam, which cannot reach `self`.
        let lines = [SourceLine(offset: 0, text: bashLine("toolu_A"))]
        service.tail = { _, _ in (lines, false) }

        XCTAssertEqual(
            code(service.answer(session: session.id, agent: nil, call: "toolu_A", answer: .deny, token: UUID())),
            "prompt_changed"
        )
        XCTAssertTrue(spy.events.isEmpty, "no Escape into a codex TUI this build cannot read")
    }

    // MARK: Widen-retry — the "Scroll Text" regression

    /// **The exact reported shape.** A small tail lands entirely on Claude Code's own
    /// bookkeeping lines and finds nothing, but `hasMore` says real history still precedes it —
    /// the live transcript's last 8 raw lines were 8 bookkeeping records with the actual
    /// `AskUserQuestion` sitting one line further back. `openPrompt(inSession:)` must widen
    /// rather than give up on that first empty read.
    func testOpenPromptWidensPastARunOfBookkeepingLinesToFindTheRealQuestion() {
        let (service, _, _, id) = makeService(activity: .waiting)
        let small = [Int](repeating: 0, count: 8).map { _ in
            SourceLine(offset: 0, text: bookkeepingLine())
        }
        let widened = small + [SourceLine(offset: 800, text: askLine("toolu_REAL"))]
        let firstLimit = PromptService.tailRecords
        service.tail = { _, limit in
            limit == firstLimit ? (small, true) : (widened, true)
        }
        guard case .success(let open) = service.openPrompt(inSession: id) else {
            return XCTFail("the widened read holds the real question")
        }
        XCTAssertEqual(open.callID, "toolu_REAL")
    }

    /// **The give-up path, unchanged from today.** `hasMore` false at the very first, smallest
    /// read means there is nothing further back to look at — exactly the ordinary "nothing is
    /// open" case — so this must still answer `"prompt_changed"` on the first read, not widen
    /// into a read that can only repeat the same empty answer.
    func testOpenPromptGivesUpOnTheFirstReadWhenNoMoreHistoryExists() {
        let (service, _, _, id) = makeService(activity: .waiting)
        let reads = ReadCount()
        let lines = [SourceLine(offset: 0, text: bookkeepingLine())]
        service.tail = { _, _ in
            reads.value += 1
            return (lines, false)
        }
        XCTAssertEqual(code(service.answer(session: id, agent: nil, call: "toolu_A", answer: .deny,
                                           token: UUID())), "prompt_changed")
        XCTAssertEqual(reads.value, 1, "no history above the first read means no reason to widen")
    }

    /// **The ceiling is a hard stop, not a suggestion, and the growth factor is exactly ×8.**
    /// A transcript that is bookkeeping all the way up — or a stub that lies and always claims
    /// more history — must not spin forever; the loop starting at `Self.tailRecords` and
    /// multiplying by 8 reaches `Self.maxTailRecords` in exactly four reads (8, 64, 512, 4096),
    /// and the fourth must be the last one performed. The line count is made to grow with
    /// `limit` (rather than being fixed, as the other tests here use) specifically so the
    /// progress guard added alongside the ceiling never trips first — this test pins the
    /// *record-count* ceiling; `testOpenPromptWidenLoopStopsEarlyWhenAWiderReadFindsNoMoreLines`
    /// below pins the progress guard.
    func testOpenPromptWidenLoopStopsAtTheCeilingRatherThanSpinning() {
        let (service, _, _, id) = makeService(activity: .waiting)
        var limitsSeen: [Int] = []
        let bookkeeping = bookkeepingLine()
        service.tail = { _, limit in
            limitsSeen.append(limit)
            let lines = (0..<limit).map { _ in SourceLine(offset: 0, text: bookkeeping) }
            return (lines, true)
        }
        XCTAssertEqual(code(service.answer(session: id, agent: nil, call: "toolu_A", answer: .deny,
                                           token: UUID())), "prompt_changed")
        XCTAssertEqual(limitsSeen, [8, 64, 512, 4096],
                       "8, 64, 512, 4096 — ×8 each step, and the loop must stop there, not spin")
    }

    /// **A hit short-circuits immediately, even when `hasMore` says there is more to read.**
    /// `hasMore` is only ever consulted after a miss — every other test above that finds
    /// something uses `hasMore: false`, which would still pass a regression that checked
    /// `hasMore` before attempting the find at all. This is the one that catches it.
    func testOpenPromptStopsWideningTheInstantItFindsSomethingEvenWhenHasMoreIsTrue() {
        let (service, _, _, id) = makeService(activity: .waiting)
        let reads = ReadCount()
        let lines = [SourceLine(offset: 0, text: askLine("toolu_A"))]
        service.tail = { _, _ in
            reads.value += 1
            return (lines, true)
        }
        guard case .success(let open) = service.openPrompt(inSession: id) else {
            return XCTFail("a found call must short-circuit regardless of hasMore")
        }
        XCTAssertEqual(open.callID, "toolu_A")
        XCTAssertEqual(reads.value, 1, "a hit never triggers a widen, no matter what hasMore says")
    }

    /// **The progress guard is what actually protects a real, multi-hour `answerless` episode.**
    /// `TranscriptPager` only ever extends backwards from the same anchor, so a wider read that
    /// comes back with the exact same line count as the last one means the file ran out before
    /// the requested count did — `TranscriptPager`'s own byte-scan ceiling (`maxScan`), not this
    /// loop's record ceiling, is what is actually limiting it (see `maxTailRecords`'s own doc
    /// comment). Widening again in that state cannot find more, only pay for a repeat scan of
    /// the same bytes — exactly the cost that must not recur on every ~500ms registry tick for
    /// as long as an episode lasts. So `hasMore: true` alone must not be enough to keep going:
    /// a second read with no more lines than the first must stop, well short of the ceiling.
    func testOpenPromptWidenLoopStopsEarlyWhenAWiderReadFindsNoMoreLines() {
        let (service, _, _, id) = makeService(activity: .waiting)
        let reads = ReadCount()
        let lines = [SourceLine(offset: 0, text: bookkeepingLine())]
        service.tail = { _, _ in
            reads.value += 1
            return (lines, true) // same count every time, despite `hasMore` staying true
        }
        XCTAssertEqual(code(service.answer(session: id, agent: nil, call: "toolu_A", answer: .deny,
                                           token: UUID())), "prompt_changed")
        XCTAssertEqual(reads.value, 2,
                       "no growth after the first widen attempt means stop, not spin to the ceiling")
    }

    // MARK: The scheduled probe — the 2026-10-05 CPU regression

    /// Writes `lines` to the transcript the store resolves for `id`, so the probe's file stamp
    /// has a real file to stat. The content is irrelevant to the derivation — `tail` is stubbed
    /// in every test below — only the file's identity and size are read off it.
    private func writeTranscript(for store: SessionStore, _ id: UUID, _ lines: [String]) throws {
        guard case .file(_, let url) = store.timelineSource(of: id) else {
            return XCTFail("a claude tab resolves to a transcript file")
        }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: false, encoding: .utf8)
    }

    private func appendTranscript(for store: SessionStore, _ id: UUID, _ line: String) throws {
        guard case .file(_, let url) = store.timelineSource(of: id) else {
            return XCTFail("a claude tab resolves to a transcript file")
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((line + "\n").utf8))
    }

    /// **The live failure.** A `waiting` tab whose transcript held no open call was re-read
    /// on every registry tick — 7 MB, twice over through the widen loop, every 500ms, on the
    /// main thread, for as long as the tab stayed `waiting`. Flight Deck sat at 112% CPU. A
    /// file that has not changed cannot have a different answer, so the second ask of an
    /// unchanged transcript must read nothing.
    func testThePushedProbeDoesNotRereadAnUnchangedTranscript() throws {
        let (service, store, _, id) = makeService(activity: .waiting)
        try writeTranscript(for: store, id, [bookkeepingLine()])
        let reads = ReadCount()
        let lines = [SourceLine(offset: 0, text: bookkeepingLine())]
        service.tail = { _, _ in
            reads.value += 1
            return (lines, false)
        }
        for _ in 0..<5 {
            guard case .failure(let code) = service.pushedOpenPrompt(inSession: id) else {
                return XCTFail("nothing is open in a bookkeeping-only tail")
            }
            XCTAssertEqual(code.code, "prompt_changed")
        }
        XCTAssertEqual(reads.value, 1, "four of five asks were of an unchanged file")
    }

    /// The other half of the cache's contract, and the one the "no cache" rule above was
    /// written to protect: claude answering one dialog and raising the next **appends** — so
    /// the file changes, and a changed file is re-derived. A cache keyed on anything that
    /// survives an append would hand the phone the dialog that is gone.
    func testThePushedProbeRederivesOnceTheTranscriptChanges() throws {
        let (service, store, _, id) = makeService(activity: .waiting)
        try writeTranscript(for: store, id, [bashLine("toolu_A")])
        let current = ReadCount()  // 0 → toolu_A, 1 → toolu_B
        let a = [SourceLine(offset: 0, text: bashLine("toolu_A"))]
        let b = a + [SourceLine(offset: 1, text: resultLine("toolu_A")),
                     SourceLine(offset: 2, text: bashLine("toolu_B"))]
        service.tail = { _, _ in (current.value == 0 ? a : b, false) }

        XCTAssertEqual(try service.pushedOpenPrompt(inSession: id).get().callID, "toolu_A")
        current.value = 1
        XCTAssertEqual(try service.pushedOpenPrompt(inSession: id).get().callID, "toolu_A",
                       "unchanged file: the cached answer, even though the stub has moved on")
        try appendTranscript(for: store, id, resultLine("toolu_A"))
        XCTAssertEqual(try service.pushedOpenPrompt(inSession: id).get().callID, "toolu_B",
                       "an appended file is a new question")
    }

    /// **The widen leaves the main thread.** The first, small read stays inline — it answers
    /// the overwhelmingly common case in one window, and doing it inline is what keeps a
    /// freshly-blocked tab's card from arriving a poll late. A miss that needs widening is
    /// the expensive case (up to the pager's 8 MB scan ceiling), and that one runs off the
    /// main actor; the poll that launched it is told "not known yet" rather than waiting.
    func testThePolledProbeWidensOffTheMainThreadAndReportsWhenSettled() async throws {
        let (service, store, _, id) = makeService(activity: .waiting)
        try writeTranscript(for: store, id, [askLine("toolu_REAL")])
        let small = (0..<8).map { _ in SourceLine(offset: 0, text: bookkeepingLine()) }
        let widened = [SourceLine(offset: 0, text: askLine("toolu_REAL"))] + small
        let firstLimit = PromptService.tailRecords
        let wideReadsOffMain = ReadCount()
        let narrowReadsOnMain = ReadCount()
        service.tail = { _, limit in
            if limit == firstLimit {
                if Thread.isMainThread { narrowReadsOnMain.value += 1 }
                return (small, true)
            }
            if !Thread.isMainThread { wideReadsOffMain.value += 1 }
            return (widened, false)
        }
        let settled = expectation(description: "the widen reports back")
        service.onPolledSettled = { settled.fulfill() }

        XCTAssertNil(service.polledOpenPrompt(inSession: id),
                     "a poll does not wait on a widen; nothing is known yet")
        XCTAssertEqual(narrowReadsOnMain.value, 1, "the first window is read inline")

        await fulfillment(of: [settled], timeout: 5)
        XCTAssertGreaterThan(wideReadsOffMain.value, 0, "the widened read ran off the main thread")
        XCTAssertEqual(try service.polledOpenPrompt(inSession: id)?.get().callID, "toolu_REAL")
        XCTAssertEqual(narrowReadsOnMain.value, 1, "and the settled answer is served from cache")
    }

    /// While a re-widen is in flight, an earlier *refusal* for the same tab is still served,
    /// so a stuck episode is not reset by a transcript that keeps growing under it — a reset
    /// on every append would mean `answerless` could never reach its 5s rung on exactly the
    /// tabs it exists for. An earlier *call* has its own rule, in the two tests below.
    func testAPendingWidenServesTheLastRefusal() async throws {
        let (service, store, _, id) = makeService(activity: .waiting)
        try writeTranscript(for: store, id, [bookkeepingLine()])
        let small = (0..<8).map { _ in SourceLine(offset: 0, text: bookkeepingLine()) }
        let firstLimit = PromptService.tailRecords
        let gate = DispatchSemaphore(value: 0)
        let blockWide = ReadCount()  // 1 → the off-main read waits on `gate`
        service.tail = { _, limit in
            if limit == firstLimit { return (small, true) }
            if blockWide.value == 1 { gate.wait() }
            return (small, false)
        }

        var settled = expectation(description: "first widen")
        service.onPolledSettled = { settled.fulfill() }
        XCTAssertNil(service.polledOpenPrompt(inSession: id))
        await fulfillment(of: [settled], timeout: 5)
        guard case .failure(let refusal)? = service.polledOpenPrompt(inSession: id) else {
            return XCTFail("bookkeeping all the way up is a refusal")
        }
        XCTAssertEqual(refusal.code, "prompt_changed")

        blockWide.value = 1
        settled = expectation(description: "second widen")
        try appendTranscript(for: store, id, bookkeepingLine())
        guard case .failure(let stale)? = service.polledOpenPrompt(inSession: id) else {
            return XCTFail("the last refusal stands while the re-read is in flight")
        }
        XCTAssertEqual(stale.code, "prompt_changed")
        gate.signal()
        await fulfillment(of: [settled], timeout: 5)
    }

    /// A question left open while background agents work collects bookkeeping records behind it,
    /// and eight of them push it out of the first window. Answering "not known yet" there sent
    /// the phone `noPrompt` for a tick and then the same call again, so the card blinked out and
    /// back on every such append (159 of 810 real questions had eight or more records behind them).
    func testAPendingWidenKeepsACallNothingHasAnswered() async throws {
        let (service, store, _, id) = makeService(activity: .waiting)
        try writeTranscript(for: store, id, [askLine("toolu_A")])
        let small = (0..<8).map { _ in SourceLine(offset: 0, text: bookkeepingLine()) }
        let open = [SourceLine(offset: 0, text: askLine("toolu_A"))]
        let firstLimit = PromptService.tailRecords
        let phase = ReadCount()  // 0 → the call is in the first window; 1 → it has scrolled out
        service.tail = { _, limit in
            if phase.value == 0 { return (open, false) }
            return limit == firstLimit ? (small, true) : (open + small, false)
        }
        XCTAssertEqual(try service.polledOpenPrompt(inSession: id)?.get().callID, "toolu_A")

        phase.value = 1
        let settled = expectation(description: "the re-widen lands")
        service.onPolledSettled = { settled.fulfill() }
        try appendTranscript(for: store, id, bookkeepingLine())
        XCTAssertEqual(try service.polledOpenPrompt(inSession: id)?.get().callID, "toolu_A",
                       "nothing new mentions the call, so it is still the one on screen")
        XCTAssertEqual(try service.polledOpenPrompt(inSession: id)?.get().callID, "toolu_A",
                       "and a second poll while the widen is in flight says the same")
        await fulfillment(of: [settled], timeout: 5)
        XCTAssertEqual(try service.polledOpenPrompt(inSession: id)?.get().callID, "toolu_A")
    }

    /// The other half: a call whose result is in the first window is never served while a
    /// re-widen is in flight. It is the one the user just answered in the terminal.
    func testAPendingWidenNeverServesAnAnsweredCall() async throws {
        let (service, store, _, id) = makeService(activity: .waiting)
        try writeTranscript(for: store, id, [bashLine("toolu_A")])
        let small = [SourceLine(offset: 0, text: resultLine("toolu_A"))]
            + (0..<7).map { _ in SourceLine(offset: 0, text: bookkeepingLine()) }
        let open = [SourceLine(offset: 0, text: bashLine("toolu_A"))]
        let firstLimit = PromptService.tailRecords
        let phase = ReadCount()  // 0 → the call is open; 1 → answered, the call scrolled out
        service.tail = { _, limit in
            if phase.value == 0 { return (open, false) }
            return limit == firstLimit ? (small, true) : (open + small, false)
        }
        XCTAssertEqual(try service.polledOpenPrompt(inSession: id)?.get().callID, "toolu_A")

        phase.value = 1
        let settled = expectation(description: "the re-widen lands")
        service.onPolledSettled = { settled.fulfill() }
        try appendTranscript(for: store, id, resultLine("toolu_A"))
        XCTAssertNil(service.polledOpenPrompt(inSession: id),
                     "not known yet — never the call the file has since moved past")
        await fulfillment(of: [settled], timeout: 5)
    }

    // MARK: Background subagents — the "Flywheel Planning" report (2026-10-05)

    /// Every record in a subagent's own file carries `"isSidechain":true` (claude 2.1.289).
    /// The first version of these fixtures left it out and passed, while the real files were
    /// dropped whole by `ClaudeTimelineMapper`'s sidechain guard: the fix found nothing live.
    private func sidechain(_ line: String) -> String {
        "{\"isSidechain\":true," + line.dropFirst()
    }

    /// Writes a subagent transcript beside the tab's own, where claude puts a background
    /// Agent's: `<conversation>/subagents/agent-<id>.jsonl`.
    @discardableResult
    private func writeSubagent(
        for store: SessionStore, _ id: UUID, agent: String, _ lines: [String]
    ) throws -> URL {
        guard case .file(_, let url) = store.timelineSource(of: id) else {
            XCTFail("a claude tab resolves to a transcript file")
            return URL(fileURLWithPath: "/")
        }
        let dir = url.deletingPathExtension().appendingPathComponent("subagents", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("agent-\(agent).jsonl")
        try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: false, encoding: .utf8)
        return file
    }

    /// **The live failure.** A background implementer subagent hit a Bash permission dialog.
    /// claude drew it in the parent's TUI ("Bash command · from the implementer agent") and set
    /// the parent `waiting` / "permission prompt", but wrote the `tool_use` to the subagent's own
    /// transcript. The parent's transcript ended on a finished turn, so the probe refused
    /// `prompt_changed`, and five seconds later the Mac and phone both said "Still working (no
    /// response needed)" over a dialog that had been waiting on a human for 90 minutes.
    ///
    /// A subagent holding an open call is a dialog this Mac can see but not yet name, so the
    /// refusal must be one `answerless` does not fire on.
    func testASubagentsOpenCallIsNotReportedAsNothingOpen() throws {
        let (service, store, _, id) = makeService(activity: .waiting)
        try writeTranscript(for: store, id, [bookkeepingLine()])
        try writeSubagent(for: store, id, agent: "a1", [sidechain(bashLine("toolu_SUB"))])
        let parent = [SourceLine(offset: 0, text: bookkeepingLine())]
        let subagent = [SourceLine(offset: 0, text: sidechain(bashLine("toolu_SUB")))]
        service.tail = { url, _ in
            (url.path.contains("/subagents/") ? subagent : parent, false)
        }
        guard case .failure(let pushed) = service.pushedOpenPrompt(inSession: id) else {
            return XCTFail("the subagent's call is not one the phone can be offered")
        }
        XCTAssertEqual(pushed.code, "subagent_prompt")
        guard case .failure(let polled)? = service.polledOpenPrompt(inSession: id) else {
            return XCTFail("the polled probe asks the same question")
        }
        XCTAssertEqual(polled.code, "subagent_prompt")
    }

    /// A subagent whose last call has its result is not blocked on anything, so the tab is
    /// back to the ordinary "nothing open" refusal.
    func testAFinishedSubagentLeavesTheRefusalAsNothingOpen() throws {
        let (service, store, _, id) = makeService(activity: .waiting)
        try writeTranscript(for: store, id, [bookkeepingLine()])
        try writeSubagent(for: store, id, agent: "a1",
                          [sidechain(bashLine("toolu_SUB")), sidechain(resultLine("toolu_SUB"))])
        let parent = [SourceLine(offset: 0, text: bookkeepingLine())]
        let subagent = [SourceLine(offset: 0, text: sidechain(bashLine("toolu_SUB"))),
                        SourceLine(offset: 1, text: sidechain(resultLine("toolu_SUB")))]
        service.tail = { url, _ in
            (url.path.contains("/subagents/") ? subagent : parent, false)
        }
        guard case .failure(let code) = service.pushedOpenPrompt(inSession: id) else {
            return XCTFail("nothing is open anywhere")
        }
        XCTAssertEqual(code.code, "prompt_changed")
    }

    /// A subagent killed mid-call by an earlier claude process (a crash, a network drop, a
    /// quit) leaves an unresolved `tool_use` in its file forever. Only files the tab's current
    /// process has written can hold the dialog on screen now.
    func testASubagentFileFromAnEarlierProcessIsIgnored() throws {
        let (service, store, _, id) = makeService(activity: .waiting)
        try writeTranscript(for: store, id, [bookkeepingLine()])
        try writeSubagent(for: store, id, agent: "a1", [sidechain(bashLine("toolu_DEAD"))])
        service.agentStartedAt = { _ in Date().addingTimeInterval(60) }
        let parent = [SourceLine(offset: 0, text: bookkeepingLine())]
        let subagent = [SourceLine(offset: 0, text: sidechain(bashLine("toolu_DEAD")))]
        service.tail = { url, _ in
            (url.path.contains("/subagents/") ? subagent : parent, false)
        }
        guard case .failure(let code) = service.pushedOpenPrompt(inSession: id) else {
            return XCTFail("nothing is open in this process")
        }
        XCTAssertEqual(code.code, "prompt_changed")
    }

    /// The subagent check rides the same per-file stamp rule as the parent's: a subagent file
    /// that has not changed is not re-read, and one that has is.
    func testASubagentFileIsRereadOnlyWhenItChanges() throws {
        let (service, store, _, id) = makeService(activity: .waiting)
        try writeTranscript(for: store, id, [bookkeepingLine()])
        let file = try writeSubagent(for: store, id, agent: "a1", [sidechain(bashLine("toolu_SUB"))])
        let subagentReads = ReadCount()
        let answered = ReadCount()  // 0 → open, 1 → answered
        let parent = [SourceLine(offset: 0, text: bookkeepingLine())]
        let open = [SourceLine(offset: 0, text: sidechain(bashLine("toolu_SUB")))]
        let done = open + [SourceLine(offset: 1, text: sidechain(resultLine("toolu_SUB")))]
        service.tail = { url, _ in
            guard url.path.contains("/subagents/") else { return (parent, false) }
            subagentReads.value += 1
            return (answered.value == 0 ? open : done, false)
        }
        for _ in 0..<3 {
            XCTAssertEqual(try? failureCode(service.pushedOpenPrompt(inSession: id)),
                           "subagent_prompt")
        }
        XCTAssertEqual(subagentReads.value, 1, "two of three asks were of an unchanged file")

        answered.value = 1
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((sidechain(resultLine("toolu_SUB")) + "\n").utf8))
        try handle.close()
        XCTAssertEqual(try? failureCode(service.pushedOpenPrompt(inSession: id)), "prompt_changed")
        XCTAssertEqual(subagentReads.value, 2)
    }

    private struct NotARefusal: Error {}

    // MARK: Attributed subagent dialogs (Task 5)

    func testAnAttributedSubagentCallIsTheOpenPrompt() throws {
        let (service, store, _, id) = makeService(activity: .waiting)
        try writeTranscript(for: store, id, [bookkeepingLine()])
        try writeSubagent(for: store, id, agent: "a28ad87b", [sidechain(bashLine("toolu_SUB"))])
        service.pendingDialog = { _ in PendingDialog(agentID: "a28ad87b", callID: "toolu_SUB") }
        let parent = [SourceLine(offset: 0, text: bookkeepingLine())]
        let sub = [SourceLine(offset: 0, text: sidechain(bashLine("toolu_SUB")))]
        service.tail = { url, _ in (url.path.contains("/subagents/") ? sub : parent, false) }
        XCTAssertEqual(try service.pushedOpenPrompt(inSession: id).get().callID, "toolu_SUB")
        XCTAssertEqual(service.openPromptAgent(inSession: id), "a28ad87b")
    }

    /// "Prep" (2026-11-15): a subagent's parallel calls each raised a dialog, and claude draws
    /// the OLDEST. The hook log names it, and the newer open call in the same file must not
    /// replace it, or an Allow for the newer call presses Return on the older one's dialog.
    func testAParallelBatchOffersTheNamedCallNotTheNewestOpenOne() throws {
        let (service, store, spy, id) = makeService(activity: .waiting)
        try writeTranscript(for: store, id, [bookkeepingLine()])
        let lines = [sidechain(bashLine("toolu_1")), sidechain(bashLine("toolu_2")),
                     sidechain(bashLine("toolu_3")), sidechain(resultLine("toolu_1"))]
        try writeSubagent(for: store, id, agent: "a28ad87b", lines)
        service.pendingDialog = { _ in PendingDialog(agentID: "a28ad87b", callID: "toolu_2") }
        let parent = [SourceLine(offset: 0, text: bookkeepingLine())]
        let sub = lines.enumerated().map { SourceLine(offset: $0.offset, text: $0.element) }
        service.tail = { url, _ in (url.path.contains("/subagents/") ? sub : parent, false) }
        XCTAssertEqual(try service.pushedOpenPrompt(inSession: id).get().callID, "toolu_2")

        spy.showOptions(["Yes", "No"], selected: 0)
        XCTAssertEqual(code(service.answer(session: id, agent: "a28ad87b", call: "toolu_3",
                                           answer: .allow, token: UUID())), "prompt_changed",
                       "the newest call is queued behind the dialog on screen")
        XCTAssertNil(code(service.answer(session: id, agent: "a28ad87b", call: "toolu_2",
                                         answer: .allow, token: UUID())))
    }

    /// Review Focus 3.
    func testWithoutAPendingDialogTheRefusalIsSubagentPrompt() throws {
        let (service, store, _, id) = makeService(activity: .waiting)
        try writeTranscript(for: store, id, [bookkeepingLine()])
        try writeSubagent(for: store, id, agent: "a28ad87b", [sidechain(bashLine("toolu_SUB"))])
        service.pendingDialog = { _ in nil }
        let parent = [SourceLine(offset: 0, text: bookkeepingLine())]
        let sub = [SourceLine(offset: 0, text: sidechain(bashLine("toolu_SUB")))]
        service.tail = { url, _ in (url.path.contains("/subagents/") ? sub : parent, false) }
        XCTAssertEqual(try? failureCode(service.pushedOpenPrompt(inSession: id)), "subagent_prompt")
    }

    /// Review Focus 4.
    func testAResolvedSubagentCallIsNoLongerOffered() throws {
        let (service, store, _, id) = makeService(activity: .waiting)
        try writeTranscript(for: store, id, [bookkeepingLine()])
        try writeSubagent(for: store, id, agent: "a28ad87b",
                          [sidechain(bashLine("toolu_SUB")), sidechain(resultLine("toolu_SUB"))])
        service.pendingDialog = { _ in PendingDialog(agentID: "a28ad87b", callID: "toolu_SUB") }
        let parent = [SourceLine(offset: 0, text: bookkeepingLine())]
        let sub = [SourceLine(offset: 0, text: sidechain(bashLine("toolu_SUB"))),
                   SourceLine(offset: 1, text: sidechain(resultLine("toolu_SUB")))]
        service.tail = { url, _ in (url.path.contains("/subagents/") ? sub : parent, false) }
        XCTAssertEqual(try? failureCode(service.pushedOpenPrompt(inSession: id)), "prompt_changed")
    }

    func testAnsweringASubagentsDialogDrivesTheTerminal() throws {
        let (service, store, spy, id) = makeService(activity: .waiting)
        try writeTranscript(for: store, id, [bookkeepingLine()])
        try writeSubagent(for: store, id, agent: "a28ad87b", [sidechain(bashLine("toolu_SUB"))])
        service.pendingDialog = { _ in PendingDialog(agentID: "a28ad87b", callID: "toolu_SUB") }
        let parent = [SourceLine(offset: 0, text: bookkeepingLine())]
        let sub = [SourceLine(offset: 0, text: sidechain(bashLine("toolu_SUB")))]
        service.tail = { url, _ in (url.path.contains("/subagents/") ? sub : parent, false) }
        spy.showOptions(["Yes", "No"], selected: 0)
        XCTAssertNil(code(service.answer(session: id, agent: "a28ad87b", call: "toolu_SUB",
                                         answer: .allow, token: UUID())))
        XCTAssertFalse(spy.events.isEmpty, "the dialog was driven")
    }

    // MARK: Attributions restored across a relaunch — "Skills" (2026-11-02)

    /// The hook log's attribution now survives a relaunch of the app, so it can name a call
    /// whose claude process has since died: the subagent's file still ends on that unresolved
    /// `tool_use`, forever. A file last written before the tab's current process started holds
    /// no dialog anyone can see, and Allow must not be offered for it.
    func testARestoredAttributionIntoAnEarlierProcesssFileIsNotOffered() throws {
        let (service, store, _, id) = makeService(activity: .waiting)
        try writeTranscript(for: store, id, [bookkeepingLine()])
        try writeSubagent(for: store, id, agent: "a28ad87b", [sidechain(bashLine("toolu_DEAD"))])
        service.pendingDialog = { _ in PendingDialog(agentID: "a28ad87b", callID: "toolu_DEAD") }
        service.agentStartedAt = { _ in Date().addingTimeInterval(60) }
        let parent = [SourceLine(offset: 0, text: bookkeepingLine())]
        let sub = [SourceLine(offset: 0, text: sidechain(bashLine("toolu_DEAD")))]
        service.tail = { url, _ in (url.path.contains("/subagents/") ? sub : parent, false) }
        XCTAssertEqual(try? failureCode(service.pushedOpenPrompt(inSession: id)), "prompt_changed")
        XCTAssertNil(service.openPromptAgent(inSession: id))
    }

    /// The live case the restore exists for: the process predates the dialog, which predates
    /// the relaunch. The restored attribution is the open prompt, exactly as a fresh one is.
    func testARestoredAttributionIntoTheLiveProcesssFileIsOffered() throws {
        let (service, store, spy, id) = makeService(activity: .waiting)
        try writeTranscript(for: store, id, [bookkeepingLine()])
        try writeSubagent(for: store, id, agent: "a4007ba5dd16f59f1", [sidechain(bashLine("toolu_Q"))])
        service.pendingDialog = { _ in PendingDialog(agentID: "a4007ba5dd16f59f1", callID: "toolu_Q") }
        service.agentStartedAt = { _ in Date().addingTimeInterval(-3_600) }
        let parent = [SourceLine(offset: 0, text: bookkeepingLine())]
        let sub = [SourceLine(offset: 0, text: sidechain(bashLine("toolu_Q")))]
        service.tail = { url, _ in (url.path.contains("/subagents/") ? sub : parent, false) }
        XCTAssertEqual(try service.pushedOpenPrompt(inSession: id).get().callID, "toolu_Q")
        XCTAssertEqual(try service.polledOpenPrompt(inSession: id)?.get().callID, "toolu_Q")
        XCTAssertEqual(service.openPromptAgent(inSession: id), "a4007ba5dd16f59f1")
        spy.showOptions(["Yes", "No"], selected: 0)
        XCTAssertNil(code(service.answer(session: id, agent: "a4007ba5dd16f59f1", call: "toolu_Q",
                                         answer: .allow, token: UUID())))
        XCTAssertFalse(spy.events.isEmpty, "the phone's tap drove the dialog")
    }

    /// The tap re-reads the file itself (no cache), and must refuse the dead call too.
    func testAnswerRefusesARestoredAttributionIntoAnEarlierProcesssFile() throws {
        let (service, store, spy, id) = makeService(activity: .waiting)
        try writeTranscript(for: store, id, [bookkeepingLine()])
        try writeSubagent(for: store, id, agent: "a28ad87b", [sidechain(bashLine("toolu_DEAD"))])
        service.pendingDialog = { _ in PendingDialog(agentID: "a28ad87b", callID: "toolu_DEAD") }
        service.agentStartedAt = { _ in Date().addingTimeInterval(60) }
        let parent = [SourceLine(offset: 0, text: bookkeepingLine())]
        let sub = [SourceLine(offset: 0, text: sidechain(bashLine("toolu_DEAD")))]
        service.tail = { url, _ in (url.path.contains("/subagents/") ? sub : parent, false) }
        spy.showOptions(["Yes", "No"], selected: 0)
        XCTAssertNotNil(code(service.answer(session: id, agent: "a28ad87b", call: "toolu_DEAD",
                                            answer: .allow, token: UUID())))
        XCTAssertTrue(spy.events.isEmpty, "nothing was typed for a dead dialog")
    }

    // MARK: A subagent's dialog outranks the parent's running tool — "The Plan" (2026-10-09)

    /// **The live failure.** A background subagent raised a Bash dialog while the main agent
    /// kept working. The tab read `waiting`, so the parent's own derivation offered whatever
    /// Bash the MAIN agent had in flight — a running tool, not a dialog — and an Allow tap on
    /// that card pressed Allow on the subagent's dialog, a different command from the one the
    /// phone showed. The hook log's attribution, confirmed against the subagent's file, names
    /// the dialog actually on screen and must win.
    private func subagentDialogBehindAMainAgentCall() throws
        -> (PromptService, SpyInjector, UUID) {
        let (service, store, spy, id) = makeService(activity: .waiting)
        try writeTranscript(for: store, id, [bashLine("toolu_MAIN")])
        try writeSubagent(for: store, id, agent: "a28ad87b", [sidechain(bashLine("toolu_SUB"))])
        service.pendingDialog = { _ in PendingDialog(agentID: "a28ad87b", callID: "toolu_SUB") }
        let parent = [SourceLine(offset: 0, text: bashLine("toolu_MAIN"))]
        let sub = [SourceLine(offset: 0, text: sidechain(bashLine("toolu_SUB")))]
        service.tail = { url, _ in (url.path.contains("/subagents/") ? sub : parent, false) }
        spy.showOptions(["Yes", "No"], selected: 0)
        return (service, spy, id)
    }

    func testAnAttributedSubagentDialogOutranksTheMainAgentsRunningCall() throws {
        let (service, _, id) = try subagentDialogBehindAMainAgentCall()
        XCTAssertEqual(try service.pushedOpenPrompt(inSession: id).get().callID, "toolu_SUB")
        XCTAssertEqual(service.openPromptAgent(inSession: id), "a28ad87b")
        XCTAssertEqual(try service.polledOpenPrompt(inSession: id)?.get().callID, "toolu_SUB")
    }

    // MARK: The registry tick does not re-read an unchanged subagent file

    /// Counts subagent-file reads through the real pager, so the file's actual bytes are what
    /// the service sees and only the number of times it asked is observed.
    private final class SubagentReads: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        var count: Int { lock.lock(); defer { lock.unlock() }; return n }
        func hit() { lock.lock(); n += 1; lock.unlock() }
    }

    private func countingSubagentReads(_ service: PromptService) -> SubagentReads {
        let reads = SubagentReads()
        service.tail = { url, limit in
            if url.path.contains("/subagents/") { reads.hit() }
            let page = TranscriptPager.page(url: url, anchor: .latest, limit: limit)
            return (page?.lines ?? [], page?.hasMore ?? false)
        }
        return reads
    }

    private func append(_ line: String, to file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((line + "\n").utf8))
    }

    /// The cost this exists for: every 2 Hz tick re-paged and re-parsed the subagent's tail
    /// while the hook log named its dialog. An unchanged file is one `stat` after the first.
    func testUnchangedSubagentFileIsNotRescannedAcrossPolls() throws {
        let (service, store, _, id) = makeService(activity: .waiting)
        try writeTranscript(for: store, id, [bookkeepingLine()])
        _ = try writeSubagent(for: store, id, agent: "a28ad87b", [sidechain(bashLine("toolu_SUB"))])
        service.pendingDialog = { _ in PendingDialog(agentID: "a28ad87b", callID: "toolu_SUB") }
        let reads = countingSubagentReads(service)
        for _ in 0..<5 {
            XCTAssertEqual(try service.polledOpenPrompt(inSession: id)?.get().callID, "toolu_SUB")
        }
        XCTAssertEqual(reads.count, 1, "five polls over one unchanged file read it once")
    }

    /// Correctness over the saving: an append moves the stamp, so the answer clears on the
    /// next poll and a newly raised dialog is found on the poll after it is written.
    func testAnAppendToTheSubagentFileIsPickedUpOnTheNextPoll() throws {
        let (service, store, _, id) = makeService(activity: .waiting)
        try writeTranscript(for: store, id, [bookkeepingLine()])
        let file = try writeSubagent(for: store, id, agent: "a28ad87b",
                                     [sidechain(bashLine("toolu_SUB"))])
        var dialog = PendingDialog(agentID: "a28ad87b", callID: "toolu_SUB")
        service.pendingDialog = { _ in dialog }
        // Reads are not counted here: once the prompt clears, the poll falls through to the
        // folder walk, which reads the same file off-main and would make a count racy.
        XCTAssertEqual(try service.polledOpenPrompt(inSession: id)?.get().callID, "toolu_SUB")

        try append(sidechain(resultLine("toolu_SUB")), to: file)
        let answered = service.polledOpenPrompt(inSession: id)
        if case .success? = answered { XCTFail("an answered subagent prompt must clear") }

        try append(sidechain(bashLine("toolu_NEW")), to: file)
        dialog = PendingDialog(agentID: "a28ad87b", callID: "toolu_NEW")
        XCTAssertEqual(try service.polledOpenPrompt(inSession: id)?.get().callID, "toolu_NEW")
    }

    /// A tap is the one place a stale answer is not acceptable: `answer` reads regardless.
    func testAnAnswerRereadsTheSubagentFileEvenWhenPollsCachedIt() throws {
        let (service, store, spy, id) = makeService(activity: .waiting)
        try writeTranscript(for: store, id, [bookkeepingLine()])
        _ = try writeSubagent(for: store, id, agent: "a28ad87b", [sidechain(bashLine("toolu_SUB"))])
        service.pendingDialog = { _ in PendingDialog(agentID: "a28ad87b", callID: "toolu_SUB") }
        let reads = countingSubagentReads(service)
        _ = service.polledOpenPrompt(inSession: id)
        spy.showOptions(["Yes", "No"], selected: 0)
        XCTAssertNil(code(service.answer(session: id, agent: "a28ad87b", call: "toolu_SUB",
                                         answer: .allow, token: UUID())))
        XCTAssertEqual(reads.count, 2)
    }

    /// The tap that happened: the main agent's call, no agent. Refused, nothing typed.
    func testAnAnswerForTheMainAgentsCallIsRefusedWhileASubagentDialogIsUp() throws {
        let (service, spy, id) = try subagentDialogBehindAMainAgentCall()
        XCTAssertEqual(code(service.answer(session: id, agent: nil, call: "toolu_MAIN",
                                           answer: .allow, token: UUID())), "prompt_changed")
        XCTAssertTrue(spy.events.isEmpty, "nothing typed")
        XCTAssertNil(code(service.answer(session: id, agent: "a28ad87b", call: "toolu_SUB",
                                         answer: .allow, token: UUID())))
        XCTAssertFalse(spy.events.isEmpty, "the subagent's own card still answers")
    }

    /// Review Focus 2: an open call that no PermissionRequest named is a running tool.
    func testAnAnswerForASubagentWithNoPendingDialogIsRefused() throws {
        let (service, store, spy, id) = makeService(activity: .waiting)
        try writeTranscript(for: store, id, [bookkeepingLine()])
        try writeSubagent(for: store, id, agent: "a28ad87b", [sidechain(bashLine("toolu_SUB"))])
        service.pendingDialog = { _ in PendingDialog(agentID: "a9999999", callID: "toolu_OTHER") }
        let sub = [SourceLine(offset: 0, text: sidechain(bashLine("toolu_SUB")))]
        service.tail = { _, _ in (sub, false) }
        spy.showOptions(["Yes", "No"], selected: 0)
        XCTAssertEqual(code(service.answer(session: id, agent: "a28ad87b", call: "toolu_SUB",
                                           answer: .allow, token: UUID())), "prompt_changed")
        XCTAssertTrue(spy.events.isEmpty)
    }

    /// The three halves of the check above, one at a time: each alone must refuse, so no one
    /// of them can be deleted with the suite still green. The file holds exactly the call
    /// being answered, open — the shape `testAnsweringASubagentsDialogDrivesTheTerminal` shows
    /// WOULD be typed — so the pending-dialog check is the only thing that can refuse.
    private func refusesSubagentAnswer(pending: PendingDialog?, agent: String, call: String,
                                       file: StaticString = #filePath, line: UInt = #line) throws {
        let (service, store, spy, id) = makeService(activity: .waiting)
        try writeTranscript(for: store, id, [bookkeepingLine()])
        try writeSubagent(for: store, id, agent: "a28ad87b", [sidechain(bashLine("toolu_SUB"))])
        service.pendingDialog = { _ in pending }
        let parent = [SourceLine(offset: 0, text: bookkeepingLine())]
        let sub = [SourceLine(offset: 0, text: sidechain(bashLine("toolu_SUB")))]
        service.tail = { url, _ in (url.path.contains("/subagents/") ? sub : parent, false) }
        spy.showOptions(["Yes", "No"], selected: 0)
        XCTAssertEqual(code(service.answer(session: id, agent: agent, call: call,
                                           answer: .allow, token: UUID())), "prompt_changed",
                       file: file, line: line)
        XCTAssertTrue(spy.events.isEmpty, "nothing typed", file: file, line: line)
    }

    func testAMatchingAgentWithADifferentCallIsRefused() throws {
        try refusesSubagentAnswer(pending: PendingDialog(agentID: "a28ad87b", callID: "toolu_TWO"),
                                  agent: "a28ad87b", call: "toolu_SUB")
    }

    func testAMatchingCallUnderADifferentAgentIsRefused() throws {
        try refusesSubagentAnswer(pending: PendingDialog(agentID: "a9999999", callID: "toolu_SUB"),
                                  agent: "a28ad87b", call: "toolu_SUB")
    }

    func testAnAgentAnswerWithNoPendingDialogAtAllIsRefused() throws {
        try refusesSubagentAnswer(pending: nil, agent: "a28ad87b", call: "toolu_SUB")
    }

    /// Review Focus 1.
    func testATraversalAgentIDIsRefusedBeforeAnyRead() {
        let (service, _, spy, id) = makeService(activity: .waiting)
        let reads = ReadCount()
        service.tail = { _, _ in reads.value += 1; return ([], false) }
        XCTAssertEqual(code(service.answer(session: id, agent: "../../etc", call: "toolu_X",
                                           answer: .allow, token: UUID())), "unknown_agent")
        XCTAssertEqual(reads.value, 0)
        XCTAssertTrue(spy.events.isEmpty)
    }

    private func failureCode(_ result: Result<OpenPrompt, TimelineErrorCode>) throws -> String {
        guard case .failure(let code) = result else { throw NotARefusal() }
        return code.code
    }
}

/// The store half of the scheduled probe: an answer that arrives *between* registry ticks
/// must reach the wire without waiting for one.
@MainActor
final class SessionStoreRecommitTests: XCTestCase {
    private final class StubProvider: SurfaceProvider {
        func makeSurface(_ config: Ghostty.SurfaceConfiguration) -> Ghostty.SurfaceView? { nil }
        func tick() {}
        var defaultFontSize: Float { 12 }
    }

    func testRecommittingPicksUpAProbeAnswerThatArrivedBetweenTicks() {
        let store = SessionStore(provider: StubProvider(), persistence: nil)
        let session = store.newSession(in: URL(fileURLWithPath: NSTemporaryDirectory()))
        var answer: Result<String, TimelineErrorCode>?
        store.openPromptProbe = { _ in answer }
        store.applyRegistryForTesting([session.id: SessionStatus(activity: .waiting)])
        XCTAssertNil(store.openPromptCalls[session.id], "nothing known on the tick itself")

        answer = .success("toolu_LATE")
        store.recommitStatuses()
        XCTAssertEqual(store.openPromptCalls[session.id], "toolu_LATE")
    }
}
