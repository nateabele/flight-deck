import Foundation
import os

/// Gives agy (the Gemini tab's CLI) Flight Deck's skills and session-start orientation.
///
/// **Why files in the user's agy config, and only there.** agy 1.4.12 has no per-session way to
/// load anything: `--settings` takes no skills, plugins or hooks key, `--add-dir` does not scan
/// `.agents/`, and no environment variable relocates the config (probed). It discovers skills and
/// plugins in a repository's `.agents/` and in `~/.gemini/config/`. A repository is the user's
/// project, so Flight Deck writes into `~/.gemini/config/`, as it writes skills into a codex home,
/// under the same managed-folder contract (`CodexBundledSkill`): a `flightdeck-` prefix, a digest
/// sidecar, and a folder the user edited or deleted is left as they left it.
///
/// - Skills: `AgentOrientation.agySkills` into `~/.gemini/config/skills/flightdeck-<name>/`.
/// - Orientation: a plugin, `~/.gemini/config/plugins/flightdeck-orientation/`, whose
///   `hooks.json` runs `session-start.sh` on SessionStart. agy reads context only from JSON on
///   the hook's stdout (`{"injectSteps":[{"systemMessage":{"systemMessage":…}}]}`; plain text is
///   ignored), so the JSON is rendered here, once, and the script only prints it. agy runs a hook
///   in the folder that holds its `hooks.json`, so the command is relative.
/// - Locks: the same plugin asks Flight Deck before agy edits a file, with a copy of the Claude
///   plugin's `scripts/lock-edit.sh`. A copy, so a deleted Flight Deck leaves no hook that fails.
///
/// A plugin in the user's config loads in every agy session, not only Flight Deck's tabs. The
/// script prints only when `FLIGHT_DECK_SESSION_ID` is set, which Flight Deck sets in its tabs, so
/// an agy the user runs elsewhere hears nothing; `lock-edit.sh` has its own check. The skills stay
/// visible there; they say what to do when `flightdeck` is not on PATH.
enum AgyOrientation {
    static let plugin = CodexBundledSkill(name: "orientation", container: "plugins", marker: "plugin.json")
    static let scriptName = "session-start.sh"
    static let editScriptName = "lock-edit.sh"
    /// agy 1.5.25 edits with the first two (probed). The rest are older names still in its binary.
    static let editTools = ["write_file", "edit_file", "write_to_file", "replace_file_content", "multi_replace_file_content"]

    private static let logger = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "gemini")

    /// agy's user-level customization root inside a gemini home (`~/.gemini`).
    static func configRoot(home: URL) -> URL {
        home.appendingPathComponent("config", isDirectory: true)
    }

    /// The plugin's files for `text`, with the pre-edit hook when there is an `editScript` to run.
    static func pluginEntries(text: String, editScript: Data? = nil) throws -> [CodexBundledSkill.Entry] {
        let manifest = try JSONSerialization.data(withJSONObject: ["name": plugin.directoryName], options: [.sortedKeys])
        var events: [String: Any] = ["SessionStart": [["type": "command", "command": "./\(scriptName)", "timeout": 10]]]
        if editScript != nil {
            // Through bash, not the script's own executable bit, which is set only after the folder
            // is in place. `-p` for the reason the script's header gives.
            events["PreToolUse"] = [[
                "matcher": editTools.joined(separator: "|"),
                "hooks": [["type": "command", "command": "/bin/bash -p ./\(editScriptName) gemini", "timeout": 5]],
            ]]
        }
        let hooks = try JSONSerialization.data(withJSONObject: ["flightdeck": events], options: [.sortedKeys, .withoutEscapingSlashes])
        let context = try JSONSerialization.data(withJSONObject: [
            "injectSteps": [["systemMessage": ["systemMessage": text]]],
        ], options: [.sortedKeys, .withoutEscapingSlashes])
        let script = """
        #!/bin/sh
        # Flight Deck's session-start orientation for agy. Silent outside a Flight Deck tab.
        [ -n "$FLIGHT_DECK_SESSION_ID" ] || exit 0
        cat ./session-start.json 2>/dev/null
        exit 0

        """
        return [
            .init(path: "plugin.json", data: manifest),
            .init(path: "hooks.json", data: hooks),
            .init(path: "session-start.json", data: context),
            .init(path: scriptName, data: Data(script.utf8)),
        ] + (editScript.map { [CodexBundledSkill.Entry(path: editScriptName, data: $0)] } ?? [])
    }

    /// Installs the plugin into `home` and makes its script executable. Returns what the install did.
    @discardableResult
    static func installPlugin(text: String, home: URL, editScript: Data? = nil) throws -> CodexBundledSkill.Outcome {
        let root = configRoot(home: home)
        let outcome = try plugin.install(entries: pluginEntries(text: text, editScript: editScript), codexHome: root)
        if outcome == .installed || outcome == .refreshed {
            let script = plugin.directory(codexHome: root).appendingPathComponent(scriptName)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        }
        return outcome
    }

    /// The production entry point, from `GeminiAdapter.prepare`: skills and plugin, off the main
    /// actor and bounded, never throwing, and never from a Debug build (all for the reasons
    /// `CodexBundledSkill.installOffMainActor` gives).
    static func installOffMainActor(home: URL, bundle: Bundle = .main,
                                    debugBuild: Bool = SessionDaemon.isDebugBuild) async {
        guard !debugBuild else { return }
        let root = configRoot(home: home)
        await CodexBundledSkill.installOffMainActor(
            skills: AgentOrientation.agySkills, codexHome: root, bundle: bundle, debugBuild: debugBuild)
        guard let text = AgentOrientation.text(root: AgentOrientation.root(bundle: bundle)) else { return }
        let editScript = AgentOrientation.lockEditScript(bundle: bundle)
        await AgentOrientation.bounded(seconds: 2) {
            do {
                let outcome = try installPlugin(text: text, home: home, editScript: editScript.flatMap { try? Data(contentsOf: $0) })
                logger.info("agy orientation plugin in \(root.path, privacy: .public): \(String(describing: outcome), privacy: .public)")
            } catch {
                logger.error("could not install the agy orientation plugin into \(root.path, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
    }
}
