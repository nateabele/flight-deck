// Sources/FlightDeck/Intake/IntakeRunnerController.swift
import Foundation
import IntakeKit

/// Spawns a detached `flightdeck intake run <id> --root <dir>` under `fd-abduco` — the same
/// detach mechanism `SessionDaemon`/`DaemonControlling` give a terminal session, applied to a
/// headless round engine so it keeps shaping an intake across an app quit or crash. Deliberately
/// its own small seam rather than reusing `SessionDaemon` directly: a session id names a
/// terminal tab, an intake id names a shaping run, and the two must never collide in the same
/// socket directory (see `socketPath(for:)`'s `intake-` prefix).
protocol RunnerSpawning {
    func spawn(executable: String, arguments: [String], environment: [String: String]) throws
}

/// The real `RunnerSpawning`: launches `fd-abduco -n <sock> <executable> <arguments…>` and
/// waits for the LAUNCHER to exit, not the daemon it detaches — `fd-abduco -n` forks, the
/// child execs the daemon proper and re-parents to launchd, and the original process (this
/// one) returns almost immediately. Waiting for it is what makes `spawn` synchronous without
/// blocking for however long the runner itself takes to finish shaping the intake.
struct FdAbducoRunnerSpawner: RunnerSpawning {
    enum SpawnError: Error, CustomStringConvertible {
        case launcherFailed(Int32)
        /// The launcher never exited within `launcherTimeout` — surfaced as its own case
        /// (not folded into `launcherFailed`) so its `description` reads as a hang, not a
        /// clean nonzero exit.
        case timedOut
        var description: String {
            switch self {
            case .launcherFailed(let status):
                return "fd-abduco launcher exited \(status)"
            case .timedOut:
                return "launcher did not exit"
            }
        }
    }

    /// How long to wait for the `-n` launcher to exit before giving up on it — Review Focus 2:
    /// bounds a wedged launcher to a failed spawn instead of hanging whatever called this.
    private static let launcherTimeout: TimeInterval = 5

    func spawn(executable: String, arguments: [String], environment: [String: String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment

        // NEVER `waitUntilExit()`: it spins the CALLING thread's run loop waiting for
        // Foundation's exit notification, and `IntakeRunnerController` calls this on the main
        // actor — the exact setup that just wedged `SystemCommandRunner` under concurrent load
        // (fixed in f703040) by missing that notification and blocking forever with the child
        // long gone. Worse here: a spin on the main run loop lets SwiftUI service a re-entrant
        // `ensureRunning` (a timer tick, a user action) before this one has returned, which is
        // its own path to the double-spawn Review Focus 1 found. `terminationHandler` is
        // installed before `run()` so an instant exit can't slip past it, and waiting on a
        // semaphore (not the run loop) blocks only this call, not the app.
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }

        try process.run()
        guard exited.wait(timeout: .now() + Self.launcherTimeout) == .success else {
            throw SpawnError.timedOut
        }
        guard process.terminationStatus == 0 else {
            throw SpawnError.launcherFailed(process.terminationStatus)
        }
    }
}

/// Why `ensureRunning` refused to start a runner.
enum RunnerStartError: Error, Equatable {
    /// `flightdeckPath()` returned `nil` — this build has no bundled `flightdeck` CLI to hand
    /// `fd-abduco` (a plain `swift test` host, or a bundle built without the CLI phase).
    case noBundledCLI
    /// `SessionDaemon.resolvedBinaryPath()` threw — either this build has no bundled
    /// `fd-abduco` binary to link to at all (`SessionDaemon.PathError.binaryNotBundled`), or
    /// creating/verifying the symlink to it failed for some other reason (e.g. permissions).
    /// Either way there is no `fd-abduco` path this call can hand to `RunnerSpawning`.
    case noFdAbduco
    /// The launcher process itself failed to start or exited non-zero; `String` is
    /// `RunnerSpawning`'s error, described for a log line, not parsed by any caller.
    case spawnFailed(String)
    /// Not a refusal: the runner's environment isn't ready yet (the login-shell PATH lookup is
    /// still in flight off the main actor), so nothing was spawned. The caller's next tick
    /// retries — computing it here instead would block the main actor on a login shell.
    case notReady
    /// The project's account (or pool) for an agent the round config uses could not be
    /// resolved (`AccountResolutionError.message`): nothing was spawned, rather than a runner
    /// that bills some other login.
    case accountUnavailable(String)
}

