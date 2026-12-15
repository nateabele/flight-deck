import CryptoKit
import Foundation

/// Where the app says that guided mode was switched off for a project whose tabs are still running.
/// Their hooks know only what they were launched with, so without it they went on refusing
/// questions until each tab was reopened.
///
/// One small file for each project that is off, named by a digest of the project's path, because the
/// app writes it and a hook in another process finds it. No file, or one that cannot be read, says
/// nothing, and the tab stays as it was launched.
public struct GuideOffMarker: Equatable, Sendable {
    /// Names the project's file. A codex hook is given the folder instead: codex trusts one command
    /// per hook for all its threads, so the command cannot name a project.
    public static let key = "FD_GUIDE_OFF"

    public let folder: URL
    public init(folder: URL) { self.folder = folder }

    /// Links are resolved, because an agent reports its folder resolved and the person may have
    /// opened the project through a link.
    public func file(for project: String) -> URL {
        let path = URL(fileURLWithPath: project).standardizedFileURL.resolvingSymlinksInPath().path
        let digest = SHA256.hash(data: Data(path.utf8)).prefix(16)
        return folder.appendingPathComponent(digest.map { String(format: "%02x", $0) }.joined())
    }

    public func write(for project: String) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(Self.content.utf8).write(to: file(for: project), options: .atomic)
    }

    public func clear(for project: String) { try? FileManager.default.removeItem(at: file(for: project)) }

    private static let content = "off\n"

    /// Whether the project of a process with this environment, working in `cwd`, was switched off.
    static func isOff(environment: [String: String], cwd: URL) -> Bool {
        guard let path = environment[key], !path.isEmpty else { return false }
        let named = URL(fileURLWithPath: path)
        func saysOff(_ file: URL) -> Bool { (try? String(contentsOf: file, encoding: .utf8)) == content }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) else { return false }
        guard isFolder.boolValue else { return saysOff(named) }
        // An agent is usually in a subfolder of its project, so every folder above it is asked too.
        let markers = GuideOffMarker(folder: named)
        var dir = cwd.standardizedFileURL.resolvingSymlinksInPath()
        while true {
            if saysOff(markers.file(for: dir.path)) { return true }
            let parent = dir.deletingLastPathComponent().standardizedFileURL
            if parent.path == dir.path { return false }
            dir = parent
        }
    }
}
