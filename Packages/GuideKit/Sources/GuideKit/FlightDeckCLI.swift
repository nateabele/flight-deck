import Foundation

/// The `flightdeck` CLI that `fd-guide` hands `brief request-confirm` to.
public enum FlightDeckCLI {
    /// `FLIGHTDECK_CLI` names the tab's own build. The commands of a shared codex or OpenCode server
    /// do not have it, so next is the one shipped beside `fd-guide` in `Contents/MacOS`, then `PATH`.
    /// Without these the confirm card never appeared for either agent.
    public static func locate(environment: [String: String], guideExecutable: URL?) -> URL? {
        var candidates: [URL] = []
        if let named = environment["FLIGHTDECK_CLI"], !named.isEmpty { candidates.append(URL(fileURLWithPath: named)) }
        // Resolved: a tab runs `fd-guide` through a symlink in a directory that holds no `flightdeck`.
        if let guideExecutable {
            candidates.append(guideExecutable.resolvingSymlinksInPath().deletingLastPathComponent().appendingPathComponent("flightdeck"))
        }
        candidates += (environment["PATH"] ?? "").split(separator: ":")
            .map { URL(fileURLWithPath: String($0), isDirectory: true).appendingPathComponent("flightdeck") }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// What `brief request-confirm` exits with when the person was never asked, or never answered.
    public static let unreachable: Int32 = 69

    /// The answers `guide-start` acts on (0 confirmed, 1 keep editing, 2 a refused project, 3 no brief)
    /// pass through, and anything else is `unreachable`. A killed child's status is its signal's number:
    /// relayed as is, SIGHUP's 1 would say the person chose to keep editing.
    public static func exitCode(reason: Process.TerminationReason, status: Int32) -> Int32 {
        reason == .exit && (0...3).contains(status) ? status : unreachable
    }
}