/// Which detached runner a controller keeps alive: an intake's round engine
/// (`flightdeck intake run`, IntakeRunner) or its ask threads (`flightdeck intake threads`,
/// ThreadRunner, spec §5). One intake has one of each, side by side, on separate sockets.
enum RunnerKind: Equatable {
    case rounds
    case threads

    var subcommand: String { self == .rounds ? "run" : "threads" }
    /// `intake-<uuid>.sock` / `threads-<uuid>.sock` (R5). Neither stem parses as a bare UUID, so
    /// both stay invisible to `SessionDaemon.liveSessionIDs()`.
    var socketPrefix: String { self == .rounds ? "intake-" : "threads-" }
}

/// Adopts, spawns and reaps the one detached runner process an intake's round engine needs —
/// the app-side half of Tasks 7-9's `flightdeck intake run`. Owns only the process lifecycle;
/// `IntakeService` decides when (through `IntakeRunnerControlling`), and `SessionStore` builds it.
@MainActor
final class IntakeRunnerController {
    private let daemon: SessionDaemon
    private let control: DaemonControlling
    private let spawner: RunnerSpawning
    private let flightdeckPath: () -> String?
    private let intakesRoot: URL
    /// nil means "not ready yet" — see `RunnerStartError.notReady`.
    private let environment: () -> [String: String]?
    /// The key `FLIGHT_DECK_CALLER` is minted under (`ControlEnvironment.intakeRunnerToken`), so
    /// the runner's `flightdeck` calls reach only its own intake. `nil` (control socket off, or a
    /// test) injects no token and the runner is a plain human-shell caller.
    private let runnerSecret: Data?
    /// Rounds or threads: the subcommand, the socket name, and which heartbeat `isRunning`
    /// trusts (`tape.json`'s, or `threads/runner.json`'s). A thread runner resolves no accounts:
    /// it bills what the round runner's `accounts.json` already says, and must neither rewrite
    /// nor remove that file.
    let kind: RunnerKind
    /// Injected so `isRunning`'s heartbeat-freshness check is deterministic under test —
    /// see the doc comment there for why a live socket alone isn't enough.
    private let now: () -> Date
    /// How long a just-spawned runner is trusted as running before its own tape has to prove
    /// it — see `spawnedAt`'s doc comment. Injectable so tests don't have to sleep for it.
    private let spawnGrace: TimeInterval

    /// How long a heartbeat may stay stale, WITH the daemon pid still provably alive, before
    /// `isRunning` gives up on it — fix round 2, Review Focus 1: right after the Mac wakes from
    /// sleep, every runner's heartbeat is exactly as old as the sleep, so a bare age check would
    /// reap and respawn a perfectly healthy runner mid-round the instant `ensureRunning` next
    /// ran. Deliberately 2× `heartbeatFreshness`, not derived from it, per the review, so the
    /// two can be tuned independently. Injectable so tests don't have to sleep for it.
    private let staleGrace: TimeInterval

    /// How long a `Tape.heartbeat` may age before a live socket is no longer trusted as "still
    /// running" — see `isRunning`'s doc comment. Checked regardless of `tape.status` (Review
    /// Focus 3, fix round 1): the runner writes both from inside its own process on its own
    /// schedule, and a crash mid-round can leave `status == .running` behind forever with no
    /// heartbeat to say otherwise.
    private static let heartbeatFreshness: TimeInterval = 10

    /// How long a socket may stay live with no readable pidfile ever appearing before `reap`
    /// tries to recover its daemon's real pid straight from the kernel — fix round 2, Review
    /// Focus 4: without a time bound here, a launcher that bound the socket and then crashed
    /// (or was killed) before its daemon forked and wrote `<socket>.pid` left that socket
    /// "live, no pidfile" forever, and the fix round 1 rule (never terminate without a readable
    /// pidfile) made that permanent — nothing could ever reap it. Injectable so tests don't
    /// have to sleep for it.
    private let orphanGrace: TimeInterval

