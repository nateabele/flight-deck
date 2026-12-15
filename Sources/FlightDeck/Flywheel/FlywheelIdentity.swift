import Foundation

/// The name an agent in a Flight Control project runs under, and the environment it implies for
/// the spawned process. Flight Deck chooses it (`SessionStore.flywheelIdentity(forNewTabIn:)`).
struct FlywheelIdentity: Equatable, Sendable {
    let agentName: String
    let project: String

    var environment: [String: String] { ["AGENT_NAME": agentName] }
}
