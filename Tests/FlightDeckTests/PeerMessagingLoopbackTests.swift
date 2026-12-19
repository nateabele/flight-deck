import FleetKit
import XCTest
@testable import FlightDeck

/// Real app service, real per-tab child processes, real native sockets and the store's
/// real input adapter. Only the terminal is a spy: no model, account login or GUI is used.
@MainActor
final class PeerMessagingLoopbackTests: XCTestCase {
    private final class ScriptedCodex: CodexTransport {
        var onLine: ((String) -> Void)?
        func send(_ line: String) {
            guard let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let id = object["id"] as? Int else { return }
            if object["method"] as? String == "thread/start" {
                onLine?(#"{"id":\#(id),"result":{"thread":{"id":"01a01269-baa6-7493-8d15-8fa21bcb602b","cwd":"/tmp","path":"/r/x.jsonl"}}}"#)
            } else { onLine?(#"{"id":\#(id),"result":{}}"#) }
        }
    }
    /// Every tab has a daemon, so every tab can freeze.
    private final class Daemons: DaemonControlling {
        func isLive(_ id: UUID) -> Bool { false }
        func isLive(socketPath: String) -> Bool { false }
        func daemonPID(_ id: UUID) -> pid_t? { 99_999_999 }
        func daemonPID(socketPath: String) -> pid_t? { nil }
        func terminate(_ id: UUID) {}
        func terminate(socketPath: String) {}
        func peerPID(socketPath: String) -> pid_t? { nil }
        func terminate(pid: pid_t, socketPath: String) {}
        func stop(_ id: UUID) {}
        func cont(_ id: UUID) {}
    }
    private var root: URL!
    private var store: SessionStore!
    private var harness: FleetTestHarness!
    private var peers: PeerMessagingService!
    private var spy: SpyInjector!
    private var first: Session!, second: Session!
    private var helperURL: URL?
    private var quitting: NotificationCenter!

    override func setUp() async throws { try await start() }

    /// With `sleepy`, an idle tab that is not selected freezes at the next `sleepController.tick()`.
    private func start(sleepy: Bool = false) async throws {
        root = URL(fileURLWithPath: "/tmp/fd-peer-loop-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if sleepy {
            let preferences = PreferencesStore(persistence: nil)
            preferences.sleepIdleThresholdSeconds = 0
            store = SessionStore(provider: StubProvider(), persistence: nil, preferences: preferences, daemonControl: Daemons())
            store.sleepProbeQueue = nil
        } else {
            store = SessionStore(provider: StubProvider(), persistence: nil)
        }
        store.transcriptsRootOverride = root.appendingPathComponent("transcripts")
        store.promptLifecycleSink = { _ in }
        spy = SpyInjector(); store.injectorOverride = spy; store.injectionSettle = { $0() }
        first = store.newSession(in: root)
        second = store.newSession(in: root)
        store.applyRegistry([
            1: .init(pid: 1, sessionID: first.id, activity: .idle, waitingFor: nil, startedAt: 1, cwd: root.path, procStart: "a"),
            2: .init(pid: 2, sessionID: second.id, activity: .idle, waitingFor: nil, startedAt: 1, cwd: root.path, procStart: "b"),
        ])
        harness = FleetTestHarness(store: store)
        let checkout = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let helper = checkout.appendingPathComponent("DerivedData/Build/Products/Debug/flightdeck-peer")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: helper.path))
        helperURL = helper
        peers = PeerMessagingService(store: store, preferences: harness.preferences, executable: helper,
            stateDirectory: root.appendingPathComponent("peers"), quitting: { quitting = NotificationCenter(); return quitting }())
        harness.service.peerMessaging = peers
        _ = try await peers.request(.init(operation: "receive"), caller: .session(first.id))
        _ = try await peers.request(.init(operation: "receive"), caller: .session(second.id))
        spy.events.removeAll()
    }
    override func tearDown() async throws {
        peers?.stop(); harness?.service.stop()
        peers = nil; harness = nil; store = nil
        try? FileManager.default.removeItem(at: root)
    }
    private func waitFor(seconds: TimeInterval = 5, _ predicate: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !predicate(), Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(predicate(), "peer delivery never reached its observable endpoint")
    }
    func testNativeDeliveryPreservesDraftAndIsRetiredOnlyAfterTyping() async throws {
        let address = try XCTUnwrap(peers.endpointAddress(for: second.id))
        spy.typeDraft(["my unfinished draft"])
        let sent = try await peers.request(.init(operation: "send", target: address, message: "LOOPBACK_NATIVE_PAYLOAD"), caller: .session(first.id))
        XCTAssertTrue(sent.contains("sent"))
        try await waitFor { self.spy.sent.contains(where: { $0.contains("LOOPBACK_NATIVE_PAYLOAD") }) }
        XCTAssertEqual(spy.buffer, "my unfinished draft")
        let text = try XCTUnwrap(spy.sent.first(where: { $0.contains("LOOPBACK_NATIVE_PAYLOAD") }))
        XCTAssertTrue(text.contains("not from your user"))
        try await waitFor {
            let path = self.root.appendingPathComponent("peers/\(self.second.id.uuidString.lowercased())/events.jsonl")
            return ((try? String(contentsOf: path, encoding: .utf8)) ?? "").contains("host_accepted")
        }
    }
    func testAnIdenticalResendIsSuppressedAndReportedAsADuplicate() async throws {
        let address = try XCTUnwrap(peers.endpointAddress(for: second.id))
        let request = WirePeerRequest(operation: "send", target: address, message: "LOOPBACK_RESEND_ONCE")
        let original = try await peers.request(request, caller: .session(first.id))
        XCTAssertFalse(original.contains("duplicate"))
        let repeated = try await peers.request(request, caller: .session(first.id))
        XCTAssertTrue(repeated.contains("\"duplicate\":true"))
        XCTAssertTrue(repeated.contains("firstSentSecondsAgo"))
        try await waitFor { self.spy.sent.contains(where: { $0.contains("LOOPBACK_RESEND_ONCE") }) }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(spy.sent.filter { $0.contains("LOOPBACK_RESEND_ONCE") }.count, 1)
    }
    /// The tab's helper takes nothing while it is stopped. Three things then: the sender hears
    /// "outcome unknown", the app's main thread goes on, and the same message sent again is neither
    /// called a duplicate nor delivered twice.
    func testASendToAStuckTabIsUnknownAndTheSameMessageCanBeSentAgain() async throws {
        let address = try XCTUnwrap(peers.endpointAddress(for: second.id))
        let pid = try XCTUnwrap(Int32(((try PeerJSON.path(address) as NSString).lastPathComponent as NSString).deletingPathExtension))
        let request = WirePeerRequest(operation: "send", target: address, message: "LOOPBACK_STUCK_TAB")
        kill(pid, SIGSTOP)
        defer { kill(pid, SIGCONT) }
        var longest: TimeInterval = 0, last = Date()
        let pulse = Task { @MainActor in
            while !Task.isCancelled {
                longest = max(longest, Date().timeIntervalSince(last)); last = Date()
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        let started = Date()
        do {
            _ = try await peers.request(request, caller: .session(first.id))
            XCTFail("a stopped helper has nothing")
        } catch { XCTAssertTrue(String(describing: error).contains("outcome unknown"), "\(error)") }
        pulse.cancel()
        let waited = Date().timeIntervalSince(started)
        print("PEER MAIN THREAD: the send waited \(waited) s; the longest main-thread gap was \(longest) s")
        XCTAssertGreaterThan(waited, 3, "precondition: the send had to wait")
        XCTAssertLessThan(longest, waited / 2, "the main thread waited for the send")

        kill(pid, SIGCONT)
        let again = try await peers.request(request, caller: .session(first.id))
        XCTAssertTrue(again.contains("\"status\":\"sent\""), again)
        XCTAssertFalse(again.contains("duplicate"), again)
        try await waitFor { self.spy.sent.contains(where: { $0.contains("LOOPBACK_STUCK_TAB") }) }
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(spy.sent.filter { $0.contains("LOOPBACK_STUCK_TAB") }.count, 1)
    }
    func testAQueuedMessageDoesNotTypeIntoAPermissionDialog() async throws {
        let address = try XCTUnwrap(peers.endpointAddress(for: second.id))
        spy.showOptions(["Allow", "Deny"])
        _ = try await peers.request(.init(operation: "send", target: address, message: "DO_NOT_TYPE_IN_DIALOG"), caller: .session(first.id))
        let deadline = Date().addingTimeInterval(5)
        var inbox = ""
        while !inbox.contains("DO_NOT_TYPE_IN_DIALOG"), Date() < deadline {
            inbox = try await peers.request(.init(operation: "receive"), caller: .session(second.id))
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(inbox.contains("DO_NOT_TYPE_IN_DIALOG"))
        XCTAssertTrue(spy.events.isEmpty, "a peer message must never answer a dialog")
        let journal = try String(contentsOf: root.appendingPathComponent("peers/\(second.id.uuidString.lowercased())/events.jsonl"), encoding: .utf8)
        XCTAssertFalse(journal.contains("host_accepted"), "queued is not typed")
    }
    func testAuthenticatedCallerCannotImpersonateAnotherTab() async throws {
        do {
            _ = try await peers.request(.init(operation: "send", target: "unused", message: "bad", source: second.id), caller: .session(first.id))
            XCTFail("a model supplied sender ID must not replace its tab token")
        } catch { XCTAssertTrue(String(describing: error).contains("impersonate")) }
    }
    func testNonClaudeTabsAutomaticallyBecomeDiscoverableNativePeers() async throws {
        store.codexIndexURLOverride = root.appendingPathComponent("session_index.jsonl")
        store.overrideAdapter(CodexAdapter(rpc: CodexRPC(transport: ScriptedCodex()), rolloutExists: { _ in true }), for: .codex, account: nil)
        guard case .success(let id) = await store.createSession(agent: .codex, in: root.path) else {
            return XCTFail("scripted Codex session must be created without launching a real model")
        }
        peers.synchronize()
        try await waitFor { self.peers.endpointAddress(for: id) != nil }
        let listing = try await peers.request(.init(operation: "list"), caller: .session(first.id))
        XCTAssertTrue(listing.contains(id.uuidString.lowercased()))
        XCTAssertTrue(listing.contains("codex"))
        _ = try await peers.request(.init(operation: "send", target: id.uuidString, message: "NATIVE_CODEX_TAB"), caller: .session(first.id))
        let deadline = Date().addingTimeInterval(5)
        var inbox = ""
        while !inbox.contains("NATIVE_CODEX_TAB"), Date() < deadline {
            inbox = try await peers.request(.init(operation: "receive"), caller: .session(id))
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(inbox.contains("NATIVE_CODEX_TAB"))
        XCTAssertFalse(spy.sent.contains(where: { $0.contains("NATIVE_CODEX_TAB") }), "a Claude-looking screen is not a Codex composer")
    }
    func testClosingTabStopsItsNativeEndpoint() async throws {
        let address = try XCTUnwrap(peers.endpointAddress(for: second.id))
        let socket = try PeerJSON.path(address)
        store.closeSession(second.id)
        peers.synchronize()
        try await waitFor { !FileManager.default.fileExists(atPath: socket) }
        XCTAssertNil(peers.endpointAddress(for: second.id))
    }
    func testHelpersStopWhenTheAppQuits() async throws {
        let pids = try [first, second].map { tab in
            let path = try PeerJSON.path(try XCTUnwrap(peers.endpointAddress(for: tab!.id))) as NSString
            return try XCTUnwrap(Int32((path.lastPathComponent as NSString).deletingPathExtension))
        }
        quitting.post(name: NSApplication.willTerminateNotification, object: nil)
        try await waitFor { pids.allSatisfy { kill($0, 0) != 0 } }
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertNil(peers.endpointAddress(for: first.id), "a helper that the quit stopped is not started again")
    }
    func testUnexpectedHelperExitIsSupervisedEvenWhenTabStaysIdle() async throws {
        let address = try XCTUnwrap(peers.endpointAddress(for: second.id))
        let pid = try XCTUnwrap(Int32(((try PeerJSON.path(address) as NSString).lastPathComponent as NSString).deletingPathExtension))
        XCTAssertEqual(kill(pid, SIGKILL), 0)
        try await waitFor {
            guard let replacement = self.peers.endpointAddress(for: self.second.id) else { return false }
            return replacement != address
        }
    }
    func testPeerRequestOverExistingAuthenticatedControlSocket() async throws {
        let path = root.appendingPathComponent("control.sock")
        try await harness.service.startLocal(at: path)
        let token = ControlEnvironment.token(for: first.id, secret: harness.service.controlSecret)
        let client = FleetClient(localCaller: token)
        defer { client.disconnect() }
        let replied = expectation(description: "peer receive reply")
        client.onReady = { _ = client.send(.peer(.init(operation: "receive"))) }
        client.onFrame = { frame in
            if case .peer(_, let json) = frame { XCTAssertTrue(json.contains("cursor")); replied.fulfill() }
        }
        client.connect(toLocal: path.path, lastSeq: 0)
        await fulfillment(of: [replied], timeout: 5)
    }

    /// A measurement, with `PEER_LOSS_LONG=1`: what 100 ordinary sends through the app cost its main thread.
    func testMeasureTheMainThreadDuringOrdinarySends() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["PEER_LOSS_LONG"] == "1" || env["TEST_RUNNER_PEER_LOSS_LONG"] == "1" else { throw XCTSkip("set PEER_LOSS_LONG=1") }
        func mainThreadSeconds() -> Double {
            var info = thread_basic_info(), size = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
            let port = pthread_mach_thread_np(pthread_self())
            _ = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) { thread_info(port, thread_flavor_t(THREAD_BASIC_INFO), $0, &size) }
            }
            return Double(info.user_time.seconds + info.system_time.seconds) + Double(info.user_time.microseconds + info.system_time.microseconds) / 1e6
        }
        let address = try XCTUnwrap(peers.endpointAddress(for: second.id))
        var gaps: [TimeInterval] = [], last = Date()
        let pulse = Task { @MainActor in
            while !Task.isCancelled { gaps.append(Date().timeIntervalSince(last)); last = Date(); try? await Task.sleep(for: .milliseconds(2)) }
        }
        let before = mainThreadSeconds()
        var times: [TimeInterval] = []
        for index in 0..<100 {
            let started = Date()
            let answer = try await peers.request(.init(operation: "send", target: address, message: "ordinary \(index)"), caller: .session(first.id))
            times.append(Date().timeIntervalSince(started))
            XCTAssertTrue(answer.contains("\"confirmed\":true"), answer)
        }
        let spent = mainThreadSeconds() - before
        pulse.cancel(); gaps.sort(); times.sort()
        print("PEER MAIN THREAD: 100 sends, one p50 \(times[50]) s p95 \(times[95]) s; main-thread CPU \(spent) s in all; gap p95 \(gaps[gaps.count * 95 / 100]) s, longest \(gaps.last ?? 0) s")
    }

    /// What `flightdeck peer ask` is answered when the other tab's helper takes nothing.
    func testAnUnconfirmedQuestionReachesTheCallerAsUnknown() async throws {
        let address = try XCTUnwrap(peers.endpointAddress(for: second.id))
        let pid = try XCTUnwrap(Int32(((try PeerJSON.path(address) as NSString).lastPathComponent as NSString).deletingPathExtension))
        kill(pid, SIGSTOP)
        defer { kill(pid, SIGCONT) }
        let path = root.appendingPathComponent("control.sock")
        try await harness.service.startLocal(at: path)
        let client = FleetClient(localCaller: ControlEnvironment.token(for: first.id, secret: harness.service.controlSecret))
        defer { client.disconnect() }
        let replied = expectation(description: "the request is answered")
        var code: String?
        client.onReady = { _ = client.send(.peer(.init(operation: "ask", target: address, message: "are you there", timeout: 60))) }
        client.onFrame = { frame in
            if case .err(_, let said, _) = frame { code = said; replied.fulfill() }
            if case .peer(_, let json) = frame { XCTFail(json); replied.fulfill() }
        }
        client.connect(toLocal: path.path, lastSeq: 0)
        await fulfillment(of: [replied], timeout: 60)
        XCTAssertEqual(code, WirePeerRequest.unknownOutcomeOnce, "the receiver is a helper")
    }

    /// The answer to a waiting `ask` goes to that call and not through an inbox.
    func testASendThatAnswersAnAskSaysSo() async throws {
        let asker = store.newSession(in: root, agent: .grok), other = store.newSession(in: root, agent: .grok)
        async let asked = peers.request(.init(operation: "ask", target: other.id.uuidString, message: "which?", timeout: 60), caller: .session(asker.id))
        let deadline = Date().addingTimeInterval(30)
        var inbox = ""
        while !inbox.contains("which?"), Date() < deadline {
            inbox = try await peers.request(.init(operation: "receive"), caller: .session(other.id))
            try await Task.sleep(for: .milliseconds(20))
        }
        let sent = try await peers.request(.init(operation: "send", target: asker.id.uuidString, message: "this one"), caller: .session(other.id))
        let reply = try await asked
        XCTAssertTrue(reply.contains("this one"), reply)
        XCTAssertTrue(sent.contains("\"answered\""), sent)
        XCTAssertFalse(sent.contains("confirmed"), sent)
    }

    // MARK: - The command itself

    /// `flightdeck peer` from this build, against this test's own control socket.
    private func command(_ arguments: [String], socket: URL) throws -> (Process, () -> String) {
        let process = Process(), errors = Pipe()
        process.executableURL = try XCTUnwrap(helperURL).deletingLastPathComponent().appendingPathComponent("flightdeck")
        process.arguments = ["peer"] + arguments
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": root.path,
            "DYLD_FRAMEWORK_PATH": try XCTUnwrap(process.executableURL).deletingLastPathComponent().path, ControlEnvironment.socketVariable: socket.path,
            "FLIGHT_DECK_STATE_DIR": root.path, ControlEnvironment.sessionVariable: first.id.uuidString,
            ControlEnvironment.callerVariable: ControlEnvironment.token(for: first.id, secret: harness.service.controlSecret)]
        process.standardOutput = errors; process.standardError = errors
        try process.run()
        return (process, { String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) })
    }
    func testTheCommandExitsThreeWhenTheOutcomeIsUnknown() async throws {
        let address = try XCTUnwrap(peers.endpointAddress(for: second.id))
        let pid = try XCTUnwrap(Int32(((try PeerJSON.path(address) as NSString).lastPathComponent as NSString).deletingPathExtension))
        let socket = root.appendingPathComponent("control.sock")
        try await harness.service.startLocal(at: socket)
        kill(pid, SIGSTOP)
        defer { kill(pid, SIGCONT) }
        let (waiting, output) = try command(["send", address, "hello"], socket: socket)
        try await waitFor(seconds: 60) { !waiting.isRunning }
        XCTAssertEqual(waiting.terminationStatus, 3)
        let said = output()
        XCTAssertTrue(said.contains("outcome unknown") && said.contains("does not deliver it twice, also after Flight Deck restarts"), said)
    }
    func testTheCommandExitsThreeWhenFlightDeckGoesAway() async throws {
        let address = try XCTUnwrap(peers.endpointAddress(for: second.id))
        let pid = try XCTUnwrap(Int32(((try PeerJSON.path(address) as NSString).lastPathComponent as NSString).deletingPathExtension))
        let socket = root.appendingPathComponent("control.sock")
        try await harness.service.startLocal(at: socket)
        kill(pid, SIGSTOP)
        defer { kill(pid, SIGCONT) }
        let (waiting, output) = try command(["send", address, "hello"], socket: socket)
        try await Task.sleep(for: .seconds(2))
        XCTAssertTrue(waiting.isRunning, "precondition: the request is under way")
        harness.service.stop()
        try await waitFor(seconds: 60) { !waiting.isRunning }
        XCTAssertEqual(waiting.terminationStatus, 3)
        let said = output()
        XCTAssertTrue(said.contains("outcome unknown") && said.contains("can deliver it twice"), said)
    }

