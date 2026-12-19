import Combine
import FleetKit
import IntakeKit
import SwiftUI

/// Opens the launch sheet for one project: from a released intake (`.intake`) or the project
/// header's menu (`.allReady`).
struct SwarmLaunchRequest: Identifiable, Equatable {
    let id = UUID()
    let project: String
    let filter: SwarmFilter
    let title: String
}

@MainActor
final class LaunchSheetModel: ObservableObject {
    enum SourceChip: String, Equatable {
        case rule, index, `default`, spill, manual, pinned
        init(_ kind: AssignmentSourceKind) {
            switch kind {
            case .rule: self = .rule
            case .index: self = .index
            case .default: self = .default
            case .spill: self = .spill
            case .manual: self = .manual
            }
        }
    }

    struct Row: Identifiable, Equatable {
        let id: String
        let title: String
        var block: ExecutionBlock?
        var chip: SourceChip?
        /// Why this task cannot run, shown greyed. Nil for a routable row.
        var unroutable: String?
        var existingContext: String?
        /// Re-routed here and so written back on Launch, so the controller (which reads blocks
        /// from br) runs exactly what the sheet showed.
        var changed: Bool
        /// The kind the task already carries; an override keeps it.
        var kind: KindID?
        /// False when a newer Flight Deck wrote the block: overriding would overwrite what this build cannot read.
        var canOverride = true

        var summary: String {
            guard let b = block else { return "—" }
            let knobs = ConfigKey.knobsText(b.knobs)
            return [b.agent.rawValue, b.model, knobs.isEmpty ? nil : knobs, b.pool.rawValue].compactMap { $0 }.joined(separator: " · ")
        }
    }

    /// What the steppers allow, for the overall cap and each pool's; `swarm.start` refuses outside it.
    static let capRange = SwarmAutoCap.range

    /// Listed rows move auto's number when there is no wave graph to read it from (`autoValue`).
    @Published private(set) var rows: [Row] = [] { didSet { if isAuto { refreshETA() } } }
    /// The agents the Override picker offers: those enabled in the catalogs routing uses (Settings'
    /// agents), never every registered harness — an override to an agent the user turned off
    /// would launch it anyway.
    @Published private(set) var agents: [AgentID] = []
    @Published private(set) var loading = false
    @Published private(set) var error: String?
    /// The cap the stepper set, nil while the sheet is on auto (how it opens).
    @Published private var manualCap: Int? = nil { didSet { if manualCap != oldValue { refreshETA() } } }
    /// Agents at once as launched: the stepper's number, else `autoValue`. Setting it is choosing a
    /// number by hand, which is what leaves auto; `useAuto()` goes back.
    var cap: Int {
        get { manualCap ?? autoValue }
        set { manualCap = newValue }
    }
    var isAuto: Bool { manualCap == nil }
    func useAuto() { manualCap = nil }

    /// Auto: the most tasks that can be in flight at once (`SwarmAutoCap`). An intake's is its
    /// biggest wave (`autoWidth`, read off its task set, which waves the rows cannot show: later
    /// waves are not ready yet). With no wave graph (every ready task, or an intake whose set is not
    /// known) it is the ready, routable rows the sheet lists.
    var autoValue: Int {
        SwarmAutoCap.resolve(width: autoWidth?() ?? rows.filter { $0.unroutable == nil }.count)
    }

    /// "Auto (9)" while on auto, else the number.
    var capLabel: String { isAuto ? "Auto (\(autoValue))" : "\(cap)" }

    @Published var poolCaps: [String: Int] = [:] { didSet { if poolCaps != oldValue { refreshETA() } } }

