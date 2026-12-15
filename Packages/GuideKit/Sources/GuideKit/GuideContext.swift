import Foundation

/// A project that has opted into guided mode: it holds a `.guide/` folder at its root.
public struct GuideProject: Equatable, Sendable {
    public let root: URL
    public init(root: URL) { self.root = root }

    public var guideDirectory: URL { root.appendingPathComponent(".guide", isDirectory: true) }
    public var briefURL: URL { guideDirectory.appendingPathComponent("direction.md") }
    public var confirmationURL: URL { guideDirectory.appendingPathComponent("direction.confirmed.json") }
    public var decisionsURL: URL { guideDirectory.appendingPathComponent("decisions.md") }

    /// Walks up from `start` to the nearest directory holding `.guide/`; nil if none. An agent's
    /// cwd is usually a subfolder, so matching only `start` would miss the project from `src/`.
    public static func locate(from start: URL) -> GuideProject? {
        var dir = start.standardizedFileURL
        while true {
            var isDir: ObjCBool = false
            let guide = dir.appendingPathComponent(".guide").path
            if FileManager.default.fileExists(atPath: guide, isDirectory: &isDir), isDir.boolValue {
                return GuideProject(root: dir)
            }
            // Standardize: "/".deletingLastPathComponent() is "/..", which never equals "/", so
            // without it a start with no `.guide/` above it loops forever instead of returning nil.
            let parent = dir.deletingLastPathComponent().standardizedFileURL
            if parent.path == dir.path { return nil }
            dir = parent
        }
    }
}

/// What a hook knows about the tab it runs in, read from the environment the app launched the tab
/// with. Only the exact values count, so a stray `FD_GUIDED=true` cannot switch guidance on.
public struct GuideContext: Equatable, Sendable {
    public let guided: Bool
    public let explainMore: Bool
    public let isWorker: Bool
    public let project: GuideProject?

    /// The environment-only half, so a hook can rule a tab out before walking the filesystem.
    public static func isGuided(environment: [String: String]) -> Bool { environment["FD_GUIDED"] == "1" }
    public static func isWorker(environment: [String: String]) -> Bool { environment["FD_GUIDE_ROLE"] == "worker" }

    public static func current(environment: [String: String], cwd: URL) -> GuideContext {
        GuideContext(
            guided: isGuided(environment: environment),
            explainMore: environment["FD_GUIDE_EXPLAIN"] == "more",
            isWorker: isWorker(environment: environment),
            project: GuideProject.locate(from: cwd))
    }
}
