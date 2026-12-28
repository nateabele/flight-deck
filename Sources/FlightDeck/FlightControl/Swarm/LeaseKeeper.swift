import FleetKit
import Foundation
import IntakeKit
import OSLog

/// What is kept for one claim: the counts, and whether its stall is showing and was alerted.
struct LeaseEntry: Codable, Equatable {
    struct Stall: Codable, Equatable { var why: String; var alerts: Bool }

    var state: LeaseState
    /// Why the agent shows Stalled; nil while it does not.
    var stall: Stall?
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
///   relaunch, a sleeping Mac or a clock that jumps expires nobody;
/// - silence takes a task only well after a nudge that was really typed at the agent;
/// - the grace of a closed tab or an ended process neither alerts nor shows Stalled;
/// - the lease is read again just before its task is returned (`isDue`).
@MainActor
final class LeaseKeeper {
    static let period: TimeInterval = 20
    static let warmUp: TimeInterval = 120
    static let saveEvery: TimeInterval = 60
    /// How long a nudge may wait to be typed while the display is asleep. The tab it waits for can
    /// freeze meanwhile, and waking that tab would light the display.
    static let displayAsleepWait: TimeInterval = 5
    static let nudgeRetry: TimeInterval = 900

    /// One agent's hold on one task.
    struct Leased: Equatable { var session: UUID; var swarm: UUID; var project: String; var task: String; var agentName: String }

    struct Inputs {
        var leased: () -> [Leased]
        var reading: (Leased) -> LeaseReading
        /// Queues the nudge at the agent's prompt; its token, or nil when the tab did not take it.
        var nudge: (Leased) -> UUID?
        /// Whether the tab's prompt with that token still waits to be typed.
        var isQueued: (_ session: UUID, _ token: UUID) -> Bool = { _, _ in false }
        /// Whether that prompt is already on its way to the agent, its result not in yet.
        var isSending: (_ session: UUID, _ token: UUID) -> Bool = { _, _ in false }
        var withdraw: (_ session: UUID, _ token: UUID) -> Void = { _, _ in }
        var displayAsleep: () -> Bool = { false }
        /// The reason, in words for the person reading it.
        var alert: (Leased, String) -> Void
        var reclaim: (Leased, String) async -> Void
    }

    /// A nudge that waits to be typed. Nothing is counted for it until it has been.
    private struct Nudge { let lease: Leased; let token: UUID; let at: Date }

    private let inputs: Inputs
    private let store: LeaseStore
    private let now: () -> Date
    private var entries: [UUID: LeaseEntry]
    private var saved: [UUID: LeaseEntry]
    private var verdicts: [UUID: LeaseVerdict] = [:]
    private var nudges: [UUID: Nudge] = [:]
    /// Tab → the task of its last nudge that did not arrive, and `ran` at the time. The next one waits
    /// `nudgeRetry`: every try uses one of the few prompt tokens the tab remembers.
    private var missed: [UUID: (task: String, at: TimeInterval)] = [:]
    /// Tasks being returned, each on its own, so one br that hangs holds up nobody else's lease.
    private var reclaims: [UUID: Task<Void, Never>] = [:]
    private var lastTick: Date?
    private var lastSave = Date.distantPast
    /// Seconds counted in this run, for the warm-up.
    private var ran: TimeInterval = 0

    init(inputs: Inputs, store: LeaseStore, clock: WatchClock?, now: @escaping () -> Date = Date.init) {
        self.inputs = inputs; self.store = store; self.now = now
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
        checkNudges()
        // A clock set back must not stop the ticks until it catches up.
        if let lastTick, (0..<Self.period).contains(now().timeIntervalSince(lastTick)) { return }
        tick()
    }

