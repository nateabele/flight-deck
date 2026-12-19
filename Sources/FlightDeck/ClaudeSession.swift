import Foundation
import FleetKit
import HostKit
import IntakeKit

/// Pure rules for locating and reading a Claude Code session transcript, and for
/// building the launch command. No I/O and no state so every rule is unit-testable.
///
/// The encoding rule and the `custom-title` record shape were verified empirically
/// against the installed `claude`; see
/// `docs/superpowers/specs/2026-08-10-session-name-sync-design.md` §2.
enum ClaudeSession {
    static var defaultProjectsRoot: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent(".claude/projects", isDirectory: true)
    }

    /// Claude encodes the cwd per **UTF-16 code unit**, not per Unicode scalar or Swift
    /// `Character`: keep a unit only if it is ASCII alphanumeric (`0-9A-Za-z`), replace every
    /// other unit with `-`. Runs are not collapsed: `/private/tmp/x/-Users` →
    /// `-private-tmp-x--Users`.
    ///
    /// Verified against real `claude` output, including non-ASCII letters (`é`, `Ω` both become
    /// `-`, not kept — unlike Swift's Unicode-aware `isLetter`) and astral-plane characters
    /// (an emoji surrogate pair becomes **two** dashes, since each UTF-16 code unit is replaced
    /// independently). Consistent with a JavaScript `.replace(/[^a-zA-Z0-9]/g, '-')` without the
    /// `u` flag.
    static func encodedProjectDirName(for workingDirectory: String) -> String {
        let scalars: [Unicode.Scalar] = workingDirectory.utf16.map { unit in
            let isASCIIAlphanumeric = (0x30...0x39).contains(unit) // 0-9
                || (0x41...0x5A).contains(unit) // A-Z
                || (0x61...0x7A).contains(unit) // a-z
            return isASCIIAlphanumeric ? Unicode.Scalar(unit)! : "-"
        }
        return String(String.UnicodeScalarView(scalars))
    }

    static func transcriptURL(
        sessionID: UUID,
        workingDirectory: String,
        projectsRoot: URL = defaultProjectsRoot
    ) -> URL {
        projectsRoot
            .appendingPathComponent(encodedProjectDirName(for: workingDirectory), isDirectory: true)
            .appendingPathComponent("\(sessionID.uuidString.lowercased()).jsonl")
    }

    /// Returns the title when `line` is this session's rename record, else nil.
    /// Shape: `{"type":"custom-title","customTitle":"…","sessionId":"…"}`.
    static func customTitle(inLine line: String, sessionID: UUID) -> String? {
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return customTitle(inObject: obj, sessionID: sessionID)
    }

    /// The same rule against an already-decoded record.
    ///
    /// `events(inLine:sessionID:)` must decode the line to learn its `type` at all, and
    /// used to hand the raw string back to the overload above — parsing every
    /// `custom-title` record twice. Transcript lines are not small (one assistant record
    /// carries whole tool inputs and results) and this runs per appended line.
    static func customTitle(inObject obj: [String: Any], sessionID: UUID) -> String? {
        guard obj["type"] as? String == "custom-title",
              let sid = obj["sessionId"] as? String,
              sid.lowercased() == sessionID.uuidString.lowercased(),
              let title = obj["customTitle"] as? String
        else { return nil }
        return title
    }

    /// Trims, strips control characters, and caps length. Returns nil when nothing usable
    /// remains, which callers treat as "revert to the previous title".
    ///
    /// **No shell-metacharacter strip, and that is a deliberate change to shipped behaviour.**
    /// The strip used to exist because an injected `/rename <name>` could, in theory, reach a
    /// bare shell rather than a live claude — but `SessionStore.inject` now gates on a
    /// rule-sandwiched composer box actually being on screen (see `ClaudeTextChannel`), which a
    /// bare shell never draws. With that gate load-bearing, the strip bought nothing and cost
    /// the user their punctuation: `&`, `;`, `|` and the rest are ordinary characters in a
    /// session name and now survive, the same as codex's; see `AgentTitle`.
    ///
    /// This is claude's *only* sanitization point: `rename` sets the stored title from this
    /// same output before injecting it, so the injected text and the stored title stay
    /// byte-identical and the loop-suppression check in `applyExternalTitle` keeps working.
    static func sanitizedName(_ raw: String) -> String? {
        AgentTitle.sanitized(raw, removing: CharacterSet())
    }

    /// Single-quoting that sh, bash, zsh and fish all read the same way (`ShellQuote.quoted`:
    /// `'` becomes `'\''` and `\` becomes `'\\'`, since fish reads `\\` inside `'…'` as an
    /// escape and a POSIX shell does not). Also used by
    /// `ClaudeFlagSerializer.quotedValue` to force-quote a flag value that would otherwise
    /// reparse as a flag or trigger zsh's equals-expansion — one implementation shared by
    /// both call sites rather than two copies of the same escaping logic.
    static func shellQuoted(_ value: String) -> String {
        ShellQuote.quoted(value)
    }

    /// The app-managed portion of the command, always a contiguous prefix. The command
    /// field renders exactly this as its immutable region, which is what makes the
    /// locked-token UI a locked *prefix* rather than arbitrary inline tokens.
    static func lockedPrefix(sessionID: UUID, title: String) -> String {
        let name = sanitizedName(title) ?? "session"
        return "claude --session-id \(sessionID.uuidString.lowercased()) --name \(shellQuoted(name))"
    }

    /// Empty list flags are a legitimate stored state — the serializer emits them as a
    /// bare flag so the editor's round-trip holds — but a bare `--add-dir` on a real
    /// command line makes `claude` fail to start. Launching drops them; persistence keeps
    /// them.
    private static func launchable(_ flags: FlagSet) -> FlagSet {
        var launchable = flags
        launchable.values = flags.values.filter { _, value in
            if case .list(let items) = value { return !items.isEmpty }
            return true
        }
        return launchable
    }

    /// The user's flags as separate, unquoted words — what `AgentCloudCatalog.teleportCommand`
    /// takes, since it quotes each word itself. The same words `launchCommand` and
    /// `resumeCommand` append, read back through the shell tokenizer rather than rebuilt here,
    /// so a teleport tab runs with exactly the flags a resumed one does. nil when the serialized
    /// line does not tokenize, which the caller reports — this type does no I/O.
    static func launchArguments(_ flags: FlagSet) -> [String]? {
        let line = ClaudeFlagSerializer.serialize(launchable(flags))
        return (try? ClaudeFlagQuoting.tokenize(line))?.map(\.text)
    }

    /// The command the shell runs at session start, binding `claude` to our UUID and title.
    /// User flags follow the app-managed ones so the prefix stays contiguous.
    static func launchCommand(
        sessionID: UUID, title: String, flags: FlagSet = FlagSet()
    ) -> String {
        let tail = ClaudeFlagSerializer.serialize(launchable(flags))
        return lockedPrefix(sessionID: sessionID, title: title)
            + (tail.isEmpty ? "" : " \(tail)") + "\n"
    }

    /// `command`, a `launchCommand`, with the first message claude is given. It comes last and behind `--`,
    /// because a list flag takes every word up to the next flag: after `--add-dir /a` the message was one
    /// more folder, and claude opened with nothing to do (probed on 2.1.348). Never for `resumeCommand`,
    /// which would say it again.
    ///
    /// `clear` first: this is the first screen of somebody who may never have seen a terminal, and five
    /// lines of our own command stood above claude's first words.
    static func opening(_ command: String, with prompt: String) -> String {
        "clear; \(command.trimmingCharacters(in: .newlines)) -- \(shellQuoted(prompt))\n"
    }

    /// The command for a session restored from a previous app launch. Reattaches to the
    /// existing conversation, falling back to a fresh session with the same id when the
    /// transcript has been deleted or pruned (`--resume` exits 1 in that case).
    ///
    /// **The fallback deliberately does not pass `--name`.** A failed resume is a failure
    /// path, and no failure path may rename a conversation: on 2026-08-23 this branch
    /// stamped a wrong stored title into 24 transcripts in three seconds, and re-stamped
    /// them on every launch afterwards. The fresh session is left to name itself, and that
    /// name flows back through the tab's own `.title` event like any other rename.
    ///
    /// Flags are applied to **both** branches: the fallback is a real session launch, and
    /// leaving it unconfigured would silently drop every preference the moment a
    /// transcript is pruned.
    static func resumeCommand(
        sessionID: UUID, flags: FlagSet = FlagSet()
    ) -> String {
        let id = sessionID.uuidString.lowercased()
        let tail = ClaudeFlagSerializer.serialize(launchable(flags))
        let suffix = tail.isEmpty ? "" : " \(tail)"
        return "claude --resume \(id)\(suffix) || claude --session-id \(id)\(suffix)\n"
    }

    /// One state-bearing thing that happened in the transcript.
    ///
    /// `agentFinished` is emitted for *every* tool_result, not just `Agent` ones —
    /// the record does not name the tool it answers. `TranscriptWatcher` keeps a set
    /// of outstanding `Agent` ids, so an unrelated id is a harmless no-op there and
    /// this parser stays free of cross-record state.
    ///
    /// Since claude 2.1.276 every `Agent` runs in the background: its tool_result arrives
    /// ~40ms after the tool_use and only says it launched (`agentLaunched`), and the agent's
    /// real end is a later `<task-notification>` (`taskNotified`). Reading the launch result
    /// as `agentFinished` is what zeroed the sidebar count inside a single poll.
    enum TranscriptEvent: Equatable, Sendable {
        case title(String)
        case agentStarted(String)
        case agentFinished(String)
        /// A background launch's result. Carries the agent id because a notification for an
        /// agent continued by `SendMessage` names the continuing call's tool-use id, and only
        /// its `<task-id>` still identifies the launch.
        case agentLaunched(toolUseID: String, agentID: String)
        /// `SendMessage` woke a stopped background agent. It works until its next notification,
        /// which names this call's tool-use id and the agent's id as `<task-id>`.
        case agentResumed(toolUseID: String, agentID: String)
        /// A background agent stopped. Either id may be what matches an outstanding launch.
        case taskNotified(toolUseID: String?, taskID: String?)
        /// This record IS a failed turn: `claude` asked the API, the API refused, and the retry
        /// loop gave up. One record per dead turn — the retries happen inside the request loop and
        /// never reach the transcript — so this needs no de-duplication.
        case apiError(SessionAPIError)
        /// The conversation moved past whatever came before. Emitted for any user record and any
        /// synthetic (CLI-written, not model-written) assistant record that is not an error,
        /// which is what clears a stale `apiError`.
        case progressed
        /// The model answered: a non-error assistant record that the API actually produced.
        /// Clears a stale `apiError` exactly as `.progressed` does, and additionally proves the
        /// tab's login works — the watcher reads that after an `authentication_failed` turn
        /// as the login having been refreshed (see `TranscriptWatcher.onLoginRestored`).
        case replied
        /// `/login` finished in this tab: claude printed "Login successful" as the command's
        /// stdout. Always accompanied by `.progressed`, since the record is a user record.
        case signedIn
    }

    /// The exact content claude writes for a finished `/login` (claude 2.1.319, captured
    /// 2026-11-11 from a real re-login).
    static let loginSuccessContent = "<local-command-stdout>Login successful</local-command-stdout>"

    /// Parses one JSONL line into zero or more events. A single assistant record can
    /// carry several `tool_use` blocks, hence the array.
    ///
    /// Only `custom-title` is filtered by `sessionID` (preserving `customTitle`'s
    /// existing rule). The tool records need no such filter: this file is already
    /// scoped to one session, and sub-agent records live in a separate
    /// `subagents/agent-*.jsonl` file, so only top-level agents are ever seen here.
    static func events(inLine line: String, sessionID: UUID) -> [TranscriptEvent] {
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [] }
        return events(inObject: obj, sessionID: sessionID)
    }

    /// The same rule against an already-decoded record.
    ///
    /// Split out for the same reason as `customTitle(inObject:)` above: `TranscriptWatcher`
    /// also wants `TranscriptExtractor.messages(inObject:)` from this record when a search
    /// index is subscribed, and parsing a transcript line twice per poll would be the most
    /// expensive thing in the app (see `TranscriptExtractor`'s doc comment).
    static func events(inObject obj: [String: Any], sessionID: UUID) -> [TranscriptEvent] {
        guard let type = obj["type"] as? String else { return [] }

        switch type {
        case "custom-title":
            return customTitle(inObject: obj, sessionID: sessionID).map { [.title($0)] } ?? []

        case "queue-operation":
            // Enqueued the moment the agent stops — possibly long before a busy parent delivers
            // the same text as a `user` record, which is why both are read. Closing twice is a
            // no-op in the watcher.
            guard obj["operation"] as? String == "enqueue",
                  let content = obj["content"] as? String
            else { return [] }
            return taskNotification(in: content).map { [$0] } ?? []

        case "attachment":
            // The delivery of a notification that arrived while the parent was mid-response.
            // Not optional: the enqueue above can be written to the file BEFORE the launch it
            // closes (claude flushes the parent's assistant record later, timestamps intact),
            // so that copy finds nothing outstanding and this one is what closes the agent.
            // Without it, 8 of one real transcript's launches never closed.
            guard let attachment = obj["attachment"] as? [String: Any],
                  attachment["type"] as? String == "queued_command",
                  let prompt = attachment["prompt"] as? String
            else { return [] }
            return taskNotification(in: prompt).map { [$0] } ?? []

        case "assistant":
            // The tool_use scan runs for error records too. An error message's content is a single
            // text block, so it finds nothing — but depending on that buys nothing and costs a
            // silently dropped `agentStarted` the day it stops being true.
            var events: [TranscriptEvent] = contentBlocks(obj).compactMap { block in
                guard block["type"] as? String == "tool_use",
                      block["name"] as? String == "Agent",
                      let id = block["id"] as? String
                else { return nil }
                return .agentStarted(id)
            }
            if obj["isApiErrorMessage"] as? Bool == true {
                let kind = obj["error"] as? String
                events.append(.apiError(SessionAPIError(
                    status: obj["apiErrorStatus"] as? Int,
                    kind: kind,
                    // The CLI's own predicate, evaluated here because this is the only place that
                    // still has the record. `apiErrorIsTransient` is set explicitly only for
                    // capacity-shaped 429s; `overloaded` and `server_error` are transient without
                    // carrying it — a rule the profile's shared vocabulary now holds.
                    isTransient: obj["apiErrorIsTransient"] as? Bool == true
                        || ClaudeProfile().isTransient(apiErrorKind: kind))))
            } else if (obj["message"] as? [String: Any])?["model"] as? String == "<synthetic>" {
                // Written by the CLI itself, not the API: no evidence about the login.
                events.append(.progressed)
            } else {
                events.append(.replied)
            }
            return events

        case "user":
            if let text = (obj["message"] as? [String: Any])?["content"] as? String {
                if let notified = taskNotification(in: text) { return [notified, .progressed] }
                if text == loginSuccessContent { return [.signedIn, .progressed] }
            }
            // A background launch's result is the launch, not the end. The marker rides the
            // record rather than the block, so a record carrying it is read as one launch.
            let launch = obj["toolUseResult"] as? [String: Any]
            let launchedAgent = launch?["isAsync"] as? Bool == true
                ? launch?["agentId"] as? String : nil
            // `SendMessage`'s result when it woke a stopped agent. Absent when the agent was
            // still running — the message is queued to it, and nothing new started.
            let resumedAgent = launch?["resumedAgentId"] as? String
            var events: [TranscriptEvent] = contentBlocks(obj).compactMap { block in
                guard block["type"] as? String == "tool_result",
                      let id = block["tool_use_id"] as? String
                else { return nil }
                if let launchedAgent { return .agentLaunched(toolUseID: id, agentID: launchedAgent) }
                if let resumedAgent { return .agentResumed(toolUseID: id, agentID: resumedAgent) }
                return .agentFinished(id)
            }
            // Including tool results: a result arriving means the turn is alive. Ordering is what
            // makes this safe — the failure sequence is prompt → call fails → error record, so an
            // error always arrives after the prompt that provoked it and is never cleared by it.
            events.append(.progressed)
            return events

        default:
            return []
        }
    }

    /// The ids a `<task-notification>` names, when `text` IS one — not when it merely quotes
    /// one, which is a person pasting it and must not close anything.
    private static func taskNotification(in text: String) -> TranscriptEvent? {
        guard text.hasPrefix("<task-notification>") else { return nil }
        func field(_ label: String) -> String? {
            guard let open = text.range(of: "<\(label)>"),
                  let close = text.range(of: "</\(label)>", range: open.upperBound..<text.endIndex)
            else { return nil }
            return String(text[open.upperBound..<close.lowerBound])
        }
        let toolUseID = field("tool-use-id"), taskID = field("task-id")
        guard toolUseID != nil || taskID != nil else { return nil }
        return .taskNotified(toolUseID: toolUseID, taskID: taskID)
    }

    private static func contentBlocks(_ obj: [String: Any]) -> [[String: Any]] {
        guard let message = obj["message"] as? [String: Any],
              let content = message["content"] as? [[String: Any]]
        else { return [] }
        return content
    }
}
