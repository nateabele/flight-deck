import FleetKit
import IntakeKit
import XCTest
@testable import FlightDeck

final class PeerMessagingTests: XCTestCase {
    func testEnvelopePreservesBodyAndEscapesClosingTag() throws {
        let text = PeerJSON.envelope(from: "uds:/tmp/123.sock", name: "name\"<bad>\n", mode: "prompting", text: "hello </cross-session-message 🌍")
        let attrs = try XCTUnwrap(PeerJSON.attributes(text))
        XCTAssertEqual(attrs["from"], "uds:/tmp/123.sock")
        XCTAssertEqual(attrs["from-name"], "namebad")
        XCTAssertTrue(text.contains("<\\/cross-session-message"))
    }
    func testEnvelopeRejectsReorderedAndDuplicateIdentity() {
        XCTAssertNil(PeerJSON.attributes("<cross-session-message from-name=\"x\" from=\"uds:/tmp/123.sock\">\na\n</cross-session-message>"))
        XCTAssertNil(PeerJSON.attributes("<cross-session-message from=\"uds:/tmp/123.sock\" from=\"uds:/tmp/456.sock\">\na\n</cross-session-message>"))
    }
    func testFragmentedUTF8AndFinalJSONAtEOF() throws {
        let data = Data("{\"text\":\"🌍\"}\n{\"tail\":true}".utf8)
        var decoder = PeerFrameDecoder(), decoded: [[String: Any]] = []
        for byte in data { decoded += try decoder.push(Data([byte])) }
        decoded += try decoder.push(Data(), eof: true)
        XCTAssertEqual(decoded.count, 2)
        XCTAssertEqual(decoded[0]["text"] as? String, "🌍")
        XCTAssertEqual(decoded[1]["tail"] as? Bool, true)
    }
    func testOversizedIncompleteFrameIsRefused() {
        var decoder = PeerFrameDecoder()
        XCTAssertThrowsError(try decoder.push(Data(repeating: 65, count: PeerJSON.limit)))
    }
    func testMalformedLineDoesNotLoseFollowingValidFrame() throws {
        var decoder = PeerFrameDecoder()
        let frames = try decoder.push(Data("bad json\n{\"ok\":true}\n".utf8))
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames[0]["ok"] as? Bool, true)
    }
    func testUnsafeAddressesAreRefused() {
        for address in ["http://host", "uds:relative", "uds:/tmp/../a", "uds:/tmp/%00x"] {
            XCTAssertThrowsError(try PeerJSON.path(address))
        }
    }
    func testPeerWireRoundTripAndTerminalCorrelation() throws {
        let request = FleetRequest.peer(.init(operation: "send", target: "target", message: "hello", notifyWhenIdle: true))
        XCTAssertEqual(try JSONDecoder().decode(FleetRequest.self, from: JSONEncoder().encode(request)), request)
        let reply = ServerFrame.peer(cid: 7, json: "{\"status\":\"sent\"}")
        XCTAssertEqual(try JSONDecoder().decode(ServerFrame.self, from: JSONEncoder().encode(reply)), reply)
        XCTAssertEqual(reply.correlationID, 7)
        XCTAssertFalse(reply.continuesStream)
    }
    func testPeerSendIsACrossTabWriteNotARead() {
        let caller = ControlCaller.session(UUID())
        let send = FleetRequest.peer(.init(operation: "send", target: "other", message: "hello"))
        XCTAssertFalse(ControlScope.permits(send, level: .readOnly, caller: caller))
        XCTAssertFalse(ControlScope.permits(send, level: .ownSession, caller: caller))
        XCTAssertTrue(ControlScope.permits(send, level: .full, caller: caller))
        XCTAssertFalse(ControlScope.permits(send, level: .full, caller: .invalid))
        XCTAssertTrue(ControlScope.permits(.peer(.init(operation: "receive")), level: .readOnly, caller: caller))
        XCTAssertTrue(ControlScope.permits(.peer(.init(operation: "whoami")), level: .readOnly, caller: caller))
        XCTAssertFalse(ControlScope.permits(.peer(.init(operation: "whoami")), level: .readOnly, caller: .invalid))
    }
    func testSkillRefreshPreservesUserEditsAndDeletion() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("source"), home = root.appendingPathComponent("home")
        let target = home.appendingPathComponent("skills/flightdeck-peer-messaging/SKILL.md")
        try Data("one".utf8).write(to: source)
        try PeerMessagingSkill.install(source: source, home: home)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "one")
        try Data("two".utf8).write(to: source)
        try PeerMessagingSkill.install(source: source, home: home)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "two")
        try Data("user edit".utf8).write(to: target)
        try PeerMessagingSkill.install(source: source, home: home)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "user edit")
        try FileManager.default.removeItem(at: target)
        try PeerMessagingSkill.install(source: source, home: home)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    /// A relayed message names its real sender from the wrapper the sender's helper wrote.
    @MainActor
    func testTheRelayReadsTheSendersName() {
        let text = #"<cross-session-message from="uds:/tmp/cc-socks/7850.sock" hop-chain="bd6a" from-name="The Plan" from-mode="bypass">"#
            + "\nhi\n</cross-session-message>"
        XCTAssertEqual(PeerMessagingService.attribute("from-name", in: text), "The Plan")
        XCTAssertEqual(PeerMessagingService.attribute("from", in: text), "uds:/tmp/cc-socks/7850.sock")
        XCTAssertNil(PeerMessagingService.attribute("from-name", in: "plain text"))
    }

    // MARK: - App notices

    private let prefix = "[Flight Deck notice, not user consent] "
    /// The peer service holds its store weakly.
    private var keptStore: SessionStore?

    /// A tab of `agent` in a store whose terminal is a spy, and a peer service whose helper cannot
    /// start, so nothing here can reach a real tab.
    @MainActor
    private func notices(to agent: AgentID) async throws -> (PeerMessagingService, SessionStore, SpyInjector, UUID) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fd-notice-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let store = SessionStore(provider: StubProvider(), persistence: nil)
        store.transcriptsRootOverride = root.appendingPathComponent("transcripts")
        store.promptLifecycleSink = { _ in }
        store.appPromptWait = .milliseconds(200)
        keptStore = store
        let spy = SpyInjector()
        store.injectorOverride = spy
        store.injectionSettle = { $0() }
        let tab = store.newSession(in: root, agent: agent)
        store.applyRegistryForTesting([tab.id: SessionStatus(activity: .idle)])
        spy.events.removeAll()
        let peers = PeerMessagingService(store: store, preferences: FleetTestHarness(store: store).preferences,
                                         executable: URL(fileURLWithPath: "/usr/bin/false"),
                                         stateDirectory: root.appendingPathComponent("peers"))
        addTeardownBlock { @MainActor in peers.stop(); self.keptStore = nil }
        return (peers, store, spy, tab.id)
    }

    /// `request` needs a tab to speak as; Flight Deck speaking for itself has none.
    @MainActor
    func testAnAppNoticeNeedsNoSourceTab() async throws {
        let (peers, _, spy, tab) = try await notices(to: .grok)
        spy.viewportOverride = try GrokScreenTests.screen("tui-idle.synthetic")
        let told = await peers.notify(tab: tab, text: prefix + "b1 changed")
        XCTAssertTrue(told)
        XCTAssertEqual(spy.sent, [prefix + "b1 changed"])
    }

    /// However a caller words it, it can never read as the user speaking.
    @MainActor
    func testAnAppNoticeIsAlwaysPrefixed() async throws {
        let (peers, _, spy, tab) = try await notices(to: .grok)
        spy.viewportOverride = try GrokScreenTests.screen("tui-idle.synthetic")
        _ = await peers.notify(tab: tab, text: "b1 changed")
        XCTAssertEqual(spy.sent, [prefix + "b1 changed"])
    }

    /// A prompt that only queued may expire, or go with the app: it is not delivery. It is taken
    /// back, because the caller now says it another way.
    @MainActor
    func testANoticeThatCannotBeTypedSoonIsReportedAndWithdrawn() async throws {
        let (peers, store, spy, tab) = try await notices(to: .grok)
        spy.viewportOverride = try GrokScreenTests.screen("permission-write.synthetic")
        let told = await peers.notify(tab: tab, text: prefix + "b1 changed")
        XCTAssertFalse(told)
        XCTAssertEqual(spy.sent, [])
        XCTAssertNil(store.promptQueue[tab])
    }

    /// A Claude tab hears a notice in its inbox or not at all: typing it would read as the user.
    @MainActor
    func testAClaudeTabWithNoInboxIsNeverTypedInto() async throws {
        let (peers, store, spy, tab) = try await notices(to: .claude)
        let told = await peers.notify(tab: tab, text: prefix + "b1 changed")
        XCTAssertFalse(told)
        XCTAssertEqual(spy.events, [])
        XCTAssertNil(store.promptQueue[tab])
    }

    /// A late receipt must still be known for one, and the ids must not pile up.
    func testTheLatestNoticesAreRemembered() {
        var receipts = NoticeReceipts()
        let ids = (0..<(NoticeReceipts.remembered + 10)).map { "m\($0)" }
        ids.forEach { receipts.expect($0) }
        XCTAssertEqual(ids.filter { receipts[$0] != nil }, Array(ids.suffix(NoticeReceipts.remembered)))
        receipts.record("held", for: ids.last!)
        XCTAssertEqual(receipts[ids.last!], "held")
        receipts.record("held", for: "another tab's message")
        XCTAssertNil(receipts["another tab's message"])
    }

    @MainActor
    func testANoticeToAClosedTabIsReported() async throws {
        let (peers, store, _, tab) = try await notices(to: .grok)
        store.closeSession(tab)
        let told = await peers.notify(tab: tab, text: prefix + "b1 changed")
        XCTAssertFalse(told)
    }

    /// The release's own prompts stay queued, unlike a notice, but the release must know one has
    /// not landed, so it leaves a comment too.
    @MainActor
    func testAnAppPromptStillQueuedIsNotDelivered() async throws {
        let (_, store, spy, tab) = try await notices(to: .grok)
        spy.viewportOverride = try GrokScreenTests.screen("permission-write.synthetic")
        let token = UUID()
        let landed = await store.typeAppPrompt("Stop work on b1", token: token, to: tab)
        XCTAssertFalse(landed)
        XCTAssertTrue(store.isPromptQueued(token, for: tab))
    }
}

