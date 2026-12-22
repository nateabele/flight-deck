import AppKit
import Combine
import FleetKit
import IntakeKit
import OSLog

/// Which harness, model and effort run triage.
struct TriageSettings: Equatable, Sendable {
    var agent: AgentID
    var model: String
    var effort: String

    // Detection-driven defaults: next plan (spec §6.2). Each profile's planning default, so
    // triage and the Rounds editor's `AvailableModels.defaults` can never disagree.
    static let codexDefault = TriageSettings(CodexProfile().defaultPlanningChoice)
    static let claudeDefault = TriageSettings(ClaudeProfile().defaultPlanningChoice)

    init(agent: AgentID, model: String, effort: String) {
        self.agent = agent; self.model = model; self.effort = effort
    }

    init(_ choice: ModelChoice) {
        self.init(agent: choice.agent, model: choice.model, effort: choice.effort)
    }

    /// codex when a `codex` is on the login shell's PATH (what `which codex` would say in the
    /// user's own terminal), claude otherwise. Resolves `LoginShellPath`, which spawns a login
    /// shell on first use — call it off the main actor.
    static func detect(path: String? = LoginShellPath.repairing()["PATH"]) -> TriageSettings {
        installed("codex", path: path) ? codexDefault : claudeDefault
    }

    /// The models planning rounds may seat, from the same PATH probe as `detect`: codex and
    /// claude defaults for whichever is installed. Neither found falls back to claude alone,
    /// exactly as `detect` does — `PresetExpansion` needs at least one model, and a round that
    /// then fails to find `claude` says so in its own diagnosis rather than never starting.
    ///
    /// Every OTHER harness this build can run (`AgentProfiles.headlessReady`) is offered only
    /// when its CLI is installed AND its profile's sign-in check passes — `probe` runs that
    /// check's read-only command. One that fails is recorded in `unavailable` with the reason,
    /// so the editor can say why it is missing; one that passes brings its listed models.
    /// `probe` is injectable so a test never spawns the operator's real CLIs.
    static func available(path: String? = LoginShellPath.repairing()["PATH"],
                          probe: SignInProbe = .system) -> AvailableModels {
        let codex = installed("codex", path: path), claude = installed("claude", path: path)
        var choices: [AgentID: ModelChoice] = [:]
        choices[.codex] = codex ? AvailableModels.defaults.codex : nil
        choices[.claude] = claude || !codex ? AvailableModels.defaults.claude : nil
        var models: [AgentID: [String]] = [:], unavailable: [AgentID: String] = [:]
        var options: [AgentID: [ModelOption]] = [:]
        for agent in AgentID.planningOrder where agent != .codex && agent != .claude
            && AgentProfiles.headlessReady.contains(agent) {
            let profile = AgentProfiles.profile(for: agent)
            guard let executable = executable(profile.binaryName, path: path) else {
                unavailable[agent] = "\(profile.id.displayName): not installed"
                continue
            }
            let check = profile.signInCheck
            let output = check.arguments.isEmpty ? nil : probe.run(executable, check.arguments, path ?? "")
            switch output.map(check.readiness) ?? .signedOut(hint: check.signedOutHint) {
            case .ready:
                let catalog = profile.modelCatalog
                var listed: [String] = []
                if let list = catalog.listArguments {
                    // grok's list command IS its sign-in check — one spawn, not two.
                    let listOutput = list == check.arguments ? output : probe.run(executable, list, path ?? "")
                    listed = listOutput.map { profile.parseModelList($0.stdout) } ?? []
                    // The same output names the models (agy's display names, opencode's `name`).
                    if let stdout = listOutput?.stdout, !listed.isEmpty {
                        options[agent] = ModelListSources.options(agent: agent, listStdout: stdout, profile: profile)
                    }
                }
                let offered = listed.isEmpty ? catalog.aliases : listed
                // A fresh seat is on Auto, which runs the agent's top model as each round starts
                // (`AutoModel`): a fixed id goes stale (agy retired `gemini-3.8-flash-high` and
                // every seat that named it halted). opencode has no ranking, so it keeps the CLI's
                // own default first.
                choices[agent] = AutoModel.supports(agent) ? profile.autoPlanningChoice
                    : ModelChoice(agent: agent, model: listed.first ?? catalog.defaultPlanningModel,
                                  effort: catalog.defaultPlanningEffort)
                if !offered.isEmpty { models[agent] = offered }
            case .signedOut(let hint):
                unavailable[agent] = hint
            case .notInstalled:
                unavailable[agent] = "\(profile.id.displayName): not installed"
            }
        }
        var available = AvailableModels(choices: choices)
        available.models = models
        available.options = options
        available.unavailable = unavailable
        return available
    }

    /// The closure form of the probe seam, for tests that only need (executable, arguments).
    static func available(path: String?, probe: @escaping (_ executable: String, _ arguments: [String]) -> SignInCheckOutput?)
        -> AvailableModels {
        available(path: path, probe: SignInProbe { executable, arguments, _ in probe(executable, arguments) })
    }

    private static func installed(_ tool: String, path: String?) -> Bool { executable(tool, path: path) != nil }

    static func executable(_ tool: String, path: String?) -> String? {
        (path ?? "").split(separator: ":").lazy.map { "\($0)/\(tool)" }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}

/// Runs a profile's read-only sign-in check for detection: the executable's full path, its
/// arguments, and the PATH to run it under; nil when it could not run or did not finish in
/// time. A seam so detection tests never spawn a real CLI.
struct SignInProbe: Sendable {
    var run: @Sendable (_ executable: String, _ arguments: [String], _ path: String) -> SignInCheckOutput?

    /// Output goes to temp FILES, not pipes: a CLI that leaves a helper process holding its
    /// stdout (grok has a background "leader") would block a pipe read forever, and this runs on
    /// every launch. 20 s: `agy models` asks Google's servers for the list (`grok models` reads
    /// a cached login in ~0.25 s) — long enough for a slow network, short enough that a hung
    /// CLI cannot keep a harness "detecting" forever (it is reported signed out instead).
    static let system = SignInProbe { executable, arguments, _ in
        guard !CodexTestGuard.isBlocking else { return nil }
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("fd-signin-\(UUID().uuidString)", isDirectory: true)
        guard (try? fm.createDirectory(at: dir, withIntermediateDirectories: true)) != nil else { return nil }
        defer { try? fm.removeItem(at: dir) }
        let outURL = dir.appendingPathComponent("stdout"), errURL = dir.appendingPathComponent("stderr")
        guard fm.createFile(atPath: outURL.path, contents: nil), fm.createFile(atPath: errURL.path, contents: nil),
              let out = try? FileHandle(forWritingTo: outURL), let err = try? FileHandle(forWritingTo: errURL) else { return nil }
        defer { try? out.close(); try? err.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        // The same environment a seat on this harness gets, so the check reads the same
        // login a round would use.
        process.environment = HeadlessCommand.environment(
            for: ((executable as NSString).lastPathComponent, arguments, []), base: LoginShellPath.repairing())
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = err
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { return nil }
        guard exited.wait(timeout: .now() + 20) == .success else {
            process.terminate()
            return nil
        }
        return SignInCheckOutput(stdout: (try? String(contentsOf: outURL, encoding: .utf8)) ?? "",
                                 stderr: (try? String(contentsOf: errURL, encoding: .utf8)) ?? "",
                                 exitCode: process.terminationStatus)
    }
}

/// The part of `IntakeRunnerController` the service drives — a seam so the service's tests
/// never spawn `fd-abduco`.
@MainActor
protocol IntakeRunnerControlling: AnyObject {
    func ensureRunning(_ id: UUID) -> Result<Void, RunnerStartError>
    /// `tape` is the caller's own fresh read of `tape.json`, when it has one — so a tick that
    /// already decoded it doesn't make the controller decode it again. nil reads it from disk.
    func isRunning(_ id: UUID, tape: Tape?) -> Bool
    func reap(_ id: UUID)
    /// Where the runner's `fd-abduco` socket lives, so launch can find a daemon left behind
    /// by an intake that has since stopped shaping.
    func socketPath(for id: UUID) -> String
    /// Each tick, with the shaping intakes: hand back the pool leases of runners that are gone
    /// and re-register those of live runners a previous launch spawned (unify brief R9).
    func syncAccountLeases(_ shaping: [UUID])
    /// A config about to be saved under a live round runner: resolves the accounts of the agents
    /// it adds into the runner's `accounts.json`. nil once covered, else the refusal.
    func coverAccounts(_ id: UUID, config: RoundConfig) -> String?
}

extension IntakeRunnerControlling {
    /// A controller that resolves no accounts holds no leases.
    func syncAccountLeases(_ shaping: [UUID]) {}
    func coverAccounts(_ id: UUID, config: RoundConfig) -> String? { nil }
}

extension IntakeRunnerController: IntakeRunnerControlling {}

/// What the review bar and the task views show for one intake in review: every op's drift
/// against the live graph, and whether release is allowed yet.
struct ReleaseReview {
    var intake: Intake
    /// Every op's drift, keyed by stable index — the change set's op index, while there is no
    /// review patch — as `TaskSet` reads it.
    var drift: [Int: OpDrift]
    var summary: String
    /// False while any `.drifted` op is neither confirmed nor dropped — releasing it as
    /// triaged would write over a change someone made since (spec §5.5).
    var canRelease: Bool
    /// The bead's state NOW, for every `.drifted` op, keyed by op index. Confirming drift
    /// releases against this, not the triage-time `pre` (`IntakeService.refreshing`), so
    /// the sheet has to show it too — an edit to a bead that was open at triage and is
    /// in progress now gets a holder and a delivery, and gating the rating picker on the
    /// stale `pre` would hide exactly the notice release is about to send.
    var livePre: [Int: Precondition] = [:]
    /// Every task the graph holds, id → title, as of this read — so the sheet names the tasks
    /// an edit, reopen, follow-up or dependency touches by title instead of by raw id.
    var titles: [String: String] = [:]
    /// What release will write to the repo and commit (spec §12, "Confirmation"), for every plan;
    /// nil for an intake with no plan (Single task) or when the export would refuse.
    var export: PlanExportPreview?
    /// Why release would refuse to export the plan, shown before Release is pressed (A-M4).
    var exportRefusal: String?
    /// What validation dropped from the change set (a citation of a removed visual or state).
    var visualWarnings: [String] = []
    /// Placeholder visuals with nothing made, which release must drop or keep as notes (A2-4).
    var unmadePlaceholders: [String] = []

    /// What release will treat as op `i`'s precondition: the live state for a drifted op,
    /// the triage-time `pre` otherwise.
    func effectivePre(_ i: Int) -> Precondition? {
        if let live = livePre[i] { return live }
        guard let ops = intake.changeSet?.ops, i < ops.count else { return nil }
        return switch ops[i] {
        case .editBead(_, _, let p, _), .reopen(_, _, let p), .followUp(_, _, _, _, let p, _): p
        default: nil
        }
    }
}

/// The optimistic "starting" state a start button leaves behind (spec §3.1, "No dead moments"):
/// set in the same main-actor turn as the click, so the card answers in well under 100 ms even
/// though the process behind it takes seconds to say anything.
struct PendingStart: Equatable {
    let kind: Kind
    let since: Date
    /// Nothing for `IntakeService.queuedAfter` since the click: still expected, but the card
    /// stops saying "starting" and shows a quiet queued row instead of a spinner that lies.
    var queued = false
    enum Kind: Equatable { case triage, round(PlannedRound?) }
}

/// The running round's seat files (`IntakeService.seatActivities`, `runRecords`, `seatResults`),
/// observable apart from the service: the only state that changes every second of a run.
///
/// Published per intake (`channel(_:)`), not as one object: with one, a beat on any shaping
/// intake redrew every reader of every intake — two shaping intakes redrew each other's live
/// cards every second. A write notifies only the channels whose intake's files changed.
@MainActor
final class SeatFeed {
    fileprivate(set) var activities: [UUID: [String: SeatActivity]] = [:] {
        didSet { notify(Self.changed(oldValue, activities)) }
    }
    fileprivate(set) var records: [UUID: [String: RunRecord]] = [:] {
        didSet { settled(Self.changed(oldValue, records)) }
    }
    fileprivate(set) var results: [UUID: [String: SeatResult]] = [:] {
        didSet { settled(Self.changed(oldValue, results)) }
    }
    /// Fired when a seat's `run.json` or `result.json` changes — the rate at which agents start
    /// and finish, never `activities`' once-a-second beat. `SessionStore` hangs the phone's
    /// intake summary refresh here: those files are what move "k of n agents", and they are
    /// deliberately not published through `IntakeService.objectWillChange`, so without this an
    /// agent finishing reached the phone only on an unrelated change or the 60 s tick.
    var onSettled: (() -> Void)?
    /// Kept for the service's lifetime, never dropped: a reader holds its channel, and a
    /// replacement made later would be one it never hears from.
    private var channels: [UUID: SeatChannel] = [:]

    /// What intake `id`'s readers observe.
    func channel(_ id: UUID) -> SeatChannel {
        if let channel = channels[id] { return channel }
        let channel = SeatChannel()
        channels[id] = channel
        return channel
    }

    /// Intake `id`'s seats, as the live card and the seat inspector take them.
    func files(_ id: UUID) -> SeatFiles {
        SeatFiles(activities: activities[id] ?? [:], records: records[id] ?? [:], results: results[id] ?? [:])
    }

    private func notify(_ ids: Set<UUID>) {
        for id in ids { channels[id]?.objectWillChange.send() }
    }

    private func settled(_ ids: Set<UUID>) {
        notify(ids)
        if !ids.isEmpty { onSettled?() }
    }

    private static func changed<V: Equatable>(_ old: [UUID: V], _ new: [UUID: V]) -> Set<UUID> {
        Set(old.keys).union(new.keys).filter { old[$0] != new[$0] }
    }
}

/// One intake's seat-file publishes (`SeatFeed.channel`) — carries no state of its own; readers
/// read the files back from the feed.
@MainActor
final class SeatChannel: ObservableObject {}

/// Orchestrates intakes end to end (spec §4): capture → headless triage (with clarifying
/// Q&A) → recommendation/choice → release review → release (write to `br`, then deliver
/// notices). Every state change is persisted through `save(_:)` before it is published, so a
/// quit at any point leaves `intake.json` describing what actually happened.
@MainActor
final class IntakeService: ObservableObject {
    @Published private(set) var intakes: [Intake]
    /// Which intake each project's Intakes list has selected, keyed by `projectKey`. Lives
    /// here rather than `ProjectView`'s `@State`, because `ProjectView` is keyed by `Repo` —
    /// SwiftUI gives it a fresh identity, and resets its `@State`, on every project switch. A
    /// service already scoped per-project outlives that: it's what made the selection survive
    /// switching to another project and back, which `@State` did not.
    ///
    /// Not on `SessionStore`: it has no map of per-project UI state to fold into (its
    /// per-project reads are all identity/config — `flywheelSuggestion`, `intakeService`
    /// itself — not view state), so there is nothing there this would be joining rather than
    /// duplicating. This service is already the per-project owner for everything else about
    /// an intake, so its selection joins that, not a new home on the store.
    @Published private(set) var selectedIntake: [String: UUID] = [:]
    /// The projects whose detail pane shows its trailing inspector, keyed by `projectKey`. Here
    /// for the reason `selectedIntake` is: as `ProjectView` `@State` it reset on a switch to
    /// another project or tab and back — the notes rail closed itself behind the human.
    @Published private(set) var inspectorProjects: Set<String> = []
    /// The projects whose Intakes list is collapsed to its rail (`IntakeRail`), keyed by
    /// `projectKey`. Here for the reason `inspectorProjects` is: as `ProjectView` `@State` the
    /// list sprang back open on every switch to another project or tab and back.
    @Published private(set) var collapsedListProjects: Set<String> = []
    /// Each project's unsent request in the composer, keyed by `projectKey`, and the projects
    /// whose composer is expanded into the detail pane. Here for the reason `inspectorProjects`
    /// is: as `ProjectView` `@State` a half-written request was lost on every switch to another
    /// project or tab and back. Deliberately NOT `@Published`: the draft is written on every
    /// keystroke, and a publish here redraws every view observing this service (see
    /// `inspectorModeStore`). `ProjectView` reads these once, when it is created, and writes
    /// its own `@State` back through `setDraft` / `setComposerExpanded`.
    private var drafts: [String: String] = [:]
    private var expandedComposerProjects: Set<String> = []
    /// Plans the human archived — read from each intake directory's `archived` marker at launch
    /// (`IntakeStore.archivedMarker` says why a marker and not an `intake.json` field). Archived
    /// plans leave `intakes(forProject:)`, so the list, the attention badge, the phone's plan list
    /// and `intakeDetail` all stop seeing them at once; only `listedIntakes` brings them back.
    @Published private(set) var archived: Set<UUID> = []
    /// The projects whose Intakes list shows archived plans too (Show Archived), keyed by
    /// `projectKey` and persisted like `collapsedListProjects`.
    @Published private(set) var showArchivedProjects: Set<String> = []
    /// Plans moved to the Trash whose runner was still live: the directory goes once the runner
    /// has read its stop and exited — trashing it under a live runner would take the
    /// `commands.jsonl` it reads the stop from with it, and leave it shaping (and holding its
    /// account leases) against a directory that is gone. Collected on the clock in `pollTapes`.
    private var pendingTrash: Set<UUID> = []
    /// The inspector mode last chosen for each plan. Deliberately NOT a `@Published` here:
    /// `SessionStore` forwards this service's publishes, so a mode kept here redrew the whole
    /// window on every Notes/Rounds click (`InspectorModeStore` has the numbers).
    let inspectorModeStore: InspectorModeStore
    /// Each `.shaping` intake's `tape.json` as last read, with the clicks the runner hasn't acked
    /// yet folded on top (`overlays`) — what the detail pane draws and what `attentionCount`
    /// consults. Refreshed on the shared clock (`pollTapes`), and by `send` in the click's turn.
    @Published private(set) var tapes: [UUID: Tape] = [:]
    /// The Rounds editor's unsaved edit of a shaping intake's config, per intake. Held here
    /// rather than in the view so every play — the bar, the Run menu, the phone — saves it
    /// first (`send`): a play that ran the saved agents while the editor showed others would
    /// run a round nobody chose. Memory only; it dies with shaping (`save`).
    @Published private(set) var roundConfigDrafts: [UUID: RoundConfig] = [:]
    /// Why the last save of a shaping intake's config (or the play that tried to save it) was
    /// refused, for the editor to show. Cleared by the next save that lands.
    @Published private(set) var roundConfigRefusals: [UUID: String] = [:]
    /// The tape-shaping commands `send` queued that no tape read has acked yet, in seq order —
    /// see `TapeOverlay`. Only `tapes` shows them: `latestTapes` stays the runner's word, since
    /// liveness, resumption and announcements are about what it has done, not what was asked.
    private var overlays: [UUID: [CommandEnvelope]] = [:]

    /// The newest thread accept each shaping intake has queued that no tape read has acked, by
    /// seq (`threadEditStamp`). Published, and only this, so the plan editor reloads the moment an
    /// accept is queued — from this Mac at once, from the phone or auto-accept on the next tick —
    /// while a hand edit's own send republishes nothing.
    @Published var threadEditStamps: [UUID: Int] = [:]
    /// `queuedPlans`' memory, per intake: `commands.jsonl`'s stat and the ack it was read past.
    var queuedPlansMemo: [UUID: QueuedPlansMemo] = [:]
    struct QueuedPlansMemo {
        let stamp: TranscriptStamp?
        let acked: Int
        let plans: [Int: TapeOverlay.QueuedPlan]
    }

    /// `hasPendingCommands`'s memory, per intake. Dropped with the intake's other shaping
    /// state in `pollTapes` when it stops shaping.
    private var pendingCommandsMemo: [UUID: PendingCommandsMemo] = [:]
    /// `reviseDiff`'s answer, by the review change set it was read for.
    private var reviseDiffs: [UUID: (base: ChangeSet, diff: TaskSetDiff?)] = [:]
    private struct PendingCommandsMemo {
        let stamp: TranscriptStamp?
        let acked: Int
        let pending: Bool
    }
    /// The newest read of each tape, heartbeat and all — what the runner-liveness checks use.
    /// Kept apart from `tapes` because a running tape's heartbeat changes every second, and
    /// republishing for that alone re-rendered every view observing this service each second
    /// of a run for nothing it draws.
    private(set) var latestTapes: [UUID: Tape] = [:]

