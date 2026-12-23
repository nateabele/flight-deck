import Combine
import FleetKit
import Foundation
import GuideKit
import IntakeKit
import Network
import OSLog

/// Binds the fleet to the socket.
///
/// The only type that knows both a `SessionStore` and an `NWListener`, which is deliberate:
/// `FleetSocketServer` stays testable without a store, `SessionStore` stays testable without
/// a network, and everything that needs both is here where it can be read at once.
@MainActor
final class FleetService: ObservableObject {
    /// Which paired slots are currently attached — a remotely-driveable machine that gives
    /// no sign of being attached to is the thing §11 of the spec calls out as not-polish.
    /// `DevicesSettingsTab` reads this directly to badge each device row; a connection whose
    /// PSK identity could not be read back is attached but cannot appear here — see
    /// `FleetAttachment.slot`.
    @Published private(set) var attachedSlots: Set<UUID> = []

    /// Held while a pairing exists and the fleet is listening; see `refreshSleepAssertion`.
    private var sleepAssertion: (any NSObjectProtocol)?

    /// Which session each live connection is looking at.
    private var viewingByClient: [UUID: UUID] = [:]

    /// How many phone connections are attached, as of the last `onAttachedSlotsChanged` to
    /// reach main. The prompt log's client count: `server.attachedCount` is confined to
    /// `socketQueue`, and the log is written on main, in step with the events it describes.
    private var attachedPhoneCount = 0

    /// Sessions some phone currently has open. Drives the sidebar's presence badge.
    @Published private(set) var phoneActiveSessions: Set<UUID> = []

    private static let logger = Logger(
        subsystem: "dev.flightdeck.FlightDeck", category: "fleet"
    )

    /// Where both socket servers run: every handshake, frame, `hello` and broadcast.
    ///
    /// **Not the main queue, because the main queue is not always there.** It also runs every
    /// per-session poll for every open tab, and once macOS lowers the app's priority — the
    /// display asleep, or another app in front — those polls stop fitting. Measured 2026-10-14
    /// with 65 sessions open: `flightdeck ls` stalls of 9–44s, a median of 816ms against 50ms
    /// that morning, and a phone that reconnects has 8s (`FleetConnector.raceTimeout`) to
    /// finish its handshake and get its `hello` answered before it gives up and backs off. So
    /// the socket work runs here, a `hello` is answered here from `socketLog` without touching
    /// the main thread, and only commands and requests — which read and change the store —
    /// hop to main, replying back here when they are done.
    ///
    /// Serial, so the confinement `FleetSocketServer` asserts holds, and so a `hello` and a
    /// broadcast cannot interleave: a phone is handed the log up to some sequence, and every
    /// broadcast queued after that point reaches it after its `hello` answer.
    nonisolated static let socketQueue = DispatchQueue(
        label: "dev.flightdeck.fleet-socket", qos: .userInitiated
    )

    private let store: SessionStore
    private let preferences: PreferencesStore
    private let armer: PairingArmer
    private let server: FleetSocketServer
    /// The local control socket's server (`flightdeck`). Its own instance, never `server`:
    /// every arm, expiry and revocation reloads the phone's keys with `server.stop()` and a
    /// fresh `start`, which cancels every connection that server holds — a CLI tailing a tab
    /// would be dropped each time a phone was paired.
    private let localServer = FleetSocketServer(queue: FleetService.socketQueue)
    /// The key each tab's `FLIGHT_DECK_CALLER` token is minted and verified under. Injected so
    /// a test can mint a token without reading or writing the real defaults; `FlightDeckApp`
    /// copies it onto `SessionStore.controlSecret` so tabs carry tokens this service accepts.
    let controlSecret: Data
    /// The scope a local caller is judged at. A closure rather than a stored level so a change
    /// in Settings applies to the next command without restarting the socket, and so tests can
    /// pin a level without touching `UserDefaults`.
    var scopeLevel: () -> ControlScopeLevel = { ControlScope.level() }
    /// How far a tab's agent reaches into Flight Control, read fresh for the same reason.
    var flightControlLevel: () -> FlightControlScopeLevel = { ControlScope.flightControlLevel() }
    private let replicator: FleetReplicator
    /// The socket queue's copy of `replicator.log`, kept in step batch by batch from
    /// `onEvents` and replaced whole on `onResync`. What a `hello` is answered from — see
    /// `socketQueue`.
    private let socketLog: SocketLog
    /// Answers history requests. Held here rather than built per request because it holds the
    /// store, and because there is exactly one of it — a request carries its own session id,
    /// so nothing about it is per-connection.
    private let timeline: TimelineService
    private let files: FileReadService
    private let images: PromptImageService
    /// Receives a phone's `client.lostMessage` reports. A `var` so a test can substitute the
    /// seams that open a tab and write a file; nothing in the app reassigns it.
    var lostMessages: LostMessageService
    /// Carries out a phone's answer to a blocked dialog. Held here rather than built per
    /// command for the reason `timeline` is: it holds the store, and there is exactly one of
    /// it — a command carries its own session id, so nothing about it is per-connection.
    private let prompts: PromptService
    /// Finds, describes and acts on plan gates. Also assigned to `store.planGates`, which is
    /// the single instance every `FleetProjection` call site reads — the oracle snapshot
    /// below included — so a gate can never be present in one and absent in the other.
    private let planGates: PlanGateService
    /// Answers `tower.request`. Built on first use, so a Mac nobody talks to the tower on never
    /// holds an executor watching the fleet. Over the same `prompts` and `planGates` a phone's
    /// own answers go through, so a spoken "allow it" is judged exactly as a tap is.
    private var builtTower: TowerService?
    var tower: TowerService {
        if let builtTower { return builtTower }
        let port = StoreTowerFleetPort(store: store, prompts: prompts, planGates: planGates)
        let made = TowerService(
            port: port,
            lookups: TowerLookups(store: store, view: { [weak port] in port?.view() ?? TowerFleetView(sessions: []) }),
            makeModel: { [weak self] in self?.makeTowerModel() ?? Self.defaultTowerModel() },
            selected: { [weak store] in store?.selectedSessionID })
        builtTower = made
        return made
    }
    /// The tower's model for one request, read from Settings each time so a change applies to
    /// the next request. The default is Haiku, handing over to Sonnet at low effort on an error
    /// or after six seconds.
    lazy var makeTowerModel: () -> TowerModel = { [weak self] in
        guard let self else { return Self.defaultTowerModel() }
        let store = self.store
        return TowerSettings.modelFactory(preferences: self.preferences, runner: SystemHeadlessRunner(),
                                          available: { store.intakeService.detectedModels })()
    }

    static func defaultTowerModel() -> TowerModel {
        let runner = SystemHeadlessRunner()
        return FallbackTowerModel(
            primary: ClaudeTowerModel(model: "claude-haiku-5-5", effort: nil, runner: runner),
            secondary: ClaudeTowerModel(model: "claude-sonnet-5-5", effort: "low", runner: runner),
            clock: ContinuousClock())
    }

    /// The app is quitting. Prompts the tower holds for a busy session live only in memory: the
    /// log counts them, and each is put on the executor's `news`, which nothing reads until the
    /// phone plan speaks it.
    func shutdownTower() { builtTower?.shutdown() }

    /// Starts swarms for `swarm.start` and reads the launch options for `swarm.options` (built on
    /// first use: the swarm service is, and its token memory has to outlive one command).
    private lazy var swarmStarter = store.swarmWireStarter()
    /// Records what this Mac decides about each session's dialog and what it pushes about it.
    /// Observability only — it reads the store and the frames already sent, and changes
    /// nothing. See `PromptLifecycleObserver` for why the push side needs its own witness.
    private let promptLifecycle: PromptLifecycleObserver
    /// The paired hosts `flightdeck host …` reads. Optional only so the many fleet tests that
    /// never touch a host need not build a registry; the app always passes one, and a nil
    /// here answers `hosts_unavailable` rather than an empty list that would claim no host
    /// is paired.
    let hosts: HostService?
    /// `host.changed` events for `hosts`; nil without one.
    private var hostEvents: HostEventRelay?
    /// Answers `delegate.*` and `recipe.*` (spec §5). Set by the app once its host links are
    /// wired (task C8); nil answers `not_implemented`, which is what every fleet test without
    /// one and any build that predates the wiring wants.
    var delegation: DelegationService?
    /// Answers `infra.*` (cloud infra hosts). Set by the app once it builds the service
    /// (Task 18); nil answers `infra_unavailable`, for `delegation`'s reason.
    var infra: InfraService?
    /// Keeps each session's cloud summary on the wire (`session.cloud`); held here because the
    /// fleet is what that summary is for, and nothing else owns it.
    var cloudMonitor: SessionCloudMonitor?
    /// Injectable for hermetic loopback tests; the production instance is built in startLocal.
    var peerMessaging: PeerMessagingService? {
        didSet {
            store.appNotice = peerMessaging.map { service in
                { [weak service] tab, text in await service?.notify(tab: tab, text: text) ?? false }
            }
        }
    }
    var canvas: CanvasControl?
    private(set) var boundPort: NWEndpoint.Port?
    /// The window's own listener, and the port it is on. Both are `nil` whenever no window is
    /// open, which is invariant 2 stated as a field rather than as a comment.
    private let pairing = PairingListener()
    private(set) var pairingPort: NWEndpoint.Port?
    /// Cancelled and replaced by every `scheduleExpiry`, so re-arming or an early cancel
    /// never leaves a stale timer racing the current window.
    private var expiryTask: Task<Void, Never>?
    /// Whether `start()` has already run the launch-time reconciliation below. Guards it to
    /// exactly the first call: every later call is a key rotation from `reloadKeys()`
    /// (arm, expiry, revocation), and one of those — `arm()` itself — persists a fresh
    /// provisional device and then calls `start()` before returning. Reconciling on every
    /// call would revoke the device the user just armed for.
    private var hasReconciledAtLaunch = false

    /// The Bonjour instance name this Mac advertises under, and the name the phone stores so
    /// it can prefer the Mac it paired with.
    ///
    /// Sanitized and suffixed rather than used raw: a Bonjour instance name cannot carry
    /// arbitrary characters (an apostrophe in "Dana's MacBook" is enough), and two Macs whose
    /// owners both left the default name would otherwise advertise identically — a phone
    /// would then race a machine that will refuse its key. The suffix comes from a stable
    /// per-install id so it survives relaunches.
    let serviceName: String

    /// The most recently constructed service.
    ///
    /// A fallback for `AppDelegate`, the same seam `SessionStore.current` is — see that
    /// property's doc comment. `AppDelegate` builds the search index and its backfill well
    /// after `FleetService` is constructed (`startSearch` runs off `.flightDeckStoreReady`,
    /// which `FlightDeckApp`'s `@StateObject` autoclosures reach independently), so there is
    /// no construction-time seam to inject a progress provider through; this is how the
    /// backfill's progress reaches `indexingProgress` below. Weak so this service's lifetime
    /// is still owned by the `@StateObject` that holds it.
    static weak var current: FleetService?

    /// How far the Mac's search backfill has got, or `nil` when none is running. Set by
    /// `AppDelegate` from the same closure that drives `SearchModel.indexingProgressChanged`
    /// — see `SearchIndexBuilder.build`'s `progress` callback. Read by the `.search` request
    /// handler to populate `WireSearchHits.indexing`, so a phone searching mid-backfill sees
    /// why its results are partial instead of a silent undercount.
    var indexingProgress: SearchIndexBuilder.Progress?

    init(
        store: SessionStore, preferences: PreferencesStore, armer: PairingArmer,
        hosts: HostService? = nil, controlSecret: Data = ControlEnvironment.secret()
    ) {
        self.store = store
        self.hosts = hosts
        self.controlSecret = controlSecret
        self.preferences = preferences
        self.armer = armer
        self.server = FleetSocketServer(queue: Self.socketQueue)
        // The three closures are the production wiring for the test seams `PlanGateService`
        // declares. `callID` re-derives the open `ExitPlanMode` call from a transcript tail —
        // `PromptService`'s own read, sized the same — through `ClaudeOpenPlanGate`, which
        // (unlike `ClaudeOpenCall`/`OpenPrompt.find`) does not gate on `waiting`: gating on it
        // is exactly the defect a plan gate exists to fix, since claude reports `busy` while
        // one is open.
        let planGates = PlanGateService(
            callID: { [weak store] session in
                guard let store,
                      case .file(.claude, let url) = store.timelineSource(of: session)
                else { return nil }
                // Widened, the way `PromptService.openPrompt` widens: a fixed window lost a
                // live gate to bookkeeping and queued-message lines — see
                // `ClaudeOpenPlanGate.find(tail:)`. Off the main actor, and memoized by
                // `PlanGateService` against `transcriptStamp`.
                return await ClaudeOpenPlanGate.find(url: url)
            },
            pid: { [weak store] session in store?.claudePID(of: session) },
            sessions: { [weak store] in store?.allSessionIDs() ?? [] }
        )
        planGates.transcriptStamp = { [weak store] session in
            guard let store,
                  case .file(.claude, let url) = store.timelineSource(of: session)
            else { return nil }
            return ClaudeOpenPlanGate.Stamp(of: url)
        }
        planGates.grokTranscript = { [weak store] session in
            guard let store, case .file(.grok, let url) = store.timelineSource(of: session) else { return nil }
            return url
        }
        planGates.grokDrive = { [weak store] session, action in
            guard let injector = store?.planInjector(for: session) else { return .failure("unknown_session") }
            return await GrokPlanDriver(injector: injector).perform(action)
        }
        self.planGates = planGates
        self.replicator = FleetReplicator { [weak store] in
            guard let store else { return .empty }
            return FleetProjection.snapshot(of: store, planGates: planGates)
        }
        self.socketLog = SocketLog(replicator.log)
        self.timeline = TimelineService(store: store)
        self.files = FileReadService(store: store)
        self.images = PromptImageService(store: store)
        self.lostMessages = LostMessageService.live(store: store)
        let prompts = PromptService(store: store)
        self.prompts = prompts
        // Built on the same `PromptService`, deliberately: what the log says is open has to be
        // the same call an answer is judged against, which means one object over one transcript.
        self.promptLifecycle = PromptLifecycleObserver(store: store, prompts: prompts)
        self.serviceName = Self.derivedServiceName(preferences: preferences)
        // Selecting: the folder is chosen at the desk, by the person who then sees the tab.
        self.chooseTeleportCheckout = { [weak store] plan in
            Task { @MainActor in
                guard let store else { return }
                TeleportCheckoutPicker.choose(for: plan, store: store, selecting: true)
            }
        }
        store.replicator = replicator
        // The single live instance every `FleetProjection` call site reads — see the
        // `planGates` doc comment above.
        store.planGates = planGates
        // The same `PromptService` again, and that is the point: what this Mac *pushes* as the
        // open dialog and what it *refuses an answer against* are now one object reading one
        // transcript. Two would be two opinions, and a phone told one thing and judged by
        // another is the failure this field exists to close.
        //
        // **One closure, not the two this used to be** (`openPromptCallReader` for the call id,
        // `openPromptProbe` for `checkStuckPrompts`'s refusal code) — see `openPromptProbe`'s
        // own doc on `SessionStore` for why splitting them cost every `waiting` tab a second
        // transcript-tail read a tick. `.map(\.callID)` is the only shaping this needs:
        // `derivedOpenPromptCalls` reads the `Result` itself for the refusal code. Through
        // `polledOpenPrompt`, which keeps the agent-first gate `pushedOpenPrompt`'s own doc
        // requires of a caller on a schedule — never `openPrompt`, which resolves and memoizes
        // the agent's adapter (a whole `CodexStack`, for codex) on every poll rather than once.
        //
        // `[weak prompts]` is required for the same reason `PlanGateService`'s closures above
        // capture `store` weakly: `FleetService` already holds `prompts` strongly, and a strong
        // capture here would be the second half of a cycle back through `store`.
        //
        // `polledOpenPrompt` rather than `pushedOpenPrompt`: a tick must never wait on a widened
        // read, so a miss that needs one comes back nil ("not known yet") and the answer
        // arrives through `onPolledSettled`, which recommits without waiting for a tick.
        store.openPromptProbe = { [weak prompts] id in
            prompts?.polledOpenPrompt(inSession: id)?.map(\.callID)
        }
        store.openPromptAgentProbe = { [weak prompts] id in
            prompts?.openPromptAgent(inSession: id)
        }
        // The words of the dialog just probed, for an agent whose phone cannot derive them
        // (gemini) — see `WireOpenPrompt`. Same object, same derivation, so the id pushed and
        // the words pushed beside it cannot disagree.
        store.openPromptOfferProbe = { [weak prompts] id in
            prompts?.offeredOpenPrompt(inSession: id)
        }
        prompts.onPolledSettled = { [weak store] in store?.recommitStatuses() }
        store.openPromptProbeInline = { [weak prompts] id in
            prompts?.pushedOpenPrompt(inSession: id).map(\.callID)
        }
        // The same two services again: the gate judges the reply a phone would show, and answers a
        // dialog through the checks a phone's tap goes through.
        let guideSeams = StoreGuideGateSeams(store: store, prompts: prompts, timeline: timeline)
        store.guideGate = GuideGate(seams: guideSeams)
        store.guideStages.seams = guideSeams
        store.guideStages.onChange = { [weak store] in store?.briefConfirms.stagesChanged() }
        store.syncGuideStages()
        wireHandlers()
        // After the replicator is installed and `onEvents` wired, so the first refresh's
        // events (a project with Flight Control on) reach the sockets and the replay ring.
        store.startIntakeSummaries()
        store.startSwarmSummaries()
        if let hosts {
            hostEvents = HostEventRelay(hosts: hosts) { [weak replicator] in replicator?.record($0) }
        }
        Self.current = self
    }