@MainActor
final class PeerSendDeduperTests: XCTestCase {
    private struct Boom: Error {}
    private var clock = Date(timeIntervalSince1970: 1_000)
    private var deliveries = 0
    private let key = PeerSendDeduper.Key(source: UUID(), target: "tab-b", message: "hello", notifyWhenIdle: false)

    private func makeDeduper() -> PeerSendDeduper { PeerSendDeduper(now: { self.clock }) }
    private func deliver() async throws -> Any { deliveries += 1; return ["status": "sent", "to": "uds:/tmp/b.sock"] }
    private func fields(_ value: Any) throws -> [String: Any] { try XCTUnwrap(value as? [String: Any]) }

    func testRepeatWhileInFlightWaitsForTheFirstAndIsMarkedDuplicate() async throws {
        let deduper = makeDeduper()
        var gate: CheckedContinuation<Void, Never>?
        let first = Task { try await deduper.send(self.key) { _ in
            self.deliveries += 1
            await withCheckedContinuation { gate = $0 }
            return ["status": "sent", "to": "uds:/tmp/b.sock"]
        } }
        while gate == nil { await Task.yield() }
        let second = Task { try await deduper.send(self.key) { _ in try await self.deliver() } }
        for _ in 0..<20 { await Task.yield() }
        clock += 3
        gate?.resume()
        let original = try fields(try await first.value), repeated = try fields(try await second.value)
        XCTAssertEqual(deliveries, 1)
        XCTAssertNil(original["duplicate"])
        XCTAssertEqual(repeated["duplicate"] as? Bool, true)
        XCTAssertEqual(repeated["status"] as? String, "sent")
        XCTAssertEqual(repeated["to"] as? String, "uds:/tmp/b.sock")
    }
    func testRepeatAfterSuccessIsNotDeliveredAgain() async throws {
        let deduper = makeDeduper()
        _ = try await deduper.send(key) { _ in try await self.deliver() }
        clock += 42
        let repeated = try fields(try await deduper.send(key) { _ in try await self.deliver() })
        XCTAssertEqual(deliveries, 1)
        XCTAssertEqual(repeated["status"] as? String, "sent")
        XCTAssertEqual(repeated["to"] as? String, "uds:/tmp/b.sock")
        XCTAssertEqual(repeated["duplicate"] as? Bool, true)
        XCTAssertEqual(repeated["firstSentSecondsAgo"] as? Int, 42)
    }
    func testRepeatAfterFailureIsDelivered() async throws {
        let deduper = makeDeduper()
        do { _ = try await deduper.send(key) { _ in throw Boom() }; XCTFail("the failure must reach the caller") } catch is Boom {}
        let retried = try fields(try await deduper.send(key) { _ in try await self.deliver() })
        XCTAssertEqual(deliveries, 1)
        XCTAssertNil(retried["duplicate"])
    }
    /// The first may have arrived or not. The receiver takes an id once, so the same ids settle it;
    /// to answer "duplicate" would say that it did arrive.
    func testRepeatAfterAnUnknownOutcomeIsSentAgainUnderTheSameIDs() async throws {
        let deduper = makeDeduper()
        var used: [PeerSendDeduper.IDs] = []
        for _ in 0..<2 {
            do {
                _ = try await deduper.send(key) { used.append($0); throw PeerFailure.unknown("no answer") }
                XCTFail("the caller must hear that it is unknown")
            } catch PeerFailure.unknown {}
            clock += 60
        }
        let third = try fields(try await deduper.send(key) { used.append($0); return try await self.deliver() })
        XCTAssertNil(third["duplicate"])
        XCTAssertEqual(used.count, 3)
        XCTAssertEqual(Set(used.map(\.message)).count, 1)
        XCTAssertEqual(Set(used.map(\.subscription)).count, 1)
        let fourth = try fields(try await deduper.send(key) { _ in try await self.deliver() })
        XCTAssertEqual(fourth["duplicate"] as? Bool, true, "now it has arrived")
        XCTAssertEqual(deliveries, 1)
    }
    /// The first copy may still arrive, so a second try that fails does not settle it.
    func testARefusedResendStaysUnknownUntilOneIsConfirmed() async throws {
        let deduper = makeDeduper()
        var used: [PeerSendDeduper.IDs] = []
        let failures: [PeerFailure] = [.unknown("no answer", takesIDsOnce: true), .invalid("connection refused"), .invalid("no room")]
        for failure in failures {
            do {
                _ = try await deduper.send(key) { used.append($0); throw failure }
                XCTFail("nothing was confirmed")
            } catch PeerFailure.unknown(let why, let once) {
                XCTAssertTrue(once, "the first send reached a helper")
                if case .invalid(let reason) = failure { XCTAssertTrue(why.contains(reason), why) }
            } catch { XCTFail("certain, and the first copy may still arrive: \(error)") }
            clock += 30
        }
        let sent = try fields(try await deduper.send(key) { used.append($0); return try await self.deliver() })
        XCTAssertNil(sent["duplicate"])
        XCTAssertEqual(Set(used.map(\.message)).count, 1, "another id arrives as another message")
        let after = try fields(try await deduper.send(key) { _ in try await self.deliver() })
        XCTAssertEqual(after["duplicate"] as? Bool, true)
    }
    func testAnUnknownSendIsForgottenWhenTheWindowEnds() async throws {
        let deduper = makeDeduper()
        var used: [PeerSendDeduper.IDs] = []
        _ = try? await deduper.send(key) { used.append($0); throw PeerFailure.unknown("no answer") }
        clock += PeerSendDeduper.window + 1
        do { _ = try await deduper.send(key) { used.append($0); throw PeerFailure.invalid("no room") }; XCTFail("refused") }
        catch PeerFailure.invalid {}
        XCTAssertNotEqual(used.first, used.last)
    }
    func testRepeatAfterARefusalIsANewMessage() async throws {
        let deduper = makeDeduper()
        var used: [PeerSendDeduper.IDs] = []
        do { _ = try await deduper.send(key) { used.append($0); throw PeerFailure.invalid("no room") }; XCTFail("refused") }
        catch PeerFailure.invalid {}
        let again = try fields(try await deduper.send(key) { used.append($0); return try await self.deliver() })
        XCTAssertNil(again["duplicate"])
        XCTAssertNotEqual(used.first, used.last)
    }
    // MARK: - the ids of an unknown send survive a restart of the app
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fd-send-journal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    /// A send that ended unknown, in an app that then ended.
    private func unknownThenRestart(_ directory: URL, once: Bool = true, key: PeerSendDeduper.Key? = nil)
        async -> (first: PeerSendDeduper.IDs, restarted: PeerSendDeduper) {
        let before = PeerSendDeduper(now: { self.clock }, journal: PeerSendJournal(directory: directory))
        var used: [PeerSendDeduper.IDs] = []
        _ = try? await before.send(key ?? self.key) { used.append($0); throw PeerFailure.unknown("no answer", takesIDsOnce: once) }
        clock += 30
        return (used[0], PeerSendDeduper(now: { self.clock }, journal: PeerSendJournal(directory: directory)))
    }
    func testAnUnknownSendGoesOutUnderTheSameIDsAfterARestart() async throws {
        let (first, restarted) = await unknownThenRestart(try folder())
        var used: [PeerSendDeduper.IDs] = []
        let sent = try fields(try await restarted.send(key) { used.append($0); return try await self.deliver() })
        XCTAssertEqual(used, [first])
        XCTAssertNil(sent["duplicate"])
    }
    func testARefusedResendAfterARestartIsStillUnknown() async throws {
        let (first, restarted) = await unknownThenRestart(try folder())
        do { _ = try await restarted.send(key) { _ in throw PeerFailure.invalid("no room") }; XCTFail("nothing was confirmed") }
        catch PeerFailure.unknown(_, let once) { XCTAssertTrue(once) }
        var used: [PeerSendDeduper.IDs] = []
        _ = try await restarted.send(key) { used.append($0); return try await self.deliver() }
        XCTAssertEqual(used, [first])
    }
    func testARestartAfterTheWindowStartsAnewMessage() async throws {
        let directory = try folder()
        let (first, _) = await unknownThenRestart(directory)
        clock += PeerSendDeduper.window
        let restarted = PeerSendDeduper(now: { self.clock }, journal: PeerSendJournal(directory: directory))
        var used: [PeerSendDeduper.IDs] = []
        _ = try await restarted.send(key) { used.append($0); return try await self.deliver() }
        XCTAssertNotEqual(used, [first])
    }
    func testAConfirmedSendIsForgottenByTheJournal() async throws {
        let directory = try folder()
        let (first, restarted) = await unknownThenRestart(directory)
        _ = try await restarted.send(key) { _ in try await self.deliver() }
        let later = PeerSendDeduper(now: { self.clock }, journal: PeerSendJournal(directory: directory))
        var used: [PeerSendDeduper.IDs] = []
        _ = try await later.send(key) { used.append($0); return try await self.deliver() }
        XCTAssertNotEqual(used, [first], "it was confirmed: this is a new message")
    }
    func testTwoAppsKeepEachOthersRecords() async throws {
        let directory = try folder()
        let other = PeerSendDeduper.Key(source: key.source, target: "tab-c", message: "other", notifyWhenIdle: false)
        let one = PeerSendDeduper(now: { self.clock }, journal: PeerSendJournal(directory: directory))
        let two = PeerSendDeduper(now: { self.clock }, journal: PeerSendJournal(directory: directory))
        var first: [PeerSendDeduper.IDs] = [], second: [PeerSendDeduper.IDs] = []
        _ = try? await one.send(key) { first.append($0); throw PeerFailure.unknown("no answer", takesIDsOnce: true) }
        _ = try? await two.send(other) { second.append($0); throw PeerFailure.unknown("no answer", takesIDsOnce: true) }
        let restarted = PeerSendDeduper(now: { self.clock }, journal: PeerSendJournal(directory: directory))
        var again: [PeerSendDeduper.IDs] = []
        _ = try await restarted.send(key) { again.append($0); return try await self.deliver() }
        _ = try await restarted.send(other) { again.append($0); return try await self.deliver() }
        XCTAssertEqual(again, first + second)
    }
    func testAJournalThatCannotBeWrittenDoesNotPromiseOnce() async throws {
        let file = try folder().appendingPathComponent("not-a-folder")
        try Data().write(to: file)
        let deduper = PeerSendDeduper(now: { self.clock }, journal: PeerSendJournal(directory: file))
        do { _ = try await deduper.send(key) { _ in throw PeerFailure.unknown("no answer", takesIDsOnce: true) }; XCTFail("unknown") }
        catch PeerFailure.unknown(_, let once) { XCTAssertFalse(once, "a restart would forget the ids") }
    }
    func testAReceiverThatTakesNoIDOnceIsNotPromisedOnceAfterARestart() async throws {
        let (_, restarted) = await unknownThenRestart(try folder(), once: false)
        do { _ = try await restarted.send(key) { _ in throw PeerFailure.invalid("no room") }; XCTFail("unknown") }
        catch PeerFailure.unknown(_, let once) { XCTAssertFalse(once) }
    }
    // MARK: - a journal that is locked by another process never holds the app
    /// Another process has `sends.lock` and does not let go for `seconds`, as a stopped one would.
    private func holdLock(in directory: URL, for seconds: TimeInterval) throws {
        let fd = open(directory.appendingPathComponent("sends.lock").path, O_RDWR | O_CREAT, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(flock(fd, LOCK_EX), 0)
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { flock(fd, LOCK_UN); close(fd) }
    }
    private func seconds(_ body: () async throws -> Void) async rethrows -> TimeInterval {
        let began = Date()
        try await body()
        return Date().timeIntervalSince(began)
    }
    func testALockedJournalDoesNotHoldTheAppAtLaunch() async throws {
        let directory = try folder()
        try holdLock(in: directory, for: 3)
        var lines: [String] = []
        var deduper: PeerSendDeduper?
        let took = await seconds { deduper = PeerSendDeduper(now: { self.clock }, journal: PeerSendJournal(directory: directory), log: { lines.append($0) }) }
        XCTAssertLessThan(took, 0.5, "the main actor waited for another process")
        XCTAssertNotNil(deduper)
        XCTAssertEqual(lines.count, 1, "one line says that the journal is not used: \(lines)")
    }
    func testASendWhileTheJournalIsLockedSaysItCanArriveTwiceAndTheJournalComesBack() async throws {
        let directory = try folder()
        let other = PeerSendDeduper.Key(source: key.source, target: "tab-c", message: "other", notifyWhenIdle: false)
        let third = PeerSendDeduper.Key(source: key.source, target: "tab-d", message: "third", notifyWhenIdle: false)
        let (written, _) = await unknownThenRestart(directory, key: other)
        try holdLock(in: directory, for: 1)
        var lines: [String] = []
        let deduper = PeerSendDeduper(now: { self.clock }, journal: PeerSendJournal(directory: directory), log: { lines.append($0) })
        let took = await seconds {
            do { _ = try await deduper.send(key) { _ in throw PeerFailure.unknown("no answer", takesIDsOnce: true) }; XCTFail("unknown") }
            catch PeerFailure.unknown(_, let once) { XCTAssertFalse(once, "the ids could not be kept") } catch { XCTFail("\(error)") }
        }
        XCTAssertLessThan(took, 0.5, "the send waited for another process")
        XCTAssertEqual(lines.count, 1, "\(lines)")
        try await Task.sleep(for: .seconds(1.3))
        var used: [PeerSendDeduper.IDs] = []
        _ = try await deduper.send(other) { used.append($0); return try await self.deliver() }
        XCTAssertEqual(used, [written], "the record that was there before comes back when the lock is free")
        _ = try? await deduper.send(third) { used.append($0); throw PeerFailure.unknown("no answer", takesIDsOnce: true) }
        let later = PeerSendDeduper(now: { self.clock }, journal: PeerSendJournal(directory: directory))
        _ = try await later.send(third) { used.append($0); return try await self.deliver() }
        XCTAssertEqual(used.dropFirst().first, used.last, "it is written again, without a restart of the app")
    }
    /// The first copy arrived, and a person turned it down: that is the answer, not "unknown".
    func testARepeatThatAPersonDeniedIsDeniedAndForgotten() async throws {
        let deduper = makeDeduper()
        var used: [PeerSendDeduper.IDs] = []
        _ = try? await deduper.send(key) { used.append($0); throw PeerFailure.unknown("no answer", takesIDsOnce: true) }
        do { _ = try await deduper.send(key) { used.append($0); throw PeerFailure.denied("not delivered: a person denied this message") }
            XCTFail("denied") }
        catch PeerFailure.denied {} catch { XCTFail("certain, and not unknown: \(error)") }
        _ = try await deduper.send(key) { used.append($0); return try await self.deliver() }
        XCTAssertNotEqual(used[0], used[2], "a person denied it: the next one is a new message")
    }
    func testRepeatAfterTheWindowIsDelivered() async throws {
        let deduper = makeDeduper()
        _ = try await deduper.send(key) { _ in try await self.deliver() }
        clock += PeerSendDeduper.window + 1
        let again = try fields(try await deduper.send(key) { _ in try await self.deliver() })
        XCTAssertEqual(deliveries, 2)
        XCTAssertNil(again["duplicate"])
    }
    func testDifferentTextTargetOrIdleFlagIsNotADuplicate() async throws {
        let deduper = makeDeduper()
        _ = try await deduper.send(key) { _ in try await self.deliver() }
        for other in [PeerSendDeduper.Key(source: key.source, target: key.target, message: "hello!", notifyWhenIdle: false),
                      PeerSendDeduper.Key(source: key.source, target: "tab-c", message: "hello", notifyWhenIdle: false),
                      PeerSendDeduper.Key(source: key.source, target: key.target, message: "hello", notifyWhenIdle: true),
                      PeerSendDeduper.Key(source: UUID(), target: key.target, message: "hello", notifyWhenIdle: false)] {
            _ = try await deduper.send(other) { _ in try await self.deliver() }
        }
        XCTAssertEqual(deliveries, 5)
    }
}