    let request: SwarmLaunchRequest
    private let backend: SwarmBackend
    private let service: SwarmService
    private let registry: RoutingCapabilityRegistry
    private var directory: (any PoolDirectory)?
    /// The pools the project's account assignment names; they override the directory's defaults.
    private var assignedPools: [AgentID: PoolID] = [:]
    /// Set for the whole of `launch()`, so a double press starts one swarm.
    private var launching = false
    private let now: () -> Date
    private var projectURL: URL { URL(fileURLWithPath: request.project, isDirectory: true) }
    private var serviceChanges: AnyCancellable?
    /// Called with the record once `launch()` started a swarm, so the intake it ran for can remember it.
    private let onLaunched: (SwarmRecord) -> Void
    /// Asked right before the swarm starts, after the routing writes: false launches nothing (the
    /// reconciler's launch, when Flight Control went off while it ran). Nil always launches.
    var mayLaunch: (() -> Bool)?
    /// The intake's tasks simulated at a cap (`IntakeService.launchETA`); nil for every ready task.
    var eta: ((Int) -> ETAResult?)?
    /// The widest wave of the intake's tasks (`IntakeService.launchPlan`); nil for every ready task,
    /// and for an intake whose task set is not known.
    private let autoWidth: (() -> Int?)?

    init(request: SwarmLaunchRequest, backend: SwarmBackend, service: SwarmService,
         registry: RoutingCapabilityRegistry, now: @escaping () -> Date = Date.init,
         onLaunched: @escaping (SwarmRecord) -> Void = { _ in }, eta: ((Int) -> ETAResult?)? = nil,
         autoWidth: (() -> Int?)? = nil) {
        self.eta = eta
        self.autoWidth = autoWidth
        self.request = request; self.backend = backend; self.service = service; self.registry = registry; self.now = now
        self.onLaunched = onLaunched
        // The project's swarm can pause, resume or stop while the sheet is open.
        serviceChanges = service.$revision.dropFirst().sink { [weak self] _ in self?.objectWillChange.send() }
    }

    /// "~2h 45m": the intake's tasks at the cap the swarm will fill (the chosen cap, bounded by the
    /// pools' caps, `ProjectETA.effectiveCap`), which moves it; nil when there is nothing to
    /// estimate or nothing left to run. Set by `refreshETA` (the first `load`, then each cap or pool
    /// cap), never by a view's body.
    @Published private(set) var etaLine: String?
    /// By effective cap.
    private var etaByCap: [Int: String?] = [:]
    private var etaLoaded = false

    private func refreshETA() {
        guard etaLoaded, let eta else { return }
        let effective = ProjectETA.effectiveCap(cap: cap, poolCaps: poolCaps)
        if etaByCap[effective] == nil {
            etaByCap[effective] = .some(eta(effective).flatMap { $0.makespan > 0 ? ETAFormat.duration($0.makespan) : nil })
        }
        etaLine = etaByCap[effective] ?? nil
    }

    /// This request's own swarm, the live one for its intake (or the project's no-intake swarm).
    /// The service runs one per key, so while it exists Launch cannot start another: the sheet
    /// says so instead of doing nothing. Another intake's swarm does not block this sheet.
    var existing: SwarmRecord? {
        service.liveRecord(project: request.project, intake: request.filter.intakeID)
    }

    var canResumeExisting: Bool {
        switch existing?.state {
        case .paused, .draining: true
        case .idle: false      // parked on a gate: it wakes on its own
        case .running, .stopped, nil: false
        }
    }

    var existingNotice: String? {
        guard let existing else { return nil }
        return canResumeExisting
            ? "\(request.title) already has a \(existing.state.rawValue) swarm. Resume it, or stop it to launch a new one."
            : "\(request.title) already has a \(existing.state.rawValue) swarm. Stop it to launch a new one."
    }

    func resumeExisting() { if let id = existing?.id { service.resume(swarm: id) } }
    func stopExisting() { if let id = existing?.id { service.stop(swarm: id) } }

    /// The pools the Override picker offers for `harness`; empty means the sheet falls back to free text.
    func poolOptions(for agent: AgentID) -> [PoolSummary] { directory?.pools().filter { $0.agent == agent } ?? [] }
    /// The project's assigned pool for `agent` when the directory lists it, else the directory's default.
    func defaultPool(for agent: AgentID) -> PoolID? {
        if let assigned = assignedPools[agent], poolOptions(for: agent).contains(where: { $0.id == assigned }) { return assigned }
        return directory?.defaultPool(for: agent)
    }

