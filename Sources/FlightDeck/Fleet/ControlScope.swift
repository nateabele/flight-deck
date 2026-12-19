import FleetKit
import Foundation

/// How much of the fleet a `flightdeck` CLI caller may reach, from a persisted preference.
///
/// `full` is the default — a plain `defaults` domain with nothing set, or a value this build
/// no longer recognises, both resolve to it — because that is the decision the user made:
/// full reach by default, with scoping as an option. Not because the socket is gated
/// elsewhere: it is ON by default (`ControlEnvironment.isEnabled`), so every tab can reach it
/// with no opt-in at all. The scope is a guardrail against an agent wandering into another
/// tab, not a sandbox: a caller that presents no token is a human shell and unscoped (see
/// `ControlScope.permits`), so it narrows well-behaved callers only. Scoping down is something the user chooses, not something a stale or mistyped
/// preference should silently impose.
enum ControlScopeLevel: String, CaseIterable, Identifiable {
    /// No restriction: any caller reaches any command or request.
    case full
    /// A session-scoped caller reaches only the tab its token names; a human shell is still
    /// unscoped (see `ControlScope.permits`).
    case ownSession
    /// A session-scoped caller reaches no writes at all, only requests.
    case readOnly

    var id: String { rawValue }
}

/// How far a tab's agent may reach into Flight Control (intakes, tasks, swarms), on top of
/// `ControlScopeLevel`. A second preference because the levels are all-or-nothing for Flight
/// Control: no session owns an intake, so `.ownSession` refuses all of it, and `.full` allows
/// all of it. Applies to a session caller only; a human shell is never scoped.
enum FlightControlScopeLevel: String, CaseIterable, Identifiable {
    /// Flight Control commands follow `ControlScopeLevel` like any other write. The default.
    case followsLevel
    /// A tab's agent manages Flight Control for the project its tab belongs to, and no other,
    /// unless `ControlScopeLevel` is read-only.
    case ownProject
    /// A tab's agent reads Flight Control but changes none of it. The only request this refuses is a
    /// landing's `retry`: the others read, and the Integrator's answers are its job.
    case readOnly

    var id: String { rawValue }
}

/// What a Flight Control command names, before it is known which project that is.
enum FlightControlTarget: Equatable {
    case intake(UUID)
    case project(UUID)
    /// A swarm hand-off, named by the session it moves.
    case session(UUID)
}

/// Looks up the project a session or an intake belongs to, for `FlightControlScopeLevel.ownProject`.
/// Closures so the policy stays pure and a test can supply a table; the app backs them with the store.
struct FlightControlOwners {
    var projectOfSession: (UUID) -> UUID?
    var projectOfIntake: (UUID) -> UUID?

    static let none = FlightControlOwners(projectOfSession: { _ in nil }, projectOfIntake: { _ in nil })

    func project(of target: FlightControlTarget) -> UUID? {
        switch target {
        case .intake(let id): return projectOfIntake(id)
        case .project(let id): return id
        case .session(let id): return projectOfSession(id)
        }
    }
}

/// Who is asking: a human typing at a real terminal, a launched tab presenting a valid token
/// for itself, or a token that named no session this secret recognises.
enum ControlCaller: Equatable {
    /// No token was presented. A shell the user opened directly, not a tab Flight Deck
    /// launched — see `ControlScope.permits` for why this is never scoped.
    case human
    /// A tab launched under Flight Deck, proven by `ControlEnvironment.session(forToken:)`
    /// to be exactly this session and no other.
    case session(UUID)
    /// A token was presented but didn't resolve — malformed, forged, or minted under a
    /// different secret. Treated the same as a caller with no standing at all: scoped levels
    /// fail closed rather than falling back to `.human`'s trust.
    case invalid
    /// A detached planning runner (`IntakeRunner` or `ThreadRunner`) of one intake, proven by a stateless token the app derives for that intake and nothing else
    /// (`ControlEnvironment.intakeRunnerToken`). It has no tab: it reaches only the canvases its intake owns, and it survives an app restart.
    case intakeRunner(UUID)
}