    /// The rows of one project's New Session menu, or nil when there is no such project.
    ///
    /// Built from `NewSessionAffordance.menu(agents:preferences:resolved:)` — the same call the
    /// sidebar makes, with the same arguments — so the two menus cannot disagree.
    private func newSessionOptions(for project: UUID) -> WireNewSessionOptions? {
        guard let path = store.projectPath(project) else { return nil }
        let rows = NewSessionOptionsProjection.rows(for: menuEntries(forProjectAt: path)) {
            preferences.account(id: $0)?.displayName
        }
        // An empty answer is a real answer: every agent was omitted for having no live
        // account. The phone greys its `+` out rather than offering a row that cannot launch.
        return WireNewSessionOptions(project: project, options: rows)
    }

    private func menuEntries(forProjectAt path: String) -> [NewSessionAffordance.MenuEntry] {
        let agents = preferences.agentOrder(forProject: path)
        return NewSessionAffordance.menu(
            agents: agents, preferences: preferences.preferences,
            resolved: preferences.resolvedAccounts(for: agents, project: path),
            pools: preferences.assignedPoolLabels(for: agents, project: path)
        )
    }

    /// Projects currently in the sidebar. `SearchCandidates.build` filters a phone's own
    /// name matches to this same set, for the same reason: a historical conversation whose
    /// project has since left the sidebar is a match the Mac cannot honour without silently
    /// re-adding the project the user removed.
    private func openProjectPaths() -> [String] { store.repos.map(\.url.path) }

    /// The whole catalogue of conversations the Mac's index has a name for, filtered to
    /// `openProjectPaths()`, plus every cloud session `SearchCandidates.cloudRow` shows —
    /// unfiltered, as on the desk — plus every open tab's transcript recency — see
    /// `WireConversationCatalogue`'s doc comment for why recency travels here rather than on
    /// `WireSession`.
    ///
    /// Reads `store.searchIndex` rather than holding a second reference to it: `AppDelegate`
    /// opens the one `SQLiteSearchIndex` for the process and hands it to `SessionStore` so
    /// `ClaudeRuntime` can report live text into it — see `SessionStore.searchIndex`'s doc
    /// comment. Building a second `SQLiteSearchIndex` here, on the same file, would be a
    /// second writer; reading the store's is the same seam `SearchCandidates.build` and
    /// `AppDelegate.presentSearch` already use.
    ///
    /// `nil` — never an empty catalogue — when there is no index to read, or reading it threw:
    /// `AppDelegate.presentSearch`'s `try? SQLiteSearchIndex(at:)` can leave `store.searchIndex`
    /// nil for the life of the process, and collapsing that into "no history" here would be the
    /// same quiet lie §9 forbids on `.search`, just for the name half instead of the transcript
    /// half. The caller turns `nil` into `err(index_unavailable)`.
    private func conversationCatalogue() -> WireConversationCatalogue? {
        guard let index = store.searchIndex else { return nil }
        guard let known = try? index.conversationNames() else { return nil }
        // A failed cloud read costs the cloud rows, not the whole catalogue.
        let cloud = (try? index.cloudSessions()) ?? []
        let open = Set(openProjectPaths())
        // `conversationNames()` lists cloud sessions too; they come from `cloud` instead, with
        // their flags, so they are dropped from the local half here exactly as on the desk.
        let cloudIDs = Set(cloud.map(\.summary.id.rawValue))
        // Dates every local conversation and tab, from wherever its transcript actually lives
        // — see `SearchIndex.conversationActivity()`. The phone reads a local conversation's
        // `updatedAt` as its recency exactly as it does a cloud one's.
        let activity = (try? index.conversationActivity()) ?? [:]
        let local = known
            .filter { !cloudIDs.contains($0.key) && open.contains($0.value.projectPath) }
            .map { WireConversation(
                id: $0.key, name: $0.value.name, projectPath: $0.value.projectPath,
                agent: $0.value.agent, updatedAt: activity[$0.key]
            ) }
        let sessionConversations = Self.sessionConversations(store.repos.flatMap(\.sessions))
        // The same visibility the desk judges by: a tab pinned to the linked conversation, or
        // an indexed one in an open project — the local half's own filter, just above.
        let visibleLocally = SearchCandidates.hasVisibleLocalRow(
            conversations: known, openProjects: open,
            openConversations: Set(sessionConversations.values)
        )
        let remote = cloud
            .filter { SearchCandidates.cloudRow($0, hasVisibleLocalRow: visibleLocally) != .hidden }
            .map { stored in WireConversation(
                id: stored.summary.id.rawValue, name: stored.summary.displayTitle,
                projectPath: stored.projectPath ?? "", agent: AgentID.claude.rawValue,
                origin: .cloud, repo: stored.summary.repo, branch: stored.summary.branch,
                cloudState: stored.summary.state.rawValue, updatedAt: stored.summary.updatedAt
            ) }
        let conversations = (local + remote).sorted { $0.id < $1.id }
        let sessionActivity = Dictionary(
            store.repos.flatMap(\.sessions).map { session in
                let conversation = session.pinnedConversationID.uuidString.lowercased()
                return (session.id.uuidString, activity[conversation] ?? transcriptModified(session))
            },
            uniquingKeysWith: { first, _ in first }
        )
        return WireConversationCatalogue(
            conversations: conversations, sessionActivity: sessionActivity,
            sessionConversations: sessionConversations
        )
    }

