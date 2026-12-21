import Foundation

/// The lanes Flight Deck knows by itself: its tabs, and the file locks.
struct LocalLanes: Equatable, Sendable {
    var agents: [FlywheelReadCommands.RawAgent] = []
    var reservations: [FlywheelReadCommands.RawReservation] = []
}

/// mtime-gates a coalesced re-poll of the `br` lanes (`inProgressBeads`, `depEdges`) for one
/// project's Observe tab, and sends the local lanes when only they changed.
///
/// Mirrors `SessionStatusWatcher`: `WatchClock`-registered rather than owning a timer,
/// `nil` clock in tests that drive `drain()` directly. Polling rather than a vnode watch
/// for the same class of reason that watcher documents — cheap and uniform beats a
/// per-path kqueue registration for files that are written elsewhere (`br`, not this
/// process) and whose staleness tolerance is "within a beat or two", not "instantly".
///
/// **Why mtime-gate at all, rather than just re-shelling on every tick.** Each repoll spawns two
/// `br` processes, and Observe can have several project tabs open at once, each
/// with its own watcher on the shared clock — an untargeted poll would multiply `br`
/// spawns by tab count on every single beat regardless of whether anything changed. A
/// `stat` per watched path is orders of magnitude cheaper than a process spawn, so `drain()`
/// pays that cost every tick and reserves the subprocess cost for a tick that actually
/// found a moved mtime.
///
/// **Why the local lanes are apart.** Locks change many times a minute. A change of theirs goes to
/// `onLocalChange` with the last `br` lanes: it runs nothing, comes at most once in `localInterval`,
/// and is not even looked for while `wantsLocalLanes` says nothing depends on it. While an agent is shown
/// waiting they go once a minute unchanged, because time alone can make that worth a notification.
@MainActor
final class FlywheelWatcher {
    private let project: String
    private let watchPaths: [URL]
    private let reads: FlywheelReadCommands
    private let debounce: Duration
    private let localLanes: () -> LocalLanes
    private let wantsLocalLanes: () -> Bool
    private let showsWaiter: () -> Bool
    private let now: () -> Date
    private let onLocalChange: (FlywheelSnapshot) -> Void
    private let onChange: (FlywheelSnapshot) -> Void

    /// The least time between a snapshot and one sent for the local lanes alone.
    static let localInterval: TimeInterval = 2
    /// How often they go unchanged while an agent is shown waiting.
    static let waitInterval: TimeInterval = 60
    /// The last snapshot, with the local lanes it carried and when. Nil until br was first read.
    private var sent: (snapshot: FlywheelSnapshot, local: LocalLanes, at: Date)?

    /// The clock this watcher is registered with, if any. Nil in tests, which call
    /// `drain()`/`repollNow()` directly.
    private weak var clock: WatchClock?

    /// Last mtime seen per watched path index. A path with no readable mtime (the store
    /// doesn't exist yet) reads as `nil` and is treated as "unchanged" — see `drain()`.
    private var mtimes: [URL: Date] = [:]

    /// Coalesces a burst of `drain()` calls into one repoll — the `SearchModel.swift`
    /// cancel-before-sleep idiom. Re-armed on every mtime move; only the last one in a
    /// burst survives to fire.
    private var debounceTask: Task<Void, Never>?

    /// Guards against a repoll still in flight when another one is requested (a burst that
    /// outlasts the debounce window, or `repollNow()` called directly while a scheduled one
    /// is running). Same guard shape as `TranscriptWatcher.poll()`.
    private var isPolling = false
    /// Whether a repoll was refused meanwhile. Its change was noted as seen, so no later beat asks for it.
    private var pollAgain = false

    init(
        project: String,
        watchPaths: [URL],
        reads: FlywheelReadCommands,
        clock: WatchClock? = nil,
        debounce: Duration = .milliseconds(200),
        localLanes: @escaping () -> LocalLanes = { LocalLanes() },
        wantsLocalLanes: @escaping () -> Bool = { true },
        showsWaiter: @escaping () -> Bool = { false },
        now: @escaping () -> Date = Date.init,
        onLocalChange: @escaping (FlywheelSnapshot) -> Void = { _ in },
        onChange: @escaping (FlywheelSnapshot) -> Void
    ) {
        self.project = project
        self.watchPaths = watchPaths
        self.reads = reads
        self.clock = clock
        self.debounce = debounce
        self.localLanes = localLanes
        self.wantsLocalLanes = wantsLocalLanes
        self.showsWaiter = showsWaiter
        self.now = now
        self.onLocalChange = onLocalChange
        self.onChange = onChange
    }