/// A pure policy for whether a `flightdeck` CLI caller may issue a given fleet command or
/// request, at a chosen `ControlScopeLevel`.
///
/// **This is a guardrail, not a sandbox.** It stops a launched tab's own script from
/// accidentally reaching past itself — closing a sibling session, renaming another project's
/// tab — the same way `ControlEnvironment`'s HMAC stops a tab from typo'ing its way into a
/// different session's identity. Neither defends against a hostile process on the same
/// account: anything that can read this user's environment or `UserDefaults` can already see
/// the secret and mint any token it likes. The scope exists so a well-behaved automation
/// cannot overreach by mistake, not to withstand an adversary who already has a shell here.
///
/// **A human shell is never scoped, at any level.** `ControlCaller.human` means no token was
/// presented at all — the caller is not a tab Flight Deck launched, it's the maintainer at a terminal
/// who ran `flightdeck` directly. Scoping exists to bound what an *automated* tab can reach on
/// its own; it was never meant to lock the person sitting at the Mac out of their own fleet.
enum ControlScope {
    static let defaultsKey = "FlightDeckAgentControlScope"

    /// The persisted scope level, defaulting to `.full` — see the type's doc comment for why
    /// both "never set" and "no longer recognised" land there rather than on the strictest
    /// option.
    static func level(_ defaults: UserDefaults = .standard) -> ControlScopeLevel {
        guard let raw = defaults.string(forKey: defaultsKey),
              let level = ControlScopeLevel(rawValue: raw)
        else { return .full }
        return level
    }

    static let flightControlDefaultsKey = "FlightDeckAgentFlightControlScope"

    /// Defaults to `.followsLevel` for the same reason `level` defaults to `.full`: narrowing is
    /// the user's choice, never what an unset or unrecognised value imposes.
    static func flightControlLevel(_ defaults: UserDefaults = .standard) -> FlightControlScopeLevel {
        guard let raw = defaults.string(forKey: flightControlDefaultsKey),
              let level = FlightControlScopeLevel(rawValue: raw)
        else { return .followsLevel }
        return level
    }

    /// What `command` acts on, or nil when it is not a Flight Control command. Exhaustive with no
    /// `default`, like `permits`: a new intake or swarm command cannot compile until it says
    /// which intake, project or session it names.
    static func flightControlTarget(of command: FleetCommand) -> FlightControlTarget? {
        switch command {
        case .intakeTape(let id, _, _, _), .intakeDefaultPlay(let id, _, _), .intakeRetry(let id, _),
             .intakeNote(let id, _, _, _, _, _, _, _), .intakeRemoveNote(let id, _, _), .intakeSetNoteKind(let id, _, _, _),
             .intakeChoose(let id, _, _), .intakeAnswer(let id, _, _, _, _), .intakeStart(let id, _, _, _, _),
             .intakeRounds(let id, _, _, _), .intakeThreadSend(let id, _, _, _, _), .intakeThreadAnswer(let id, _, _, _, _),
             .intakeThreadResolve(let id, _, _), .intakeThreadStop(let id, _, _), .intakeDiffDecide(let id, _, _, _, _), .intakeReviewOp(let id, _, _, _),
             .intakeReviewEdit(let id, _, _, _, _, _), .intakeDiscard(let id, _), .intakeArchive(let id, _, _), .intakeUnarchive(let id, _),
             .intakeRelease(let id, _), .intakeSendBack(let id, _, _, _), .intakeBlockerReply(let id, _, _, _, _, _):
            return .intake(id)
        case .intakeCreate(_, _, let project, _, _), .swarmPause(let project, _), .swarmResume(let project, _),
             .swarmStart(let project, _, _, _, _), .swarmStop(let project, _), .setFlightControl(let project, _):
            // A new intake has no project yet; the one it is created in is the target.
            return .project(project)
        case .handoffConfirm(let session), .handoffDecline(let session):
            return .session(session)
        case .markRead, .markUnread, .closeSession, .renameSession, .prompt, .answerPrompt, .annotatePlan, .resolvePlan,
             .abortPrompt, .interruptSession, .viewing, .reportLostMessage, .newSession, .reopenClosed, .setProjectCollapsed, .bookmark:
            return nil
        }
    }

    /// `nil` means no token was presented (`.human`); a token that fails to resolve is
    /// `.invalid` rather than `.human` — a forged or stale token should fail closed under a
    /// scoped level, not fall back to a human's unrestricted trust.
    static func caller(token: String?, secret: Data) -> ControlCaller {
        guard let token else { return .human }
        if let session = ControlEnvironment.session(forToken: token, secret: secret) {
            return .session(session)
        }
        if let intake = ControlEnvironment.intakeRunner(forToken: token, secret: secret) {
            return .intakeRunner(intake)
        }
        return .invalid
    }

