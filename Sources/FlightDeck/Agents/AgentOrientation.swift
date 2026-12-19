import Foundation
import IntakeKit

/// What every agent tab learns about Flight Deck when it starts, whichever agent runs in it: the
/// bundled skills (`skills/<name>/SKILL.md`) and the session-start orientation
/// (`context/session-start.md`). Both live in the Claude plugin folder, so there is one copy of
/// each text and the agents cannot drift apart.
///
/// How each agent receives them:
/// - claude: the plugin itself, through `--plugin-dir`; `hooks.json` runs
///   `scripts/session-start.sh` on SessionStart, which prints the orientation.
/// - codex: `CodexBundledSkill.launchSet` copies the skills into the account's codex home; the
///   orientation is injected into the thread as a developer message (`thread/inject_items`,
///   `CodexAdapter.prepare`), which adds to the user's own instructions rather than replacing them.
/// - OpenCode: `openCodeConfigContent` adds the skills folder and the orientation file to the
///   server's config, additively (`OpenCodeServer.spawn`).
/// - Gemini (agy): skills and an env-gated SessionStart plugin in `~/.gemini/config`
///   (`AgyOrientation`).
/// - grok: skills in `$GROK_HOME/skills`; the orientation as `--rules` on the launch command
///   (`GrokAdapter.rulesFlag`).
///
/// `/switch-account` is not a skill but a hook, per agent (the `switch-account` skill is only its
/// model fallback, in `agent-skills/` so claude never loads it: claude refuses a plugin command
/// that shares a name with one of the plugin's own skills). Claude draws its own pane from a
/// function hook (`hooks/switch-account.tsx`).
/// Neither codex nor grok lets a third party draw one, so each runs `scripts/prompt-hook.sh`,
/// which blocks the prompt and has Flight Deck show its own picker (`AccountPromptHook`):
/// - codex: a `UserPromptSubmit` hook in the `config` of `thread/start` and `thread/resume`
///   (`CodexSwitchAccountHook`), trusted through the app-server, so `config.toml` and `hooks.json`
///   are not edited by hand.
/// - grok: `$GROK_HOME/commands/switch-account.md` and `$GROK_HOME/hooks/flightdeck.json`
///   (`GrokHomeFiles`).
///
/// In a Flight Control project, each agent but OpenCode asks Flight Deck before it edits a file,
/// through its own pre-edit hook and `scripts/lock-edit.sh`:
/// - claude: the plugin's `hooks.json`.
/// - codex and grok: beside the `/switch-account` hook, in the same thread config and the same file.
/// - Gemini (agy): in the orientation plugin, which carries a copy of the script (`AgyOrientation`).
///
/// A tab in a guided project is also told about the guide (`GuideLaunch.orientation`) and can see
/// its skills (`CodexBundledSkill.guideSet`); a swarm worker has its own text. No other tab's launch changes:
/// - grok: the same `--rules`, reading a second file (`GrokAdapter.guideFile`), and the guide's gates
///   as hooks (`GrokHomeFiles.installGuideHooks`).
/// - Gemini (agy): the same plugin, which prints the longer text only under `FD_GUIDED=1`.
/// - OpenCode: a message that starts no turn, in each new session (`OpenCodeAdapter.guideOrientation`),
///   because `instructions` belongs to a server that other projects share.
/// - codex: see `SessionStore.guiding`; claude: the pack is a second plugin (`GuideLaunch.claudeOptions`).
///
/// The paths are the materialized plugin copy, not the app bundle: that copy keeps one path across
/// app updates and swaps (`ClaudePluginLocation.materializedDirectory`), which matters to a server
/// that outlives the app. When the copy has no orientation yet (a first launch with a reset
/// state), the bundle's own folder is used.
enum AgentOrientation {
    static let contextPath = "context/session-start.md"
    static let skillsPath = "skills"
    /// Skills for every agent but claude, which loads only `skills/`.
    static let agentSkillsPath = "agent-skills"

    /// The plugin folder whose `skills/` and `context/` the agents are pointed at.
    static func root(bundle: Bundle = .main,
                     materialized: URL = ClaudePluginLocation.materializedDirectory) -> URL? {
        if FileManager.default.fileExists(atPath: materialized.appendingPathComponent(contextPath).path) {
            return materialized
        }
        return ClaudePluginLocation.directory(bundle: bundle)
    }