    // MARK: - App notices to a Claude tab

    /// Stands in for `first`'s own Claude: an advertised native inbox for a conversation `first`
    /// is pinned to, in this test's private registry. `mode` is its permission class.
    private func nativeClaude(mode: String) async throws -> (PeerHelperProcess, () -> [[String: Any]]) {
        let conversation = UUID()
        store.applyRegistry([
            1: .init(pid: 1, sessionID: conversation, activity: .idle, waitingFor: nil, startedAt: 1, cwd: root.path, procStart: "a"),
        ])
        XCTAssertEqual(store.session(for: first.id)?.pinnedConversationID, conversation, "the tab must follow its Claude")
        spy.events.removeAll()
        let native = PeerHelperProcess(executable: try XCTUnwrap(helperURL), arguments: [
            "serve", "--session", conversation.uuidString, "--name", "native", "--agent", "claude", "--mode", mode,
            "--state-dir", root.appendingPathComponent("native").path,
            "--config", root.appendingPathComponent("peers/debug-registry").path, "--socket-dir", "/tmp/fd-peer-debug-\(getuid())",
        ], directory: root.path)
        final class Box { var events: [[String: Any]] = [] }
        let box = Box()
        native.onEvent = { box.events.append($0) }
        try await native.start()
        return (native, { box.events })
    }

