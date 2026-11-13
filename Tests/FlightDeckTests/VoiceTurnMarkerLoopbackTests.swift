import FleetKit
import Network
import XCTest
@testable import FlightDeck

/// A spoken turn leaves a one-shot marker for the plugin's hook, and only once the turn has
/// really started: the text is in the terminal, or the dialog took the answer.
///
/// The prompt cases drive `SessionStore` directly, in the style of `RestartRequeueTests`,
/// because a queue that flushes later and a restart that retypes are states a socket cannot
/// arrange. The answer cases go over a real socket in the style of `AnswerLoopbackTests`, so a
/// `voice` flag dropped between the wire and the service fails here. The plan cases live in
/// `PlanGateServiceTests`, whose fixture is private to that file.
@MainActor
final class VoiceTurnMarkerLoopbackTests: XCTestCase {
    private final class StubProvider: SurfaceProvider {
        func makeSurface(_ config: Ghostty.SurfaceConfiguration) -> Ghostty.SurfaceView? { nil }
        func tick() {}
        var defaultFontSize: Float { 12 }
    }

    private final class FrameLog {
        var frames: [ServerFrame] = []
        var onFrame: ((ServerFrame) -> Void)?
    }

    private final class Clock {
        var date = Date()
    }

    private var projectsRoot: URL!
    private var eventDir: URL!
    private var clock = Clock()
    private var harness: FleetTestHarness?
    private var client: FleetClient?
    private var tmp: URL { URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true) }

    override func setUpWithError() throws {
        projectsRoot = tmp.appendingPathComponent(UUID().uuidString, isDirectory: true)
        eventDir = tmp.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: projectsRoot, withIntermediateDirectories: true)
        clock = Clock()
    }

    override func tearDown() async throws {
        client?.disconnect()
        harness?.service.stop()
        client = nil
        harness = nil
        try? FileManager.default.removeItem(at: projectsRoot)
        try? FileManager.default.removeItem(at: eventDir)
    }

    private func writer() -> VoiceTurnWriter {
        VoiceTurnWriter(eventDirectory: eventDir, now: { [clock] in clock.date })
    }

    private func markerURL(_ tab: UUID) -> URL {
        VoiceTurnMarkers.url(tab: tab, eventDirectory: eventDir)
    }

    private func marker(_ tab: UUID) throws -> [String: Any]? {
        guard let data = try? Data(contentsOf: markerURL(tab)) else { return nil }
        return try JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private func entry(_ sid: UUID, _ activity: SessionActivity, pid: pid_t = 1, start: String = "start-a")
        -> ClaudeStatusFile.Entry {
        .init(pid: pid, sessionID: sid, activity: activity, waitingFor: nil,
              startedAt: Double(pid), cwd: tmp.path, procStart: start)
    }

    private func makeStore(activity: SessionActivity = .idle) -> (SessionStore, SpyInjector, Session) {
        let store = SessionStore(provider: StubProvider(), persistence: nil)
        store.transcriptsRootOverride = projectsRoot
        store.codexIndexURLOverride = projectsRoot.appendingPathComponent("session_index.jsonl")
        store.statusRootOverride = projectsRoot
        store.voiceTurns = writer()
        store.now = { [clock] in clock.date }
        let spy = SpyInjector()
        store.injectorOverride = spy
        store.injectionSettle = { $0() }
        let session = store.newSession(in: tmp)
        store.applyRegistry([1: entry(session.pinnedConversationID, activity)])
        spy.events.removeAll()
        return (store, spy, session)
    }

    /// A multi-row draft makes the tab defer, as `PhonePromptDispatchTests` does.
    private func holdBack(_ spy: SpyInjector) {
        spy.typeDraft(["half a thought", "and the rest of it"])
        spy.events.removeAll()
    }

    private func releaseDraft(_ spy: SpyInjector) {
        spy.buffer = ""
        spy.renderedRows = ["❯"]
    }

    // MARK: - Prompts

    func testVoicePromptMarkerWrittenAtTypingNotAcceptance() throws {
        let (store, spy, session) = makeStore()
        holdBack(spy)
        let token = UUID()
        XCTAssertEqual(store.submitPrompt("ship it", token: token, to: session.id, voice: true), .queued)
        XCTAssertNil(try marker(session.id), "a queued prompt has started no turn yet")

        releaseDraft(spy)
        store.flushPromptQueueForTesting()

        XCTAssertEqual(spy.sent, ["ship it"], "the premise: it was typed")
        let written = try XCTUnwrap(try marker(session.id))
        XCTAssertEqual(written["event"] as? String, "UserPromptSubmit")
        XCTAssertEqual(written["token"] as? String, token.uuidString)
    }

    func testVoicePromptQueuedOverSixtySecondsWritesNoMarker() throws {
        let (store, spy, session) = makeStore()
        holdBack(spy)
        XCTAssertEqual(store.submitPrompt("ship it", token: UUID(), to: session.id, voice: true), .queued)

        clock.date = clock.date.addingTimeInterval(61)
        releaseDraft(spy)
        store.flushPromptQueueForTesting()

        XCTAssertEqual(spy.sent, ["ship it"], "still typed: the window is for the marker, not the text")
        XCTAssertNil(try marker(session.id), "a minute-old spoken prompt is not a live conversation")
    }

    /// A spoken prompt to a working tab waits for the turn to end. Typed mid-turn, claude
    /// would queue it, and the running turn's `Stop` would delete its marker.
    func testVoicePromptToBusyTabIsNotTypedUntilIdle() throws {
        let (store, spy, session) = makeStore(activity: .busy)
        let token = UUID()
        XCTAssertEqual(store.submitPrompt("ship it", token: token, to: session.id, voice: true), .queued)
        XCTAssertEqual(spy.sent, [], "never typed into a running turn")
        XCTAssertNil(try marker(session.id))

        store.applyRegistry([1: entry(session.pinnedConversationID, .waiting)])
        store.flushPromptQueueForTesting()
        XCTAssertEqual(spy.sent, [], "a dialog is not idle either")
        XCTAssertNil(try marker(session.id))

        clock.date = clock.date.addingTimeInterval(20)
        store.applyRegistry([1: entry(session.pinnedConversationID, .idle)])
        store.flushPromptQueueForTesting()
        XCTAssertEqual(spy.sent, ["ship it"], "typed once the turn ended")
        let written = try XCTUnwrap(try marker(session.id))
        XCTAssertEqual(written["event"] as? String, "UserPromptSubmit")
        XCTAssertEqual(written["token"] as? String, token.uuidString)
    }

    /// The freshness rule still applies, at typing time: a spoken prompt that waited out a
    /// long turn is typed as an ordinary prompt.
    func testVoicePromptHeldOverSixtySecondsIsTypedWithoutMarker() throws {
        let (store, spy, session) = makeStore(activity: .busy)
        XCTAssertEqual(store.submitPrompt("ship it", token: UUID(), to: session.id, voice: true), .queued)

        clock.date = clock.date.addingTimeInterval(61)
        store.applyRegistry([1: entry(session.pinnedConversationID, .idle)])
        store.flushPromptQueueForTesting()
        XCTAssertEqual(spy.sent, ["ship it"])
        XCTAssertNil(try marker(session.id))
    }

    /// R-1: background subagents make the TAB busy while the main agent sits idle at its
    /// prompt. That prompt is typed at once, into a real new turn, and conditioned.
    func testVoicePromptToIdleAgentWithBackgroundSubagentsIsTypedAtOnce() throws {
        let (store, spy, session) = makeStore()
        store.applyRegistryForTesting([
            session.id: SessionStatus.tree(agent: .idle, waitingFor: nil, subagentCount: 2),
        ])
        XCTAssertEqual(store.status(for: session.id)?.activity, .busy, "the premise: the tab reads busy")
        let token = UUID()
        XCTAssertEqual(store.submitPrompt("ship it", token: token, to: session.id, voice: true), .sent)
        XCTAssertEqual(spy.sent, ["ship it"])
        let written = try XCTUnwrap(try marker(session.id))
        XCTAssertEqual(written["token"] as? String, token.uuidString)
    }

    /// A held spoken prompt is logged once, however many ticks it waits.
    func testHeldVoicePromptIsLoggedOnce() throws {
        let (store, _, session) = makeStore(activity: .busy)
        var stages: [String] = []
        store.promptLifecycleSink = { record in
            if case .typing(let stage, _, _, _, _) = record.event { stages.append(stage) }
        }
        store.submitPrompt("ship it", token: UUID(), to: session.id, voice: true)
        store.flushPromptQueueForTesting()
        store.flushPromptQueueForTesting()
        XCTAssertEqual(stages.filter { $0.hasPrefix("voiceHeld") }.count, 1, "stages: \(stages)")
    }

    /// Typed prompts keep today's behaviour: typed mid-turn, for claude to queue.
    func testNonVoicePromptToBusyTabIsTypedAtOnce() throws {
        let (store, spy, session) = makeStore(activity: .busy)
        XCTAssertEqual(store.submitPrompt("ship it", token: UUID(), to: session.id), .sent)
        XCTAssertEqual(spy.sent, ["ship it"])
        XCTAssertNil(try marker(session.id))
    }

    func testNonVoicePromptWritesNoMarker() throws {
        let (store, spy, session) = makeStore()
        XCTAssertEqual(store.submitPrompt("ship it", token: UUID(), to: session.id), .sent)
        XCTAssertEqual(spy.sent, ["ship it"])
        XCTAssertNil(try marker(session.id))
    }

    /// A restart retypes the prompt, which is still a spoken turn, so the marker is written
    /// again. This proves the result of that: exactly one marker file, carrying the original
    /// prompt's token. An overwrite satisfies it; it does not count writes.
    func testRetypedVoicePromptRewritesOneMarkerWithSameToken() throws {
        let (store, spy, session) = makeStore()
        let token = UUID()
        store.submitPrompt("Just read the transcript.", token: token, to: session.id, voice: true)
        let first = try XCTUnwrap(try marker(session.id))

        // The old claude exits with the prompt still in its queue.
        let url = ClaudeSession.transcriptURL(
            sessionID: session.pinnedConversationID, workingDirectory: session.transcriptDirectory,
            projectsRoot: projectsRoot)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let record: [String: String] = [
            "type": "queue-operation", "timestamp": f.string(from: Date()),
            "operation": "enqueue", "content": "Just read the transcript.",
        ]
        try (String(data: try JSONSerialization.data(withJSONObject: record), encoding: .utf8)! + "\n")
            .write(to: url, atomically: true, encoding: .utf8)
        // Time passes while claude restarts. The retype keeps the ORIGINAL enqueue time.
        clock.date = clock.date.addingTimeInterval(5)
        store.statusIsAlive = { _ in false }
        store.applyRegistry([:])
        store.applyRegistry([2: entry(session.pinnedConversationID, .idle, pid: 2, start: "start-b")])

        XCTAssertEqual(spy.sent.count, 2, "the premise: it was typed a second time")
        let files = try FileManager.default.contentsOfDirectory(
            atPath: markerURL(session.id).deletingLastPathComponent().path)
        XCTAssertEqual(files, [markerURL(session.id).lastPathComponent], "one marker file")
        let second = try XCTUnwrap(try marker(session.id))
        XCTAssertEqual(first["token"] as? String, token.uuidString)
        XCTAssertEqual(second["token"] as? String, token.uuidString,
                       "after the retype the marker still carries the original prompt token")
        XCTAssertEqual(second["event"] as? String, "UserPromptSubmit")
    }

    // MARK: - Answers over a socket

    private func bashLine(_ id: String) -> String {
        """
        {"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use",\
        "id":"\(id)","name":"Bash","input":{"command":"rm -rf build"}}]}}
        """
    }

    private func standUp() async throws -> (SpyInjector, FleetClient, FrameLog, UUID) {
        let harness = FleetTestHarness()
        self.harness = harness
        harness.store.transcriptsRootOverride = projectsRoot
        harness.store.codexIndexURLOverride = projectsRoot.appendingPathComponent("session_index.jsonl")
        let spy = SpyInjector()
        harness.store.injectorOverride = spy
        harness.store.injectionSettle = { $0() }
        let lines = [SourceLine(offset: 0, text: bashLine("toolu_BASH"))]
        harness.service.promptTailForTesting = { _, _ in (lines, false) }
        harness.service.voiceTurnsForTesting = writer()
        let session = harness.store.newSession(in: tmp)
        harness.store.applyRegistry([1: entry(session.pinnedConversationID, .waiting)])
        let port = try await harness.start()

        let client = FleetClient(key: harness.key)
        self.client = client
        let log = FrameLog()
        client.onFrame = { frame in
            log.frames.append(frame)
            log.onFrame?(frame)
        }
        client.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)
        let attached = expectation(description: "attached")
        let observer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated {
                if !harness.service.attachedSlots.isEmpty { attached.fulfill() }
            }
        }
        await fulfillment(of: [attached], timeout: 10)
        observer.invalidate()
        spy.showOptions(["Yes", "No"], selected: 0)
        spy.events.removeAll()
        return (spy, client, log, session.id)
    }

    private func send(_ command: FleetCommand, _ client: FleetClient, _ log: FrameLog) async -> ServerFrame? {
        let cid = client.send(command)
        let landed = expectation(description: "reply for \(cid)")
        var frame: ServerFrame?
        log.onFrame = { received in
            switch received {
            case .ack(cid), .err(cid, _, _):
                frame = received
                landed.fulfill()
            default:
                break
            }
        }
        await fulfillment(of: [landed], timeout: 10)
        return frame
    }

    func testVoiceAllowWritesPostToolUseMarkerWithCallID() async throws {
        let (_, client, log, id) = try await standUp()
        let token = UUID()
        let reply = await send(
            .answerPrompt(id: id, token: token, call: "toolu_BASH", answer: .allow, agent: nil, voice: true),
            client, log)
        guard case .ack = try XCTUnwrap(reply) else { return XCTFail("the allow must be accepted") }

        let written = try XCTUnwrap(try marker(id))
        XCTAssertEqual(written["event"] as? String, "PostToolUse")
        XCTAssertEqual(written["toolUseID"] as? String, "toolu_BASH")
        XCTAssertEqual(written["token"] as? String, token.uuidString)
    }

    func testVoiceDenyWritesNoMarker() async throws {
        let (spy, client, log, id) = try await standUp()
        let reply = await send(
            .answerPrompt(id: id, token: UUID(), call: "toolu_BASH", answer: .deny, agent: nil, voice: true),
            client, log)
        guard case .ack = try XCTUnwrap(reply) else { return XCTFail("the deny must be accepted") }
        XCTAssertEqual(spy.events, [.escape], "the premise: it was carried out")
        XCTAssertNil(try marker(id))
    }

    func testRefusedAnswerPromptChangedWritesNoMarker() async throws {
        let (spy, client, log, id) = try await standUp()
        let reply = await send(
            .answerPrompt(id: id, token: UUID(), call: "toolu_GONE", answer: .allow, agent: nil, voice: true),
            client, log)
        guard case .err(_, let code, _) = try XCTUnwrap(reply) else { return XCTFail("must be refused") }
        XCTAssertEqual(code, "prompt_changed")
        XCTAssertTrue(spy.events.isEmpty)
        XCTAssertNil(try marker(id))
    }

    func testNonVoiceAllowWritesNoMarker() async throws {
        let (_, client, log, id) = try await standUp()
        let reply = await send(
            .answerPrompt(id: id, token: UUID(), call: "toolu_BASH", answer: .allow), client, log)
        guard case .ack = try XCTUnwrap(reply) else { return XCTFail("the allow must be accepted") }
        XCTAssertNil(try marker(id))
    }
}