    /// The pool to show after the harness changes: its default, else its first listed pool, else
    /// empty (free text). Never the previous harness's pool.
    func pool(afterChangingTo agent: AgentID) -> String {
        (defaultPool(for: agent) ?? poolOptions(for: agent).first?.id)?.rawValue ?? ""
    }

    /// A listed pool for `harness` when the directory has any; else any non-empty text.
    func isValidPool(_ pool: String, for agent: AgentID) -> Bool {
        let options = poolOptions(for: agent)
        return options.isEmpty ? !pool.isEmpty : options.contains { $0.id.rawValue == pool }
    }

    var pools: [String] { Set(rows.compactMap { $0.unroutable == nil ? $0.block?.pool.rawValue : nil }).sorted() }
    var canLaunch: Bool { service.dependencies != nil && existing == nil && rows.contains { $0.unroutable == nil } }

    /// A pool's name as Settings shows it, never its id (`pool-5253225e`); the id only when the
    /// directory no longer lists it.
    func poolLabel(_ pool: String) -> String {
        directory?.pools().first { $0.id.rawValue == pool }?.label ?? pool
    }

    func load() async {
        etaLoaded = true
        refreshETA()
        loading = true
        defer { loading = false }
        guard let deps = service.dependencies else { error = "Flight Control routing is not connected yet."; return }
        let tasks: [ReadyTask]
        switch await backend.readyTasks(project: projectURL) {
        case .success(let ready): tasks = ready; error = nil
        case .failure(let failure): error = failure.message; return
        }
        directory = deps.pools
        assignedPools = deps.projectPools(request.project)
        let router = deps.makeRouter()
        let kinds = (try? deps.kinds.kinds(project: projectURL)) ?? []
        let catalogs = await (deps.catalogs ?? { await self.registry.catalogs(enabled: Set(self.registry.agents)) })()
        agents = catalogs.order.filter { catalogs.byAgent[$0]?.enabled == true }
        // Run Ready Tasks lists what its swarm would claim: work a live intake owns is the intake's.
        rows = tasks.filter {
            request.filter.admits($0.id)
                && (request.filter.intakeID != nil || !service.isOwnedByIntake(project: request.project, task: $0.id))
        }
            .map { route($0, router: router, kinds: kinds, catalogs: catalogs) }
        // Spec §3: a local pool (every slot has no account) defaults to its own slot count.
        for pool in pools where poolCaps[pool] == nil {
            let slots = deps.capacity.headroom(pool: PoolID(pool))
            if !slots.isEmpty, slots.allSatisfy({ $0.account.id == nil }) { poolCaps[pool] = slots.count }
        }
    }

    private func route(_ task: ReadyTask, router: any Router, kinds: [TaskKind], catalogs: AdapterCatalogs) -> Row {
        var row = Row(id: task.id, title: task.title, block: nil, chip: nil, unroutable: nil,
                      existingContext: task.agentContext, changed: false, kind: nil)
        switch task.block {
        case .failure(let failure):
            row.unroutable = failure.message
            if case .unsupportedVersion = failure { row.canOverride = false }
        case .success(nil):
            row.unroutable = "no execution block"
        case .success(let block?):
            row.kind = block.kind
            if block.pinned {
                row.block = block; row.chip = .pinned
            } else if let kind = KindResolution.resolve(block.kind, in: kinds) {
                let assignment = router.assign(kind: kind, project: projectURL, catalogs: catalogs, now: now())
                if assignment.isUnroutable {
                    row.unroutable = assignment.unroutableReason
                } else {
                    row.block = assignment.block
                    row.chip = SourceChip(assignment.block.source.by)
                    row.changed = !assignment.block.sameRouting(as: block)
                }
            } else {
                row.unroutable = "unknown kind \(block.kind)"
            }
            if let routed = row.block, registry.capabilities(for: routed.agent) == nil {
                row.unroutable = "no adapter named \(routed.agent)"
            }
        }
        return row
    }

