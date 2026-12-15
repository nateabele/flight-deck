import FleetKit
import IntakeKit
import SwiftUI

struct SwarmSessionAnnotation: Equatable {
    /// `fd-3x9 · snapshot-tests` (spec §6).
    var taskChip: String?
    var contested: Bool
    /// The account's worst-window utilization, only once it is past soft.
    var meter: Double?
    /// The leased account, so the row can ask `MeterFormatter` for the real meter. The Double above
    /// only decides whether there is anything to draw.
    var meterAccount: UUID? = nil
    /// waiting / done <task> / returned / handed off → / a failure note.
    var marker: String?
    var lastActive: String?
}

struct SwarmHeaderSummary: Equatable {
    var text: String
    var banner: String?
    var state: SwarmState
    /// The "N needs waiting" segment of `text`, when there is one: the sidebar chip makes it the
    /// click that opens the project's Needs popover.
    var needsSegment: String? = nil
    /// A parked (idle) swarm can be paused too, as on the phone: a hand pause of it sticks, where
    /// left idle the reconciler wakes it when its work comes back.
    var canPause: Bool { state == .running || state == .draining || state == .idle }
    var canResume: Bool {
        switch state {
        case .paused, .draining: true
        case .idle: false      // parked on a gate: it wakes on its own
        case .running, .stopped: false
        }
    }
    /// The header chip shows the banner when there is one — it is what needs the human.
    var chipText: String { banner ?? text }
}

/// Pure builders for every swarm annotation. Views below only render their output.
enum SwarmAnnotations {
    static func activeAgo(_ date: Date?, now: Date) -> String? {
        guard let date else { return nil }
        let minutes = Int(now.timeIntervalSince(date) / 60)
        return minutes <= 0 ? "active just now" : "active \(minutes) min ago"
    }

    static func session(_ agent: SwarmAgentRecord, headroom: AccountHeadroom?, contested: Bool,
                        lastActive: Date?, now: Date) -> SwarmSessionAnnotation {
        let marker: String?
        switch agent.state {
        case .working: marker = nil
        case .starting: marker = "starting"
        case .idle: marker = agent.marker ?? agent.lastTask.map { "done \($0)" } ?? "waiting"
        case .handedOff: marker = "handed off →"
        case .done:
            // An agent released on a need (spec §6) keeps its tab so its transcript can be read.
            if let note = agent.marker, note.hasPrefix("blocked on ") { marker = "released: \(note)" }
            else if agent.wasReturned { marker = "returned" }
            else { marker = agent.marker == "tab closed" ? nil : "done" }
        }
        let meter: Double?
        switch headroom?.state {
        case .overSoft?, .overHard?: meter = headroom?.worstUtilization ?? 1
        default: meter = nil
        }
        return SwarmSessionAnnotation(
            taskChip: agent.task.map { "\($0) · \(agent.block.block.kind)" },
            contested: contested, meter: meter, meterAccount: agent.lease?.account.id, marker: marker,
            lastActive: activeAgo(lastActive, now: now))
    }

    static let integrator = SwarmSessionAnnotation(taskChip: "Integrator", contested: false, meter: nil, marker: nil, lastActive: nil)

    /// "2 needs waiting", "1 need waiting": the swarm header's and the intake row's chip text.
    static func needsWaitingText(_ n: Int) -> String { n == 1 ? "1 need waiting" : "\(n) needs waiting" }

    /// `eta` is the intake swarm's snapshot (`ETACoordinator.snapshots`), when it has one. `showsHold` is false
    /// where the hold has a line of its own.
    static func header(_ record: SwarmRecord, contested: Int, eta: ETASnapshot? = nil, needsWaiting: Int = 0,
                       showsHold: Bool = true) -> SwarmHeaderSummary {
        let counts = "\(record.slotsUsed)/\(record.cap)"
        let stalled = record.stalledOn
        var parts = [record.state == .running ? "swarm \(counts)" : "swarm \(record.state.rawValue) · \(counts)"]
        if let first = stalled.first {
            parts = ["swarm stalled on \(first)\(stalled.count > 1 ? " and \(stalled.count - 1) more" : "") · \(counts)"]
        }
        if showsHold, let hold = record.hold { parts.append(hold.reason) }
        if !record.waiting.isEmpty { parts.append("\(record.waiting.count) waiting") }
        if record.blockedCount > 0 { parts.append("\(record.blockedCount) waiting on you") }
        let needsSegment = needsWaiting > 0 ? needsWaitingText(needsWaiting) : nil
        if let needsSegment { parts.append(needsSegment) }
        if contested > 0 { parts.append("\(contested) contested") }
        if let eta {
            // Every task done is no time left, not "~5m left".
            if eta.result.makespan > 0 { parts.append("\(ETAFormat.duration(eta.result.makespan)) left") }
            if let wave = eta.progress.displayIndex { parts.append("wave \(wave) of \(eta.progress.displayCount)") }
        }
        return SwarmHeaderSummary(text: parts.joined(separator: " · "), banner: record.banner, state: record.state,
                                  needsSegment: needsSegment)
    }