    /// The hook script codex and grok run for `/switch-account`, or nil when no plugin folder has it.
    /// The materialized copy first, for the path that survives app updates; the bundle's own when
    /// the copy lacks the script (a first launch, or a copy from before the script shipped, which
    /// the next startup refresh replaces).
    static func promptHookScript(bundle: Bundle = .main,
                                 materialized: URL = ClaudePluginLocation.materializedDirectory) -> URL? {
        script("prompt-hook.sh", bundle: bundle, materialized: materialized)
    }

    private static let lockEditName = "lock-edit.sh"

    /// The pre-edit hook's script, found as `promptHookScript` is.
    static func lockEditScript(bundle: Bundle = .main,
                               materialized: URL = ClaudePluginLocation.materializedDirectory) -> URL? {
        script(lockEditName, bundle: bundle, materialized: materialized)
    }

    /// The pre-edit hook's script in the folder of `script`, or nil when it is not there: a plugin
    /// copy from before it shipped, where a hook naming it would fail on every edit.
    static func lockEditScript(beside script: URL) -> URL? {
        let edit = script.deletingLastPathComponent().appendingPathComponent(lockEditName)
        return FileManager.default.isExecutableFile(atPath: edit.path) ? edit : nil
    }

    private static func script(_ name: String, bundle: Bundle, materialized: URL) -> URL? {
        for root in [materialized, ClaudePluginLocation.directory(bundle: bundle)] {
            guard let script = root?.appendingPathComponent("scripts/\(name)"),
                  FileManager.default.isExecutableFile(atPath: script.path) else { continue }
            return script
        }
        return nil
    }

    /// The orientation file itself, or nil when no plugin folder carries a non-empty one.
    static func file(root: URL?) -> URL? {
        guard let root, text(root: root) != nil else { return nil }
        return root.appendingPathComponent(contextPath)
    }

    /// The orientation text, or nil when no plugin folder carries it.
    static func text(root: URL?) -> String? {
        guard let root else { return nil }
        guard let text = try? String(contentsOf: root.appendingPathComponent(contextPath), encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - Files in an agent's home

    /// The skills copied into a grok or gemini home: the launch set plus `peer-messaging`, which
    /// works through the `flightdeck peer` CLI in any tab. (codex gets `peer-messaging` from
    /// `PeerMessagingService` instead, once its tab can be reached.) Without it, the orientation
    /// names a skill those agents do not have, which the in-app smoke test showed.
    static let homeSkills = CodexBundledSkill.launchSet + [.peerMessaging]

    /// What agy gets: `homeSkills` without `switch-account`. agy has one keyring account and no
    /// conversation transfer (`GeminiAdapter.conversationTransfer` is nil), so a skill that tells
    /// the model to move the conversation could only ever be refused.
    static let agySkills = homeSkills.filter { $0 != .switchAccount }

    /// Brings Flight Deck's files up to date in `home` for an agent that mints its own
    /// conversation id. `SessionStore.createSession` calls this before such a tab launches,
    /// because that path never reaches `AgentAdapter.prepare`. codex installs from its stack
    /// (`SessionStore.startCodex`), claude and OpenCode take everything at launch, so they
    /// need nothing here. Bounded, never throwing, skipped in Debug builds. `materialized` is the
    /// plugin copy the grok hooks name; tests pass a folder of their own, because the real one is
    /// whatever build last refreshed it on this Mac.
    static func installForLaunch(agent: AgentID, home: URL, bundle: Bundle = .main,
                                 debugBuild: Bool = SessionDaemon.isDebugBuild,
                                 materialized: URL = ClaudePluginLocation.materializedDirectory) async {
        switch agent {
        case .grok:
            await CodexBundledSkill.installOffMainActor(
                skills: homeSkills, codexHome: home, bundle: bundle, debugBuild: debugBuild)
            // The same skip as the skills: the hook names the materialized plugin copy of THIS
            // build, and a Debug build rewriting it would repoint the release app's tabs.
            if !debugBuild, let script = promptHookScript(bundle: bundle, materialized: materialized) {
                await bounded(seconds: 2) { GrokHomeFiles.install(home: home, script: script) }
            }
        case .gemini:
            await AgyOrientation.installOffMainActor(home: home, bundle: bundle, debugBuild: debugBuild)
        default:
            break
        }
    }

    /// The guide skills, and grok's guide hooks, for the agents whose home `installForLaunch` fills.
    /// Apart from it because only a guided tab's start may put them there: the home is the account's,
    /// so a developer who never uses guided mode would otherwise see them listed in every tab. Once
    /// there they stay, and each does nothing in a project that is not guided.
    ///
    /// agy's plugin is brought up to date too. A restored tab never reaches `installForLaunch`, and a
    /// plugin written by an older build has no guided text to print.
    ///
    /// Returns whether every copy finished in time without an error, so that the caller can try again.
    /// A folder left alone because the user edited or deleted it counts as finished.
    @discardableResult
    static func installGuideSkills(agent: AgentID, home: URL, bundle: Bundle = .main,
                                   debugBuild: Bool = SessionDaemon.isDebugBuild) async -> Bool {
        switch agent {
        case .grok:
            let skills = await CodexBundledSkill.installOffMainActor(
                skills: CodexBundledSkill.guideSet, codexHome: home, bundle: bundle, debugBuild: debugBuild)
            guard !debugBuild, let script = GuidePluginLocation.hookScript(bundle: bundle) else { return skills }
            let hooks = await bounded(seconds: 2) { _ = try GrokHomeFiles.installGuideHooks(home: home, script: script) }
            return skills && hooks
        case .gemini:
            let skills = await CodexBundledSkill.installOffMainActor(
                skills: CodexBundledSkill.guideSet, codexHome: AgyOrientation.configRoot(home: home),
                bundle: bundle, debugBuild: debugBuild)
            let plugin = await AgyOrientation.installPluginOffMainActor(home: home, bundle: bundle, debugBuild: debugBuild)
            return skills && plugin
        default:
            return true
        }
    }

    // MARK: - Bounded disk work

    /// Runs `work` on a detached thread and returns when it finishes or after `seconds`,
    /// whichever comes first. For copies into an agent's home, which can sit on a stalled
    /// network volume: blocking file I/O cannot be cancelled, so a copy that loses the race
    /// finishes on its own, and a late copy is harmless. Returns whether `work` finished in time
    /// without throwing.
    @discardableResult
    static func bounded(seconds: Double, _ work: @escaping @Sendable () throws -> Void) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let once = Once(continuation)
            Thread.detachNewThread { once.resume((try? work()) != nil) }
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { once.resume(false) }
        }
    }