    /// One look at every lease.
    func tick() {
        checkNudges()
        let at = now()
        let elapsed = min(max(lastTick.map { at.timeIntervalSince($0) } ?? 0, 0), AgentLeasePolicy.maxStep)
        lastTick = at
        let before = ran
        ran += elapsed
        // Read in the warm-up too: asking is what notes an agent's activity, and what has a relaunch
        // read the block its agent last declared, before anything is counted against it.
        let readings = inputs.leased().map { ($0, inputs.reading($0)) }
        guard ran >= Self.warmUp else { return }

        var next: [UUID: LeaseEntry] = [:]
        var nextVerdicts: [UUID: LeaseVerdict] = [:]
        var silent: [Leased] = [], alerts: [(Leased, String)] = [], due: [(Leased, String)] = []
        for (lease, reading) in readings where next[lease.session] == nil {
            var entry = entries[lease.session].flatMap { $0.state.task == lease.task ? $0 : nil } ?? LeaseEntry(task: lease.task)
            let verdict = AgentLeasePolicy.step(&entry.state, reading, elapsed: ran - max(before, Self.warmUp))
            func alertOnce(_ why: String) {
                guard !entry.alerted else { return }
                alerts.append((lease, why))
                entry.alerted = true
            }
            switch verdict {
            case .live:
                entry.stall = nil
                entry.alerted = false
            case .grace:
                // One bad reading must not reach the person, and a stalled agent puts its intake in
                // their attention. Whatever showed before still shows.
                break
            case .stalled(let why, let alert):
                entry.stall = LeaseEntry.Stall(why: why, alerts: alert)
                if alert { alertOnce(why) }
            case .reclaim(let why):
                entry.stall = LeaseEntry.Stall(why: why, alerts: true)
                // A closed tab was closed by the person.
                if reading.tabExists { alertOnce(why) }
                due.append((lease, why))
            }
            if AgentLeasePolicy.nudgeDue(entry.state, reading) { silent.append(lease) }
            next[lease.session] = entry
            nextVerdicts[lease.session] = verdict
        }
        entries = next
        // Saved before anyone is told, so a crash does not tell them again.
        if nextVerdicts != verdicts || (entries != saved && abs(at.timeIntervalSince(lastSave)) >= Self.saveEvery) { save() }
        verdicts = nextVerdicts

        // An agent that wrote something is not quiet any more, even if it was never seen working.
        let quiet = Set(silent.map(\.session))
        for session in nudges.keys where !quiet.contains(session) { withdrawNudge(session) }
        missed = missed.filter { next[$0.key]?.state.task == $0.value.task }
        for lease in silent where nudges[lease.session] == nil {
            if let missed = missed[lease.session], ran - missed.at < Self.nudgeRetry { continue }
            guard let token = inputs.nudge(lease) else { continue }
            nudges[lease.session] = Nudge(lease: lease, token: token, at: at)
        }
        checkNudges()
        alerts.forEach { inputs.alert($0.0, $0.1) }
        for (lease, why) in due where reclaims[lease.session] == nil { startReclaim(lease, why) }
    }

    /// Looks at every nudge that waits to be typed: counts one that was, and takes back one its agent
    /// should not get any more. `started` has just begun a turn. One already on its way is left for its
    /// result: the turn that began may be the one it started, as codex and OpenCode report.
    func checkNudges(started: UUID? = nil) {
        guard !nudges.isEmpty else { return }
        let leased = inputs.leased()
        for (session, nudge) in nudges {
            let held = leased.contains(nudge.lease)
            let age = now().timeIntervalSince(nudge.at)
            if inputs.isQueued(session, nudge.token) {
                if inputs.isSending(session, nudge.token) { continue }
                let wanted = held && session != started && inputs.reading(nudge.lease).takesNudge
                if !wanted || (inputs.displayAsleep() && age >= Self.displayAsleepWait) { withdrawNudge(session) }
            } else {
                nudges[session] = nil
                // It left the queue, so it was typed, unless the queue gave up on it or lost its tab.
                guard held, age < SessionStore.phonePromptWindow, inputs.reading(nudge.lease).tabExists,
                      entries[session]?.state.task == nudge.lease.task else {
                    missed[session] = (nudge.lease.task, ran)
                    continue
                }
                entries[session].map { var entry = $0; AgentLeasePolicy.nudgeDelivered(&entry.state); entries[session] = entry }
                save()
            }
        }
    }

    private func withdrawNudge(_ session: UUID) {
        guard let nudge = nudges[session], !inputs.isSending(session, nudge.token) else { return }
        nudges[session] = nil
        missed[session] = (nudge.lease.task, ran)
        inputs.withdraw(session, nudge.token)
    }