    /// This process's own record of when it last told `fd-abduco` to spawn a runner for a
    /// given intake — never persisted, because it only needs to cover one in-process race.
    ///
    /// **Review Focus 1 (critical, fix round 1): the double-spawn.** `fd-abduco` binds and
    /// listens on the socket in its `-n` launcher *before* it forks, so `control.isLive(
    /// socketPath:)` can go true well before the runner underneath has written anything —
    /// including its first heartbeat, or even flipped `tape.status` off `.idle`. Without this,
    /// a SECOND `ensureRunning` landing in that window would see a live socket backed by a
    /// tape that looks exactly like "nothing is running", call `reap` on a runner that is very
    /// much alive, and then spawn a second one racing the same tape. Treating anything spawned
    /// within `spawnGrace` as running — and `reap` as a no-op for it — closes that window
    /// without needing the runner to have caught up yet.
    private var spawnedAt: [UUID: Date] = [:]

    /// The first moment `isRunning` saw a given intake's heartbeat go stale while its daemon
    /// pid was still provably alive — cleared the moment either stops being true (a fresh
    /// heartbeat arrives, or the pid dies), so only a heartbeat that is STILL stale `staleGrace`
    /// after the FIRST sighting reads as genuinely crashed, not merely asleep. See
    /// `staleGrace`'s doc comment.
    private var firstSeenStale: [UUID: Date] = [:]

    /// The first moment `reap` saw a given intake's socket live with no readable pidfile —
    /// cleared the moment that stops being true (a pidfile appears, or the socket itself goes
    /// away), so a single crossing of `orphanGrace` is what triggers the kernel-pid recovery,
    /// not every call after that. See `orphanGrace`'s doc comment.
    private var firstSeenOrphaned: [UUID: Date] = [:]

    /// Resolves each runner's accounts at its start (unify brief R9). nil — a test host, or a
    /// store with no preferences — spawns with no `accounts.json`, so every seat runs on its
    /// built-in home.
    private let accounts: AccountResolving?

    /// The accounts each runner this launch spawned or adopted bills, with their pool leases —
    /// released the moment the runner is seen gone (`reap`, `syncAccountLeases`), whichever way
    /// it went: finished, stopped, crashed or killed. Lives only in memory, like the ledger
    /// holding the leases; a relaunch rebuilds it from each live runner's `accounts.json`.
    private var heldAccounts: [UUID: RunnerAccounts] = [:]

    /// Told when a runner starts on a pool whose every member is over its hard limit (intake
    /// id, project path, the notice). The run still starts — inside the pool, on the member with
    /// the most headroom — so without this the user would learn of it only from a round that
    /// stalls on a rate limit. `SessionStore` posts it as a user notification, as tabs do.
    var onAccountNotice: ((UUID, String, AccountNotice) -> Void)?

    init(
        daemon: SessionDaemon,
        control: DaemonControlling,
        spawner: RunnerSpawning,
        flightdeckPath: @escaping () -> String? = {
            Bundle.main.url(forAuxiliaryExecutable: "flightdeck")?.path
        },
        intakesRoot: URL,
        // `nil` (the default) computes the recipe the brief names — repaired PATH, this tab's
        // Claude identity stripped, `FLIGHT_DECK_STATE_DIR` pointed at the intakes root's
        // parent — at CALL time, not at init time: default *parameter* expressions in Swift
        // cannot reference a sibling parameter (`intakesRoot`), so the computation has to live
        // in the initializer body instead of the signature. A supplied provider may return nil
        // for "not ready yet".
        environment: (() -> [String: String]?)? = nil,
        spawnGrace: TimeInterval = 15,
        staleGrace: TimeInterval = 2 * heartbeatFreshness,
        orphanGrace: TimeInterval = 30,
        accounts: AccountResolving? = nil,
        runnerSecret: Data? = nil,
        kind: RunnerKind = .rounds,
        now: @escaping () -> Date = Date.init
    ) {
        self.kind = kind
        self.accounts = kind == .rounds ? accounts : nil
        self.runnerSecret = runnerSecret
        self.daemon = daemon
        self.control = control
        self.spawner = spawner
        self.flightdeckPath = flightdeckPath
        self.intakesRoot = intakesRoot
        self.spawnGrace = spawnGrace
        self.staleGrace = staleGrace
        self.orphanGrace = orphanGrace
        self.now = now
        if let environment {
            self.environment = environment
        } else {
            let stateDir = intakesRoot.deletingLastPathComponent().path
            self.environment = {
                // Never the lookup itself: `LoginShellPath.resolve()` runs a login shell (up to
                // its 5 s timeout) the first time, and this is called on the main actor. The
                // PATH is prewarmed off-main (`IntakeService`'s model probe resolves it); until
                // that lands, kick the warm-up and let the tick retry.
                guard let path = LoginShellPath.resolvedIfReady() else {
                    Task.detached(priority: .utility) { _ = LoginShellPath.resolve() }
                    return nil
                }
                // The runner is not this tab's Claude session and must never be mistaken for
                // a nested one — same hazard `AGENTS.md` warns every agent about. The profile's
                // scrub, so the variables removed here are the ones every claude child loses.
                var env = ClaudeProfile.scrubbingChildSession(
                    LoginShellPath.repairing(ProcessInfo.processInfo.environment, path: path))
                env["FLIGHT_DECK_STATE_DIR"] = stateDir
                return env
            }
        }
    }