    /// The project's line for all its swarms: one swarm's own header text, or "2 swarms · 7/12 agents"
    /// (agents in slots over the summed caps) for several. Empty for none.
    static func projectSummary(_ headers: [(record: SwarmRecord, header: SwarmHeaderSummary)]) -> String {
        guard headers.count > 1 else { return headers.first?.header.text ?? "" }
        let active = headers.reduce(0) { $0 + $1.record.slotsUsed }
        let cap = headers.reduce(0) { $0 + $1.record.cap }
        return "\(headers.count) swarms · \(active)/\(cap) agents"
    }
}

/// What the project header shows for every live swarm in the project: one swarm's own header, or
/// the sum of several (`SwarmAnnotations.projectSummary`).
struct ProjectSwarmHeader {
    let headers: [(record: SwarmRecord, header: SwarmHeaderSummary)]
    /// The chip and menu summary. With one swarm this is that swarm's header unchanged.
    let summary: SwarmHeaderSummary

    init?(_ headers: [(record: SwarmRecord, header: SwarmHeaderSummary)]) {
        guard let first = headers.first else { return nil }
        self.headers = headers
        if headers.count == 1 {
            summary = first.header
        } else {
            let needs = headers.lazy.compactMap(\.header.needsSegment).first
            let states = headers.map(\.header.state)
            let state = [SwarmState.running, .draining, .paused, .idle].first { states.contains($0) } ?? first.header.state
            summary = SwarmHeaderSummary(
                text: SwarmAnnotations.projectSummary(headers) + (needs.map { " · \($0)" } ?? ""),
                banner: headers.lazy.compactMap(\.header.banner).first, state: state, needsSegment: needs)
        }
    }

    var count: Int { headers.count }
    /// Several swarms: the menu says "All Swarms" and acts on the project.
    var isSeveral: Bool { headers.count > 1 }
    var canPause: Bool { headers.contains { $0.header.canPause } }
    var canResume: Bool { headers.contains { $0.header.canResume } }
    var canDrain: Bool { headers.contains { $0.header.state == .running || $0.header.state == .paused } }
}

extension SwarmService {
    func agentRecord(_ session: UUID) -> (SwarmRecord, SwarmAgentRecord)? {
        for record in allRecords {
            if let agent = record.agent(session) { return (record, agent) }
        }
        return nil
    }

    /// Whether the tab is an agent at work on a task, in a swarm that is not stopped. False while the
    /// task is being handed to another agent.
    func holdsTask(_ session: UUID) -> Bool {
        guard let (record, agent) = agentRecord(session), record.state != .stopped, agent.state == .working,
              let task = agent.task else { return false }
        return !isHandingOff(project: record.project, task: task)
    }

    /// An agent with no task, while its swarm is not stopped: it finished or lost its last one. It may go
    /// on editing, so it can still be refused what another agent has locked, and it has no task to lock
    /// files for. One that was never prompted has done nothing yet.
    func formerAgent(_ session: UUID) -> LockService.Managed? {
        guard let (record, agent) = agentRecord(session), record.state != .stopped,
              agent.task == nil, agent.neverPrompted != true else { return nil }
        return .init(holder: LockHolder(session: session, agentName: agent.agentName, task: nil, lane: record.lockLane),
                     project: record.project, root: record.checkout)
    }

    func lastActiveAt(for session: UUID) -> Date? { host?.lastActiveAt(for: session) }