    /// Each tab's pinned conversation, keyed the way `WireConversationCatalogue` keys it.
    /// Lowercased to match the index, exactly as `SearchCandidates.build` claims by on the desk.
    static func sessionConversations(_ sessions: [Session]) -> [String: String] {
        Dictionary(
            sessions.map { ($0.id.uuidString, $0.pinnedConversationID.uuidString.lowercased()) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    /// A live tab's transcript modification date, read the same way
    /// `AppDelegate.presentSearch` reads it for `SearchCandidates.build` — a syscall, not a
    /// read of file content, so there is nothing here worth hopping off this actor for.
    private func transcriptModified(_ session: Session) -> Date {
        let url = ClaudeSession.transcriptURL(
            sessionID: session.pinnedConversationID, workingDirectory: session.transcriptDirectory
        )
        return (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate ?? .distantPast
    }

    /// Why `FleetService.openConversation` below could not open one.
    enum OpenConversationFailure: Error {
        /// `conversationID` is neither a UUID nor a cloud session the index holds — nothing
        /// `SearchActivation.plan`, or `SessionStore.openConversation`'s pinning, could ever
        /// act on. Wire code: `unknown_conversation`.
        case unknownConversation
        /// A well-formed conversation id whose launch `SessionStore.openConversation` itself
        /// refused — a dangling or relocated account, the two `AgentLaunchError` cases
        /// `launchAccount` documents — or a teleport that failed, with its reason. Wire code:
        /// `launch_failed`.
        case launchFailed(String? = nil)
        /// A cloud session with no repository to teleport into. Wire code: `no_repository`.
        case noRepository
        /// The account owning a cloud session is not signed in here. `account_unavailable`.
        case accountUnavailable
        /// No checkout matched; the Mac's user has been asked to choose one. `needs_mac`.
        case needsMac
        /// No checkout matched and the request may not ask the Mac's user. `needs_checkout`;
        /// the message is the session's repo (`owner/name`), so the client can name it.
        case needsCheckout(repo: String)

        var code: String {
            switch self {
            case .unknownConversation: "unknown_conversation"
            case .launchFailed: "launch_failed"
            case .noRepository: "no_repository"
            case .accountUnavailable: "account_unavailable"
            case .needsMac: "needs_mac"
            case .needsCheckout: "needs_checkout"
            }
        }

        var message: String? {
            switch self {
            case .launchFailed(let message): message
            case .needsCheckout(let repo): repo
            default: nil
            }
        }

        /// A `SearchActivation` refusal, as the code a client can act on.
        init(refusal message: String) {
            switch message {
            case SearchActivation.noRepository: self = .noRepository
            case SearchActivation.accountNotSignedIn: self = .accountUnavailable
            case SearchActivation.cloudSessionGone: self = .unknownConversation
            default: self = .launchFailed(message)
            }
        }
    }

    /// Asks the Mac's user to choose a checkout for a teleport no checkout matched. A seam so a
    /// test never puts an `NSOpenPanel` on screen; production runs `TeleportCheckoutPicker` on
    /// the next main-actor turn, after the `needs_mac` reply has gone out.
    var chooseTeleportCheckout: (TeleportPlan) -> Void = { _ in }

    /// The main checkout a request's `projectPath` belongs to (see
    /// `CheckoutRegistry.mainCheckout(for:git:)`), so a worktree or subfolder is never where a
    /// teleport worktree is added from. A seam so a test runs no git.
    var mainCheckout: (String) async -> String = { path in
        await Task.detached { CheckoutRegistry.mainCheckout(for: path, git: ShellGitRemoteReader()) }.value
    }

    /// Resumes — or selects — conversation `conversationID` from project `projectPath`, over
    /// the same seam the desktop's ⌘K Return and the search panel's `onSelect` already use:
    /// build a `SearchResult`, hand it to `SearchActivation.plan` for the select-vs-resume
    /// decision, then let `SessionStore.openConversation` act on the plan. Nothing about
    /// select-vs-resume, or which agent and directory to resume into, is reimplemented here —
    /// `conversationNames()` and `transcriptLocation(forConversation:)` are the same corpus
    /// walk the desk's own search reads, so a conversation resumes identically from either.
    ///
    /// Reads `SessionStore.openConversation`'s return value directly rather than
    /// `store.selectedSessionID` afterward — the earlier shape here read that property, and on
    /// `SessionStore.openConversation`'s `launchAccount`-failure branch (a dangling or
    /// relocated account; see its own doc comment) that call returns having filed nothing and
    /// changed no selection, so the property still named whatever tab was selected *before*
    /// this request — a confident `.session(cid:, id)` reply naming an unrelated conversation.
    /// `SessionStore.openConversation` now returns the id it actually opened or selected, `nil`
    /// on every path that filed nothing, which is what makes that failure mode unrepresentable
    /// here rather than merely untested.
    func openConversation(
        conversationID: String, projectPath: String, selecting: Bool = false
    ) -> Result<UUID, OpenConversationFailure> {
        guard UUID(uuidString: conversationID) != nil else { return .failure(.unknownConversation) }
        let known = (try? store.searchIndex?.conversationNames()) ?? [:]
        let title = known[conversationID]?.name ?? conversationID
        // Empty means unknown, the same rule `SessionStore.openConversation` already applies
        // for the desk — one fallback rule for both callers, not a second one invented here
        // for the phone.
        let location = try? store.searchIndex?.transcriptLocation(forConversation: conversationID)
        let result = SearchResult(
            id: "conversation:\(conversationID)",
            kind: .conversation(conversationID),
            title: title,
            projectName: URL(fileURLWithPath: projectPath).lastPathComponent,
            projectPath: projectPath,
            tier: .transcript,
            recency: .distantPast,
            highlightedRanges: [],
            snippet: nil,
            conversationID: conversationID,
            // From `transcriptLocation`, not `conversationNames()`: a naming pass leaves the
            // `conversation` table unwritten for a conversation it could not name (an
            // `exec`-provenance codex rollout, say), while `transcriptLocation`'s `source` row
            // is written for every ingested message regardless — reading `agent` off the
            // table that can be silently absent would let the phone resume claude on a
            // conversation the desk resumes as codex.
            agent: location?.agent ?? known[conversationID]?.agent ?? "claude",
            workingDirectory: location?.workingDirectory ?? "",
            transcriptPath: location?.transcriptPath ?? ""
        )
        // `selecting` is false for a client request, and under the client-selection rule
        // (see `SessionStore.select(_:selecting:)`) a phone's `search.open` must not move the
        // desk's selection off whatever is on screen.
        guard let id = store.openConversation(
            store.searchActivation(for: result), directoryExists: store.teleportWorktreeExists, selecting: selecting
        ) else {
            return .failure(.launchFailed())
        }
        return .success(id)
    }

    /// Opens cloud session `cloudID` the way ⌘K Return does on the desk — select its teleport
    /// tab, resume its current local copy, or teleport it — planned by the same
    /// `SessionStore.searchActivation`, from the same row `SearchCandidates` builds.
    ///
    /// The checkout: a non-empty `projectPath` from the request, else the one the index
    /// matched; with neither, the Mac's user chooses one when `allowPicker` (`needs_mac`),
    /// and otherwise the request is refused with `needs_checkout`.
    private func openCloudConversation(
        cloudID: String, projectPath: String, allowPicker: Bool
    ) async -> Result<UUID, OpenConversationFailure> {
        guard let stored = store.storedCloudSession(cloudID) else { return .failure(.unknownConversation) }
        let activation = store.searchActivation(for: .cloud(stored, listedOwners: store.cloudOwnersListed))
        let checkout = projectPath.isEmpty ? nil : await mainCheckout(projectPath)
        switch await store.activate(activation, checkout: checkout, selecting: false) {
        case .opened(let id): return .success(id)
        case .notOpened: return .failure(.launchFailed())
        case .refused(let message): return .failure(OpenConversationFailure(refusal: message))
        case .needsCheckout(let plan):
            guard allowPicker else { return .failure(.needsCheckout(repo: plan.repo)) }
            chooseTeleportCheckout(plan)
            return .failure(.needsMac)
        case .teleportFailed(.accountUnavailable): return .failure(.accountUnavailable)
        case .teleportFailed(let failure): return .failure(.launchFailed(SessionStore.message(for: failure)))
        }
    }

    private static func derivedServiceName(preferences: PreferencesStore) -> String {
        let raw = Host.current().localizedName ?? "Mac"
        let cleaned = raw.unicodeScalars
            .map { CharacterSet.alphanumerics.contains($0) ? Character($0) : "-" }
            .reduce(into: "") { $0.append($1) }
        let trimmed = cleaned.prefix(24).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return "\(trimmed.isEmpty ? "flightdeck" : trimmed.lowercased())-\(preferences.installSuffix)"
    }

    /// Everything the socket calls back into. One method so the initializer reads as
    /// "own these three things, then connect them", rather than as forty lines of closures.
    private func wireHandlers() {
        // The rule on `closePairingListener()`, wired: the armer fires this from the one place
        // it clears `pending`, so cancel, expiry and a claimed slot all close the listener
        // without any of them naming it. This is the only thing that closes the window on the
        // QR path — a phone that scanned the code never touches the pairing listener, so
        // `armer.claim` is the sole witness that pairing finished.
        armer.onWindowClosed = { [weak self] in self?.closePairingListener() }
        let server = self.server, localServer = self.localServer, socketLog = self.socketLog
        let queue = Self.socketQueue
        let phoneReads = PhoneReads(facts: store.phoneReadFacts, reader: timeline.reader)
        replicator.onEvents = { [weak self] batch in
            guard let self else { return }
            // A delivery can synchronously emit promptTyped. Defer it until this batch has
            // been queued to the sockets or a nested newer sequence overtakes its parent.
            DispatchQueue.main.async { [weak self] in self?.peerMessaging?.observe(batch) }
            // The tower hears whether a prompt it said it "passed along" was typed or expired in
            // the queue: the expiry is told to the person at the next reply. Read from the same
            // batches the phones get, so the store needs no hook of its own. Only once built:
            // a tower nobody has used sent nothing to watch.
            DispatchQueue.main.async { [weak self] in self?.builtTower?.executor.observe(batch.map(\.event)) }
            // A closed tab takes its services down with it (§6.2): nothing should keep a port
            // forwarded for a session that no longer exists.
            for entry in batch {
                switch entry.event {
                case .sessionRemoved(let id):
                    self.delegation?.sessionClosed(id)
                    self.store.withdrawOrphanedBriefs()
                case .projectRemoved:
                    self.store.withdrawOrphanedBriefs()
                default: break
                }
            }
            // Logged and sent in one block on the socket queue, so a `hello` answered there
            // sees either the whole batch in the log it hands out or none of it and the
            // broadcast after — never both, and never neither. See `socketQueue`.
            queue.async {
                socketLog.log.apply(batch)
                for entry in batch {
                    let needed = Self.requiredCapability(for: entry.event)
                    server.broadcast(.event(seq: entry.seq, entry.event), requiring: needed, adapt: Self.adapted)
                    localServer.broadcast(.event(seq: entry.seq, entry.event), requiring: needed, adapt: Self.adapted)
                }
            }
            // Recorded here, in step with the store, once the sends are queued: the sends are
            // ordered behind every earlier batch on the socket queue, so a record that says a
            // closure was pushed describes a frame that is on its way, in order. The count is
            // the last one main heard — see `attachedPhoneCount`.
            self.promptLifecycle.observe(batch, clients: self.attachedPhoneCount)
        }
        replicator.onResync = { log in queue.async { socketLog.log = log } }
        // Both servers share one set of handlers: the local control socket speaks the phone's
        // protocol verbatim, and a second copy of these bodies would be a second opinion about
        // what a command does. What differs for a local caller — no presence, no resume
        // observation, a scope check — is decided inside the handlers off `isLocal`.
        //
        // Every handler is called on `socketQueue`. A `hello` is answered there outright;
        // commands and requests hop to main, where the store lives, and their `reply` is
        // carried back to `socketQueue`, where `FleetSocketServer` requires it. A phone's
        // `file.read` and `timeline.page` try `PhoneReads` first and hop only when it cannot
        // answer. A local caller's never do: its scope check needs the store.
        //
        // `localServer.onAttachedSlotsChanged` is deliberately NOT wired: attached slots, the
        // sleep assertion and presence pruning are all about paired phones, and a CLI
        // connection has no slot to report.
        for server in [server, localServer] {
            server.onHello = { [weak self] attachment, lastSeq in
                let answer = socketLog.resumeFrames(
                    from: lastSeq, epoch: attachment.epoch, caps: attachment.caps
                )
                // A local caller is not a phone that was away, so there is no attachment to
                // file and no stale card for the resume record to explain — filing one would
                // log a resume no phone ever made.
                if !attachment.isLocal {
                    let clients = server.attachedCount
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self else { return }
                            self.noteAttached(attachment)
                            // A phone that was away across a dialog closing learns about it
                            // from this answer and from nothing later, so what it was handed
                            // is the other half of any stale-card question — see
                            // `PromptLifecycleObserver.observeResume`.
                            self.promptLifecycle.observeResume(
                                lastSeq: lastSeq, frames: answer, clients: clients
                            )
                        }
                    }
                }
                return Self.deliverable(answer, caps: attachment.caps)
            }
            server.onCommand = { [weak self] client, cid, command, reply in
                let reply = Self.onSocketQueue(reply)
                let asked = DispatchTime.now()
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self else { return reply(.err(cid: cid, code: "stopped")) }
                        if !client.isLocal { Self.noteMainWait(command, since: asked) }
                        self.handleCommand(client, cid, command, reply)
                    }
                }
            }
            server.onRequest = { [weak self] client, cid, request, reply in
                // Each reply as this peer can read it (`adapted`).
                let send = Self.onSocketQueue(reply), caps = client.caps
                let reply: (ServerFrame) -> Void = { send(Self.adapted($0, caps: caps)) }
                // Taken here, synchronously inside `onRequest`, the only place it is valid.
                let cancellation = Self.onMainQueue(server.replyCancellation(for: client, cid: cid))
                let askMain = {
                    let asked = DispatchTime.now()
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self else { return reply(.err(cid: cid, code: "stopped")) }
                            if !client.isLocal { Self.noteMainWait(request, since: asked) }
                            self.handleRequest(client, cid, request, cancellation: cancellation, reply)
                        }
                    }
                }
                guard !client.isLocal, PhoneReads.serves(request) else { return askMain() }
                // Off the socket queue too: a read or an image decode there would hold up
                // every other frame.
                DispatchQueue.global(qos: .userInitiated).async {
                    if let frame = phoneReads.answer(request, cid: cid) { reply(frame) } else { askMain() }
                }
            }
        }
        server.onAttachedSlotsChanged = { [weak self] slots in
            // Read here, on the socket queue, where `attachments` is confined, and carried to
            // main with `slots`, so the two still describe the same instant when they land.
            let live = Set(server.attachments.map(\.id))
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // Assigned directly, not merged: `slots` is already the server's full,
                    // authoritative attached set at this instant, so keeping our own copy in
                    // sync by patching it per-event is exactly the stale-count bug this signal
                    // shape replaces.
                    self.attachedSlots = slots
                    self.attachedPhoneCount = live.count
                    self.refreshSleepAssertion()
                    // A phone that vanished mid-session never sends `viewing(nil)`, so presence
                    // is pruned from the authoritative attached set rather than trusted to clean
                    // up after itself — otherwise a badge glows for a phone that is gone.
                    //
                    // **Per client, not all-or-nothing, and `attachments` rather than `slots`
                    // is what makes that possible.** This was `if slots.isEmpty { removeAll() }`,
                    // which only ever fired when the LAST phone detached — so a client that
                    // went away while any other was still attached left its entry behind
                    // forever. An ordinary single-phone wake with a clean teardown does not hit
                    // this: `FleetModel.connect()` stops the old connector before dialling the
                    // new one, so `slots` genuinely does pass through empty and the old prune
                    // fired. The bug is with a second phone attached, or simply with the new
                    // connection landing before the old one is reaped — either way `slots`
                    // never passes through empty, so the Mac kept a viewer that no longer
                    // existed and drew the badge for it.
                    //
                    // `slots` is the wrong key to prune on even now: a slot is the paired
                    // DEVICE, and two connections from one device — precisely what a reconnect
                    // produces for the moment they overlap — share one. `viewingByClient` is
                    // keyed by connection id, and `attachments` is the server's live set of
                    // those (`FleetSocketServer.attachments`), so the two line up exactly.
                    let kept = self.viewingByClient.filter { live.contains($0.key) }
                    if kept.count != self.viewingByClient.count {
                        self.viewingByClient = kept
                        self.publishPhonePresence()
                    }
                }
            }
        }
    }

    /// A wait for main long enough for a person holding the phone to notice.
    nonisolated static let slowMainWait = 250

    /// The line for a phone request or command that waited `milliseconds` to reach main, or nil
    /// under the threshold. The case's name only: its values are paths, prompts and titles.
    nonisolated static func mainWaitReport(_ message: Any, milliseconds: Int) -> String? {
        guard milliseconds > slowMainWait else { return nil }
        let op = Mirror(reflecting: message).children.first?.label ?? String(describing: message)
        return "check=main_wait op=\(op) ms=\(milliseconds)"
    }

    nonisolated private static func noteMainWait(_ message: Any, since asked: DispatchTime) {
        let milliseconds = Int((DispatchTime.now().uptimeNanoseconds - asked.uptimeNanoseconds) / 1_000_000)
        if let report = mainWaitReport(message, milliseconds: milliseconds) {
            logger.notice("\(report, privacy: .public)")
        }
    }

    /// `reply`, made callable from main: `FleetSocketServer` asserts every reply lands on
    /// `socketQueue`. Order is kept — a stream's frames are queued in the order they were sent.
    nonisolated private static func onSocketQueue(
        _ reply: @escaping (ServerFrame) -> Void
    ) -> (ServerFrame) -> Void {
        { frame in socketQueue.async { reply(frame) } }
    }

    /// A main-queue twin of a socket-side cancellation. `ReplyCancellation` is not locked, and
    /// its handlers belong to whoever registered them — a delegation run, on main — so the
    /// socket side's firing is carried over rather than shared.
    nonisolated private static func onMainQueue(_ source: ReplyCancellation?) -> ReplyCancellation? {
        guard let source else { return nil }
        let twin = ReplyCancellation()
        source.onCancel { DispatchQueue.main.async { twin.cancel() } }
        return twin
    }

    /// The `infra.*` requests a paired phone (already key-authenticated) may send: what the
    /// cloud pane's list, extend and stop controls need, and no more.
    nonisolated static func phoneMayRequest(_ request: InfraRequest) -> Bool {
        switch request {
        case .list(let orphans): return !orphans
        case .extend: return true
        case .down(_, let orphanID): return orphanID == nil
        case .up, .doctor, .budget, .seedKey: return false
        }
    }

    /// Which capability a peer must have claimed to be sent this event (spec §6).
    nonisolated static func requiredCapability(for event: FleetEvent) -> String? {
        if case .projectIntakes = event { return FleetCapability.flightControl }
        if case .projectSwarm = event { return FleetCapability.swarm }
        if case .projectSwarms = event { return FleetCapability.swarms }
        if case .sessionCloudChanged = event { return FleetCapability.cloud }
        if case .sessionMovingChanged = event { return FleetCapability.moving }
        if case .hostChanged = event { return FleetCapability.hosts }
        if case .bookmarksChanged = event { return FleetCapability.bookmarks }
        return nil
    }

    /// `frame` as a peer with `caps` can read it. A peer without `FleetCapability.executionStates`
    /// draws an intake `execution` value it does not know as a quiet "done" checkmark, so it gets
    /// `blocked` for Unstaffed, Stalled and Waiting on you (each needs attention) and `executing`
    /// for Starting, in every frame that carries one: the intake list (event, snapshot, a project
    /// added) and the intake detail, review and tasks replies. `landing` has its own capability,
    /// because shipped phones claim `executionStates` and draw it as "done" all the same: without it,
    /// `blocked` when `landingNeedsYou` is true, and otherwise `executing`. Not `needsAttention`, which
    /// is about the intake and always true for a partial release.
    nonisolated static func adapted(_ frame: ServerFrame, caps: Set<String>) -> ServerFrame {
        guard !caps.isSuperset(of: [FleetCapability.executionStates, FleetCapability.landingState]) else { return frame }
        func execution(_ raw: String?, landingNeedsYou: Bool?) -> String? {
            if raw == "landing" {
                guard !caps.contains(FleetCapability.landingState) else { return raw }
                return (landingNeedsYou == true ? IntakeDisplayStatus.Execution.blocked : .executing).rawValue
            }
            return caps.contains(FleetCapability.executionStates) ? raw : legacyExecution(raw)
        }
        func summary(_ s: WireIntakeSummary) -> WireIntakeSummary {
            var s = s; s.execution = execution(s.execution, landingNeedsYou: s.landingNeedsYou); return s
        }
        func project(_ p: WireProject) -> WireProject {
            var p = p; p.intakes = p.intakes?.map(summary); return p
        }
        switch frame {
        case .event(let seq, .projectIntakes(let id, let intakes)):
            return .event(seq: seq, .projectIntakes(project: id, intakes: intakes?.map(summary)))
        case .event(let seq, .projectAdded(let p, let at)):
            return .event(seq: seq, .projectAdded(project(p), at: at))
        case .snapshot(let seq, var fleet, let reason, let epoch):
            fleet.projects = fleet.projects.map(project)
            return .snapshot(seq: seq, fleet: fleet, reason: reason, epoch: epoch)
        case .intakeDetail(let cid, var detail?):
            detail.summary = summary(detail.summary)
            return .intakeDetail(cid: cid, detail)
        case .intakeReview(let cid, var review):
            review.execution = execution(review.execution, landingNeedsYou: review.landingNeedsYou)
            return .intakeReview(cid: cid, review)
        case .intakeTasks(let cid, var tasks):
            tasks.review.execution = execution(tasks.review.execution, landingNeedsYou: tasks.review.landingNeedsYou)
            return .intakeTasks(cid: cid, tasks)
        default:
            return frame
        }
    }

    /// The `execution` value a peer without `executionStates` knows (`adapted`).
    nonisolated static func legacyExecution(_ raw: String?) -> String? {
        switch raw {
        case IntakeDisplayStatus.Execution.starting.rawValue: IntakeDisplayStatus.Execution.executing.rawValue
        case IntakeDisplayStatus.Execution.unstaffed.rawValue, IntakeDisplayStatus.Execution.stalled.rawValue,
             IntakeDisplayStatus.Execution.waitingOnYou.rawValue:
            IntakeDisplayStatus.Execution.blocked.rawValue
        default: raw
        }
    }

    /// `hello` replies with the capability filter applied — a resume replay must not hand an
    /// older phone the event `broadcast(_:requiring:)` withholds live.
    nonisolated static func deliverable(_ frames: [ServerFrame], caps: Set<String>) -> [ServerFrame] {
        frames.filter { frame in
            guard case .event(_, let event) = frame, let needed = requiredCapability(for: event) else { return true }
            return caps.contains(needed)
        }.map { adapted($0, caps: caps) }
    }

    /// Who a local client is, from its `hello`'s caller. A command a codex thread ran is
    /// attributed to that thread's tab — see `ControlCallerHello` for why a shared codex daemon
    /// makes every codex tab present the same token, or a closed tab's — and
    /// `SessionStore.codexTab(sharingDaemonWith:thread:)` for which callers may be narrowed.
    private func controlCaller(_ client: FleetAttachment) -> ControlCaller {
        let hello = ControlCallerHello.split(client.caller)
        let caller = ControlScope.caller(token: hello.token, secret: controlSecret)
        guard let thread = hello.codexThread else { return caller }
        let presenter: UUID?
        switch caller {
        case .session(let tab): presenter = tab
        case .human: presenter = nil
        case .invalid, .intakeRunner: return caller
        }
        guard let owner = store.codexTab(sharingDaemonWith: presenter, thread: thread) else { return caller }
        return .session(owner)
    }

    /// The tab that asks about a bug report, nil for a caller with none. As careful as `lockCaller`:
    /// the notice says which tab's agent wrote the draft, and that tab bears the "no".
    private func bugReportOpener(_ client: FleetAttachment) -> UUID? {
        guard case .session(let tab) = lockCaller(client) else { return nil }
        return tab
    }

    private func replyBugReport(_ answer: Result<WireBugReport, BugReportDesk.Refusal>, _ cid: Int,
                                _ reply: (ServerFrame) -> Void) {
        switch answer {
        case .success(let report): reply(.bugReport(cid: cid, report))
        case .failure(let refusal): reply(.err(cid: cid, code: refusal.code, message: refusal.message))
        }
    }

    /// The same for a lock or landing request, which must never act for another tab: it could refuse a
    /// person's commit as an agent's, free that agent's locks, or answer a landing as a person. So a codex thread is the one tab's that is pinned
    /// to it, or nobody's, where `controlCaller` falls back to the tab whose token started codex, or to a
    /// person. The app need not be connected to codex: that says only which tokens to believe.
    private func lockCaller(_ client: FleetAttachment) -> ControlCaller {
        let hello = ControlCallerHello.split(client.caller)
        guard let thread = hello.codexThread else { return controlCaller(client) }
        let presenter: UUID?
        switch ControlScope.caller(token: hello.token, secret: controlSecret) {
        case .session(let tab) where store.mayOnlyHaveStartedCodex(tab): presenter = tab
        case .human: presenter = nil
        case .session, .invalid, .intakeRunner: return controlCaller(client)
        }
        return store.codexTab(pinnedTo: thread, presenter: presenter).map(ControlCaller.session) ?? .invalid
    }

    private func handleCommand(
        _ client: FleetAttachment, _ cid: Int, _ command: FleetCommand,
        _ reply: @escaping (ServerFrame) -> Void
    ) {
        // Only a local caller is scoped: a phone proved itself with a paired key, and a tab's
        // agent proves only which tab it runs in. No token is `.human`, never scoped; a forged
        // or stale one is `.invalid` and fails closed — see `ControlScope.caller`.
        if client.isLocal {
            let caller = controlCaller(client)
            let owners = FlightControlOwners(
                projectOfSession: { [store] in store.projectID(ofSession: $0) },
                projectOfIntake: { [store] in store.projectID(ofIntake: $0) })
            guard ControlScope.permits(
                command, level: scopeLevel(), caller: caller, flightControl: flightControlLevel(), owners: owners
            ) else {
                return reply(.err(cid: cid, code: "out_of_scope"))
            }
            // Presence is a phone's, and a CLI tailing a tab is not a phone looking at it.
            if case .viewing = command { return reply(.ack(cid: cid)) }
        }
        // `intake.create` looks at the files its request names before it answers, and that look is off
        // the main actor (a stalled network volume must not freeze the window).
        if case .intakeCreate(let id, let token, let project, let intent, let allowed) = command {
            // The two refusals that need what only the store knows — which project this id is,
            // and whether Flight Control is on for it — are made here; the rest is the service's.
            guard let path = store.projectPath(project) else { return reply(.err(cid: cid, code: "unknown_project")) }
            guard store.preferences?.projectSettings(path).flywheelEnabled == true else {
                return reply(.err(cid: cid, code: "no_flight_control"))
            }
            // Only a client that says it understands the refusals is refused with them.
            let enforces = client.caps.contains(FleetCapability.namedPaths)
            Task { @MainActor in
                let service = self.store.intakeService
                let detection = await service.checkNamedPaths(intent: intent, project: path)
                if let refusal = service.phoneCreateRefusal(id, token: token, project: path, intent: intent, allowedNamedPaths: allowed,
                                                            enforcesNamedPaths: enforces, detection: detection) {
                    // The sentence names the paths, for the phone and the CLI to show as it is.
                    reply(.err(cid: cid, code: refusal.code, message: refusal.message))
                } else {
                    reply(.ack(cid: cid))
                }
            }
            return
        }
        // `session.new` answers AFTER the tab exists, with its id (spec §5), so the CLI and the
        // phone can address what they started. The one command whose reply waits.
        if case .newSession = command {
            Task { @MainActor in reply(await self.createSession(command, cid: cid)) }
            return
        }
        // A reopen builds a terminal, and `apply` can only wake the display by blocking the main
        // actor, which does not see the wake (`DisplayWaker`). So the wake is awaited first.
        if case .reopenClosed = command, !store.canCreateTerminal {
            Task { @MainActor in
                _ = await self.store.awaitTerminalCreatable()
                reply(self.apply(command, from: client, cid: cid))
            }
            return
        }
        // `intake.release` answers once the release has STARTED, which waits on a fresh read of the
        // task graph for the gate; the other commands reply in the turn that received them.
        if case .intakeRelease(let id, let token) = command {
            Task { @MainActor in
                if let code = await self.store.intakeService.phoneRelease(id, token: token) {
                    reply(.err(cid: cid, code: code))
                } else {
                    reply(.ack(cid: cid))
                }
            }
            return
        }
        // `swarm.start` answers once the swarm HAS started: the sheet's Launch reads the tasks and
        // writes their routing back first, so a refusal (`no_tasks`, `already_running`) is the reply.
        if case .swarmStart(let project, let token, let intake, let cap, let poolCaps) = command {
            // The two refusals that need what only the store knows, as `intake.create` makes them.
            guard let path = store.projectPath(project) else { return reply(.err(cid: cid, code: "unknown_project")) }
            guard store.preferences?.projectSettings(path).flywheelEnabled == true else {
                return reply(.err(cid: cid, code: "no_flight_control"))
            }
            Task { @MainActor in
                if let code = await self.swarmStarter.start(project: path, token: token, intake: intake, cap: cap, poolCaps: poolCaps) {
                    reply(.err(cid: cid, code: code))
                } else {
                    reply(.ack(cid: cid))
                }
            }
            return
        }
        // Turning Flight Control on runs the repo setup (`br`, git hooks) and turning it off drains the
        // swarm, so the answer waits for the end of either, as `session.new` does.
        if case .setFlightControl(let project, let enabled) = command {
            Task { @MainActor in reply(await self.setFlightControl(project: project, enabled: enabled, cid: cid)) }
            return
        }
        // A plan verdict or comment answers once the gate has been driven, so a refusal
        // (`not_waiting`, a stale call, a screen that could not be read) reaches the caller as
        // an `err` instead of only the log. A phone ignores the reply, so the wait costs it
        // nothing; the CLI exits non-zero on it.
        if case .annotatePlan(let id, let token, let call, let text, let block) = command {
            Task { @MainActor in
                let result = await self.planGates.annotate(
                    session: id, call: call, text: text, block: block, token: token)
                // A successful annotate bumps `planGates.gates[id]` off the poll cycle; deliver
                // it now rather than at the next registry tick. A no-op on failure.
                self.store.deliverPlanGateNotifications()
                reply(self.planReply(result, cid: cid, verb: "annotate"))
            }
            return
        }
        if case .resolvePlan(let id, let token, let call, let approve, let feedback, let voice) = command {
            Task { @MainActor in
                let result = await self.planGates.resolve(
                    session: id, call: call, approve: approve, feedback: feedback, token: token,
                    voice: voice)
                self.store.deliverPlanGateNotifications()
                reply(self.planReply(result, cid: cid, verb: "resolve"))
            }
            return
        }
        reply(self.apply(command, from: client, cid: cid))
    }

    /// `project.flightControl`: what the project menu does, by the same store methods. On is
    /// "Enable" for a repo that already carries `.beads` and "Set Up" for a plain
    /// one (`FlywheelEnableResolution`); the menu's confirmation dialog only lists the steps,
    /// which a caller who asked by name has no use for. Already in the asked state is an ack.
    @MainActor
    private func setFlightControl(project: UUID, enabled: Bool, cid: Int) async -> ServerFrame {
        guard let path = store.projectPath(project) else { return .err(cid: cid, code: "unknown_project") }
        let isOn = store.preferences?.projectSettings(path).flywheelEnabled == true
        guard isOn != enabled else { return .ack(cid: cid) }
        guard enabled else {
            await store.turnOffFlightControl(project: path)
            return .ack(cid: cid)
        }
        let repo = URL(fileURLWithPath: path, isDirectory: true)
        let failure: String?
        if FlywheelEnableResolution.status(for: repo, store: store, cached: nil).isFlywheelProject {
            failure = await store.enableFlywheel(for: repo, reportingFailure: false)
        } else {
            failure = await store.setupFlywheel(for: repo, reportingFailure: false)
        }
        guard let failure else { return .ack(cid: cid) }
        return .err(cid: cid, code: "flight_control_setup_failed", message: failure)
    }

    /// The reply to a driven plan command: `ack` when the gate took it, its refusal otherwise.
    private func planReply(
        _ result: Result<Void, TimelineErrorCode>, cid: Int, verb: String
    ) -> ServerFrame {
        guard case .failure(let code) = result else { return .ack(cid: cid) }
        Self.logger.error("plan \(verb, privacy: .public) failed: \(code.code, privacy: .public)")
        return .err(cid: cid, code: code.code)
    }

    private func handleRequest(
        _ client: FleetAttachment, _ cid: Int, _ request: FleetRequest,
        cancellation: ReplyCancellation?, _ reply: @escaping (ServerFrame) -> Void
    ) {
        // The same guard `handleCommand` opens with, for the same reason.
        if client.isLocal {
            let caller = switch request {
            case .lock, .landing, .bugReportOpen, .bugReportStatus: lockCaller(client)
            default: controlCaller(client)
            }
            guard ControlScope.permits(request, level: scopeLevel(), caller: caller, flightControl: flightControlLevel()) else {
                return reply(.err(cid: cid, code: "out_of_scope"))
            }
        }
        switch request {
        case .canvas(let request):
            guard client.isLocal, let service = canvas else {
                return reply(.err(cid: cid, code: "canvas_unavailable", message: "Canvas requires the local Flight Deck control socket."))
            }
            let caller = controlCaller(client), scope = scopeLevel()
            Task { @MainActor in
                do { reply(.canvas(cid: cid, json: try await service.request(request, caller: caller, scope: scope))) }
                catch let error as CanvasControlError { reply(.err(cid: cid, code: error.code, message: error.message)) }
                catch { reply(.err(cid: cid, code: "canvas_refused", message: String(describing: error))) }
            }
        case .peer(let request):
            guard client.isLocal, let service = peerMessaging else {
                return reply(.err(cid: cid, code: "peer_unavailable", message: "Peer messaging requires the local Flight Deck control socket."))
            }
            let caller = controlCaller(client)
            // Already refused by `ControlScope.permits`; kept here so no other path can hand a runner to the peer service or get another code.
            if case .intakeRunner = caller { return reply(.err(cid: cid, code: "out_of_scope")) }
            Task { @MainActor in
                do {
                    let json = try await service.request(request, caller: caller)
                    reply(.peer(cid: cid, json: json))
                } catch PeerFailure.unknown(let why, let once) {
                    // The text says "outcome unknown" too: a CLI from before this code prints only that.
                    reply(.err(cid: cid, code: once ? WirePeerRequest.unknownOutcomeOnce : WirePeerRequest.unknownOutcome,
                               message: String(describing: PeerFailure.unknown(why))))
                } catch { reply(.err(cid: cid, code: "peer_failed", message: String(describing: error))) }
            }
        case .timeline(let session, let anchor, let limit, let agent):
            // A `Task` rather than a synchronous answer, because reading a page is file
            // I/O: `TimelineService` hands the parse to a detached task and resumes here
            // on the main actor, which is `queue`. `reply` is therefore called on
            // `queue`, as `onRequest` requires — and after an await, which is exactly the
            // case `FleetSocketServer`'s deferred-send guard is written for.
            //
            // Nothing here writes: the answer is composed from the transcript on disk and
            // the store is only ever asked to resolve the tab. That is what keeps the
            // history channel out of the fleet event log entirely — no `FleetEvent`, no
            // broadcast, and nothing new for `FleetReplicator`'s drift check to guard.
            Task { @MainActor in
                switch await self.timeline.page(
                    session: session, agent: agent, anchor: anchor, limit: limit
                ) {
                case .success(let page): reply(.page(cid: cid, page))
                // `.code` is the wire spelling, verbatim — see `TimelineErrorCode`.
                case .failure(let code): reply(.err(cid: cid, code: code.code))
                }
            }
        case .newSessionOptions(let project):
            // Answered synchronously: this reads preferences and the project list, both of
            // which are already on this actor. No file I/O, so nothing to hop for.
            //
            // Nothing here writes and nothing enters `FleetSnapshot` — which is the whole
            // design. Menu rows come from preferences, preferences emit no fleet events,
            // and a snapshot that changed without one is what `FleetReplicator`'s drift
            // assertion catches. It caught it once already; see the spec.
            guard let options = self.newSessionOptions(for: project) else {
                return reply(.err(cid: cid, code: "unknown_project"))
            }
            reply(.newSessionOptions(cid: cid, options))
        case .intakeDetail(let id, let ifNot):
            // Read from memory (IntakeService already holds tapes, seats and convergence);
            // nothing is written and nothing enters `FleetSnapshot`.
            let project = store.repos.first { repo in
                store.intakeService.intakes(forProject: repo.url.path).contains { $0.id == id }
            }?.id
            guard let project,
                  let detail = IntakeDetailProjection.detail(
                      id, project: project, service: store.intakeService, servedAt: Date())
            else {
                Self.logger.info("check=unknown_intake intake=\(id, privacy: .public)")
                return reply(.err(cid: cid, code: "unknown_intake"))
            }
            reply(.intakeDetail(cid: cid, detail.etag == ifNot ? nil : detail))
        case .intakePlan(let id, let checkpoint, let changes):
            // Two small file reads (the checkpoint's plan and, for `changes`, its parent's) —
            // tens of KB, done here like the other synchronous arms.
            guard store.intakeService.intakes.contains(where: { $0.id == id }) else {
                Self.logger.info("check=unknown_intake intake=\(id, privacy: .public)")
                return reply(.err(cid: cid, code: "unknown_intake"))
            }
            guard let plan = IntakePlanProjection.plan(
                id, checkpoint: checkpoint, changes: changes, service: store.intakeService)
            else {
                Self.logger.info("check=unknown_checkpoint intake=\(id, privacy: .public)")
                return reply(.err(cid: cid, code: "unknown_checkpoint"))
            }
            reply(.intakePlan(cid: cid, plan))
        case .intakeThreadGet(let id, let threadID, let since):
            // Read from `threads/`, which only ThreadRunner writes; nothing here writes and
            // nothing enters `FleetSnapshot`, as for `intakePlan`.
            switch store.intakeService.phoneThreadGet(id, threadID: threadID, since: since) {
            case .success(let page): reply(.intakeThread(cid: cid, page))
            case .failure(let refusal): reply(.err(cid: cid, code: refusal.code))
            }
        case .intakeReview(let id):
            // Reads the task graph for drift (`reviewModel`), so a `Task` for `intakeVisualFetch`'s
            // reason; nothing is written and nothing enters `FleetSnapshot`.
            Task { @MainActor in
                switch await self.store.intakeService.phoneReview(id) {
                case .success(let review): reply(.intakeReview(cid: cid, review))
                case .failure(let refusal): reply(.err(cid: cid, code: refusal.code))
                }
            }
        case .intakeTasks(let id, let fresh):
            // `phoneReview`'s read plus the estimate history; `fresh` may wait (bounded) for the
            // released tasks' first live read, so a `Task`: the main actor is never held for it.
            Task { @MainActor in
                switch await self.store.intakeService.phoneTasks(id, fresh: fresh) {
                case .success(let tasks): reply(.intakeTasks(cid: cid, tasks))
                case .failure(let refusal): reply(.err(cid: cid, code: refusal.code))
                }
            }
        case .intakeArchived(let project):
            guard let path = store.projectPath(project) else { return reply(.err(cid: cid, code: "unknown_project")) }
            reply(.archivedIntakes(cid: cid, store.intakeService.phoneArchivedIntakes(project: path)))
        case .intakeVisualFetch(let id, let visualID, let revision, let part, let offset, let limit):
            // Bytes from `visuals/`, which only ThreadRunner writes; nothing here writes and
            // nothing enters `FleetSnapshot`. Replies `fileChunk`, as `fileRead` does. A `Task`
            // for `fileRead`'s reason: reading and hashing up to `VisualLimits.maxBytes` must
            // not block the main actor, and `reply` lands back here on `queue`.
            let reader = store.intakeService.visualReader(id)
            Task { @MainActor in
                switch await VisualFetch.serve(
                    reader, visualID: visualID, revision: revision, part: part, offset: offset, limit: limit
                ) {
                case .success(let chunk): reply(.fileChunk(cid: cid, chunk))
                case .failure(let refusal):
                    Self.logger.info("check=visual_fetch code=\(refusal.code, privacy: .public)")
                    reply(.err(cid: cid, code: refusal.code))
                }
            }
        case .fileRead(let session, let path, let offset, let limit, let maxPixel):
            // A `Task` for `timeline`'s reason: the read and any image decode run detached,
            // and `reply` lands back here on `queue`. Nothing is written and nothing enters
            // `FleetSnapshot`.
            Task { @MainActor in
                switch await self.files.read(
                    session: session, path: path, offset: offset, limit: limit, maxPixel: maxPixel
                ) {
                case .success(let chunk): reply(.fileChunk(cid: cid, chunk))
                case .failure(let code):
                    Self.logger.info("check=file_read code=\(code.code, privacy: .public)")
                    reply(.err(cid: cid, code: code.code))
                }
            }
        case .bookmarkRead(let id, let path, let offset, let limit, let maxPixel):
            // `fileRead`'s shape and reasons, for a document that may have no tab left.
            guard let bookmarks = store.bookmarks else { return reply(.err(cid: cid, code: "unknown_bookmark")) }
            Task { @MainActor in
                switch await bookmarks.read(id, path: path, offset: offset, limit: limit, maxPixel: maxPixel) {
                case .success(let chunk): reply(.fileChunk(cid: cid, chunk))
                case .failure(let code): reply(.err(cid: cid, code: code.code))
                }
            }
        case .bookmarkAdd(let request):
            // Local only: the path is this Mac's, and a phone has no file to name.
            guard client.isLocal else { return reply(.err(cid: cid, code: "out_of_scope")) }
            guard let bookmarks = store.bookmarks else {
                return reply(.err(cid: cid, code: "bookmarks_unavailable", message: "Flight Deck has no bookmarks list yet. Try again in a moment."))
            }
            let source = store.bookmarkSource(tab: request.session), projects = store.repos.map(\.url.path)
            Task { @MainActor in
                if let answer = await bookmarks.add(request, from: source, projects: projects) {
                    reply(.bookmarked(cid: cid, answer))
                } else {
                    reply(.err(cid: cid, code: "not_found", message: "There is no file at \(request.path)."))
                }
            }
        case .recentlyClosed:
            // Answered synchronously, the same as `newSessionOptions` and `macEndpoints`:
            // the stack is in memory on this actor, so there is nothing to hop a `Task`
            // for and `reply` lands on `queue` as `onRequest` requires.
            //
            // Nothing here writes and nothing enters `FleetSnapshot` — the history is not
            // rebuildable from fleet events at all (`sessionRemoved` carries an id and
            // nothing else), which is the sharpest version of the shape
            // `FleetReplicator`'s drift assertion catches.
            //
            // An empty list is a real answer and is sent as one: it means nothing has been
            // closed this run. The phone renders no section, which is the same outcome as
            // never having asked — but this end has no reason to distinguish them.
            reply(.recentlyClosed(
                cid: cid,
                ClosedSessionProjection.rows(for: self.store.recentlyClosedSessions)
            ))
        case .macEndpoints:
            // Answered synchronously: enumerating interfaces is a syscall, not file I/O,
            // so there is nothing to hop a `Task` for and `reply` lands on `queue` as
            // `onRequest` requires.
            //
            // Nothing here writes and nothing enters `FleetSnapshot` — addresses change
            // with no event recorded, which is exactly the shape `FleetReplicator`'s
            // drift assertion catches.
            guard let boundPort = self.boundPort else {
                return reply(.err(cid: cid, code: "not_listening"))
            }
            reply(.macEndpoints(
                cid: cid,
                LocalEndpoints.routable(port: boundPort.rawValue, limit: 4)
            ))
        case .conversations:
            // Answered synchronously, the same as `newSessionOptions` and `macEndpoints`:
            // `SQLiteSearchIndex` is already called this way off a debounce timer in
            // `SearchModel`, on this same actor — see `AppDelegate.presentSearch`. Nothing
            // here writes and nothing enters `FleetSnapshot`.
            //
            // `nil` — no index, or the read threw — is refused rather than answered with an
            // empty catalogue; see `conversationCatalogue`'s doc comment.
            guard let catalogue = self.conversationCatalogue() else {
                return reply(.err(cid: cid, code: "index_unavailable"))
            }
            reply(.conversations(cid: cid, catalogue))
        case .search(let query, let limit):
            // A query FTS5 cannot match — empty or all whitespace — is not a failure. It
            // is a query with nothing to match, and an empty hit list is the honest
            // answer, not `err`.
            guard let match = FTS5Query.match(for: query) else {
                return reply(.searchHits(cid: cid, WireSearchHits(hits: [], indexing: nil)))
            }
            // No index yet, or a genuinely failed read, is refused rather than answered
            // with an empty hit list — folding "not open" and "threw" into `[]` would tell
            // the phone "No Results", a claim about the corpus this Mac is in no position
            // to make (§9). This is the one state `SearchLimits` and the empty-query guard
            // above do not cover: a query FTS5 *can* match, but there is nothing to ask.
            guard let index = self.store.searchIndex else {
                return reply(.err(cid: cid, code: "index_unavailable"))
            }
            // Clamped with `SearchLimits.maxHits`, not `SearchModel.transcriptLimit`:
            // that property is `@MainActor`-isolated for `SearchModel`'s own state, and
            // `FleetKit` gives both sides the same ceiling with no actor to cross.
            let capped = min(limit, SearchLimits.maxHits)
            guard let hits = try? index.search(
                match, projects: self.openProjectPaths(), limit: capped
            ) else {
                return reply(.err(cid: cid, code: "index_unavailable"))
            }
            // `nil` outside a backfill — an absent `indexingProgress` means "not
            // indexing", not "0 of 0", and reporting the latter would put a meaningless
            // footer on the phone permanently. See `indexingProgress`'s doc comment for
            // where this is set.
            let indexing = self.indexingProgress.map {
                WireIndexingProgress(done: $0.indexed, total: $0.total)
            }
            reply(.searchHits(cid: cid, WireSearchHits(hits: hits, indexing: indexing)))
        case .openConversation(let conversationID, let projectPath, let allowPicker):
            // `launch_failed` is distinct from `unknown_conversation` so the phone can tell
            // "no such conversation" from "found it, could not open it" rather than folding
            // both into one dead end.
            func answer(_ result: Result<UUID, OpenConversationFailure>) {
                switch result {
                case .success(let id): reply(.session(cid: cid, id))
                case .failure(let failure):
                    reply(.err(cid: cid, code: failure.code, message: failure.message))
                }
            }
            // A local conversation answers at once. A cloud one may teleport, which prepares a
            // worktree off the main actor first: answered when `openTeleport` finishes.
            guard UUID(uuidString: conversationID) == nil else {
                return answer(self.openConversation(conversationID: conversationID, projectPath: projectPath))
            }
            Task { @MainActor in
                answer(await self.openCloudConversation(
                    cloudID: conversationID, projectPath: projectPath, allowPicker: allowPicker
                ))
            }
        case .hostList:
            // Synchronous: the registry and the link states are both in memory on this
            // actor. Answered with every host offline too — it never dials anything.
            guard let hosts else { return reply(.err(cid: cid, code: "hosts_unavailable")) }
            reply(.hostList(cid: cid, HostProjection.rows(hosts)))
        case .hostInfo(let name):
            guard let hosts else { return reply(.err(cid: cid, code: "hosts_unavailable")) }
            // A `Task`, like `timeline`: the answer is a round trip to the host, bounded by
            // `HostLink.requestTimeout`, and `reply` lands back on this actor afterwards.
            Task { @MainActor in
                do {
                    let (record, info) = try await hosts.info(name: name)
                    reply(.hostInfo(cid: cid, HostProjection.info(record, info)))
                } catch {
                    let refusal = HostProjection.refusal(
                        for: error, name: name, registry: hosts.registry,
                        state: { hosts.statuses[$0] }, now: Date())
                    reply(.err(cid: cid, code: refusal.code, message: refusal.message))
                }
            }
        case .accountList(let session):
            // A read, so a phone may ask too: its session sheet shows the tab's account, usage
            // and context, and moves the tab by typing `/switch-account <id>` into it.
            // A `Task`: a codex, grok, gemini or opencode tab's context is read from its agent's
            // files (and OpenCode's server) at ask time, which is not a main-actor job.
            Task { @MainActor in
                guard let choices = await store.accountChoicesWithContext(for: session) else {
                    return reply(.err(cid: cid, code: "unknown_session"))
                }
                reply(.accountChoices(cid: cid, choices))
            }
        case .slashCommands(let session):
            // A read, for the phone composer's completion list. A `Task`: a claude tab's
            // skills are read from its transcript, which is file I/O kept off this actor.
            Task { @MainActor in
                switch await self.timeline.slashCommands(session: session) {
                case .success(let commands): reply(.slashCommands(cid: cid, commands))
                case .failure(let code): reply(.err(cid: cid, code: code.code))
                }
            }
        case .tower(let request):
            // The phone's voice bar and `flightdeck tower`. A `Task`: the model call takes
            // seconds, and the socket must not wait on it.
            Task { @MainActor in reply(.towerReply(cid: cid, await self.tower.handle(request))) }
        case .imageUpload(let session, let data, _):
            // The image a phone message carries, written where the tab's agent can read it.
            // The path goes back to the phone, which puts it in the message it then sends as
            // an ordinary `prompt`. A `Task` for `fileRead`'s reason: the decode check and the
            // write are off this actor.
            Task { @MainActor in
                switch await self.images.save(data, for: session) {
                case .success(let path): reply(.imageSaved(cid: cid, path: path))
                case .failure(let code):
                    Self.logger.info("check=image_upload code=\(code.code, privacy: .public)")
                    reply(.err(cid: cid, code: code.code))
                }
            }
        case .accountSwitch(let session, let target):
            guard client.isLocal else { return reply(.err(cid: cid, code: "out_of_scope")) }
            // Answered synchronously, and the move starts only after this reply (the store
            // schedules it): the claude process that asked is the one the move kills.
            reply(.accountSwitched(cid: cid, store.requestAccountSwitch(session, target: target)))
        case .accountPick(let session):
            // Local only, like `accountSwitch`: it puts a window in front of the Mac's user, who
            // a paired phone is not. Answered at once with the same result shape; choosing a row
            // is a later `requestAccountSwitch` made by the picker itself.
            guard client.isLocal else { return reply(.err(cid: cid, code: "out_of_scope")) }
            reply(.accountSwitched(cid: cid, store.requestAccountPick(session)))
        case .guideConfirmBrief(let path, let wait):
            // Local only, for `accountPick`'s reason.
            guard client.isLocal else { return reply(.err(cid: cid, code: "out_of_scope")) }
            confirmBrief(at: path, wait: wait, caller: controlCaller(client), cid: cid, cancellation: cancellation, reply)
        case .guideStage(let change):
            // Local only: the keys are words in the Mac user's mouth, and a paired phone has no tab.
            guard client.isLocal else { return reply(.err(cid: cid, code: "out_of_scope")) }
            reply(store.changeGuideStage(change, caller: controlCaller(client), cid: cid))
        case .swarmOptions(let project, let intake):
            guard let path = store.projectPath(project) else { return reply(.err(cid: cid, code: "unknown_project")) }
            guard store.preferences?.projectSettings(path).flywheelEnabled == true else {
                return reply(.err(cid: cid, code: "no_flight_control"))
            }
            Task { @MainActor in
                reply(.swarmOptions(cid: cid, await self.swarmStarter.options(project: path, intake: intake)))
            }
        case .swarmWhy(let project, let task):
            guard let path = store.projectPath(project) else { return reply(.err(cid: cid, code: "unknown_project")) }
            guard store.preferences?.projectSettings(path).flywheelEnabled == true else {
                return reply(.err(cid: cid, code: "no_flight_control"))
            }
            reply(.swarmWhy(cid: cid, swarmWhy(task: task, project: path)))
        case .lock(let request):
            // Local only: a phone has no hooks and no locks to ask for.
            guard client.isLocal else { return reply(.err(cid: cid, code: "out_of_scope")) }
            // A `Task`, because a refusal first asks git (off the main actor) whether the file was committed.
            let caller = lockCaller(client), locks = store.lockService
            Task { @MainActor in reply(.lock(cid: cid, await locks.handle(request, caller: caller))) }
        case .landing(let request):
            // Local only, like `lock`: a phone reads a landing from its swarm.
            guard client.isLocal else { return reply(.err(cid: cid, code: "out_of_scope")) }
            guard let graph = store.flightControlGraph else {
                return reply(.err(cid: cid, code: "not_implemented", message: "Flight Control is not running in this Flight Deck"))
            }
            // No swarm ever ran here, so there is no branch, and a question must not build the swarm service.
            guard let landings = graph.landings else {
                return reply(.landing(cid: cid, WireLandingReply(status: "none", text: LandingText.noBranches)))
            }
            // As for a lock: never as another tab. A `Task`, because an answer can wait for git.
            let caller = lockCaller(client)
            Task { @MainActor in reply(.landing(cid: cid, await landings.service.handle(request, caller: caller))) }
        case .bugReportOpen(let report):
            // Local only: a phone has no tab, and the sheet this leads to is on the Mac.
            guard client.isLocal else { return reply(.err(cid: cid, code: "out_of_scope")) }
            replyBugReport(store.bugReports.open(report, opener: bugReportOpener(client)), cid, reply)
        case .bugReportStatus(let id):
            guard client.isLocal else { return reply(.err(cid: cid, code: "out_of_scope")) }
            replyBugReport(store.bugReports.status(id, opener: bugReportOpener(client)), cid, reply)
        case .sessionMove(let session, let projectPath):
            guard client.isLocal else { return reply(.err(cid: cid, code: "out_of_scope")) }
            // Synchronous for `accountSwitch`'s reason: the move starts after this reply.
            reply(.projectMoved(cid: cid, store.requestProjectMove(session, toProjectAt: projectPath)))
        case .delegate(let delegate):
            // Local callers only: a run belongs to the tab whose token started it, and a phone
            // has no tab and no token, so nothing it started could ever be owned, listed or
            // stopped. Refused before anything else, wired or not.
            guard client.isLocal else { return reply(.err(cid: cid, code: "out_of_scope")) }
            // Refused by name until the app wires the service, so a CLI built ahead of the app
            // fails at once with a reason rather than waiting on an answer that never comes.
            guard let delegation else {
                return reply(.err(cid: cid, code: "not_implemented",
                                  message: "delegated execution is not implemented in this Flight Deck yet"))
            }
            // Taken on the socket queue, inside `onRequest` where it is valid (see
            // `wireHandlers()`): it stops the request's producers once its reader is gone.
            delegation.handle(delegate, caller: controlCaller(client),
                              cid: cid, cancellation: cancellation,
                              reply: reply)
        case .infra(let request):
            // A paired phone may do exactly what its cloud pane offers: list, extend, and stop
            // a machine by name (a list without the orphan scan, which spends API calls).
            // Creating one spends this Mac's money on a recipe only a repo on this Mac names, and `doctor`, `budget` and an orphan `down` reach accounts
            // and a tab's own budget, so those stay local.
            guard client.isLocal || Self.phoneMayRequest(request) else {
                return reply(.err(cid: cid, code: "out_of_scope"))
            }
            guard let infra else {
                return reply(.err(cid: cid, code: "infra_unavailable",
                                  message: "cloud machines are not available in this Flight Deck"))
            }
            // No cancellation: a CLI that goes away mid-`up` must not abandon a machine that
            // is half created. The app finishes it, and `infra down` cancels it.
            // The session is the token's, so a tab spends against, and sets, only its own budget.
            let session: UUID? = if case .session(let id) = controlCaller(client) { id } else { nil }
            infra.handle(request, session: session, cid: cid, reply: reply)
        }
    }

    /// Puts up the card for the brief at `path`. A `Task`, because the answer is the person's and may
    /// take minutes: everything else on the socket is served meanwhile.
    private func confirmBrief(
        at path: String, wait: Bool, caller: ControlCaller, cid: Int,
        cancellation: ReplyCancellation?, _ reply: @escaping (ServerFrame) -> Void
    ) {
        let tab: UUID? = if case .session(let id) = caller { id } else { nil }
        let project: BriefProject
        switch store.briefProject(at: path, caller: tab, ownProjectOnly: tab != nil && scopeLevel() == .ownSession) {
        case .success(let found): project = found
        case .failure(let refusal): return reply(.err(cid: cid, code: refusal.code, message: refusal.message))
        }
        let failure = { (error: Error) -> ServerFrame in
            switch error {
            case BriefError.noBrief:
                .err(cid: cid, code: "no_brief", message: "\(project.root.path) has no direction brief to confirm.")
            case let unshowable as BriefUnshowable:
                .err(cid: cid, code: unshowable.code, message: unshowable.message)
            default:
                .err(cid: cid, code: "withdrawn", message: "The request was withdrawn: the tab that asked was closed, or the project is no longer guided.")
            }
        }
        // Said now rather than from behind another project's card.
        let brief = GuideProject(root: project.root)
        let isConfirmed = Brief.state(in: brief).isConfirmed
        if !isConfirmed {
            do { _ = try BriefRequest.read(brief) } catch { return reply(failure(error)) }
        }
        guard wait else {
            store.briefConfirms.post(project: project.root, tab: tab, askers: project.askers)
            return reply(.ack(cid: cid))
        }
        if !isConfirmed { reply(.briefWaiting(cid: cid, tellsTab: tab != nil)) }
        let asking = Task { @MainActor [store] in
            do {
                reply(.briefConfirmed(cid: cid, confirmed: try await store.briefConfirms.request(project: project.root, tab: tab, askers: project.askers)))
            } catch { reply(failure(error)) }
        }
        // Stops only the waiting; the card stays for the person (`BriefConfirmQueue`).
        cancellation?.onCancel { asking.cancel() }
    }

    private func publishPhonePresence() {
        phoneActiveSessions = Set(viewingByClient.values)
    }

    /// Keeps the Mac awake for exactly as long as a phone is attached, and no longer.
    ///
    /// A sleeping Mac does not keep its fleet sockets: TCP does not survive system sleep and
    /// nothing here changes that. The alternative — Wake on Demand, where a Bonjour sleep
    /// proxy answers for the sleeping Mac — needs a proxy on the network and `womp` on the
    /// current power source, and on a laptop's battery profile neither is typically true.
    ///
    /// Scoped to a live phone rather than taken for the app's lifetime: an assertion held
    /// whenever Flight Deck runs would flatten a laptop overnight for a phone nobody is using.
    ///
    /// **Prevents IDLE sleep only.** Closing the lid still sleeps and no assertion overrides
    /// that — it is a hardware path, not a policy one.
    /// Held whenever this Mac is REACHABLE by a paired phone — not merely while one is
    /// attached.
    ///
    /// Scoping it to an attached phone was the first version and it could not work, because
    /// the failure it was meant to prevent runs in the opposite order: the phone is put down,
    /// its app is backgrounded, the connection drops, this assertion is released, the Mac
    /// idle-sleeps, and now nothing can wake it to accept the reconnect. The assertion has to
    /// outlive the connection or it only ever protects a session already in progress.
    ///
    /// Gated on there being a pairing at all, so a Mac nobody has paired with sleeps normally.
    /// The cost is real and deliberate: a paired laptop will not idle-sleep while Flight Deck
    /// runs. That IS the feature — "keep it reachable" and "let it sleep" cannot both hold.
    ///
    /// **`.userInitiated`, not `.idleSystemSleepDisabled` alone, because awake is not enough.**
    /// The narrower option kept the Mac out of system sleep and left App Nap free to take the
    /// app the moment the display slept and every window went dark. A napped app is darwinbg:
    /// its disk I/O is throttled behind every other process, and its sockets are reclassified
    /// to background service with LEDBAT. The fleet server answers on the main queue, and the
    /// main queue does file I/O — `SubagentWatcher.rescan()` lists a `subagents/` folder per
    /// session on a timer. Measured 2026-10-14, display asleep: the main thread spent a full
    /// 5s sample inside one `getattrlistbulk`, a `flightdeck ls` took 54.9s and returned the
    /// second the display woke, and the phone's log fetch timed out over a socket that was
    /// still ESTABLISHED. The same 120-folder listing ran in 1.9s normally and 228s under
    /// `taskpolicy -b`. The phone saw a Mac that had stopped answering and called it a drop.
    /// The host daemon has held `.userInitiated` for the same reason (`HostDaemon/main.swift`).
    private func refreshSleepAssertion() {
        holdSleepAwake(!preferences.pairedDevices.isEmpty)
    }

    private func holdSleepAwake(_ shouldHold: Bool) {
        if shouldHold, sleepAssertion == nil {
            sleepAssertion = ProcessInfo.processInfo.beginActivity(
                options: .userInitiated,  // includes .idleSystemSleepDisabled; also stops App Nap
                reason: "A paired phone can reach this Mac"
            )
        } else if !shouldHold, let held = sleepAssertion {
            ProcessInfo.processInfo.endActivity(held)
            sleepAssertion = nil
        }
    }

    /// The local control socket (`flightdeck`). Independent of pairing: a Mac nobody has paired
    /// with still has a CLI. See `FleetSocketServer.startLocal` for why it is its own instance.
    func startLocal(at url: URL) async throws {
        try await localServer.startLocal(path: url.path)
        // A real app bundle only. Tests' xctest bundle has no helper and cannot accidentally
        // publish fake sessions into the user's native Claude registries.
        if peerMessaging == nil, let executable = PeerMessagingService.bundledHelper() {
            peerMessaging = PeerMessagingService(store: store, preferences: preferences,
                executable: executable, stateDirectory: url.deletingLastPathComponent().appendingPathComponent("peers"))
            peerMessaging?.synchronize()
        }
    }

    /// `async` because `FleetSocketServer.start` awaits the OS reporting its bound port
    /// rather than polling for it — the polling version blocked its caller for up to five
    /// seconds, and this type is main-actor, so that was a visible stall.
    ///
    /// `deviceKeys(at: armer.currentTime)`, not the default `Date()`: a provisional device's
    /// `armedUntil` is stamped on the armer's own clock, and under a test's injected clock
    /// that is not real wall time. Filtering against real `Date()` there judged a
    /// freshly-armed window already expired — the listener refused the very key it had just
    /// been told to accept, and the client's handshake could never complete.
    ///
    /// Invariant for any future `deviceKeys(` call site: liveness judgements for a
    /// provisional device must use the armer's clock (`armer.currentTime`), never raw
    /// `Date()` — see the paragraph above for the bug that found this the hard way.
    ///
    /// The reconciliation below runs only on this call's first invocation, and only that one
    /// — see `hasReconciledAtLaunch`. A provisional device is a window the user opened and
    /// has not yet walked a phone through; all three layers that enforce its 120-second
    /// timeout (this armer, `expiryTask`, and `deviceKeys(at:)`'s filter) are established by
    /// `arm()` and none of them survive a quit or crash. A provisional row that outlives the
    /// process it was armed in is not a window anyone is still standing in front of, so it is
    /// revoked outright here rather than re-timed — the same ruling `deviceKeys(at:)`'s doc
    /// comment already made for expiry itself: durable behaviour is a property of the data,
    /// not of who remembers to keep a clock running for it.
    @discardableResult
    func start(port: NWEndpoint.Port? = nil) async throws -> NWEndpoint.Port {
        if !hasReconciledAtLaunch {
            hasReconciledAtLaunch = true
            preferences.pairedDevices
                .filter(\.isProvisional)
                .forEach { preferences.revokeDevice(slot: $0.slot) }
        }
        // `boundPort` first, so a `reloadKeys()` mid-run rebinds exactly the port this process
        // is already advertising; the remembered port is only ever consulted by the first bind
        // of a launch, which is the whole point — a phone's `PairedMac.endpoints` are
        // `host:port` strings that die the instant this Mac comes back on a different port.
        // Taken here rather than on first attach: a phone can only reconnect to a Mac that is
        // awake, so the assertion has to be up before anyone dials in.
        refreshSleepAssertion()
        let remembered = preferences.fleetPort.flatMap(NWEndpoint.Port.init(rawValue:))
        let requested = port ?? boundPort ?? remembered
        // Nothing holds the remembered port while Flight Deck is not running, so it is a
        // preference and not a claim: if it is taken, the listener still has to come up. A
        // phone that has to rediscover is a nuisance; a Mac with no listener is a dead feature.
        //
        // Deliberately NOT extended to the reload path (`boundPort != nil`) or to an explicit
        // `port:`. Every arm, expiry and revocation calls `start()` to rotate keys, and that
        // rebind of the same port has a documented `EADDRINUSE` race with the listener it just
        // released — see `FleetSocketServer.start`. Falling back there would let a routine key
        // reload quietly move the listener out from under the endpoints in the pairing code
        // `arm()` built moments earlier and under every paired phone at once, which is the very
        // failure this whole change exists to remove. A failed reload throws, exactly as before.
        let mayFallBack = port == nil && boundPort == nil && requested != nil
        let bound: NWEndpoint.Port
        do {
            bound = try await bind(port: requested)
        } catch {
            guard mayFallBack else { throw error }
            Self.logger.error(
                "fleet listener could not rebind remembered port \(requested?.rawValue ?? 0, privacy: .public), asking the OS for another: \(String(describing: error), privacy: .public)"
            )
            bound = try await bind(port: nil)
        }
        boundPort = bound
        // The port the OS chose after a fallback is remembered too, or the next launch keeps
        // asking for one that is never coming back.
        preferences.rememberFleetPort(bound.rawValue)
        Self.logger.info("fleet listener bound to port \(bound.rawValue, privacy: .public)")
        return bound
    }

    /// The keys are read per attempt rather than hoisted, so the fallback bind cannot install a
    /// key set that a window expiring between the two attempts has already invalidated.
    private func bind(port: NWEndpoint.Port?) async throws -> NWEndpoint.Port {
        try await server.start(
            keys: preferences.deviceKeys(at: armer.currentTime),
            port: port,
            serviceName: serviceName
        )
    }

    func stop() {
        // Directly, because this is not a `pending` clear: the process is going away and the
        // window's key goes with it. See `closePairingListener()` for the rule that makes
        // these two the only direct calls left.
        closePairingListener()
        // Released here and not left to the attachment signal: `server.stop()` empties the
        // attached set, and an assertion keyed on that would survive a stop that unpaired
        // everything.
        holdSleepAwake(false)
        // `server.stop()` drops every attachment through `cancelConnections()`, which fires
        // `onAttachedSlotsChanged` itself — see `wireHandlers()` — so `attachedSlots` empties
        // on the main queue's next turn; nothing to clear here.
        //
        // The local server unlinks the socket file too, so the next launch binds cleanly
        // instead of finding a stale path. `sync`, because a stop is a teardown its caller
        // goes on to depend on, and nothing on `socketQueue` ever waits for main.
        let server = self.server, localServer = self.localServer
        Self.socketQueue.sync {
            server.stop()
            localServer.stop()
        }
    }

    /// Restarts the listener so a changed key set takes effect. Every arm, expiry and
    /// revocation calls this, so it runs far more often than "revocation is rare" suggests —
    /// see the note on `FleetSocketServer.stop()` in Task 4.
    ///
    /// It restarts the fleet listener only — the pairing listener's lifetime is the window's,
    /// not the key set's, and rebinding it here would move a port a phone is mid-exchange on.
    func reloadKeys() async throws { try await start() }

    /// Opens a pairing window: mints the code, publishes the provisional key, and brings up
    /// the pairing listener the phone will type that code at.
    ///
    /// The provisional slot is written to Preferences *before* the listener restarts,
    /// because the phone cannot complete a handshake against a key the listener does not
    /// hold — "armed" and "the key is live" are the same instant by construction.
    func arm() async throws -> ArmedPairing {
        // Before anything else: a second `arm()` must not leave the previous window's listener
        // answering on its old port with its old code. `cancel()` is what closes it — it
        // clears `pending` unconditionally, and the listener follows `pending`.
        armer.cancel()
        preferences.pairedDevices
            .filter(\.isProvisional)
            .forEach { preferences.revokeDevice(slot: $0.slot) }

        // A code built before the listener bound would carry `host:0` endpoints — the phone
        // would race candidates that can never connect, and the failure would look like a
        // network problem rather than a Mac that was not listening yet. Refuse instead.
        guard let boundPort else { throw FleetSocketError.didNotBind }
        let port = boundPort.rawValue
        let macName = Host.current().localizedName ?? "Mac"
        let armed = armer.arm(
            macName: macName,
            serviceName: serviceName,
            // `routable`, not `current`: loopback is enumerated and ranked last, but `current`
            // still returns it, and `127.0.0.1:<port>` packs into the QR as happily as any
            // other IPv4:port. On a Wi-Fi-only Mac — no VPN, no VMs, no Internet Sharing, so
            // just `lo0` and `en0` — that spends the code's second slot on a dial the phone
            // makes to itself. The limit is the payload's own cap, so the filtering happens
            // BEFORE the slots are allocated rather than after.
            endpoints: LocalEndpoints.routable(
                port: port, limit: PairingPayload.maxEndpoints
            )
        )
        if let pending = armer.pending {
            preferences.upsert(pending)
            if let armedUntil = pending.armedUntil { scheduleExpiry(at: armedUntil) }
        }
        try await reloadKeys()

        pairing.onPaired = { [weak self] in
            // Deferred by one main-actor turn on purpose. `PairingListener` fires this from
            // the sealed frame's own send completion — so the frame is already in the stack
            // and a graceful `cancel()` orders its FIN behind it — but this still runs inside
            // the listener's own connection callback, and `closePairingListener()` cancels
            // the very connection that callback is holding. The hop takes teardown out from
            // under the handler reacting to it. It is not redundant: `cancel()` does NOT
            // flush a send the stack has not yet taken (see `PairingListener.stop()` for the
            // `POSIXErrorCode 89` measurement), so the ordering here is load-bearing, not
            // stylistic.
            Task { @MainActor [weak self] in self?.closePairingListener() }
        }
        pairing.onAttemptsExhausted = { [weak self] in
            // Three failures burn the window (§7): the provisional key is revoked and the
            // user re-arms. `cancelArming` is the same path the Cancel button takes, and the
            // same one-turn hop, for the same reason — this fires from the send completion of
            // the `.attemptsExhausted` reject.
            Task { @MainActor [weak self] in try? await self?.cancelArming() }
        }
        pairingPort = try await pairing.start(
            code: armed.code, key: armed.payload.key, macName: macName,
            serviceName: serviceName, port: nil
        )
        return armed
    }

    /// The one place the pairing listener is torn down, so every route that closes a window
    /// closes it identically (invariant 2). `pairingPort` is cleared with it because the two
    /// are one fact: a port with no listener behind it is exactly the state that made
    /// "is a window open?" answerable two ways.
    ///
    /// **The rule, which is what to check at a call site — not a list of routes:
    /// the pairing listener's lifetime is `armer.pending`'s lifetime.** Every route that
    /// clears `pending` closes the listener, and it is `PairingArmer.onWindowClosed` that
    /// makes that true rather than any enumeration here: the armer clears `pending` in exactly
    /// one place and fires from it, so cancel, expiry, a claimed slot and anything added later
    /// are all covered without naming them.
    ///
    /// The two direct calls that remain are the two that are *not* a `pending` clear, and each
    /// closes the listener strictly inside `pending`'s life, which the rule permits:
    /// `stop()`, where the process is going away and the window's key dies with it; and the
    /// success path's `onPaired`, which closes the moment the sealed key is out — a turn
    /// before the phone attaches and `claim` clears `pending`.
    ///
    /// The enumerated version of this shipped first and was wrong. It read "success" as
    /// `PairingListener.onPaired` and missed the QR, which is the other success and touches
    /// this socket not at all; the window stayed open, and its code stayed a live key, for as
    /// long as the app ran.
    private func closePairingListener() {
        pairing.stop()
        pairingPort = nil
    }

    func cancelArming() async throws {
        expiryTask?.cancel()
        if let pending = armer.pending { preferences.revokeDevice(slot: pending.slot) }
        // Closes the pairing listener too — see `closePairingListener()` for why that is the
        // armer's job and not a line here.
        armer.cancel()
        try await reloadKeys()
    }

    /// Schedules the window's own expiry, so a code stops being a key on time whether or not
    /// anything is still on screen.
    ///
    /// The pairing sheet also calls `expireArming()` on a timer, but that timer dies with the
    /// sheet: dismissing it early — ⌘W, clicking away, quitting — used to leave the key live
    /// indefinitely. `deviceKeys(at:)` already refuses an expired key, so this is belt to that
    /// braces: it makes the *listener* drop it promptly rather than at the next reload.
    ///
    /// The delay is measured against `armer.currentTime`, not `Date()`: `deadline` lives in
    /// the armer's clock domain, and under a test's injected clock that is not real wall
    /// time. Subtracting real `Date()` from a deadline computed on a fixed 1970 test clock
    /// produced a negative delay — an immediate, spurious expiry that revoked a device before
    /// its own handshake could complete.
    private func scheduleExpiry(at deadline: Date) {
        expiryTask?.cancel()
        let seconds = deadline.timeIntervalSince(armer.currentTime)
        expiryTask = Task { [weak self] in
            if seconds > 0 { try? await Task.sleep(for: .seconds(seconds)) }
            guard !Task.isCancelled else { return }
            try? await self?.expireArming()
        }
    }

    /// Drops a window that ran out. Called on a timer by the pairing sheet, and again before
    /// the sheet closes, so an expired code stops being a key rather than merely stopping
    /// being drawn.
    func expireArming() async throws {
        guard let pending = armer.pending else { return }
        // Closes the pairing listener when — and only when — it actually clears the window;
        // `expire()` declines at the instant the window ends, and the guard below is that.
        armer.expire()
        guard armer.pending == nil else { return }
        preferences.revokeDevice(slot: pending.slot)
        try await reloadKeys()
    }

    /// Test seam: points the store, the prompt service and the plan gates at one voice-turn
    /// writer, so a loopback test can read the marker from a temp directory instead of the
    /// developer's real event directory. No production caller.
    var voiceTurnsForTesting: VoiceTurnWriter {
        get { prompts.voiceTurns }
        set {
            store.voiceTurns = newValue
            prompts.voiceTurns = newValue
            planGates.voiceTurns = newValue
        }
    }

    /// Test seam, forwarding to `PromptService.tail` — the same seam `PromptServiceTests`
    /// substitutes, reached through here because `prompts` is private and a loopback test has
    /// no other way to put a transcript in front of it. No production caller.
    var promptTailForTesting: @Sendable (URL, Int) -> (lines: [SourceLine], hasMore: Bool) {
        get { prompts.tail }
        set { prompts.tail = newValue }
    }

    /// Test seam, forwarding to `PromptService.lifecycleSink` — the one destination both halves
    /// of the prompt log file through, so substituting it here captures the push side and the
    /// answer side together. No production caller.
    ///
    /// Every fleet test sets this, because the default sink appends to the developer's real
    /// `~/Library/Logs/flight-deck-prompt.log`; see `FleetTestHarness`.
    var promptLifecycleForTesting: (PromptLifecycleRecord) -> Void {
        get { prompts.lifecycleSink }
        set { prompts.lifecycleSink = newValue }
    }

    /// Every phone attached right now, as `onHello` saw it.
    ///
    /// Exposed for `AnswerTrigger`'s `logs` op and for nothing else. A list rather than the
    /// `attachedSlots` set already published above, because a log fetch needs what that set
    /// throws away: the connection to address, the name to print beside the answer, and the
    /// capabilities that decide whether this phone can be asked at all.
    var attachedClients: [FleetAttachment] {
        let server = self.server
        return Self.socketQueue.sync { server.attachments }
    }

    /// Ask one attached phone for its own log. See `PhoneRequest` for why the Mac may ask this
    /// at all, and `FleetSocketServer.request` for what the completion promises: exactly one
    /// answer, `.disconnected` when there is no such connection, `unsupported_peer` for a phone
    /// that never claimed it could answer, and `timed_out` for one that simply did not.
    ///
    /// Nothing here writes and nothing enters `FleetSnapshot` — the same property every
    /// request handler in `wireHandlers()` keeps, and the reason `ServerFrame.phoneRequest`
    /// carries no `seq`: a diagnostic fetch is not fleet state, so there is nothing for
    /// `FleetReplicator`'s drift check to guard.
    func fetchPhoneLogs(
        from client: UUID, seconds: Int, limit: Int,
        then completion: @escaping (Result<WirePhoneLogs, FleetRequestError>) -> Void
    ) {
        let server = self.server
        Self.socketQueue.async {
            server.request(.logs(seconds: seconds, limit: limit), of: client) { result in
                DispatchQueue.main.async { completion(result) }
            }
        }
    }

    /// Convenience for the tests and for nothing else — production dials a discovered or
    /// remembered endpoint, never a hard-coded host.
    func loopbackEndpoint() throws -> NWEndpoint {
        guard let boundPort else { throw FleetSocketError.didNotBind }
        return .hostPort(host: "127.0.0.1", port: boundPort)
    }

    /// A device said hello. If it is the one the user just armed for, this is the instant
    /// pairing completes — there is no separate pairing exchange, because a completed
    /// TLS-PSK handshake already proved everything a pairing exchange would have.
    private func noteAttached(_ attachment: FleetAttachment) {
        guard let slot = attachment.slot else { return }
        // `attachedSlots` is not touched here: `wireHandlers()`'s `onAttachedSlotsChanged`
        // already reflects this attachment by the time `onHello` — and therefore this
        // method — runs; see `FleetSocketServer.accept()`'s ordering.
        let now = Date()
        // `claim` closing the pairing window closes the pairing listener with it, through
        // `PairingArmer.onWindowClosed`. Deliberately not a `closePairingListener()` in the
        // branch body: `claim` clears `pending` from inside the *first* condition of this
        // `if`, and the second one can fail on its own, so a line in here would be a route
        // that closes the window and leaves the listener up.
        if armer.claim(slot: slot), var device = preferences.pairedDevices.first(where: { $0.slot == slot }) {
            expiryTask?.cancel()
            device.pairedAt = now
            device.armedUntil = nil
            device.lastSeenAt = now
            preferences.upsert(device)
        } else {
            preferences.noteDeviceSeen(slot: slot, at: now)
        }
        // After the upsert above, not before: on the pairing attach that branch writes the
        // whole provisional device back, which would put the placeholder name straight over
        // an adopted one. Every attach, not just the first — the user may have renamed the
        // phone since — and `adoptClaimedName` is what keeps that from overwriting a name
        // the user chose here instead.
        if let claimed = attachment.name?.trimmingCharacters(in: .whitespacesAndNewlines),
           !claimed.isEmpty {
            preferences.adoptClaimedName(slot: slot, claimed)
        }
    }

    /// The old `apply` arm, now awaited to the end so the reply can name the tab. The checks and
    /// their order are unchanged: project first (a stale phone gets `unknown_project` without the
    /// Mac waking its display), then the display, then the menu row re-resolved against today's
    /// menu, falling back to the project's defaults rather than an account nobody chose.
    private func createSession(_ command: FleetCommand, cid: Int) async -> ServerFrame {
        guard case .newSession(let project, let agent, let accountIndex, let model, let effort, let worktree, let base) = command
        else {
            return .err(cid: cid, code: "unhandled")
        }
        guard let path = store.projectPath(project) else { return .err(cid: cid, code: "unknown_project") }
        // A model or effort is for one agent's flags, so it never falls back to the project's
        // defaults the way a stale menu row does below: that would open the tab on a model
        // nobody chose.
        var overrides: LaunchOverrides?
        if model != nil || effort != nil {
            guard let agent, let picked = AgentID(rawValue: agent) else {
                return .err(cid: cid, code: "needs_agent", message: "--model and --effort need --agent")
            }
            guard let capabilities = store.routingCapabilities.capabilities(for: picked) else {
                return .err(cid: cid, code: "unsupported_override",
                            message: "\(picked.displayName) takes no model or effort here")
            }
            if let effort {
                guard let levels = capabilities.knobSchema["effort"] else {
                    return .err(cid: cid, code: "unsupported_override",
                                message: "\(picked.displayName) has no separate effort; name it in the model")
                }
                guard levels.contains(effort) else {
                    return .err(cid: cid, code: "unsupported_override",
                                message: "\(picked.displayName) effort is one of: \(levels.joined(separator: ", "))")
                }
            }
            overrides = LaunchOverrides(model: model, knobs: effort.map { ["effort": $0] } ?? [:])
        }
        if !store.canCreateTerminal, !(await store.awaitTerminalCreatable()) {
            return .err(cid: cid, code: "terminal_unavailable")
        }
        guard store.ensureTerminalCreatable() else { return .err(cid: cid, code: "terminal_unavailable") }

        // Last of the checks, since it is the first thing here that changes anything on disk. The
        // tab stays filed under the project and runs in the worktree, as a teleport tab does.
        var worktreePath: String?
        if let worktree {
            do {
                worktreePath = try await Task.detached {
                    try TabWorktree.create(checkout: path, name: worktree, base: base)
                }.value
            } catch let refusal as TabWorktreeError {
                return .err(cid: cid, code: refusal.code, message: refusal.message)
            } catch {
                return .err(cid: cid, code: TabWorktreeError.gitFailed("").code, message: String(describing: error))
            }
        }
        let opened = { (id: UUID) -> ServerFrame in
            worktreePath.map { .sessionWorktree(cid: cid, id, path: $0) } ?? .session(cid: cid, id)
        }

        if let agent, let accountIndex, let picked = AgentID(rawValue: agent),
           let choice = NewSessionOptionsProjection.account(forAgent: agent, index: accountIndex,
                                                            in: menuEntries(forProjectAt: path)) {
            // A pool row names no account (the project's pool leases one, as ⌘N does), and
            // neither does a built-in row (the agent has no account: its built-in home runs).
            var account: UUID?
            if case .account(let id) = choice { account = id }
            // `selecting: false`: a client's `+` must not move the desk's selection.
            switch await store.createSession(agent: picked, in: path, account: account, selecting: false,
                                             overrides: overrides, transcriptDirectory: worktreePath) {
            case .success(let id) where store.sessionExists(id):
                return opened(id)
            case .success:
                return .err(cid: cid, code: "launch_failed")
            case .failure(let error):
                Self.logger.error("new session from a client failed to launch: \(String(describing: error), privacy: .public)")
                return .err(cid: cid, code: "launch_failed",
                            message: overrides == nil ? nil : String(describing: error))
            }
        }
        if overrides != nil {
            return .err(cid: cid, code: "launch_failed", message: "no such agent/account row for this project")
        }
        // A plain `+`, or a menu row that no longer matches: the project's defaults.
        switch await store.newSession(inProject: project, transcriptDirectory: worktreePath) {
        case nil:
            return .err(cid: cid, code: "unknown_project")
        case .success(let id) where store.sessionExists(id):
            return opened(id)
        case .success:
            return .err(cid: cid, code: "launch_failed")
        case .failure(let refusal):
            // The reason goes in `message`: without it, `flightdeck new` prints only
            // `launch_failed`, and the cause can only be found by repeating the launch with an override.
            return .err(cid: cid, code: "launch_failed", message: refusal.error?.errorDescription)
        }
    }

    /// `swarm.pause/resume/stop`: with a swarm id, that one swarm, refused as `no_swarm` unless it
    /// is one of `project`'s; without one, every live swarm in the project (an older phone's form).
    /// The refusal code, or nil once it is done.
    private func swarmControl(
        _ project: UUID, _ swarm: UUID?,
        one: (SwarmService, UUID) -> Bool, all: (SwarmService, String) -> Bool
    ) -> String? {
        guard let path = store.projectPath(project) else { return "unknown_project" }
        guard let service = store.swarmServiceIfBuilt else { return "no_swarm" }
        guard let swarm else { return all(service, path) ? nil : "no_swarm" }
        guard service.records(forProject: path).contains(where: { $0.id == swarm }), one(service, swarm) else {
            return "no_swarm"
        }
        return nil
    }

    /// `swarm.why`'s answer: the reconciler's line from its last pass, the intake whose members
    /// include the task, and that intake's live swarm. With no reconciler running, no plan names
    /// the task, which is the reconciler's own answer for a task no plan names.
    private func swarmWhy(task: String, project path: String) -> WireSwarmWhy {
        guard let reconciler = store.swarmReconcilerIfStarted else {
            return WireSwarmWhy(task: task, reason: TaskWhy.notAdmitted.line, intake: nil, swarm: nil)
        }
        // Membership gives a task one owner; the smallest id only makes a tie impossible to flap.
        let intake = reconciler.plans[SwarmService.key(path)]?.members
            .filter { $0.value.contains(task) }.keys.min { $0.uuidString < $1.uuidString }
        let swarm = intake.flatMap { intake in
            store.swarmServiceIfBuilt?.records(forProject: path).last { $0.intake == intake && $0.state != .stopped }?.id
        }
        return WireSwarmWhy(task: task, reason: reconciler.why(task: task, project: path).line, intake: intake, swarm: swarm)
    }

    private func apply(
        _ command: FleetCommand, from client: FleetAttachment, cid: Int
    ) -> ServerFrame {
        switch command {
        case .viewing(let session):
            // Keyed on the CONNECTION id, not the pairing slot: one phone reconnecting is two
            // connections, and keying on the slot would let a dead connection's presence
            // outlive it until the new one happened to report something.
            //
            // No `sessionExists` guard. Presence is cosmetic, and a phone that opened a tab
            // the Mac closed a moment ago should get silence rather than an error it cannot
            // act on — the badge simply has nothing to attach to.
            if let session { viewingByClient[client.id] = session }
            else { viewingByClient.removeValue(forKey: client.id) }
            publishPhonePresence()
        case .markRead(let id):
            guard store.sessionExists(id) else { return .err(cid: cid, code: "unknown_session") }
            store.markRead(id)
        case .markUnread(let id):
            guard store.sessionExists(id) else { return .err(cid: cid, code: "unknown_session") }
            store.markUnread(id)
        case .renameSession(let id, let title):
            guard store.sessionExists(id) else { return .err(cid: cid, code: "unknown_session") }
            // The store refuses a title its agent cannot use — empty after sanitising, or all
            // metacharacters for an agent renamed down a pty. Answered rather than swallowed,
            // so the phone can say why instead of showing a name that never took.
            guard store.rename(id, to: title) else {
                return .err(cid: cid, code: "rejected_title")
            }
        case .closeSession(let id):
            guard store.sessionExists(id) else { return .err(cid: cid, code: "unknown_session") }
            // `recordingHistory` left at its default, so a tab closed from the phone can be
            // reopened by the same undo a tab closed on the Mac can. A phone-specific close
            // that skipped history would be the one destructive action with no way back.
            store.closeSession(id)
        case .reopenClosed(let session):
            // No `guard`, and deliberately no `err`. The entry may have gone since the phone
            // last asked — ⌘⇧T consumed it, or it aged past `ClosedSessionHistory.depth` — and
            // `reopenClosedSession` is a no-op on an id it does not hold. Both outcomes leave
            // the tab visible in the fleet list or genuinely gone, so a refusal would tell the
            // phone nothing it cannot already see. Compare `newSession`'s stale-`accountIndex`
            // fallback, which is refused for the opposite reason: there, a silent wrong account
            // is worse than an error.
            //
            // The display is the one refusal, as it is for `newSession`: a reopen builds a
            // terminal, and one built with the display asleep is inert from birth — the tab
            // comes back with no terminal and its history entry already spent (2026-10-14).
            guard store.ensureTerminalCreatable() else {
                return .err(cid: cid, code: "terminal_unavailable")
            }
            store.reopenClosedSession(id: session)
        case .bookmark(let id, let action):
            store.bookmarks?.perform(action, on: id)
        case .setProjectCollapsed(let id, let isCollapsed):
            guard store.projectExists(id) else { return .err(cid: cid, code: "unknown_project") }
            store.setCollapsed(isCollapsed, forProjectAt: id)
        case .newSession:
            // Routed to `createSession(_:cid:)` by `handleCommand` before `apply` is ever reached.
            assertionFailure("session.new is answered by createSession(_:cid:)")
            return .err(cid: cid, code: "unhandled")
        case .prompt(let id, let token, let text, let voice):
            // Every refusal, "no such tab" included, is the store's to make: it is the only
            // thing that knows the tab's agent, its status and whether it has a surface, and
            // splitting the checks across two files is how they drift. `sessionExists` above
            // stays where it is for the two commands that have nothing else to check.
            //
            // No validation is repeated here and none should be added. §5's rule is that a
            // command with no existing store method gets one added to the store rather than a
            // special case in the replicator; this is that method.
            if let code = store.submitPrompt(text, token: token, to: id, voice: voice).errorCode {
                return .err(cid: cid, code: code)
            }
        case .intakeTape(let id, let token, let command, let stage):
            // No validation here — `IntakeService.phoneTape` is the one place that knows the
            // tape and the rules (the store-method rule stated at `.prompt`).
            if let code = store.intakeService.phoneTape(id, token: token, command: command, stage: stage) {
                return .err(cid: cid, code: code)
            }
        case .intakeRetry(let id, let token):
            if let code = store.intakeService.phoneRetry(id, token: token) {
                return .err(cid: cid, code: code)
            }
        case .intakeDefaultPlay(let id, let token, let mode):
            if let code = store.intakeService.phoneDefaultPlay(id, token: token, mode: mode) {
                return .err(cid: cid, code: code)
            }
        case .intakeNote(let id, let token, let noteID, let kind, let text, let checkpoint, let block, let quote):
            if let code = store.intakeService.phoneNote(
                id, token: token, noteID: noteID, kind: kind, text: text,
                checkpoint: checkpoint, block: block, quote: quote
            ) {
                return .err(cid: cid, code: code)
            }
        case .intakeRemoveNote(let id, let token, let noteID):
            if let code = store.intakeService.phoneRemoveNote(id, token: token, noteID: noteID) {
                return .err(cid: cid, code: code)
            }
        case .intakeSetNoteKind(let id, let token, let noteID, let kind):
            if let code = store.intakeService.phoneSetNoteKind(id, token: token, noteID: noteID, kind: kind) {
                return .err(cid: cid, code: code)
            }
        case .intakeChoose(let id, let token, let preset):
            if let code = store.intakeService.phoneChoose(id, token: token, preset: preset) {
                return .err(cid: cid, code: code)
            }
        case .intakeAnswer(let id, let token, let round, let digest, let answers):
            if let code = store.intakeService.phoneAnswer(id, round: round, digest: digest, answers: answers, token: token) {
                return .err(cid: cid, code: code)
            }
        case .intakeStart(let id, let token, let preset, let config, let base):
            if let code = store.intakeService.phoneStart(id, token: token, preset: preset, config: config, base: base) {
                return .err(cid: cid, code: code)
            }
        case .intakeRounds(let id, let token, let config, let base):
            if let code = store.intakeService.phoneRounds(id, token: token, config: config, base: base) {
                return .err(cid: cid, code: code)
            }
        case .intakeThreadSend(let id, let token, let threadID, let anchor, let text):
            // Every thread refusal is `IntakeService`'s (`IntakeService+PhoneThreads`), as for
            // the sibling intake ops.
            if let code = store.intakeService.phoneThreadSend(id, token: token, threadID: threadID, anchor: anchor, text: text) {
                return .err(cid: cid, code: code)
            }
        case .intakeThreadAnswer(let id, let token, let threadID, let answers, let turn):
            if let code = store.intakeService.phoneThreadAnswer(id, token: token, threadID: threadID, answers: answers,
                                                                turn: turn) {
                return .err(cid: cid, code: code)
            }
        case .intakeThreadResolve(let id, let token, let threadID):
            if let code = store.intakeService.phoneThreadResolve(id, token: token, threadID: threadID) {
                return .err(cid: cid, code: code)
            }
        case .intakeThreadStop(let id, let token, let threadID):
            if let code = store.intakeService.phoneThreadStop(id, token: token, threadID: threadID) {
                return .err(cid: cid, code: code)
            }
        case .intakeDiffDecide(let id, let token, let threadID, let diffID, let accept):
            if let code = store.intakeService.phoneDiffDecide(id, token: token, threadID: threadID, diffID: diffID,
                                                               accept: accept) {
                return .err(cid: cid, code: code)
            }
        case .intakeCreate:
            // Routed to `handleCommand`'s own arm before `apply` is ever reached.
            assertionFailure("intake.create is answered by handleCommand")
            return .err(cid: cid, code: "unhandled")
        case .intakeReviewOp(let id, let token, let op, let action):
            if let code = store.intakeService.phoneReviewOp(id, token: token, op: op, action: action) {
                return .err(cid: cid, code: code)
            }
        case .intakeReviewEdit(let id, let token, let action, let task, let fields, let other):
            if let code = store.intakeService.phoneReviewEdit(id, token: token, action: action, task: task, fields: fields, other: other) {
                return .err(cid: cid, code: code)
            }
        case .intakeRelease:
            // Routed to `handleCommand`'s own arm before `apply` is ever reached.
            assertionFailure("intake.release is answered by handleCommand")
            return .err(cid: cid, code: "unhandled")
        case .intakeSendBack(let id, let token, let note, let chosen):
            if let code = store.intakeService.phoneSendBack(id, token: token, note: note, chosen: chosen) {
                return .err(cid: cid, code: code)
            }
        case .intakeBlockerReply(let id, let token, let task, let blockerKey, let answers, let note):
            if let code = store.intakeService.phoneBlockerReply(id, token: token, task: task, blockerKey: blockerKey,
                                                                answers: answers, note: note) {
                return .err(cid: cid, code: code)
            }
        case .intakeDiscard(let id, let token):
            if let code = store.intakeService.phoneDiscard(id, token: token) { return .err(cid: cid, code: code) }
        case .intakeArchive(let id, let token, let stopRunning):
            if let code = store.intakeService.phoneArchive(id, token: token, stopRunning: stopRunning) {
                return .err(cid: cid, code: code)
            }
        case .intakeUnarchive(let id, let token):
            if let code = store.intakeService.phoneUnarchive(id, token: token) { return .err(cid: cid, code: code) }
        case .setFlightControl:
            // Routed to `handleCommand`'s own arm before `apply` is ever reached.
            assertionFailure("project.flightControl is answered by handleCommand")
            return .err(cid: cid, code: "unhandled")
        case .swarmPause(let project, let swarm):
            if let code = swarmControl(project, swarm, one: { $0.pause(swarm: $1) }, all: { $0.pause(project: $1) }) {
                return .err(cid: cid, code: code)
            }
        case .swarmResume(let project, let swarm):
            if let code = swarmControl(project, swarm, one: { $0.resume(swarm: $1) }, all: { $0.resume(project: $1) }) {
                return .err(cid: cid, code: code)
            }
        case .swarmStart:
            // Routed to `handleCommand`'s own arm before `apply` is ever reached.
            assertionFailure("swarm.start is answered by handleCommand")
            return .err(cid: cid, code: "unhandled")
        case .swarmStop(let project, let swarm):
            if let code = swarmControl(project, swarm, one: { $0.stop(swarm: $1) }, all: { $0.stop(project: $1) }) {
                return .err(cid: cid, code: code)
            }
        case .handoffConfirm(let id):
            guard store.swarmServiceIfBuilt?.confirmHandoff(session: id) == true else { return .err(cid: cid, code: "no_handoff") }
        case .handoffDecline(let id):
            guard store.swarmServiceIfBuilt?.declineHandoff(session: id) == true else { return .err(cid: cid, code: "no_handoff") }
        case .reportLostMessage(let token, let report):
            // Acked unconditionally and logged by the service: the phone's job ends when the
            // Mac has the report, and whether an agent is dispatched (no Flight Deck project
            // open, a rate limit) is no business of its own and never a reason to resend.
            // The service dedupes on `token`, so a resend after a lost ack costs nothing.
            lostMessages.handle(token: token, report: report)
        case .answerPrompt(let id, let token, let call, let answer, let agent, let voice):
            // Every refusal is the service's and the store's to make, for the reason `.prompt`
            // states: they are the only things that know the tab's agent, its status, its
            // transcript and its screen, and splitting the checks across two files is how they
            // drift. No validation is repeated here and none should be added — not even the
            // `sessionExists` the two read marks do, which `PromptService` answers as
            // `unknown_session` from the source it has to resolve anyway.
            //
            // Synchronous, and it must stay synchronous: this arm, unlike `.newSession`,
            // always answers inline on the way out of `apply`, and `PromptService.answer`'s
            // read is a tail sized for exactly that.
            if case .failure(let code) = prompts.answer(
                session: id, agent: agent, call: call, answer: answer, token: token, voice: voice
            ) {
                return .err(cid: cid, code: code.code)
            }
        case .annotatePlan, .resolvePlan:
            // Routed to `handleCommand`'s own arm before `apply` is ever reached.
            assertionFailure("plan commands are answered by handleCommand")
            return .err(cid: cid, code: "unhandled")
        case .abortPrompt(let id, let token):
            // Gated here, before the store is touched at all — unlike every other refusal on
            // this path, which is the store's alone to make. `allowsBlockedPromptAbort` is not
            // a fact about this session's agent, status, transcript or screen the way those
            // refusals are; it is a standing choice about whether this Mac permits a blind
            // keystroke at all, and the store has no such concept to ask.
            //
            // The code is `abort_disabled`, deliberately not `unsupported_agent` — the store's
            // own code for "this build cannot drive that agent's terminal." Reusing it here
            // would tell a phone the wrong thing about a session `PromptService.openPrompt`
            // would happily drive: a codex approval list, for instance, is fully drivable and
            // only unnameable, which `unsupported_agent` denies outright and untruthfully.
            //
            // Recorded directly through `prompts.lifecycleSink` rather than through the store,
            // because the store is never reached on this branch and so never gets the chance to
            // write its own `.aborted` record — the same reason `PromptService.answer` records
            // its own refusals rather than leaving that to `SessionStore.answerPrompt`.
            //
            // `probe: .unavailable` and not a derivation taken here: this branch refuses before
            // any transcript is read, and the record must say what this Mac *consulted*, not
            // what it could have. Running the probe just to fill the field in would make a
            // refused abort cost a tail read and would report a belief no decision was made on.
            guard preferences.allowsBlockedPromptAbort else {
                prompts.lifecycleSink(PromptLifecycleRecord(
                    session: id,
                    event: .aborted(code: "abort_disabled", sent: false, probe: .unavailable)
                ))
                return .err(cid: cid, code: "abort_disabled")
            }
            if let code = store.abortPrompt(in: id, token: token).errorCode {
                return .err(cid: cid, code: code)
            }
        case .interruptSession(let id):
            if let code = store.interruptSession(id) { return .err(cid: cid, code: code) }
        }
        // `ack` means dispatched, not done. For the two read marks the observable effect is
        // the northbound `session.unread` event the store call just recorded; for a prompt it
        // is the `.userTurn` the agent writes into its own transcript, and for an answer the
        // `tool_result` closing the call — both read back over the history channel. One rule
        // for all four, which is why they share a frame. An answer is dispatched at the
        // keystroke: `SessionStore.drive` re-reads the screen after the repaint and declines
        // to press Return on a row that no longer says what was asked for, and that refusal
        // arrives too late to be a reply. It is recoverable by the person at the keyboard;
        // a wrong Return would not have been.
        return .ack(cid: cid)
    }
}