    /// `<daemon.directory>/intake-<uuid>.sock` — sharing `SessionDaemon`'s socket directory
    /// (fd-abduco's own control-socket bookkeeping is directory-wide) but never its bare
    /// `<uuid>.sock` naming: `SessionDaemon.liveSessionIDs()` walks that directory to find
    /// daemons whose *session* did not come back at launch, and a runner socket that parsed as
    /// a bare UUID would make that reconcile try to adopt or reap a tab that never existed.
    /// The `intake-` prefix means `UUID(uuidString:)` on the stem always fails, which is what
    /// keeps it invisible to that walk.
    func socketPath(for id: UUID) -> String {
        daemon.directory.appendingPathComponent("\(kind.socketPrefix)\(id.uuidString.lowercased()).sock").path
    }

    /// Whether an intake already has a live runner behind its socket — the check `ensureRunning`
    /// uses to decide "adopt" vs. "spawn", and `reap` uses (inverted) to decide "leave alone" vs.
    /// "tear down".
    ///
    /// **Why liveness alone isn't enough.** `fd-abduco`'s socket answers `isLive` for as long as
    /// the daemon process exists, which outlives the runner it was hosting — the daemon keeps
    /// running its `select()` loop waiting for a re-attach even after the runner underneath has
    /// finished. So a live socket alone does not mean the run is still going; it means there is
    /// a live daemon that is either running a runner or waiting to be `reap`ed.
    ///
    /// **Why `tape.status` is never consulted here (fix round 1, Review Focus 3).** The runner
    /// writes `status` and `heartbeat` from inside its own process, on its own schedule — a
    /// crash between "wrote `.running`" and the next heartbeat would read as running forever if
    /// `status == .running` were trusted on its own, adopting a dead runner instead of reaping
    /// and respawning it. A heartbeat younger than `heartbeatFreshness` is the only signal this
    /// trusts for "genuinely still working"; **interface requirement for Task 8's runner: it
    /// must write a fresh `heartbeat` every poll interval, including mid-round on a long round,
    /// not just at round boundaries**, and — fix round 2, Review Focus 3 — **the runner's very
    /// FIRST tape write at startup must be a heartbeat**, before anything else it does, so a
    /// runner that dies before finishing its first poll still leaves one behind for this check
    /// to find. Contract for the same runner, the other direction: its FINAL write before
    /// exiting for any reason (`.stopped`, `.failed`, `.reachedReview`, …) must be its terminal
    /// `status` — so once the socket goes dark, whatever `tape.status` says at that moment is
    /// trustworthy again.
    ///
    /// **Why a fresh spawn is trusted without a heartbeat at all.** See `spawnedAt`'s doc
    /// comment: fd-abduco can make the socket live before the runner has written anything.
    ///
    /// **Why a stale heartbeat alone doesn't reap it (fix round 2, Review Focus 1).** After the
    /// Mac sleeps, a perfectly healthy runner's heartbeat is exactly as old as the sleep the
    /// instant it wakes — reaping on that reading alone would kill a runner mid-round for doing
    /// nothing wrong. If the daemon pid is still provably alive, this gives it `staleGrace`
    /// from the FIRST stale sighting before treating it as crashed; a fresh heartbeat in the
    /// meantime clears that grace entirely. A dead pid (or no pid at all) skips the grace and
    /// reads as not running immediately — there is nothing left to wait on.
    ///
    /// `tape` is the caller's own fresh read, when it has one (the service's tick just decoded
    /// it); nil reads `tape.json` here.
    func isRunning(_ id: UUID, tape: Tape? = nil) -> Bool {
        let socket = socketPath(for: id)
        guard control.isLive(socketPath: socket) else {
            firstSeenStale.removeValue(forKey: id)
            return false
        }
        // A thread runner that came and went inside the grace (it folded a ✓ and exited, leaving
        // its idle daemon) is not running: its exit mark is newer than the spawn (A-5). Without
        // this the next ✓ or message waited out the whole grace.
        if kind == .threads, let spawned = spawnedAt[id], let exited = threadExitedAt(id), exited >= spawned {
            spawnedAt.removeValue(forKey: id)
        }
        if let spawnedAt = spawnedAt[id], now().timeIntervalSince(spawnedAt) < spawnGrace {
            return true
        }
        // No heartbeat at all — as opposed to a STALE one — means this runner never got past
        // its first poll (Task 8's contract makes a heartbeat the very first tape write) or is
        // a genuinely finished one whose tape predates heartbeats entirely; either way there is
        // nothing to give a sleep-survival grace to, so this reads as not running immediately.
        // A thread runner beats in `threads/runner.json` and removes it on exit (R5).
        guard let heartbeat = heartbeat(id, tape: tape) else {
            firstSeenStale.removeValue(forKey: id)
            return false
        }
        if now().timeIntervalSince(heartbeat) < Self.heartbeatFreshness {
            firstSeenStale.removeValue(forKey: id)
            return true
        }
        guard control.daemonPID(socketPath: socket) != nil else {
            firstSeenStale.removeValue(forKey: id)
            return false
        }
        let firstStale = firstSeenStale[id] ?? now()
        firstSeenStale[id] = firstStale
        return now().timeIntervalSince(firstStale) < staleGrace
    }