    /// Resumes its continuation exactly once; a second resume would crash.
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Bool, Never>?
        init(_ continuation: CheckedContinuation<Bool, Never>) { self.continuation = continuation }
        func resume(_ finished: Bool) {
            let pending: CheckedContinuation<Bool, Never>? = lock.withLock {
                defer { continuation = nil }
                return continuation
            }
            pending?.resume(returning: finished)
        }
    }

    // MARK: - OpenCode

    /// `OPENCODE_CONFIG_CONTENT` for the server: `existing` (a value the user's environment already
    /// set) with Flight Deck's two skills folders appended to `skills.paths` and the orientation file to
    /// `instructions`. opencode merges this layer over the user's own config files and joins
    /// `instructions` across layers (probed on 1.18.34), so nothing the user configured is
    /// replaced. An `existing` value that is not a JSON object is returned unchanged: a config we
    /// cannot read is not ours to rewrite.
    ///
    /// `guidePack` adds the guide's skills folder, and only that: every project on the account shares
    /// this server, so the guided orientation goes to each guided session instead.
    static func openCodeConfigContent(existing: String?, root: URL, guidePack: URL? = nil) -> String? {
        var object: [String: Any] = [:]
        if let existing, !existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let parsed = try? JSONSerialization.jsonObject(with: Data(existing.utf8)) as? [String: Any] else {
                return existing
            }
            object = parsed
        }
        let context = root.appendingPathComponent(contextPath).path
        var skillsTable = object["skills"] as? [String: Any] ?? [:]
        let folders = [root.appendingPathComponent(skillsPath), root.appendingPathComponent(agentSkillsPath)]
            + [guidePack?.appendingPathComponent(skillsPath)].compactMap { $0 }
        for folder in folders { skillsTable["paths"] = appending(folder.path, to: skillsTable["paths"]) }
        object["skills"] = skillsTable
        object["instructions"] = appending(context, to: object["instructions"])
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            return existing
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func appending(_ path: String, to value: Any?) -> [String] {
        let list = value as? [String] ?? []
        return list.contains(path) ? list : list + [path]
    }
}