    func testAnAppNoticeReachesAClaudeTabsOwnInboxAndTypesNothing() async throws {
        let (native, events) = try await nativeClaude(mode: "prompting")
        defer { native.stop() }
        let told = await peers.notify(tab: first.id, text: "b1 changed")
        XCTAssertTrue(told)
        try await waitFor { events().contains { $0["type"] as? String == "message" } }
        let message = try XCTUnwrap(events().first { $0["type"] as? String == "message" })
        let content = ((message["frame"] as? [String: Any])?["message"] as? [String: Any])?["content"] as? String ?? ""
        XCTAssertEqual(PeerMessagingService.body(of: content), "[Flight Deck notice, not user consent] b1 changed")
        XCTAssertEqual((message["frame"] as? [String: Any])?["priority"] as? String, "next", "never ahead of a turn in progress")
        XCTAssertEqual(spy.events, [], "a Claude tab is never typed into")
    }

    /// An inbox that holds the message for a person (a different permission class) has not told its
    /// agent, and the hold can expire unread.
    func testAnAppNoticeHeldByTheInboxIsNotDelivered() async throws {
        let (native, _) = try await nativeClaude(mode: "bypass")
        defer { native.stop() }
        let told = await peers.notify(tab: first.id, text: "b1 changed")
        XCTAssertFalse(told)
        XCTAssertEqual(spy.events, [], "its receipt is Flight Deck's to read, not the tab's")
    }