    private let store: IntakeStore
    let headless: HeadlessRunner
    let processRunner: FlywheelProcessRunner
    let brPath: String
    private let bvPath: String
    /// The shared beat the released tasks' watcher registers on.
    private let watchClock: WatchClock?
    /// nil until first needed: detection spawns a login shell, which must not run on the
    /// main actor, and must not run at all in a session that never triages.
    private var triageSettings: TriageSettings?
    /// Types a prompt into the holder's tab; false when the agent does not have it yet.
    private let inject: (_ project: String, _ agent: String, _ text: String, _ token: UUID) async -> Bool
    private let hasSession: (_ project: String, _ agent: String) -> Bool
    let now: () -> Date
    private let defaults: UserDefaults
    /// `UserDefaults` key for `selectedIntake`, persisted as `[path: uuidString]` since
    /// `UserDefaults` plists can't hold `UUID` values directly.
    private static let selectionDefaultsKey = "IntakeSelectionByProject"
    /// `UserDefaults` key for `inspectorProjects`, persisted as an array of paths.
    private static let inspectorDefaultsKey = "IntakeInspectorByProject"
    /// `UserDefaults` key for `collapsedListProjects`, persisted as an array of paths.
    private static let collapsedListDefaultsKey = "IntakeListCollapsedByProject"
    /// `UserDefaults` key for `showArchivedProjects`, persisted as an array of paths.
    private static let showArchivedDefaultsKey = "IntakeListShowArchivedByProject"
    /// `UserDefaults` key for `drafts`, persisted as `[path: text]`.
    private static let draftDefaultsKey = "IntakeDraftByProject"
    /// `UserDefaults` key for `expandedComposerProjects`, persisted as an array of paths.
    private static let expandedComposerDefaultsKey = "IntakeComposerExpandedByProject"
    /// Moves an intake's directory to the Trash — `FileManager.trashItem` in the app, a recorder
    /// in tests, so no test run ever fills the human's Trash.
    private let trashItem: (URL) throws -> Void
    /// SIGTERM to a ThreadRunner that outlived its `stop` (`threadStops`); a recorder in tests.
    let terminateThreadRunner: (Int32) -> Void
    /// Trash's and Discard's ThreadRunner stops in flight (A-I1): the runner's pid, when the
    /// current grace runs out, and whether SIGTERM was sent at the first one.
    var threadStops: [UUID: ThreadStop] = [:]
    struct ThreadStop {
        var pid: Int32
        var deadline: Date
        var signalled = false
    }
    /// How long a ThreadRunner gets to fold its `stop`, and again after SIGTERM.
    static let threadStopGrace: TimeInterval = 5
    /// Filled off the main actor by a detached probe started in `init` (the login-shell PATH
    /// lookup behind it can take seconds on first use); nil until that lands.
    ///
    /// Published because Settings' grok and gemini model pickers read it too
    /// (`DetectedModelsReader`): a pane opened before the probe lands must refresh when it does,
    /// or it would keep offering the built-in fallback list as if it were the account's.
    @Published private(set) var availableModelsCache: AvailableModels?
    /// Every model list read from a CLI, by `ModelListTargets.key` — one per claude and codex
    /// account, per pool (the union of its members') and per agent's built-in home. Filled from the
    /// store at launch and refreshed with every detection and every new intake.
    @Published private(set) var modelLists: [String: [ModelOption]] = [:]
    /// Reads and stores the model lists. nil (a test host) reads nothing, so no test spawns a CLI.
    var modelRefresher: ModelListRefresher?
    /// The accounts to read lists for, set by `SessionStore` (which owns preferences).
    var modelListTargets: (@MainActor () -> ModelListTargets)?
    /// True while a detection runs (launch warm-up, "Check again", or an app-active re-check),
    /// for the Rounds editor's spinner.
    @Published private(set) var isDetectingAgents = false
    /// Planning's agent detection: `TriageSettings.available()` in the app — the login-shell
    /// PATH plus each profile's sign-in check, 20 s per probe. A seam so tests never spawn a CLI.
    private let detectAgents: @Sendable () -> AvailableModels
    /// The detection in flight, which every caller joins: two presses of "Check again", or a
    /// press during the launch probe, must not spawn every CLI's sign-in check twice and then
    /// race to publish.
    private var detection: Task<Void, Never>?
    /// When the last detection started, for `appDidBecomeActive`'s once-a-minute limit. nil
    /// when the cache was handed in (a test) rather than detected.
    private var lastDetectionStart: Date?
    /// How long `appDidBecomeActive` waits after one detection before starting another.
    static let activeRecheckInterval: TimeInterval = 60
    private var activeObserver: AnyCancellable?
    /// nil in a host that cannot run planning rounds; `beginShaping` then fails the intake
    /// with that reason instead of leaving it shaping with nothing behind it.
    private let runner: IntakeRunnerControlling?
    /// Each shaping intake's ThreadRunner (`flightdeck intake threads`, spec §5): started when a
    /// thread command is appended and brought back by `pollThreads` when one dies with work
    /// left. nil in a host that cannot run threads: the commands then wait on disk.
    let threadRunner: IntakeRunnerControlling?
    /// `IntakeService+Threads`' state: one `ThreadStore` per intake (its read cache must outlive
    /// a poll), the thread-work memo, and the intakes whose thread daemon may need collecting.
    var threadStores: [UUID: ThreadStore] = [:]
    var threadWorkMemo: [UUID: (stamp: ThreadWorkStamp, pending: Bool, turns: Bool)] = [:]
    var threadSockets: Set<UUID> = []
    /// `IntakeService+Visuals`' snapshot state (wave 2): the visuals' stamp at the last look, per
    /// intake, and the revisions drawn (or being drawn) this session, `<intake>/<visual>/<r>`.
    var snapshotStamps: [UUID: Int] = [:]
    /// What release does with placeholders that were never made, as the human chose (A2-4).
    var unmadeChoices: [UUID: UnmadePlaceholders] = [:]
    var snapshotsDrawn: Set<String> = []
    /// Draws a revision's snapshots into a folder; replaceable so a test needs no WebKit.
    var snapshotDrawer: @MainActor (any VisualStoreReading, VisualID, Int, URL) async -> Bool = { store, id, r, folder in
        (try? await VisualRenderHost(store: store).writeSnapshots(id, r: r, to: folder)) != nil
    }
    /// The swarm logs of the given swarms, one list each, for `calibration(project:)`. None until
    /// the app binds the swarm store (`SessionStore`), so a service a test builds reads none.
    var swarmLogs: ([UUID]) -> [[SwarmLogEntry]] = { _ in [] }
    /// The actual task times over the given swarms' logs, cached by their files (`SwarmLogCache`);
    /// nil builds them from `swarmLogs` on every ask (`swarmActuals(_:)`).
    var cachedSwarmActuals: (([UUID]) -> TaskActuals)?
    /// The files the commits citing a done task changed, by project and task id, for the
    /// re-estimate prompt: `git log` runs once per task while the app runs.
    var changedFilesCache: [String: [String]] = [:]
    /// `calibration(project:)`'s last answer per `projectKey`, so a runner restarted on every tick
    /// does not re-read every swarm log.
    var calibrationCache: [String: (value: EstimateCalibration?, computedAt: Date)] = [:]
    /// Each linked intake's planner-estimate samples (`estimateScale(_:)`), read together so the
    /// ETA's refreshes do not re-read every swarm log; reused for `scaleTTL`.
    var scaleSampleCache: (samples: [UUID: [EstimateCalibration.Sample]], computedAt: Date)?
    /// How many log entries each swarm had when `linkSwarms(_:)` last read it.
    var linkedLogEntries: [UUID: Int] = [:]
    /// `tape.json`'s modification date at the last read, per intake, so an idle tick costs one
    /// stat per shaping intake rather than a decode.
    private var tapeDates: [UUID: Date] = [:]
    /// Runners whose daemon should be collected once it stops counting as running. `reap` is a
    /// no-op while `isRunning` holds (fresh heartbeat, or the spawn grace), which is exactly
    /// the state a runner is in the moment it reaches review or is told to stop — reaping once
    /// right then leaked the `fd-abduco` daemon forever. Every tick retries these instead.
    private var pendingReaps: Set<UUID> = []
    /// Each triaging intake's live activity, and its file's mtime at the last read — see
    /// `triageActivity(_:)`. Published so a view drawing it redraws when it moves.
    @Published private(set) var triageActivities: [UUID: SeatActivity] = [:]
    private var triageActivityDates: [UUID: Date] = [:]
    /// The running round's seat files, published on their own object (`SeatFeed`). A running
    /// round rewrites them about once a second; published here, every beat redrew every view
    /// observing this service — and, through `SessionStore`'s forward of `objectWillChange`,
    /// every view observing the store — for values only the live card and the seat inspector
    /// draw. Those two observe `seats` alone.
    let seats = SeatFeed()
    /// The round in progress's seats (spec §6), keyed by `runs/` directory name — only while a
    /// tape has `roundInProgress`, so a paused tape's finished runs are never re-read.
    private(set) var seatActivities: [UUID: [String: SeatActivity]] {
        get { seats.activities }
        set { seats.activities = newValue }
    }
    /// The same seats' `run.json` — what says a seat exited even when its activity never got
    /// to write `finished`.
    private(set) var runRecords: [UUID: [String: RunRecord]] {
        get { seats.records }
        set { seats.records = newValue }
    }
    /// The same seats' `result.json` — each seat's outcome from the moment its own output
    /// parsed, well before the round's checkpoint lands (`SeatResult`).
    private(set) var seatResults: [UUID: [String: SeatResult]] {
        get { seats.results }
        set { seats.results = newValue }
    }
    /// Each shaping intake's refine/polish convergence series (spec §8).
    @Published private(set) var convergence: [UUID: [ConvergenceCycle]] = [:]
    /// Each shaping intake's cross-check readings (coverage spec §5.4), folded with `convergence`
    /// from the same files.
    @Published private(set) var coverage: [UUID: [CoverageReading]] = [:]
    /// A start the human asked for that hasn't shown any sign of life yet — see `PendingStart`.
    /// Set by `answer`, `beginShaping` and `send`'s play commands; cleared by `settlePending` on
    /// the first sign of that work, and by `save` the moment the intake leaves the state the
    /// work runs in (a turn that failed before writing anything, a discard).
    @Published private(set) var pending: [UUID: PendingStart] = [:]
    /// The latest pause or stop `send` queued, until the runner acknowledges it — what the
    /// control bar's "Pausing…"/"Stopping…" wait on (`HaltRequest.label`). Kept here rather
    /// than in the view so the Run menu and the bar's buttons share one answer.
    @Published private(set) var halts: [UUID: HaltRequest] = [:]
    /// Plan edits the app could not carry onto a newer head (`EditLayer.retarget`) — the
    /// runner records its own in the tape (`PlanLayers.conflictedEdits`); these are the ones
    /// only the app saw. Behind the live card's conflict banner, with the tape's.
    @Published private(set) var editConflicts: [UUID: [EditConflict]] = [:]
    /// Intakes whose plan has already shown "Your edits are kept…" — once per plan, so it
    /// lives here rather than in the plan section, which is rebuilt on every visit.
    private(set) var editNoteShown: Set<UUID> = []
    /// Each shaping intake's plan-edit router (`PlanEditRouter`): which edits are stuck on
    /// their own round and which were sent but not yet applied. The intake's, not the plan
    /// section's — as the section's `@State` it was lost on every intake switch, and an edit
    /// that had already conflicted was merged onto the head on the next commit.
    private var editRouters: [UUID: PlanEditRouter] = [:]
    /// Each intake's folded plan sections, for the session: a view state, never written to disk.
    private var planFoldStores: [UUID: PlanFoldStore] = [:]
    /// Each intake's plan reading position and caret, and each project's expanded composer's,
    /// for the session: view state, never written to disk (a position into a plan is only worth
    /// keeping until the plan moves on, and relaunching is such a move).
    private var planScrollMemories: [UUID: PlanScrollMemory] = [:]
    private var composerScrollMemories: [String: PlanScrollMemory] = [:]
    /// Each intake's Graph | Board | Outline choice, for the session: view state, never written to
    /// disk and not `@Published` (a click on the control redraws the tasks, not the window).
    private var taskViewModes: [UUID: TaskViewMode] = [:]
    /// Each intake's pane tab from review on, kept the way `taskViewModes` is.
    private var paneTabs: [UUID: ShapingModel.ViewerMode] = [:]
    /// How long a pending start may stay silent before it reads as queued rather than starting.
    static let queuedAfter: TimeInterval = 15
    /// Each seat file's mtime at its last read, per intake, keyed by path — the same stat-first
    /// rule `tapeDates` holds `tape.json` to, per file, so an idle tick decodes nothing.
    private var seatFileDates: [UUID: [String: Date]] = [:]
    /// The round `seatActivities` belongs to; a different one starts the seat maps afresh.
    private var seatRounds: [UUID: PlannedRound] = [:]
    /// What `convergence` was last folded at: the checkpoint count, and the head plan's
    /// `plan.user.md` mtime (a human edit changes the plan the next round's churn is measured
    /// from without adding a checkpoint). The fold reads every refine/polish checkpoint's plan and
    /// proposals, so it runs when one of those moves — never on a heartbeat.
    private var convergenceKeys: [UUID: ConvergenceKey] = [:]
    private struct ConvergenceKey: Equatable { let count: Int; let userEdits: Date? }
    /// The fold in flight per intake, so tests (and nothing else) can await it.
    private var convergenceFolds: [UUID: Task<Void, Never>] = [:]
    private var flapPolicies: [UUID: FlapPolicy] = [:]
    /// Intakes whose policy has been seeded from a tape (see `seedFlapsIfNeeded`).
    private var flapSeeded: Set<UUID> = []
    /// Every file this service polls for live state goes through here — a seam so a test can
    /// count reads and prove a tick that found nothing changed read nothing.
    /// `@Sendable` because the convergence fold reads through it off the main actor.
    private let readFile: @Sendable (URL) -> Data?
    /// Speaks a state change to VoiceOver (spec §14's live regions) — `postAnnouncement` in the
    /// app, a recorder in tests. Called only with `announcement(from:to:)`'s words.
    private let announce: (String) -> Void

    /// L3-R: who routes the tasks a release creates. Resolved at release time rather than passed
    /// to `init`: `SessionStore` builds this service lazily, and its routing is attached by
    /// `FlightDeckApp` after the store exists. nil releases tasks with no block; the launch-time
    /// re-route (L3-S) routes them then.
    var encodeRouting: () -> (any EncodeRoutingProviding)? = { nil }
    /// Called with an intake whose release created tasks, once its record is saved. `SessionStore`
    /// has the reconciler pass at once (`SwarmReconciler.trigger`), which gives them a swarm.
    var onReleased: (UUID) -> Void = { _ in }
    /// Tells a holder's tab about a clarifying edit without interrupting it; false when nothing
    /// carried it, and release then comments on the task instead.
    var notice: (_ project: String, _ agent: String, _ text: String) async -> Bool = { _, _, _ in false }
    /// Frees the file locks of a task release took back from its holder.
    var releaseTaskLocks: (_ project: String, _ task: String) -> Void = { _, _ in }
    /// The deferred launch recovery, so tests (and nothing else) can await it.
    private(set) var launchRecovery: Task<Void, Never>?

    /// At most one live triage/release per intake. Starting another cancels the first, so a
    /// retry or discard never races a turn whose result would overwrite the newer state. The
    /// token lets a finishing task clear only its OWN entry, never a newer one's; an entry
    /// here therefore means "still running", which is what `release` checks.
    private var tasks: [UUID: (token: UUID, task: Task<Void, Never>)] = [:]
    /// Apart from `tasks`: these outlive their release, and nothing cancels one.
    private var deliveries: [UUID: Task<Void, Never>] = [:]

    init(
        store: IntakeStore,
        headless: HeadlessRunner = SystemHeadlessRunner(),
        processRunner: FlywheelProcessRunner = SystemFlywheelProcessRunner(),
        brPath: String = "br", bvPath: String = "bv",
        triageSettings: TriageSettings? = nil,
        availableModels: AvailableModels? = nil,
        clock: WatchClock? = nil,
        runner: IntakeRunnerControlling? = nil,
        threadRunner: IntakeRunnerControlling? = nil,
        inject: @escaping (String, String, String, UUID) async -> Bool,
        hasSession: @escaping (String, String) -> Bool,
        now: @escaping () -> Date = Date.init,
        defaults: UserDefaults = .standard,
        readFile: @escaping @Sendable (URL) -> Data? = { try? Data(contentsOf: $0) },
        announce: @escaping (String) -> Void = IntakeService.postAnnouncement,
        detectAgents: @escaping @Sendable () -> AvailableModels = { TriageSettings.available() },
        trashItem: @escaping (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) },
        terminateThreadRunner: @escaping (Int32) -> Void = { pid in if pid > 1 { kill(pid, SIGTERM) } }
    ) {
        self.detectAgents = detectAgents
        self.trashItem = trashItem
        self.terminateThreadRunner = terminateThreadRunner
        self.store = store
        self.headless = headless
        self.processRunner = processRunner
        self.brPath = brPath; self.bvPath = bvPath
        self.watchClock = clock
        self.triageSettings = triageSettings
        self.availableModelsCache = availableModels
        self.runner = runner
        self.threadRunner = threadRunner
        self.inject = inject
        self.hasSession = hasSession
        self.now = now
        self.defaults = defaults
        self.inspectorModeStore = InspectorModeStore(defaults: defaults)
        self.readFile = readFile
        self.announce = announce
        // Cheap-to-lose UI state, same durability class `UserDefaultsPreferencesPersistence`
        // argues for — unlike the session graph (`FileSessionPersistence`'s doc comment has
        // the fuller case for why THAT needs a file instead). Stored as path -> uuidString
        // since `UserDefaults` can't hold a `UUID` value directly.
        if let raw = defaults.dictionary(forKey: Self.selectionDefaultsKey) as? [String: String] {
            selectedIntake = raw.compactMapValues(UUID.init(uuidString:))
        }
        inspectorProjects = Set(defaults.stringArray(forKey: Self.inspectorDefaultsKey) ?? [])
        collapsedListProjects = Set(defaults.stringArray(forKey: Self.collapsedListDefaultsKey) ?? [])
        showArchivedProjects = Set(defaults.stringArray(forKey: Self.showArchivedDefaultsKey) ?? [])
        drafts = (defaults.dictionary(forKey: Self.draftDefaultsKey) as? [String: String]) ?? [:]
        expandedComposerProjects = Set(defaults.stringArray(forKey: Self.expandedComposerDefaultsKey) ?? [])

        // Launch recovery: a turn or release in flight when FD quit has no process left to
        // finish it. Saying "triaging" forever would hide that; `.interrupted` asks the human.
        var loaded = store.all()
        for i in loaded.indices where loaded[i].state == .triaging || loaded[i].state == .releasing {
            let was = loaded[i].state
            loaded[i].state = .interrupted
            loaded[i].failure = was == .releasing
                ? "Flight Deck quit during release; some tasks may already be written — check `br list` before retrying."
                : "Flight Deck quit while triage was running."
            try? store.save(loaded[i])
        }
        for i in loaded.indices {
            guard let untold = loaded[i].release?.untold, !untold.isEmpty else { continue }
            loaded[i].release?.warnings += untold
            loaded[i].release?.untold = []
            try? store.save(loaded[i])
        }
        intakes = loaded
        archived = Set(loaded.lazy.map(\.id).filter { store.isArchived(id: $0) })

        // `.shaping` is deliberately NOT interrupted: its runner is detached and may still be
        // working, and even a dead one left everything it needs in `tape.json`. The first
        // `pollTapes` brings back a runner for any tape with unfinished work (see
        // `resumeIfStalled`), and collects daemons whose intake stopped shaping while FD was
        // gone. Deferred to its own main-actor turn: this service is built lazily, often from
        // inside a view body, and publishing `tapes`/`intakes` or spawning a process there is
        // a SwiftUI "publishing changes from within view updates" fault.
        launchRecovery = Task { @MainActor [weak self] in
            guard let self else { return }
            if let runner = self.runner {
                for i in self.intakes where i.state != .shaping
                    && FileManager.default.fileExists(atPath: runner.socketPath(for: i.id)) {
                    self.pendingReaps.insert(i.id)
                }
            }
            // A thread daemon a previous launch left: `pollThreads` collects it once it is idle.
            if let threads = self.threadRunner {
                for i in self.intakes where FileManager.default.fileExists(atPath: threads.socketPath(for: i.id)) {
                    self.threadSockets.insert(i.id)
                }
            }
            self.pollTapes()
        }
        clock?.add(self) { [weak self] in self?.pollTapes() }
        clock?.add(executionBeat) { [weak self] in self?.syncExecution() }

        // Warm the model probe off the main actor so Start never waits on a login shell. Through
        // `recheckAgents`, so a "Check again" pressed before it lands joins it.
        if availableModelsCache == nil { recheckAgents() }

        // A CLI signed in while Flight Deck was in the background (`grok login` in another
        // terminal) shows up when the human comes back, without a press. `appDidBecomeActive`
        // decides whether that is worth a probe.
        activeObserver = NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { _ = self?.appDidBecomeActive() } }
    }

    // MARK: - Agent detection

    /// Re-runs planning's agent detection off the main actor and publishes the result, so every
    /// agent menu reading `availableModelsCache` (the Rounds editor, Settings' tab model pickers
    /// through `DetectedModelsReader`) refreshes — detection used to run once per launch, and an
    /// agent signed in after it stayed "unavailable" until a relaunch. Joins a detection already
    /// running rather than starting a second. Never touches a round config: a role whose agent
    /// is now unavailable keeps it, and the editor labels it so.
    @discardableResult
    func recheckAgents() -> Task<Void, Never> {
        if let detection { return detection }
        isDetectingAgents = true
        lastDetectionStart = now()
        let detect = detectAgents
        let refresher = modelRefresher
        let targets = modelListTargets?()
        let task = Task { @MainActor [weak self] in
            // Detection and the list refresh share one off-main pass: the lists claude and codex
            // keep, then grok, gemini and opencode's from the detection itself.
            let (detected, lists) = await Task.detached { () -> (AvailableModels, [String: [ModelOption]]?) in
                var detected = detect()
                refresher?.record(&detected)
                return (detected, targets.flatMap { refresher?.refresh($0) })
            }.value
            guard let self else { return }
            self.availableModelsCache = detected
            if let lists { self.modelLists = lists }
            self.isDetectingAgents = false
            self.detection = nil
        }
        detection = task
        return task
    }

    /// The app became active: re-detect only when the last detection left an agent signed out
    /// (the one case a login elsewhere can change) and at most once a minute, since a check can
    /// ask a server (`agy models`) and switching apps is frequent. A CLI that is merely not
    /// installed does not count — it would cost a probe on every activation, for nothing the
    /// editor shows. Returns the detection it started or joined, nil when it skipped.
    @discardableResult
    func appDidBecomeActive() -> Task<Void, Never>? {
        guard let available = availableModelsCache, RoundConfigEditor.offersRecheck(available) else { return nil }
        if let last = lastDetectionStart, now().timeIntervalSince(last) < Self.activeRecheckInterval { return nil }
        return recheckAgents()
    }

    // MARK: - Reads

    /// The one spelling of a project path this service stores and compares — exactly how
    /// `SessionStore` keys flywheel identities (`flywheelStandardizedKey`,
    /// `flywheelIdentity(forNewTabIn:)`). Without it `/p/` and `/p` are two projects, and a
    /// holder's session keyed by the standardized path is never found, so an invalidating
    /// change silently degrades to a comment on the task.
    static func projectKey(_ path: String) -> String {
        URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
    }

    /// The project's active plans, newest first: discarded and archived intakes are kept on disk
    /// but never listed. Everything that counts or shows plans reads this — the attention badge,
    /// the phone's plan list (`refreshIntakeSummaries`), `intakeDetail` — so an archived plan
    /// leaves all of them at once. Only the Mac's list asks for more (`listedIntakes`).
    func intakes(forProject path: String) -> [Intake] {
        let key = Self.projectKey(path)
        return intakes.filter {
            Self.projectKey($0.projectPath) == key && $0.state != .discarded && !archived.contains($0.id)
        }
    }

    /// What the project's Intakes list draws: its active plans, plus the archived ones when Show
    /// Archived is on — in the same newest-first order, so a plan unarchived in place stays put.
    func listedIntakes(forProject path: String) -> [Intake] {
        guard showsArchived(forProject: path) else { return intakes(forProject: path) }
        let key = Self.projectKey(path)
        return intakes.filter { Self.projectKey($0.projectPath) == key && $0.state != .discarded }
    }

    func attentionCount(forProject path: String) -> Int {
        intakes(forProject: path).filter(needsAttention).count
    }

    /// The ONE attention rule — the sidebar's count, the phone's badge and banner all read it,
    /// so an intake cannot need you on one surface and not the other.
    /// A released intake needs you by its display status's attention rules (Blocked, Waiting on
    /// you, Stalled and Unstaffed now; a pause its swarm chose after 30 minutes; Waiting on gate
    /// after a day).
    func needsAttention(_ i: Intake) -> Bool {
        i.state.needsAttention || shapingNeedsAttention(i) || displayStatus(i).needsAttention(now: now())
    }

    /// `project`'s selected intake, or nil when nothing is selected there OR the selection
    /// points at an intake that's gone — deleted from disk, or discarded (`intakes(forProject:)`
    /// already excludes those). Without the second check, discarding the selected intake would
    /// leave `selectedIntake` pointing at a row the list no longer draws, so the detail pane
    /// would keep showing a discarded intake instead of falling back to "Select an intake".
    func selection(forProject path: String) -> UUID? {
        guard let id = selectedIntake[Self.projectKey(path)],
              listedIntakes(forProject: path).contains(where: { $0.id == id })
        else { return nil }
        return id
    }

    /// A shaping intake whose runner has stopped and is waiting for the human. `.idle` counts
    /// only with no target: an idle tape WITH one is queued work a runner is about to pick up
    /// (the same "unfinished work" test launch recovery uses), and lighting the badge for the
    /// second between Start and the runner's first write would be noise. No tape read yet
    /// likewise reads as starting, not waiting. Nor does a tape with commands the runner hasn't
    /// acked: a ▶ just pressed on a paused tape is queued work, not a tape waiting for the human.
    private func shapingNeedsAttention(_ i: Intake) -> Bool {
        guard i.state == .shaping, let tape = tapes[i.id] else { return false }
        let waiting: Bool
        switch tape.status {
        case .paused, .failed, .stopped: waiting = true
        case .idle: waiting = tape.target == .none
        case .running, .reachedReview: waiting = false
        }
        // Checked last, so the common case (not waiting) never touches `commands.jsonl`.
        return waiting && !hasPendingCommands(i.id, tape)
    }

