import CryptoKit
import Foundation
import IntakeKit

// What the shared files ask of the app around them, answered for a server: no tabs, no preferences window,
// no command routing. Only what those files use.

enum SessionStore {
    /// As in the app: how long a prompt waits to be typed.
    static let phonePromptWindow: TimeInterval = 900
}

enum InfraService {
    /// The account's own shell, which is what runs a project's test command.
    static func loginShell() -> String {
        if let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell, shell.pointee != 0 { return String(cString: shell) }
        return ShellResolver.resolve()
    }
}

enum DelegationBootstrap { static let shimDirVariable = "FLIGHTDECK_SHIM_DIR" }

/// Shims send a tab's commands to another machine. There are none here, so the tests run where they start.
enum RouteShims {
    static func bundledCLI() -> URL? { nil }
    static func bundledScript() -> URL? { nil }
    static func environment(_ base: [String: String], prepending directory: URL, cli: URL?, inherited: String?) -> [String: String] {
        var result = base
        result["PATH"] = directory.path + ":" + (base["PATH"] ?? "/usr/local/bin:/usr/bin:/bin")
        return result
    }
    static func shellIntegration(_ base: [String: String], integration: URL, inherited: [String: String]) -> [String: String] { base }
}

enum FileSessionPersistence {
    static func defaultDirectory() -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/state/fd-factory", isDirectory: true)
    }
}

/// The two approvals that lanes and landings read.
struct ProjectSettings: Codable, Equatable {
    var laneCommandsApproved: String?
    var laneCommandsFinishing: String?
    var lanesBesideWorktrees: Bool?
}

/// The app's holds what a person pressed on a card.
@MainActor
final class LaneDesk { func landingsMoved(needsPerson: (UUID) -> Bool) {} }

extension FileManager {
    /// A server has no Trash. Refused, so that what would have gone there stays where it is.
    func trashItem(at url: URL, resultingItemURL: Never?) throws {
        throw CocoaError(.featureUnsupported)
    }
}

/// Which folder is which project, as Observe's watcher keys them.
enum FlywheelObserveService {
    static func key(_ path: String) -> String { URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path }
}

/// The model and knobs a spawn asks for.
struct LaunchOverrides: Equatable, Sendable, Codable {
    var model: String?
    var knobs: [String: String]
    var readable: [String]? = nil
}

@MainActor
protocol SwarmSpawner: AnyObject {
    func spawn(task: TaskRef, block: ExecutionBlock, lease: AccountLease?, firstPrompt: String) async -> Result<SessionRef, SpawnError>
}

/// The agents that a task's execution block may name. The app asks each adapter for its models; a worker here
/// says itself what it runs, so any model does.
@MainActor
final class RoutingCapabilityRegistry {
    let agents: [AgentID] = AgentID.allCases
    func catalogs(enabled: Set<AgentID>) async -> AdapterCatalogs { AdapterCatalogs([]) }
}

/// No tab here holds a token of the app's, so one that is presented names nobody.
enum ControlEnvironment {
    static func session(forToken token: String, secret: Data) -> UUID? { nil }
    static func intakeRunner(forToken token: String, secret: Data) -> UUID? { nil }
}

/// The app's also builds the phone's screens. Only its digest is used here.
enum IntakeDetailProjection {
    static func hash(_ data: Data) -> String { SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined() }
}

extension NSString {
    var abbreviatingWithTildeInPath: String {
        let path = String(describing: self), home = NSHomeDirectory()
        return path == home || path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}
