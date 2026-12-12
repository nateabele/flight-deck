import XCTest
@testable import FleetKit
@testable import FlightDeck

/// A phone prompt to a tab whose terminal had lost its attach client was never typed.
///
/// **What happened (2026-12-12, tab 1A8A371D, "Give me a network url").** At 10:09:01 every
/// fd-abduco attach client on the Mac died at once, along with Chrome, Cursor's helpers and
/// other apps. Each daemon and its claude kept running, and every tab stayed open, but the tab's
/// `SurfaceView` was now a terminal with nothing behind it: its screen froze on the last frame,
/// and nothing typed into it reached the daemon. libghostty never closed those surfaces, so
/// Flight Deck kept handing the dead one out as the tab's injector. The phone's prompt was read
/// against the frozen screen, refused (`inject=false`, `composer=boxNonEmpty`), and retried on
/// every tick until the phone reported it `neverDelivered`. Reproduced live by killing one new
/// tab's attach client: the same `injector=true … inject=false` pair, and the prompt stayed queued.
///
/// The daemon knows the truth: fd-abduco sets the owner-execute bit on its socket while a client
/// is attached (`server_mark_socket_exec`). A tab whose daemon is live with no client attached,
/// past the moment its surface was built, has a detached surface. It gets a new attach surface,
/// which replays the screen, and the prompt is typed on a later tick.
@MainActor
final class DetachedSurfaceReattachTests: XCTestCase {
    private final class Daemons: DaemonControlling {
        var live = true
        /// What the daemon's socket says about attached clients. `nil` is "could not tell".
        var attached: Bool? = true
        func isLive(_ id: UUID) -> Bool { live }
        func isLive(socketPath: String) -> Bool { live }
        func hasAttachedClient(_ id: UUID) -> Bool? { attached }
        func daemonPID(_ id: UUID) -> pid_t? { nil }
        func daemonPID(socketPath: String) -> pid_t? { nil }
        func terminate(_ id: UUID) {}
        func terminate(socketPath: String) {}
        func peerPID(socketPath: String) -> pid_t? { nil }
        func terminate(pid: pid_t, socketPath: String) {}
        func stop(_ id: UUID) {}
        func cont(_ id: UUID) {}
    }

    private final class Provider: SurfaceProvider {
        var built = 0
        func makeSurface(_ config: Ghostty.SurfaceConfiguration) -> Ghostty.SurfaceView? { built += 1; return nil }
        func tick() {}
        var defaultFontSize: Float { 12 }
    }

    /// An idle claude screen with an empty composer. Records what is pasted into it.
    private final class Composer: TextInjecting {
        var pasted: [String] = []
        func sendText(_ text: String) { pasted.append(text) }
        func sendReturn() {}
        func sendKillLine() {}
        func sendYank() {}
        func sendArrowDown() {}
        func sendArrowUp() {}
        func sendTab() {}
        func sendEscape() {}
        func sendCharacterKey(_ character: Character) {}
        func sendControlKey(_ letter: Character) {}
        func readViewport() -> String? {
            let rule = String(repeating: "─", count: 40)
            return [rule, "❯\u{a0}", rule, "  ? for shortcuts"].joined(separator: "\n")
        }
    }

