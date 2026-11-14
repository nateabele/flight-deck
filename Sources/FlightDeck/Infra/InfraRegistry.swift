import Foundation
import HostKit

enum InfraState: String, Codable, Sendable { case planned, provisioning, enrolling, ready, idle, destroying, gone, failed, orphaned }
enum NetworkMode: String, Codable, Sendable { case tailnet, `public` }

/// One cloud machine Flight Deck provisioned (or is provisioning). Keyed by `name`, which is
/// also its work directory under the registry's `workRoot`.
struct InfraMachine: Codable, Equatable, Identifiable, Sendable {
    var name: String
    var repoRoot: String
    var cloud: String
    var instanceType: String
    var region: String
    var slot: UUID?
    var state: InfraState
    var failure: String?
    var network: NetworkMode
    var createdAt: Date
    var deadline: Date
    var idle: Duration
    var allowCIDR: String?
    var instanceID: String?
    var address: String?
    var hourlyUSD: Double?
    /// When the machine's own TTL fires: AWS's poweroff timer, GCP's `max_run_duration`. Fixed
    /// at creation, so `deadline` (the controller's) may move later only up to here (plan
    /// deviation 6). Nil in a record written before it existed, which means `deadline`.
    var machineDeadline: Date? = nil
    /// When the machine reached `enrolling`: its enroll window runs from here, so a relaunch
    /// gives a slow apply's machine the whole window rather than what creation time leaves.
    var enrollingSince: Date? = nil
    /// How many times a `down` of this machine has failed, and when the last one did. Set
    /// only by `down`, so a machine that failed during `up` (never destroyed by anyone) has
    /// none, and the Reaper retries only the ones a destroy left behind.
    var destroyAttempts: Int? = nil
    var lastDestroyAt: Date? = nil
    /// The Flight Deck session whose `up` (or `run --on`) created it: its spend is that
    /// session's, whoever uses the machine later, and it is destroyed when that session closes.
    /// Nil only for a machine from before ownership was recorded, and the Settings test machine.
    var session: UUID? = nil
    /// The cloud's notice that it is taking this machine back (EC2 spot interruption, GCE
    /// preemption), mirrored from its host's (`HostService.interruptions`) so `infra ls` and
    /// `infra.json` say it is being reclaimed. Nil with none, and in every older record.
    var interruption: HostInterruption? = nil
    /// The `on_online` command the recipe named when this machine was created, kept here because a
    /// relaunch that adopts an enrolled machine has no recipe to read it from. Nil: none.
    var onOnlineCommand: String? = nil
    /// The last run of that command (`OnOnlineRun`), written before it starts. Nil: never run.
    var onOnline: OnOnlineRun? = nil
    /// The recipe's `seed`, kept for the same reason as `onOnlineCommand`. Nil: never seeded.
    var seedConfig: InfraConfig.SeedConfig? = nil
    /// The last seed of this machine's store (`SeedRun`), written before it starts.
    var seed: SeedRun? = nil
    var id: String { name }
}

/// The cloud machines: `infra.json`, its own file beside `hosts.json`. Spend lives in
/// `CostLedger`'s file instead, so history survives a machine being removed here.
@MainActor
final class InfraRegistry {
    private(set) var machines: [InfraMachine]
    private let file: VersionedJSONFile<InfraMachine>
    private let workRoot: URL

    init(fileURL: URL, workRoot: URL) {
        file = VersionedJSONFile(url: fileURL, key: "machines")
        self.workRoot = workRoot
        machines = file.load()
    }

    /// Replaces the machine of the same name or appends. In-memory state changes only once
    /// the write succeeded, so memory never names a machine the file has not heard of.
    func upsert(_ m: InfraMachine) throws {
        var next = machines
        if let i = next.firstIndex(where: { $0.name == m.name }) { next[i] = m } else { next.append(m) }
        try file.write(next)
        machines = next
    }

    func remove(name: String) throws {
        let next = machines.filter { $0.name != name }
        try file.write(next)
        machines = next
    }

    func machine(named name: String) -> InfraMachine? { machines.first { $0.name == name } }

    func workdir(for name: String) -> URL { workRoot.appendingPathComponent(name, isDirectory: true) }
}