    private func threadExitedAt(_ id: UUID) -> Date? {
        ThreadStore(intakeDirectory: IntakeStore(root: intakesRoot).directory(for: id)).exitedAt()
    }

    private func heartbeat(_ id: UUID, tape: Tape?) -> Date? {
        let directory = IntakeStore(root: intakesRoot).directory(for: id)
        switch kind {
        case .rounds: return (tape ?? TapeStore(intakeDirectory: directory).loadTape()).heartbeat
        case .threads: return ThreadStore(intakeDirectory: directory).heartbeat()?.heartbeat
        }
    }

    /// Starts a runner for `id` unless one is already live (Review Focus 5: never stack two
    /// runners racing the same tape). Adopts a genuinely running one in place rather than
    /// respawning it, and clears a finished one's leftover daemon first so the fresh spawn can
    /// bind the same socket path.
    func ensureRunning(_ id: UUID) -> Result<Void, RunnerStartError> {
        if isRunning(id) {
            adoptAccounts(id)
            return .success(())
        }
        // Releases the previous runner's leases, so the resolve below is the rollover point:
        // a pool may now lease a different account than the last runner billed.
        reap(id)

        guard let flightdeckPath = flightdeckPath() else { return .failure(.noBundledCLI) }

        let fdAbducoPath: String
        do {
            fdAbducoPath = try daemon.resolvedBinaryPath()
        } catch {
            return .failure(.noFdAbduco)
        }

        guard var environment = environment() else { return .failure(.notReady) }
        // Per start, not in the shared environment closure: the token names this intake.
        if let runnerSecret {
            environment[ControlEnvironment.callerVariable] = ControlEnvironment.intakeRunnerToken(for: id, secret: runnerSecret)
        }
        // Resolved last, after every check that can refuse or defer: a `.notReady` retried each
        // tick must not lease (and churn) a pool account per tick. Rounds only (`kind`).
        if kind == .rounds, case .failure(let refusal) = resolveAccounts(id) { return .failure(refusal) }

        let arguments = [
            "-n", socketPath(for: id), flightdeckPath, "intake", kind.subcommand, id.uuidString.lowercased(),
            "--root", intakesRoot.path,
        ]
        // Set BEFORE calling spawn (fix round 2, Review Focus 2): `fd-abduco` binds the socket
        // inside `spawner.spawn` itself, before that call even returns, so recording the grace
        // only on success left the exact window Review Focus 1 closed open again — a re-entrant
        // `ensureRunning` landing between a real spawn and this line returning would see a live
        // socket with no grace recorded yet. Removed only once the launcher is KNOWN to have
        // never started; kept on `.timedOut`, since the launcher may still be alive and about to
        // bind the socket even though this call gave up waiting on it.
        spawnedAt[id] = now()
        do {
            // Blocks the main actor until the `-n` launcher exits — accepted: it forks and
            // returns almost at once, runs only on a (re)spawn, and is bounded to
            // `launcherTimeout` (5 s) if it wedges.
            try spawner.spawn(executable: fdAbducoPath, arguments: arguments, environment: environment)
            return .success(())
        } catch let error as FdAbducoRunnerSpawner.SpawnError {
            // `.timedOut` keeps its leases with its grace: that launcher may yet bring a
            // runner up, and `syncAccountLeases` releases them if it never does.
            if case .launcherFailed = error {
                spawnedAt.removeValue(forKey: id)
                releaseAccounts(id)
            }
            return .failure(.spawnFailed(String(describing: error)))
        } catch {
            spawnedAt.removeValue(forKey: id)
            releaseAccounts(id)
            return .failure(.spawnFailed(String(describing: error)))
        }
    }

