import Foundation
import IntakeKit

/// Whether a claude account has already said yes to a folder, read from its own config.
///
/// claude records folder trust per account — `projects[<path>].hasTrustDialogAccepted` in
/// `<home>/.claude.json` — so a folder trusted under one login is asked about again under every
/// other. Flight Deck carries the decision across by **answering the trust screen**, never by
/// writing the file: every running `claude` on that account holds the config in memory and
/// rewrites it whole, so an outside write is one save away from being lost, or from clobbering
/// theirs. Answering lets claude record the trust itself, the same way a click would.
///
/// Read only, and fails closed: an unreadable or unparseable config trusts nothing.
enum ClaudeFolderTrust {
    /// Whether the config at `config` trusts exactly `folder`.
    ///
    /// **The folder itself, never a folder above it**, though claude's own check walks up. A
    /// yes to `~/Projects` given under one login is a much wider grant than the question this
    /// screen asks, and carrying it to another login is a decision nobody made there.
    static func trusts(_ folder: String, configAt config: URL) -> Bool {
        guard let data = try? Data(contentsOf: config),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let projects = root["projects"] as? [String: Any],
              // The folder exactly as claude drew it, which is the key it writes. Not
              // `standardizedFileURL`: that drops `/private` from `/private/tmp/…`, and the key
              // claude wrote for the same folder keeps it.
              let entry = projects[folder] as? [String: Any]
        else { return false }
        return entry["hasTrustDialogAccepted"] as? Bool == true
    }

    /// The configs a claude account home stands for: `<home>/.claude.json`, plus `~/.claude.json`
    /// for the built-in home — which is where a `claude` started outside Flight Deck, with no
    /// `CLAUDE_CONFIG_DIR`, keeps that same account's config.
    static func configs(forHome home: URL, builtInHome: URL = AgentID.claude.builtInHome) -> [URL] {
        var configs = [home.appendingPathComponent(".claude.json")]
        if home.standardizedFileURL == builtInHome.standardizedFileURL {
            configs.append(home.deletingLastPathComponent().appendingPathComponent(".claude.json"))
        }
        return configs
    }

    /// Whether a yes given under one of `homes` answers the screen that asks about `folder`.
    ///
    /// A lane's folder counts as trusted when the project is: Flight Deck made that worktree from the
    /// project's own repository. No other worktree does, not even one beside it.
    ///
    /// Where a yes trusts a whole repository (`scope`), that repository must be the lane's project.
    /// For any other tab such a yes is wider than the trust of one folder, so it is left to a person.
    static func carries(to folder: String, scope: ScreenPromptReader.WorkspaceTrust.Scope, lane: LaneRef?, project: String,
                        homes: [URL]) -> Bool {
        guard let lane, isSame(folder, lane.worktree) else { return scope == .folder && anyTrusts(folder, homes: homes) }
        // claude keys its config by the real path, and a project can be open through a link.
        var spellings = [project]
        if let real = realpath(project, nil) {
            spellings.append(String(cString: real))
            free(real)
        }
        if case .repository(let repository) = scope {
            guard let repository, isSame(repository, project) else { return false }
            spellings.append(repository)
        }
        return spellings.contains { anyTrusts($0, homes: homes) }
    }

    private static func isSame(_ a: String, _ b: String) -> Bool {
        func real(_ path: String) -> String { URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath().path }
        return real(a) == real(b)
    }

    /// Whether any of `homes` trusts `folder`.
    static func anyTrusts(_ folder: String, homes: [URL]) -> Bool {
        homes.contains { home in configs(forHome: home).contains { trusts(folder, configAt: $0) } }
    }
}