    func annotation(for session: UUID, now: Date = Date()) -> SwarmSessionAnnotation? {
        guard let (_, agent) = agentRecord(session) else {
            // No swarm's agent, but the project's: its tab must say what opened it.
            return landings?.isIntegrator(session) == true ? SwarmAnnotations.integrator : nil
        }
        let headroom = agent.lease.flatMap { dependencies?.capacity.headroom(for: $0.lease) }
        return SwarmAnnotations.session(agent, headroom: headroom, contested: isContested(session),
                                        lastActive: lastActiveAt(for: session), now: now)
    }

    /// `eta` looks up an intake's snapshot; only an intake swarm asks it.
    func summary(swarm: UUID, eta: (UUID) -> ETASnapshot? = { _ in nil }, showsHold: Bool = true) -> SwarmHeaderSummary? {
        guard let record = record(id: swarm) else { return nil }
        var snapshot: ETASnapshot?
        if case .intake(let id, _) = record.filter { snapshot = eta(id) }
        let contested = record.agents.filter { $0.state == .working || $0.state == .idle }
            .filter { isContested($0.session) }.count
        return SwarmAnnotations.header(record, contested: contested, eta: snapshot,
                                       needsWaiting: needsWaiting(forProject: record.project), showsHold: showsHold)
    }

    /// The project header's view of its live swarms; nil when none is live.
    func projectHeader(project path: String, eta: (UUID) -> ETASnapshot? = { _ in nil }) -> ProjectSwarmHeader? {
        let headers = liveRecords(forProject: path).compactMap { record in
            summary(swarm: record.id, eta: eta).map { (record: record, header: $0) }
        }
        return ProjectSwarmHeader(headers)
    }
}

/// The chips after a swarm session's title. Plain text and shapes only: anything that takes a
/// mouse-down here breaks the row's drag and rename (see `SessionRow`'s comments).
struct SwarmRowChips: View {
    let annotation: SwarmSessionAnnotation
    /// Observed so a reading that crosses soft redraws the meter with no other state changing;
    /// `UsageService` bumps `revision` on every reading and tick. Injectable for tests.
    @ObservedObject var usage: UsageService = .shared

    var body: some View {
        HStack(spacing: 4) {
            if let chip = annotation.taskChip {
                Text(chip)
                    .font(.caption2.monospaced())
                    .lineLimit(1)
                    .padding(.horizontal, 5)
                    .background(Capsule().fill(.quaternary))
                    .accessibilityIdentifier("swarm-task-chip")
            }
            if annotation.contested {
                Image(systemName: "lock.trianglebadge.exclamationmark")
                    .foregroundStyle(.orange)
                    .help("Waiting on a file another agent holds")
                    .accessibilityLabel("contested")
                    .accessibilityIdentifier("swarm-contested")
            }
            // The formatter, not the annotation, decides what is drawn: it answers per account
            // across every pool, so the row and the Capacity pane can never disagree.
            // Gated on the live result alone: `annotation.meter` is a snapshot from the last
            // sidebar render and would leave a meter lingering (or missing) after a reading.
            if let account = annotation.meterAccount,
               let model = MeterFormatter.rowMeter(account: account, ledger: usage.ledger, now: Date()) {
                RowMiniMeter(model: model)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(model.label) usage")
                    .accessibilityValue(model.accessibilityValue)
                    .accessibilityIdentifier("swarm-meter")
            }
            if let marker = annotation.marker {
                Text(marker).font(.caption2).foregroundStyle(.secondary)
                    .accessibilityIdentifier("swarm-marker")
            }
            if let ago = annotation.lastActive {
                Text(ago).font(.caption2).foregroundStyle(.tertiary)
                    .accessibilityIdentifier("swarm-last-active")
            }
        }
    }
}

/// The header's swarm summary. Text, not a button: `ProjectHeaderRow` keeps every mouse-down
/// for its drag (see that file). Its popover opens from the header's context menu.
struct SwarmHeaderChip: View {
    let summary: SwarmHeaderSummary
    /// Opens the project's Needs popover from the "N needs waiting" segment. Not a `Button`, as
    /// `FlightControlSidebarIndicator` explains: a tap on this short run of text costs only a
    /// drag started exactly on it.
    var onNeeds: (() -> Void)? = nil