    /// `tape` with the commands no runner has acked yet folded in, as the runner will fold them —
    /// from `commands.jsonl`, so it holds across a relaunch, when the overlay is gone. Read only
    /// while something is pending (`hasPendingCommands`' memo), which is briefly.
    private func withPendingCommands(_ id: UUID, _ tape: Tape) -> Tape {
        guard hasPendingCommands(id, tape) else { return tape }
        let pending = tapeStore(id).commands(after: tape.ackedCommandSeq).filter { TapeOverlay.folds($0.command) }
        return TapeOverlay.applying(pending, to: tape, config: intake(id)?.roundConfig)
    }

    /// Commands queued after the last one the runner acked — work a runner still has to read.
    ///
    /// Memoized on `commands.jsonl`'s stat and the ack, because the answer is a function of
    /// exactly those two and both callers ask on a schedule: the sidebar's attention count
    /// several times per redraw, and `resumeIfStalled` every tick. Each used to re-read and
    /// re-decode the whole file — ~2.6% of a core on the main thread (measured 2026-10-05).
    /// `appendCommand` always grows the file, so a queued command always moves the stamp.
    private func hasPendingCommands(_ id: UUID, _ tape: Tape) -> Bool {
        let store = tapeStore(id)
        let stamp = TranscriptStamp(of: store.commandsURL)
        if let memo = pendingCommandsMemo[id], memo.stamp == stamp, memo.acked == tape.ackedCommandSeq {
            return memo.pending
        }
        let pending = !store.commands(after: tape.ackedCommandSeq).isEmpty
        pendingCommandsMemo[id] = PendingCommandsMemo(
            stamp: stamp, acked: tape.ackedCommandSeq, pending: pending
        )
        return pending
    }

    /// The one split-flap memory for `id`'s screens — see `FlapPolicy` for why it can't live in
    /// the view. Created on first ask and seeded right then from the tape as it stands, so the
    /// answer can't depend on whether a view asked before or after launch recovery's first tick.
    /// A discarded or unknown intake gets a throwaway policy: storing one would keep memory for
    /// an intake nothing will show again.
    func flapPolicy(for id: UUID) -> FlapPolicy {
        guard let i = intake(id), i.state != .discarded else { return FlapPolicy() }
        let policy: FlapPolicy
        if let existing = flapPolicies[id] { policy = existing } else {
            policy = FlapPolicy()
            flapPolicies[id] = policy
        }
        seedFlapsIfNeeded(i, policy)
        return policy
    }

    /// The live task for `id`, if any — so tests (and nothing else) can await a turn.
    func task(for id: UUID) -> Task<Void, Never>? { tasks[id]?.task }
    /// The messages to the holders of the tasks `id`'s release changed, while any are going out.
    func delivery(for id: UUID) -> Task<Void, Never>? { deliveries[id] }

    /// Records `project`'s selected intake (nil clears it) and persists it, so a relaunch
    /// reopens each project on the intake the human was last looking at. `ProjectView` binds
    /// its List selection through this instead of local `@State` — see `selectedIntake`'s doc
    /// comment for the bug that state lost: SwiftUI resets `@State` on every project switch.
    func select(_ id: UUID?, inProject project: String) {
        selectedIntake[Self.projectKey(project)] = id
        defaults.set(selectedIntake.mapValues(\.uuidString), forKey: Self.selectionDefaultsKey)
    }

    /// Whether `project`'s detail pane shows its inspector — hidden until the human opens it
    /// (spec §3).
    func inspectorShown(forProject project: String) -> Bool {
        inspectorProjects.contains(Self.projectKey(project))
    }

    /// Opens or closes `project`'s inspector and persists it, alongside the selection and for
    /// the same reason — see `inspectorProjects`. A write that changes nothing is dropped, so the
    /// inspector re-asserting its own state doesn't republish every view observing this service.
    func setInspectorShown(_ shown: Bool, inProject project: String) {
        let key = Self.projectKey(project)
        guard inspectorProjects.contains(key) != shown else { return }
        if shown { inspectorProjects.insert(key) } else { inspectorProjects.remove(key) }
        defaults.set(inspectorProjects.sorted(), forKey: Self.inspectorDefaultsKey)
    }

    /// The inspector mode last chosen for intake `id`; nil before the human chose one, which
    /// `DetailLayout.inspectorMode` turns into the plan's default.
    func inspectorMode(_ id: UUID) -> DetailLayout.InspectorMode? { inspectorModeStore.mode(id) }

    /// Records the mode chosen for `id` and persists it, publishing on `inspectorModeStore`
    /// only — never on this service (see `inspectorModeStore`).
    func setInspectorMode(_ mode: DetailLayout.InspectorMode, for id: UUID) {
        inspectorModeStore.set(mode, for: id)
    }

    /// Whether `project`'s Intakes list is collapsed to its rail — expanded until the human
    /// collapses it.
    func intakeListCollapsed(forProject project: String) -> Bool {
        collapsedListProjects.contains(Self.projectKey(project))
    }

    /// Collapses or expands `project`'s Intakes list and persists it, as `setInspectorShown`
    /// does the inspector — and drops a write that changes nothing for the same reason.
    func setIntakeListCollapsed(_ collapsed: Bool, inProject project: String) {
        let key = Self.projectKey(project)
        guard collapsedListProjects.contains(key) != collapsed else { return }
        if collapsed { collapsedListProjects.insert(key) } else { collapsedListProjects.remove(key) }
        defaults.set(collapsedListProjects.sorted(), forKey: Self.collapsedListDefaultsKey)
    }

    /// `project`'s unsent request, empty when there is none.
    func draft(forProject project: String) -> String {
        drafts[Self.projectKey(project)] ?? ""
    }

    /// Records `project`'s unsent request and persists it, so neither a switch away nor a
    /// relaunch loses it. An empty draft is removed rather than stored, and a write that
    /// changes nothing is dropped.
    func setDraft(_ text: String, inProject project: String) {
        let key = Self.projectKey(project)
        guard draft(forProject: project) != text else { return }
        drafts[key] = text.isEmpty ? nil : text
        defaults.set(drafts, forKey: Self.draftDefaultsKey)
    }

    /// Whether `project`'s composer is expanded into the detail pane (`ExpandedIntakeComposer`).
    func composerExpanded(forProject project: String) -> Bool {
        expandedComposerProjects.contains(Self.projectKey(project))
    }

    /// Expands or collapses `project`'s composer and persists it, as `setIntakeListCollapsed`
    /// does the list.
    func setComposerExpanded(_ expanded: Bool, inProject project: String) {
        let key = Self.projectKey(project)
        guard expandedComposerProjects.contains(key) != expanded else { return }
        if expanded { expandedComposerProjects.insert(key) } else { expandedComposerProjects.remove(key) }
        defaults.set(expandedComposerProjects.sorted(), forKey: Self.expandedComposerDefaultsKey)
    }

    // MARK: - Archive and Trash

    func isArchived(_ id: UUID) -> Bool { archived.contains(id) }

    func showsArchived(forProject project: String) -> Bool {
        showArchivedProjects.contains(Self.projectKey(project))
    }

    func setShowsArchived(_ shown: Bool, inProject project: String) {
        let key = Self.projectKey(project)
        guard showArchivedProjects.contains(key) != shown else { return }
        if shown { showArchivedProjects.insert(key) } else { showArchivedProjects.remove(key) }
        defaults.set(showArchivedProjects.sorted(), forKey: Self.showArchivedDefaultsKey)
    }

    /// A round is going right now (or a play was just asked for): what makes Archive and Move to
    /// Trash ask "Stop and …?" first rather than act at once.
    func isRoundRunning(_ id: UUID) -> Bool {
        guard intake(id)?.state == .shaping else { return false }
        return latestTapes[id]?.status == .running || pending[id] != nil
    }

    /// Refused while `.releasing`, for `discard`'s reason: a release half-way through writing
    /// tasks has to finish (or fail) where the human can see it.
    func canArchive(_ id: UUID) -> Bool {
        guard let i = intake(id) else { return false }
        return i.state != .releasing && i.state != .discarded
    }

    /// Archives a plan: the marker goes on disk, the plan leaves the active list. A live runner is
    /// stopped first through `send(.stop)` — the Stop control's own path, so the bar's
    /// "Stopping…" and the account leases (`syncAccountLeases`, once the runner exits) behave
    /// exactly as for Stop — and its daemon is collected on the clock. If the plan was selected
    /// and is now hidden, the selection moves to the next plan (`stepSelection`).
    @discardableResult
    func archive(_ id: UUID, inProject project: String) -> Bool {
        guard canArchive(id), !archived.contains(id) else { return false }
        let listed = listedIntakes(forProject: project)
        do { try store.setArchived(true, id: id) } catch { return false }
        if intake(id)?.state == .shaping, runner?.isRunning(id, tape: latestTapes[id]) == true || isRoundRunning(id) {
            send(id, .stop)
            pendingReaps.insert(id)
        }
        archived.insert(id)
        if !showsArchived(forProject: project) { stepSelection(off: id, in: listed, project: project) }
        return true
    }

    /// The released bar's Dismiss: a released intake is archived, never discarded. Its tasks
    /// live on in `br` and a swarm may still be running them, so it has to stay findable (Show
    /// Archived) and come back with ⌘Z; a discarded intake is in no list at all.
    @discardableResult
    func dismissReleased(_ id: UUID) -> Bool {
        guard let i = intake(id), i.state == .released || i.state == .partiallyReleased else { return false }
        return archive(id, inProject: i.projectPath)
    }

    /// Brings an archived plan back. A plan stopped by its archive stays stopped: the human plays
    /// it again from the bar.
    func unarchive(_ id: UUID) {
        guard archived.contains(id), (try? store.setArchived(false, id: id)) != nil else { return }
        archived.remove(id)
    }

    /// Moves a plan's whole directory (drafts, notes, tape, round history) to the Trash, where
    /// Finder can put it back — never a delete. A live runner is told to stop and the directory
    /// waits for it to exit (`pendingTrash`); it is marked archived meanwhile, so a quit before
    /// then relaunches with the plan hidden rather than resurrected. Refused while releasing.
    @discardableResult
    func moveToTrash(_ id: UUID, inProject project: String) -> Bool {
        guard canArchive(id), let i = intake(id) else { return false }
        let listed = listedIntakes(forProject: project)
        tasks.removeValue(forKey: id)?.task.cancel()
        let live = i.state == .shaping && runner?.isRunning(id, tape: latestTapes[id]) == true
        // A ThreadRunner beating is stopped too, and the folder waits for it (A-I1): trashed
        // under it, it would run every queued turn and recreate `threads/` at the old path.
        let threadsLive = stopThreads(id)
        if live || threadsLive {
            try? store.setArchived(true, id: id)
            if live { _ = try? tapeStore(id).appendCommand(.stop) }
            pendingTrash.insert(id)
        } else {
            do { try trashItem(store.directory(for: id)) } catch { return false }
        }
        stepSelection(off: id, in: listed, project: project)
        intakes.removeAll { $0.id == id }
        archived.remove(id)
        pending[id] = nil
        inspectorModeStore.forget(id)
        taskViewModes[id] = nil
        paneTabs[id] = nil
        reviseDiffs[id] = nil
        flapPolicies[id] = nil
        flapSeeded.remove(id)
        return true
    }

    /// If `id` is `project`'s selection, moves it to the plan below `id` in `listed` (the list as
    /// drawn before `id` left it), else the one above, else nothing — Mail's and Finder's rule, so
    /// archiving down a list never jumps the selection back to the top.
    private func stepSelection(off id: UUID, in listed: [Intake], project: String) {
        guard selectedIntake[Self.projectKey(project)] == id, let n = listed.firstIndex(where: { $0.id == id }) else { return }
        let next = n + 1 < listed.count ? listed[n + 1].id : (n > 0 ? listed[n - 1].id : nil)
        select(next, inProject: project)
    }

    /// Trashes each `pendingTrash` directory whose runner has exited; collects its daemon first.
    private func collectPendingTrash() {
        for id in pendingTrash where runner?.isRunning(id, tape: nil) != true && threadStops[id] == nil {
            runner?.reap(id)
            pendingTrash.remove(id)
            try? trashItem(store.directory(for: id))
        }
    }

    // MARK: - Pipeline

    /// `id` is the phone's own when the intake starts there (`phoneCreate`); the Mac's button
    /// leaves it to mint one.
    ///
    /// Why a capture was refused, and with what to show: nothing is created.
    enum CaptureRefusal: Equatable {
        /// The request names existing files outside the project; resubmit with the approved list.
        case outside([String])
        /// It names paths that are never shared (credentials, Flight Deck's own data), approved or not.
        case denied([NamedPaths.Denial])
        /// It names paths that could not be looked at in time.
        case unchecked([String])

        var code: String {
            switch self {
            case .outside: NamedPaths.refusalCode
            case .denied: NamedPaths.deniedCode
            case .unchecked: NamedPaths.uncheckedCode
            }
        }

        /// The sentence, ending in the paths as a JSON line (`NamedPaths.paths(inMessage:)`).
        var message: String {
            switch self {
            case .outside(let paths): NamedPaths.refusalMessage(paths)
            case .denied(let denials): NamedPaths.deniedMessage(denials)
            case .unchecked(let paths): NamedPaths.uncheckedMessage(paths)
            }
        }
    }

    /// The one capture every creator goes through (the Mac's Triage, the phone, the CLI). A request
    /// that names existing files outside the project is refused, creating nothing, unless the
    /// approved list covers them: `allowedNamedPaths` is the list the person was shown, and a path
    /// is granted only when it is both in that list and in what the request names NOW, so a path
    /// that has appeared since is refused again. Granted paths are kept on the intake for every
    /// planning seat to read, read-only. Paths that are never shared (`NamedPaths.denial`) are
    /// refused whatever was approved. `enforcesNamedPaths` is false for a client too old to be told:
    /// it creates the intake with no grant, as it always did. `detection` is the check made off the
    /// main actor (`NamedPaths.checkBounded`); without one it is made here, within the same bound.
    /// Nil when the intake was taken.
    @discardableResult
    func capture(intent: String, project: String, id: UUID = UUID(), allowedNamedPaths: [String]? = nil,
                 enforcesNamedPaths: Bool = true, detection: NamedPaths.Detection? = nil) -> CaptureRefusal? {
        guard !intent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let found = detection ?? namedPaths(intent: intent, project: project)
        var granted: [String] = []
        if enforcesNamedPaths {
            if !found.denied.isEmpty { return .denied(found.denied) }
            if !found.unchecked.isEmpty { return .unchecked(found.unchecked) }
            if !found.outside.isEmpty {
                let approved = Set(allowedNamedPaths ?? [])
                guard found.outside.allSatisfy(approved.contains) else { return .outside(found.outside) }
                granted = found.outside
            }
        }
        var intake = Intake(projectPath: Self.projectKey(project), intent: intent, createdAt: now(), id: id)
        intake.namedPaths = granted
        // This build's prompts ask for agent wall time (`Triage.estimateRuleText`); an intake made
        // before it has no basis and reads as legacy.
        intake.estimateBasis = .agentWallTime
        save(intake)
        requestTitle(intake.id)
        // The start of an intake is when the model menus are refreshed (and what they list is
        // re-read from each CLI); off the main actor, so triage never waits on it.
        if modelRefresher != nil { recheckAgents() }
        start(intake.id) { await $0.runTriage(intake.id, turn: .initial) }
        return nil
    }

    /// What `intent` names outside `project`, checked here. Tests and anything already off the main
    /// actor; the Mac's own entry points use `checkNamedPaths`.
    func namedPaths(intent: String, project: String) -> NamedPaths.Detection {
        NamedPaths.check(intent: intent, project: project)
    }

    /// The same, off the main actor and within a bound (see `NamedPaths.checkBounded`).
    nonisolated func checkNamedPaths(intent: String, project: String) async -> NamedPaths.Detection {
        await NamedPaths.checkBounded(intent: intent, project: project)
    }

    /// The existing, grantable files and folders `intent` names outside `project`.
    func namedPathsOutside(intent: String, project: String) -> [String] {
        namedPaths(intent: intent, project: project).outside
    }

    /// Why `answer(_:structured:)` took nothing. The raw values are the wire codes the phone gets.
    enum AnswerRefusal: String, CaseIterable {
        case notAwaitingAnswers = "not_awaiting_answers"
        case unknownQuestion = "unknown_question"
        case incomplete = "invalid_answer"
    }

    /// Takes the open round's answers. Each presented question needs exactly one answer with its
    /// id, and each must be complete; otherwise nothing is saved, so a half-valid submit can
    /// never leave a round answered with a hole in it. The rounds themselves still get the plain
    /// rendered strings, so nothing downstream of triage changes.
    @discardableResult
    func answer(_ id: UUID, structured: [StructuredAnswer]) -> AnswerRefusal? {
        guard var i = intake(id), i.state == .needsAnswers, let open = i.exchanges.last, open.answers == nil
        else { return .notAwaitingAnswers }
        let presented = open.presentedQuestions
        let ids = Set(presented.map(\.id))
        let given = Set(structured.map(\.questionID))
        guard given.count == structured.count, given.isSubset(of: ids), given == ids else { return .unknownQuestion }
        let byID = Dictionary(uniqueKeysWithValues: structured.map { ($0.questionID, $0) })
        let ordered = presented.map { byID[$0.id]! }
        // `accepts` before anything is saved: an option id the round does not have would be
        // stored as the answer and reach the agent as a raw id.
        guard zip(presented, ordered).allSatisfy({ $0.accepts($1) && $0.isComplete($1) }) else { return .incomplete }
        let rendered = zip(presented, ordered).map { $0.render($1) }
        i.exchanges[i.exchanges.count - 1].structuredAnswers = ordered
        i.exchanges[i.exchanges.count - 1].answers = rendered
        save(i)
        pending[id] = PendingStart(kind: .triage, since: now())
        clearAnswerDrafts(id)
        let questions = open.questions
        start(id) { await $0.runTriage(id, turn: .answers(questions: questions, answers: rendered)) }
        return nil
    }

    /// The plain-string path, for callers that only have typed text.
    func answer(_ id: UUID, answers: [String]) {
        guard let open = intake(id)?.exchanges.last, answers.count == open.presentedQuestions.count else { return }
        let mapped = zip(open.presentedQuestions, answers).map {
            StructuredAnswer(questionID: $0.id, selected: [], other: $1)
        }
        answer(id, structured: mapped)
    }

    // MARK: - Answer drafts

    /// What `answer-drafts.json` holds: the unsent answers, and the exact questions they were
    /// typed against — so a follow-up round with the same number of questions can never pick
    /// up drafts written for different ones. `answers` stays the rendered strings so a file
    /// from before structured answers still reads; `round`, `structured` and `digest` are
    /// optional so a file written before they existed still decodes. `digest` is the round's
    /// `questionsDigest`: after `retry` a fresh round can have the same index and the same texts
    /// with different option ids, and only the digest tells those drafts are not this round's.
    private struct AnswerDrafts: Codable {
        var questions: [String]
        var answers: [String]
        var round: Int?
        var structured: [StructuredAnswer]?
        var digest: String?
    }

    private func answerDraftsURL(_ id: UUID) -> URL {
        store.directory(for: id).appendingPathComponent("answer-drafts.json")
    }

    /// Persists the open round's unsent answers, keyed by the round's index. `intake.json`
    /// already survives a relaunch in every state; the drafts were `@State` alone, so a release
    /// swap mid-answer threw away whatever had been typed. Refused for any round but the open
    /// one: a debounced write landing after Send would otherwise resurrect drafts for a round
    /// already answered.
    func saveAnswerDrafts(_ id: UUID, round: Int, answers: [StructuredAnswer]) {
        guard let i = intake(id), i.state == .needsAnswers, let open = i.exchanges.last,
              open.answers == nil, round == i.exchanges.count - 1 else { return }
        let presented = open.presentedQuestions
        guard Set(answers.map(\.questionID)).isSubset(of: Set(presented.map(\.id))) else { return }
        let byID = Dictionary(answers.map { ($0.questionID, $0) }, uniquingKeysWith: { _, last in last })
        let strings = presented.map { q in byID[q.id].map { q.render($0) } ?? "" }
        let drafts = AnswerDrafts(questions: open.questions, answers: strings, round: round, structured: answers,
                                  digest: open.questionsDigest)
        guard let data = try? JSONEncoder().encode(drafts) else { return }
        try? data.write(to: answerDraftsURL(id), options: .atomic)
    }

    /// The drafts for the open round, or nil. Drafts for any other question set are stale (a newer
    /// round replaced them), so they are deleted rather than left to match by accident later. A file with strings only (written before
    /// structured answers) loads as text answers while its questions still equal the round's.
    func answerDrafts(_ id: UUID, round: Int) -> [StructuredAnswer]? {
        guard let data = try? Data(contentsOf: answerDraftsURL(id)),
              let drafts = try? JSONDecoder().decode(AnswerDrafts.self, from: data) else { return nil }
        // Asking for a round that isn't open says nothing about the file, so it is left alone.
        guard let i = intake(id), round == i.exchanges.count - 1, let open = i.exchanges.last else { return nil }
        guard drafts.questions == open.questions, drafts.round ?? round == round,
              drafts.digest ?? open.questionsDigest == open.questionsDigest else {
            clearAnswerDrafts(id)
            return nil
        }
        let presented = open.presentedQuestions
        if let structured = drafts.structured {
            // Read back from disk, so not trusted to name only this round's options: an id the
            // question does not offer would make the round refuse the whole send as incomplete.
            let options = Dictionary(presented.map { ($0.id, Set($0.options.map(\.id))) }, uniquingKeysWith: { a, _ in a })
            return structured.map { answer in
                var kept = answer
                kept.selected = answer.selected.filter { options[answer.questionID]?.contains($0) == true }
                return kept
            }
        }
        guard drafts.answers.count == presented.count else {
            clearAnswerDrafts(id)
            return nil
        }
        return zip(presented, drafts.answers).map { StructuredAnswer(questionID: $0.id, selected: [], other: $1) }
    }

    private func clearAnswerDrafts(_ id: UUID) {
        try? FileManager.default.removeItem(at: answerDraftsURL(id))
    }

    /// Bead encodes (or goes straight to review); anything else starts planning rounds with the
    /// preset's stock config. The UI starts an edited config through `beginShaping` directly,
    /// and once that has run the intake is `.shaping`, so this can't overwrite it. `.parked`
    /// intakes — chosen before the round engine existed — resume through here too.
    func choose(_ id: UUID, preset: Preset) {
        guard var i = intake(id), [.awaitingChoice, .review, .parked].contains(i.state) else { return }
        guard preset == .bead else {
            // From `.review` only Bead (re-review the change set in hand) is meaningful: a
            // review already holds a finished change set, and shaping over it would silently
            // replace what the human is reviewing. Rejected here rather than left to fall
            // through `beginShaping`'s own state guard, so the rule is stated where it applies.
            guard i.state != .review else { return }
            guard let config = PresetExpansion.config(for: preset, available: availableModels()) else {
                return fail(id, "No model is available to run planning rounds.")
            }
            return beginShaping(id, preset: preset, config: config)
        }
        if i.changeSet != nil {
            i.state = .review
            save(i)
        } else {
            // The same optimistic start `answer` sets: without it the card drew the previous
            // turn's finished activity, clock stopped, until this turn wrote its first event.
            pending[id] = PendingStart(kind: .triage, since: now())
            start(id) { await $0.runTriage(id, turn: .encodeNow) }
        }
    }