    /// Spec §3 "Override": sets `pinned`, writes the block back, keeps the task's kind (a task
    /// with no block yet gets the seed `implement-simple`).
    func override(_ rowID: String, agent: AgentID, model: String, knobs: [String: String], pool: PoolID) async -> Bool {
        guard let index = rows.firstIndex(where: { $0.id == rowID }), rows[index].canOverride else { return false }
        let block = ExecutionBlock(kind: rows[index].kind ?? "implement-simple", agent: agent, model: model,
                                   knobs: knobs, pool: pool,
                                   source: AssignmentSource(by: .manual, reason: "set in the launch sheet", at: now()),
                                   pinned: true)
        guard await backend.writeBlock(block, task: rowID, existingContext: rows[index].existingContext, project: projectURL) else {
            error = "Could not save the override for \(rowID)."
            return false
        }
        rows[index].existingContext = try? ExecutionBlockCodec.encode(block, into: rows[index].existingContext)
        rows[index].block = block
        rows[index].kind = block.kind
        rows[index].chip = .pinned
        rows[index].changed = false
        rows[index].unroutable = registry.capabilities(for: agent) == nil ? "no adapter named \(agent)" : nil
        return true
    }

    /// A failed write-back aborts: the controller reads blocks from br, so launching anyway would
    /// run a block different from the one this sheet showed.
    func launch() async -> SwarmRecord? {
        guard !launching else { return nil }
        launching = true
        defer { launching = false }
        var failed: [String] = []
        for row in rows where row.changed && row.unroutable == nil {
            guard let block = row.block else { continue }
            if await backend.writeBlock(block, task: row.id, existingContext: row.existingContext, project: projectURL) {
                // Saved: a later Launch must not write it again.
                if let i = rows.firstIndex(where: { $0.id == row.id }) { rows[i].changed = false }
            } else {
                failed.append(row.id)
            }
        }
        guard failed.isEmpty else {
            error = "Could not save the routing for \(failed.joined(separator: ", "))"
            return nil
        }
        // Where the swarm works is decided when it starts, and for good.
        await service.readOwnWorktrees(project: request.project, startingFor: request.filter.intakeID)
        let notice = existingNotice
        if let mayLaunch, !mayLaunch() { return nil }
        guard let record = service.launch(project: request.project, cap: cap, poolCaps: poolCaps, filter: request.filter,
                                          autoCap: isAuto) else {
            error = notice ?? "Flight Control could not start the swarm."
            return nil
        }
        onLaunched(record)
        return record
    }

    /// `effort=high, agent=build` → knobs. Nil on a fragment with no `=`.
    static func parseKnobs(_ text: String) -> [String: String]? {
        var knobs: [String: String] = [:]
        for part in text.split(separator: ",") {
            let pair = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2, !pair[0].isEmpty, !pair[1].isEmpty else { return nil }
            knobs[pair[0]] = pair[1]
        }
        return knobs
    }
}

