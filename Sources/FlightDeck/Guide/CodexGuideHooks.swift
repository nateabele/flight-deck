import Foundation
import GuideKit
import HostKit

/// The guide's two gates as codex's own hooks, in the `config` of a guided thread beside
/// `CodexSwitchAccountHook`'s, and trusted with it. Probed on codex-cli 0.177.4: codex fires both
/// events with claude's payload and obeys claude's answers (`scripts/adapterprobe/hookprobe.py`).
///
/// **Why the variables are in the command.** The hook runs in the shared app-server, whose environment
/// is whichever tab started it, so `fd-guide` would answer for that tab instead of this thread's.
struct CodexGuideHooks: Equatable, Sendable {
    let askCommand: String
    let stopCommand: String

    /// The `hooks` table of the thread's `config`. The matcher keeps codex from starting a process
    /// before every tool call; it takes a `|`-separated list of names.
    var config: [String: Any] {
        func handlers(_ command: String) -> [[String: Any]] { [["type": "command", "command": command]] }
        return [
            "PreToolUse": [["matcher": HookCodecs.questionTools(for: .codex).sorted().joined(separator: "|"),
                            "hooks": handlers(askCommand)]],
            "Stop": [["hooks": handlers(stopCommand)]],
        ]
    }

    /// Each command by the event name `hooks/list` gives it, for `CodexSwitchAccountHook.trustEdits`.
    var commands: [String: String] { ["preToolUse": askCommand, "stop": stopCommand] }

    /// The hooks for a tab launched with `environment` (`GuideLaunch.environment`). nil when it is not
    /// guided, has no `fd-guide` to run, or is a worker, which is never gated.
    ///
    /// Nil in a Debug build too: codex keeps one trusted hash per hook position in the user's real
    /// config, so a Debug build's command would leave the release app's hook reading as modified.
    ///
    /// `FD_GUIDE_EXPLAIN` is left out for the same reason. The hooks do not read it, and two projects
    /// that differ in it would keep undoing each other's trust.
    static func resolve(environment: [String: String], debugBuild: Bool = SessionDaemon.isDebugBuild) -> CodexGuideHooks? {
        guard !debugBuild, environment[GuideLaunch.guidedKey] == "1", environment[GuideLaunch.roleKey] == "guide",
              let binary = environment[GuideLaunch.binKey] else { return nil }
        func command(_ hook: HookName) -> String {
            "\(GuideLaunch.guidedKey)=1 \(GuideLaunch.roleKey)=guide \(ShellQuote.quoted(binary)) hook \(hook.rawValue) --agent codex"
        }
        return CodexGuideHooks(askCommand: command(.askGate), stopCommand: command(.stopGate))
    }
}