    private func startReclaim(_ lease: Leased, _ why: String) {
        reclaims[lease.session] = Task { [weak self] in
            if let self, self.isDue(lease) { await self.inputs.reclaim(lease, why) }
            self?.reclaims[lease.session] = nil
        }
    }

    /// Waits for every task being returned.
    func settle() async {
        while let next = reclaims.values.first { await next.value }
    }

    private func save() {
        store.save(entries)
        saved = entries
        lastSave = now()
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
        entries[session]?.stall.map { .stalled($0.why, alerts: $0.alerts) } ?? .live
    }
}

extension LeaseKeeper {
#if canImport(AppKit)
    /// The app's keeper: readings from the store's tabs, a task returned through its swarm's controller.
    static func live(swarm: SwarmService, store: SessionStore, usage: UsageService, clock: WatchClock?,
                     now: @escaping () -> Date) -> LeaseKeeper {
        let reader = LeaseReader(swarm: swarm, store: store, usage: usage, now: now)
        weak var keeper: LeaseKeeper?
        let built = LeaseKeeper(
            inputs: Inputs(
                leased: { reader.leased() },
                reading: { reader.reading($0) },
                nudge: { [weak store] lease in
                    // Typing at a frozen tab wakes it, so one that cannot be woken is left alone.
                    guard let store, store.canReach(lease.session) else { return nil }
                    let token = UUID()
                    switch store.submitPrompt(nudgeText(task: lease.task), token: token, to: lease.session) {
                    case .sent, .queued, .duplicate: return token
                    case .rejected, .unknownSession, .unsupportedAgent, .notRunning: return nil
                    }
                },
                isQueued: { [weak store] session, token in store?.isPromptQueued(token, for: session) ?? false },
                isSending: { [weak store] session, token in store?.isPromptSending(token, for: session) ?? false },
                withdraw: { [weak store] session, token in store?.withdrawQueuedPrompt(token, from: session) },
                displayAsleep: { [weak store] in store?.canCreateTerminal == false },
                alert: { [weak store] lease, why in
                    store?.notifier?.notify(sessionID: lease.session, title: "\(lease.agentName) stopped making progress",
                                            subtitle: URL(fileURLWithPath: lease.project).lastPathComponent,
                                            body: "Task \(lease.task): \(why).")
                },
                reclaim: { [weak swarm] lease, why in
                    await swarm?.controller(id: lease.swarm)?.reclaim(session: lease.session, reason: why,
                                                                      stillDue: { keeper?.isDue(lease) ?? false })
                }),
            store: LeaseStore(root: swarm.store.root), clock: clock, now: now)
        keeper = built
        // At once, not at the next tick: a waiting nudge can be typed in the moment after either.
        swarm.onAgentBusy = { [weak built] session in
            reader.sawActivity(session)
            built?.checkNudges(started: session)
        }
        swarm.onRecordsChanged = { [weak built] in built?.checkNudges() }
        return built
    }
#endif

    /// How everything Flight Deck types at a swarm's agent by itself starts: this nudge, and the wakes of
    /// `WorkWait`. Guided mode tells them from a message of the person's by this.
    nonisolated static let ownPrefix = "Flight Deck: "

    static func nudgeText(task: String) -> String {
        "\(ownPrefix)you hold task \(task) and have been quiet for 15 minutes. Carry on. If you are done, commit and run `br close \(task)`. If you wait for other work, write one line that starts with WAITING: and names its task. If you need a person, write one that starts with BLOCKED:."
    }
}

#if canImport(AppKit)
/// Reads an agent's tab, process, account and transcript for its lease.
@MainActor
final class LeaseReader {
    /// How long a rate limit with no known reset time exempts an agent.
    static let limitBackoff: TimeInterval = 5 * 3_600

    private weak var swarm: SwarmService?
    private weak var store: SessionStore?
    private weak var host: SwarmHost?
    private let usage: UsageService
    private let now: () -> Date
    /// Tabs seen doing something in this run of the app.
    private var active: Set<UUID> = []
    /// Tab → when its account's limit resets, or stops counting if nobody said when it resets; kept
    /// for as long as the limit shows.
    private var limits: [UUID: (until: Date, known: Bool)] = [:]

