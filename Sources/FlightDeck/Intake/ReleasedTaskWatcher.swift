import Combine
import Foundation
import IntakeKit

/// Keeps a released intake's tasks live: re-reads the project's task graph when the `br`
/// store changes and publishes the released tasks' snapshots, so the board, graph and gauge
/// follow the work as agents claim and close it.
///
/// Shaped like `FlywheelWatcher`: `WatchClock`-registered rather than owning a timer, `nil`
/// clock in tests that drive `drain()` directly, and mtime-gated so an idle store costs a few
/// `stat`s a beat and no `br` process. The read is the app's `GraphReader` (`br list`/`br graph`),
/// so a change costs the same two spawns every other graph read does.
///
/// The view starts one while a released intake's Tasks view is on screen and stops it when it
/// leaves (`IntakeDetailView`), and a phone's lease does the same while a phone looks
/// (`IntakeService+PhoneLiveTasks`). `ETACoordinator` runs one for each intake whose swarm is
/// running, paused or draining, for its ETA and wave trigger. Otherwise nothing polls a released
/// intake: not one nobody is looking at and no swarm is running.
@MainActor
final class ReleasedTaskWatcher: ObservableObject {
    /// The files `br` writes a change to, by backend: the SQLite store and its write-ahead log,
    /// the `dolt` store and its log, and the JSONL export. Their own mtimes move on a write; the
    /// `.beads` directory's does not when a file is rewritten in place. Lock, shm and
    /// `dolt-fsqlite-ns-use` files are left out: a plain read of the store touches those, and
    /// watching them would turn each of this watcher's own reads into the next one's trigger.
    nonisolated static let storeFiles = ["beads.db", "beads.db-wal", "dolt", "dolt-wal", "issues.jsonl"]

    /// The snapshots of the released tasks and of what they wait on, by task id. Empty until the first read lands.
    @Published private(set) var live: [String: BeadSnapshot] = [:]
    /// `live` once a read has landed, else nil: "not read yet" is not "none of them".
    var snapshots: [String: BeadSnapshot]? { loaded ? live : nil }
    /// The dependency edges with a watched task at either end, so a need filed mid-run (an edge
    /// the plan never had) reaches the Needs inspector.
    @Published private(set) var liveEdges: Set<DepEdge> = []

    /// One read's `live` and `liveEdges` together, published once so `follow` gets a read whole:
    /// two publishes of one read can be delivered apart, and a task's dependencies now ride on
    /// its snapshot, so an edge change moves both.
    private struct Feed: Equatable {
        var live: [String: BeadSnapshot] = [:]
        var edges: Set<DepEdge> = []
    }
    @Published private var feed = Feed()
    /// The whole graph of the last read that landed, every task and edge in the project, not only
    /// the watched slice: the reconciler plans the project over it. Nil until a read lands.
    private(set) var graph: GraphSnapshot?

    private let watchPaths: [URL]
    private let ids: Set<String>
    private let read: () async throws -> GraphSnapshot
    private weak var clock: WatchClock?

    /// Last mtime seen per watched path. A path with no mtime (this backend doesn't write it) is
    /// skipped, so a store that never materializes can't thrash a read every beat.
    private var mtimes: [URL: Date] = [:]
    private var primed = false
    /// A read has landed, so `live` is the graph's word even when that word is "none of them".
    private var loaded = false
    private var stopped = false
    /// A read is running; a change that lands meanwhile sets `dirty` so exactly one more follows.
    private var isReading = false
    private var dirty = false

    /// Retries after a failed read back off 2 s, 4 s, 8 s ... up to 60 s, so a `br` that keeps
    /// failing is not spawned twice every beat. A real change to the store, or a read that
    /// lands, ends the wait.
    static let firstRetry: TimeInterval = 2, longestRetry: TimeInterval = 60
    private let now: () -> Date
    private var failures = 0
    private var retryAt: Date?
    /// The store's mtimes when the read that failed began: what "nothing new since" means.
    private var failedAt: [URL: Date] = [:]

    init(project: URL, ids: Set<String>, clock: WatchClock?, now: @escaping () -> Date = Date.init,
         read: @escaping () async throws -> GraphSnapshot) {
        self.now = now
        self.watchPaths = Self.storeFiles.map { project.appendingPathComponent(".beads").appendingPathComponent($0) }
        self.ids = ids
        self.clock = clock
        self.read = read
        clock?.add(self) { [weak self] in Task { await self?.drain() } }
    }

