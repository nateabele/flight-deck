import Foundation

/// `flightdeck account prompt-hook --agent codex|grok`: how `/switch-account` works in a codex
/// or grok tab.
///
/// Neither TUI lets a third party draw a pane, as Claude Code's function hooks do
/// (`switch-account.tsx`). What both have is a blocking `UserPromptSubmit` hook that sees the
/// raw text the user typed before the model does. So each agent's hook runs this verb: when the
/// prompt is `/switch-account [target]` (grok's slash command) or `$switch-account
/// [target]` (a codex skill mention, which the `$` menu lists as `switch-account`; codex's `/` menu lists no skills and refuses a slash command
/// it does not know), it does what `account switch`/`account pick` do, then BLOCKS the prompt
/// with the one-line result. The model never sees the command. Any other prompt is allowed, and
/// this verb prints nothing for it.
///
/// **Outside Flight Deck it must do nothing.** The hook is installed in the agent's own config
/// (grok's `$GROK_HOME/hooks`, codex's thread config), and the same agent runs outside Flight
/// Deck. No socket, no tab that resolves, or an app that is not running all allow the prompt:
/// the model then reads the skill or command text, which tells it to run the same CLI.
///
/// Pure here (payload in, decision out) so the shapes each agent needs are unit-tested; the
/// socket work is `main.swift`'s, through the ordinary `CLIRunner`.
public enum AccountPromptHook {
    public enum Agent: String, Equatable, Sendable {
        case codex, grok
    }

    public enum Request: Equatable {
        /// No argument: show the picker.
        case pick
        /// An account's email or name, or a pool's name, exactly as `account switch` takes it.
        case `switch`(target: String)
    }

    /// What a matching prompt asks for, and the codex thread it came from.
    public struct Plan: Equatable {
        public var request: Request
        /// codex's `session_id`: the thread id, which is the tab's pinned conversation. The hook
        /// runs inside codex's shared app-server, whose environment is whichever tab started it,
        /// so this is the one thing that says which tab typed the prompt. nil for grok, whose
        /// hook inherits the tab's own environment.
        public var threadID: String?

        /// The CLI invocation that does it. `self` is resolved by the runner's context.
        public var invocation: CLIInvocation {
            switch request {
            case .pick: CLIInvocation(command: .accountPick(session: "self"))
            case .switch(let target): CLIInvocation(command: .accountSwitch(session: "self", target: target))
            }
        }
    }

    /// What the hook process does: print, then exit. All-empty with exit 0 is "allow".
    public struct Output: Equatable {
        public var stdout = ""
        public var stderr = ""
        public var exitCode: Int32 = 0

        public static let allow = Output()
    }

    // MARK: Matching

    /// `/switch-account`, `$switch-account` or `$flightdeck-switch-account`, then nothing or an
    /// argument on the same line. The prefix is the trigger's; the argument is whatever follows.
    /// A prompt that merely starts with those letters (`/switch-accounts`) is not one, and neither
    /// is one that continues onto a second line: that is a message, not a command, and blocking
    /// it would swallow what the user wrote.
    private static let pattern = try! NSRegularExpression(
        pattern: #"^[/$](?:flightdeck-)?switch-account(?:[ \t]+(.*))?$"#)

    public static func request(forPrompt prompt: String) -> Request? {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let whole = NSRange(text.startIndex..., in: text)
        guard let match = pattern.firstMatch(in: text, range: whole) else { return nil }
        let argument = Range(match.range(at: 1), in: text)
            .map { text[$0].trimmingCharacters(in: .whitespaces) } ?? ""
        return argument.isEmpty ? .pick : .switch(target: argument)
    }

    /// The plan for a hook payload, or nil to allow the prompt: unreadable JSON, no prompt, or a
    /// prompt that is not ours. Both agents send `prompt` (grok also sends camelCase twins).
    public static func plan(agent: Agent, stdin: Data) -> Plan? {
        guard let object = (try? JSONSerialization.jsonObject(with: stdin)) as? [String: Any],
              let prompt = object["prompt"] as? String,
              let request = request(forPrompt: prompt)
        else { return nil }
        let thread = agent == .codex ? (object["session_id"] as? String).flatMap { $0.isEmpty ? nil : $0 } : nil
        return Plan(request: request, threadID: thread)
    }

    // MARK: Answering

    /// The hook's output once the CLI has run, from its exit code and what it printed.
    ///
    /// 69 (Flight Deck is not running) and 77 (the agent's sandbox blocked the socket) mean this
    /// agent cannot reach the app, so the prompt goes through: blocking it with "cannot reach"
    /// would break a user who has the hook but not the app. Any other failure is Flight Deck
    /// saying no ("This tab is asleep."), and that is the answer to show.
    public static func output(agent: Agent, exitCode: Int32, stdout: String, stderr: String) -> Output {
        if exitCode == 69 || exitCode == 77 { return .allow }
        if exitCode == 0 {
            return block(agent: agent, message: oneLine(stdout, fallback: "Done."))
        }
        return block(agent: agent, message: oneLine(stderr, fallback: "Flight Deck could not do that."))
    }

    /// Blocks the prompt and shows `message`.
    /// - grok: stdout `{"decision":"block","reason":…}`, exit 0. Its transcript says
    ///   `Prompt blocked by global/flightdeck: <reason>`.
    /// - codex: the message on stderr and exit 2. Codex treats exit 2 with an empty stderr as a
    ///   hook failure, so the message is never empty. The TUI shows `Blocked by hook`.
    public static func block(agent: Agent, message: String) -> Output {
        let message = message.isEmpty ? "Flight Deck handled /switch-account." : message
        switch agent {
        case .grok:
            let object: [String: Any] = ["decision": "block", "reason": message]
            let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
            return Output(stdout: String(decoding: data, as: UTF8.self), stderr: "", exitCode: 0)
        case .codex:
            return Output(stdout: "", stderr: message, exitCode: 2)
        }
    }

    /// The CLI's text as one line for the agent to print: its `flightdeck: ` prefix dropped,
    /// lines joined.
    static func oneLine(_ text: String, fallback: String) -> String {
        let lines = text.split(whereSeparator: \.isNewline).map { line -> String in
            let line = line.trimmingCharacters(in: .whitespaces)
            let bare = line.hasPrefix("flightdeck: ") ? String(line.dropFirst("flightdeck: ".count)) : line
            return bare.trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }
        return lines.isEmpty ? fallback : lines.joined(separator: " ")
    }
}
