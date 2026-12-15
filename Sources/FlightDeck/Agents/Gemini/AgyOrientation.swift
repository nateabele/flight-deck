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
///
/// A plugin in the user's config loads in every agy session, not only Flight Deck's tabs. The
/// script prints only when `FLIGHT_DECK_SESSION_ID` is set, which Flight Deck sets in its tabs, so
/// an agy the user runs elsewhere hears nothing. The skills stay visible there; they say what to
/// do when `flightdeck` is not on PATH.
///
/// The guided orientation ships in the same plugin for every tab, and the script prints it only
/// under `FD_GUIDED=1`. Installing it for guided tabs alone would make the plugin's contents depend
/// on which tab started last, rewriting it under tabs already running.
enum AgyOrientation {
    static let plugin = CodexBundledSkill(name: "orientation", container: "plugins", marker: "plugin.json")
    static let scriptName = "session-start.sh"

    private static let logger = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "gemini")

    /// agy's user-level customization root inside a gemini home (`~/.gemini`).
    static func configRoot(home: URL) -> URL {
        home.appendingPathComponent("config", isDirectory: true)
    }

    /// The plugin's files for `text`, and for `guide` after it in a guided tab. The two are one
    /// rendered message: agy reads one JSON document from the hook.
    static func pluginEntries(text: String, guide: String? = nil) throws -> [CodexBundledSkill.Entry] {
        let manifest = try JSONSerialization.data(withJSONObject: ["name": plugin.directoryName], options: [.sortedKeys])
        let hooks = try JSONSerialization.data(withJSONObject: [
            "flightdeck": ["SessionStart": [["type": "command", "command": "./\(scriptName)", "timeout": 10]]],
        ], options: [.sortedKeys, .withoutEscapingSlashes])
        func context(_ message: String) throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "injectSteps": [["systemMessage": ["systemMessage": message]]],
            ], options: [.sortedKeys, .withoutEscapingSlashes])
        }
        let script = """
        #!/bin/sh
        # Flight Deck's session-start orientation for agy. Silent outside a Flight Deck tab.
        [ -n "$FLIGHT_DECK_SESSION_ID" ] || exit 0
        [ "$FD_GUIDED" = 1 ] && cat ./session-start-guided.json 2>/dev/null && exit 0
        cat ./session-start.json 2>/dev/null
        exit 0

        """
        var entries: [CodexBundledSkill.Entry] = [
            .init(path: "plugin.json", data: manifest),
            .init(path: "hooks.json", data: hooks),
            .init(path: "session-start.json", data: try context(text)),
            .init(path: scriptName, data: Data(script.utf8)),
        ]
        if let guide {
            entries.append(.init(path: "session-start-guided.json", data: try context(text + "\n\n" + guide)))
        }
        return entries
    }

    /// Installs the plugin into `home` and makes its script executable. Returns what the install did.
    @discardableResult
    static func installPlugin(text: String, guide: String? = nil, home: URL) throws -> CodexBundledSkill.Outcome {
        let root = configRoot(home: home)
        let outcome = try plugin.install(entries: pluginEntries(text: text, guide: guide), codexHome: root)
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
        await installPluginOffMainActor(home: home, bundle: bundle, debugBuild: debugBuild)
    }

    /// The plugin alone, under the same rules.
    static func installPluginOffMainActor(home: URL, bundle: Bundle = .main,
                                          debugBuild: Bool = SessionDaemon.isDebugBuild) async {
        guard !debugBuild, let text = AgentOrientation.text(root: AgentOrientation.root(bundle: bundle)) else { return }
        let root = configRoot(home: home)
        let guide = GuideLaunch.orientationText(guidePack: GuidePluginLocation.directory(bundle: bundle))
        await AgentOrientation.bounded(seconds: 2) {
            do {
                let outcome = try installPlugin(text: text, guide: guide, home: home)
                logger.info("agy orientation plugin in \(root.path, privacy: .public): \(String(describing: outcome), privacy: .public)")
            } catch {
                logger.error("could not install the agy orientation plugin into \(root.path, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
    }
}
