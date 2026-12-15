import Foundation
import GuideKit
import HostKit

/// Flight Deck's two files in a grok home, for `/switch-account` and the pre-edit hook, beside the
/// skills `AgentOrientation` copies there:
///
/// - `$GROK_HOME/commands/switch-account.md`, which puts `/switch-account` in grok's `/` menu
///   (grok lists flat `commands/*.md` files; probed on 1.0.77). Its body is only the FALLBACK, run
///   by the model when the hook below is not active; see `AccountPromptHook`.
/// - `$GROK_HOME/hooks/flightdeck.json`, two blocking hooks. `PreToolUse` runs
///   `scripts/lock-edit.sh grok`, for every tool: the CLI it runs picks out the edits, because
///   grok's edit tools are not all known. `UserPromptSubmit` runs
///   `scripts/prompt-hook.sh grok`. It answers `/switch-account` before the model sees it, and is a
///   no-op outside a Flight Deck tab (the script checks the tab's environment). grok has no
///   per-session hook injection (`GrokStatusFold`'s ruling), so this is a file in the user's own
///   grok config: it shows in `/hooks` and outlives Flight Deck. The product owner accepted that
///   for this feature.
///
/// **Ownership.** `flightdeck.json` is ours by name, and our hooks in it are rewritten whenever they
/// differ (the materialized plugin path moves between builds). A hook the user added to it is kept,
/// and a file we cannot read is left alone. `switch-account.md` is a generic name, so it is
/// ours only while it carries `managedMarker`; a file without it is the user's own and is left
/// alone. A link in either place is never written through.
///
/// A guided tab's start adds a third file, the guide's two gates (`installGuideHooks`).
enum GrokHomeFiles {
    static let commandPath = "commands/switch-account.md"
    static let hooksPath = "hooks/flightdeck.json"
    static let guideHooksPath = "hooks/flightdeck-guide.json"
    static let guideSidecarPath = "hooks/.flightdeck-guide.managed"
    static let managedMarker = "<!-- flightdeck:managed -->"

    enum Outcome: Equatable {
        case installed, refreshed, current
        /// Not ours to replace: a `switch-account.md` with no marker, or a `flightdeck.json` we cannot read.
        case userOwned
        /// A guide hooks file the user changed or deleted. Nothing was written.
        case userEdited, userDeleted
        /// The path (or its folder) is a link or a file. Nothing was written.
        case unsafe
    }

    /// The command's text. `$ARGUMENTS` is grok's own placeholder for what followed the command.
    static let commandText = """
        ---
        description: Move this conversation to another account
        argument-hint: [email | account | pool]
        ---
        \(managedMarker)
        Flight Deck normally answers /switch-account itself, before you see it. If you are reading
        this, that did not happen. Do this and nothing else:

        - If the user gave no argument, run `flightdeck account pick`. It opens Flight Deck's account
          picker over this tab. Tell the user to choose there.
        - If the user gave one (`$ARGUMENTS`), run `flightdeck account switch -- $ARGUMENTS`.

        Then report the one line it printed, and stop. Do not continue the previous task: moving the
        conversation ends this turn and resumes it on the other account.

        If `flightdeck` is not on PATH, this is not a Flight Deck tab; say so.

        """

    /// `file`, a parsed hooks file, with our hooks in it for the script at `script` and the edit
    /// script beside it, and every other hook kept. nil when it is not a hooks file. The commands
    /// are shell-quoted: the materialized copy lives under `Application Support`, and grok runs the
    /// string through a shell.
    static func addingHooks(script: URL, to file: [String: Any]) -> [String: Any]? {
        guard var events = (file["hooks"] ?? [String: Any]()) as? [String: Any] else { return nil }
        let ours: [(String, URL?)] = [("UserPromptSubmit", script), ("PreToolUse", AgentOrientation.lockEditScript(beside: script))]
        for (event, script) in ours {
            guard var groups = (events[event] ?? [[String: Any]]()) as? [[String: Any]] else { return nil }
            groups = groups.compactMap(withoutOurHooks)
            if let script {
                groups.insert(["hooks": [["type": "command", "command": ShellQuote.quoted(script.path) + " grok"]]], at: 0)
            }
            events[event] = groups.isEmpty ? nil : groups
        }
        var file = file
        file["hooks"] = events
        return file
    }

    /// `group` without the hooks an earlier install wrote; nil when they were all it held.
    private static func withoutOurHooks(_ group: [String: Any]) -> [String: Any]? {
        guard let handlers = group["hooks"] as? [[String: Any]] else { return group }
        let kept = handlers.filter { !isOurs($0["command"] as? String ?? "") }
        if kept.count == handlers.count { return group }
        var group = group
        group["hooks"] = kept
        return kept.isEmpty ? nil : group
    }

    /// Whether `command` is, whole, one an install writes: one of our scripts, quoted as `ShellQuote`
    /// quotes it, in the materialized plugin folder or the bundle's. A wrapper around one is the user's.
    private static func isOurs(_ command: String) -> Bool {
        command.range(of: #"^'(?:[^'\\]|'\\['\\]')*/(?:ClaudePlugin|claude-plugin-\w+)/scripts/(?:prompt-hook|lock-edit)\.sh' grok$"#,
                      options: .regularExpression) != nil
    }