    /// Exhaustive with no `default`, so a new `FleetCommand` case cannot compile until someone
    /// here decides whether it is a write reachable only by its own session, or fleet-wide.
    static func permits(
        _ command: FleetCommand, level: ControlScopeLevel, caller: ControlCaller,
        flightControl: FlightControlScopeLevel = .followsLevel, owners: FlightControlOwners = .none
    ) -> Bool {
        // An intake's runner is not a tab and not a person: no command is its to issue (not even
        // presence), at any scope level, so this comes before every shortcut below. Its own
        // intake's commands included: both runners write their files directly, so an allowance
        // would be unused reach for anything that gets the runner's environment.
        if case .intakeRunner = caller { return false }
        if case .viewing = command { return true }
        // Turning Flight Control on or off for a project changes what the project is, not a step within
        // it, so a tab's agent never does it once Flight Control is narrowed, not even for its own project.
        if flightControl != .followsLevel, caller != .human, case .setFlightControl = command { return false }
        // Before the full-scope shortcut, so a narrowed Flight Control reach binds at `.full` too.
        if flightControl != .followsLevel, caller != .human, let target = flightControlTarget(of: command) {
            guard case .session(let me) = caller else { return false }
            switch flightControl {
            case .followsLevel, .readOnly: return false
            case .ownProject:
                guard level != .readOnly, let mine = owners.projectOfSession(me) else { return false }
                return owners.project(of: target) == mine
            }
        }
        if level == .full || caller == .human { return true }
        guard case .session(let me) = caller, level == .ownSession else { return false }

        switch command {
        case .markRead(let id), .markUnread(let id), .closeSession(let id):
            return id == me
        case .renameSession(let id, _):
            return id == me
        case .prompt(let id, _, _, _):
            return id == me
        case .answerPrompt(let id, _, _, _, _, _):
            return id == me
        case .annotatePlan(let id, _, _, _, _):
            return id == me
        case .resolvePlan(let id, _, _, _, _, _):
            return id == me
        case .abortPrompt(let id, _):
            return id == me
        case .interruptSession(let id):
            return id == me
        case .viewing:
            return true
        case .intakeTape, .intakeRetry, .intakeDefaultPlay, .intakeNote, .intakeRemoveNote, .intakeSetNoteKind, .intakeChoose,
             .intakeAnswer, .intakeStart, .intakeRounds, .intakeThreadSend, .intakeThreadAnswer, .intakeThreadResolve, .intakeThreadStop, .intakeDiffDecide,
             .intakeCreate, .intakeReviewOp, .intakeReviewEdit, .intakeRelease, .intakeSendBack, .intakeBlockerReply,
             .intakeDiscard, .intakeArchive, .intakeUnarchive, .setFlightControl:
            // An intake is a project's, not the asking session's: no session id names it. Its
            // ask threads too — a thread's agent is not the tab that asked.
            return false
        case .reportLostMessage:
            // A phone's report about its own link; no tab's agent has any business filing one.
            return false
        case .swarmPause, .swarmResume, .swarmStart, .swarmStop, .handoffConfirm, .handoffDecline:
            // A swarm and its hand-offs are a project's, not the asking session's.
            return false
        case .newSession, .reopenClosed, .setProjectCollapsed, .bookmark:
            // Fleet-wide effects with no single session to scope to: opening or reopening a
            // tab, or collapsing a project's list, reach beyond whatever tab is asking.
            return false
        }
    }

    /// What an intake's runner may ask, listed arm by arm with no `default` so a new request kind cannot compile until it is decided here:
    /// only the canvas requests (the app then checks they are of the runner's own intake), reads at any scope and writes unless the user chose
    /// read-only. Everything else is `out_of_scope`.
    private static func runnerPermits(_ request: FleetRequest, level: ControlScopeLevel) -> Bool {
        switch request {
        case .canvas(let canvas): return canvas.isReadOnly || level != .readOnly
        case .peer, .timeline, .newSessionOptions, .recentlyClosed, .macEndpoints, .conversations, .search, .openConversation,
             .intakeDetail, .intakePlan, .intakeThreadGet, .intakeReview, .intakeTasks, .intakeArchived, .intakeVisualFetch, .fileRead, .bookmarkRead, .bookmarkAdd, .hostList, .hostInfo, .delegate,
             .infra, .accountList, .accountSwitch, .accountPick, .sessionMove, .swarmOptions, .swarmWhy, .lock, .landing, .bugReportOpen, .bugReportStatus, .slashCommands, .imageUpload, .guideConfirmBrief, .guideStage, .tower:
            // `.lock` and `.landing` included: a planning runner holds no locks and lands nothing.
            // `.intakeVisualFetch` included: the fetch serves the phone, and a runner (the one
            // process that writes `visuals/` and checkpoints) reads those files from disk itself.
            return false
        }
    }

