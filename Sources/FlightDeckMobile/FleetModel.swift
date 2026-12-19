import FleetKit
import Foundation
import Observation
import SwiftUI
import UIKit

/// Everything both screens talk to, and nothing more.
///
/// Deliberately thin: it owns a store and a connector, both of which are already tested in
/// `FleetKit` against real sockets on macOS, so anything here that would be worth testing on
/// its own belongs in `FleetKit` instead — keeping this file glue is what keeps that true.
///
/// What does NOT belong in `FleetKit` is the ordering this file imposes on the store: a save
/// that fails must abort the adoption rather than leave a pairing that exists only in memory.
/// That is asserted by `FleetModelTests` in `FlightDeckMobileTests`, which runs on the
/// simulator — see `scripts/test-ios.sh`.
@MainActor
@Observable
final class FleetModel: TimelinePaging, PromptSending, PromptAnswering, PresenceReporting, TranscriptSearching, IntakeFetching, ThreadFetching, ReviewFetching, IntakeCommanding, FileReading, VisualFetching, InfraCommanding {
    /// The Sessions list's navigation stack. Lives here, not in `FleetListScreen`'s `@State`,
    /// because the in-app attention banner (app level) and the board strip (deep in the stack)
    /// must push onto the same stack the list owns. Observed: the stack binds to it.
    var path = NavigationPath()
    private(set) var mac: PairedMac?
    private(set) var fleet = FleetSnapshot.empty
    private(set) var state = FleetConnector.State.idle
    /// When `state` last became `.connected`. `nil` until the very first connection succeeds
    /// — a fleet that has never been live must not claim it "last said" anything, which is
    /// why the stale banner branches on this being `nil` rather than assuming a value.
    private(set) var lastLive: Date?
    /// Whether `fleet` is the copy restored from disk at launch and nothing live has replaced
    /// or confirmed it yet. True from `init` until the first `.connected`; the list says so
    /// rather than drawing a cached fleet as if the Mac had just said it.
    private(set) var isShowingCache = false
    /// Where a typed pairing has got to, or `nil` when none is running. Drives the pairing
    /// screen's progress line; `nil` again the moment it ends, either way.
    private(set) var pairingProgress: PairingRunner.Progress?
    /// Copy for a pairing that ended badly. Separate from `pairingProgress` because the screen
    /// keeps showing this after the run is over, and a progress value that lingered would
    /// leave a spinner beside an error.
    private(set) var pairingFailure: String?

    @ObservationIgnored private let store: any PairedMacStoring
    /// The disk copy of the fleet and of each opened session's feed. `nil` caches nothing —
    /// what every test that does not ask for it gets, so no test opens onto another test's
    /// leftovers; the app passes the real one.
    @ObservationIgnored let cache: PhoneCache?
    /// What is typed in each conversation's composer, kept as it is typed. See `DraftStore`.
    @ObservationIgnored let drafts: DraftStore?
    /// What is typed in the New Intake sheet, per project. See `NewIntakeModel`.
    @ObservationIgnored let intakeDrafts: DraftStore?
    /// Where the next connector resumes from: the sequence `fleet` was folded to and the epoch
    /// it was counted in, updated with every `onFleet`. `nil` means resume from nothing.
    ///
    /// Held here rather than read back off `mac` because `mac` is the copy loaded at launch:
    /// the connector advances and saves its own, so a `reconnect()` built from `mac` used to
    /// dial with the launch value — a full snapshot on every return from the background.
    @ObservationIgnored private var resume: (seq: Int, epoch: String)?
    /// The pending debounced fleet save, if one is scheduled. See `scheduleFleetSave()`.
    @ObservationIgnored private var fleetSave: Task<Void, Never>?
    @ObservationIgnored private var connector: FleetConnector?
    /// Voice mode's hook on every `.promptTyped`, whether or not the tab has a live timeline
    /// model. `timelineModels[id]?.promptTyped` only reaches a tab someone has opened, and a
    /// prompt spoken from the lock screen is exactly one nobody opened.
    @ObservationIgnored var onPromptTyped: ((_ session: UUID, _ token: UUID) -> Void)?
    /// Voice mode's hook on every `.promptExpired`, for the same reason as `onPromptTyped`: a
    /// spoken prompt's tab usually has no timeline model to hear it.
    @ObservationIgnored var onPromptExpired: ((_ session: UUID, _ token: UUID) -> Void)?
    /// Voice mode's hook on the session list. `previous` is `nil` for every update during a
    /// resync (from `.connected` until the connector is caught up), so the listener treats them
    /// as a baseline instead of announcing what changed while the phone was away as if it just
    /// happened. The first update after that window carries the real previous list.
    @ObservationIgnored var onSessionsChanged: ((_ previous: [WireSession]?, _ next: [WireSession]) -> Void)?
    /// True from a dial until the connector is caught up: a snapshot applied (`onSnapshot`) or
    /// the end of a replay (`onCaughtUp`). A whole window rather than "the first update",
    /// because a resume replays any number of events, all of which happened while away, and
    /// ends in `caughtUp` without any `onFleet` when nothing changed — so a flag cleared by the
    /// first update would swallow the first real change after such a reconnect.
    @ObservationIgnored private var resyncing = true
    /// Bumped on every resync start so a stale fallback timer cannot end a newer window.
    @ObservationIgnored private var resyncGeneration = 0
    /// A snapshot has been applied and its `onFleet` is next: that update is the last baseline.
    @ObservationIgnored private var snapshotEndsResync = false