/// `FleetService.socketLog`: the socket queue's copy of the replicator's log. Touched only on
/// `FleetService.socketQueue`, which is the whole of its thread safety.
private final class SocketLog: @unchecked Sendable {
    var log: FleetEventLog

    init(_ log: FleetEventLog) { self.log = log }

    /// A replay when the ring can serve it, a snapshot when it cannot. The explicit
    /// re-snapshot is the point: silently resuming from wherever the server happens to be is
    /// how a phone ends up confidently displaying a fleet that no longer exists.
    ///
    /// A replay ends with `caughtUp` for a client that decodes it — empty replays included,
    /// which are the reason it exists (see `ServerFrame.caughtUp`). `epoch` is the client's
    /// claim from its `hello`; see `FleetEventLog.resume(from:epoch:)`.
    func resumeFrames(
        from lastSeq: Int, epoch: String? = nil, caps: Set<String> = []
    ) -> [ServerFrame] {
        dispatchPrecondition(condition: .onQueue(FleetService.socketQueue))
        switch log.resume(from: lastSeq, epoch: epoch) {
        case .replay(let events):
            let replay: [ServerFrame] = events.map { .event(seq: $0.seq, $0.event) }
            return caps.contains(FleetCapability.caughtUp) ? replay + [.caughtUp] : replay
        case .resnapshot(let reason):
            let current = log.snapshot()
            return [.snapshot(
                seq: current.seq, fleet: current.fleet, reason: reason, epoch: log.epoch
            )]
        }
    }
}