    // MARK: - Accounts (unify brief R9)

    /// Resolves every agent the intake's round config can run — fallbacks included — in its
    /// project, leasing from pools, and writes `accounts.json` for the runner about to start.
    /// With no resolver the file is removed instead: a stale one would bill a previous run's
    /// accounts.
    private func resolveAccounts(_ id: UUID) -> Result<Void, RunnerStartError> {
        let intakes = IntakeStore(root: intakesRoot)
        let directory = intakes.directory(for: id)
        guard let accounts else {
            try? FileManager.default.removeItem(at: RunnerAccounts.url(in: directory))
            return .success(())
        }
        // An intake that will not load has no agents to resolve; the runner fails it with its
        // own diagnosis.
        let intake = try? intakes.load(id: id)
        let project = intake?.projectPath ?? ""
        var notices: [AccountNotice] = []
        let acquired = intake?.roundConfig.map { accounts.acquire($0, project: project, notice: { notices.append($0) }) }
            ?? accounts.acquire([], project: project, notice: { notices.append($0) })
        switch acquired {
        case .failure(let error):
            return .failure(.accountUnavailable(error.message))
        case .success(let resolved):
            do {
                try resolved.write(to: directory)
            } catch {
                accounts.release(resolved)
                return .failure(.spawnFailed("could not record the planning accounts: \(error)"))
            }
            heldAccounts[id] = resolved
            // After the write succeeded, so a start that then failed never also says it started.
            for notice in notices { onAccountNotice?(id, project, notice) }
            return .success(())
        }
    }

    /// A config saved while its round runner is live (`IntakeService.saveRoundConfig`): the agents
    /// and per-role accounts it adds are resolved now, leasing from pools, and merged into the
    /// runner's `accounts.json`, which it reads before each round. Without this, an agent added
    /// mid-run would pause its seat on "No account was resolved". Entries already there are kept:
    /// a seat that is running bills what it started on. nil once covered (or with nothing to
    /// cover), else the refusal, and nothing is written.
    func coverAccounts(_ id: UUID, config: RoundConfig) -> String? {
        guard kind == .rounds, let accounts, isRunning(id) else { return nil }
        let intakes = IntakeStore(root: intakesRoot)
        let directory = intakes.directory(for: id)
        var file = RunnerAccounts.load(from: directory) ?? heldAccounts[id] ?? RunnerAccounts()
        let agents = config.projectAssignedAgents.filter { file.agents[$0] == nil }
        let overrides = config.accountOverrides.filter { file.overrides?[$0.choice.key] == nil }
        guard !agents.isEmpty || !overrides.isEmpty else { return nil }
        let project = (try? intakes.load(id: id))?.projectPath ?? ""
        var notices: [AccountNotice] = []
        switch accounts.acquire(agents, overrides: overrides, project: project, notice: { notices.append($0) }) {
        case .failure(let error):
            return "Could not change the rounds: \(error.message)"
        case .success(let added):
            file.agents.merge(added.agents) { kept, _ in kept }
            if let more = added.overrides { file.overrides = (file.overrides ?? [:]).merging(more) { kept, _ in kept } }
            do {
                try file.write(to: directory)
            } catch {
                accounts.release(added)
                return "Could not record the planning accounts: \(error)"
            }
            heldAccounts[id] = file
            for notice in notices { onAccountNotice?(id, project, notice) }
            return nil
        }
    }