    var body: some View {
        chipText
            .font(.caption2)
            .lineLimit(1)
            .padding(.horizontal, 5)
            .background(Capsule().fill(summary.banner == nil ? AnyShapeStyle(.quaternary) : AnyShapeStyle(Color.orange.opacity(0.25))))
            .accessibilityIdentifier("swarm-header-chip")
    }

    @ViewBuilder private var chipText: some View {
        if summary.banner == nil, let onNeeds, let needs = summary.needsSegment,
           let range = summary.text.range(of: needs) {
            HStack(spacing: 0) {
                Text(summary.text[..<range.lowerBound])
                Text(needs)
                    .underline()
                    .onTapGesture(perform: onNeeds)
                    .help("Show the needs waiting")
                    .accessibilityIdentifier("swarm-header-needs")
                Text(summary.text[range.upperBound...])
            }
            .lineLimit(1)
        } else {
            Text(summary.chipText)
        }
    }
}

/// Pool meters (L3-U's `PoolMeterList`, for the pools this swarm leases from) and the tasks the swarm cannot start, with why.
struct SwarmPopover: View {
    let record: SwarmRecord
    /// Rebuilt from the live ledger on every render, so an open popover follows the readings.
    let pools: (CapacityLedger, Date) -> [PoolMeterModel]
    @ObservedObject var usage: UsageService = .shared
    let summary: SwarmHeaderSummary
    /// The intake swarm's ETA, for its progress line.
    var eta: ETASnapshot?
    let onPause: () -> Void
    let onResume: () -> Void

    static func lines(for record: SwarmRecord) -> [String] {
        record.waiting.map { "\($0.task) — \($0.reason)" } + record.unroutable.map { "\($0.task) — unroutable: \($0.reason)" }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(summary.text).font(.headline)
            if let banner = summary.banner { Text(banner).foregroundStyle(.orange) }
            if let eta {
                TimelineView(.everyMinute) { context in
                    if let line = eta.progressLine(now: context.date) {
                        Text(line).font(.caption).foregroundStyle(.secondary)
                            .accessibilityIdentifier("swarm-eta-line")
                    }
                }
            }
            let models = pools(usage.ledger, Date())
            if !models.isEmpty { PoolMeterList(pools: models) }
            let waiting = Self.lines(for: record)
            if !waiting.isEmpty {
                Text("Waiting").font(.subheadline)
                ForEach(waiting, id: \.self) { Text($0).font(.caption) }
            }
            HStack {
                if summary.canPause { Button("Pause", action: onPause).buttonStyle(.link).accessibilityIdentifier("swarm-pause") }
                if summary.canResume { Button("Resume", action: onResume).buttonStyle(.link).accessibilityIdentifier("swarm-resume") }
            }
        }
        .padding(12)
        .frame(minWidth: 320)
        // A container-level identifier would otherwise stamp every child, hiding their strings
        // from a UI test that reads `popover.staticTexts`.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("swarm-popover")
    }
}

/// One account row of a pool's headroom, as the phone's `WireSwarmMeter` carries it. It serves
/// only the phone path now: the Mac popover draws `PoolMeterModel`s instead, from the same ledger.
struct SwarmMeterRow: Hashable {
    let pool: String
    let label: String
    let value: Double?
    let state: HeadroomState
}

extension SwarmService {
    /// The meter models for the pools this swarm's agents lease from, not every pool in the
    /// ledger: a popover answering for pools its swarm never touches would bury its own.
    func meterPools(swarm: UUID, ledger: CapacityLedger, now: Date) -> [PoolMeterModel] {
        guard let record = record(id: swarm) else { return [] }
        let used = Set(record.agents.compactMap { $0.lease?.pool })
        return MeterFormatter.pools(ledger, now: now).filter { used.contains($0.id) }
    }

    /// One row per account in every pool the swarm's agents lease from.
    func meters(swarm: UUID) -> [SwarmMeterRow] {
        record(id: swarm).map { meters(for: $0) } ?? []
    }

    /// `meters(swarm:)` for a record in hand.
    func meters(for record: SwarmRecord) -> [SwarmMeterRow] {
        guard let capacity = dependencies?.capacity else { return [] }
        let pools = Set(record.agents.compactMap { $0.lease?.pool }).sorted { $0.rawValue < $1.rawValue }
        return pools.flatMap { pool in
            capacity.headroom(pool: pool).map {
                SwarmMeterRow(pool: pool.rawValue, label: $0.account.label, value: $0.worstUtilization, state: $0.state)
            }
        }
    }
}