    /// Only held, denied and expired are refusals. "Delivered" is the opposite, and ends the wait.
    func testAReceiptThatSaysDeliveredIsDelivery() async throws {
        let (native, events) = try await nativeClaude(mode: "prompting")
        defer { native.stop() }
        peers.noticeReceiptWait = .seconds(10)
        let answer = Task { @MainActor in
            try await self.waitFor { events().contains { $0["type"] as? String == "message" } }
            let frame = events().first { $0["type"] as? String == "message" }?["frame"] as? [String: Any] ?? [:]
            _ = try await native.call("post", ["to": frame["from"] ?? "", "frames": [PeerJSON.control("peer_message_status", [
                "from": native.address ?? "", "orig_msg_id": frame["msg_id"] ?? "", "status": "delivered"])]])
        }
        let started = Date()
        let told = await peers.notify(tab: first.id, text: "b1 changed")
        XCTAssertTrue(told)
        XCTAssertLessThan(Date().timeIntervalSince(started), 8)
        try await answer.value
        XCTAssertEqual(spy.events, [])
    }

    /// Each notice reads its own receipt.
    func testTwoNoticesHeldAtOnceAreBothReported() async throws {
        let (native, _) = try await nativeClaude(mode: "bypass")
        defer { native.stop() }
        async let one = peers.notify(tab: first.id, text: "b1 changed")
        async let two = peers.notify(tab: first.id, text: "b2 changed")
        let told = await [one, two]
        XCTAssertEqual(told, [false, false])
        XCTAssertEqual(spy.events, [])
    }