    private func releaseAccounts(_ id: UUID) {
        guard let held = heldAccounts.removeValue(forKey: id) else { return }
        accounts?.release(held)
    }

    /// A runner this launch did not spawn — it outlived an app quit or crash under fd-abduco —
    /// still bills what its `accounts.json` says; its leases go back into the ledger so a pool
    /// does not hand the same slot out twice, and so they are released when it exits.
    private func adoptAccounts(_ id: UUID) {
        guard heldAccounts[id] == nil, let accounts,
              let file = RunnerAccounts.load(from: IntakeStore(root: intakesRoot).directory(for: id)) else { return }
        accounts.adopt(file)
        heldAccounts[id] = file
    }

    /// Called every tick with the intakes that are shaping: adopts a live runner's leases (the
    /// first tick after a relaunch) and releases a gone runner's — the exit path no other call
    /// sees, since a runner that crashes or finishes is never told to anyone until something
    /// next asks. Ids already holding leases are checked whatever their state, so an intake
    /// that left shaping (discarded, finished) still gives its leases back.
    func syncAccountLeases(_ shaping: [UUID]) {
        for id in Set(shaping).union(heldAccounts.keys) {
            if isRunning(id) { adoptAccounts(id) } else { releaseAccounts(id) }
        }
    }

    /// Collects a finished runner's daemon: no-op while `isRunning` still says yes (there is
    /// nothing finished to collect — this also covers the spawn-grace window, since `isRunning`
    /// does), otherwise tears down whatever `fd-abduco` is still holding the socket open — see
    /// `isRunning`'s doc comment for why a live socket can outlive its runner. Also a no-op when
    /// the socket was never live at all, so calling this speculatively (as `ensureRunning` does
    /// before every spawn) never errors.
    ///
    /// **Requires a readable pidfile before it ever tears anything down (fix round 1, Review
    /// Focus 1).** `fd-abduco` binds and listens on the socket in its launcher before the
    /// daemon proper has forked and written `<socket>.pid` — so a socket can be live with no
    /// pidfile yet. `terminate(socketPath:)`'s cleanup unconditionally unlinks the socket even
    /// when it finds no pid to signal; calling it in that window would silently delete a live
    /// daemon's socket out from under it (orphaning it) rather than kill it, and that orphan's
    /// own `atexit` unlink would later delete the NEXT spawn's socket instead. Checking
    /// `daemonPID(socketPath:)` first — which itself requires a readable pidfile naming a pid
    /// that is actually alive — is what stops that.
    ///
    /// **Past `orphanGrace` with STILL no pidfile (fix round 2, Review Focus 4).** The rule
    /// above otherwise leaves a socket like that stuck forever — nothing ever gets a pidfile
    /// to read, so nothing ever passes the guard. Once `orphanGrace` has elapsed since `reap`
    /// FIRST saw this socket in that state, it falls back to recovering the daemon's real pid
    /// straight from the kernel — `getsockopt(SOL_LOCAL, LOCAL_PEERPID)` on a connected AF_UNIX
    /// socket answers with the pid on the other end, pidfile or not (Darwin only; proven live
    /// against a real peer process before writing this) — and terminates by that pid directly.
    func reap(_ id: UUID) {
        let socket = socketPath(for: id)
        guard control.isLive(socketPath: socket) else {
            firstSeenOrphaned.removeValue(forKey: id)
            releaseAccounts(id)
            return
        }
        guard !isRunning(id) else { return }
        // Not running, whatever is left of its daemon: its leases go back now, not once the
        // socket is finally gone — an orphan can take `orphanGrace` to clear.
        releaseAccounts(id)

        if control.daemonPID(socketPath: socket) != nil {
            firstSeenOrphaned.removeValue(forKey: id)
            control.terminate(socketPath: socket)
            return
        }

        let firstOrphaned = firstSeenOrphaned[id] ?? now()
        firstSeenOrphaned[id] = firstOrphaned
        guard now().timeIntervalSince(firstOrphaned) >= orphanGrace else { return }

        // Past grace with no pidfile ever appearing: recover the real pid from the kernel.
        // `nil` here means even that failed (the process died between `isLive` and this
        // `connect()`) — nothing more to signal, so leave it for the next `reap` to retry.
        if let peerPID = control.peerPID(socketPath: socket) {
            control.terminate(pid: peerPID, socketPath: socket)
        }
        firstSeenOrphaned.removeValue(forKey: id)
    }
}
