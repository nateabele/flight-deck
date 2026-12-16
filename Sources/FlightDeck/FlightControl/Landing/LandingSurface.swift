import FleetKit
import Foundation

/// What the landing service tells the screens, and what a person can ask of it. Every answer comes
/// from memory: the screens ask on each redraw.
@MainActor protocol LandingSurface: AnyObject {
    /// The landing of this swarm's branch that is open or stopped; nil when there is none.
    func view(_ swarm: UUID) -> WireLanding?
    /// The newest test log of that landing, if tests have run.
    func log(_ swarm: UUID) -> URL?
    /// A person pressed Retry. Nil when the landing starts; otherwise why it cannot, in words for them.
    func retry(_ swarm: UUID) async -> String?
    /// Whether a tab is its project's Integrator, which the sidebar names.
    func isIntegrator(_ session: UUID) -> Bool
}

extension LandingSurface {
    func isIntegrator(_ session: UUID) -> Bool { false }
}
