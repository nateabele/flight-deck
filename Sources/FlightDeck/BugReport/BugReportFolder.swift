import Foundation

/// Where collected reports live until they are sent, discarded or a week old:
/// `Bug Reports/<id>/{files,bundle.zip}`, readable by this user only.
enum BugReportFolder {
    static let maxAge: TimeInterval = 7 * 86_400

    static func make(in reports: URL) throws -> (files: URL, zip: URL) {
        let home = reports.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let files = home.appendingPathComponent("files", isDirectory: true)
        let privately: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true, attributes: privately)
        // The attributes above reach only folders this call made.
        for folder in [reports, home, files] { try FileManager.default.setAttributes(privately, ofItemAtPath: folder.path) }
        // A backup would keep for years what is deleted here after a week.
        var excluded = URLResourceValues(), kept = reports
        excluded.isExcludedFromBackup = true
        try kept.setResourceValues(excluded)
        return (files, home.appendingPathComponent("bundle.zip"))
    }

    /// A file's name in the bundle. The zip is unpacked on the maintainer's machine, where agents
    /// work: a hidden file would go unseen, and one named for an agent's instructions could be taken
    /// for them. No source is called either today; this keeps the next one from being.
    static func entryName(_ name: String) -> String {
        let visible = String(name.drop { $0 == "." })
        let instructions: Set<String> = ["claude.md", "claude.local.md", "agents.md", "agents.override.md", "agent.md", "gemini.md", "grok.md", "skill.md",
                                         "copilot-instructions.md", "conventions.md", "cursorrules", "windsurfrules", "clinerules", "mcp.json"]
        return visible.isEmpty || visible != name || instructions.contains(visible.lowercased()) ? "file-" + visible : name
    }

    /// Deletes the report's whole folder, and only if it is one `make` could have made: a bundle is
    /// a plain value, and a wrong path in it must not cost the user a directory.
    static func remove(_ bundle: BugReportBundle) {
        let home = bundle.directory.deletingLastPathComponent().standardizedFileURL
        guard bundle.directory.lastPathComponent == "files", UUID(uuidString: home.lastPathComponent) != nil,
              bundle.zip.deletingLastPathComponent().standardizedFileURL == home else { return }
        try? FileManager.default.removeItem(at: home)
    }

    /// A report nobody sent or discarded (the app quit under the sheet).
    static func prune(_ reports: URL, now: Date = Date()) {
        let found = (try? FileManager.default.contentsOfDirectory(at: reports, includingPropertiesForKeys: [.creationDateKey])) ?? []
        for home in found where UUID(uuidString: home.lastPathComponent) != nil {
            guard let made = (try? home.resourceValues(forKeys: [.creationDateKey]))?.creationDate, now.timeIntervalSince(made) > maxAge else { continue }
            try? FileManager.default.removeItem(at: home)
        }
    }

    /// Now and every six hours, so an app left open for weeks keeps the promise too.
    static func keepPruned(_ reports: URL) {
        Task.detached(priority: .background) {
            while !Task.isCancelled {
                prune(reports)
                try? await Task.sleep(for: .seconds(6 * 3600))
            }
        }
    }
}

/// Which build this is, as the report and its `meta` name it.
struct BugReportApp: Encodable, Sendable {
    var version, build, macOS, configuration, model, architecture: String
    var processors: Int, memoryGB: Int
    var installed: Bool

    /// `26.5.1`, without the build the app's own report also names.
    static var macOSVersion: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }

    static var current: BugReportApp {
        let info = Bundle.main.infoDictionary ?? [:]
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var model = [CChar](repeating: 0, count: max(1, size))
        sysctlbyname("hw.model", &model, &size, nil, 0)
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        let process = ProcessInfo.processInfo
        return BugReportApp(
            version: info["CFBundleShortVersionString"] as? String ?? "unknown", build: info["CFBundleVersion"] as? String ?? "unknown",
            macOS: process.operatingSystemVersionString.replacingOccurrences(of: "Version ", with: ""),
            configuration: SessionDaemon.isDebugBuild ? "Debug" : "Release", model: String(cString: model), architecture: architecture,
            processors: process.processorCount, memoryGB: Int(process.physicalMemory >> 30),
            installed: Bundle.main.bundlePath.hasPrefix("/Applications/"))
    }
}
