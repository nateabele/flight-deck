import Foundation

/// Classifies a finished harness run — exit code, stderr, the structured error events in stdout,
/// and whatever `HeadlessOutput.parse` threw — into a `Diagnosis` the human sees when a round pauses instead of stopping cleanly.
/// Rules are checked in a fixed order and matched case-insensitively; the first match wins.
public enum FailureDiagnosis {
    /// `agent` disambiguates the login command an `authExpired` diagnosis recommends when the
    /// failure text itself doesn't name one (a bare "401" or "unauthorized"). It isn't part of
    /// the brief's signature — callers that don't know which agent ran can omit it and get
    /// claude's login command by default.
    ///
    /// Only stderr and the harness's STRUCTURED error reports are read — never the agent's own
    /// text. A drafter whose plan discusses "401 authentication" and then crashes wrote those
    /// words as content; matching them sent the human off to log in again for a crash.
    /// Re-review N-5: a planning agent never receives an API key, Bedrock or Vertex variables
    /// (any process on the Mac could read them: `AgentSandbox.allowListed`), so an account that
    /// logs in only that way fails inside the sandbox. An `authExpired` diagnosis then names
    /// what was withheld (`AgentLaunch.withheldLogins`, names only) and points at the CLI's own
    /// login; anything else is returned unchanged.
    public static func explainingWithheldLogins(_ diagnosis: Diagnosis, withheld: [String], agent: AgentID) -> Diagnosis {
        guard diagnosis.category == .authExpired, !withheld.isEmpty else { return diagnosis }
        let names = withheld.joined(separator: ", ")
        return Diagnosis(category: .authExpired,
                         detail: diagnosis.detail + "\nThis environment logs in with \(names), which a planning agent never "
                             + "receives: any process on this Mac could read it.",
                         action: "Sign \(agent.displayName) in with \(agent.displayName)'s own login (\(diagnosis.action)), then retry.")
    }

    public static func classify(exitCode: Int32, stdout: Data, stderr: String, parseError: Error?,
                                 agent: AgentID? = nil) -> Diagnosis {
        let events = errorEventJSON(in: stdout)
        let errorText = events.compactMap(AgentErrorVocabulary.message(ofErrorEvent:)).joined(separator: "\n")
        let haystack = (stderr + "\n" + errorText).lowercased()

        // The CLI's profile classifies each piece of evidence (stderr, and every structured
        // error event on its own). A spelling the profile doesn't recognize falls back to the
        // shared vocabulary, which is what every harness was matched against before profiles
        // existed — so a generic "429" still reads as a rate limit on any CLI.
        let profile = AgentProfiles.profile(for: agent ?? .claude)
        let signals = [AgentErrorSignal.stderr(stderr)] + events.map { .streamErrorEvent(json: $0) }
        let kind = AgentFailureKind.strongest(signals.compactMap { profile.classify(error: $0) ?? AgentErrorVocabulary.classify($0) })

        if kind == .rateLimited {
            return Diagnosis(category: .rateLimited, detail: tail(stderr, errorText),
                              action: "Wait for the limit to reset, or switch this slot to another model.")
        }
        if kind == .authExpired {
            let action: String
            if haystack.contains("codex login") {
                action = "Run `codex login` in a terminal"
            } else if haystack.contains("claude /login") {
                action = "Run `claude /login` in a terminal"
            } else {
                switch agent {
                case .codex: action = "Run `codex login` in a terminal"
                case .claude, .none: action = "Run `claude /login` in a terminal"
                // `grok login` is grok 1.0.30's sign-in command (`grok login --help`).
                case .grok?: action = "Run `grok login` in a terminal"
                // `agy` has no login subcommand: its interactive first run signs in.
                case .gemini?:
                    action = haystack.contains("not eligible")
                        ? "Run `agy` in a terminal and verify your Google account"
                        : "Run `agy` in a terminal to sign in"
                // OpenCode signs into providers, not an account (`opencode auth login`).
                case .opencode?: action = "Run `opencode auth login` in a terminal"
                }
            }
            return Diagnosis(category: .authExpired, detail: tail(stderr, errorText), action: action)
        }
        if exitCode == 124 || haystack.contains("timed out") {
            return Diagnosis(category: .timeout, detail: tail(stderr, errorText), action: "Retry the round.")
        }
        if exitCode == 0, let parseError {
            if agent == .gemini, let denied = GeminiProfile.deniedToolDiagnosis(parseError) {
                return Diagnosis(category: .invalidOutput, detail: denied.detail, action: denied.action)
            }
            return Diagnosis(category: .invalidOutput, detail: "\(parseError)",
                              action: "The model returned something other than the schema — retry, or switch this slot's model.")
        }
        let meaningful = HarnessStderr.meaningfulLines(stderr)
        let lastThree = meaningful.isEmpty
            ? errorText.split(separator: "\n", omittingEmptySubsequences: false).suffix(3).joined(separator: "\n")
            : meaningful.suffix(3).joined(separator: "\n")
        return Diagnosis(category: .harnessError, detail: lastThree.isEmpty ? "exit \(exitCode)" : lastThree,
                          action: "Retry, or change this slot.")
    }

