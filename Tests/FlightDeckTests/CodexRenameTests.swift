import XCTest
@testable import FlightDeck

/// Sidebar → codex. The direction `SessionStore.rename`'s `.codex` arm exists to serve, and
/// the one nothing covered: every `thread/name/set` assertion in this suite belongs to
/// `prepare`, so a rename that never reached codex would have left all of them green.
///
/// **That direction has two halves, and this file now covers both.** The wire call renames
/// the thread's metadata; it cannot reach the attached `codex resume` TUI, which owns the
/// screen and goes on drawing the old name. So the arm also types the rename at codex's own
/// composer, through the funnel claude's rename already used — and the tests below assert
/// against the real captured screens, never a modal anybody authored.
///
/// It matters that this is silent when it breaks. Neither half alerts: the wire call is a
/// `Task` whose failure only reaches `SessionStore.renameLogger.error` — deliberately
/// fire-and-forget, because a refused rename must not block the user's edit or pop an alert —
/// and the typed half likewise only logs when codex refuses the modal. So the sole evidence a
/// rename never landed is codex's name diverging from the sidebar's, which the next
/// `CodexNameWatcher` tick then papers over by pushing codex's stale name back UP into the
/// sidebar. Up-propagation working is exactly what makes down-propagation failing hard to see.
@MainActor
final class CodexRenameTests: XCTestCase {
    private var retained: [AnyObject] = []
    private var projectsRoot = URL(fileURLWithPath: NSTemporaryDirectory())