    /// Brings both files up to date in `home`. Each is attempted whatever the other did.
    @discardableResult
    static func install(home: URL, script: URL) -> (command: Outcome, hooks: Outcome) {
        (command: attempt { try installCommand(home: home) },
         hooks: attempt { try installHooks(home: home, script: script) })
    }

    static func installCommand(home: URL) throws -> Outcome {
        let file = home.appendingPathComponent(commandPath)
        switch CodexBundledSkill.kind(of: file) {
        case .link, .directory, .other: return .unsafe
        case .missing:
            return try write(Data(commandText.utf8), to: file, outcome: .installed)
        case .file:
            guard let existing = try? String(contentsOf: file, encoding: .utf8),
                  existing.contains(managedMarker) else { return .userOwned }
            return try write(Data(commandText.utf8), to: file, outcome: .refreshed)
        }
    }

    static func installHooks(home: URL, script: URL) throws -> Outcome {
        let file = home.appendingPathComponent(hooksPath)
        let data: Data?
        switch CodexBundledSkill.kind(of: file) {
        case .link, .directory, .other: return .unsafe
        case .missing: data = Data()
        case .file: data = try? Data(contentsOf: file)
        }
        // A file with nothing in it is as good as none.
        let empty = data?.allSatisfy { [0x09, 0x0A, 0x0D, 0x20].contains($0) } ?? false
        let existing = empty ? [:] : data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        guard let existing, let hooks = addingHooks(script: script, to: existing) else {
            NSLog("[GrokHomeFiles] left \(file.path) alone: it is not a hooks file Flight Deck can read")
            return .userOwned
        }
        // Compared as values, so a file the user laid out their own way is not rewritten for that.
        if (hooks as NSDictionary).isEqual(to: existing) { return .current }
        return try write(json(hooks), to: file, outcome: empty ? .installed : .refreshed)
    }

    private static func json(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(
            withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) + Data("\n".utf8)
    }

    // MARK: The guide's hooks

    /// The guide's question and end-of-turn gates, run by the guide pack's `fd-guide-hook`. Probed on
    /// grok 1.0.30: grok obeys claude's answers for both.
    ///
    /// Every grok on the account loads this file. The script prints nothing without `FD_GUIDED=1`, and
    /// the command checks that it exists, because one that moved with an app update would otherwise
    /// show as a failed hook in a developer's tab.
    static func guideHooksJSON(script: URL) throws -> Data {
        let path = ShellQuote.quoted(script.path)
        func handlers(_ hook: HookName) -> [[String: Any]] {
            [["type": "command", "command": "if [ -x \(path) ]; then \(path) \(hook.rawValue) grok; fi", "timeout": 10]]
        }
        return try json(["hooks": [
            "PreToolUse": [["matcher": HookCodecs.questionTools(for: .grok).sorted().joined(separator: "|"),
                            "hooks": handlers(.askGate)]],
            "Stop": [["hooks": handlers(.stopGate)]],
        ]])
    }

    /// Brings `flightdeck-guide.json` up to date under `CodexBundledSkill`'s contract: a digest of
    /// what was last written sits beside it, so a file the user changed or deleted stays that way.
    /// grok loads only `hooks/*.json`, so it never reads the digest.
    static func installGuideHooks(home: URL, script: URL) throws -> Outcome {
        let file = home.appendingPathComponent(guideHooksPath), sidecar = home.appendingPathComponent(guideSidecarPath)
        let ours = try guideHooksJSON(script: script), digest = Data((CodexBundledSkill.digest(ours) + "\n").utf8)
        let recorded: Data?
        switch CodexBundledSkill.kind(of: sidecar) {
        case .link, .directory, .other: return .unsafe
        case .missing: recorded = nil
        case .file: recorded = try Data(contentsOf: sidecar)
        }
        let outcome: Outcome
        switch CodexBundledSkill.kind(of: file) {
        case .link, .directory, .other: return .unsafe
        case .missing:
            guard recorded == nil else { return .userDeleted }
            outcome = try write(ours, to: file, outcome: .installed)
        case .file:
            let existing = try Data(contentsOf: file)
            // Equal to ours is ours whatever the digest says: a crash between the two writes leaves
            // the new file with the old digest, and it would read as the user's edit for good.
            if existing != ours {
                guard let recorded else { return .userOwned }
                guard recorded == Data((CodexBundledSkill.digest(existing) + "\n").utf8) else { return .userEdited }
            }
            outcome = try write(ours, to: file, outcome: .refreshed)
        }
        guard outcome != .unsafe else { return outcome }
        if recorded != digest { _ = try write(digest, to: sidecar, outcome: outcome) }
        return outcome
    }

    /// Writes only when the bytes differ: grok reads its hooks live, and a rewrite of identical
    /// bytes on every tab launch is churn for nothing.
    private static func write(_ data: Data, to file: URL, outcome: Outcome) throws -> Outcome {
        if (try? Data(contentsOf: file)) == data { return .current }
        let folder = file.deletingLastPathComponent()
        // A link where the folder should be (`hooks` -> somewhere else) is the user's arrangement.
        switch CodexBundledSkill.kind(of: folder) {
        case .directory, .missing: break
        case .link, .file, .other: return .unsafe
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
        return outcome
    }

    private static func attempt(_ body: () throws -> Outcome) -> Outcome {
        do { return try body() } catch {
            NSLog("[GrokHomeFiles] could not write a file: \(error)")
            return .unsafe
        }
    }
}
