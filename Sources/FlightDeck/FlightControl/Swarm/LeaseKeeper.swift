import FleetKit
import Foundation
import IntakeKit
import OSLog

/// What is kept for one claim: the counts, and whether its stall is showing and was alerted.
struct LeaseEntry: Codable, Equatable {
    var state: LeaseState
    /// Why the agent shows Stalled; nil while it does not.
    var stalled: String?
    /// The person was told about this stall. Cleared when the stall ends, so the next one alerts.
    var alerted = false

    init(task: String) { state = LeaseState(task: task) }
}

/// `leases.json` (`{"v":1,"leases":{…}}`) beside `swarms.json`, keyed by tab. Dates keep their full
/// precision: `.iso8601` drops the fraction of a second, and a restored transcript date that
/// differs from the file's reads as output.
final class LeaseStore {
    static let fileVersion = 1
    private static let logger = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "swarm")

    private struct File: Codable { var v: Int; var leases: [String: LeaseEntry] }
    private struct Version: Decodable { var v: Int }

    let root: URL
    var fileURL: URL { root.appendingPathComponent("leases.json") }

    init(root: URL) { self.root = root }

    /// Empty on a missing or unreadable file: every clock starts again, which takes nothing from
    /// anyone. A file that does not decode, or that a newer build wrote, is moved aside first.
    func load() -> [UUID: LeaseEntry] {
        guard let data = try? Data(contentsOf: fileURL) else { return [:] }
        if let version = try? JSONDecoder().decode(Version.self, from: data), version.v > Self.fileVersion {
            moveAside(as: "v\(version.v)", reason: "was written by a newer Flight Deck (v\(version.v))")
            return [:]
        }
        guard let file = try? JSONDecoder().decode(File.self, from: data) else {
            moveAside(as: "corrupt", reason: "did not decode")
            return [:]
        }
        return Dictionary(file.leases.compactMap { key, entry in UUID(uuidString: key).map { ($0, entry) } },
                          uniquingKeysWith: { first, _ in first })
    }

    func save(_ entries: [UUID: LeaseEntry]) {
        let file = File(v: Self.fileVersion, leases: Dictionary(uniqueKeysWithValues: entries.map { ($0.key.uuidString, $0.value) }))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try encoder.encode(file).write(to: fileURL, options: .atomic)
        } catch {
            Self.logger.error("could not save leases.json: \(String(describing: error), privacy: .public)")
        }
    }

    private func moveAside(as tag: String, reason: String) {
        let aside = root.appendingPathComponent("leases.json.\(tag)-\(Int(Date().timeIntervalSince1970))")
        do {
            try FileManager.default.moveItem(at: fileURL, to: aside)
            Self.logger.error("leases.json \(reason, privacy: .public); moved to \(aside.lastPathComponent, privacy: .public)")
        } catch {
            Self.logger.error("leases.json \(reason, privacy: .public) and could not be moved aside: \(String(describing: error), privacy: .public)")
        }
    }
}

/// Watches every swarm agent that holds a task (`AgentLeasePolicy`): nudges a silent one, shows it
/// Stalled and alerts once, and at last returns its task. Because this takes work from an agent,
/// a reading that may be wrong changes nothing:
/// - nothing is counted for `warmUp` after launch, and one step counts at most a minute, so a
///   relaunch or a sleeping Mac expires nobody;
/// - the grace of a closed tab or an ended process neither alerts nor shows Stalled;
/// - the lease is read again just before its task is returned (`isDue`).
@MainActor
final class LeaseKeeper {
    static let period: TimeInterval = 20
    static let warmUp: TimeInterval = 120
    static let saveEvery: TimeInterval = 60

    /// One agent's hold on one task.
    struct Leased: Equatable { var session: UUID; var swarm: UUID; var project: String; var task: String; var agentName: String }

    struct Inputs {
        var leased: () -> [Leased]
        var reading: (Leased) -> LeaseReading
        var nudge: (Leased) -> Void
        /// The reason, in words for the person reading it.
        var alert: (Leased, String) -> Void
        var reclaim: (Leased, String) async -> Void
    }

    private let inputs: Inputs
    private let store: LeaseStore
    private let now: () -> Date
    private let startedAt: Date
    private var entries: [UUID: LeaseEntry]
    private var saved: [UUID: LeaseEntry]
    private var verdicts: [UUID: LeaseVerdict] = [:]
    private var lastTick: Date?
    private var lastSave = Date.distantPast
    private var isTicking = false

    init(inputs: Inputs, store: LeaseStore, clock: WatchClock?, now: @escaping () -> Date = Date.init) {
        self.inputs = inputs; self.store = store; self.now = now
        startedAt = now()
        entries = store.load()
        saved = entries
        clock?.add(self) { [weak self] in self?.clockTick() }
    }

