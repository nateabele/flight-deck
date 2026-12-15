import Foundation
import HostKit

/// Codex's half of `/switch-account`: a `UserPromptSubmit` hook that Flight Deck puts in the
/// `config` of every thread it starts or resumes on the shared daemon, and trusts through the
/// app-server. See `AccountPromptHook` for what the hook does and why it exists.
///
/// It carries the pre-edit hook too (`editCommand`, `scripts/lock-edit.sh`), because a thread's
/// `config` has one `hooks` table.
///
/// **Why not `hooks.json`.** That is the user's file, and a hook there would run in every codex
/// they start. A thread's own `config` is a session-flag layer (`codex -c hooks.…`): it lives and
/// dies with the thread Flight Deck loaded, and no other codex sees it. Probed on codex-cli 0.167.2:
/// `thread/start` and `thread/resume` both take `config.hooks`, and the hook then shows in
/// `hooks/list {threadId}` as `source: sessionFlags`, key
/// `/<session-flags>/config.toml:user_prompt_submit:0:0`.
///
/// **Why the hook is a command, with the CLI named in it.** It runs inside the shared app-server,
/// whose environment is whichever tab started it, so it cannot find the CLI or the control socket
/// from the environment; `scripts/prompt-hook.sh` takes both as arguments.
///
/// **Trust.** Codex runs a hook only once the user config holds `hooks.state."<key>".trusted_hash`
/// for it, and a session-flag hook is never trusted by itself; untrusted, the TUI asks the user to
/// review it. The hash depends only on the handler. `trustEdits` picks out THESE two hooks in
/// `hooks/list` and returns the `config/batchWrite` edits that trust them, with
/// `reloadUserConfig`, which takes effect on the already-loaded thread with no restart (probed).
/// It never touches another hook: an untrusted hook of the user's own stays untrusted.
struct CodexSwitchAccountHook: Equatable, Sendable {
    let script: URL
    let cli: URL
    /// Flight Deck's control socket, passed on so a Debug and a release app each answer their own
    /// tabs. nil leaves the CLI to find the default one.
    let socket: URL?

    /// The hook's `command`. Shell-quoted piece by piece: codex runs it through a shell, and the
    /// plugin copy sits under `Application Support`.
    var command: String { commandLine(script) }

    /// The pre-edit hook's `command`: `lock-edit.sh` beside `script`, or nil when it is not there.
    var editCommand: String? { AgentOrientation.lockEditScript(beside: script).map(commandLine) }

    private func commandLine(_ script: URL) -> String {
        var words = [ShellQuote.quoted(script.path), "codex", ShellQuote.quoted(cli.path)]
        if let socket { words.append(ShellQuote.quoted(socket.path)) }
        return words.joined(separator: " ")
    }

    /// The `hooks` table of a thread's `config`: both hooks in one, because
    /// `CodexAdapter.sessionParams` merges `hooks` as one key and keeps the first. `editHook` is only
    /// for a Flight Control tab's thread: codex runs it before every edit, and no other tab's edit can
    /// be refused.
    func config(editHook: Bool) -> [String: Any] {
        var table: [String: Any] = ["UserPromptSubmit": [["hooks": [["type": "command", "command": command]]]]]
        if editHook, let editCommand {
            // codex would wait ten minutes for a hung hook, and each edit waits on this one.
            let handler: [String: Any] = ["type": "command", "command": editCommand, "timeout": 5]
            table["PreToolUse"] = [["matcher": "apply_patch", "hooks": [handler]] as [String: Any]]
        }
        return table
    }

    /// nil when there is no script or CLI to name: a bundle without the plugin (the test runner)
    /// or a CLI that is not embedded. The tab then simply has no hook, and the skill is the way in.
    static func resolve(script: URL?, cli: URL?, socket: URL?) -> CodexSwitchAccountHook? {
        guard let script, let cli else { return nil }
        return CodexSwitchAccountHook(script: script, cli: cli, socket: socket)
    }

    // MARK: Trust

    /// The `config/batchWrite` edits that trust these hooks, from a `hooks/list` result: one per
    /// entry that is a command hook, from the session flags, running exactly `command` on a prompt
    /// or exactly `editCommand` before a tool, and not already trusted. Empty when there is
    /// nothing to do, which is the common case after the first thread (the hash is stored in the
    /// user config and holds for every later one).
    func trustEdits(fromHooksList result: [String: Any]) -> [[String: Any]] {
        Self.trustEdits(fromHooksList: result, commands: commands)
    }

    /// These hooks' commands by the event name `hooks/list` gives them. The edit command is here for
    /// every thread; one that was started without it lists no such hook.
    var commands: [String: [String]] {
        var commands = ["userPromptSubmit": [command]]
        commands["preToolUse"] = editCommand.map { [$0] }
        return commands
    }

    /// The same for every hook in `commands` (event name to commands), so that a thread with the
    /// guide's hooks too (`CodexGuideHooks`) is listed and written once.
    static func trustEdits(fromHooksList result: [String: Any], commands: [String: [String]]) -> [[String: Any]] {
        var seen = Set<String>()
        var edits: [[String: Any]] = []
        for entry in result["data"] as? [[String: Any]] ?? [] {
            for hook in entry["hooks"] as? [[String: Any]] ?? [] {
                guard hook["source"] as? String == "sessionFlags",
                      hook["handlerType"] as? String == "command",
                      let event = hook["eventName"] as? String, let command = hook["command"] as? String,
                      commands[event]?.contains(command) == true,
                      let status = hook["trustStatus"] as? String, status == "untrusted" || status == "modified",
                      let key = hook["key"] as? String, let hash = hook["currentHash"] as? String,
                      // The key goes into a quoted TOML path segment.
                      !key.contains("\""), !key.contains("\\"), !hash.isEmpty,
                      seen.insert(key).inserted
                else { continue }
                edits.append(["keyPath": "hooks.state.\"\(key)\".trusted_hash",
                              "mergeStrategy": "upsert", "value": hash])
            }
        }
        return edits
    }

    /// The `config/batchWrite` params for `edits`. `reloadUserConfig` is what makes the trust
    /// apply to the thread that is already loaded; without it, that thread keeps reading
    /// `untrusted` until it is reloaded (probed).
    static func batchWriteParams(_ edits: [[String: Any]]) -> [String: Any] {
        ["edits": edits, "reloadUserConfig": true]
    }
}