    // MARK: - Shaping

    /// Starts planning rounds: records the preset and (possibly edited) config, queues the
    /// config's default play as the first command, then makes sure a runner is there to read
    /// it. Saved before the command is queued, so a runner that starts reading the moment it
    /// is spawned always finds the intake it belongs to already `.shaping`.
    func beginShaping(_ id: UUID, preset: Preset, config: RoundConfig) {
        guard var i = intake(id), i.state == .awaitingChoice || i.state == .parked else { return }
        i.chosenPreset = preset
        i.roundConfig = config
        i.state = .shaping
        i.failure = nil; i.rawFailureOutput = nil
        save(i)
        let play: TapeCommand = switch config.defaultPlay {
        case .toReview: .toReview
        case .nextMajor: .nextMajor
        case .step: .step
        }
        do { _ = try tapeStore(id).appendCommand(play) }
        catch { return fail(id, "Could not queue the first planning round: \(error)") }
        // Before `startRunner`: a refusal fails the intake, and `save` then drops this again.
        pending[id] = PendingStart(kind: .round(upcomingRound(id, config: config)), since: now())
        startRunner(id)
    }

    /// The round a play is about to run: the one already in flight, else the planner's next.
    private func upcomingRound(_ id: UUID, config: RoundConfig?) -> PlannedRound? {
        let tape = latestTapes[id] ?? tapeStore(id).loadTape()
        return tape.roundInProgress ?? config.flatMap { TapePlanner.next(after: tape, config: $0) }
    }

    /// Queues `command` for the runner, then relaunches it for anything that asks for more
    /// rounds — a runner that paused, stopped or reached a target has exited, so "play" means
    /// a new one.
    ///
    /// `.stop` with no live runner also starts one, to CONSUME it: left queued, the stop sat
    /// unread until the next play spawned a runner, which then read the stop first and exited
    /// — the play the human just pressed did nothing. The runner applies it, writes `.stopped`
    /// and exits. `.pause` needs no such care (a later play overrides it, since commands
    /// apply in order), and a note is consumed by whichever round runs next. A note, its
    /// removal and a plan edit spawn nothing here either: with no live runner they read as
    /// unacked commands, which the next tick's `resumeIfStalled` starts one to fold in.
    ///
    /// A command that shapes the tape (`TapeOverlay.folds`) is also published in this same turn,
    /// ahead of the runner — before `startRunner`, which may block on a spawn.
    func send(_ id: UUID, _ command: TapeCommand) {
        guard intake(id)?.state == .shaping else { return }
        // A play over an unsaved Rounds edit saves it first, before the command is queued and
        // the runner started — the runner reads the config before each round. A draft that
        // can't be saved holds the play back, with the reason in the editor, rather than run
        // agents the editor no longer shows. The one exception is a runner already live (one
        // folding a note, say): the play only retargets it, and holding it back would leave
        // the bar dead for as long as that runner lives; the draft stays, with its refusal.
        if Self.startsRounds(command), roundConfigDrafts[id] != nil, commitRoundConfigDraft(id) != nil,
           runner?.isRunning(id, tape: latestTapes[id]) != true { return }
        let seq: Int
        do { seq = try tapeStore(id).appendCommand(command) }
        catch { return fail(id, "Could not queue the command for the planning runner: \(error)") }
        queued(id, command, seq: seq)
    }

    /// What follows a command reaching the runner's queue: the tape it shapes shown at once, and
    /// a runner started (or a halt noted) for it.
    private func queued(_ id: UUID, _ command: TapeCommand, seq: Int) {
        if TapeOverlay.folds(command) {
            overlays[id, default: []].append(CommandEnvelope(seq: seq, command: command))
            publishTape(id, read: latestTapes[id] ?? tapeStore(id).loadTape())
        }
        switch command {
        case .note, .removeNote, .setNoteKind, .editPlan, .applyThreadDiff, .withdrawThreadEdit: return
        // A pause or stop withdraws the play that was starting: left pending, a runner that
        // reads the stop first and exits without a beat would leave "starting" up for good.
        case .pause:
            pending[id] = nil
            halts[id] = HaltRequest(kind: .pause, seq: seq)
        case .stop:
            pending[id] = nil
            halts[id] = HaltRequest(kind: .stop, seq: seq)
            if runner?.isRunning(id, tape: nil) != true { startRunner(id) }
        case .step, .nextMajor, .toReview, .revise:
            // A play queued after a pause overrides it (commands apply in order), so the bar
            // must stop saying "Pausing…" the moment the human changes their mind. A send-back
            // plays to review through its one Revise round.
            halts[id] = nil
            pending[id] = PendingStart(kind: .round(upcomingRound(id, config: intake(id)?.roundConfig)), since: now())
            startRunner(id)
        case .extend, .trim: startRunner(id)
        }
    }

    /// Makes `mode` the intake's default play — what clicking a play button does besides
    /// playing (spec §4), and what the button's dot marks. Routed through
    /// `RoundConfigEditor.setting` like every Rounds-editor edit, so it flags `customized`.
    func setDefaultPlay(_ id: UUID, _ mode: PlayMode) {
        guard let config = intake(id)?.roundConfig, config.defaultPlay != mode else { return }
        mutate(id) { $0.roundConfig = RoundConfigEditor.setting(config) { $0.defaultPlay = mode } }
    }

    // MARK: - Rounds edits while shaping

    private static func startsRounds(_ command: TapeCommand) -> Bool {
        switch command {
        case .step, .nextMajor, .toReview, .revise: true
        case .pause, .stop, .extend, .trim, .note, .removeNote, .setNoteKind, .editPlan, .applyThreadDiff, .withdrawThreadEdit: false
        }
    }

    /// Whether a shaping intake's Rounds editor takes edits right now (`DetailLayout.roundsEditing`):
    /// the runner's own liveness judgement — heartbeat or spawn grace — plus a play still
    /// starting, over the newest tape read.
    func roundConfigEditing(_ id: UUID) -> DetailLayout.RoundsEditing {
        guard let i = intake(id) else { return .readOnly }
        guard i.state == .shaping else { return DetailLayout.roundsEditing(state: i.state, status: .idle, runnerLive: false, starting: false) }
        let tape = latestTapes[id] ?? tapeStore(id).loadTape()
        return DetailLayout.roundsEditing(state: .shaping, status: tape.status,
                                          runnerLive: runner?.isRunning(id, tape: tape) == true,
                                          starting: pending[id] != nil)
    }

    /// What a shaping intake's editor may still change, from its tape. A play still starting, or
    /// a live runner that has not written its round yet, may already have read the config for the
    /// round about to start, so that round's stage is locked as a running one.
    func shapingEdit(_ id: UUID) -> ShapingEdit {
        let tape = latestTapes[id] ?? tapeStore(id).loadTape()
        guard tape.status != .running, tape.status != .reachedReview,
              pending[id] != nil || runner?.isRunning(id, tape: tape) == true,
              let config = intake(id)?.roundConfig, let next = TapePlanner.upcoming(after: tape, config: config).first
        else { return ShapingEdit(tape: tape) }
        return ShapingEdit(tape: tape, starting: next.stage)
    }

    /// Saves `config` as a shaping intake's round config, to apply from the next round. Returns
    /// nil once saved, else why not: never a change to what already ran or is running now
    /// (`ShapingEdit.refusal`), and never an agent whose account can't be resolved for a live
    /// runner (`IntakeRunnerControlling.coverAccounts`). The write is `intake.json`'s usual atomic save
    /// of the whole intake, with only `roundConfig` changed. Configs before shaping still go
    /// through `beginShaping`; this path is for shaping alone.
    @discardableResult
    func saveRoundConfig(_ id: UUID, _ config: RoundConfig) -> String? {
        guard let i = intake(id), i.state == .shaping, let saved = i.roundConfig else {
            return "Planning has moved on, so these rounds can't change now."
        }
        guard roundConfigEditing(id) == .editable else { return Self.pauseToEdit }
        if let refusal = shapingEdit(id).refusal(from: saved, to: config) { return refusal }
        // Accounts before the config: a runner that read the new config before its accounts
        // were written would pause the new agent's seat.
        if let refusal = runner?.coverAccounts(id, config: config) { return refusal }
        mutate(id) { $0.roundConfig = config }
        roundConfigRefusals[id] = nil
        return nil
    }

    /// The editor's line, and the refusal of a save, once the tape has reached review.
    static let pauseToEdit = "Planning reached review, so its rounds can't change here."

    /// Holds (or, with nil, drops) the editor's unsaved edit. A draft equal to the saved config
    /// is no edit, and is dropped so the editor never reads as unsaved for nothing.
    func setRoundConfigDraft(_ id: UUID, _ config: RoundConfig?) {
        let draft = config == intake(id)?.roundConfig ? nil : config
        guard roundConfigDrafts[id] != draft else { return }
        roundConfigDrafts[id] = draft
        if draft == nil { roundConfigRefusals[id] = nil }
    }

    /// Saves the held edit. nil once saved (or with nothing held), else the refusal, which the
    /// editor shows; the draft is kept on a refusal, to fix or revert.
    @discardableResult
    func commitRoundConfigDraft(_ id: UUID) -> String? {
        guard let draft = roundConfigDrafts[id] else { return nil }
        if let refusal = saveRoundConfig(id, draft) {
            roundConfigRefusals[id] = refusal
            return refusal
        }
        roundConfigDrafts[id] = nil
        return nil
    }

    // MARK: - Phone commands (spec §6.5)