    /// `.working` agents with a task, in every swarm not stopped. A swarm with no intake counts too.
    static func leased(in records: [SwarmRecord]) -> [Leased] {
        records.filter { $0.state != .stopped }.flatMap { record in
            record.agents.compactMap { agent in
                guard agent.state == .working, let task = agent.task else { return nil }
                return Leased(session: agent.session, swarm: record.id, project: record.project, task: task, agentName: agent.agentName)
            }
        }
    }

    func clockTick() {
        // A clock set back must not stop the ticks until it catches up.
        if let lastTick, (0..<Self.period).contains(now().timeIntervalSince(lastTick)) { return }
        guard !isTicking else { return }
        Task { [weak self] in await self?.tick() }
    }

    /// One look at every lease. Never re-entered: a tick still returning a task is not overlapped.
    func tick() async {
        guard !isTicking else { return }
        isTicking = true
        defer { isTicking = false }
        let at = now()
        let elapsed = lastTick.map { at.timeIntervalSince($0) } ?? 0
        lastTick = at
        // Read in the warm-up too: a reading is what notes that an agent's process was seen alive.
        let readings = inputs.leased().map { ($0, inputs.reading($0)) }
        let warmedUp = at.timeIntervalSince(startedAt) - Self.warmUp
        guard warmedUp >= 0 else { return }

        var next: [UUID: LeaseEntry] = [:]
        var nextVerdicts: [UUID: LeaseVerdict] = [:]
        var nudges: [Leased] = [], alerts: [(Leased, String)] = [], due: [(Leased, String)] = []
        for (lease, reading) in readings where next[lease.session] == nil {
            var entry = entries[lease.session].flatMap { $0.state.task == lease.task ? $0 : nil } ?? LeaseEntry(task: lease.task)
            let verdict = AgentLeasePolicy.step(&entry.state, reading, elapsed: min(elapsed, warmedUp))
            switch verdict {
            case .live, .nudge:
                entry.stalled = nil
                entry.alerted = false
                if verdict == .nudge { nudges.append(lease) }
            case .stalled(let why):
                // Still in the grace of a closed tab or an ended process: one bad reading must not
                // reach the person, and a stalled agent puts its intake in their attention.
                guard entry.state.gone == 0 else { break }
                entry.stalled = why
                if !entry.alerted { alerts.append((lease, why)); entry.alerted = true }
            case .reclaim(let why):
                entry.stalled = why
                // A closed tab was closed by the person.
                if !entry.alerted, reading.tabExists { alerts.append((lease, why)); entry.alerted = true }
                due.append((lease, why))
            }
            next[lease.session] = entry
            nextVerdicts[lease.session] = verdict
        }
        entries = next
        // Saved before anything is sent, so a crash does not send it again.
        if nextVerdicts != verdicts || (entries != saved && abs(at.timeIntervalSince(lastSave)) >= Self.saveEvery) {
            store.save(entries)
            saved = entries
            lastSave = at
        }
        verdicts = nextVerdicts
        nudges.forEach(inputs.nudge)
        alerts.forEach { inputs.alert($0.0, $0.1) }
        for (lease, why) in due where isDue(lease) { await inputs.reclaim(lease, why) }
    }

    /// Whether the agent, read again now, would still lose this task. Asked after every wait on the
    /// way to returning it: an agent that started working in between keeps its task.
    func isDue(_ lease: Leased) -> Bool {
        guard inputs.leased().contains(lease), var state = entries[lease.session]?.state, state.task == lease.task else { return false }
        if case .reclaim = AgentLeasePolicy.step(&state, inputs.reading(lease), elapsed: 0) { return true }
        return false
    }

    /// Live when the session holds no lease.
    func health(_ session: UUID) -> HolderHealth {
        entries[session]?.stalled.map(HolderHealth.stalled) ?? .live
    }
}

extension LeaseKeeper {
    /// The app's keeper: readings from the store's tabs, a task returned through its swarm's controller.
    static func live(swarm: SwarmService, store: SessionStore, usage: UsageService, clock: WatchClock?,
                     now: @escaping () -> Date) -> LeaseKeeper {
        let reader = LeaseReader(swarm: swarm, store: store, usage: usage, now: now)
        weak var keeper: LeaseKeeper?
        let built = LeaseKeeper(
            inputs: Inputs(
                leased: { reader.leased() },
                reading: { reader.reading($0) },
                nudge: { [weak swarm] lease in _ = swarm?.sendText(nudgeText(task: lease.task), lease.session) },
                alert: { [weak store] lease, why in
                    store?.notifier?.notify(sessionID: lease.session, title: "\(lease.agentName) stopped making progress",
                                            subtitle: URL(fileURLWithPath: lease.project).lastPathComponent,
                                            body: "Task \(lease.task): \(why).")
                },
                reclaim: { [weak swarm] lease, why in
                    await swarm?.controller(id: lease.swarm)?.reclaim(session: lease.session, reason: why, left: [],
                                                                      stillDue: { keeper?.isDue(lease) ?? false })
                }),
            store: LeaseStore(root: swarm.store.root), clock: clock, now: now)
        keeper = built
        return built
    }