    /// Opens the resync window and arms its fallback. A Mac too old to send `caughtUp` answers a
    /// current resume with nothing at all (see `FleetConnector.apply`), so without a bound the
    /// window would never close and every change after it would read as baseline.
    private func beginResync() {
        resyncing = true
        snapshotEndsResync = false
        resyncGeneration += 1
        let generation = resyncGeneration
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
            if self?.resyncGeneration == generation { self?.resyncing = false }
        }
    }

    private func endResync() {
        resyncing = false
        snapshotEndsResync = false
        resyncGeneration += 1
    }
    /// The plan reader's visual fetcher over the shared cache. Lazy because it holds `self`
    /// (weakly) as its fetcher, and not observed: it is a service, not state a view reads.
    @ObservationIgnored private(set) lazy var visualLoader = VisualLoader(fetcher: self)
    @ObservationIgnored private var runner: PairingRunner?
    /// One open session's model per tab id, kept so that going back to the list and forward
    /// again shows the conversation the phone already holds instead of re-downloading it.
    ///
    /// **`@ObservationIgnored` is load-bearing, not tidiness.** `timelineModel(for:)` inserts
    /// into this from inside a `navigationDestination` closure — that is, during a view
    /// update — and an observed mutation there would invalidate the very view that is being
    /// built. Nothing renders this dictionary; the screens observe the models in it.
    @ObservationIgnored private(set) var timelineModels: [UUID: SessionTimelineModel] = [:]
    /// The tab ids of the open session models in view order, most-recently-viewed last. Bounds
    /// `timelineModels`: everything past the cap that is neither on screen nor holding outstanding
    /// work is dropped and rebuilt on reopen.
    @ObservationIgnored private var timelineViewOrder: [UUID] = []
    /// The most-recently-viewed models to keep resident, plus whatever is on screen. Small on
    /// purpose: a `TimelineFeed` for a long session is the one thing here that grows, and a reader
    /// who has opened ten sessions has no use for the feed of the eight-tabs-ago one.
    static let maxKeptTimelineModels = 8
    /// The tab ids evicted since launch, for the tests — reaching eviction through the real path
    /// needs a Mac and a socket. Cleared for an id the moment it is reopened.
    @ObservationIgnored private(set) var evictedTimelineModelIDs: Set<UUID> = []
    /// One token per session with a *currently open* blocked dialog, minted on first abort tap
    /// and reused for a second tap on that same dialog — see `abortBlockedPrompt(session:)`'s
    /// own comment for why this must not outlive the episode it was minted for, and
    /// `noteSessionActivity(_:waiting:)` for how it is dropped once that episode resolves.
    @ObservationIgnored private var blockedAbortTokens: [UUID: UUID] = [:]
    /// The last few `FleetCommand`s handed to `sendPrompt`, in order. Exists for tests only:
    /// `FleetModel.fixture()` leaves `connector` nil, so `sendPrompt` completes synchronously
    /// with `.disconnected` and there would otherwise be nothing to assert `abortBlockedPrompt`
    /// against — no protocol stub sits between it and `sendPrompt`, both being methods on this
    /// same type.
    ///
    /// **Bounded, because `unpair()` clearing it is not enough.** `.prompt(id:token:text:)`
    /// carries the user's own typed words, and a pairing that is never revoked — the ordinary
    /// case for a phone that stays paired to one Mac — would otherwise hold every prompt that
    /// person ever sent, in memory, for the life of the process, for a table whose only reader
    /// is a test. A ring in the shape `SessionStore` bounds its own token lists with: oldest
    /// evicted first, deep enough that no test can outrun it. `unpair()` still clears it, for
    /// the separate reason recorded there.
    @ObservationIgnored private(set) var sentCommands: [FleetCommand] = []

    /// Deep enough for any test that inspects the table (the largest asserts on three sends),
    /// shallow enough that what is retained is a handful of recent commands rather than a
    /// session's worth of prompt text.
    private static let maxRememberedSentCommands = 16

    /// Reports of lost messages the Mac has not acked yet, and the tokens of those on the wire
    /// right now. In memory only: a report is worth a retry on the next connection, not a
    /// place on disk, and the entries they describe do not survive a relaunch either.
    @ObservationIgnored private(set) var lostMessageQueue = LostMessageQueue()
    @ObservationIgnored private var lostMessagesInFlight: Set<UUID> = []
    /// How many times the link died with a report on it. An older Mac drops the socket on
    /// `client.lostMessage` (see `FleetCommand.reportLostMessage`), so a phone that kept
    /// resending would reconnect and drop forever; after `maxLostMessageStrikes` it stops until
    /// the next pairing or launch. A success resets it, so ordinary flaky Wi-Fi does not.
    @ObservationIgnored private(set) var lostMessageStrikes = 0
    static let maxLostMessageStrikes = 2
    /// Where reports go; nil means the connector. A seam so a test can answer on demand.
    @ObservationIgnored var lostMessageSender: ((FleetCommand, @escaping (Result<Void, FleetRequestError>) -> Void) -> Void)?
    /// Overrides "the link is up" for a test, which has no way to make `state` connected.
    @ObservationIgnored var lostMessageLinkIsUp: (() -> Bool)?

    /// Flight Control's phone-side state. Assigned last in `init` (it needs `self` as its
    /// fetcher, and `lazy` does not compose with `@Observable`); `@ObservationIgnored` because
    /// it is its own observable and never reassigned.
    @ObservationIgnored private(set) var flightControl: FlightControlModel!
    /// The New Intake sheet's state; built beside `flightControl`, which sends its command.
    @ObservationIgnored private(set) var newIntake: NewIntakeModel!

    init(
        store: any PairedMacStoring = KeychainPairedMacStore(), cache: PhoneCache? = nil,
        drafts: DraftStore? = nil, answerDrafts: AnswerDraftStore? = nil, intakeDrafts: DraftStore? = nil
    ) {
        self.store = store
        self.cache = cache
        self.drafts = drafts
        self.intakeDrafts = intakeDrafts
        self.mac = store.load()
        self.flightControl = FlightControlModel(fetcher: self, commander: self, answerDrafts: answerDrafts)
        self.newIntake = NewIntakeModel(
            flightControl: flightControl, drafts: intakeDrafts,
            open: { [weak self] id in
                guard let self else { return 0 }
                let depth = self.path.count
                self.path.append(IntakeRoute.intake(id))
                return depth
            },
            close: { [weak self] depth in
                guard let self, self.path.count > depth else { return }
                self.path.removeLast(self.path.count - depth)
            })
        // A cold launch resumes from the fleet cached on disk, or asks for EVERYTHING.
        //
        // `lastSeq` is a resume cursor: `hello(lastSeq:)` with a non-zero value means "send
        // only what changed after that", and only zero means "send the whole snapshot"
        // (Frames.swift). The keychain copy saved with the pairing is NOT one this launch can
        // use: it describes a fleet that was only ever in memory. A relaunch used to send it
        // while holding no snapshot at all, get a handful of deltas back, apply them to
        // nothing, and sit there fully connected and completely empty — and never recover,
        // since the cursor was current and the Mac had nothing further to send.
        //
        // The invariant is that a resume cursor and the snapshot it resumes onto persist
        // together or not at all. `PhoneCache` keeps them as one record — fleet, sequence and
        // the Mac's epoch, written atomically — so the cursor used here is always the one
        // that fleet was folded to, and the epoch lets the Mac refuse it with a snapshot if it
        // has restarted since. With no such record it is still "not at all": zero.
        //
        // `lastLive` is restored with it, which is the half the stale banner depends on: a
        // restored fleet drawn with no "last live" time is indistinguishable from a live one.
        mac?.lastSeq = 0
        if let mac, let cached = cache?.fleet(for: mac.serviceName) {
            fleet = cached.fleet
            lastLive = cached.savedAt
            isShowingCache = true
            resume = (cached.seq, cached.epoch)
        }
        if mac != nil { connect() }

        // UIKit posts this on the main thread, so `assumeIsolated` is sound here even though
        // the closure itself is not `@MainActor` — `self` is `@MainActor` and `[weak self]`
        // keeps the observer from extending its lifetime.
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleMemoryWarning() }
        }
    }

    /// Throws `PairingPayloadError` or `PairedMacStoreError`, both of which the pairing
    /// screen turns into copy.
    ///
    /// The save comes FIRST and its failure aborts the adoption, which is the whole point of
    /// it throwing. A pairing that only exists in memory looks exactly like a working one —
    /// the fleet arrives, the list fills in — right up until the next launch, when `load()`
    /// returns nil and the phone is back at the QR screen with nothing to explain why. Better
    /// to refuse the pairing now and say so than to hand the user a session that is already
    /// over.
    func adopt(code: String) throws {
        let payload = try PairingPayload(decoding: code)
        let mac = PairedMac(adopting: payload)
        try store.save(mac)
        forgetCache()
        self.mac = mac
        connect()
    }

    /// Pair by typed code: browse for armed Macs, try each in turn, store whichever accepts.
    ///
    /// Takes a `PairingCode`, never a `String` — the checksum is checked in `PairingScreen`
    /// before this is reached, and the type is what makes "a failed checksum never becomes an
    /// attempt" (spec §7) structural rather than a rule.
    func pair(code: PairingCode) {
        // Replaces any run already in flight. Without this a second tap orphans the first
        // runner, which keeps browsing and can complete a pairing the user has moved on from.
        runner?.cancel()
        pairingFailure = nil
        pairingProgress = .searching

        let runner = PairingRunner()
        runner.onProgress = { [weak self] progress in
            // `MainActor.assumeIsolated`, not a `Task` hop, for the reason `connect()`'s own
            // comment gives: `PairingRunner`'s queue defaults to `.main`, so this genuinely IS
            // the main queue, and a hop would let two progress updates land out of order.
            MainActor.assumeIsolated {
                guard let self else { return }
                switch progress {
                case .searching, .trying:
                    self.pairingProgress = progress
                case .paired:
                    self.pairingProgress = nil
                case .noMacsFound:
                    self.pairingProgress = nil
                    // Not a verdict on the code: the typed path is LAN-only by design
                    // (spec §11), and the QR carries endpoints that work off it.
                    self.pairingFailure =
                        "Can't find that Mac on this network. Scan the QR code instead."
                case .failed(let failure):
                    self.pairingProgress = nil
                    self.pairingFailure = Self.message(for: failure)
                }
            }
        }
        runner.onPaired = { [weak self] key, serviceName, macName in
            MainActor.assumeIsolated {
                self?.adopt(key: key, serviceName: serviceName, macName: macName)
            }
        }
        self.runner = runner
        runner.start(code: code)
    }

    /// Stores what the exchange delivered and connects.
    ///
    /// **No endpoints, deliberately.** Typed pairing is LAN-only by design (spec §11), and
    /// `FleetConnector` reaches a Mac with an empty remembered list purely by browsing
    /// `_flightdeck._tcp` for `serviceName` — which is why `serviceName` here is the Bonjour
    /// instance name the runner actually dialled, not anything derived. `macName` comes out of
    /// the seal, so it is authenticated; the browse result's display name was not.
    ///
    /// Internal rather than private, for the same reason `KeychainPairedMacStore.attributes`
    /// is: this is the only entry to the typed path's keychain write, and `pair(code:)`
    /// cannot reach it from a test without a real Bonjour browse and a real armed Mac. See
    /// `FleetModelTests.testTypedPairingReportsAKeychainFailureInsteadOfLookingPaired`.
    func adopt(key: FleetDeviceKey, serviceName: String, macName: String) {
        let mac = PairedMac(key: key, macName: macName, serviceName: serviceName, endpoints: [])
        // Saved BEFORE it is adopted, and a failure aborts — the same order and the same
        // reason as `adopt(code:)` above: a pairing that only exists in memory looks like a
        // working one until the next launch.
        do {
            try store.save(mac)
        } catch let error as PairedMacStoreError {
            // The exchange succeeded and the phone cannot keep the result. Saying "try again"
            // would be a lie — the retry runs the identical keychain write.
            pairingFailure = PairingScreen.message(for: error)
            return
        } catch {
            pairingFailure = "Couldn't save this pairing to the keychain."
            return
        }
        forgetCache()
        self.mac = mac
        runner = nil
        connect()
    }

    /// Each failure says what to do next. One message for all of them would leave a user
    /// retyping a code whose window is already burned.
    ///
    /// Internal rather than private so the four mappings can be asserted directly — reaching
    /// them through `pair(code:)` needs a Mac that refuses a code, which no unit test has.
    /// `.wrongCode` and `.attemptsExhausted` in particular send the user in opposite
    /// directions, and swapping them spends one of three tries teaching them nothing.
    static func message(for failure: PairingInitiator.Failure) -> String {
        switch failure {
        case .wrongCode:
            return "No Mac on this network accepted that code. Check it against your Mac's screen."
        case .attemptsExhausted:
            return "Too many tries. Show a new code on your Mac and start again."
        case .unreachable:
            return "Couldn't reach that Mac. Check you're both on the same Wi-Fi."
        case .droppedByMac:
            return "That Mac closed the connection before finishing. Try the code again."
        case .noAnswer:
            // Deliberately does NOT say "check your Wi-Fi": reaching this case means the
            // connection came UP, so the network is demonstrably working and that advice
            // points away from the fault. Naming the firewall is the useful half — the one
            // real instance of this was a listener that accepted the connection and never
            // replied.
            return "That Mac answered the connection but not the pairing. "
                + "It may be busy, or something on it is blocking Flight Deck."
        case .malformedResponse:
            return "That Mac answered with something Flight Deck didn't understand. Update both apps."
        }
    }

    func unpair() {
        // A run in flight outlives the pairing it was started from unless it is stopped here:
        // it would keep browsing and could adopt a Mac onto a model the user just cleared.
        runner?.cancel()
        runner = nil
        connector?.stop()
        connector = nil
        // Reports about the old Mac's messages are of no use to a different one.
        lostMessageQueue = LostMessageQueue()
        lostMessagesInFlight.removeAll()
        lostMessageStrikes = 0
        // Destroying the secret, not just hiding the fleet: a phone that "unpaired" while
        // keeping a working key is a device the user believes is revoked and is not.
        store.clear()
        mac = nil
        fleet = .empty
        // Held conversation content is as much "this pairing" as the snapshot is. A phone
        // that unpaired and kept a session's transcript in memory is showing the user
        // something they believe they revoked — and it is what the next pairing, to a
        // different Mac, would open a session onto if a tab id ever collided.
        //
        // **Cancelled before it is dropped, not just dropped.** `removeAll()` alone frees this
        // dictionary's own reference, but a model with a running `chaseDelivery` (or any other
        // background timer — see `cancelOutstandingWork()`) is kept alive by that Task's own
        // `[weak self]` closure until it next checks in, which for a delivery chase can be up
        // to fifteen minutes. That is exactly the transcript-and-prompt-content-past-the-revoke
        // case this comment already describes — cancelling first is what makes "held conversation
        // content" actually mean gone, not merely unreferenced from here.
        timelineModels.values.forEach { $0.cancelOutstandingWork() }
        timelineModels.removeAll()
        timelineViewOrder.removeAll()
        evictedTimelineModelIDs.removeAll()
        // Same privacy reasoning as the transcripts above: a spilled body is transcript text
        // too, only parked on disk instead of in memory, and it must not survive a revoked
        // pairing merely because it happened to be paged out at the moment of unpairing.
        TimelineSpillStore.purgeAll()
        // And the disk copies of the fleet and of every feed, for the same reason again.
        forgetCache()
        // Same reasoning as the transcripts above: a closed tab's title is this pairing's
        // content, not fleet-independent fact, and the next Mac's project paths coinciding
        // with this one's would otherwise render titles that Mac never closed.
        recentlyClosed = []
        // A token is scoped to one blocked episode (see `noteSessionActivity(_:waiting:)`), but
        // that alone would not save a token minted for this Mac's session id from colliding
        // with a genuinely new abort on a *different* Mac that later reuses the same id — the
        // same reuse `unpair()` already guards against above for `timelineModels`.
        blockedAbortTokens.removeAll()
        // Same privacy reasoning as `timelineModels` above: this is prompt content from the
        // pairing being revoked, not fleet-independent fact, and must not survive it.
        sentCommands.removeAll()
        // The stack now lives on the model, not in the list view's `@State`, so it no longer dies
        // with the view when `mac` goes nil: left alone, a re-pair (possibly to another Mac)
        // would reopen on the old pairing's session and intake screens.
        path = NavigationPath()
        // Same reasoning: queued banners and cached intake bodies name the revoked pairing's work.
        flightControl.reset()
        newIntake.reset()
        state = .idle
        lastLive = nil
        pairingProgress = nil
        pairingFailure = nil
    }

    func markRead(_ id: UUID) { connector?.send(.markRead(id: id)) }

    /// Put the unread mark back on a session the reader wants to return to.
    ///
    /// The counterpart to `markRead`, and it exists because unread is one fleet-wide fact
    /// rather than a per-client one (spec §8): a session the phone opened is read on the Mac
    /// too, so the phone has to be able to undo that or the mark is a one-way door from
    /// whichever screen happened to see it first.
    ///
    /// Fire and forget in both directions, exactly like `markRead`: the command is a no-op
    /// while disconnected, and the row does not change until the Mac echoes an
    /// `unreadChanged` back. Nothing here sets it optimistically — a dot that appears and
    /// then vanishes when the Mac disagrees is worse than one that takes a moment.
    func markUnread(_ id: UUID) { connector?.send(.markUnread(id: id)) }

    /// Which session this phone is looking at, or nil on leaving. Fire-and-forget: presence
    /// is cosmetic, and a dropped report costs a badge rather than correctness — the Mac
    /// prunes on disconnect regardless.
    func viewing(_ session: UUID?) { connector?.send(.viewing(session: session)) }

    /// Rename a tab. The title is sanitised on the Mac, per agent — see the command.
    func bookmark(_ id: UUID) -> WireBookmark? { fleet.bookmarks?.first { $0.id == id } }

    /// The bookmark removed a moment ago, while the list offers Undo.
    private(set) var removedBookmark: UUID?

    /// Only reachable from a row, and a row exists only when the Mac's snapshot carried
    /// `bookmarks`: an older Mac drops the socket on the op.
    func actOnBookmark(_ id: UUID, _ action: BookmarkAction) {
        guard fleet.bookmarks != nil else { return }
        connector?.send(.bookmark(id: id, action: action))
    }

    func removeBookmark(_ id: UUID) {
        actOnBookmark(id, .remove)
        removedBookmark = id
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            if self?.removedBookmark == id { self?.removedBookmark = nil }
        }
    }

    func restoreBookmark(_ id: UUID) {
        removedBookmark = nil
        actOnBookmark(id, .restore)
    }

    func readBookmark(_ id: UUID, path: String?, offset: Int64, limit: Int, maxPixel: Int?,
                      then completion: @escaping (Result<WireFileChunk, FleetRequestError>) -> Void) {
        guard let connector, fleet.bookmarks != nil else { return completion(.failure(.disconnected)) }
        connector.requestBookmark(id: id, path: path, offset: offset, limit: limit, maxPixel: maxPixel, then: completion)
    }

    func renameSession(_ id: UUID, to title: String) {
        connector?.send(.renameSession(id: id, title: title))
    }

    /// Close a tab on the Mac. Destructive, and gated behind a confirming gesture on screen.
    func closeSession(_ id: UUID) { connector?.send(.closeSession(id: id)) }

    /// Collapse or expand a project. Sends the TARGET state, never a toggle, so two clients
    /// that disagree about what is currently collapsed converge instead of ping-ponging.
    func setCollapsed(_ isCollapsed: Bool, project id: UUID) {
        connector?.send(.setProjectCollapsed(id: id, isCollapsed: isCollapsed))
    }

    /// Open a new session in a project, with that project's own defaults.
    ///
    /// Nothing is sent but the project: agent, account and working directory are resolved on
    /// the Mac, which is the only place they are configured.
    func newSession(inProject id: UUID) { connector?.send(.newSession(project: id)) }

    /// Open a session as a particular row of the project's New Session menu.
    ///
    /// The row is named by its agent and its position among that agent's accounts, never by an
    /// account id — see `WireNewSessionOption`. The Mac re-resolves both and falls back to the
    /// project's default if the agent no longer matches.
    func newSession(inProject id: UUID, agent: String, accountIndex: Int) {
        connector?.send(.newSession(project: id, agent: agent, accountIndex: accountIndex))
    }

    /// What each project's `+` should offer, as last answered.
    ///
    /// **Absent and empty are different states and are held apart.** A project with no entry
    /// has not been answered — the request is in flight, or this Mac predates the feature and
    /// never will — and falls back to the single default row. A project whose entry is an
    /// empty array *was* answered, and the answer was that nothing can be launched: every
    /// agent was omitted for having no live account. That greys the `+` out. Collapsing the
    /// two would offer a row whose only possible outcome is a refusal from the far end.
    private(set) var newSessionOptions: [UUID: [WireNewSessionOption]] = [:]

    /// Ask for every project's rows.
    ///
    /// **One request per project**, mirroring `timeline.page`: the reply path already
    /// correlates by `cid`, and N small independent fetches mean one slow project cannot hold
    /// up the rest of the list.
    ///
    /// Hung off `connect()`'s `onState`, on `.connected` — the first dial, every reconnect,
    /// and the redial `reconnect()` fires on returning to the foreground, all in one hook. The
    /// last of those is the one that matters: the rows derive from preferences, preferences
    /// emit no fleet events, and there is no hook to push a change from — so the only moment
    /// the phone can learn that an account was signed in on the Mac is the moment someone picks
    /// the phone up and it reconnects.
    ///
    /// **Not `onFleet`, though `onFleet` also fires on `.connected`'s snapshot.** It used to
    /// live there, under the claim that "every snapshot is every connect" — false: `onFleet`
    /// fires on snapshots *and on every folded event*, so hanging this off it re-asked for
    /// every project's menu on every activity tick, unread flip and rename. Measured at
    /// 50–114 KB and ~0.16s of phone CPU per event, for a menu that changes only when
    /// preferences do. `.connected` is once per dial, which is the only moment this can
    /// actually have gone stale.
    func refreshNewSessionOptions() {
        for project in fleet.projects {
            requestNewSessionOptions(for: project.id)
        }
    }

    /// The per-project half of `refreshNewSessionOptions`, factored out so `onEvent`'s
    /// `.projectAdded` case can ask for exactly the one project that just appeared — see its
    /// own comment — instead of resweeping every project the way a bare call to
    /// `refreshNewSessionOptions()` there would.
    private func requestNewSessionOptions(for project: UUID) {
        guard let connector else { return }
        connector.requestNewSessionOptions(project: project) { [weak self] result in
            guard let self, case .success(let answer) = result else { return }
            self.newSessionOptions[answer.project] = answer.options
        }
    }

    /// Every historical conversation the Mac's index knows a name for, plus every live tab's
    /// recency — what `PhoneSearchCandidates.build` turns into the name half of search. `nil`
    /// until the first reply, exactly like `newSessionOptions`'s per-project entries: absent
    /// and empty are different states, and a phone that has not yet asked must not render as
    /// though it asked and found nothing.
    private(set) var conversationCatalogue: WireConversationCatalogue?

    /// Ask for the whole conversation catalogue.
    ///
    /// Hung off `connect()`'s `onState`, on `.connected` — see `refreshNewSessionOptions`'s
    /// comment for why that one hook covers first dial, reconnect and foreground-return alike,
    /// and why it replaced `onFleet`. Same reasoning applies here word for word: the catalogue
    /// is a request's answer, not fleet state, so nothing pushes it when it goes stale — the
    /// only moment the phone can learn about it is the moment it reconnects.
    func refreshConversations() {
        guard let connector else { return }
        connector.requestConversations { [weak self] result in
            guard let self, case .success(let catalogue) = result else { return }
            self.conversationCatalogue = catalogue
        }
    }

    /// Every reopenable tab the Mac is holding, across all projects, most recent first.
    ///
    /// One flat list rather than a per-project dictionary, because the Mac keeps one stack:
    /// `FleetListScreen.closedRows(in:forProjectAt:)` buckets it by `projectPath` at render
    /// time. Empty until the first answer, and `refreshRecentlyClosed` puts it back to empty
    /// on every refusal too — an older Mac, or one downgraded under a live phone, always
    /// leaves this empty — so the section simply never renders there. Absent and empty do not
    /// need holding apart here, unlike `newSessionOptions`: both mean "no rows to show" and
    /// neither changes anything else on the screen.
    private(set) var recentlyClosed: [WireClosedSession] = []

    /// Ask for the whole reopen stack.
    ///
    /// Hung off `connect()`'s `onState`, on `.connected` (first dial, reconnect, foreground
    /// return — see `refreshNewSessionOptions`), **and** off `onEvent`'s `sessionAdded`/
    /// `sessionRemoved` cases — the only two events that can change the reopen stack: a
    /// session the phone itself just closed has to appear in that project's `+` immediately,
    /// not after a background-and-return, and one reopening has to disappear from it just as
    /// fast. It used to hang off `onFleet` instead, which fires on **every** folded event, so
    /// an activity tick or a rename asked the Mac for the whole stack again for nothing —
    /// measured, like `refreshNewSessionOptions`, at 50–114 KB and ~0.16s of phone CPU each
    /// time. `sessionAdded`/`sessionRemoved` are the only two that can actually move this list.
    func refreshRecentlyClosed() {
        guard let connector else { return }
        connector.requestRecentlyClosed { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let closed):
                self.recentlyClosed = closed
            case .failure(.disconnected):
                // Transient: the socket died, not the Mac's opinion of this request. A phone
                // that blanked the section on every dropped Wi-Fi bar would lose it and win
                // it back on a flicker, which is worse than showing a beat-stale list until
                // the next reconnect answers for real.
                break
            case .failure(.server):
                // A refusal from *this* Mac — `unsupported`, from a build too old to decode
                // the request — and that will not change while it stays this build. Clearing
                // here is what keeps `reopenClosed` unreachable per the property `FleetCommand`
                // documents: a Mac downgraded under a live phone must lose the section, not
                // just fail to refresh it, or the last-cached row survives to be tapped
                // against a Mac that cannot decode the command it sends.
                self.recentlyClosed = []
            }
        }
    }

    /// Reopen a closed tab on the Mac. Fire-and-forget, exactly like `newSession`: the tab
    /// arrives as a `sessionAdded` event and the list redraws itself.
    func reopenClosed(_ id: UUID) {
        connector?.send(.reopenClosed(session: id))
    }

    /// The model behind one session screen, made once and kept.
    ///
    /// **Cached because the alternative is a screen that empties itself.** A
    /// `navigationDestination` closure runs again on any change to what it reads — a fleet
    /// event, a title, the connection state — and a model built inside it would be a *new*
    /// model each time, with an empty feed and a `.latest` fetch to fill it. Held here, the
    /// screen keeps its conversation, its scroll position and its cursors across every
    /// re-evaluation, and `SessionTimelineModel.loadLatest` asks for what is new rather than
    /// for the end of the file again.
    ///
    /// Keyed on the **tab id**, never the conversation id: the latter is not stable across a
    /// re-pin and, for codex, differs from the tab id from birth — the same rule the fleet
    /// list's `ForEach` states.
    ///
    /// The models hold this object back (`SessionTimelineModel` keeps its pager strongly),
    /// which is a cycle broken in `unpair()` and bounded by the app's own lifetime otherwise:
    /// there is exactly one `FleetModel` and it outlives every screen.
    func timelineModel(for id: UUID) -> SessionTimelineModel {
        // Reopening an evicted (or never-seen) tab makes it the most recent again.
        timelineViewOrder.removeAll { $0 == id }
        timelineViewOrder.append(id)
        evictedTimelineModelIDs.remove(id)

        let model: SessionTimelineModel
        if let existing = timelineModels[id] {
            model = existing
        } else {
            model = SessionTimelineModel(sessionID: id, fleet: self, cache: cache, drafts: drafts)
            model.tabTitle = { [weak self] tab in
                self?.fleet.projects.lazy.flatMap(\.sessions).first { $0.id == tab }?.title
            }
            model.lostMessageSink = { [weak self] report in self?.reportLostMessage(report) }
            model.lostMessageContext = { [weak self] session in
                self?.lostMessageContext(for: session)
                    ?? LostMessageDetector.Context(session: session, activity: nil, waitingFor: nil,
                                                   connection: "unknown", connectedSince: nil,
                                                   appBuild: Self.appBuild)
            }
            timelineModels[id] = model
        }
        evictIdleTimelineModels()
        return model
    }

    /// Keep the most-recently-viewed cap plus the on-screen model plus any model holding
    /// outstanding work; drop the rest. An evicted model's `TimelineFeed` goes with it, and
    /// `timelineModel(for:)` recreates it on reopen — the same path a first open takes, re-fetching
    /// from `.latest`. The reconnect fan-out (`onState`) naturally skips evicted models: nothing
    /// observes a model that is not resident.
    private func evictIdleTimelineModels() {
        guard timelineModels.count > Self.maxKeptTimelineModels else { return }
        let keepRecent = Set(timelineViewOrder.suffix(Self.maxKeptTimelineModels))
        for (id, model) in timelineModels {
            guard !keepRecent.contains(id), !model.isOnScreen, !model.hasOutstandingWork else { continue }
            evictTimelineModel(id)
        }
    }

    /// Under memory pressure, keep only what the reader is actually looking at (plus anything
    /// mid-send or mid-answer) and drop every other session's feed. The OS is asking for memory
    /// back and a held transcript is the largest thing here that is safe to rebuild on reopen.
    ///
    /// More aggressive than `evictIdleTimelineModels()`'s recency cap on purpose: there is no
    /// "recent" exemption here, only on-screen and busy.
    func handleMemoryWarning() {
        for (id, model) in timelineModels {
            guard !model.isOnScreen, !model.hasOutstandingWork else { continue }
            evictTimelineModel(id)
        }
        PhoneLog.connection.notice(
            "memory-warning evicted timeline models kept=\(self.timelineModels.count)"
        )
    }

    /// The per-model bookkeeping shared by both eviction paths: drop the model itself, its
    /// place in view order, and record it as evicted so a reopen rebuilds rather than reuses it.
    private func evictTimelineModel(_ id: UUID) {
        // Written out first, so reopening an evicted session opens on its disk copy and asks
        // only for what is newer, instead of re-downloading the end of the conversation.
        timelineModels[id]?.persist()
        timelineModels.removeValue(forKey: id)
        timelineViewOrder.removeAll { $0 == id }
        evictedTimelineModelIDs.insert(id)
    }

    /// What the detector needs to know about a session and the link: the fleet's last word on
    /// the session's activity, whether it is still in the fleet, and whether the link is up
    /// and since when. `sessionOpen` read off a stale fleet while offline is harmless: every
    /// clock it gates is already off without `connectedSince`.
    private func lostMessageContext(for session: UUID) -> LostMessageDetector.Context {
        let wire = fleet.projects.lazy.flatMap(\.sessions).first { $0.id == session }
        var connectedSince: Date?
        if case .connected = state { connectedSince = lastLive }
        return LostMessageDetector.Context(
            session: session, activity: wire?.activity, waitingFor: wire?.waitingFor,
            connection: Self.connectionWord(state), connectedSince: connectedSince,
            appBuild: Self.appBuild, sessionOpen: wire != nil)
    }

    /// `CFBundleShortVersionString (CFBundleVersion)`, which is what tells the investigating
    /// agent which source the phone was running.
    static var appBuild: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    private static func connectionWord(_ state: FleetConnector.State) -> String {
        switch state {
        case .idle: return "idle"
        case .searching: return "searching"
        case .connected: return "connected"
        case .lost: return "lost"
        }
    }

    /// A session's detector found a message lost. Filed under a fresh token and sent now if
    /// the link is up, else on the next connection (`onState`).
    func reportLostMessage(_ report: LostMessageReport) {
        let token = lostMessageQueue.enqueue(report)
        PhoneLog.connection.notice(
            "lost message stage=\(report.stage) session=\(report.session.uuidString) report=\(token.uuidString)")
        flushLostMessages()
    }

    /// Sends every report the Mac has not acked and that is not already on the wire. Nothing
    /// is sent without a live link: the connector would only answer `.disconnected`, which
    /// would count as a strike against a Mac that was never asked.
    func flushLostMessages() {
        guard lostMessageStrikes < Self.maxLostMessageStrikes else { return }
        if let lostMessageLinkIsUp {
            guard lostMessageLinkIsUp() else { return }
        } else {
            guard case .connected = state else { return }
        }
        for item in lostMessageQueue.unsent where !lostMessagesInFlight.contains(item.token) {
            lostMessagesInFlight.insert(item.token)
            let command = FleetCommand.reportLostMessage(token: item.token, report: item.report)
            let done: (Result<Void, FleetRequestError>) -> Void = { [weak self] result in
                guard let self else { return }
                self.lostMessagesInFlight.remove(item.token)
                switch result {
                case .success:
                    self.lostMessageQueue.acknowledge(item.token)
                    self.lostMessageStrikes = 0
                case .failure(.disconnected):
                    self.lostMessageStrikes += 1
                case .failure:
                    // The Mac answered and refused. Resending the same bytes would be refused
                    // the same way, so it is dropped rather than retried on every connection.
                    self.lostMessageQueue.acknowledge(item.token)
                }
            }
            if let lostMessageSender { lostMessageSender(command, done) }
            else if let connector { connector.send(command, then: done) }
            else { done(.failure(.disconnected)) }
        }
    }

    /// Ask the Mac for a page of a session's conversation.
    ///
    /// Forwarded rather than absorbed: the connector answers **exactly once**, including with
    /// `.disconnected` when nothing is connected or the socket dies mid-fetch, and adding a
    /// layer that could swallow that would put a spinner on screen forever with nothing to
    /// explain it. This model's job is to hand the callback through unchanged.
    ///
    /// The `guard` completes **synchronously**, which is the same asymmetry
    /// `FleetConnector.request(_:then:)` documents and for the same reason: a command's effect
    /// comes back as a northbound event, so dropping one is merely ineffective, while dropping
    /// a request is a caller waiting forever. A caller must therefore expect its completion to
    /// run before this call returns — `SessionTimelineModel.fetch` arms its deadline first for
    /// exactly that reason.
    func timelinePage(
        _ request: FleetRequest,
        then completion: @escaping (Result<TimelinePage, FleetRequestError>) -> Void
    ) {
        guard let connector else { return completion(.failure(.disconnected)) }
        connector.request(request, then: completion)
    }

    /// A stand-in Mac for intake reads and commands, answering where the connector would. nil
    /// (always, outside the UI-test harnesses) means the connector. A seam so `ReleasedRedesignHarness`
    /// can drive the real intake screens, replies included, with no Mac to pair to.
    @ObservationIgnored var intakeSeam: (any IntakeFetching & ReviewFetching & IntakeCommanding)?

    /// Forwarded exactly as `timelinePage` is; `.disconnected` synchronously with no connector.
    func intakeDetail(
        _ id: UUID, ifNot: String?,
        then completion: @escaping (Result<WireIntakeDetail?, FleetRequestError>) -> Void
    ) {
        if let intakeSeam { return intakeSeam.intakeDetail(id, ifNot: ifNot, then: completion) }
        guard let connector else { return completion(.failure(.disconnected)) }
        connector.requestIntakeDetail(id: id, ifNot: ifNot, then: completion)
    }

    func intakePlan(
        _ id: UUID, checkpoint: Int?, changes: Bool,
        then completion: @escaping (Result<WireIntakePlan, FleetRequestError>) -> Void
    ) {
        guard let connector else { return completion(.failure(.disconnected)) }
        connector.requestIntakePlan(id: id, checkpoint: checkpoint, changes: changes, then: completion)
    }

    func intakeReview(
        _ id: UUID,
        then completion: @escaping (Result<WireReleaseReview, FleetRequestError>) -> Void
    ) {
        if let intakeSeam { return intakeSeam.intakeReview(id, then: completion) }
        guard let connector else { return completion(.failure(.disconnected)) }
        connector.requestIntakeReview(id: id, then: completion)
    }

    func intakeThread(
        _ id: UUID, threadID: UUID, since: Int?,
        then completion: @escaping (Result<WireThreadPage, FleetRequestError>) -> Void
    ) {
        guard let connector else { return completion(.failure(.disconnected)) }
        connector.requestIntakeThread(id: id, threadID: threadID, since: since, then: completion)
    }

    /// Forwarded exactly as `timelinePage` is; `.disconnected` synchronously with no connector.
    func readFile(
        session: UUID, path: String, offset: Int64, limit: Int, maxPixel: Int?,
        then completion: @escaping (Result<WireFileChunk, FleetRequestError>) -> Void
    ) {
        guard let connector else { return completion(.failure(.disconnected)) }
        connector.requestFile(session: session, path: path, offset: offset, limit: limit,
                              maxPixel: maxPixel, then: completion)
    }

    func projectPath(of session: UUID) -> String? {
        fleet.projects.first { $0.sessions.contains { $0.id == session } }?.path
    }

    /// Forwarded exactly as `readFile` is; `.disconnected` synchronously with no connector. Only
    /// the visual loader calls this, and only for a plan whose detail says `visuals == true`.
    @discardableResult
    func fetchVisual(
        intake: UUID, visualID: String, revision: Int, part: String, offset: Int64, limit: Int,
        then completion: @escaping (Result<WireFileChunk, FleetRequestError>) -> Void
    ) -> () -> Void {
        guard let connector else { completion(.failure(.disconnected)); return {} }
        return connector.requestVisual(id: intake, visualID: visualID, revision: revision, part: part,
                                       offset: offset, limit: limit, then: completion)
    }

    /// Ask the Mac to type something into a session's agent.
    ///
    /// Forwarded rather than absorbed, exactly as `timelinePage` is: the connector answers
    /// **exactly once**, including with `.disconnected` when nothing is connected or the
    /// socket dies mid-send, and a layer here that could swallow that would leave a person
    /// believing they told an agent something.
    ///
    /// The `guard` completes **synchronously**, the same asymmetry
    /// `FleetConnector.send(_:then:)` documents — a caller must expect its completion to run
    /// before this call returns, which is why `SessionTimelineModel.send` arms its deadline
    /// first.
    func sendPrompt(
        _ command: FleetCommand,
        then completion: @escaping (Result<Void, FleetRequestError>) -> Void
    ) {
        sentCommands.append(command)
        if sentCommands.count > Self.maxRememberedSentCommands {
            sentCommands.removeFirst(sentCommands.count - Self.maxRememberedSentCommands)
        }
        guard let connector else { return completion(.failure(.disconnected)) }
        connector.send(command, then: completion)
    }

    /// Stop the turn a session's agent is running. Forwarded exactly as `sendPrompt` is, minus
    /// the sent-command memory: an interrupt carries no prompt text to look up later.
    func interrupt(_ id: UUID, then completion: @escaping (Result<Void, FleetRequestError>) -> Void) {
        guard let connector else { return completion(.failure(.disconnected)) }
        connector.send(.interruptSession(id: id), then: completion)
    }

    /// Flight Control's commands: forwarded exactly as `sendPrompt` is, and completing
    /// `.disconnected` synchronously with no connector.
    func sendIntake(
        _ command: FleetCommand,
        then completion: @escaping (Result<Void, FleetRequestError>) -> Void
    ) {
        if let intakeSeam { return intakeSeam.sendIntake(command, then: completion) }
        guard let connector else { return completion(.failure(.disconnected)) }
        connector.send(command, then: completion)
    }

    /// Swarms (or, from an older Mac, projects) with a pause/resume on the way, so the card cannot send a second one before the
    /// Mac answers the first.
    private(set) var swarmInFlight: Set<UUID> = []
    /// Why the last pause/resume on a project failed, for the card to show; cleared by the next try.
    private(set) var swarmMessages: [UUID: String] = [:]
    /// Where swarm commands go; nil means `sendIntake`. A seam so tests can answer (or not) on demand.
    @ObservationIgnored var swarmSender: ((FleetCommand, @escaping (Result<Void, FleetRequestError>) -> Void) -> Void)?
    @ObservationIgnored var swarmTimeout: Duration = .seconds(10)
    @ObservationIgnored private var swarmDeadlines: [UUID: Task<Void, Never>] = [:]
    /// The send each project's in-flight mark belongs to. A late answer to a send that already
    /// timed out must not clear, or write a message over, the send the user made after it.
    @ObservationIgnored private var swarmSends: [UUID: UUID] = [:]

    /// The Mac's ack clears the in-flight mark. A failure clears it with `CommandCopy`'s message,
    /// and so does silence past `swarmTimeout`: without a deadline an ack that never comes would
    /// leave the card disabled for good.
    ///
    /// In flight and messages are keyed by `swarm ?? project`. `swarm` must be nil unless the card's
    /// `WireSwarm.id` is non-nil: an older Mac ignores the key and would act on every swarm.
    func setSwarmPaused(_ paused: Bool, project: UUID, swarm: UUID? = nil) {
        let key = swarm ?? project
        guard !swarmInFlight.contains(key) else { return }
        swarmInFlight.insert(key)
        swarmMessages[key] = nil
        let send = UUID()
        swarmSends[key] = send
        let finish: (String?) -> Void = { [weak self] message in
            guard let self, self.swarmSends[key] == send else { return }
            self.swarmSends[key] = nil
            self.swarmDeadlines.removeValue(forKey: key)?.cancel()
            self.swarmInFlight.remove(key)
            self.swarmMessages[key] = message
        }
        swarmDeadlines[key] = Task { [weak self, timeout = swarmTimeout] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled, self != nil else { return }
            finish(CommandCopy.message(for: nil))
        }
        let command: FleetCommand = paused ? .swarmPause(project: project, swarm: swarm) : .swarmResume(project: project, swarm: swarm)
        (swarmSender ?? sendIntake)(command) { result in
            switch result {
            case .success: finish(nil)
            case .failure(let error): finish(CommandCopy.message(for: error))
            }
        }
    }

    func decideHandoff(_ confirm: Bool, session: UUID) {
        sendIntake(confirm ? .handoffConfirm(id: session) : .handoffDecline(id: session)) { _ in }
    }

    /// Escape at a dialog nothing on this build can read — see `FleetCommand.abortPrompt`'s own
    /// comment for why it names a session rather than a call, and `PromptCard.showsBlocked` for
    /// when this is ever offered at all.
    ///
    /// **One token per blocked episode, minted on the first tap and reused by any later tap on
    /// that same dialog.** The button gives no feedback of its own — nothing tears the Blocked
    /// card down until the Mac's status actually moves on — so a second tap is the ordinary
    /// response to the first appearing to do nothing. Sent with the same token, it reaches
    /// `SessionStore.answeredPromptTokens` as a replay and collapses to `.duplicate` there
    /// rather than pressing Escape twice.
    ///
    /// **Scoped to the episode, not to the session for the pairing's lifetime.** A session id
    /// alone cannot tell "the same dialog, tapped again" from "a new dialog on a session that
    /// was blocked before" — but this phone draws a finer line than that: `activity` leaving
    /// `"waiting"` is the dialog resolving, and `noteSessionActivity(_:waiting:)` drops the
    /// cached token right there, so the next blocked episode on the same session starts with
    /// nothing cached and mints its own token instead of replaying one the Mac already marked
    /// `.duplicate`-worthy. Without this, a session that blocks a second time would find its
    /// abort silently doing nothing forever — the Mac no-ops the replay *before* typing Escape,
    /// this method's own completion handler is ignored, and the Mac's instrumentation logs the
    /// no-op as a successful abort — reintroducing, one layer up, the exact silent failure this
    /// feature exists to fix. `unpair()` also clears this table, for a different reason: a
    /// token minted for one Mac's session id must not dedup an abort meant for a different Mac
    /// that later reuses that id.
    func abortBlockedPrompt(session id: UUID) async {
        let token = blockedAbortTokens[id] ?? UUID()
        blockedAbortTokens[id] = token
        sendPrompt(.abortPrompt(id: id, token: token)) { _ in }
    }

    /// Drops `id`'s cached abort token once its session is no longer `waiting` — the signal
    /// that whatever blocked episode the token was minted for has resolved, so the next one
    /// starts clean and mints its own token rather than replaying a settled one (see
    /// `abortBlockedPrompt(session:)`'s own comment for the failure that silently reintroduces).
    func noteSessionActivity(_ id: UUID, waiting: Bool) {
        guard !waiting else { return }
        blockedAbortTokens.removeValue(forKey: id)
    }

    /// The `activity == "waiting"` → `noteSessionActivity` mapping, over every session in a
    /// fleet snapshot. Called from `connector.onFleet`, which fires on the initial dial, every
    /// reconnect, and every folded event alike — comprehensive coverage of activity transitions
    /// without a dedicated per-session subscription.
    ///
    /// Pulled out of that closure into its own method, rather than left as a loop inline there,
    /// so both the loop and the `"waiting"` string it tests against are exercised directly by a
    /// test that hands this a constructed `FleetSnapshot` — no live `FleetConnector` needed to
    /// push one through. A test that only calls `noteSessionActivity` pins that method alone;
    /// it would keep passing whether or not this loop still ran at all, or against any string.
    func noteFleet(_ fleet: FleetSnapshot) {
        for session in fleet.projects.flatMap(\.sessions) {
            noteSessionActivity(session.id, waiting: session.activity == "waiting")
        }
    }

    /// Answer a blocked dialog. Forwarded rather than absorbed, exactly as `sendPrompt` is:
    /// the connector answers **exactly once**, including with `.disconnected`, and a layer here
    /// that could swallow that would leave a person believing they told an agent to proceed.
    func answerPrompt(
        _ command: FleetCommand,
        then completion: @escaping (Result<Void, FleetRequestError>) -> Void
    ) {
        guard let connector else { return completion(.failure(.disconnected)) }
        connector.send(command, then: completion)
    }

    /// Search transcript content for `query`. Forwarded rather than absorbed, exactly as
    /// `timelinePage` is: the connector answers **exactly once**, including with
    /// `.disconnected` when nothing is connected or the socket dies mid-search, and a layer
    /// here that could swallow that would leave `SessionSearchModel` waiting on a footer that
    /// never arrives.
    ///
    /// `limit` is clamped with `SearchLimits.maxHits` here rather than trusted from the
    /// caller — the same ceiling the Mac itself clamps to (`FleetService`'s `.search` handler),
    /// so a phone-side bug that asked for more could not cost the Mac an unbounded query.
    func searchTranscripts(
        query: String, limit: Int,
        then completion: @escaping (Result<WireSearchHits, FleetRequestError>) -> Void
    ) {
        guard let connector else { return completion(.failure(.disconnected)) }
        connector.requestSearch(query: query, limit: min(limit, SearchLimits.maxHits), then: completion)
    }

    /// Resume a closed conversation, or select it if it is already open. Forwarded rather
    /// than absorbed, exactly as `searchTranscripts` is: the connector answers **exactly
    /// once**, including with `.disconnected`, and a layer here that could swallow that would
    /// leave a tapped search result spinning forever with nothing pushed.
    func requestOpenConversation(
        conversationID: String, projectPath: String,
        then completion: @escaping (Result<UUID, FleetRequestError>) -> Void
    ) {
        guard let connector else { return completion(.failure(.disconnected)) }
        connector.requestOpenConversation(
            conversationID: conversationID, projectPath: projectPath, then: completion
        )
    }

    /// Tab `session`'s account, its choices to move to (already narrowed to the project's pool
    /// by the Mac), each account's usage and the tab's context fill — the session sheet's data.
    func accountChoices(session: UUID) async -> Result<WireAccountChoices, FleetRequestError> {
        guard let connector else { return .failure(.disconnected) }
        return await withCheckedContinuation { continuation in
            connector.requestAccountChoices(session: session) { continuation.resume(returning: $0) }
        }
    }

    /// The slash commands tab `session`'s agent takes, for the composer's completion list.
    ///
    /// Kept per tab for a minute, so opening the list again while typing costs nothing, and
    /// a skill added on the Mac shows up the next time the reader starts a command. A failed
    /// ask answers what was kept, or nothing: a list that cannot load is a composer without
    /// completions, never an error in front of someone typing.
    func slashCommands(session: UUID) async -> [WireSlashCommand] {
        if let kept = slashCommandCache[session], Date().timeIntervalSince(kept.at) < 60 {
            return kept.commands
        }
        guard let connector else { return slashCommandCache[session]?.commands ?? [] }
        let result = await withCheckedContinuation { continuation in
            connector.requestSlashCommands(session: session) { continuation.resume(returning: $0) }
        }
        switch result {
        case .success(let commands):
            slashCommandCache[session] = (Date(), commands)
            return commands
        case .failure:
            return slashCommandCache[session]?.commands ?? []
        }
    }

    @ObservationIgnored private var slashCommandCache: [UUID: (at: Date, commands: [WireSlashCommand])] = [:]

    /// Sends an image the composer pasted or picked to the Mac, which writes it where tab
    /// `session`'s agent can read it and answers the path. See `PromptImages`.
    func uploadImage(session: UUID, image: PromptImages.Encoded) async -> Result<String, FleetRequestError> {
        guard let connector else { return .failure(.disconnected) }
        return await withCheckedContinuation { continuation in
            connector.requestImageUpload(session: session, image: image) { continuation.resume(returning: $0) }
        }
    }

    /// An `infra.*` request (`extend`, `down`) and its stream, for the cloud pane. Answers
    /// exactly once, `.disconnected` when there is no Mac to ask.
    func infra(_ request: InfraRequest, progress: @escaping (String) -> Void) async -> Result<InfraOutcome, InfraRequestError> {
        guard let connector else { return .failure(.disconnected) }
        return await withCheckedContinuation { continuation in
            connector.requestInfra(request, progress: progress) { continuation.resume(returning: $0) }
        }
    }

    func reconnect() {
        connect()
    }

    private func connect() {
        guard let mac else { return }
        // `connect()` replaces `self.connector` unconditionally below. Without this stop, a
        // second call while one is already running (e.g. `adopt(code:)` firing again because
        // the QR scanner is still live and hands another frame to `onCode`, see C1 in the
        // Task 10 review) orphans the previous connector rather than tearing it down — and
        // the orphan keeps running against its own, now-stale `mac`, calling `store.save(mac)`
        // on every event and silently overwriting the pairing this call just wrote.
        connector?.stop()
        let connector = FleetConnector(mac: mac, store: store, deviceName: Self.deviceName)
        resyncing = true
        // Every dial resumes from what this model holds, not only the first: see `resume`.
        if let resume { connector.restore(fleet: fleet, seq: resume.seq, epoch: resume.epoch) }
        // `MainActor.assumeIsolated`, not `Task { @MainActor in }`. FlightDeckMobile builds in
        // Swift 6, and these callbacks are plain non-isolated closures, so assigning
        // main-actor state from one is an error the compiler cannot see past on its own. But
        // `FleetConnector`'s queue defaults to `.main`, so the closure genuinely IS on the
        // main queue — `assumeIsolated` states a fact rather than hiding a hazard. A `Task`
        // hop would instead add a real frame of latency to every fleet update and let two
        // updates land out of order, which is a live bug in exchange for a tidier diagnostic.
        //
        // This is only true while the connector runs on `.main`. If it is ever given its own
        // queue, these must become hops and this comment must go.
        connector.onFleet = { [weak self, weak connector] fleet in
            MainActor.assumeIsolated {
                let previous = self?.resyncing == true ? nil : self?.fleet.projects.flatMap(\.sessions)
                self?.fleet = fleet
                self?.onSessionsChanged?(previous, fleet.projects.flatMap(\.sessions))
                if self?.snapshotEndsResync == true { self?.endResync() }
                // Read in the same breath as `fleet`, which is what makes the pair a valid
                // resume point: the connector's queue is this one, so nothing can land between.
                if let point = connector?.resumePoint {
                    self?.resume = point.epoch.map { (point.seq, $0) }
                }
                self?.scheduleFleetSave()
                // Every session's current `activity`, on every snapshot and every folded event
                // alike, is exactly the input `noteFleet` needs to tell a resolved blocked
                // episode from one still open — see its own comment for why this is the hook
                // rather than a dedicated per-session subscription.
                //
                // Deliberately the ONLY thing this closure still does. It used to also refresh
                // the New Session menu, the conversation catalogue and the reopen stack, on the
                // theory that "every snapshot is every connect" — false, `onFleet` fires on
                // snapshots **and on every folded event alike**, so those three re-asked the
                // Mac for the same answer on every activity tick, unread flip and rename: 50–114
                // KB and ~0.16s of phone CPU, measured, for nothing that had changed. They now
                // hang off `onState`'s `.connected` branch and `onEvent`'s `sessionAdded`/
                // `sessionRemoved` cases instead — see each `refresh*` function's own comment.
                self?.noteFleet(fleet)
            }
        }
        // Routed to the tab's own model rather than held here: the outbox belongs to the
        // screen that sent the prompt, and `timelineModels` is already the map from a session
        // to it. A tab with no live model dropped the event on purpose — there is no outbox
        // row to fail, because the row only exists while that screen's model does.
        connector.onEvent = { [weak self] event in
            MainActor.assumeIsolated {
                switch event {
                case .promptTyped(let id, let token):
                    self?.timelineModels[id]?.promptTyped(token)
                    self?.onPromptTyped?(id, token)
                case .promptExpired(let id, let token):
                    self?.timelineModels[id]?.promptExpired(token)
                    self?.onPromptExpired?(id, token)
                case .sessionAdded, .sessionRemoved:
                    // The only two events that can change the reopen stack: a session leaving
                    // is exactly what makes it reopenable, and one reappearing (this phone's
                    // own reopen, or the Mac's) is what takes it back off. Every other event —
                    // activity, unread, rename — cannot move this list, so asking again for
                    // those was pure waste; see `refreshRecentlyClosed`'s own comment.
                    self?.refreshRecentlyClosed()
                case .projectAdded(let project, _):
                    // A project that appears mid-connection needs its own New Session menu now,
                    // not on the next reconnect — `refreshNewSessionOptions`'s own comment is
                    // why nothing else pushes a change here, and that reasoning applies to a
                    // brand new project exactly as much as to one already on screen. Just the
                    // one project this event names, via the same per-project helper
                    // `refreshNewSessionOptions()` sweeps with — the other projects' menus have
                    // not gone stale, so resweeping all of them would be the same waste
                    // `activityChanged`/`unreadChanged` were cut for.
                    self?.requestNewSessionOptions(for: project.id)
                case .projectIntakes(let project, let intakes):
                    guard let self else { return }
                    self.flightControl.intakesChanged(project: project, intakes: intakes, fleet: self.fleet)
                case .projectSwarms(_, let swarms):
                    self?.flightControl.swarmsChanged(swarms)
                default:
                    break
                }
            }
        }
        connector.onState = { [weak self] state in
            MainActor.assumeIsolated {
                self?.state = state
                if case .connected = state {
                    self?.beginResync()
                    self?.lastLive = Date()
                    self?.isShowingCache = false
                    // Every model is told, not only the one on screen: `timelineModels` is
                    // never evicted, so a reader who has opened ten sessions holds ten of
                    // these, and each decides for itself via `isOnScreen` whether a resumed
                    // link is its business. `.connected` is the right signal to fan out here
                    // because it fires once per successful dial that actually has something to
                    // report — a snapshot, the first event of a replay, or `caughtUp` — unlike the open
                    // session's own triggers (`.task(id:)`, its two `.onChange`s, the busy
                    // poll), none of which fire on a reconnect that changes nothing the screen
                    // was already watching. A fully-up-to-date resume fires it on `caughtUp`
                    // (and, against a Mac too old to send that, never — see the deferral comment
                    // below); either way `linkResumed()` asks only for what is newer. `accept(_:from:
                    // client:)` sets `winner` before calling `report(.connected(...))`, so the
                    // calls this makes back out through `fleet` already ride the new link
                    // rather than a dead one.
                    self?.timelineModels.values.forEach { $0.linkResumed() }
                    // Reports that were waiting for a link, and any that were on the wire when
                    // the last one died (their completions have already run by now).
                    self?.flushLostMessages()
                    // Once per successful dial, not once per fleet event — see
                    // `refreshNewSessionOptions`, `refreshConversations` and
                    // `refreshRecentlyClosed`'s own comments for why `.connected` is the right
                    // and sufficient hook for all three.
                    //
                    // Deferred a run-loop turn, deliberately: `FleetConnector.accept()` reports
                    // `.connected` *before* it applies the frame that goes with it (see the
                    // ordering comment two blocks above), so on a genuine first connect —
                    // where `fleet.projects` starts empty — calling `refreshNewSessionOptions`
                    // inline here would iterate zero projects and never ask, because nothing
                    // else re-triggers it before the next reconnect. `report(.connected(...))`
                    // is only ever called from inside `accept(frame:)`, which then applies that
                    // same frame synchronously later in the same call — before `accept()`
                    // returns, so before this closure's own call frame unwinds — so hopping to
                    // the next turn is enough to see it, no polling, no second hook. This is not
                    // racing an empty-replay case: an up-to-date resume answers with `caughtUp`,
                    // which `accept()` handles exactly like any first frame, or — from a Mac too
                    // old to send it — with zero frames, so `accept()` never runs and
                    // `.connected` is not reported until a frame eventually arrives. A restored
                    // fleet is already in `fleet` either way. There is nothing here for the
                    // deferral to race against.
                    //
                    // This ordering guarantee holds only because the connector's callbacks all
                    // land on `.main` (see the identical caveat on the `onFleet` closure above).
                    // If `FleetConnector` is ever given its own queue, `accept()`'s synchronous
                    // report-then-apply would still happen together, but this `DispatchQueue
                    // .main.async` would no longer be guaranteed to run after it — it would need
                    // to become a hop onto the connector's queue instead.
                    DispatchQueue.main.async { [weak self] in
                        self?.refreshNewSessionOptions()
                        self?.refreshConversations()
                        self?.refreshRecentlyClosed()
                        // Same deferral: the snapshot has to be applied before it is learned.
                        self?.flightControl.baseline(self?.fleet ?? .empty)
                    }
                }
                PhoneLog.connection.notice("state \(Self.describe(state))")
            }
        }
        // The counterpart to the Mac's own `resume lastSeq=… mode=…` line, and the reason
        // `FleetConnector.onSnapshot` exists at all: `onFleet` fires for snapshots and for
        // every folded event alike, so it cannot say which of the two just happened — and
        // "I threw away my history and took a whole new snapshot" is exactly the fact a
        // stale-card report needs from this end.
        connector.onCaughtUp = { [weak self] in
            MainActor.assumeIsolated { self?.endResync() }
        }
        connector.onSnapshot = { [weak self] seq, reason in
            MainActor.assumeIsolated {
                // Not `endResync()` yet: the connector fires `onSnapshot` *before* the
                // `onFleet` for the same snapshot, and that update is still baseline. `onFleet`
                // ends the window once it has delivered it.
                self?.snapshotEndsResync = true
                // A snapshot is the whole fleet, so it is the moment a feed cached for a session
                // the Mac no longer has can go.
                if let self {
                    let live = Set(self.fleet.projects.flatMap(\.sessions).map(\.id))
                    self.cache?.pruneTimelines(keeping: live)
                    self.drafts?.prune(keeping: live)
                }
                PhoneLog.connection.notice(
                    "snapshot seq=\(seq) reason=\(reason.rawValue)"
                )
            }
        }
        // The phone's half of the log fetch. Wired here rather than inside `FleetConnector`
        // because reading `OSLogStore` needs `OSLog`, which FleetKit deliberately does not
        // import — see `FleetConnector.onPhoneRequest`.
        connector.onPhoneRequest = { request, reply in
            // **Off the main thread, always.** This read used to be `OSLogStore`, which took
            // 18.7 s on a handset and ran here on main, so every log fetch froze the phone's
            // UI for that long. It is the app's own journal now (`PhoneLog.entries`), which is
            // quick, but a diagnostic still has no business on the thread it diagnoses.
            // `reply` may be called from any queue — see `FleetConnector.onPhoneRequest` — and
            // nothing below touches the model.
            DispatchQueue.global(qos: .utility).async {
                switch request {
                case .logs(let seconds, let limit):
                    let answer = PhoneLog.entries(seconds: seconds, limit: limit)
                    // Logged before the reply goes out, so the fetch itself appears in the
                    // NEXT fetch — which is how a reader tells "the Mac asked and got nothing"
                    // from "the Mac never asked".
                    switch answer {
                    case .success(let logs):
                        // Composed first, then logged as one interpolation: `OSLogMessage` is
                        // not a `String` and cannot be concatenated.
                        let served = "logs served seconds=\(seconds)"
                            + " entries=\(logs.entries.count) truncated=\(logs.truncated)"
                        PhoneLog.connection.notice("\(served)")
                    case .failure(let refusal):
                        PhoneLog.connection.error(
                            "logs refused code=\(refusal.code)"
                        )
                    }
                    reply(answer)
                }
            }
        }
        // Before `start()`, so the line is in the log ahead of whatever the dial produces.
        // `lastSeq` is what this phone is about to ask to resume from — zero on a cold launch
        // by design, see `init`.
        let dialing = "dialing lastSeq=\(resume?.seq ?? 0) cached=\(resume != nil)"
            + " endpoints=\(mac.endpoints.count)"
        PhoneLog.connection.notice("\(dialing)")
        self.connector = connector
        connector.start()
    }

    /// Write the fleet to disk soon, coalescing whatever else changes in the meantime.
    ///
    /// Debounced because `onFleet` fires on every folded event — activity flaps arrive at a
    /// couple a second per busy session — and a 100 KB encode per flap is waste for a copy
    /// that is only read at the next launch. Two seconds loses nothing that matters: a launch
    /// that finds a slightly older cache resumes from that older point and is replayed the
    /// difference. `persistNow()` covers the moment the app may be killed.
    private func scheduleFleetSave() {
        guard cache != nil, fleetSave == nil else { return }
        fleetSave = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.persistNow(timelines: false)
        }
    }

    /// Write the fleet to disk now. The app calls this on entering the background, the last
    /// moment it is sure to run before iOS may kill it.
    ///
    /// `timelines: false` is the debounced save's: each feed already saves itself on its own
    /// debounce when its items change, so re-encoding every open conversation on every fleet
    /// tick — every two seconds while any agent is busy — wrote unchanged files for nothing.
    /// Going to the background still writes them all, since a pending debounce may never fire.
    func persistNow(timelines: Bool = true) {
        fleetSave?.cancel()
        fleetSave = nil
        // Not while the restored copy is all there is: nothing live has confirmed it, so
        // re-saving it would only stamp an old fleet with a new "last live" time.
        guard let cache, let mac, let resume, !isShowingCache else { return }
        let start = DispatchTime.now().uptimeNanoseconds
        defer {
            let ms = PhoneLog.elapsed(since: start)
            if ms >= 10 {
                PhoneLog.perfNote("""
                    fleet persist ms=\(ms) timelines=\(self.timelineModels.count)
                    """)
            }
        }
        cache.save(CachedFleet(
            mac: mac.serviceName, epoch: resume.epoch, seq: resume.seq,
            // Connected, the fleet is current as of now; otherwise as of the last live moment.
            fleet: fleet, savedAt: isConnected ? Date() : (lastLive ?? Date())
        ))
        if timelines { timelineModels.values.forEach { $0.persist() } }
    }

    var isConnected: Bool {
        if case .connected = state { return true }
        return false
    }

    /// A different pairing, or none: nothing cached under the old one may open again.
    private func forgetCache() {
        fleetSave?.cancel()
        fleetSave = nil
        resume = nil
        isShowingCache = false
        cache?.purgeAll()
        // What was typed for the old pairing's sessions is that pairing's too.
        drafts?.purgeAll()
        flightControl.purgeAnswerDrafts()
        intakeDrafts?.purgeAll()
    }

    /// One short, structural word per state — never the Mac's name, which is a user-chosen
    /// string and has no business crossing back over the wire in a diagnostic.
    private static func describe(_ state: FleetConnector.State) -> String {
        switch state {
        case .idle: return "idle"
        case .searching: return "searching"
        case .connected: return "connected"
        case .lost(let retryingIn): return "lost retrying-in=\(Int(retryingIn))s"
        }
    }

    var macName: String { mac?.macName ?? "your Mac" }

    /// What this phone tells the Mac to call it, sent in `hello`.
    ///
    /// Read here rather than in FleetKit because FleetKit cannot import UIKit — see
    /// `FleetConnector.deviceName`. And know what this actually returns before trusting it:
    /// since iOS 16 `UIDevice.current.name` yields the *model* name ("iPhone", "iPad") for
    /// any app without the user-assigned-device-name entitlement, which this app does not
    /// have. Only on the simulator does it give the device's own name. So expect every
    /// paired handset to arrive claiming "iPhone" — better than a placeholder, and precisely
    /// why the Mac lets the user rename a device in Settings > Devices.
    private static var deviceName: String { UIDevice.current.name }
}