    /// The phone's refusals land in the fleet log beside `FleetService`'s own `check=` lines, so
    /// one `log stream --predicate 'category == "fleet"'` shows a whole phone exchange.
    static let logger = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "fleet")

    /// Phone command tokens already accepted, per intake — a repeat is acked without being
    /// applied twice (a retry after a lost ack must not queue a second Step). Last 16 kept.
    /// This and the helpers below are internal, not private, so the phone's thread ops
    /// (`IntakeService+PhoneThreads`) share one token memory and one refusal log with these.
    ///
    /// A token belongs to one op: the memory is keyed by (token, the op's own function), so a client
    /// that reuses one token for two different ops on an intake does not have the second acked unapplied.
    var phoneTokens: [UUID: [PhoneToken]] = [:]
    static let maxRememberedPhoneTokens = 16

    struct PhoneToken: Hashable {
        let token: UUID
        /// The accepting op (its function name at the call site).
        let op: String
    }

    /// Each intake's review edits, newest last (`IntakeService+ReviewEdits`): what `intake.reviewEdit`
    /// undoes. The window's undo manager keeps its own steps; this is the one a socket can reach.
    var reviewHistory: [UUID: [ReviewStep]] = [:]

    /// Released intakes a phone is looking at, each with the watcher keeping its tasks live
    /// (`IntakeService+PhoneLiveTasks`). Stored here because an extension cannot hold state.
    var phoneWatches: [UUID: PhoneReleasedWatch] = [:]
    /// Each released intake's last live read, kept when its lease ends: a phone back after that
    /// sees it until the new watcher's first read lands, not every task Ready.
    var phoneLastLive: [UUID: [String: BeadSnapshot]] = [:]
    /// Each released intake's triage graph, read once: it never changes after release, so the
    /// detail poll that starts a lease reads it at most once per intake rather than on every
    /// lease and review fetch. A missing graph is cached too (`.some(nil)`).
    var phoneTriageGraphs: [UUID: GraphSnapshot?] = [:]
    /// The leases' sweep on `watchClock`, which keys subscribers by object identity — this
    /// service already ticks there as itself (`pollTapes`), and registering it again would
    /// replace that.
    let phoneWatchSweeper = PhoneWatchSweeper()
    /// Where each released intake's tasks stand, for its display status (`IntakeService+Execution`).
    /// Published: the list, the rail and the phone's rows redraw when a task closes or blocks.
    @Published var executionReads: [UUID: ExecutionRead] = [:]
    /// One watcher per project that has a released intake, keyed by `projectKey`.
    var executionWatches: [String: ExecutionWatch] = [:]
    /// Projects whose task graph a swarm needs although none of their intakes is watched: those that keep
    /// a branch lane (`SwarmService.laneProjects`).
    var laneProjects: () -> [String] = { [] }
    /// The execution reads' own beat on `watchClock`, which keys subscribers by object identity.
    let executionBeat = ExecutionBeat()
    /// The swarm's blocked tasks in a project, by task id (`SwarmService.blockers(project:)`),
    /// and the send that types a reply into a blocked agent's tab (`sendBlockerReply`: nil once
    /// sent, else why not). Handed in by `SessionStore`, which owns the swarm; a service with no
    /// swarm knows of no block and sends nothing.
    var phoneBlockers: (_ project: String) -> [String: TaskBlocker] = { _ in [:] }
    var phoneSendBlockerReply: (_ text: String, _ session: UUID) -> String? = { _, _ in "No swarm is running on this Mac." }
    /// What an intake's own swarm is doing (`SwarmReconciler.view(intake:)`); nil before the
    /// reconciler's first pass over its project. Handed in by `SessionStore`, which owns the
    /// reconciler; a service with none reads every released intake by its tasks alone.
    var swarmView: (UUID) -> IntakeSwarmView? = { _ in nil }
    /// What main lacks of an intake's work (`SwarmService.landing`). Not part of `swarmView`: an intake must not
    /// read Completed before the reconciler's first pass either.
    var landing: (_ project: String, _ intake: UUID) -> IntakeLanding? = { _, _ in nil }
    /// A project's open tasks that an unmet need blocks (`SwarmService.needBlockers`' dependents).
    var needTasks: (_ project: String) -> Set<String> = { _ in [] }
    /// The released intakes that need the human, as of the last execution beat. A deadline crossing
    /// publishes even when no read moved (`syncExecution`), so the rail and the detail header read
    /// this rather than a clock in their bodies, which an Equatable view would never re-run.
    var executionAttention: Set<UUID> = []
    /// Whether Flight Control is on for a project (`ProjectSettings.flywheelEnabled`). Handed in by
    /// `SessionStore`, which owns preferences; a service with none runs no intake's swarm.
    var isFlightControlOn: (_ project: String) -> Bool = { _ in false }
    /// Called after `executionReads` changed: a task closed, blocked or started somewhere, which is
    /// the reconciler's cue to pass (`SwarmReconciler.trigger`).
    var onExecutionChanged: (() -> Void)?
    /// The ETA coordinator's snapshot for a released intake (`ETACoordinator.snapshots`), handed in by
    /// `SessionStore`, which owns the coordinator; a service with none knows of no ETA.
    var etaSnapshot: (UUID) -> ETASnapshot? = { _ in nil }
    /// Read by the phone extensions, which cannot see the private `watchClock`.
    var phoneWatchClock: WatchClock? { watchClock }

    /// Whether `token` was already accepted for `id`. Checked BEFORE validating: a retry after
    /// a lost ack meets the state its first delivery changed — the note it removed is gone, the
    /// tape it paused is paused — and validating that would refuse a command that in fact landed.
    func alreadyAccepted(_ token: UUID, for id: UUID, op: String = #function) -> Bool {
        phoneTokens[id]?.contains(PhoneToken(token: token, op: op)) == true
    }

    /// Remembers `token` as accepted — only once the command passed validation, so a refusal
    /// does not burn the token and a corrected retry with the same one still applies.
    func accept(_ token: UUID, for id: UUID, op: String = #function) {
        var seen = phoneTokens[id, default: []]
        seen.append(PhoneToken(token: token, op: op))
        if seen.count > Self.maxRememberedPhoneTokens { seen.removeFirst(seen.count - Self.maxRememberedPhoneTokens) }
        phoneTokens[id] = seen
    }

    func refuse(_ code: String, _ id: UUID) -> String {
        Self.logger.info("check=\(code, privacy: .public) intake=\(id, privacy: .public)")
        return code
    }

    /// The intake a phone command may act on, or the refusal code: `send` silently drops a
    /// command for an intake that has left shaping, so the phone is told instead.
    func notShaping(_ id: UUID) -> String? {
        guard let i = intake(id) else { return refuse("unknown_intake", id) }
        return i.state == .shaping ? nil : refuse("intake_moved_on", id)
    }

    /// The phone's transport key (spec §6.5 `intakeTape`). Validated against the same
    /// `TransportRules` the desktop's control bar uses, so the phone cannot do what the Mac's
    /// own buttons would not. Returns nil when accepted, else a refusal code.
    func phoneTape(_ id: UUID, token: UUID, command: String, stage: String?) -> String? {
        if alreadyAccepted(token, for: id) { return nil }
        if let refusal = notShaping(id) { return refusal }
        let rules = TransportRules.make(tape: storedTape(id), config: intake(id)?.roundConfig)
        let tapeCommand: TapeCommand, button: TransportButton
        switch command {
        case "step": (tapeCommand, button) = (.step, .step)
        case "nextMajor": (tapeCommand, button) = (.nextMajor, .nextMajor)
        case "toReview": (tapeCommand, button) = (.toReview, .toReview)
        case "pause": (tapeCommand, button) = (.pause, .pause)
        case "stop": (tapeCommand, button) = (.stop, .stop)
        // ± carry the stage the phone was shown, and must still be the rule's: a phone acting on
        // a stale board would otherwise lengthen a stage the Mac has already moved past.
        case "extend":
            guard let s = rules.extendStage, stage == s.rawValue else { return refuse("not_allowed", id) }
            (tapeCommand, button) = (.extend(s, by: 1), .extend)
        case "trim":
            guard let s = rules.trimStage, stage == s.rawValue else { return refuse("not_allowed", id) }
            (tapeCommand, button) = (.trim(s, by: 1), .trim)
        default: return refuse("unknown_command", id)
        }
        guard rules.enabled.contains(button) else { return refuse("not_allowed", id) }
        accept(token, for: id)
        send(id, tapeCommand)
        return nil
    }

    /// The phone's Retry (`intakeRetry`): re-runs whatever halted planning, by the same paths the
    /// desktop's buttons take — ⏯ for a failed tape (validated by `TransportRules`, like
    /// `phoneTape`'s "step"), `retry(_:)` for an intake that failed or was interrupted.
    func phoneRetry(_ id: UUID, token: UUID) -> String? {
        if alreadyAccepted(token, for: id) { return nil }
        guard let i = intake(id) else { return refuse("unknown_intake", id) }
        switch i.state {
        case .failed, .interrupted:
            accept(token, for: id)
            retry(id)
        // Retry of a release that stopped partway: back to review, to fix what br refused and
        // release the rest (`resumeRelease`).
        case .partiallyReleased:
            guard resumeRelease(id) else { return refuse("not_allowed", id) }
            accept(token, for: id)
        case .shaping:
            let tape = storedTape(id)
            guard tape.status == .failed,
                  TransportRules.make(tape: tape, config: i.roundConfig).enabled.contains(.step) else {
                return refuse("not_allowed", id)
            }
            accept(token, for: id)
            send(id, .step)
        default:
            return refuse("intake_moved_on", id)
        }
        return nil
    }

    /// The failed round's seat files, read straight from `runs/`. `seats.files(id)` can't serve
    /// here: `pollSeats` only reads while the tape has a `roundInProgress`, and the runner clears
    /// that when a round fails — so on a real failed tape the feed is empty, and the halt panel
    /// lost the seat's output and its "Retry with another model" (seen on a failed polish round).
    /// Runs older than this attempt's `roundStartedAt` are an earlier attempt's, as in `pollSeats`.
    private func failedRoundSeats(_ id: UUID, round: PlannedRound) -> SeatFiles {
        let live = seats.files(id)
        if !live.activities.isEmpty || !live.records.isEmpty { return live }
        let store = tapeStore(id)
        let floor = storedTape(id).roundStartedAt?.addingTimeInterval(-1)
        func load<T: Decodable>(_ dir: URL, _ name: String) -> T? {
            readFile(dir.appendingPathComponent(name)).flatMap { try? IntakeJSON.decoder.decode(T.self, from: $0) }
        }
        var files = SeatFiles()
        for run in store.runNames(forRound: round) {
            let dir = store.runDirectory(run)
            if let a: SeatActivity = load(dir, "activity.json"), floor.map({ a.startedAt >= $0 }) ?? true { files.activities[run] = a }
            if let r: RunRecord = load(dir, "run.json"), floor.map({ r.started >= $0 }) ?? true { files.records[run] = r }
            if files.activities[run] != nil || files.records[run] != nil, let s: SeatResult = load(dir, "result.json") {
                files.results[run] = s
            }
        }
        return files
    }

    /// The failed round's seat and the end of what it printed — `stderr` then `stdout` from its
    /// `runs/<run>/`, each read from its own tail so a long transcript costs a seek, not a load.
    /// Empty for a tape that has not failed, or a round whose seat left no failed run.
    func failedSeat(_ id: UUID) -> (role: String, output: String?)? {
        guard let i = intake(id), let config = i.roundConfig else { return nil }
        let tape = storedTape(id)
        guard tape.status == .failed, let round = TapePlanner.upcoming(after: tape, config: config).first,
              let seat = HaltStatus.failedSeat(round: round, config: config, seats: failedRoundSeats(id, round: round))
        else { return nil }
        let dir = runDirectory(id, run: seat.run)
        let streams = ["stderr", "stdout"].compactMap { name -> String? in
            Self.tailOfFile(dir.appendingPathComponent(name), bytes: HaltStatus.outputLimit * 2)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        return (seat.role, streams.isEmpty ? nil : streams.joined(separator: "\n\n"))
    }

    /// The last `bytes` of a file as text (the cut moved to a character boundary), nil when unreadable.
    private static func tailOfFile(_ url: URL, bytes: Int) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        try? handle.seek(toOffset: size > UInt64(bytes) ? size - UInt64(bytes) : 0)
        guard let data = try? handle.readToEnd() else { return nil }
        return IntakeDetailProjection.tail(String(decoding: data, as: UTF8.self), limit: bytes)
    }

    /// The phone's choice of default play (spec §6.5 `intakeDefaultPlay`).
    func phoneDefaultPlay(_ id: UUID, token: UUID, mode: String) -> String? {
        if alreadyAccepted(token, for: id) { return nil }
        if let refusal = notShaping(id) { return refusal }
        guard let play = PlayMode(rawValue: mode) else { return refuse("unknown_mode", id) }
        accept(token, for: id)
        setDefaultPlay(id, play)
        return nil
    }

    /// The phone starting an intake (`intakeCreate`): the same `capture` the Mac's Triage button
    /// runs, under the id the phone minted. `project` is the path `FleetService` resolved from the
    /// phone's project id, after checking Flight Control is on for it — this service knows
    /// neither project ids nor their settings. An id that already exists is a retry of a create
    /// whose ack was lost (the phone reuses the id for the same press) and is acked whatever its
    /// token, since a phone that restarted between the two sends a new one; it never overwrites
    /// the intake already there.
    /// A request naming files outside the project is refused as `named_paths_outside` and creates
    /// nothing, neither the intake nor the token's acceptance: the resubmission under the same id
    /// (with the approved list) is a first create. Only a client that claims `FleetCapability.namedPaths`
    /// is refused this way; any other creates the intake with no grant.
    func phoneCreate(_ id: UUID, token: UUID, project: String, intent: String, allowedNamedPaths: [String]? = nil,
                     enforcesNamedPaths: Bool = true, detection: NamedPaths.Detection? = nil) -> String? {
        phoneCreateRefusal(id, token: token, project: project, intent: intent, allowedNamedPaths: allowedNamedPaths,
                           enforcesNamedPaths: enforcesNamedPaths, detection: detection)?.code
    }

    /// `phoneCreate` with the refusal's sentence, for the frame that carries it.
    func phoneCreateRefusal(_ id: UUID, token: UUID, project: String, intent: String, allowedNamedPaths: [String]? = nil,
                            enforcesNamedPaths: Bool = true, detection: NamedPaths.Detection? = nil) -> (code: String, message: String?)? {
        if alreadyAccepted(token, for: id) || intake(id) != nil { return nil }
        guard !intent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return (refuse("empty_intent", id), nil) }
        if let refusal = capture(intent: intent, project: project, id: id, allowedNamedPaths: allowedNamedPaths,
                                 enforcesNamedPaths: enforcesNamedPaths, detection: detection) {
            return (refuse(refusal.code, id), refusal.message)
        }
        accept(token, for: id)
        return nil
    }

    /// The phone's fidelity choice (`intakeChoose`): the same `choose(_:preset:)` the Mac's own
    /// Start runs, with the stock `PresetExpansion` config. Only for an intake still waiting on
    /// the choice — `.review` takes Single task alone on the Mac and is not offered from the phone.
    /// A fidelity with planning rounds needs an agent that can run them, checked here because
    /// `choose` would otherwise fail the whole intake for it, and the phone would be left with
    /// an error it cannot act on instead of a refusal it can word.
    func phoneChoose(_ id: UUID, token: UUID, preset: String) -> String? {
        if alreadyAccepted(token, for: id) { return nil }
        guard let i = intake(id) else { return refuse("unknown_intake", id) }
        guard i.state == .awaitingChoice || i.state == .parked else { return refuse("intake_moved_on", id) }
        guard let chosen = Preset(rawValue: preset) else { return refuse("unknown_preset", id) }
        if chosen != .bead, PresetExpansion.config(for: chosen, available: availableModels()) == nil {
            return refuse("no_agents", id)
        }
        accept(token, for: id)
        choose(id, preset: chosen)
        return nil
    }

    /// The phone starting a fidelity with its Rounds edited (`intakeStart`): `config` is what the
    /// phone wants to run and `base` the stock `PresetExpansion` config it edited from. Refused as
    /// `rounds_changed` once that stock config is no longer `base` (an agent signed in or out
    /// since the phone loaded it), so an edit is never applied over a plan the phone did not see.
    /// Otherwise the same `beginShaping` the Mac's own Start runs. The edited config must be one
    /// the phone could have made (`PhoneRoundsEdit.accepts`).
    func phoneStart(_ id: UUID, token: UUID, preset: String, config: WireRoundConfig, base: WireRoundConfig) -> String? {
        if alreadyAccepted(token, for: id) { return nil }
        guard let i = intake(id) else { return refuse("unknown_intake", id) }
        guard i.state == .awaitingChoice || i.state == .parked else { return refuse("intake_moved_on", id) }
        guard let chosen = Preset(rawValue: preset), chosen != .bead else { return refuse("unknown_preset", id) }
        let available = availableModels()
        guard let stock = PresetExpansion.config(for: chosen, available: available) else { return refuse("no_agents", id) }
        guard let baseConfig = PhoneRoundsEdit.roundConfig(base), PhoneRoundsEdit.sameRounds(baseConfig, stock) else {
            return refuse("rounds_changed", id)
        }
        guard var edited = PhoneRoundsEdit.roundConfig(config),
              PhoneRoundsEdit.accepts(edited, reference: stock, available: available) else {
            return refuse("invalid_config", id)
        }
        edited.customized = !PhoneRoundsEdit.sameRounds(edited, stock)
        accept(token, for: id)
        beginShaping(id, preset: chosen, config: edited)
        return nil
    }

    /// The phone saving an edit to a shaping intake's Rounds (`intakeRounds`). `rounds_changed`
    /// when `base` is no longer the saved config; otherwise the Mac editor's own save
    /// (`saveRoundConfig`), so a stage that already ran stays as it was, nothing changes while a
    /// round runs, and the refusal is the Mac's sentence (`RoundsRefusal`). An unsaved edit held
    /// on the Mac also refuses: saving over it would be undone the next time the Mac saves.
    func phoneRounds(_ id: UUID, token: UUID, config: WireRoundConfig, base: WireRoundConfig) -> String? {
        if alreadyAccepted(token, for: id) { return nil }
        guard let i = intake(id) else { return refuse("unknown_intake", id) }
        guard i.state == .shaping, let saved = i.roundConfig else { return refuse("intake_moved_on", id) }
        guard let baseConfig = PhoneRoundsEdit.roundConfig(base), PhoneRoundsEdit.sameRounds(baseConfig, saved) else {
            return refuse("rounds_changed", id)
        }
        guard var edited = PhoneRoundsEdit.roundConfig(config),
              PhoneRoundsEdit.accepts(edited, reference: saved, available: availableModels()) else {
            return refuse("invalid_config", id)
        }
        if PhoneRoundsEdit.sameRounds(edited, saved) {
            accept(token, for: id)
            return nil
        }
        if roundConfigDrafts[id] != nil { return refuse(RoundsRefusal.prefix + "These rounds are being edited on your Mac.", id) }
        edited.customized = true
        if let refusal = saveRoundConfig(id, edited) { return refuse(RoundsRefusal.prefix + refusal, id) }
        accept(token, for: id)
        return nil
    }

    /// A note from the phone (spec §6.5 `intakeNote`). The phone sends what it SHOWED — a block
    /// index and the rendered phrase — and the Mac builds the anchor from the markdown source,
    /// so the anchor is the same one the desktop's own highlight gesture would make. A phrase
    /// the source cannot be matched to anchors to its whole block: coarser, never the wrong one.
    func phoneNote(_ id: UUID, token: UUID, noteID: UUID, kind: String, text: String,
                   checkpoint: Int?, block: Int?, quote: String?) -> String? {
        if alreadyAccepted(token, for: id) { return nil }
        if let refusal = notShaping(id) { return refusal }
        // The backstop behind the token: a note id already pending IS this note, even under a
        // fresh token — a phone whose link dropped after the write may have lost the token it
        // sent it with — so it is acked without queuing a second copy.
        if pendingNotes(id).contains(where: { $0.id == noteID }) {
            accept(token, for: id)
            return nil
        }
        guard let noteKind = NoteKind(rawValue: kind) else { return refuse("unknown_kind", id) }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // An empty comment is a Highlight; every other kind says something or is not a note.
        guard !trimmed.isEmpty || noteKind == .comment else { return refuse("empty_note", id) }
        var anchor: NoteAnchor?
        if let checkpoint {
            let load: (Int, String) -> Data? = { self.checkpointFile(id, checkpoint: $0, $1) }
            guard let markdown = PlanSection.effectivePlan(checkpoint: checkpoint, tape: storedTape(id), loadFile: load)
            else { return refuse("unknown_checkpoint", id) }
            if let block {
                let blocks = PlanBlocks.split(markdown)
                guard let b = blocks.block(at: block) else { return refuse("unknown_block", id) }
                let scope = Self.occurrence(of: b, in: blocks, markdown: markdown)
                // A blank quote is no phrase: the whole block, as for nil, and not a fallback.
                let phrase = quote.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
                let found = phrase.flatMap { RenderedQuoteLocator.range(of: $0, within: scope, of: markdown) }
                if phrase != nil, found == nil {
                    Self.logger.info("check=note_anchor_fallback intake=\(id, privacy: .public)")
                }
                anchor = NoteAnchor(checkpoint: checkpoint, selecting: found ?? scope, in: markdown)
            }
        } else if block != nil {
            return refuse("unknown_checkpoint", id)
        }
        accept(token, for: id)
        send(id, .note(PlanNote(id: noteID, kind: noteKind, note: trimmed, anchor: anchor)))
        return nil
    }

    /// The phone withdrawing a note it added (spec §6.5 `intakeRemoveNote`) — only while it is
    /// still pending: a note a round has read has already shaped the plan.
    func phoneRemoveNote(_ id: UUID, token: UUID, noteID: UUID) -> String? {
        if alreadyAccepted(token, for: id) { return nil }
        if let refusal = notShaping(id) { return refusal }
        guard pendingNotes(id).contains(where: { $0.id == noteID }) else { return refuse("note_consumed", id) }
        accept(token, for: id)
        send(id, .removeNote(noteID))
        return nil
    }

    /// The phone retyping a note it (or the Mac) has queued — only while it is still pending: a
    /// round that has read a note read it as the type it had, and no later round reads it again.
    /// A type the note's words can't carry (a Question with nothing written) is `empty_note`.
    func phoneSetNoteKind(_ id: UUID, token: UUID, noteID: UUID, kind: String) -> String? {
        if alreadyAccepted(token, for: id) { return nil }
        if let refusal = notShaping(id) { return refusal }
        guard let noteKind = NoteKind(rawValue: kind) else { return refuse("unknown_kind", id) }
        guard let note = pendingNotes(id).first(where: { $0.id == noteID }) else { return refuse("note_consumed", id) }
        guard note.accepts(kind: noteKind) else { return refuse("empty_note", id) }
        accept(token, for: id)
        if note.kind != noteKind { send(id, .setNoteKind(noteID, noteKind)) }
        return nil
    }

    /// The phone answering the open clarifying round (`intake.answer`). `stale_questions` is the one
    /// code for "the round you answered is gone": the Mac moved past it, answered it itself, a
    /// retry replaced it at the same index (the digest no longer matches), or the intake no
    /// longer waits. Every other refusal is `answer(_:structured:)`'s own code.
    func phoneAnswer(_ id: UUID, round: Int, digest: String, answers: [WireStructuredAnswer], token: UUID) -> String? {
        if alreadyAccepted(token, for: id) { return nil }
        guard let i = intake(id) else { return refuse("unknown_intake", id) }
        guard i.state == .needsAnswers, round == i.exchanges.count - 1, let open = i.exchanges.last,
              open.answers == nil, open.questionsDigest == digest
        else { return refuse("stale_questions", id) }
        let mapped = answers.map { StructuredAnswer(questionID: $0.questionID, selected: $0.selected, other: $0.other) }
        if let refusal = answer(id, structured: mapped) { return refuse(refusal.rawValue, id) }
        accept(token, for: id)
        return nil
    }

    /// `id`'s notes no round has read yet: the tape's pending notes with the queued note commands
    /// no runner has acked folded on top. `TapeOverlay` does not fold notes, so a note sent a
    /// moment ago is only a line in `commands.jsonl` until a runner reads it — and withdrawing it
    /// then is exactly the phone's undo, which must not be refused as consumed.
    private func pendingNotes(_ id: UUID) -> [PlanNote] {
        let tape = storedTape(id)
        return tapeStore(id).commands(after: tape.ackedCommandSeq).reduce(into: tape.pendingNotes) { notes, queued in
            switch queued.command {
            case .note(let note): notes.append(note)
            case .removeNote(let withdrawn): notes.removeAll { $0.id == withdrawn }
            case .setNoteKind(let noteID, let kind):
                if let i = notes.firstIndex(where: { $0.id == noteID }), notes[i].accepts(kind: kind) { notes[i].kind = kind }
            default: break
            }
        }
    }

    /// Block `b`'s own place in `markdown`, found by walking every block up to it in order, each
    /// search starting where the previous hit ended. Block text is verbatim source, but a bare
    /// search matches substrings: `- TBD` would be found inside an earlier `- TBD later`, or a
    /// paragraph `Scope` inside `## Scope`, and the note anchored on the wrong passage. Walking
    /// the blocks in order also takes the second of two identical items for the second.
    /// The whole plan if a search fails, which `split` makes impossible in practice.
    static func occurrence(of b: PlanBlocks.Block, in blocks: PlanBlocks, markdown: String) -> Range<String.Index> {
        let whole = markdown.startIndex..<markdown.endIndex
        var from = markdown.startIndex
        for block in blocks.blocks.prefix(b.index + 1) {
            guard let hit = markdown.range(of: block.text, range: from..<markdown.endIndex) else { return whole }
            if block.index == b.index { return hit }
            from = hit.upperBound
        }
        return whole
    }

    /// Which models planning rounds can seat: the PATH probe triage uses, run off the main
    /// actor by `init`. Until that lands, the stock both-harness defaults — never a blocking
    /// login-shell lookup on the main actor. A default naming a harness this machine lacks
    /// is not silent: its round fails and falls back or pauses with a diagnosis.
    func availableModels() -> AvailableModels {
        availableModelsCache ?? .defaults
    }

    /// `availableModels()` with the model lists the Rounds editor menus show: every account's and
    /// pool's list, and for each agent the one of the account `project` bills (nil: the agent's
    /// built-in home), so the menu a role shows is the one its account can run.
    func availableModels(project: String?) -> AvailableModels {
        var available = availableModels()
        available.optionsByAccount.merge(modelLists) { _, listed in listed }
        let billing = project.map(planningBilling(project:)) ?? [:]
        for agent in AgentID.allCases {
            let key = ModelListTargets.key(agent, billing[agent]?.choice)
            if let list = modelLists[key] ?? modelLists[ModelListTargets.key(agent, nil)], !list.isEmpty {
                available.options[agent] = list
            }
        }
        return available
    }

    /// Fills `modelLists` from the store, so the editor has lists before the first refresh lands.
    func loadCachedModelLists() {
        guard let refresher = modelRefresher, let targets = modelListTargets?() else { return }
        modelLists = refresher.cached(targets)
    }

    /// The detection itself, or nil until it lands — unlike `availableModels()`, which stands the
    /// stock defaults in for it. Settings' tab model pickers need the difference: "no list yet"
    /// and "the CLI listed these" are different notes (`TabModelChoices`).
    var detectedModels: AvailableModels? { availableModelsCache }

    /// Resolves which account each planning agent bills for a project (unify brief R9) — set by
    /// `SessionStore`, which owns preferences, so this service never reads them itself. nil (a
    /// test host) runs triage on the built-in home and shows no billing line.
    var accountResolver: AccountResolving?
    /// The pools, accounts and session environments a need's probe runs under — set by
    /// `SessionStore`, which owns preferences. nil (a test host) probes under no account.
    var needProbeSetup: (@MainActor () -> NeedProbeSetup)?
    /// Runs a probe's command; a recorder in tests.
    var needCommandRunner: any CommandRunner = SystemCommandRunner()
    /// The latest probe of each need, by `NeedItem.id`. In memory only: a probe is the maintainer's
    /// click, and what it showed is stale after a restart.
    @Published private(set) var lastProbe: [String: ProbeOutcome] = [:]
    func recordProbe(_ outcome: ProbeOutcome, for needID: String) { lastProbe[needID] = outcome }
    /// Told when triage starts on a pool whose every member is over its hard limit (intake id,
    /// project path, notice) — the runner's starts report through `IntakeRunnerController
    /// .onAccountNotice`. `SessionStore` posts both as a user notification.
    var onAccountNotice: ((UUID, String, AccountNotice) -> Void)?

    /// What each agent bills for `project`, for the Rounds editor's read-only "Bills:" line.
    /// Read when the editor draws, never captured, so a reassignment in Settings shows next time.
    func planningBilling(project: String) -> [AgentID: AccountBilling] {
        guard let accountResolver else { return [:] }
        return Dictionary(uniqueKeysWithValues: AgentID.allCases.map { ($0, accountResolver.billing($0, project: project)) })
    }

    /// The Rounds editor's account picker for every agent in `project`.
    func planningAccountMenus(project: String) -> [AgentID: AccountMenu] {
        guard let accountResolver else { return [:] }
        return Dictionary(uniqueKeysWithValues: AgentID.allCases.map { ($0, accountResolver.accountMenu($0, project: project)) })
    }

    func markEditNoteShown(_ id: UUID) { editNoteShown.insert(id) }

    /// Intake `id`'s plan-edit router, made on first use and kept while it shapes.
    func editRouter(_ id: UUID) -> PlanEditRouter {
        if let router = editRouters[id] { return router }
        let router = PlanEditRouter()
        editRouters[id] = router
        return router
    }

    /// Intake `id`'s folded plan sections, made on first use and kept while it shapes — so an
    /// intake switch, which rebuilds the editor, comes back to the plan folded as it was left.
    func planFolds(_ id: UUID) -> PlanFoldStore {
        if let store = planFoldStores[id] { return store }
        let store = PlanFoldStore()
        planFoldStores[id] = store
        return store
    }

    /// Intake `id`'s plan reading position and caret, made on first use — so leaving the project
    /// for an agent's tab, which rebuilds the editor, comes back to the line that was being read.
    func planScroll(_ id: UUID) -> PlanScrollMemory {
        if let memory = planScrollMemories[id] { return memory }
        let memory = PlanScrollMemory()
        planScrollMemories[id] = memory
        return memory
    }

    /// The task view last chosen for intake `id`; nil before the human chose one, which
    /// `TaskViewState.defaultMode(for:)` turns into the state's default.
    func taskViewMode(_ id: UUID) -> TaskViewMode? { taskViewModes[id] }

    func setTaskViewMode(_ mode: TaskViewMode, for id: UUID) { taskViewModes[id] = mode }

    /// The pane tab last chosen for intake `id` from review on; nil before the human chose one, which
    /// `DetailLayout.paneTab(stored:preset:)` turns into Tasks.
    func paneTab(_ id: UUID) -> ShapingModel.ViewerMode? { paneTabs[id] }

    func setPaneTab(_ tab: ShapingModel.ViewerMode, for id: UUID) { paneTabs[id] = tab }

    /// `project`'s expanded composer's reading position and caret, as `planScroll`.
    func composerScroll(forProject project: String) -> PlanScrollMemory {
        let key = Self.projectKey(project)
        if let memory = composerScrollMemories[key] { return memory }
        let memory = PlanScrollMemory()
        composerScrollMemories[key] = memory
        return memory
    }

    func recordEditConflict(_ id: UUID, _ conflict: EditConflict) {
        editConflicts[id, default: []].append(conflict)
    }

    /// The live card's conflict banner for `id`'s plan head `head`: the runner's conflicts
    /// and the app's, newest last.
    func editConflictNotice(_ id: UUID, tape: Tape, head: Int?) -> EditConflictNotice? {
        let names = { (checkpoint: Int) in
            tape.checkpoints.first { $0.id == checkpoint }.map(PlanSection.checkpointName) ?? "checkpoint \(checkpoint)"
        }
        return EditLayer.conflictNotice(PlanLayers.conflictedEdits(tape) + (editConflicts[id] ?? []), head: head, names: names)
    }

    /// A file a round wrote into `checkpoints/<checkpoint>/` — the plan section's `loadFile`.
    /// A synchronous read on the main actor: fine at plan sizes (a plan, a change set, a
    /// graph — kilobytes), and `PlanSection` only calls it when its viewer key changes.
    func checkpointFile(_ id: UUID, checkpoint: Int, _ path: String) -> Data? {
        readFile(tapeStore(id).checkpointDirectory(checkpoint).appendingPathComponent(path))
    }

    /// `id`'s tape as it stands: the polled copy while shaping, else read from disk — `tapes`
    /// drops an intake once it leaves shaping, and the review's final plan still needs it.
    func storedTape(_ id: UUID) -> Tape {
        tapes[id] ?? latestTapes[id] ?? tapeStore(id).loadTape()
    }

    /// `runs/<run>/` for one of `id`'s seats — what the inspector's seat detail shows and
    /// reveals in the Finder.
    /// The plan's directory on disk, for Show in Finder.
    func directory(_ id: UUID) -> URL { store.directory(for: id) }

    func runDirectory(_ id: UUID, run: String) -> URL {
        tapeStore(id).runDirectory(run)
    }

    /// Every note on `id`'s published tape — consumed ones with the round that read them, then
    /// the pending ones — for the notes rail and the plan's highlights. In memory, no file read.
    func notes(_ id: UUID) -> [TapeNote] {
        tapes[id].map { tapeStore(id).notes(in: $0) } ?? []
    }

    /// Whether `agent` has a live Flight Deck session in `project` — what release's delivery
    /// checks before it messages or takes back a task (`DeliveryPlanner`).
    func holderHasSession(project: String, agent: String) -> Bool { hasSession(project, agent) }

    /// How many notes a round consumed on `id`'s tape, once shaping has ended too
    /// (`storedTape`'s disk fallback, unlike `notes(_:)` above) — the release review's "N
    /// notes carried into task notes" (spec §10).
    func consumedNotesCount(_ id: UUID) -> Int {
        tapeStore(id).notes(in: storedTape(id)).lazy.filter { $0.consumedBy != nil }.count
    }

    /// One clock beat: re-read the tape of every `.shaping` intake whose `tape.json` changed
    /// since the last read (one stat each when nothing did), publish it, move a tape that
    /// reached review into release review, bring back a runner that died mid-work, and collect
    /// any daemon queued in `pendingReaps` that has stopped running. The same beat follows the
    /// round in progress's seats (`pollSeats`), refolds convergence when a round lands, and
    /// settles pending starts — one clock for all of it, never a second timer. Also run once by
    /// launch recovery, which is what makes a relaunch resume.
    func pollTapes() {
        let shaping = Set(intakes.lazy.filter { $0.state == .shaping }.map(\.id))
        let tracked = Set(latestTapes.keys).union(tapes.keys).union(tapeDates.keys).union(seatRounds.keys)
            .union(seatActivities.keys).union(runRecords.keys).union(seatResults.keys).union(convergence.keys)
            .union(convergenceKeys.keys).union(coverage.keys).union(halts.keys).union(editConflicts.keys).union(editRouters.keys).union(planFoldStores.keys)
            .union(overlays.keys).union(pendingCommandsMemo.keys).union(queuedPlansMemo.keys).union(threadEditStamps.keys)
        for gone in tracked.subtracting(shaping) {
            tapes[gone] = nil
            overlays[gone] = nil
            pendingCommandsMemo[gone] = nil
            queuedPlansMemo[gone] = nil
            threadEditStamps[gone] = nil
            latestTapes[gone] = nil
            tapeDates[gone] = nil
            forgetSeats(gone)
            convergence[gone] = nil
            convergenceKeys[gone] = nil
            convergenceFolds[gone] = nil
            coverage[gone] = nil
            halts[gone] = nil
            editConflicts[gone] = nil
            editRouters[gone] = nil
            planFoldStores[gone] = nil
        }
        for id in shaping {
            let store = tapeStore(id)
            let modified = (try? FileManager.default.attributesOfItem(atPath: store.tapeURL.path))?[.modificationDate] as? Date
            if latestTapes[id] == nil || modified != tapeDates[id] {
                tapeDates[id] = modified
                let tape = store.loadTape()
                if let words = Self.announcement(from: latestTapes[id], to: tape) { announce(words) }
                latestTapes[id] = tape
                publishTape(id, read: tape)
            }
            // Already seeded (a view asked first) is skipped: the values since then were observed.
            if !flapSeeded.contains(id) { _ = flapPolicy(for: id) }
            refreshThreadEditStamp(id)
            refreshConvergence(id)
            pollSeats(id)
            if let halt = halts[id], let acked = latestTapes[id]?.ackedCommandSeq, acked >= halt.seq { halts[id] = nil }
            // Decided on the tape with the queued commands folded in: until the runner folds a
            // send-back's `.revise`, `tape.json` still reads the review (or the failure) it left.
            let folded = latestTapes[id].map { withPendingCommands(id, $0) }
            if folded?.status == .reachedReview { finishShaping(id) }
            else if !(folded.map { sendBackFailed(id, tape: $0) } ?? false) { resumeIfStalled(id) }
        }
        // In review too (A2-4, A2-12): a visual still to make there needs a runner, and a revision
        // made as the last round landed needs its snapshots before release.
        let inReview = Set(intakes.lazy.filter { $0.state == .review }.map(\.id))
        pollThreads(shaping.union(inReview))
        pollVisualSnapshots(shaping.union(inReview))
        pollTriageActivity()
        settlePending()
        collectThreadStops()
        collectPendingTrash()
        if let runner {
            for id in pendingReaps where !runner.isRunning(id, tape: nil) {
                runner.reap(id)
                pendingReaps.remove(id)
            }
            // After this tick's respawns, so a runner just started is seen inside its grace.
            runner.syncAccountLeases(Array(shaping))
        }
    }

    /// Re-reads the round in progress's `runs/<run>/activity.json`, `run.json` and `result.json`, each gated on
    /// its own mtime. Nothing is read while the tape has no round in progress: every run on disk
    /// then belongs to a round that already landed (or was thrown away), which the finished
    /// cards draw from the checkpoint instead.
    private func pollSeats(_ id: UUID) {
        guard let round = latestTapes[id]?.roundInProgress else { return forgetSeats(id) }
        if seatRounds[id] != round {
            forgetSeats(id)
            seatRounds[id] = round
        }
        let store = tapeStore(id)
        var activities = seatActivities[id] ?? [:], records = runRecords[id] ?? [:], results = seatResults[id] ?? [:]
        for run in store.runNames(forRound: round) {
            let dir = store.runDirectory(run)
            if let activity: SeatActivity = readIfModified(id, dir.appendingPathComponent("activity.json")) {
                activities[run] = activity
            }
            if let record: RunRecord = readIfModified(id, dir.appendingPathComponent("run.json")) {
                records[run] = record
            }
            if let result: SeatResult = readIfModified(id, dir.appendingPathComponent("result.json")) {
                results[run] = result
            }
        }
        // A retried round keeps its `PlannedRound`, so the failed attempt's seats are still under
        // the same run names (a fallback seat's own directory is never overwritten). Anything
        // that started before this attempt did is history, not a seat at work.
        if let floor = latestTapes[id]?.roundStartedAt?.addingTimeInterval(-1) {
            activities = activities.filter { $0.value.startedAt >= floor }
            records = records.filter { $0.value.started >= floor }
            // A result carries no clock of its own; it belongs to this attempt only if its run
            // does — else the failed attempt's outcome would sit on the retried seat's row.
            results = results.filter { activities[$0.key] != nil || records[$0.key] != nil }
        }
        // Compared first: republishing an unchanged map would redraw every observer each tick.
        if activities != seatActivities[id] ?? [:] { seatActivities[id] = activities }
        if records != runRecords[id] ?? [:] { runRecords[id] = records }
        if results != seatResults[id] ?? [:] { seatResults[id] = results }
    }

    /// `file` decoded, only when its mtime moved since the last read; nil otherwise (unchanged,
    /// absent, or not decodable — a torn write is re-read when its replacement lands).
    private func readIfModified<T: Decodable>(_ id: UUID, _ file: URL) -> T? {
        guard let modified = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date,
              modified != seatFileDates[id]?[file.path] else { return nil }
        seatFileDates[id, default: [:]][file.path] = modified
        return readFile(file).flatMap { try? IntakeJSON.decoder.decode(T.self, from: $0) }
    }

    private func forgetSeats(_ id: UUID) {
        if seatActivities[id] != nil { seatActivities[id] = nil }
        if runRecords[id] != nil { runRecords[id] = nil }
        if seatResults[id] != nil { seatResults[id] = nil }
        seatFileDates[id] = nil
        seatRounds[id] = nil
    }

    /// Refolds `convergence` when its key moved (see `convergenceKeys`) — one stat a tick
    /// otherwise. The fold itself runs detached: it diffs every refine/polish plan pair, which
    /// on a long tape is real work to do on the main actor every time a round lands. A result
    /// whose key has since moved on is dropped rather than published over a newer one.
    private func refreshConvergence(_ id: UUID) {
        guard let tape = latestTapes[id] else { return }
        let store = tapeStore(id)
        let edits = store.headPlanCheckpoint(in: tape).flatMap {
            (try? FileManager.default.attributesOfItem(atPath: store.userEditsURL(checkpoint: $0).path))?[.modificationDate] as? Date
        }
        let key = ConvergenceKey(count: tape.checkpoints.count, userEdits: edits)
        guard convergenceKeys[id] != key else { return }
        convergenceKeys[id] = key
        let checkpoints = tape.checkpoints, readFile = readFile
        convergenceFolds[id] = Task.detached(priority: .utility) { [weak self] in
            let cycles = ConvergenceSeries.cycles(checkpoints) {
                readFile(store.checkpointDirectory($0).appendingPathComponent($1))
            }
            let readings = CoverageSeries.readings(checkpoints) {
                readFile(store.checkpointDirectory($0).appendingPathComponent($1))
            }
            await MainActor.run { [weak self] in
                guard let self, self.convergenceKeys[id] == key else { return }
                if self.convergence[id] != cycles {
                    let first = self.convergence[id] == nil
                    self.convergence[id] = cycles
                    // The first series is not news: it was true before anyone looked, and the board
                    // was seeded without it (it is folded after). Later ones flap as they change.
                    if first, self.flapSeeded.contains(id), let word = ConvergenceCellModel(cycles: cycles)?.word {
                        self.flapPolicies[id]?.seed(surface: "lcd.convergence", text: word)
                    }
                }
                if self.coverage[id] != readings {
                    let first = self.coverage[id] == nil
                    self.coverage[id] = readings
                    // As with the CONVERGENCE word: the first readings were true before anyone
                    // looked, so the word they make is seeded rather than flapped in.
                    if first, self.flapSeeded.contains(id), let intake = self.intake(id), let config = intake.roundConfig,
                       let word = CoverageCellModel(intake: intake, tape: tape, config: config, readings: readings,
                                                    cycles: self.convergence[id] ?? [])?.word {
                        self.flapPolicies[id]?.seed(surface: "lcd.coverage", text: word)
                    }
                }
            }
        }
    }

    /// The convergence fold in flight for `id`, if any — so tests (and nothing else) can await it.
    func convergenceFold(for id: UUID) -> Task<Void, Never>? { convergenceFolds[id] }

    /// Marks everything the board shows right now as already shown (see `FlapPolicy.seed`), once
    /// per intake, from the tape as last read or straight off disk. Without it the first mount of
    /// the board flapped every field, replaying values that had been on the tape for hours. Not
    /// marked seeded until the intake is shaping: before then there is no board to seed.
    private func seedFlapsIfNeeded(_ i: Intake, _ policy: FlapPolicy) {
        guard !flapSeeded.contains(i.id), i.state == .shaping, let config = i.roundConfig else { return }
        flapSeeded.insert(i.id)
        let tape = latestTapes[i.id] ?? tapeStore(i.id).loadTape()
        let board = BoardModel(intake: i, tape: tape, config: config, now: now(), selected: nil, preview: nil)
        // The LCD's text values too, the CONVERGENCE and COVERAGE words included once their
        // series are known; a series folded after this is seeded as it lands (`refreshConvergence`).
        let lcd = LCDModel(tape: tape, config: config, board: board, seats: [],
                           convergence: convergence[i.id].flatMap { ConvergenceCellModel(cycles: $0) },
                           coverage: coverage[i.id].flatMap { CoverageCellModel(intake: i, tape: tape, config: config, readings: $0,
                                                                                 cycles: convergence[i.id] ?? []) },
                           preview: nil, now: now())
        for (surface, text) in board.flapTexts.merging(lcd.flapTexts, uniquingKeysWith: { a, _ in a }) {
            policy.seed(surface: surface, text: text)
        }
    }

    /// Clears every pending start whose work has shown a sign of life, and turns one silent for
    /// `queuedAfter` into the quiet queued state.
    private func settlePending() {
        let clock = now()
        for (id, start) in pending {
            if heardFrom(id, since: start) {
                pending[id] = nil
            } else if !start.queued, clock.timeIntervalSince(start.since) >= Self.queuedAfter {
                pending[id]?.queued = true
            }
        }
    }

    /// Activity or a heartbeat dated at or after the click — or, for a round, a tape the runner
    /// rewrote since the click into anything but `.idle`. Dated, not merely present: the
    /// previous turn's `activity.json` or a dead runner's last heartbeat is still on disk when
    /// the click lands, and counting it would clear "starting" before anything started. The
    /// tape rule catches a runner that adopted the play and already finished (paused, stopped,
    /// failed, reached review) between two ticks: its exit clears the heartbeat and the round's
    /// seats are gone with `roundInProgress`, so without it "queued" stuck for good. A second's
    /// grace absorbs the millisecond rounding those dates are stored with.
    private func heardFrom(_ id: UUID, since start: PendingStart) -> Bool {
        let after = start.since.addingTimeInterval(-1)
        switch start.kind {
        case .triage:
            return (triageActivities[id]?.startedAt).map { $0 >= after } ?? false
        case .round:
            if let beat = latestTapes[id]?.heartbeat, beat >= after { return true }
            if let written = tapeDates[id], written >= after, let status = latestTapes[id]?.status, status != .idle {
                return true
            }
            return seatActivities[id]?.values.contains { $0.startedAt >= after } ?? false
        }
    }

    /// Publishes `read` — the runner's tape — with the overlay commands it hasn't acked replayed
    /// on top, dropping the ones it has. The one writer of `tapes` for a shaping intake, so a
    /// click and a tick can't publish two different answers.
    private func publishTape(_ id: UUID, read: Tape) {
        let unacked = TapeOverlay.unconsumed(overlays[id] ?? [], by: read)
        overlays[id] = unacked.isEmpty ? nil : unacked
        let shown = TapeOverlay.applying(unacked, to: read, config: intake(id)?.roundConfig)
        if tapes[id].map({ !Self.sameIgnoringLiveness($0, shown) }) ?? true { tapes[id] = shown }
    }

    /// Equal but for the runner's liveness fields, which change every poll of a running tape
    /// and which no view draws — see `latestTapes`.
    private static func sameIgnoringLiveness(_ a: Tape, _ b: Tape) -> Bool {
        var a = a, b = b
        a.heartbeat = nil; b.heartbeat = nil
        a.runnerPID = nil; b.runnerPID = nil
        return a == b
    }

    /// A tape with unfinished work — `.running`, `.idle` with a target, or commands queued that
    /// no runner has acked — and no live runner behind it: the runner crashed or was killed,
    /// at launch or mid-session, or a spawn was deferred (`RunnerStartError.notReady`). A
    /// paused, stopped or failed tape with nothing queued stopped for a reason the human has
    /// to see, and respawning it would just stop again. `isRunning` is the controller's own
    /// heartbeat/grace judgement, so a just-spawned runner that hasn't written yet is never
    /// spawned twice.
    private func resumeIfStalled(_ id: UUID) {
        guard let runner, let tape = latestTapes[id],
              tape.status == .running || (tape.status == .idle && tape.target != .none) || hasPendingCommands(id, tape),
              !runner.isRunning(id, tape: tape) else { return }
        startRunner(id)
    }

    /// The change set and graph of the latest checkpoint that carries a change set; nil when none
    /// does, or that one's change set or graph cannot be read.
    private func latestCheckpointPlan(_ id: UUID, tape: Tape) -> (changeSet: ChangeSet, graph: Data)? {
        let store = tapeStore(id)
        for cp in tape.checkpoints.reversed() {
            let dir = store.checkpointDirectory(cp.id)
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("changeset.json")) else { continue }
            guard let cs = try? ChangeSet.decode(data),
                  let graph = try? Data(contentsOf: dir.appendingPathComponent("graph.json")) else { return nil }
            return (cs, graph)
        }
        return nil
    }

    /// The tasks a plan stands on before it reaches review, for the Needs inspector: while shaping,
    /// the latest round's checkpoint (so a round that finishes shows its needs), else the change
    /// set triage proposed over the triage graph. nil when there is no change set yet.
    func workingTasks(_ id: UUID) -> TaskSet? {
        guard let i = intake(id) else { return nil }
        if i.state == .shaping, let plan = latestCheckpointPlan(id, tape: storedTape(id)) {
            return TaskSet(changeSet: plan.changeSet, graph: try? IntakeJSON.decoder.decode(GraphSnapshot.self, from: plan.graph))
        }
        return i.changeSet.map { TaskSet(changeSet: $0, graph: triageGraph(id)) }
    }

    /// The runner reached review: its final change set is whatever the LATEST checkpoint that
    /// carries one says (a freshEyes/dedup round may have come after polish, or a plan-only
    /// round after both). Its `graph.json` — the snapshot encode validated against, carried
    /// forward by every round since — replaces triage's, because release review measures drift
    /// from and re-validates against `triageGraph`; the triage-time graph predates beads the
    /// shaped change set may reference, and would make the review sheet fail to load.
    private func finishShaping(_ id: UUID) {
        guard var i = intake(id), i.state == .shaping, let tape = latestTapes[id] else { return }
        let found = latestCheckpointPlan(id, tape: tape)
        pendingReaps.insert(id)
        // Never an empty review: with nothing to release, "review" would be a dead end that
        // looks like success.
        guard let found else {
            return fail(id, "Planning rounds reached review, but no checkpoint has a readable change set and graph to release.")
        }
        do {
            try FileManager.default.createDirectory(at: triageDirectory(id), withIntermediateDirectories: true)
            try found.graph.write(to: triageDirectory(id).appendingPathComponent("graph.json"), options: .atomic)
        } catch {
            return fail(id, "Could not record the planning rounds' graph for release review: \(error)")
        }
        i.changeSet = found.changeSet
        // A new review: an unchanged change set must not keep the last round's revised marks.
        reviseDiffs[id] = nil
        i.ratingOverrides = [:]; i.reviewPatch = nil; i.reviewDrops = [:]; i.confirmedDrift = []
        i.failure = nil
        i.state = .review
        save(i)
    }

    /// A send-back's round failed (its review checkpoint could not be written, or the Revise patch
    /// was refused twice): back to the review it left, which still has its change set and every
    /// edit, with the reason in the review bar. Sending back again plans the next revision past
    /// this one (`TapePlanner` supersedes it). `tape` has the queued commands folded in, so a
    /// send-back queued over the failure is not mistaken for it. True when it moved the intake.
    private func sendBackFailed(_ id: UUID, tape: Tape) -> Bool {
        guard var i = intake(id), i.state == .shaping, i.changeSet != nil, let config = i.roundConfig,
              tape.status == .failed,
              let failed = TapePlanner.upcoming(after: tape, config: config).first,
              [.yourReview, .revise].contains(failed.stage) else { return false }
        pendingReaps.insert(id)
        reviseDiffs[id] = nil
        let why = tape.pauseDiagnosis.map { ": \($0.detail)" } ?? ""
        i.failure = "Send Back didn't finish\(why). Your review is as you left it — send the tasks back again, or release."
        i.state = .review
        save(i)
        return true
    }

    /// `ensureRunning`, with a refusal failing the intake so it shows why nothing is running.
    private func startRunner(_ id: UUID) {
        guard let runner else { return fail(id, "This build cannot run planning rounds (no runner).") }
        // The runner is wanted again (a retry); collecting it later would kill that one.
        pendingReaps.remove(id)
        // The round runner reads this at each round; written here so it is this project's latest.
        if let project = intake(id)?.projectPath { writeCalibration(id, project: project) }
        // `.notReady` isn't a refusal: the tick retries it, since the queued command (or the
        // tape's unfinished work) still reads as work to `resumeIfStalled`.
        if case .failure(let error) = runner.ensureRunning(id), error != .notReady {
            fail(id, "Could not start the planning runner: \(Self.describe(error))")
        }
    }

    /// Readable text for a start refusal. `if case` rather than an exhaustive `switch` so a
    /// case added to `RunnerStartError` later still reads sensibly here without an edit.
    static func describe(_ error: RunnerStartError) -> String {
        if case .noBundledCLI = error { return "this build has no bundled flightdeck CLI" }
        if case .noFdAbduco = error { return "this build has no usable fd-abduco" }
        if case .spawnFailed(let why) = error { return why }
        if case .accountUnavailable(let why) = error { return why }
        return String(describing: error)
    }

    func retry(_ id: UUID) {
        guard var i = intake(id), i.state == .failed || i.state == .interrupted else { return }
        // A shaping run that failed (a runner that wouldn't start, a review with nothing to
        // release) still has its tape: resume it where it stopped rather than throwing away
        // every round for a fresh triage.
        if i.state == .failed, i.roundConfig != nil, let preset = i.chosenPreset, preset != .bead {
            i.state = .shaping
            i.failure = nil; i.rawFailureOutput = nil
            save(i)
            return startRunner(id)
        }
        // A fresh triage from the unchanged intent: the old session's context is what went
        // wrong (or is gone), and a re-read graph is the only safe base after an interrupted
        // release. The earlier Q&A goes with it — the agent will ask again if it still matters.
        i.recommended = nil; i.recommendationReason = nil; i.triage = nil; i.exchanges = []
        i.changeSet = nil; i.failure = nil; i.rawFailureOutput = nil
        i.ratingOverrides = [:]; i.reviewPatch = nil; i.reviewDrops = [:]; i.confirmedDrift = []
        save(i)
        // After the save, which drops a triage start for any state but `.triaging`; the turn's
        // own `.triaging` save keeps it. The failed turn's activity goes with it — it is not
        // this turn's, and the card would otherwise draw it as a finished seat.
        pending[id] = PendingStart(kind: .triage, since: now())
        triageActivities[id] = nil
        triageActivityDates[id] = nil
        start(id) { await $0.runTriage(id, turn: .initial) }
    }

    /// Refused (returns false) while `.releasing`: cancelling mid-write would leave beads
    /// half-written with no record of how far it got, and the release's own final save would
    /// then overwrite `.discarded` anyway. The UI disables Discard in that state.
    @discardableResult
    func discard(_ id: UUID) -> Bool {
        // A review finishing a partial release has tasks in br already: archive it, as a released one.
        guard var i = intake(id), i.state != .releasing, i.priorRelease == nil else { return false }
        tasks.removeValue(forKey: id)?.task.cancel()
        if i.state == .shaping {
            // Stop first so a live runner exits at its next command check instead of shaping
            // on for an intake nobody can see; the tick collects its daemon once it has.
            _ = try? tapeStore(id).appendCommand(.stop)
            pendingReaps.insert(id)
            _ = stopThreads(id)
        }
        i.state = .discarded
        save(i)
        // A discarded plan is never shown again, so its remembered mode would only grow the key.
        inspectorModeStore.forget(id)
        taskViewModes[id] = nil
        reviseDiffs[id] = nil
        paneTabs[id] = nil
        flapPolicies[id] = nil
        flapSeeded.remove(id)
        return true
    }

    /// Takes a release that stopped partway back to review, so the ops br refused can be edited and
    /// the rest released, without making again the tasks it did make. Those stay in
    /// `priorRelease.idMap`: release reuses them by tempId (`BeadWriter.apply(created:)`), and
    /// review refuses to edit or drop them (`ReviewAmendments.touchedCreated`). The review's own
    /// edits, drops and confirmations are kept, so the plan comes back as it was released.
    /// False unless the intake is `partiallyReleased` with a record of what landed.
    @discardableResult
    func resumeRelease(_ id: UUID) -> Bool {
        guard var i = intake(id), i.state == .partiallyReleased, let release = i.release, i.changeSet != nil,
              tasks[id] == nil else { return false }
        // A second resume of the same plan: the record already holds the first attempt's tasks,
        // since each release starts from the one before (`runRelease`), but merge to be sure.
        var prior = release
        prior.idMap = (i.priorRelease?.idMap ?? [:]).merging(release.idMap) { _, now in now }
        i.priorRelease = prior
        i.release = nil
        i.failure = nil
        i.state = .review
        save(i)
        return true
    }

    // MARK: - Release review

    func setRating(_ id: UUID, op: Int, _ r: DeliveryRating) {
        mutate(id) { $0.ratingOverrides[op] = r }
    }
    func confirmDrift(_ id: UUID, op: Int) {
        mutate(id) { $0.confirmedDrift.insert(op) }
    }

    /// Remembers a swarm launched for this intake's tasks (Flight Control task ETAs read them).
    func noteSwarmLaunched(_ intakeID: UUID, swarm: UUID) {
        mutate(intakeID) { if !$0.swarmIDs.contains(swarm) { $0.swarmIDs.append(swarm) } }
    }

    /// Records the waves a re-estimate has fired for, so a relaunch never fires one twice. Exactly
    /// `waves`: a run that failed takes its waves back, to be tried again.
    func markReestimated(_ intakeID: UUID, waves: Set<Int>) {
        mutate(intakeID) { $0.reestimatedWaves = waves }
    }

    /// Records the wave (as a person counts it) after which a re-estimate was applied.
    func noteReestimateApplied(_ intakeID: UUID, wave label: Int) {
        mutate(intakeID) { $0.lastReestimatedWave = label }
    }

    // MARK: - Review edits

    /// The change set with the human's review edits over it, or nil without one. Every op has a
    /// stable index (`ReviewAmendments`), which `confirmedDrift`, `ratingOverrides` and the
    /// review's drift are keyed by.
    func amendments(_ id: UUID) -> ReviewAmendments? {
        guard let i = intake(id), let cs = i.changeSet else { return nil }
        return ReviewAmendments(base: cs, patch: i.reviewPatch, drops: i.reviewDrops)
    }

    /// The ops addressable by stable index, edits applied: what the review bar reads rows from.
    /// A dropped op stays in place (its index must not move); `droppedOps` says it is out.
    func reviewOps(_ id: UUID) -> [ChangeOp] {
        guard let am = amendments(id) else { return [] }
        var ops = am.base.ops + am.patch.add
        for r in am.patch.replace where ops.indices.contains(r.index) { ops[r.index] = r.op }
        return ops
    }

    /// Drops the task and every edge and follow-up naming it; returns what this newly removed.
    /// Nil outside review or for an index that names no op.
    @discardableResult
    func dropTask(_ id: UUID, op: Int) -> ReviewDrop? {
        guard let am = amendments(id), op >= 0, op < am.base.ops.count + am.patch.add.count else { return nil }
        return try? amending(id) { $0.drop(op) }?.get()
    }

    /// What dropping `op` would take with it, for the popover; changes nothing.
    func cascade(_ id: UUID, dropping op: Int) -> [Int] {
        amendments(id)?.cascade(dropping: op) ?? []
    }

    func restore(_ id: UUID, op: Int) {
        amending(id) { $0.restore(op) }
    }

    /// Nil both when the edit landed and when review is not open (nothing happens then); a caller
    /// that must tell them apart checks `intake(id)?.state == .review`. Otherwise why it was refused.
    @discardableResult
    func setField(_ id: UUID, op: Int, _ field: TaskSet.Field, _ value: String?) -> ReviewEditError? {
        guard case .failure(let error)? = amending(id, { (am: inout ReviewAmendments) throws(ReviewEditError) in
            try am.set(field, to: value, at: op)
        }) else { return nil }
        return error
    }

    func revertField(_ id: UUID, op: Int, _ field: TaskSet.Field) {
        amending(id) { $0.revert(field, at: op) }
    }

    /// `from` depends on `to` for `.blocks`. Checked against the triage graph, the one the plan
    /// was validated against. Nil both when it landed and when review is not open, as `setField`.
    @discardableResult
    func addEdge(_ id: UUID, from: BeadRef, to: BeadRef, kind: EdgeKind) -> ReviewEditError? {
        guard intake(id)?.state == .review else { return nil }
        guard let graph = triageGraph(id) else { return .notEditable }
        guard case .failure(let error)? = amending(id, { (am: inout ReviewAmendments) throws(ReviewEditError) in
            try am.addEdge(from: from, to: to, kind: kind, graph: graph)
        }) else { return nil }
        return error
    }

    func removeEdge(_ id: UUID, op: Int) {
        amending(id) { $0.removeEdge(at: op) }
    }

    /// Sets the review's edit state to a snapshot taken before or after an edit. Undo and redo
    /// (`TaskEditActions`) use it, so no edit ever has to be inverted by hand. The drift confirms
    /// and ratings go with the patch, because an edit that deletes added ops prunes them.
    ///
    /// `round` is the change set the snapshot was taken over: a snapshot from an earlier review
    /// round (the plan has been replaced since) is refused, as is any state but `.review`, so a
    /// stale undo step can never overwrite a later round. Saves; false when refused.
    @discardableResult
    func restoreReviewState(_ id: UUID, round: ChangeSet, patch: ChangeSetPatch?, drops: [Int: ReviewDrop],
                            confirmed: Set<Int>, ratings: [Int: DeliveryRating]) -> Bool {
        guard var i = intake(id), i.state == .review, i.changeSet == round else { return false }
        i.reviewPatch = patch
        i.reviewDrops = drops
        i.confirmedDrift = confirmed
        i.ratingOverrides = ratings
        save(i)
        return true
    }

    /// Applies one step's change to the review's edit state, or its inverse, leaving every other
    /// edit as it is (`ReviewDelta`). False, changing nothing, when review is over, the plan is a
    /// later round than the step's, or a later edit touched what the step changed.
    ///
    /// A step that applies cleanly can still be wrong over later edits (undoing "remove B->A" after a
    /// link A->B closes a cycle), so the result is validated against the triage graph as
    /// `ReviewAmendments.addEdge` does: a new validation error or a duplicate edge refuses it.
    @discardableResult
    func applyReviewDelta(_ id: UUID, round: ChangeSet, _ delta: ReviewDelta, undo: Bool) -> Bool {
        guard let current = intake(id), current.state == .review, current.changeSet == round else { return false }
        var i = current
        guard delta.apply(to: &i, undo: undo) else { return false }
        // An undo must not reach a task the partial release this review finishes already made.
        if let created = current.priorRelease?.idMap, let cs = current.changeSet,
           ReviewAmendments(base: cs, patch: i.reviewPatch, drops: i.reviewDrops)
               .touchedCreated(since: ReviewAmendments(base: cs, patch: current.reviewPatch, drops: current.reviewDrops),
                               created: created) != nil {
            return false
        }
        if let graph = triageGraph(id) {
            let before = Self.reviewProblems(current, graph: graph), after = Self.reviewProblems(i, graph: graph)
            guard after.duplicateEdges <= before.duplicateEdges,
                  !after.errors.contains(where: { !before.errors.contains($0) }) else { return false }
        }
        save(i)
        return true
    }

    /// What the plan's own checks say about the amended review, and how many edges it holds twice.
    private static func reviewProblems(_ i: Intake, graph: GraphSnapshot) -> (errors: [ValidationError], duplicateEdges: Int) {
        guard let cs = i.changeSet else { return ([], 0) }
        let amended = ReviewAmendments(base: cs, patch: i.reviewPatch, drops: i.reviewDrops).amended
        let ops = amended.ops
        // The plan's own ops keep their estimates (`accepted`); a person's are checked as they edit.
        let errors: [ValidationError] = if case .failure(let f) = ChangeSetValidator.validate(amended, against: graph, accepted: cs) { f.errors } else { [] }
        var seen: [ChangeOp] = []
        var duplicates = 0
        for op in ops { if case .addEdge = op { if seen.contains(op) { duplicates += 1 } else { seen.append(op) } } }
        return (errors, duplicates)
    }

    // MARK: - Send back

    /// Sends `chosen` (node ids) back to planning with `note` (spec §7.5): the amended change set
    /// and the triage graph go to `revisions/<k>/` for the runner's review checkpoint, then
    /// `.revise` is queued and the intake goes back to shaping for that one round. The reviewer's
    /// edits — replaced ops and ops added in review — are locked by their index in the amended
    /// set; dropped ops travel by value, so the round can't add them back. The edits stay on the
    /// intake until the round comes back to review (`finishShaping`), and stay put if it fails
    /// (`sendBackFailed`). Nil once sent, else why not.
    func sendBack(_ id: UUID, note: String, chosen: [String]) -> String? {
        guard var i = intake(id), i.state == .review, let am = amendments(id) else { return "Only a plan in review can be sent back." }
        guard i.chosenPreset != .bead, i.roundConfig != nil else { return "A single task has no planning rounds to send it back to." }
        // Planning could rewrite or remove a task the stopped release already made.
        guard i.priorRelease == nil else {
            return "Part of this plan is already released, so it can't go back to planning. Edit the tasks here and release the rest."
        }
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !note.isEmpty else { return "Write a note saying what to change." }
        guard !chosen.isEmpty else { return "Select the tasks to send back." }
        let tasks = TaskSet.review(amendments: am, graph: triageGraph(id))
        for c in chosen {
            guard let node = tasks.node(c) else {
                let name = triageGraph(id)?.beads[c]?.title ?? (c.hasPrefix("new:") ? String(c.dropFirst(4)) : c)
                return "“\(name)” is no longer in this plan."
            }
            if node.isDropped { return "“\(node.title)” was dropped in review. Restore it first." }
        }
        // With any send-back still queued folded in, so an unacked `.revise(k)` is never renumbered.
        // From the raw tape: `storedTape` may be the overlaid copy, which has them folded already.
        let tape = withPendingCommands(id, latestTapes[id] ?? tapeStore(id).loadTape())
        let position = Dictionary(uniqueKeysWithValues: am.stableIndices.enumerated().map { ($1, $0) })
        let added = am.base.ops.count ..< am.base.ops.count + am.patch.add.count
        let revision = Revision(number: TapePlanner.nextRevisionNumber(tape), note: note, chosen: chosen,
                                locked: Set(am.lockedIndices.union(added).compactMap { position[$0] }),
                                droppedSignatures: am.dropped.ops.sorted { $0.key < $1.key }.map(\.value))
        if let refusal = TapePlanner.reviseRefusal(revision, on: tape) { return refusal }
        // The runner must reach this send-back's review checkpoint next. A tape whose head the
        // planner no longer finds (the rounds changed after it ran) would skip Revise and finish
        // review again, wiping the edits.
        var folded = tape
        TapePlanner.apply(.revise(revision), to: &folded)
        guard TapePlanner.next(after: folded, config: i.roundConfig!) == PlannedRound(stage: .yourReview, round: revision.number, major: false) else {
            return "This plan's rounds changed after it ran, so it can't be sent back. Release it, or discard it and capture again."
        }
        let dir = tapeStore(id).revisionDirectory(revision.number)
        do {
            let graph = try Data(contentsOf: triageDirectory(id).appendingPathComponent("graph.json"))
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try am.amended.encoded().write(to: dir.appendingPathComponent("changeset.json"), options: .atomic)
            try graph.write(to: dir.appendingPathComponent("graph.json"), options: .atomic)
        } catch {
            return "Could not save the reviewed tasks for planning: \(error.localizedDescription)"
        }
        let command = TapeCommand.revise(revision)
        let seq: Int
        do { seq = try tapeStore(id).appendCommand(command) }
        catch { return "Could not queue the send-back for the planning runner: \(error.localizedDescription)" }
        i.state = .shaping
        i.failure = nil; i.rawFailureOutput = nil
        save(i)
        queued(id, command, seq: seq)
        return nil
    }

    /// What the Revise round behind this review changed, from its review checkpoint to its own
    /// change set (spec §7.5, the "revised" mark): the newest Revise that landed, while the review's
    /// change set is still the one it wrote — a later send-back that failed leaves it so. Nil when
    /// no Revise wrote it. Kept per review change set, which only a new review moves, so an edit's
    /// redraw reads no file. A review the runner brings back (`finishShaping`, `sendBackFailed`)
    /// drops it, since a round can leave the change set as it was.
    func reviseDiff(_ id: UUID) -> TaskSetDiff? {
        guard let i = intake(id), [.review, .releasing].contains(i.state), let base = i.changeSet else { return nil }
        if let kept = reviseDiffs[id], kept.base == base { return kept.diff }
        let diff = Self.reviseDiff(tape: storedTape(id), base: base) { [self] in checkpointFile(id, checkpoint: $0, $1) }
        reviseDiffs[id] = (base, diff)
        return diff
    }

    private static func reviseDiff(tape: Tape, base: ChangeSet, load: (Int, String) -> Data?) -> TaskSetDiff? {
        guard let revise = tape.checkpoints.last(where: { $0.stage == .revise }),
              load(revise.id, "changeset.json").flatMap({ try? ChangeSet.decode($0) }) == base,
              let review = tape.checkpoints.last(where: { $0.stage == .yourReview && $0.round == revise.round }),
              case .success(let before)? = TaskSet.load(checkpoint: review.id, loadFile: load),
              case .success(let after)? = TaskSet.load(checkpoint: revise.id, loadFile: load) else { return nil }
        return TaskSetDiff(from: before, to: after)
    }

    /// The review's tasks with the Revise round's tones: `.revised` on what it changed, `.added` on
    /// what it added. Tasks it removed are left out: Task Changes shows them, and a ghost here would
    /// carry an op index from the set before the round into an editable view.
    static func markingRevised(_ set: TaskSet, by diff: TaskSetDiff) -> TaskSet {
        var out = diff.overlay(set, changedTone: .revised)
        out.nodes.removeAll { $0.tone == .removed }
        return out
    }

    /// Applies `change` to the intake's amendments and saves, in review only. Deleting added
    /// edges shifts the stable indices after them, so the state keyed by those goes too.
    @discardableResult
    func amending<T>(_ id: UUID, _ change: (inout ReviewAmendments) throws(ReviewEditError) -> T) -> Result<T, ReviewEditError>? {
        guard var i = intake(id), i.state == .review, var am = amendments(id) else { return nil }
        let added = am.patch.add.count
        let before = am
        let out: T
        do throws(ReviewEditError) { out = try change(&am) } catch { return .failure(error) }
        if let created = i.priorRelease?.idMap, let refused = am.touchedCreated(since: before, created: created) {
            return .failure(refused)
        }
        i.reviewPatch = am.patch == ChangeSetPatch() ? nil : am.patch
        i.reviewDrops = am.drops
        if am.patch.add.count < added {
            let base = am.base.ops.count
            i.confirmedDrift = i.confirmedDrift.filter { $0 < base }
            i.ratingOverrides = i.ratingOverrides.filter { $0.key < base }
        }
        save(i)
        return .success(out)
    }

    func reviewModel(_ id: UUID) async -> ReleaseReview? {
        guard let i = intake(id), let am = amendments(id),
              let triaged = triageGraph(id) else { return nil }
        let cs = am.amended, stable = am.stableIndices
        guard case .success(let v) = validate(cs, against: triaged, visuals: await knownVisuals(id), archKeys: await knownArchKeys(id)),
              let current = try? await graphReader.read(project: i.projectPath)
        else { return nil }
        let drift = DriftClassifier.classify(v, current: current)
        // Re-fetch: a rating/drop/confirm may have landed while the graph was being read.
        let latest = intake(id) ?? i
        var review = Self.review(latest, drift: Self.keyed(drift, stable: stable))
        for (n, d) in drift.enumerated() {
            guard case .drifted = d, let target = cs.ops[n].existingTarget,
                  let live = current.beads[target]?.precondition else { continue }
            review.livePre[stable[n]] = live
        }
        // The triage-time graph first, the live one over it: a task retitled since triage reads
        // as it is now, and one deleted since still has a name on its (impossible) row.
        review.titles = triaged.beads.mapValues(\.title).merging(current.beads.mapValues(\.title)) { _, now in now }
        review.visualWarnings = v.warnings
        switch await releasePreview(latest) {
        case .success(let preview)?: review.export = preview
        case .failure(let refusal)?:
            review.exportRefusal = refusal.message
            review.unmadePlaceholders = refusal.unmade
        case nil: break
        }
        return review
    }

    /// Why release must not start, when the task tracker would refuse a field of what it writes
    /// (`BeadFieldRules`), naming every task; nil when br will take it all.
    static func trackerRefusal(_ cs: ChangeSet) -> String? {
        let problems = BeadFieldRules.problems(in: cs)
        guard !problems.isEmpty else { return nil }
        return "Nothing was released: the task tracker would refuse "
            + problems.map(\.message).joined(separator: "; ") + ". Edit these tasks, then release again."
    }

    /// `DriftClassifier`'s drift, parallel to the amended ops, keyed by stable index.
    static func keyed(_ drift: [OpDrift], stable: [Int]) -> [Int: OpDrift] {
        Dictionary(uniqueKeysWithValues: zip(stable, drift).map { ($0, $1) })
    }

    static func review(_ i: Intake, drift: [Int: OpDrift]) -> ReleaseReview {
        var drifted = 0, impossible = 0, unresolved = 0
        for (n, d) in drift {
            switch d {
            case .holds: break
            case .impossible: impossible += 1
            case .drifted:
                drifted += 1
                if !i.confirmedDrift.contains(n) && !i.droppedOps.contains(n) { unresolved += 1 }
            }
        }
        var parts = ["\(drift.count) op\(drift.count == 1 ? "" : "s")"]
        if drifted > 0 { parts.append("\(drifted) drifted") }
        if impossible > 0 { parts.append("\(impossible) impossible (dropped)") }
        if !i.droppedOps.isEmpty { parts.append("\(i.droppedOps.count) dropped") }
        if unresolved > 0 { parts.append("\(unresolved) to confirm or drop") }
        return ReleaseReview(intake: i, drift: drift, summary: parts.joined(separator: " · "), canRelease: unresolved == 0)
    }

    // MARK: - Release

    func release(_ id: UUID) async {
        // `.releasing` is set here, before the first await, so a second click (or a discard)
        // arriving while the graph is re-read already sees a release in flight.
        guard var i = intake(id), i.state == .review, i.changeSet != nil, tasks[id] == nil else { return }
        i.state = .releasing
        i.failure = nil
        save(i)
        start(id) { await $0.runRelease(id) }
        await tasks[id]?.task.value
    }

    private func runRelease(_ id: UUID) async {
        guard let i = intake(id), let am = amendments(id) else { return }
        let cs = am.amended, stable = am.stableIndices
        let current: GraphSnapshot
        do { current = try await graphReader.read(project: i.projectPath) }
        catch { return fail(id, backTo: .review, "Could not read the task graph before release: \(error)") }
        let known = await knownVisuals(id)
        let knownArch = await knownArchKeys(id)
        guard let triaged = triageGraph(id) else {
            return fail(id, backTo: .review, "The triage-time graph for this change set is missing or no longer validates; retry triage.")
        }
        let v: ValidatedChangeSet
        switch validate(cs, against: triaged, visuals: known, archKeys: knownArch) {
        case .success(let good): v = good
        case .failure(let errs):
            return fail(id, backTo: .review, "The change set no longer validates: "
                        + errs.errors.map(\.userMessage).joined(separator: "; "))
        }
        let drift = DriftClassifier.classify(v, current: current)
        guard Self.review(i, drift: Self.keyed(drift, stable: stable)).canRelease else {
            return fail(id, backTo: .review, "Drift changed since review; confirm or drop the drifted ops again.")
        }

        // Confirming drift accepts the bead as it is NOW, so the op's `pre` is refreshed to
        // the live state — otherwise BeadWriter's own recheck would refuse the very write the
        // human just confirmed. An edit that became in-progress gains the delivery rating
        // triage never had to give it.
        var ops = cs.ops
        for (n, d) in drift.enumerated() where i.confirmedDrift.contains(stable[n]) {
            guard case .drifted(let reason, let suggested) = d, let target = ops[n].existingTarget,
                  let live = current.beads[target]?.precondition else { continue }
            ops[n] = Self.refreshing(ops[n], to: live, rating: i.ratingOverrides[stable[n]] ?? suggested, reason: reason)
        }

        // Re-validate against the CURRENT graph, over only the ops that will be written.
        // `unknownBead` means a target vanished after review: drop that op like any other
        // impossible one rather than failing the whole release.
        // The amended set already lacks what the review dropped; only the impossible are skipped.
        var skip = Set(drift.indices.filter { if case .impossible = drift[$0] { true } else { false } })
        var validated: ValidatedChangeSet?, kept: [Int] = []
        for _ in 0...ops.count {
            let (sub, map) = Self.releasable(ops, skipping: skip)
            switch validate(ChangeSet(graphObservedAt: cs.graphObservedAt, ops: sub), against: current, visuals: known, archKeys: knownArch) {
            case .success(let good):
                validated = good; kept = map
            case .failure(let errs):
                let gone = Set(errs.errors.compactMap { if case .unknownBead(let b) = $0 { b } else { nil } })
                let other = errs.errors.filter { if case .unknownBead = $0 { false } else { true } }
                guard other.isEmpty, !gone.isEmpty else {
                    return fail(id, backTo: .review, "The change set no longer validates against the live graph: "
                                + errs.errors.map(\.userMessage).joined(separator: "; "))
                }
                skip.formUnion(ops.indices.filter { n in Self.references(ops[n]).contains { gone.contains($0) } })
                continue
            }
            break
        }
        guard let validated else { return fail(id, backTo: .review, "The change set could not be reconciled with the live graph.") }
        guard !Task.isCancelled else { return }
        // Every field br would refuse, before the plan is committed or a task written: br checks a
        // task only when its own `create` runs, so one bad field stops the release partway, with
        // the tasks before it made (2026-12-22: one task of 52, then a label with a `/`).
        if let refusal = Self.trackerRefusal(validated.changeSet) { return fail(id, backTo: .review, refusal) }

        // The plan and its visuals go into the repo first (spec §12, V-R4), committed by path, so
        // every "Fidelity references" path a task cites already exists when `br create` runs. A
        // refusal (uncommitted changes in the folder, …) writes nothing, tasks included.
        var planSlug: String?
        var exportWarnings: [String] = []
        switch await releaseExport(i) {
        case nil: break
        case .failure(let refusal)?: return fail(id, backTo: .review, refusal.message)
        case .success(let export)?:
            guard !Task.isCancelled else { return }
            do {
                _ = try await RepoCommitter().commit(export, repo: URL(fileURLWithPath: i.projectPath, isDirectory: true))
            } catch {
                return fail(id, backTo: .review, Self.exportMessage(error))
            }
            planSlug = export.slug
            exportWarnings = export.warnings
        }
        // A cancel here leaves the plan committed with no tasks written. Nothing cancels a release
        // today (`discard` refuses one in flight); see FOLLOWUPS if that changes.
        guard !Task.isCancelled else { return }

        let actor = "flightdeck-intake:\(id.uuidString)"
        let steps = ApplyPlanner.plan(validated, skipping: [])
        // Routed before the first write, so a create lands with its block in one `br create`
        // instead of a create plus an update that a failure between them could split.
        let contexts = await encodeRouting()?.agentContexts(for: steps, project: i.projectPath) ?? [:]
        // Routing suspends, and the guard above ran before it: a release discarded or retried
        // while the router was working would otherwise still write its tasks.
        guard !Task.isCancelled else { return }
        // The tasks a partial release already made (`resumeRelease`): reused, never made twice.
        let created = i.priorRelease?.idMap ?? [:]
        let outcome = await BeadWriter(runner: processRunner, brPath: brPath, actor: actor, planSlug: planSlug, stampIntake: id)
            .apply(steps, project: i.projectPath, agentContexts: contexts, created: created)

        // What landed is recorded even when the release stopped partway. A failed history write
        // must not fail a release whose tasks are already written; it is a release warning instead.
        let changes = Self.estimateChanges(steps: steps, applied: outcome.applied, idMap: outcome.idMap,
                                           ops: validated.changeSet.ops, stable: kept.map { stable[$0] },
                                           reviewEdited: am.editedFields, live: current, intake: id, at: now(),
                                           basis: i.estimateBasis)
            // A reused task's creation was recorded by the release that made it.
            .filter { change in !(change.from == nil && created.values.contains(change.task) && !change.source.hasPrefix("intake:")) }
        var historyWarning: String?
        for (owner, lines) in historyOwners(changes, releasing: id, project: i.projectPath) {
            do { try EstimateHistory(intakeDirectory: directory(owner)).append(lines) }
            catch {
                Self.logger.error("check=estimate_history_failed intake=\(owner, privacy: .public) error=\(String(describing: error), privacy: .public)")
                historyWarning = historyWarning ?? "Couldn't save the tasks' estimate history: \(error)"
            }
        }

        // The plan is ordered and BeadWriter stops at the first failure, so exactly
        // `steps[..<applied]` landed. A notice says "this bead changed", so it goes only to
        // holders of edits whose `update` step is in that prefix; the holder of an edit that
        // never landed is named in the warnings instead of being told about a change that
        // didn't happen.
        let landed = Set(steps.prefix(outcome.applied).compactMap { if case .update(let id, _) = $0 { id } else { nil } })
        var ratings: [Int: DeliveryRating] = [:]
        for (sub, original) in kept.enumerated() { ratings[sub] = i.ratingOverrides[stable[original]] }
        let project = i.projectPath
        let planned = DeliveryPlanner.plan(validated.changeSet, ratings: ratings,
                                           hasSession: { [hasSession] in hasSession(project, $0) })
        var warnings: [String] = validated.warnings + exportWarnings + [historyWarning].compactMap { $0 }
        var unnotified = Set<String>()
        for action in planned {
            guard !landed.contains(action.bead), unnotified.insert(action.bead).inserted else { continue }
            warnings.append("\(action.bead) (held by \(action.agent)) was not changed because the release stopped partway, so \(action.agent) was not notified.")
        }
        let actions = planned.filter { landed.contains($0.bead) }
        let delivery = IntakeDelivery(runner: processRunner, brPath: brPath,
                                      inject: { [inject] agent, text, token in await inject(project, agent, text, token) },
                                      notice: { [notice] agent, text in await notice(project, agent, text) },
                                      releaseLocks: { [releaseTaskLocks] task in releaseTaskLocks(project, task) })
        let reclaims = await delivery.reclaim(actions, project: project, intakeID: id)
        warnings += reclaims.warnings

        // Deliberately NOT gated on cancellation: beads are already written, and a record of
        // exactly what landed is the one thing a release must never lose. (Nothing cancels a
        // release today — `discard` refuses and every other starter is state-gated.)
        guard var done = intake(id) else { return }
        done.release = ReleaseRecord(releasedAt: now(), appliedSteps: outcome.applied, idMap: outcome.idMap,
                                     error: outcome.error, warnings: warnings, untold: IntakeDelivery.untold(actions))
        done.state = outcome.error == nil ? .released : .partiallyReleased
        // `outcome.idMap` starts from `created`, so this record holds every task either attempt made.
        done.priorRelease = nil
        save(done)
        // Released tasks need agents to claim them; the store starts or widens the swarm.
        if !outcome.idMap.isEmpty { onReleased(id) }

        // Last, and not waited for: a holder's tab can take seconds to reach, and everything the
        // release itself had to do is done.
        guard !actions.isEmpty else { return }
        deliveries[id] = Task {
            for warning in await delivery.tell(actions, after: reclaims, project: project, intakeID: id) {
                appendReleaseWarning(id, warning)
            }
            mutate(id) { $0.release?.untold = [] }
            deliveries[id] = nil
        }
    }

    /// Adds a warning to a released intake's record, for what happened after its tasks landed
    /// (the swarm that should claim them could not start).
    func appendReleaseWarning(_ id: UUID, _ warning: String) {
        mutate(id) { $0.release?.warnings.append(warning) }
    }

    /// `op` with its precondition replaced by the live one, plus a delivery rating when it is
    /// an edit to a bead that is now in progress and triage gave none. Also what the review
    /// sheet's footer counts notices from, so its "N notices" matches what release will send.
    static func refreshing(_ op: ChangeOp, to live: Precondition, rating: DeliveryRating?, reason: String) -> ChangeOp {
        switch op {
        case .editBead(let id, let set, _, let delivery):
            var d = delivery
            if d == nil, live.status == "in_progress" { d = Delivery(rating: rating ?? .scopeChange, reason: reason) }
            return .editBead(id: id, set: set, pre: live, delivery: d)
        case .reopen(let id, let r, _): return .reopen(id: id, reason: r, pre: live)
        case .followUp(let t, let of, let title, let d, _, let minutes): return .followUp(tempId: t, of: of, title: title, description: d, pre: live, estimateMinutes: minutes)
        default: return op
        }
    }

    /// The ops that will actually be written, and each one's index in the original change
    /// set. Mirrors `ApplyPlanner.plan(_:skipping:)`: skipping a create also drops the edges
    /// that point at its tempId, or validation would reject them as dangling.
    static func releasable(_ ops: [ChangeOp], skipping: Set<Int>) -> ([ChangeOp], [Int]) {
        var goneTemps = Set<String>()
        for n in skipping where n < ops.count {
            switch ops[n] {
            case .createBead(let b): goneTemps.insert(b.tempId)
            case .followUp(let t, _, _, _, _, _): goneTemps.insert(t)
            default: break
            }
        }
        var out: [ChangeOp] = [], map: [Int] = []
        for (n, op) in ops.enumerated() where !skipping.contains(n) {
            if case .addEdge(let from, let to, _) = op,
               [from, to].contains(where: { if case .new(let t) = $0 { goneTemps.contains(t) } else { false } }) { continue }
            out.append(op); map.append(n)
        }
        return (out, map)
    }

    private static func references(_ op: ChangeOp) -> [String] {
        switch op {
        case .createBead: []
        case .addEdge(let from, let to, _):
            [from, to].compactMap { if case .existing(let id) = $0 { id } else { nil } }
        case .editBead(let id, _, _, _), .reopen(let id, _, _): [id]
        case .followUp(_, let of, _, _, _, _): [of]
        }
    }

    // MARK: - Announcements

    /// What VoiceOver hears when a tape moves (spec §14): a round landed, or failed. Nil for the
    /// first read — that is the app opening onto a tape, not a change — and for everything else
    /// a tick brings (heartbeats, a round starting, pauses), which would be chatter.
    static func announcement(from old: Tape?, to new: Tape) -> String? {
        guard let old else { return nil }
        if new.status == .failed, old.status != .failed {
            guard let round = new.roundInProgress ?? old.roundInProgress else { return "A planning round failed" }
            return "\(BoardModel.name(stage: round.stage, round: round.round)) failed"
        }
        // The last round landing at review is said once, by the intake's own move to `.review`
        // ("ready for review") — two announcements in one tick cut each other off.
        if let head = new.head, head.id != old.head?.id, new.status != .reachedReview {
            return "\(BoardModel.name(stage: head.stage, round: head.round)) landed"
        }
        return nil
    }

    /// What VoiceOver hears when an intake changes state (spec §14): it needs you (questions,
    /// a plan to review) or it failed. Nothing for the states a human started themselves.
    static func announcement(from old: IntakeState?, to new: IntakeState) -> String? {
        guard let old, old != new else { return nil }
        switch new {
        case .needsAnswers: return "Triage has questions for you"
        case .review: return "The plan is ready for review"
        case .failed: return "The intake failed"
        default: return nil
        }
    }

    /// The app's announcer: a high-priority `announcementRequested` on the key window, so it
    /// interrupts nothing less urgent but is not queued behind the per-second clocks it never
    /// reads out (those are only labels, spec §14).
    static func postAnnouncement(_ text: String) {
        guard let element = NSApp?.keyWindow ?? NSApp?.mainWindow else { return }
        NSAccessibility.post(element: element, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    // MARK: - Triage

    /// What the triage agent is doing right now, or last did — `triage/activity.json` as of
    /// the last clock tick that found it changed (`pollTriageActivity`), and the finished fold
    /// the moment a turn ends. nil until a triage turn has started this session.
    func triageActivity(_ id: UUID) -> SeatActivity? { triageActivities[id] }

    /// Re-reads `triage/activity.json` for every intake mid-triage, gated on its mtime so an
    /// idle tick costs one stat per triaging intake — same rule `pollTapes` holds `tape.json`
    /// to. Only `.triaging` intakes are polled: any other intake's file is either a finished
    /// turn, already published by `turnResult`, or one from before a relaunch.
    private func pollTriageActivity() {
        let live = Set(intakes.lazy.filter { $0.state != .discarded }.map(\.id))
        for gone in Set(triageActivities.keys).union(triageActivityDates.keys).subtracting(live) {
            triageActivities[gone] = nil
            triageActivityDates[gone] = nil
        }
        for i in intakes where i.state == .triaging {
            let file = triageDirectory(i.id).appendingPathComponent("activity.json")
            guard let modified = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date,
                  modified != triageActivityDates[i.id] else { continue }
            triageActivityDates[i.id] = modified
            guard let data = readFile(file),
                  let activity = try? IntakeJSON.decoder.decode(SeatActivity.self, from: data),
                  activity != triageActivities[i.id] else { continue }
            triageActivities[i.id] = activity
        }
    }

    enum Turn {
        case initial
        case answers(questions: [String], answers: [String])
        case encodeNow
    }

    private func runTriage(_ id: UUID, turn: Turn) async {
        guard var i = intake(id), !Task.isCancelled else { return }
        i.state = .triaging
        i.failure = nil; i.rawFailureOutput = nil
        save(i)

        let settings: TriageSettings
        if let s = triageSettings { settings = s } else {
            settings = await Task.detached { TriageSettings.detect() }.value
            triageSettings = settings
            guard !Task.isCancelled else { return }
        }

        // Every turn re-reads the graph, so the change set is validated against — and stamped
        // with — the graph as it was when the agent was working, not at capture time.
        let observedAt = now()
        let graph: GraphSnapshot
        do { graph = try await graphReader.read(project: i.projectPath) }
        catch { return fail(id, "Could not read the task graph: \(error)") }
        guard !Task.isCancelled else { return }
        let files: TriageFiles
        do { files = try await writeInputs(id, graph: graph, project: i.projectPath) }
        catch { return fail(id, "Could not write triage inputs: \(error)") }
        guard !Task.isCancelled else { return }

        let project = URL(fileURLWithPath: i.projectPath)
        let resume = i.triage?.sessionID
        let prompt: String
        switch turn {
        case .initial:
            prompt = initialPrompt(i, files: files, observedAt: observedAt)
        case .answers(let q, let a):
            prompt = Triage.answersPrompt(questions: q, answers: a)
        case .encodeNow:
            let encode = Triage.encodeNowPrompt(observedAt: observedAt)
            prompt = resume == nil ? initialPrompt(i, files: files, observedAt: observedAt) + "\n\n" + encode : encode
        }
        // A resume is pinned to the session's recorded harness/model/effort, never to the
        // current defaults — a turn must not silently switch models mid-conversation.
        let session = i.triage.map { TriageSettings(agent: $0.agent, model: $0.model, effort: $0.effort) } ?? settings

        var reply = await turnResult(id, prompt: prompt, resume: resume, settings: session, files: files, project: project)
        guard !Task.isCancelled else { return }
        guard case .success(var result) = reply else {
            if case .failure(let f) = reply { fail(id, f.message, raw: f.raw) }
            return
        }
        i = intake(id) ?? i
        i.triage = HeadlessSession(agent: session.agent, sessionID: result.sessionID, model: session.model, effort: session.effort)

        if case .recommendation(let preset, let reason, var cs?) = result.triage {
            cs.graphObservedAt = observedAt  // FD owns this timestamp — see `Triage.initialPrompt`.
            // No plan exists at triage, so no visual can be cited: `Set()`, not nil.
            if case .failure(let errs) = ChangeSetValidator.validate(cs, against: graph, knownVisuals: [], knownArchKeys: []) {
                // One automatic retry in the same session, errors listed (spec §11).
                guard !Task.isCancelled else { return }
                save(i)
                reply = await turnResult(id, prompt: Triage.correctionPrompt(errors: errs.errors, observedAt: observedAt),
                                         resume: result.sessionID, settings: session, files: files, project: project)
                guard !Task.isCancelled else { return }
                switch reply {
                case .failure(let f): return fail(id, f.message, raw: f.raw)
                case .success(let second):
                    result = second
                    guard case .recommendation(let p2, let r2, var cs2?) = second.triage else {
                        return fail(id, "The corrected reply carried no change set.", raw: second.raw)
                    }
                    cs2.graphObservedAt = observedAt
                    if case .failure(let errs2) = ChangeSetValidator.validate(cs2, against: graph, knownVisuals: [], knownArchKeys: []) {
                        return fail(id, "The change set failed validation twice: "
                                    + errs2.errors.map(\.userMessage).joined(separator: "; "), raw: second.raw)
                    }
                    result.triage = .recommendation(preset: p2, reason: r2, changeSet: cs2)
                }
            } else {
                result.triage = .recommendation(preset: preset, reason: reason, changeSet: cs)
            }
        }

        switch result.triage {
        case .questions(let asked):
            i.exchanges.append(TriageExchange(questions: asked.map(\.text), answers: nil, structured: asked))
            i.state = .needsAnswers
        case .recommendation(let preset, let reason, let cs):
            if case .encodeNow = turn, cs == nil {
                return fail(id, "Asked to encode at \(UIText.presetName(.bead)) fidelity, but the reply carried no change set.", raw: result.raw)
            }
            if case .encodeNow = turn {} else {
                i.recommended = preset
                i.recommendationReason = reason
            }
            if let cs { i.changeSet = cs; i.reviewPatch = nil; i.reviewDrops = [:] }
            // Bead with its change set already in hand has nothing left to choose.
            i.state = (preset == .bead && cs != nil) ? .review : .awaitingChoice
        }
        guard !Task.isCancelled else { return }
        save(i)
    }

    private struct TurnReply {
        var sessionID: String
        var triage: TriageResult
        var raw: String
    }
    private struct TurnFailure: Error {
        var message: String
        var raw: String?
    }

    /// One harness invocation, parsed and decoded — every way it can go wrong folded into a
    /// message plus the raw output, which is what `.failed` shows (spec §11).
    private func turnResult(_ id: UUID, prompt: String, resume: String?, settings: TriageSettings,
                            files: TriageFiles, project: URL) async -> Result<TurnReply, TurnFailure> {
        // Triage bills the project's account for its agent, as every round seat does (unify
        // brief R9) — resolved per turn, and a pool's lease held only while the turn runs.
        var billing: RunnerAccounts.Entry?
        if let accountResolver {
            switch accountResolver.acquire(settings.agent, project: project.path) {
            case .failure(let error): return .failure(TurnFailure(message: "Could not run triage: \(error.message)", raw: nil))
            case .success(let resolved):
                billing = resolved.entry
                // Every member of the assigned pool is over its hard limit: triage still runs,
                // inside the pool, and the user is told, as a tab would tell them.
                if let notice = resolved.notice { onAccountNotice?(id, project.path, notice) }
            }
        }
        defer { if let lease = billing?.lease { accountResolver?.release(lease.lease) } }
        // What the request names outside the project, when the human allowed it (`capture`).
        let namedPaths = intake(id)?.namedPaths ?? []
        let named = NamedPaths.split(namedPaths)
        let request = HeadlessRequest(
            agent: settings.agent, model: settings.model, effort: settings.effort, cwd: project,
            readableDirs: [files.directory] + named.folders, prompt: prompt + NamedPaths.promptSection(namedPaths),
            schemaFile: files.schema, schemaJSON: Triage.schemaJSON, resumeSessionID: resume, account: billing?.ref,
            readableFiles: named.files, namedFolders: named.folders)
        // The same fold and cadence as a round's seats (`RoundExecutor.attempt`), written beside
        // triage's other files; the clock tick reads it back (`pollTriageActivity`), and the
        // finished fold is published directly below so the last state never waits on a tick.
        let activity = ActivityPublisher(agent: settings.agent, project: project, accountID: billing?.accountID,
                                         destination: files.directory.appendingPathComponent("activity.json"),
                                         now: { Date() })
        activity.start()
        let out: (stdout: Data, stderr: String, exitCode: Int32)
        do {
            out = try await headless.run(HeadlessCommand.build(request), cwd: project, account: request.account,
                                         confinement: AgentSandboxPolicy(request), onStdout: { activity.feed($0) })
        } catch {
            activity.finish(exitCode: nil, error: Task.isCancelled ? nil : "Could not run \(settings.agent.displayName)")
            triageActivities[id] = activity.activity
            return .failure(TurnFailure(message: "Could not run \(settings.agent.displayName): \(error)", raw: nil))
        }
        activity.finish(exitCode: out.exitCode, stderr: out.stderr)
        triageActivities[id] = activity.activity
        let stdout = String(decoding: out.stdout, as: UTF8.self)
        let raw = stdout.isEmpty ? out.stderr : stdout
        guard out.exitCode == 0 else {
            let why = out.stderr.firstLine.isEmpty ? stdout.firstLine : out.stderr.firstLine
            return .failure(TurnFailure(message: "\(settings.agent.displayName) exited \(out.exitCode): \(why)", raw: raw))
        }
        do {
            let (session, structured) = try HeadlessOutput.parse(settings.agent, stdout: out.stdout)
            return .success(TurnReply(sessionID: session, triage: try Triage.decode(structured), raw: raw))
        } catch {
            return .failure(TurnFailure(message: "Triage did not return the expected JSON: \(error)", raw: raw))
        }
    }

    private struct TriageFiles {
        var directory: URL, graph: URL, bv: URL, schema: URL
    }

    private func triageDirectory(_ id: UUID) -> URL {
        store.directory(for: id).appendingPathComponent("triage", isDirectory: true)
    }

    private func writeInputs(_ id: UUID, graph: GraphSnapshot, project: String) async throws -> TriageFiles {
        let dir = triageDirectory(id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let files = TriageFiles(directory: dir, graph: dir.appendingPathComponent("graph.json"),
                                bv: dir.appendingPathComponent("bv.json"), schema: dir.appendingPathComponent("schema.json"))
        try IntakeJSON.encoder.encode(graph).write(to: files.graph, options: .atomic)
        // bv is advisory context: a project without it (or a bv that errors) still triages.
        let bv = try? await processRunner.run(bvPath, ["--robot-triage"], cwd: project)
        let bvText = (bv?.exitCode == 0 && !(bv?.stdout.isEmpty ?? true)) ? bv!.stdout : "{}"
        try Data(bvText.utf8).write(to: files.bv, options: .atomic)
        try Data(Triage.schemaJSON.utf8).write(to: files.schema, options: .atomic)
        return files
    }

    /// The graph the current change set was validated against at triage — the baseline
    /// drift is measured from, since `pre` was copied out of it, and what the review's task
    /// views title existing tasks from.
    func triageGraph(_ id: UUID) -> GraphSnapshot? {
        (try? Data(contentsOf: triageDirectory(id).appendingPathComponent("graph.json")))
            .flatMap { try? IntakeJSON.decoder.decode(GraphSnapshot.self, from: $0) }
    }

    private func initialPrompt(_ i: Intake, files: TriageFiles, observedAt: Date) -> String {
        func existing(_ name: String) -> String? {
            let path = (i.projectPath as NSString).appendingPathComponent(name)
            return FileManager.default.fileExists(atPath: path) ? path : nil
        }
        return Triage.initialPrompt(
            intent: i.intent, graphFile: files.graph.path, triageFile: files.bv.path,
            agentsFile: existing("AGENTS.md"), readmeFile: existing("README.md"), observedAt: observedAt,
            kinds: KindRegistryStore.promptKinds(project: URL(fileURLWithPath: i.projectPath, isDirectory: true)))
    }

    // MARK: - Plumbing

    func tapeStore(_ id: UUID) -> TapeStore { TapeStore(intakeDirectory: store.directory(for: id)) }

    /// `<intake>/threads/`, ThreadRunner's alone to write (R5, R8); the app reads it and appends
    /// only to its `commands.jsonl` (`ThreadCommandStore`).
    func threadsDirectory(_ id: UUID) -> URL { ThreadCommandStore(intakeDirectory: store.directory(for: id)).threadsDirectory }

    /// Keeps `ids`' live status for a released intake's Tasks view. The caller starts it and
    /// stops it when that view leaves the screen.
    func releasedTaskWatcher(project: String, ids: Set<String>) -> ReleasedTaskWatcher {
        let reader = graphReader
        return ReleasedTaskWatcher(project: URL(fileURLWithPath: project, isDirectory: true), ids: ids,
                                   clock: watchClock, read: { try await reader.read(project: project) })
    }

    private var graphReader: IntakeGraphReader { IntakeGraphReader(runner: processRunner, brPath: brPath) }

    func intake(_ id: UUID) -> Intake? { intakes.first { $0.id == id } }

    /// Puts an intake in a state only a live run reaches: launch recovery turns a stored
    /// `.releasing` into `.interrupted`, so a test cannot load one.
    func setStateForTesting(_ id: UUID, _ state: IntakeState) { mutate(id) { $0.state = state } }

    /// Stands in for a new round coming back to review: the plan is replaced and the edits over the old one are gone.
    func replaceReviewRoundForTesting(_ id: UUID, _ changeSet: ChangeSet) {
        mutate(id) { $0.changeSet = changeSet; $0.reviewPatch = nil }
    }

    // MARK: - Title

    /// What writes `Intake.title`: one short headless turn per intake, on the agent triage uses.
    /// Only the app sets it, so a test's scripted runner is never spent on a title. Setting it
    /// titles every intake from before titles, once.
    var titleHeadless: HeadlessRunner? {
        didSet { if titleHeadless != nil { for i in intakes where i.title == nil && i.state != .discarded { requestTitle(i.id) } } }
    }
    private var titling: Set<UUID> = []

    static let titleSchemaJSON = #"{"type":"object","additionalProperties":false,"required":["title"],"properties":{"title":{"type":"string"}}}"#

    static func titlePrompt(_ intent: String) -> String {
        """
        Write a title for this software request, 3 to 7 words, the way a project list names it: \
        say what is being built or changed, not that someone wants it. Title case, no trailing \
        period, no quotes. Do not read files or run commands. Reply with JSON {"title": "..."}.

        Request:
        \(intent)
        """
    }

    /// What the model sent, as the header shows it; nil for nothing usable.
    static func cleanTitle(_ raw: String) -> String? {
        let t = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'“”‘’.")))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !t.isEmpty else { return nil }
        return t.count > IntakeTitle.limit ? String(t.prefix(IntakeTitle.limit - 1)) + "…" : t
    }

    /// A cheap model where the agent has one: a title is a few words.
    static func titleSettings(_ s: TriageSettings) -> TriageSettings {
        switch s.agent {
        case .claude: TriageSettings(agent: .claude, model: "haiku", effort: "")
        case .codex: TriageSettings(agent: .codex, model: s.model, effort: "low")
        default: s
        }
    }

    func requestTitle(_ id: UUID) {
        guard let headless = titleHeadless, !titling.contains(id), let i = intake(id), i.title == nil else { return }
        titling.insert(id)
        Task { [weak self] in
            let title = await self?.generateTitle(i, headless: headless)
            guard let self else { return }
            self.titling.remove(id)
            // Re-read: the intake moved on while the model wrote, and only the title is ours.
            guard let title, var current = self.intake(id), current.title == nil else { return }
            current.title = title
            self.save(current)
        }
    }

    private func generateTitle(_ i: Intake, headless: HeadlessRunner) async -> String? {
        let detected: TriageSettings
        if let s = triageSettings { detected = s } else { detected = await Task.detached { TriageSettings.detect() }.value }
        let settings = Self.titleSettings(detected)
        let project = URL(fileURLWithPath: i.projectPath, isDirectory: true)
        // Billed like triage: the project's account for that agent, never a silent fallback.
        var billing: RunnerAccounts.Entry?
        if let accountResolver {
            guard case .success(let resolved) = accountResolver.acquire(settings.agent, project: project.path) else { return nil }
            billing = resolved.entry
        }
        defer { if let lease = billing?.lease { accountResolver?.release(lease.lease) } }
        let dir = store.directory(for: i.id)
        let schema = dir.appendingPathComponent("title-schema.json")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(Self.titleSchemaJSON.utf8).write(to: schema, options: .atomic)
        } catch { return nil }
        let request = HeadlessRequest(agent: settings.agent, model: settings.model, effort: settings.effort, cwd: project,
                                      readableDirs: [], prompt: Self.titlePrompt(i.intent), schemaFile: schema,
                                      schemaJSON: Self.titleSchemaJSON, resumeSessionID: nil, account: billing?.ref)
        guard let command = try? HeadlessCommand.build(request),
              let out = try? await headless.run(command, cwd: project, account: request.account,
                                                confinement: AgentSandboxPolicy(request), onStdout: nil),
              out.exitCode == 0,
              let parsed = try? HeadlessOutput.parse(settings.agent, stdout: out.stdout),
              let object = try? JSONSerialization.jsonObject(with: parsed.structured) as? [String: Any],
              let raw = object["title"] as? String else { return nil }
        return Self.cleanTitle(raw)
    }

    private func start(_ id: UUID, _ body: @escaping (IntakeService) async -> Void) {
        tasks[id]?.task.cancel()
        let token = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            await body(self)
            if self.tasks[id]?.token == token { self.tasks[id] = nil }
        }
        tasks[id] = (token, task)
    }

    private func mutate(_ id: UUID, _ change: (inout Intake) -> Void) {
        guard var i = intake(id) else { return }
        change(&i)
        save(i)
    }

    /// `backTo: .review` is for a release refused before anything was written — it has lost
    /// nothing worth re-triaging. A no-op once the task is cancelled: the canceller (discard,
    /// retry) has already set the state, and a failure here would overwrite it.
    private func fail(_ id: UUID, backTo state: IntakeState = .failed, _ message: String, raw: String? = nil) {
        guard !Task.isCancelled, var i = intake(id) else { return }
        i.state = state
        i.failure = message
        i.rawFailureOutput = raw
        save(i)
    }

    /// Disk first, then publish: a published state that never reached disk would be lost on
    /// the next launch without anyone having seen it fail.
    ///
    /// Also where a pending start ends when its work never began: a triage turn that failed
    /// before writing any activity, a runner that refused to start, a discard. Only `.triaging`
    /// keeps a triage start (`answer` saves before it sets one), only `.shaping` a round's.
    private func save(_ intake: Intake) {
        try? store.save(intake)
        if intake.state != .shaping {
            roundConfigDrafts[intake.id] = nil
            roundConfigRefusals[intake.id] = nil
        }
        if let n = intakes.firstIndex(where: { $0.id == intake.id }) {
            if let words = Self.announcement(from: intakes[n].state, to: intake.state) { announce(words) }
            intakes[n] = intake
        } else {
            intakes.insert(intake, at: 0)
        }
        if let start = pending[intake.id] {
            let keeps = switch start.kind {
            case .triage: intake.state == .triaging
            case .round: intake.state == .shaping
            }
            if !keeps { pending[intake.id] = nil }
        }
    }
}