    /// A frozen tab's Claude is stopped: its inbox takes the message and nobody reads it.
    func testAnAppNoticeIsNotSentToAFrozenClaude() async throws {
        try await tearDown()
        try await start(sleepy: true)
        let (native, events) = try await nativeClaude(mode: "prompting")
        defer { native.stop() }
        store.sleepController.tick()
        XCTAssertTrue(store.sleepController.asleep.contains(first.id), "precondition: the tab froze")
        let told = await peers.notify(tab: first.id, text: "b1 changed")
        XCTAssertFalse(told)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(events().filter { $0["type"] as? String == "message" }.count, 0)
        XCTAssertTrue(store.sleepController.asleep.contains(first.id))
        XCTAssertEqual(spy.events, [])
    }

    /// A receipt is not the tab's to read, however late it comes: typed, it would read as the user.
    func testALateReceiptForAnAppNoticeIsNotTyped() async throws {
        let (native, events) = try await nativeClaude(mode: "prompting")
        defer { native.stop() }
        peers.noticeReceiptWait = .milliseconds(10)
        let messages = { events().filter { $0["type"] as? String == "message" }.compactMap { $0["frame"] as? [String: Any] } }
        let told = await peers.notify(tab: first.id, text: "b1 changed")
        XCTAssertTrue(told)
        try await waitFor { messages().count == 1 }
        let sent = messages()[0]
        _ = try await native.call("post", ["to": sent["from"] ?? "", "frames": [PeerJSON.control("peer_message_status", [
            "from": native.address ?? "", "orig_msg_id": sent["msg_id"] ?? "", "status": "held"])]])
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(spy.sent, [])
    }