struct SwarmAssignmentDetail: Equatable {
    var lines: [String]
    var links: [ObserveLaneLink]
    /// The leased account's meter, drawn under the lines. Only the reference is held here: the
    /// drawer builds the model from the live ledger so it does not go stale.
    var meter: AssignmentMeterRef? = nil
    /// What the agent waits for, and the refusal. Not among the lines: it comes and goes, and the
    /// drawer, which the terminal is above, must not change height with it.
    var contest: [String] = []
}

struct AssignmentMeterRef: Equatable {
    let pool: PoolID
    let account: UUID

    /// Nil when the pool or account is gone from the ledger.
    func model(ledger: CapacityLedger, now: Date) -> AccountMeterModel? {
        MeterFormatter.pools(ledger, now: now).first { $0.id == pool }?
            .accounts.first { $0.id.hasSuffix("|\(account.uuidString)") }
    }
}

extension SwarmAnnotations {
    static func assignment(agent: SwarmAgentRecord, headroom: AccountHeadroom?, previous: SwarmAgentRecord?,
                           next: SwarmAgentRecord?, lastActive: Date?, now: Date) -> SwarmAssignmentDetail {
        let block = agent.block.block
        var lines = ["\(agent.task.map { "task \($0)" } ?? "no task") · kind \(block.kind.rawValue)"]
        let knobs = ConfigKey.knobsText(block.knobs)
        lines.append([block.agent.rawValue, block.model, knobs.isEmpty ? nil : knobs, "pool \(block.pool.rawValue)"]
            .compactMap { $0 }.joined(separator: " · "))
        if block.pinned {
            lines.append("pinned by hand — \(block.source.reason)")
        } else {
            let rule = block.source.ruleId.map { " \($0)" } ?? ""
            lines.append("routed by \(block.source.by.rawValue)\(rule) — \(block.source.reason)")
        }
        if let lease = agent.lease?.lease {
            let percent = headroom?.worstUtilization.map { " · \(Int(($0 * 100).rounded()))%" } ?? ""
            lines.append("account \(lease.account.label)\(percent)")
        } else {
            lines.append("no account lease")
        }
        var links: [ObserveLaneLink] = []
        if let previous {
            lines.append("handed off from \(previous.agentName)")
            links.append(ObserveLaneLink(title: "← \(previous.agentName)", session: previous.session))
        }
        if let next {
            lines.append("handed off to \(next.agentName)")
            links.append(ObserveLaneLink(title: "\(next.agentName) →", session: next.session))
        }
        if let ago = activeAgo(lastActive, now: now) { lines.append(ago) }
        return SwarmAssignmentDetail(lines: lines, links: links)
    }
}

extension SwarmService {
    func assignment(for session: UUID, now: Date = Date()) -> SwarmAssignmentDetail? {
        guard let (record, agent) = agentRecord(session) else { return nil }
        let headroom = agent.lease.flatMap { dependencies?.capacity.headroom(for: $0.lease) }
        var detail = SwarmAnnotations.assignment(
            agent: agent, headroom: headroom,
            previous: agent.handedOffFrom.flatMap { record.agent($0) },
            next: agent.handedOffTo.flatMap { record.agent($0) },
            lastActive: lastActiveAt(for: session), now: now)
        if let lease = agent.lease?.lease, let id = lease.account.id {
            detail.meter = AssignmentMeterRef(pool: lease.pool, account: id)
        }
        if let contest = contest(for: session) { detail.contest = SwarmAnnotations.contestLines(contest, now: now) }
        return detail
    }
}

extension SwarmAnnotations {
    /// Spec §7.5's drawer sentence and the quoted message.
    static func contestLines(_ contest: Contest, now: Date) -> [String] {
        let minutes = Int(now.timeIntervalSince(contest.heldSince ?? contest.at) / 60)
        return ["waits on \(LockText.shown(contest.file)), held by \(LockText.shownName(contest.holder)) · \(minutes) min",
                "“\(LockText.shown(contest.message))”"]
    }
}
