import Foundation
import IntakeKit
import XCTest
@testable import FlightDeck

/// A reconciler over the swarm fakes (`SwarmRig`), the way `SwarmWireStartTests.rig()` wires the
/// launch sheet: a real `SwarmService` and `SwarmWireStarter`, a scripted task graph and the
/// released intakes the reconciler is handed. Every swarm here runs on the fakes, never a real agent.
@MainActor
final class ReconcilerRig {
    let rig = SwarmRig()
    let service: SwarmService
    let starter: SwarmWireStarter
    let stateRoot: URL
    var project: String { SwarmFixtures.project }
    /// The project's last full read, as the execution watcher keeps it.
    var graph = GraphSnapshot()
    /// False until the watcher's first read lands: the reconciler is handed no graph.
    var graphRead = true
    /// What `IntakeService.reconcileIntakes` hands the reconciler: released, not archived, Flight Control on.
    var intakes: [ReleasedIntakeRef] = []
    /// The project's Flight Control setting: off, `reconcileIntakes` hands in none of its intakes.
    var flightControlOn = true
    /// Runs inside the first pass's backfill, after the pass read its intakes and before it acts.
    var onBackfill: (() -> Void)?
    /// The intakes the starter resolves, by id.
    private(set) var intakeRecords: [UUID: Intake] = [:]
    private(set) var backfills: [String] = []
    private(set) var launches: [(UUID, [String])] = []
    private(set) var serviceAsks = 0
    private var reconcilerStorage: SwarmReconciler?

    /// `restored` is saved to the swarm store first, so the service comes up with them as a relaunch would.
    init(restored: [SwarmRecord] = [], withDependencies: Bool = true) {
        stateRoot = rig.store.root
        if !restored.isEmpty { rig.store.save(restored) }
        rig.leases("codex-subs", 8)
        let codex = FakeRoutingCapabilities(); codex.agent = .codex
        let registry = RoutingCapabilityRegistry([codex])
        service = SwarmService(store: rig.store, backend: rig.backend, launcher: rig.launcher, spawner: nil,
                               host: rig.host, registry: registry, clock: nil, now: { [rig] in rig.now })
        if withDependencies {
            service.dependencies = SwarmDependencies(makeRouter: { [router = rig.router] in router }, kinds: rig.kinds,
                                                     allocator: rig.allocator, capacity: rig.capacity)
        }
        var lookup: (UUID) -> Intake? = { _ in nil }
        starter = SwarmWireStarter(service: service, intake: { lookup($0) }, onLaunched: { _, _ in })
        lookup = { [unowned self] in self.intakeRecords[$0] }
    }

    var reconciler: SwarmReconciler {
        if let built = reconcilerStorage { return built }
        let built = makeReconciler()
        reconcilerStorage = built
        return built
    }

    /// A fresh reconciler on the same state root: what the next app run builds.
    func makeReconciler() -> SwarmReconciler {
        SwarmReconciler(
            inputs: .init(
                intakes: { [unowned self] in self.flightControlOn ? self.intakes : [] },
                graph: { [unowned self] key in
                    self.graphRead && SwarmService.key(key) == SwarmService.key(self.project) ? self.graph : nil
                },
                service: { [unowned self] in self.serviceAsks += 1; return self.service },
                launch: { [unowned self] intake, members in
                    self.launches.append((intake.id, members))
                    return await self.starter.start(project: intake.project, token: UUID(), intake: intake.id, cap: nil,
                                                    poolCaps: nil, requireReady: false, members: members,
                                                    mayLaunch: { [unowned self] in self.flightControlOn })
                },
                waveWidth: { _, _ in nil },
                backfill: { [unowned self] project, _ in self.backfills.append(project); self.onBackfill?() },
                serviceIfBuilt: { [unowned self] in self.service }),
            store: ReconcilerStateStore(root: stateRoot), clock: nil, now: { [rig] in rig.now })
    }

    /// Every swarm change is an event, as `SessionStore.useSwarmService` wires it.
    func feedServiceChanges() {
        service.onChange = { [unowned self] in self.reconciler.trigger() }
    }

    /// A released intake owning `idMap`'s tasks, released at `rig.now + offset`.
    @discardableResult
    func release(_ idMap: [String: String], offset: TimeInterval = 0, id: UUID = UUID()) -> ReleasedIntakeRef {
        var intake = Intake(projectPath: project, intent: "x", id: id)
        let at = rig.now.addingTimeInterval(offset)
        intake.release = ReleaseRecord(releasedAt: at, appliedSteps: idMap.count, idMap: idMap)
        intake.state = .released
        intakeRecords[intake.id] = intake
        let ref = ReleasedIntakeRef(id: intake.id, project: SwarmService.key(project), releasedAt: at, idMap: idMap)
        intakes.append(ref)
        return ref
    }

    /// A task in the graph.
    func bead(_ id: String, _ status: String = "open", labels: [String] = []) {
        graph.beads[id] = BeadSnapshot(id: id, title: "Task \(id)", status: status, labels: labels)
    }

    /// `dependent` waits on `dependency`.
    func edge(_ dependent: String, _ dependency: String) {
        graph.edges.insert(DepEdge(dependent: dependent, dependency: dependency))
    }

    /// `br ready`: these tasks, each with a pinned block the fakes can route and lease.
    func ready(_ ids: [String]) {
        rig.backend.ready = ids.map { SwarmFixtures.task($0, SwarmFixtures.block(pinned: true)) }
    }

    /// A pass, then every launch and tick it started.
    func pass() async {
        await reconciler.pass()
        await settle()
    }

    func settle() async {
        await reconciler.settle()
        await service.settle()
    }

    func live(_ intake: ReleasedIntakeRef) -> SwarmRecord? { service.liveRecord(project: project, intake: intake.id) }
}
