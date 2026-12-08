import Foundation
import IntakeKit

/// Whether a project directory is a flywheel project, and how much of its one-time setup (the
/// commit guard, the task sync hook) is in place.
struct FlywheelStatus: Equatable {
    var hasBeads: Bool
    var guardInstalled: Bool
    var beadsSyncHooksInstalled: Bool
    /// False for a project whose own hooks keep their folder: task sync is left out there, and it is
    /// set up without it.
    var takesTaskSync = true
    /// Remove has something to do here.
    var removable = false

    var isFlywheelProject: Bool { hasBeads }
    var needsSetup: Bool { isFlywheelProject && !missing.isEmpty }
    /// What Enable would install, as the user reads it.
    var missing: [String] {
        (guardInstalled ? [] : [FlywheelSetup.guardStep])
            + (beadsSyncHooksInstalled || !takesTaskSync ? [] : [FlywheelSetup.taskSyncStep])
    }
}

/// Detects flywheel status under a repo root. Read-only.
enum FlywheelProjectProbe {
    /// One `stat`, so it may run on the main actor. The hooks read as not installed.
    static func withoutHooks(of repo: URL) -> FlywheelStatus {
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: repo.appendingPathComponent(".beads").path, isDirectory: &isDir)
        return FlywheelStatus(hasBeads: exists && isDir.boolValue, guardInstalled: false, beadsSyncHooksInstalled: false)
    }

    /// The hooks too. A project with tasks costs several runs of git, off the main actor; any other,
    /// none, unless `evenWithoutTasks`.
    static func status(of repo: URL, evenWithoutTasks: Bool = false, hooks: (URL) -> RepoHooks = RepoHooks.init(project:)) async -> FlywheelStatus {
        var status = withoutHooks(of: repo)
        guard status.hasBeads || evenWithoutTasks else { return status }
        status.removable = FlightControlRepoRemoval.hasAgentsSection(repo)
        let hooks = hooks(repo)
        guard let facts = try? await offloaded({ try hooks.facts() }) else { return status }
        let found = HookStatus(facts)
        status.guardInstalled = found.guardInstalled
        status.beadsSyncHooksInstalled = found.beadsSyncInstalled
        status.takesTaskSync = found.inPlace
        status.removable = status.removable || !HookRemoval(facts).plan.changesNothing
        return status
    }
}