    /// `host` is the store unless a test stands in for it.
    init(swarm: SwarmService, store: SessionStore, host: SwarmHost? = nil, usage: UsageService, now: @escaping () -> Date) {
        self.swarm = swarm; self.store = store; self.host = host ?? store; self.usage = usage; self.now = now
    }

    func sawActivity(_ session: UUID) { active.insert(session) }

    func leased() -> [LeaseKeeper.Leased] {
        guard let swarm else { return [] }
        let leased = LeaseKeeper.leased(in: swarm.allRecords)
        // After a relaunch, what an idle agent said it is blocked on is read from its transcript
        // only when someone asks. Ask, or a blocked agent reads as a silent one.
        for project in Set(leased.map(\.project)) { _ = swarm.blockers(project: project) }
        return leased
    }

    func reading(_ lease: LeaseKeeper.Leased) -> LeaseReading {
        guard let swarm, let store, let host else {
            return LeaseReading(tabExists: true, processDead: false, working: false, atDialog: false, exempt: true, transcriptAt: nil)
        }
        let id = lease.session
        let status = store.status(for: id)
        switch status?.activity {
        case .busy?, .waiting?: active.insert(id)
        case .idle?: break
        case nil: active.remove(id)
        }
        let exists = store.sessionExists(id)
        // With no status nothing is known. And an agent that reports only its turns (codex) is taken
        // for idle when the app starts, whatever it is doing, until it is seen to do something.
        let known = status != nil && (store.session(for: id)?.agent.hasStatusRegistry == true || active.contains(id))
        let limit = limited(lease)
        // Asked whether or not it has a status: only an agent that was seen running can be seen to have ended.
        let dead = exists && host.agentProcessEnded(id) && status == nil
        // Nobody is left to take the answer a blocked agent waits for.
        let blocked = swarm.signals[id]?.blocked != nil && !dead
        let transcript = swarm.transcriptURL(id)
        return LeaseReading(tabExists: exists, processDead: dead,
                            working: store.isAgentWorking(id), atDialog: status?.activity == .waiting,
                            exempt: blocked || swarm.isHandingOff(project: lease.project, task: lease.task),
                            transcriptAt: transcript.flatMap(Self.modified),
                            reachable: known && host.canReach(id), limited: limit,
                            failing: store.apiErrors[id].map { !Self.isRateLimit($0) } ?? false,
                            readable: transcript != nil && store.session(for: id).map { AgentOutputScan.reads($0.agent) } ?? false)
    }

    /// Why the agent has no usage left: its tab stopped on a rate limit, or its account is over its
    /// hard limit, and the limit has not reset yet.
    private func limited(_ lease: LeaseKeeper.Leased) -> String? {
        let id = lease.session
        let account = store?.session(for: id)?.accountID ?? swarm?.record(id: lease.swarm)?.agent(id)?.lease?.account.id
        let refused = store?.apiErrors[id].map(Self.isRateLimit) ?? false
        guard refused || account.map(usage.isOverHard(account:)) ?? false else {
            limits[id] = nil
            return nil
        }
        let at = now()
        var limit = limits[id] ?? (at.addingTimeInterval(Self.limitBackoff), false)
        if let reset = account.flatMap(resetsAt), reset > at { limit = (reset, true) }
        limits[id] = limit
        guard at < limit.until else { return nil }
        return limit.known ? "out of usage until \(Self.clock(limit.until, now: at))" : "out of usage"
    }

    private static func isRateLimit(_ error: SessionAPIError) -> Bool {
        RateLimitClassifier.isRateLimit(status: error.status, kind: error.kind)
    }

    /// "3:40 PM", with the day when it is not today.
    static func clock(_ date: Date, now: Date) -> String {
        Calendar.current.isDate(date, inSameDayAs: now)
            ? date.formatted(.dateTime.hour().minute())
            : date.formatted(.dateTime.weekday().month().day().hour().minute())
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
#endif