    /// Exhaustive with no `default`, same reasoning as the command overload. `.openConversation`
    /// is a request that writes — it opens a tab — so it follows the fleet-wide command rule
    /// (`.full` or `.human` only), as do the infra requests that write. The delegation requests
    /// that write follow the own-session rule instead (see their arm). Every other request only
    /// reads and is always allowed.

    static func permits(
        _ request: FleetRequest, level: ControlScopeLevel, caller: ControlCaller,
        flightControl: FlightControlScopeLevel = .followsLevel
    ) -> Bool {
        // Before the full-scope and read shortcuts: a runner holds no tab's trust, so those
        // shortcuts do not apply to it.
        if case .intakeRunner = caller { return runnerPermits(request, level: level) }
        switch request {
        case .canvas(let canvas):
            if caller == .invalid { return false }
            if canvas.isReadOnly { return true }
            if level == .full || caller == .human { return true }
            // A tab's agent, or an intake's runner: each reaches only what it owns (the app checks which), and only when
            // the user has not narrowed scope to read-only.
            switch caller {
            case .session: return level == .ownSession
            case .human, .invalid, .intakeRunner: return false   // a runner never gets here: `runnerPermits` answered above
            }
        case .peer(let peer):
            if caller == .invalid { return false }
            if ["list", "receive", "whoami"].contains(peer.operation) { return true }
            // Messaging another tab is a cross-tab write, not a read disguised as a request.
            return level == .full || caller == .human
        case .timeline, .newSessionOptions, .recentlyClosed, .macEndpoints, .conversations, .search,
             .intakeDetail, .intakePlan, .intakeThreadGet, .intakeReview, .intakeTasks, .intakeArchived, .intakeVisualFetch:
            // `.intakeTasks` reads; with `fresh` it may start the intake's watcher, which costs a
            // `br` read and changes nothing. `.intakeArchived` lists the archive markers.
            return true
        case .fileRead, .bookmarkRead:
            // A read, and of nothing a local caller cannot already `cat` from its own shell.
            return true
        case .swarmOptions, .swarmWhy:
            // Reads what the launch sheet shows, or the reconciler's line for one task; the start
            // or stop either informs is a command and scoped as one.
            return true
        case .lock(let lock):
            // An allowlist: `edit`, `check`, `wait`, `list` and `why` are open to every caller, an
            // invalid one included (the service answers an unmanaged caller `unmanaged` rather
            // than refusing it, so a hook never fails a commit on a bad token). Every other op,
            // `add`, `release` and any this build does not know, may change who holds a path, so
            // it follows the own-session write rule: a human shell, or a valid session unless
            // the user chose read-only.
            guard !WireLockRequest.Op.readOps.contains(lock.op) else { return true }
            switch caller {
            case .human: return true
            case .session: return level != .readOnly
            case .invalid, .intakeRunner: return false
            }
        case .landing(let landing):
            // `status` and `log` are open to every caller, as `.lock`'s reads are. The Integrator's
            // answers pass for a session at every setting: the landing service alone knows which tab is
            // the project's Integrator, and refuses the rest. Any other op, `retry` and one this build
            // does not know, changes Flight Control, so either read-only setting refuses it to a session.
            guard !WireLandingRequest.Op.readOps.contains(landing.op) else { return true }
            switch caller {
            case .human: return true
            case .session:
                if WireLandingRequest.Op.integratorOps.contains(landing.op) { return true }
                // `.ownProject` needs the intake's project, so the landing service checks it.
                return level != .readOnly && flightControl != .readOnly
            case .invalid, .intakeRunner: return false
            }
        case .bugReportOpen(let report):
            // Puts a notice in the app, so it is a write, and the asking tab's own: allowed wherever
            // a tab may write to itself, about that tab. It sends nothing (there is no request that
            // does). `.invalid` is refused at every level, `.full` included: a caller that is no
            // tab would escape the limit on how often one tab may ask.
            switch caller {
            case .human: return true
            case .session(let me):
                return level == .full || (level == .ownSession && (report.session ?? me) == me)
            case .invalid, .intakeRunner: return false
            }
        case .bookmarkAdd(let request):
            // Adds a row naming the tab it came from, so it is scoped like a tab's write to itself.
            // Removing one is the fleet-wide `bookmark` command: it can take away another tab's.
            if level == .full || caller == .human { return true }
            guard case .session(let me) = caller, level == .ownSession else { return false }
            return (request.session ?? me) == me
        case .bugReportStatus:
            // Reads; the app answers a tab about its own drafts only. `.invalid` is no tab.
            return caller != .invalid
        case .hostList, .hostInfo:
            // Reads too: `host.info` crosses to the host, but asks it only for facts and
            // changes nothing there or here. An agent in any tab may need the toolchain.
            return true
        case .accountList, .slashCommands:
            // Reads the choices (or the commands) the asking tab's agent has; changes nothing.
            return true
        case .imageUpload(let session, _, _):
            // Writes a file into one tab's directory for its next message, so it is scoped
            // like `prompt`, the command it goes with: `.full` and a human shell reach any tab,
            // `.ownSession` only the caller's own, `.readOnly` none.
            if level == .full || caller == .human { return true }
            guard case .session(let me) = caller, level == .ownSession else { return false }
            return session == me
        case .accountSwitch(let session, _), .accountPick(let session), .sessionMove(let session, _):
            // Moves one tab's conversation (or opens the picker that does), so it is a write to that tab: `.full` and a human
            // shell reach any tab, `.ownSession` only the caller's own, `.readOnly` none.
            if level == .full || caller == .human { return true }
            guard case .session(let me) = caller, level == .ownSession else { return false }
            return session == me
        case .openConversation:
            return level == .full || caller == .human
        case .tower:
            // Ruling R4: the tower closes, answers, allows and opens across the whole fleet, and
            // which session it touches is the model's choice, not the request's, so there is no
            // own-session form to allow. Fleet-wide like `openConversation`: `.full` or a human
            // shell only.
            return level == .full || caller == .human
        case .guideConfirmBrief:
            // Puts a window in front of the person and leads to a write, so `.readOnly` refuses it. It
            // names a project, not a tab: that `.ownSession` reaches only the caller's own project is
            // checked where projects are known (`SessionStore.briefProject`).
            if level == .full || caller == .human { return true }
            guard case .session = caller else { return false }
            return level == .ownSession
        case .guideStage:
            // Puts words on keys the person presses, so `.readOnly` refuses it. The app takes the tab from
            // the token, and a caller without one has no stage to change.
            if level == .full || caller == .human { return true }
            guard case .session = caller else { return false }
            return level == .ownSession
        case .delegate(let delegate):
            // `ps`, `logs`, `diff`, `recipe ls` and `host ls --disk` only read. Every other delegation request
            // starts, stops or applies work, so it is a write — but one that belongs to the
            // asking session, the way `prompt` does, not a fleet-wide one like
            // `openConversation`: a run is owned by the tab whose token started it, and the
            // app reads that tab from the token, never from the request. So it is allowed
            // wherever a session may write to itself: `.full`, a human shell, and a valid
            // session token under `.ownSession`. `.readOnly` and an `.invalid` token refuse.
            //
            // Not checked here: whether a run named by id (`stop`, `wait`, `apply`) is the
            // caller's own. Only `DelegationService` knows a run's owner, so under
            // `.ownSession` it must refuse another tab's run itself.
            //
            // `host prune` is the exception: it deletes this Mac's whole workspace on a host,
            // every tab's checkouts with it, so no one session owns it. It follows the
            // fleet-wide rule, as `openConversation` does.
            if delegate.isReadOnly || level == .full || caller == .human { return true }
            if case .hostPrune = delegate { return false }
            guard case .session = caller else { return false }
            return level == .ownSession
        case .infra(let infra):
            // `infra ls` and `doctor` only read. `up`, `down` and `extend` create, destroy or
            // spend money on a machine that belongs to the Mac, not to the tab that asked (any
            // tab's runs may land on it), so they follow the fleet-wide rule, like `host prune`.
            //
            // `budget` is the exception the other way: it changes only the asking tab's own
            // session budget (the app reads the session from the token), so it follows the
            // own-session rule, as `delegate` does.
            if infra.isReadOnly || level == .full || caller == .human { return true }
            guard case .budget = infra, case .session = caller else { return false }
            return level == .ownSession
        }
    }
}
