import Foundation
import IntakeKit

/// What the factory itself must remember; the swarms, landings, locks and closes have files of their own beside it.
struct FactoryState: Codable, Equatable {
    struct Lane: Codable, Equatable { var id: UUID, number: Int }
    struct Agent: Codable, Equatable { var id: UUID, name: String, worktree: String }
    struct Given: Codable, Equatable {
        /// The lane's id, which is also its swarm's intake.
        var lane: UUID
        /// Its place in the lane. One task is one wave: it lands by itself, as soon as it is closed.
        var order: Int
    }

    var lanes: [Lane] = []
    var agents: [Agent] = []
    var tasks: [String: Given] = [:]
    /// The digest of the setup and test commands that whoever started the factory approved.
    var approved: String?
    var failures: [String: Int] = [:]
    /// Task → why no agent gets it any more.
    var blocked: [String: String] = [:]
    var sentBack: [String: Int] = [:]
    /// The closed tasks that are on main.
    var landed: [String] = []
    var agentCount = 0

    private static func url(_ root: URL) -> URL { root.appendingPathComponent("factory.json") }
    static func load(_ root: URL) throws -> FactoryState {
        guard let data = try? Data(contentsOf: url(root)) else { return FactoryState() }
        return try JSONDecoder().decode(FactoryState.self, from: data)
    }
    func save(_ root: URL) throws { try Mailbox.json(self).write(to: Self.url(root), options: .atomic) }
}