    static func nudgeText(task: String) -> String {
        "Flight Deck: you hold task \(task) and have been quiet for 15 minutes. Carry on. If you are done, commit and run `br close \(task)`. If you are stuck, write one line that starts with BLOCKED:."
    }
}

/// Reads an agent's tab, process, account and transcript for its lease.
@MainActor
final class LeaseReader {
    /// How long a rate limit with no known reset time exempts an agent.
    static let limitBackoff: TimeInterval = 5 * 3_600

    private weak var swarm: SwarmService?
    private weak var store: SessionStore?
    private let usage: UsageService
    private let now: () -> Date
    /// Tabs that had a status in this run of the app.
    private var seenAlive: Set<UUID> = []
    /// Tab → when its account's limit stops exempting it; kept for as long as the limit shows.
    private var limitedUntil: [UUID: Date] = [:]

    init(swarm: SwarmService, store: SessionStore, usage: UsageService, now: @escaping () -> Date) {
        self.swarm = swarm; self.store = store; self.usage = usage; self.now = now
    }

    func leased() -> [LeaseKeeper.Leased] {
        guard let swarm else { return [] }
        let leased = LeaseKeeper.leased(in: swarm.allRecords)
        // After a relaunch, what an idle agent said it is blocked on is read from its transcript
        // only when someone asks. Ask, or a blocked agent reads as a silent one.
        for project in Set(leased.map(\.project)) { _ = swarm.blockers(project: project) }
        return leased
    }

    func reading(_ lease: LeaseKeeper.Leased) -> LeaseReading {
        guard let swarm, let store else {
            return LeaseReading(tabExists: true, processDead: false, working: false, atDialog: false, exempt: true, transcriptAt: nil)
        }
        let id = lease.session
        let status = store.status(for: id)
        if status != nil { seenAlive.insert(id) }
        let exists = store.sessionExists(id)
        // Only claude's status goes away with its process, and after a relaunch one not seen yet
        // may still be starting.
        let dead = exists && status == nil && store.session(for: id)?.agent == .claude && seenAlive.contains(id)
        let transcriptAt = swarm.transcriptURL(id).flatMap(Self.modified)
        // A tab that shows neither a status nor a transcript says nothing about its agent.
        let blind = exists && !dead && status == nil && transcriptAt == nil
        let limited = isLimited(lease)
        let exempt = blind || limited || swarm.signals[id]?.blocked != nil
            || swarm.isHandingOff(project: lease.project, task: lease.task)
        return LeaseReading(tabExists: exists, processDead: dead, working: store.isAgentWorking(id),
                            atDialog: status?.activity == .waiting, exempt: exempt, transcriptAt: transcriptAt)
    }

    /// The tab stopped on a rate limit, or its account is over its hard limit, and the limit has
    /// not reset yet.
    private func isLimited(_ lease: LeaseKeeper.Leased) -> Bool {
        let id = lease.session
        let account = store?.session(for: id)?.accountID ?? swarm?.record(id: lease.swarm)?.agent(id)?.lease?.account.id
        let error = store?.apiErrors[id]
        let refused = error.map { RateLimitClassifier.isRateLimit(status: $0.status, kind: $0.kind) } ?? false
        guard refused || account.map(usage.isOverHard(account:)) ?? false else {
            limitedUntil[id] = nil
            return false
        }
        let at = now()
        var until = limitedUntil[id] ?? at.addingTimeInterval(Self.limitBackoff)
        if let reset = account.flatMap(resetsAt), reset > at { until = reset }
        limitedUntil[id] = until
        return at < until
    }

    /// When the account's limit resets, if the vendor said. A refusal that named no time only has
    /// the ledger's own guess, which is not a reset.
    private func resetsAt(_ account: UUID) -> Date? {
        let ledger = usage.ledger
        if let refusal = ledger.rejection(account: account), now() < refusal.expiry { return refusal.until }
        return ledger.allPools.filter { $0.kind == .hosted && $0.accounts.contains(account) }
            .flatMap { ledger.headroom(pool: $0.id) }
            .filter { $0.account.id == account && $0.state == .overHard }
            .compactMap(\.resetsAt).max()
    }

    private static func modified(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }
}