    override func setUp() {
        super.setUp()
        projectsRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("codex-rename-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: projectsRoot, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: projectsRoot)
        retained.removeAll()
        super.tearDown()
    }

    func testRenamingACodexTabSendsThreadNameSetWithTheSanitizedTitle() async throws {
        let (store, transport) = try await makeCodexTab()
        let tab = try XCTUnwrap(store.repos.flatMap(\.sessions).first)

        XCTAssertTrue(store.rename(tab.id, to: "renamed from the sidebar"))
        try await settle(transport, untilMethodCountExceeds: 4)

        XCTAssertEqual(transport.methods.last, "thread/name/set",
                       "the sidebar's rename must reach codex, not stop at the local title")
        XCTAssertEqual(transport.lastRenameName, "renamed from the sidebar")
        XCTAssertEqual(transport.lastRenameThreadID, transport.threadID.lowercased(),
                       "renaming must target the thread codex named, not the tab's own id")
    }

    /// The local title changes either way — that is the method's stated promise — so a test
    /// that only checked the title would pass against a completely unwired `.codex` arm.
    func testTheLocalTitleAloneIsNotEvidenceTheAgentWasTold() async throws {
        let (store, transport) = try await makeCodexTab()
        let tab = try XCTUnwrap(store.repos.flatMap(\.sessions).first)

        XCTAssertTrue(store.rename(tab.id, to: "sidebar only"))
        try await settle(transport, untilMethodCountExceeds: 4)

        XCTAssertEqual(store.repos.flatMap(\.sessions).first?.title, "sidebar only")
        XCTAssertTrue(transport.methods.contains("thread/name/set"),
                      "title updated locally but codex never told — the exact silent divergence "
                      + "this arm exists to prevent")
    }

    /// `rename` returns true and sends nothing when the name is unchanged: re-sending is not
    /// merely wasted work, it interrupts a running agent to tell it what it already knows.
    func testRenamingToTheSameNameTellsCodexNothing() async throws {
        let (store, transport) = try await makeCodexTab()
        let tab = try XCTUnwrap(store.repos.flatMap(\.sessions).first)
        let creationCalls = transport.methods.count

        XCTAssertTrue(store.rename(tab.id, to: tab.title),
                      "an unchanged name is accepted, not rejected")
        try await yieldAWhile()

        XCTAssertEqual(transport.methods.count, creationCalls,
                       "no name/set for a name codex already has")
    }

    // MARK: - Typing the rename at the pty

    /// **The headline: a sidebar rename reaches the TUI, not just the wire.** Both stages of
    /// codex's modal are typed in one exact sequence — `/rename`⏎ to open it, the
    /// field-clearing kill, then the name⏎ to commit — and the `thread/name/set` belt still
    /// goes out alongside. This is the assertion the whole bug reduces to: before this, the
    /// tab kept drawing the old name and `CodexNameWatcher` pushed it back up a tick later.
    func testRenamingACodexTabTypesBothStagesOfTheModal() async throws {
        let spy = SpyInjector()
        let tab = try await makeCodexTab(injector: spy)
        spy.script(try renameScreens())

        XCTAssertTrue(tab.store.rename(tab.id, to: "renamed at the pty"))

        XCTAssertEqual(spy.events,
                       [.killLine, .text("/rename"), .ret,
                        .killLine, .text("renamed at the pty"), .ret],
                       "the rename must reach the attached TUI, not stop at the wire")
        XCTAssertNil(tab.store.pendingRenamesForTesting[tab.id],
                     "committed, so the entry is retired rather than retried")

        try await settle(tab.transport, untilMethodCountExceeds: 4)
        XCTAssertEqual(tab.transport.methods.last, "thread/name/set",
                       "typing is the braces; the wire call is still the belt")
    }

    /// **An ABORT is not a deferral, and the difference is what stops an unretirable queue.**
    /// `/rename`⏎ was really typed and no modal came up, so our model of codex is wrong.
    /// Retrying that on every registry tick is the "queued `/rename` for a pty nothing would
    /// ever retire it from" hazard `SessionStore.rename`'s doc warns about. Retiring is safe
    /// only because `thread/name/set` went out unconditionally — the cost is a stale label.
    func testARenameThatOpensNoModalEscapesAndRetiresRatherThanRetrying() async throws {
        let spy = SpyInjector()
        let tab = try await makeCodexTab(injector: spy)
        spy.script([try viewport("tui-idle.captured")])   // never repaints into the modal

        XCTAssertTrue(tab.store.rename(tab.id, to: "never typed"))

        XCTAssertEqual(spy.events, [.killLine, .text("/rename"), .ret, .escape])
        XCTAssertFalse(spy.sent.contains("never typed"),
                       "no modal means the name must never reach the pty — it would be "
                       + "submitted to the model as a real prompt")
        XCTAssertNil(tab.store.pendingRenamesForTesting[tab.id],
                     "an abort retires the entry; only a deferral keeps it")
    }

    /// **Inverted on purpose, mirroring
    /// `SessionRenameTests.testARenameSentWhileBusyIsInjectedRatherThanDeferred`.**
    /// `injectionGate` no longer reads activity — it asks `hasComposerBox`, same as `inject`
    /// does for a prompt, and codex's own composer reads identically mid-turn and idle (see
    /// `CodexTextChannel`'s header: "byte-identical idle and mid-turn"). So a rename sent while
    /// busy types now rather than waiting for an idle tick a back-to-back turn might never reach.
    func testARenameSentWhileTheCodexTabIsBusyIsInjectedRatherThanDeferred() async throws {
        let spy = SpyInjector()
        let tab = try await makeCodexTab(injector: spy)
        spy.script(try renameScreens())
        tab.store.applyRegistryForTesting([tab.id: SessionStatus(activity: .busy)])
        spy.events.removeAll()

        XCTAssertTrue(tab.store.rename(tab.id, to: "busy"))

        XCTAssertEqual(spy.events,
                       [.killLine, .text("/rename"), .ret,
                        .killLine, .text("busy"), .ret],
                       "a composer on screen is typed into regardless of activity")
        XCTAssertNil(tab.store.pendingRenamesForTesting[tab.id],
                     "committed, so the entry is retired rather than retried")

        // Drained, as the three wire tests above drain: the `.codex` arm's `thread/name/set`
        // is a fire-and-forget `Task`, and one left in flight resumes on the main actor during
        // some LATER test — after `tearDown` has deleted this one's `projectsRoot`.
        try await settle(tab.transport, untilMethodCountExceeds: 4)
    }

    /// **Rewritten, not merely inverted, mirroring
    /// `SessionRenameTests.testARenameIntoADialogIsDeferredForWantOfAComposerBox`.** The
    /// refusal used to come from the status file's `.waiting`; now nothing reads activity at
    /// all, so what has to refuse is the SCREEN. `approval-command.captured` is a real approval
    /// dialog whose last `›`-prefixed line is an option row, not codex's composer —
    /// `hasFooter` finds no ` · ` beneath it, so `composer(_:)` reads nil and `hasComposerBox`
    /// refuses. The `.waiting` status is set anyway, for realism, but it is the viewport that
    /// does the work.
    func testARenameIntoACodexDialogIsDeferredForWantOfAComposerBox() async throws {
        let spy = SpyInjector()
        let tab = try await makeCodexTab(injector: spy)
        spy.script([try viewport("approval-command.captured")])
        tab.store.applyRegistryForTesting([tab.id: SessionStatus(activity: .waiting)])
        spy.events.removeAll()

        XCTAssertTrue(tab.store.rename(tab.id, to: "waiting"))

        XCTAssertTrue(spy.events.isEmpty, "not one keystroke, not even the kill")
        XCTAssertEqual(tab.store.pendingRenamesForTesting[tab.id], "waiting")

        try await settle(tab.transport, untilMethodCountExceeds: 4)   // see the test above
    }

    /// Deferral is a delay, not a loss: the registry scan is the retry tick. Ported from
    /// `SessionRenameTests.testDeferredRenameInjectsOnceTheBarClears`.
    ///
    /// `applyRegistry([:])` rather than a fabricated row — for a codex tab the rows are
    /// irrelevant (see the fixture), and what is being exercised is the scan's `defer`, which
    /// flushes pending renames whether or not any status moved.
    func testADeferredCodexRenameDrainsOnTheNextRegistryScan() async throws {
        let spy = SpyInjector()
        let tab = try await makeCodexTab(injector: spy)
        spy.viewportIsReadable = false            // no readable composer: defer before typing

        XCTAssertTrue(tab.store.rename(tab.id, to: "later"))
        XCTAssertTrue(spy.events.isEmpty)
        XCTAssertEqual(tab.store.pendingRenamesForTesting[tab.id], "later")

        spy.viewportIsReadable = true
        spy.script(try renameScreens())
        tab.store.applyRegistry([:])

        XCTAssertEqual(spy.events,
                       [.killLine, .text("/rename"), .ret,
                        .killLine, .text("later"), .ret])
        XCTAssertNil(tab.store.pendingRenamesForTesting[tab.id])

        try await settle(tab.transport, untilMethodCountExceeds: 4)   // see the busy test
    }

    /// One pending rename per tab, replaced rather than queued — while BOTH are still merely
    /// queued. Ported from `SessionRenameTests.testASecondRenameReplacesThePendingOne`.
    ///
    /// Named for the queue and not for the mid-flight case on purpose: the composer is
    /// unreadable for both renames here, so each defers inside `CodexTextChannel.submitRename`
    /// at `guard let bar = composer(injector)` having typed nothing. Nothing is ever in
    /// flight, so `stillWanted` is never called and the identity guard in `flushPendingRename`
    /// is never reached. The test below that one covers that.
    func testASecondCodexRenameReplacesThePendingEntry() async throws {
        let spy = SpyInjector()
        let tab = try await makeCodexTab(injector: spy)
        spy.viewportIsReadable = false

        XCTAssertTrue(tab.store.rename(tab.id, to: "first"))
        XCTAssertTrue(tab.store.rename(tab.id, to: "second"))

        spy.viewportIsReadable = true
        spy.script(try renameScreens())
        tab.store.applyRegistry([:])

        XCTAssertEqual(spy.sent, ["/rename", "second"],
                       "the superseded name is never typed, and never typed in turn")
        XCTAssertEqual(tab.store.title(of: tab.id), "second")

        // 5, not 4: two renames means two `thread/name/set` Tasks, and waiting for only the
        // first would leave the second in flight — the very leak this drain is here to close.
        try await settle(tab.transport, untilMethodCountExceeds: 5)
    }

    /// **A rename superseded MID-FLIGHT must not take its replacement down with it.**
    ///
    /// The test above cannot see this: there, both renames defer before typing. Here the first
    /// one really starts — the kill goes out and the `injecting` mark is held — so the second
    /// is refused by the shared gate and sits in `pendingRenames`. When the first attempt's
    /// settle finally runs, `stillWanted()` reads false and `submitRename` unwinds with
    /// `onFinished(false)`, which is the ONLY path that reaches the identity guard in
    /// `flushPendingRename`. Without that guard the store clears `pendingRenames[id]`
    /// unconditionally and wipes "second": it is never typed and never retried, the sidebar
    /// shows it, the TUI shows the old name forever, and the sole trace is a log line claiming
    /// a modal failed to appear — which is not what happened.
    ///
    /// Driven by pumping the settle in steps rather than the fixture's synchronous `{ $0() }`,
    /// because a settle that runs inline leaves no window in which a second rename can arrive.
    func testARenameSupersededMidFlightKeepsItsReplacement() async throws {
        let spy = SpyInjector()
        let tab = try await makeCodexTab(injector: spy)
        // Hold the continuations instead of running them, so the first drive is genuinely
        // suspended mid-flight when the second rename lands.
        var pending: [() -> Void] = []
        tab.store.injectionSettle = { pending.append($0) }
        spy.script(try renameScreens())

        XCTAssertTrue(tab.store.rename(tab.id, to: "first"))    // kill sent, mark held
        XCTAssertTrue(tab.store.rename(tab.id, to: "second"))   // refused by the gate, queued
        XCTAssertEqual(spy.events, [.killLine],
                       "the superseded attempt stops at the kill")

        while !pending.isEmpty { pending.removeFirst()() }       // the first attempt cancels

        XCTAssertEqual(tab.store.pendingRenamesForTesting[tab.id], "second",
                       "the replacement survives the cancellation it caused")
        XCTAssertFalse(spy.sent.contains("first"),
                       "a cancelled rename types its name nowhere")

        // And it is not merely retained — the retry tick really types it.
        tab.store.injectionSettle = { $0() }
        tab.store.applyRegistry([:])
        XCTAssertEqual(spy.sent, ["/rename", "second"])
        XCTAssertNil(tab.store.pendingRenamesForTesting[tab.id],
                     "committed, so the entry is retired")

        try await settle(tab.transport, untilMethodCountExceeds: 5)
    }

    /// **The `injecting` mark is RELEASED when the drive finishes, and nothing else in this
    /// file can see that.** Every other test here drives one rename per tab, so all of them
    /// would still pass with the mark left permanently set — and a leaked mark wedges every
    /// future injection into that tab, silently, for the life of the process. `injectRename`
    /// holds the mark across both stages of the modal and clears it in `onFinished`, which is
    /// a strictly longer window than `inject`'s, so it is the one worth pinning.
    ///
    /// Asked by renaming a SECOND time and requiring that drive to land, rather than by
    /// reading the mark: `injectionGate` refuses on `injecting.contains(id)` before anything is
    /// typed, so a second transcript arriving at all is proof the mark was let go. The shape
    /// `SessionStoreAbortTests.testATabAlreadyInjectingIsRefused` establishes is the same
    /// question from the other side — it holds the mark and asserts the refusal.
    func testACompletedRenameReleasesTheTabForTheNextInjection() async throws {
        let spy = SpyInjector()
        let tab = try await makeCodexTab(injector: spy)
        spy.script(try renameScreens())

        XCTAssertTrue(tab.store.rename(tab.id, to: "first rename"))
        XCTAssertEqual(spy.sent, ["/rename", "first rename"])

        // A fresh pair of screens: the drive advanced the first script to its end.
        spy.script(try renameScreens())
        spy.events.removeAll()

        XCTAssertTrue(tab.store.rename(tab.id, to: "second rename"))

        XCTAssertEqual(spy.events,
                       [.killLine, .text("/rename"), .ret,
                        .killLine, .text("second rename"), .ret],
                       "a tab whose mark leaked would refuse this drive before the kill")
        XCTAssertNil(tab.store.pendingRenamesForTesting[tab.id])

        try await settle(tab.transport, untilMethodCountExceeds: 5)
    }

    /// **The no-TUI path must not regress.** Typing is additive: with no injector attached
    /// there is nothing to type into, and the wire call is the only thing that can rename the
    /// thread at all. The entry stays pending — a deferral, not an abort.
    func testTheWireCallStillFiresWithNoAttachedInjector() async throws {
        let (store, transport) = try await makeCodexTab()
        let tab = try XCTUnwrap(store.repos.flatMap(\.sessions).first)

        XCTAssertTrue(store.rename(tab.id, to: "no tui attached"))
        try await settle(transport, untilMethodCountExceeds: 4)

        XCTAssertEqual(transport.methods.last, "thread/name/set",
                       "the wire call is what renames a thread with no TUI attached")
        XCTAssertEqual(store.pendingRenamesForTesting[tab.id], "no tui attached",
                       "nothing was typed, so the entry is deferred rather than retired")
    }

    /// **A pending rename must not hold a phone prompt that never touches the screen.**
    ///
    /// The 2026-11-25 lost message: a new codex tab was renamed 17 s after it opened, while its
    /// screen was one this build could not read, so the typed half of the rename deferred. Four
    /// minutes later a phone prompt arrived, was acked `queued`, and was never tried at all:
    /// `flushPromptQueue(_:)` returned on `pendingRenames[id] != nil` before it logged an
    /// attempt, on every tick, until the phone reported `neverDelivered`. On the shared daemon
    /// the prompt goes as `turn/start` and reads no screen, so the rename's screen gates held a
    /// message that none of them applied to.
    func testAPendingRenameDoesNotHoldAPromptTheDaemonDelivers() async throws {
        let spy = SpyInjector()
        let tab = try await makeCodexTab(injector: spy, sharedDaemon: true)
        spy.viewportIsReadable = false            // the rename's typed half defers

        XCTAssertTrue(tab.store.rename(tab.id, to: "Security Review"))
        XCTAssertEqual(tab.store.pendingRenamesForTesting[tab.id], "Security Review")
        try await settle(tab.transport, untilMethodCountExceeds: 4)   // the rename's wire call

        let token = UUID()
        _ = tab.store.submitPrompt("review the access control model", token: token, to: tab.id)
        // `onSent` retires the queue entry once `turn/start` answers, and `onSent` is also
        // what emits `promptTyped` to the phone.
        for _ in 0..<200 where tab.store.isPromptQueued(token, for: tab.id) {
            await Task.yield()
            try await Task.sleep(nanoseconds: 1_000_000)
        }

        XCTAssertTrue(tab.transport.methods.contains("turn/start"),
                      "the daemon takes the prompt whatever the screen shows")
        XCTAssertFalse(tab.store.isPromptQueued(token, for: tab.id),
                       "delivered, so the queue let go of it")
        XCTAssertEqual(tab.store.pendingRenamesForTesting[tab.id], "Security Review",
                       "the rename still waits for a screen it can type into")
    }

    /// The interlock stays where it is still true: with no daemon the prompt is typed at the
    /// same composer the rename wants, and the rename goes first.
    func testAPendingRenameStillHoldsAPromptThatWouldBeTyped() async throws {
        let spy = SpyInjector()
        let tab = try await makeCodexTab(injector: spy)
        spy.viewportIsReadable = false

        XCTAssertTrue(tab.store.rename(tab.id, to: "first"))
        try await settle(tab.transport, untilMethodCountExceeds: 4)
        let token = UUID()
        XCTAssertEqual(tab.store.submitPrompt("after the rename", token: token, to: tab.id), .queued)

        spy.viewportIsReadable = true
        spy.script(try renameScreens())
        tab.store.applyRegistry([:])

        XCTAssertEqual(spy.sent.prefix(2), ["/rename", "first"],
                       "the rename is typed before the prompt that queued behind it")
    }

    // MARK: - Fixtures

    private struct CodexTab {
        let store: SessionStore
        let transport: RenameTransport
        let id: UUID
    }

    /// The no-injector tab: a codex thread with no readable TUI behind it, which is the
    /// shape the three wire tests above were written against.
    private func makeCodexTab() async throws -> (SessionStore, RenameTransport) {
        let tab = try await makeCodexTab(injector: nil)
        return (tab.store, tab.transport)
    }

    private func makeCodexTab(injector spy: SpyInjector?, sharedDaemon: Bool = false) async throws -> CodexTab {
        let provider = StubProvider()
        retained.append(provider)
        let store = SessionStore(provider: provider, persistence: nil)
        store.transcriptsRootOverride = projectsRoot
        // Never the user's real `~/.codex/session_index.jsonl` — `runtime(for: .codex)` still
        // builds a real `CodexStack` whose watcher would otherwise tail the user's home.
        store.codexIndexURLOverride = projectsRoot.appendingPathComponent("session_index.jsonl")

        let transport = RenameTransport()
        retained.append(transport)
        // `/r/t.jsonl` does not exist; stubbed true so creation exercises the real four-call
        // sequence rather than `prepare`'s history-contract guard.
        var adapter = CodexAdapter(rpc: CodexRPC(transport: transport), rolloutExists: { _ in true })
        // The account's shared daemon, which delivers a prompt as `turn/start` (see
        // `CodexTextChannel.deliversOffScreen`).
        if sharedDaemon { adapter.sharedSocketPath = "/tmp/codex-daemon/socket" }
        store.overrideAdapter(adapter, for: .codex, account: nil)

        // The injector wiring `SessionRenameTests.makeStore` uses, so a rename runs as
        // straight-line code instead of across a 120ms settle.
        if let spy {
            retained.append(spy)
            store.injectorOverride = spy
            store.injectionSettle = { $0() }
        }

        let result = await store.createSession(agent: .codex, in: projectsRoot.path)
        guard case .success(let id) = result else {
            throw XCTSkip("codex tab creation failed in fixture: \(result)")
        }

        // **`applyRegistryForTesting`, NOT `applyRegistry([1: entry(…)])`.** The claude-shaped
        // registry row that `SessionRenameTests` seeds with cannot give a codex tab a status:
        // `applyRegistry` skips every agent whose `hasStatusRegistry` is false and re-uses
        // whatever `statuses` already held, deliberately, because a scan of `claude`
        // processes can neither confirm nor refute a codex thread. `injectionGate` itself no
        // longer reads activity at all — it asks `hasComposerBox`, same as `inject` — so a nil
        // status would not refuse a rename below. This seeds one anyway to match what
        // `startWatching` gives a real codex tab at attachment, which is what these tests are
        // meant to measure against.
        store.applyRegistryForTesting([id: SessionStatus(activity: .idle)])
        spy?.events.removeAll()   // ignore anything emitted at creation
        return CodexTab(store: store, transport: transport, id: id)
    }

    /// A verbatim captured codex screen. Same loader as `CodexTextChannelTests`, and for the
    /// same reason: the store must be driven against what codex actually printed.
    private func viewport(_ name: String) throws -> String {
        let url = try XCTUnwrap(
            Bundle(for: CodexRenameTests.self).url(
                forResource: name, withExtension: "txt", subdirectory: "Fixtures/Codex"
            ),
            "missing capture \(name)"
        )
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// Codex's composer, then the `/rename` modal it repaints into — the two screens a
    /// successful drive walks through, advancing on each Return.
    private func renameScreens() throws -> [String] {
        [try viewport("tui-idle.captured"), try viewport("tui-rename-modal.captured")]
    }

    /// The rename arm is `Task { … }`, so the call returns before the request is written.
    /// Polls rather than sleeping a fixed interval, and never uses `wait(for:)` — on a
    /// `@MainActor` test that deadlocks against the very actor the Task needs.
    private func settle(
        _ transport: RenameTransport,
        untilMethodCountExceeds count: Int,
        ticks: Int = 200
    ) async throws {
        for _ in 0..<ticks {
            if transport.methods.count > count { return }
            await Task.yield()
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    private func yieldAWhile(ticks: Int = 50) async throws {
        for _ in 0..<ticks {
            await Task.yield()
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    /// Records the rename payload as well as the method, so a test cannot pass on a
    /// `thread/name/set` that carried the wrong thread or the wrong name.
    private final class RenameTransport: CodexTransport {
        var onLine: ((String) -> Void)?
        private(set) var methods: [String] = []
        private(set) var lastRenameName: String?
        private(set) var lastRenameThreadID: String?
        let threadID = "01a01705-bd49-7b70-a0a1-4514d4bda5dd"

        func send(_ line: String) {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let method = obj["method"] as? String, let id = obj["id"] as? Int else { return }
            methods.append(method)
            if method == "thread/name/set", let params = obj["params"] as? [String: Any] {
                lastRenameName = params["name"] as? String
                lastRenameThreadID = params["threadId"] as? String
            }
            switch method {
            case "thread/start":
                onLine?(#"{"id":\#(id),"result":{"thread":{"id":"\#(threadID)","path":"/r/t.jsonl"}}}"#)
            default:
                onLine?(#"{"id":\#(id),"result":{}}"#)
            }
        }
    }
}