    private var projectsRoot: URL!
    private var tmp: URL { URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true) }
    private var clock = Date(timeIntervalSince1970: 1_000_000)

    override func setUpWithError() throws {
        projectsRoot = tmp.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: projectsRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: projectsRoot)
    }

    private struct Rig {
        let store: SessionStore
        let daemons: Daemons
        let provider: Provider
        let composer: Composer
        let id: UUID
        let conversation: UUID
    }

    private func rig() -> Rig {
        let daemons = Daemons(), provider = Provider(), composer = Composer()
        let store = SessionStore(provider: provider, persistence: nil, daemonControl: daemons)
        store.transcriptsRootOverride = projectsRoot
        store.codexIndexURLOverride = projectsRoot.appendingPathComponent("session_index.jsonl")
        store.statusRootOverride = projectsRoot
        store.now = { [unowned self] in self.clock }
        store.injectorOverride = composer
        store.injectionSettle = { $0() }
        let session = store.newSession(in: tmp)
        tick(store, session.pinnedConversationID)
        return Rig(store: store, daemons: daemons, provider: provider, composer: composer,
                   id: session.id, conversation: session.pinnedConversationID)
    }

    /// One registry scan with the agent idle: what drives the prompt queue's retries.
    private func tick(_ store: SessionStore, _ conversation: UUID) {
        store.applyRegistry([1: .init(pid: 1, sessionID: conversation, activity: .idle,
                                      waitingFor: nil, startedAt: 1, cwd: tmp.path,
                                      procStart: "start-a")])
    }

    /// The incident: the daemon is live and no client is attached, long after the surface was
    /// built. Nothing is typed into the dead surface, a new attach surface is built, and the
    /// prompt is typed once the daemon has a client again.
    func testAPromptToATabWhoseAttachClientDiedReattachesAndIsTyped() {
        let r = rig()
        XCTAssertEqual(r.provider.built, 1, "the tab's own surface")
        clock += 3600
        r.daemons.attached = false

        let token = UUID()
        r.store.submitPrompt("Give me a network url", token: token, to: r.id)

        XCTAssertEqual(r.composer.pasted, [], "typed into a terminal nothing is attached to")
        XCTAssertTrue(r.store.isPromptQueued(token, for: r.id))
        XCTAssertEqual(r.provider.built, 2, "a new attach surface for the tab")

        // The rebuilt surface's client attaches; the next scan types the prompt.
        r.daemons.attached = true
        tick(r.store, r.conversation)
        XCTAssertEqual(r.composer.pasted, ["Give me a network url"])
        XCTAssertFalse(r.store.isPromptQueued(token, for: r.id))
    }

    /// A rebuilt surface is given time to attach: a scan inside that window neither types nor
    /// builds another one.
    func testARebuiltSurfaceIsNotRebuiltAgainWhileItAttaches() {
        let r = rig()
        clock += 3600
        r.daemons.attached = false
        let token = UUID()
        r.store.submitPrompt("hello", token: token, to: r.id)
        XCTAssertEqual(r.provider.built, 2)

        clock += 1
        tick(r.store, r.conversation)
        XCTAssertEqual(r.provider.built, 2, "still inside the attach grace")
        XCTAssertEqual(r.composer.pasted, [])

        // Past the grace with still no client: one more attempt, not one per tick.
        clock += SessionStore.detachedSurfaceGrace
        tick(r.store, r.conversation)
        XCTAssertEqual(r.provider.built, 3)
        tick(r.store, r.conversation)
        XCTAssertEqual(r.provider.built, 3)
        XCTAssertTrue(r.store.isPromptQueued(token, for: r.id))
    }

    /// A surface that has only just been built may not have attached yet. That is not a
    /// detached surface, and typing into it behaves as before.
    func testAJustBuiltSurfaceIsNotTreatedAsDetached() {
        let r = rig()
        r.daemons.attached = false
        r.store.submitPrompt("first prompt", token: UUID(), to: r.id)
        XCTAssertEqual(r.composer.pasted, ["first prompt"])
        XCTAssertEqual(r.provider.built, 1)
    }

    /// A socket that cannot be read, or a daemon that is not live, changes nothing.
    func testNoEvidenceOfADetachedClientChangesNothing() {
        let r = rig()
        clock += 3600
        r.daemons.attached = nil
        r.store.submitPrompt("one", token: UUID(), to: r.id)
        XCTAssertEqual(r.composer.pasted, ["one"])

        r.daemons.attached = false
        r.daemons.live = false
        r.store.submitPrompt("two", token: UUID(), to: r.id)
        XCTAssertEqual(r.composer.pasted, ["one", "two"])
        XCTAssertEqual(r.provider.built, 1)
    }
}