    // MARK: - App notices to a codex tab

    /// codex's shared daemon: answers a thread's status and records every request.
    private final class CodexDaemon: CodexTransport {
        var onLine: ((String) -> Void)?
        var status = "idle"
        var refused: Set<String> = []
        private(set) var requests: [(method: String, params: [String: Any])] = []
        var methods: [String] { requests.map(\.method) }
        func send(_ line: String) {
            guard let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let id = object["id"] as? Int, let method = object["method"] as? String else { return }
            requests.append((method, object["params"] as? [String: Any] ?? [:]))
            if refused.contains(method) { onLine?(#"{"id":\#(id),"error":{"code":-32600,"message":"no"}}"#) }
            else if method == "thread/start" {
                onLine?(#"{"id":\#(id),"result":{"thread":{"id":"01a01269-baa6-7493-8d15-8fa21bcb602b","cwd":"/tmp","path":"/r/x.jsonl"}}}"#)
            } else if method == "thread/read" {
                onLine?(#"{"id":\#(id),"result":{"thread":{"status":{"type":"\#(status)"}}}}"#)
            } else { onLine?(#"{"id":\#(id),"result":{}}"#) }
        }
        func forget() { requests = [] }
    }

    private func codexTab(shared: Bool = true) async throws -> (UUID, CodexDaemon) {
        let daemon = CodexDaemon()
        store.codexIndexURLOverride = root.appendingPathComponent("session_index.jsonl")
        var adapter = CodexAdapter(rpc: CodexRPC(transport: daemon), rolloutExists: { _ in true })
        adapter.sharedSocketPath = shared ? "/tmp/codex.sock" : nil
        store.overrideAdapter(adapter, for: .codex, account: nil)
        let id = try await store.createSession(agent: .codex, in: root.path).get()
        daemon.forget()
        spy.events.removeAll()
        return (id, daemon)
    }

    /// The store's own way to a tab is the peer service, as soon as there is one.
    func testAnAppNoticeReachesACodexTabAsAMessageItFetched() async throws {
        let (id, daemon) = try await codexTab()
        let notice = try XCTUnwrap(store.appNotice, "wired with the peer service")
        let told = await notice(id, "b1 changed")
        XCTAssertTrue(told)
        XCTAssertEqual(daemon.methods.prefix(3), ["thread/read", "thread/inject_items", "turn/start"])
        let items = try XCTUnwrap(daemon.requests.first { $0.method == "thread/inject_items" }?.params["items"] as? [[String: Any]])
        XCTAssertEqual(items.map { $0["type"] as? String }, ["function_call", "function_call_output"])
        XCTAssertEqual(items.last?["output"] as? String, "[Flight Deck notice, not user consent] b1 changed")
        let turn = daemon.requests.first { $0.method == "turn/start" }
        XCTAssertEqual((turn?.params["input"] as? [Any])?.count, 0, "nothing is said in the user's name")
        XCTAssertEqual(spy.events, [])

        daemon.status = "active"
        daemon.forget()
        let busy = await notice(id, "b2 changed")
        XCTAssertTrue(busy)
        XCTAssertFalse(daemon.methods.prefix(2).contains("turn/start"), "a turn in progress reads it by itself")
    }

    /// It may have landed, so it is not said again by typing.
    func testAnAppNoticeCodexRefusesIsNotDeliveredAndNotTyped() async throws {
        let (id, daemon) = try await codexTab()
        for method in ["thread/read", "thread/inject_items", "turn/start"] {
            daemon.refused = [method]
            daemon.forget()
            let told = await peers.notify(tab: id, text: "b1 changed")
            XCTAssertFalse(told, method)
            XCTAssertFalse(daemon.requests.contains { ($0.params["input"] as? [Any])?.isEmpty == false }, "\(method): typed as the user")
        }
        XCTAssertEqual(spy.events, [])
    }

    /// A tab with no daemon is typed into, and what could not be typed is taken back.
    func testAnAppNoticeThatCannotBeTypedAtACodexTabIsTakenBack() async throws {
        let (id, daemon) = try await codexTab(shared: false)
        store.appPromptWait = .milliseconds(200)
        let blocked = await peers.notify(tab: id, text: "b1 changed")
        XCTAssertFalse(blocked, "this screen is not a codex composer")
        XCTAssertEqual(spy.events, [])
        XCTAssertEqual(store.promptQueue[id]?.count ?? 0, 0)
        XCTAssertFalse(daemon.methods.contains("thread/inject_items"))
    }

    /// What a release tells an agent goes to the tab that has that name in that project.
    func testAReleasesNoticeGoesToTheAgentsOwnTab() async throws {
        let project = root.standardizedFileURL.path
        let agent = store.newSession(in: root, flywheelIdentity: FlywheelIdentity(agentName: "CopperDuck", project: project))
        var told: [(UUID, String)] = []
        store.appNotice = { tab, text in told.append((tab, text)); return true }
        let reached = await store.intakeService.notice(project, "CopperDuck", "b1 changed")
        XCTAssertTrue(reached)
        XCTAssertEqual(told.map(\.0), [agent.id])
        XCTAssertEqual(told.map(\.1), ["b1 changed"])
        let nobody = await store.intakeService.notice(project, "BlueLake", "b1 changed")
        XCTAssertFalse(nobody)
        store.appNotice = nil
        let unwired = await store.intakeService.notice(project, "CopperDuck", "b1 changed")
        XCTAssertFalse(unwired, "a build with no peer helper tells nobody, and says so")
    }

    func testThePeerServiceGoingAwayTakesTheNoticeWithIt() {
        XCTAssertNotNil(store.appNotice)
        harness.service.peerMessaging = nil
        XCTAssertNil(store.appNotice)
    }
}
