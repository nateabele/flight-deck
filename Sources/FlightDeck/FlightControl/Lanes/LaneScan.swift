import Foundation
import IntakeKit

/// What a checkout has that its settings for separate branches are proposed from. Walks every folder that git
/// ignores, so it runs only when a person opens those settings.
struct LaneScan: Equatable, Sendable {
    /// What git ignores and a branch may get a copy of, with sizes.
    var ignored: [LaneProposal.Ignored] = []
    var proposal = LaneSettings()
    /// The sizes of what was asked for beside that, when something in the checkout matches it.
    var others: [String: Int64] = [:]

    /// A script that names a folder is short. This is only against a file that is no script.
    private static let longestScript = 1_000_000

    /// `copy`: what the settings copy now, which need not be a path that git lists.
    static func run(project: String, copy: [String] = [], runner: CommandRunner = SystemCommandRunner(), git: LandingGit = LandingGit()) async -> LaneScan {
        async let ignored = LaneWorktree(runner: runner).ignored(in: project)
        async let files = tracked(in: project, runner: runner)
        async let main = git.branch(of: project)
        let root = URL(fileURLWithPath: project, isDirectory: true)
        let scripts = await files.filter { $0.hasPrefix("scripts/") }.compactMap { path -> String? in
            let url = root.appendingPathComponent(path)
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), size.isRegularFile == true,
                  (size.fileSize ?? 0) <= longestScript else { return nil }
            return try? String(contentsOf: url, encoding: .utf8)
        }
        let copyable = await ignored.filter { LaneSettings.copyProblem($0.path) == nil }
        let listed = Set(copyable.map(\.path))
        return await LaneScan(ignored: copyable,
                              proposal: LaneProposal.propose(ignored: copyable, files: files, scripts: scripts, main: main),
                              others: LaneWorktree(runner: runner).sizes(of: copy.filter { !listed.contains($0) }, in: project))
    }

    private static func tracked(in project: String, runner: CommandRunner) async -> Set<String> {
        // Nothing inherited may re-aim git at another repository.
        let environment = LoginShellPath.repairing(ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") })
        guard let out = try? await runner.run(executable: "git", arguments: ["ls-files", "-z"], cwd: URL(fileURLWithPath: project, isDirectory: true),
                                              environment: environment, processGroup: true, onSpawn: nil), out.exitCode == 0 else { return [] }
        return Set(out.stdout.split(separator: 0).map { String(decoding: $0, as: UTF8.self) })
    }
}