struct LaunchSheet: View {
    @StateObject var model: LaunchSheetModel
    let onClose: () -> Void
    @State private var editing: String?
    @State private var draftAgent: AgentID = .claude
    @State private var draftModel = ""
    @State private var draftKnobs = ""
    @State private var draftPool = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Run tasks — \(model.request.title)").font(.headline)
            if let error = model.error { Text(error).foregroundStyle(.red) }
            if let notice = model.existingNotice { existingSwarm(notice) }
            List(model.rows) { row in
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(row.id) · \(row.title)")
                        Text(row.unroutable.map { "unroutable: \($0)" } ?? "\(row.block?.kind.rawValue ?? "—") · \(row.summary)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let chip = row.chip { Text(chip.rawValue).font(.caption2).padding(.horizontal, 6).background(Capsule().fill(.quaternary)) }
                    Button("Override…") {
                        editing = row.id
                        draftAgent = row.block?.agent ?? .claude
                        draftModel = row.block?.model ?? ""
                        draftKnobs = row.block.map { ConfigKey.knobsText($0.knobs) } ?? ""
                        draftPool = row.block?.pool.rawValue ?? model.defaultPool(for: draftAgent)?.rawValue ?? ""
                    }
                    .disabled(!row.canOverride)
                    .accessibilityIdentifier("launch-override-\(row.id)")
                }
                .opacity(row.unroutable == nil ? 1 : 0.45)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("launch-row-\(row.id)")
            }
            .frame(minHeight: 220)
            if let id = editing { overrideEditor(id) }
            HStack {
                Stepper("Agents at once: \(model.capLabel)", value: $model.cap, in: LaunchSheetModel.capRange)
                    .help("Auto is the most tasks that can run at once, the biggest wave of the work. Moving the stepper sets a number by hand.")
                    .accessibilityIdentifier("launch-cap")
                if !model.isAuto {
                    Button("Auto (\(model.autoValue))") { model.useAuto() }
                        .accessibilityIdentifier("launch-cap-auto")
                }
                if let line = model.etaLine {
                    Text(line)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("launch-eta")
                }
                ForEach(model.pools, id: \.self) { pool in
                    // How many of this pool's agents may run at once, under the overall cap.
                    Stepper("\(model.poolLabel(pool)): \(model.poolCaps[pool].map(String.init) ?? "—") at once",
                            value: Binding(get: { model.poolCaps[pool] ?? model.cap },
                                           set: { model.poolCaps[pool] = $0 }), in: LaunchSheetModel.capRange)
                        .help("At most this many agents from the \(model.poolLabel(pool)) pool run at once")
                        .accessibilityIdentifier("launch-pool-cap-\(pool)")
                }
            }
            HStack {
                Spacer()
                Button("Cancel", action: onClose).accessibilityIdentifier("launch-cancel")
                Button("Launch") { Task { if await model.launch() != nil { onClose() } } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canLaunch)
                    .accessibilityIdentifier("launch-swarm")
            }
        }
        .padding(16)
        .frame(minWidth: 620, minHeight: 420)
        .task { await model.load() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("swarm-launch-sheet")
    }

    /// The swarm that keeps Launch disabled, with its banner (why it paused) and the two ways out.
    private func existingSwarm(_ notice: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(notice)
                if let banner = model.existing?.banner { Text(banner).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer()
            if model.canResumeExisting {
                Button("Resume Swarm") { model.resumeExisting(); onClose() }
                    .accessibilityIdentifier("launch-resume-existing")
            }
            Button("Stop Swarm") { model.stopExisting() }
                .accessibilityIdentifier("launch-stop-existing")
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.12)))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("launch-existing-swarm")
    }

    private func overrideEditor(_ id: String) -> some View {
        HStack {
            Picker("Agent", selection: $draftAgent) {
                ForEach(model.agents, id: \.self) { Text($0.rawValue).tag($0) }
            }.frame(width: 140)
            .onChange(of: draftAgent) { agent in
                draftPool = model.pool(afterChangingTo: agent)
            }
            TextField("Model", text: $draftModel).frame(width: 140)
            TextField("Knobs, e.g. effort=high", text: $draftKnobs).frame(width: 180)
            let options = model.poolOptions(for: draftAgent)
            if options.isEmpty {
                TextField("Pool", text: $draftPool).frame(width: 140)
            } else {
                Picker("Pool", selection: $draftPool) {
                    ForEach(options, id: \.id) { Text($0.label).tag($0.id.rawValue) }
                }.frame(width: 180)
            }
            Button("Save") {
                guard let knobs = LaunchSheetModel.parseKnobs(draftKnobs), !draftModel.isEmpty,
                      model.isValidPool(draftPool, for: draftAgent) else { return }
                Task { if await model.override(id, agent: draftAgent, model: draftModel, knobs: knobs, pool: PoolID(draftPool)) { editing = nil } }
            }
            .disabled(!model.isValidPool(draftPool, for: draftAgent))
            Button("Close") { editing = nil }
        }
        .font(.caption)
    }
}

private extension ExecutionBlock {
    /// What a router decides, without the timestamp and prose it stamps on every answer: comparing
    /// those would make every unpinned row look changed, and rewrite it, on every Launch.
    func sameRouting(as other: ExecutionBlock) -> Bool {
        kind == other.kind && agent == other.agent && model == other.model && knobs == other.knobs
            && pool == other.pool && source.by == other.source.by && source.ruleId == other.source.ruleId
    }
}