    /// Registers with the shared clock. This type owns no timer of its own — see
    /// `WatchClock` for why every poll in the app shares one.
    func start() {
        clock?.add(self) { [weak self] in self?.drain() }
    }

    func stop() {
        clock?.remove(self)
        debounceTask?.cancel()
        pollAgain = false
    }

    /// One watched path's current mtime, or `nil` if the store doesn't exist yet. Shared by
    /// `drain()`'s comparison and `recordBaselineMtimes()`'s unconditional snapshot so there
    /// is exactly one place that knows how to ask the file system for this.
    ///
    /// `resourceValues` rather than `attributesOfItem`, same reasoning as
    /// `SessionStatusWatcher`: one date out of a dictionary the file system would otherwise
    /// build in full, and this runs per path per tick.
    private func currentMtime(of url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    /// One scheduled beat: a `stat` per watched path, no subprocess unless something moved.
    /// Synchronous so tests need no expectations — same shape as `SessionStatusWatcher.drain()`.
    func drain() {
        var changed = false
        for url in watchPaths {
            // A nil mtime means the store doesn't exist yet (not-yet-created beads.db, a
            // project that hasn't run `br` once) — treated as "unchanged" so a tab
            // watching a store that never materializes doesn't thrash a repoll every beat.
            guard let mtime = currentMtime(of: url) else { continue }
            if mtimes[url] != mtime {
                mtimes[url] = mtime
                changed = true
            }
        }
        if changed {
            scheduleRepoll()
        }
        sendLocalLanes()
    }

    private func sendLocalLanes() {
        // `abs`: a clock set back must not hold it up.
        guard let last = sent else { return }
        let age = abs(now().timeIntervalSince(last.at))
        guard age >= Self.localInterval, wantsLocalLanes() else { return }
        let local = localLanes()
        guard local != last.local || (age >= Self.waitInterval && showsWaiter()) else { return }
        onLocalChange(note(last.snapshot, local))
    }

    /// `snapshot` with `local` in it, remembered as the last sent.
    private func note(_ snapshot: FlywheelSnapshot, _ local: LocalLanes) -> FlywheelSnapshot {
        var snapshot = snapshot
        snapshot.agents = local.agents
        snapshot.reservations = local.reservations
        sent = (snapshot, local, now())
        return snapshot
    }

    /// Snapshots every watched path's current mtime into the gate without comparing against
    /// what was there before. `repollNow()` calls this at its *top*, before issuing the reads
    /// — see the comment there for why the ordering is load-bearing, not incidental.
    private func recordBaselineMtimes() {
        for url in watchPaths {
            if let mtime = currentMtime(of: url) {
                mtimes[url] = mtime
            }
        }
    }

    /// Cancel-before-sleep debounce: a burst of `drain()` calls arms this repeatedly, and
    /// only the last arm survives its sleep uncancelled — `SearchModel.swift:92-123`'s idiom,
    /// which is what collapses N mtime moves in a window into exactly one repoll.
    private func scheduleRepoll() {
        debounceTask?.cancel()
        let debounce = self.debounce
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled else { return }
            // The next change ends a wait, never a poll: br would be killed, and the poll have no answer.
            self?.debounceTask = nil
            await self?.repollNow()
        }
    }

    /// Bypasses the mtime gate and shells out unconditionally — used to prime the first
    /// snapshot on `start()`/tab focus, and by `scheduleRepoll()` once the debounce settles.
    /// Always exactly two shell-outs, and two more each time it was asked for again meanwhile. The
    /// `events` lane has no source here (`ObserveEnrichment`).
    func repollNow() async {
        guard !isPolling else { pollAgain = true; return }
        isPolling = true
        defer { isPolling = false }
        repeat {
            pollAgain = false
            await poll()
        } while pollAgain
    }

    private func poll() async {
        // Snapshot the baseline BEFORE issuing the reads, not after. The reads are a real
        // subprocess round-trip with an async gap the mtime gate has no visibility into — if a
        // genuine external write lands during that gap, recording the baseline afterward would
        // stat the *new* mtime and silently fold that write into "already seen", even though
        // the snapshot just delivered reflects data from before it. The gate must err toward
        // one redundant repoll, never toward dropping a change: recording here means that write
        // leaves a newer mtime than what's cached, so the very next `drain()` still catches it.
        recordBaselineMtimes()

        async let beads = reads.inProgressBeads(project: project)
        async let depEdges = reads.depEdges(project: project)
        let br = await FlywheelSnapshot(beads: beads, depEdges: depEdges)
        onChange(note(br, localLanes()))
    }
}
