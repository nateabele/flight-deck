import Foundation
import GuideKit
import HostKit

/// The guide's two gates as codex's own hooks, in the `config` of a guided thread beside
/// `CodexSwitchAccountHook`'s, and trusted with it. Probed on codex-cli 0.177.4: codex fires both
/// events with claude's payload and obeys claude's answers (`scripts/adapterprobe/hookprobe.py`).
///
/// **Why the variables are in the command.** The hook runs in the shared app-server, whose environment
/// is whichever tab started it, so `fd-guide` would answer for that tab instead of this thread's.
///
/// **Why it tests for the binary first.** The app-server outlives the app. While the app is being
/// swapped, or after it was moved or deleted, the bare command would exit 127 and codex would show a
/// failed hook at the end of every turn. Codex runs it in the user's own shell, so it is written with
/// words that sh, zsh and fish all read the same way.
struct CodexGuideHooks: Equatable, Sendable {
    let askCommand: String
    let stopCommand: String

    /// The `hooks` table of the thread's `config`. The matcher keeps codex from starting a process
    /// before every tool call; it takes a `|`-separated list of names. Without a timeout codex waits
    /// 600 s for a hook that hangs.
    var config: [String: [[String: Any]]] {
        func handlers(_ command: String) -> [[String: Any]] { [["type": "command", "command": command, "timeout": 10]] }
        return [
            "PreToolUse": [["matcher": HookCodecs.questionTools(for: .codex).sorted().joined(separator: "|"),
                            "hooks": handlers(askCommand)]],
            "Stop": [["hooks": handlers(stopCommand)]],
        ]
    }

    /// Each command by the event name `hooks/list` gives it, for `CodexSwitchAccountHook.trustEdits`.
    var commands: [String: [String]] { ["preToolUse": [askCommand], "stop": [stopCommand]] }

    /// The hooks for a tab launched with `environment` (`GuideLaunch.environment`). nil when it is not
    /// guided, has no `fd-guide` to run, or is a worker, which is never gated.
    ///
    /// Nil in a Debug build too: codex keeps one trusted hash per hook position in the user's real
    /// config, so a Debug build's command would leave the release app's hook reading as modified.
    ///
    /// `FD_GUIDE_EXPLAIN` is left out for the same reason. The hooks do not read it, and two projects
    /// that differ in it would keep undoing each other's trust. The two variables that name a project
    /// are given in a form that names none:
    /// - `FD_GUIDE_ROOT` is ".", which `fd-guide` reads as the thread's own folder from the payload.
    ///   Left out, it would be another tab's, or nothing, and then a brief in some folder above would
    ///   refuse a new project its first questions.
    /// - `FD_GUIDE_OFF` is the folder that holds every project's marker, and the hook looks for its own.
    static func resolve(environment: [String: String], debugBuild: Bool = SessionDaemon.isDebugBuild) -> CodexGuideHooks? {
        guard !debugBuild, environment[GuideLaunch.guidedKey] == "1", environment[GuideLaunch.roleKey] == "guide",
              let binary = environment[GuideLaunch.binKey] else { return nil }
        let markers = environment[GuideLaunch.offMarkerKey].map {
            "\(GuideLaunch.offMarkerKey)=\(ShellQuote.quoted(URL(fileURLWithPath: $0).deletingLastPathComponent().path)) "
        } ?? ""
        func command(_ hook: HookName) -> String {
            let path = ShellQuote.quoted(binary)
            return "test ! -x \(path) || \(GuideLaunch.guidedKey)=1 \(GuideLaunch.roleKey)=guide \(GuideLaunch.rootKey)=. \(markers)\(path) hook \(hook.rawValue) --agent codex"
        }
        return CodexGuideHooks(askCommand: command(.askGate), stopCommand: command(.stopGate))
    }
}