    /// The error messages a harness reported in its own structured output: codex `--json`'s
    /// `error` / `turn.failed` events, and a claude result flagged `is_error` (whose `result`
    /// is then the error, not an answer) — the whole of stdout under `--output-format json`,
    /// the last line under stream-json. Everything else in stdout — agent messages, a
    /// successful result — is the model talking and is skipped.
    static func errorEvents(in stdout: Data) -> [String] {
        errorEventJSON(in: stdout).compactMap(AgentErrorVocabulary.message(ofErrorEvent:))
    }

    /// The raw JSON text of each structured error event — what a profile classifies, as
    /// `AgentErrorSignal.streamErrorEvent`. Its message is read by the one shared
    /// `AgentErrorVocabulary.message(ofErrorEvent:)`.
    static func errorEventJSON(in stdout: Data) -> [String] {
        // Keyed on `is_error` itself, not on "stdout is one JSON object": a codex run that
        // printed only its `turn.failed` line is one object too.
        if let obj = try? JSONSerialization.jsonObject(with: stdout) as? [String: Any], let isError = obj["is_error"] as? Bool {
            return isError ? [String(decoding: stdout, as: UTF8.self)] : []
        }
        return stdout.split(separator: UInt8(ascii: "\n")).compactMap { line -> String? in
            let json = String(decoding: line, as: UTF8.self)
            return AgentErrorVocabulary.message(ofErrorEvent: json) == nil ? nil : json
        }
    }

    /// A short excerpt for `detail` — stderr when there is any, otherwise the structured error,
    /// since a harness that reports through `--json` may leave stderr empty. The END of it: a
    /// CLI states why it died last, after whatever banners and warnings came first.
    private static func tail(_ stderr: String, _ errorText: String) -> String {
        let text = stderr.isEmpty ? errorText : stderr
        return String(text.suffix(200))
    }
}

/// What a harness printed to stderr that says why it failed, without the lines every run prints.
/// Intake 2F3E8975 (2026-11-25): a codex seat in a container printed three lines, and only the
/// middle one was the reason. `Reading additional input from stdin...` starts every `codex exec`,
/// and `/opt/fd/bin/fd-agent-init: line 15: 16 Killed /opt/fd/bin/fd-watchdog` is bash reporting
/// the container's own teardown (`kill -KILL -1` takes the backgrounded watchdog with it).
public enum HarnessStderr {
    /// Every non-empty line that is not noise, in order.
    public static func meaningfulLines(_ stderr: String) -> [String] {
        stderr.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !isNoise($0) }
    }

    /// The last meaningful line, capped so a row or a halt reason stays one line. nil when the
    /// harness printed nothing but noise.
    public static func reason(_ stderr: String, limit: Int = 300) -> String? {
        guard let last = meaningfulLines(stderr).last else { return nil }
        return last.count > limit ? String(last.prefix(limit - 1)) + "…" : last
    }

    static func isNoise(_ line: String) -> Bool {
        if line.hasPrefix("Reading additional input from stdin") || line.hasPrefix("Reading prompt from stdin") { return true }
        // bash's job report for the container's watchdog: `<script>: line N: <pid> Killed <cmd>`.
        if line.contains("fd-agent-init"), line.contains("fd-watchdog"),
           line.contains(" Killed ") || line.contains(" Terminated ") { return true }
        return false
    }
}