    /// Hands `apply` each read that changed `live` or `liveEdges` as it lands, the two together,
    /// until the calling task is cancelled (the Tasks view leaving the screen); then stops the
    /// watcher, which takes it off the clock.
    func follow(_ apply: (_ live: [String: BeadSnapshot], _ edges: Set<DepEdge>) -> Void) async {
        defer { stop() }
        // Past the empty value it starts with: only a read that landed is news.
        for await read in $feed.values.dropFirst() { apply(read.live, read.edges) }
    }

    /// Whether a read has landed by `timeout`: at once when one already has, else when the first
    /// does. For a caller that needs current status once rather than following it.
    func firstRead(within timeout: Duration) async -> Bool {
        if loaded { return true }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in for await _ in self.$live.values.dropFirst() { return } }
            group.addTask { try? await Task.sleep(for: timeout) }
            await group.next()
            group.cancelAll()
        }
        return loaded
    }

    func stop() {
        stopped = true
        clock?.remove(self)
    }

    /// What a released intake's watcher reads: the tasks the release wrote and the existing ones
    /// its plan touched, plus what each waits on (the plan's own edges and the triage graph's), so
    /// "blocked" follows the blockers' live status. One rule for the Mac's Tasks view and the
    /// phone's, so the two cannot disagree about which tasks are live.
    static func watchedIDs(idMap: [String: String], tasks: TaskSet, triage: GraphSnapshot?) -> Set<String> {
        var ids = Set(idMap.values).union(tasks.nodes.map(\.id).filter { !$0.hasPrefix("new:") })
        ids.formUnion(tasks.edges.flatMap { [$0.from, $0.to] }.filter { !$0.hasPrefix("new:") })
        let own = ids
        ids.formUnion((triage?.edges ?? []).filter { own.contains($0.dependent) }.map(\.dependency))
        return ids
    }

    /// `URL` caches resource values, so a stored URL would answer with the mtime of its first
    /// look; the cache is cleared first so each beat really asks the file system.
    private func currentMtime(of url: URL) -> Date? {
        var url = url
        url.removeAllCachedResourceValues()
        return (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    private func currentMtimes() -> [URL: Date] {
        Dictionary(uniqueKeysWithValues: watchPaths.compactMap { url in currentMtime(of: url).map { (url, $0) } })
    }

    /// One beat: a `stat` per store file, and a read only for the first beat (to prime `live`)
    /// or a beat that found a moved mtime.
    func drain() async {
        guard !stopped else { return }
        let current = currentMtimes()
        guard !primed || current.contains(where: { mtimes[$0.key] != $0.value }) else { return }
        if let retryAt, now() < retryAt {
            // Waiting out a failure: only a store that moved since it ends the wait early.
            guard current.contains(where: { failedAt[$0.key] != $0.value }) else { return }
            failures = 0
            self.retryAt = nil
        }
        if isReading {
            dirty = true
            return
        }
        isReading = true
        defer { isReading = false }
        repeat {
            dirty = false
            let before = (mtimes, primed)
            primed = true
            // The baseline is taken BEFORE the read, as `FlywheelWatcher.repollNow` does: a write
            // landing during the read then leaves a newer mtime than the cache, so the next beat
            // reads again rather than folding it into "already seen".
            mtimes.merge(currentMtimes()) { $1 }
            // A failed read gives the baseline back, so the store still reads as changed and the
            // read is tried again once the backoff is up.
            guard let snapshot = try? await read() else {
                failedAt = mtimes
                (mtimes, primed) = before
                failures += 1
                retryAt = now().addingTimeInterval(min(Self.firstRetry * pow(2, Double(failures - 1)), Self.longestRetry))
                continue
            }
            failures = 0
            retryAt = nil
            guard !stopped else { continue }
            graph = snapshot
            let edges = snapshot.edges.filter { ids.contains($0.dependent) || ids.contains($0.dependency) }
            // What a watched task waits on is watched even when the release never named it: a need
            // the swarm files mid-run, or a task outside the intake (an external gate, say) that
            // someone made it depend on. Its status is what says whether the task can run; the ids
            // ride on the task's snapshot as `blockedBy`.
            var waitsOn: [String: [String]] = [:]
            for edge in edges where ids.contains(edge.dependent) { waitsOn[edge.dependent, default: []].append(edge.dependency) }
            let dependencyIDs = Set(waitsOn.values.joined())
            var next = snapshot.beads.filter { ids.contains($0.key) || dependencyIDs.contains($0.key) }
            for (id, deps) in waitsOn { next[id]?.blockedBy = deps.sorted() }
            if !loaded || next != live { live = next }
            if edges != liveEdges { liveEdges = edges }
            if !loaded || feed.live != next || feed.edges != edges { feed = Feed(live: next, edges: edges) }
            loaded = true
        } while dirty && !stopped
    }
}
