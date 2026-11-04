import FleetKit
import Foundation

/// grok's plan review, as the same gate claude's Plannotator hook raises — found, read and
/// answered, so `flightdeck plan approve|reject|annotate` and the phone's plan screen work on a
/// grok tab without a second path.
///
/// **What grok does** (probed live, grok 1.0.30): `exit_plan_mode` is auto-allowed, then its
/// `tool_call` sits open in `updates.jsonl` while the TUI shows a plan overlay over the plan file
/// (`plan.md` in the session directory) with a one-key action bar:
/// ```text
///   │ a approve  |  s request changes  |  c comment  |  y copy plan  |  q quit plan │
///   ╰──────────────────────────────────────────────────────────────────────────────╯
///   │ ❯ Build anything                                                              │
///   ╰──────────────────────────────────────────── Grok 4.7 (high) · plan approval ─╯
/// ```
/// - `a` approves; with comments pending the bar reads `approve w/ comments` and they travel too.
/// - `s` focuses the prompt (bar `Enter:request changes`); Return sends the typed note — and
///   any pending comments — back as "The user wants to revise the plan. The user said: …".
/// - `c` opens a one-line editor for the selected line (border `commenting L<n>`, bar
///   `Enter:save comment`); Return saves it, and the bar then counts `comment N ●`.
/// - `q` abandons the plan and ends the turn. Never sent: it is not an answer.
///
/// **Typing is the hazard.** While the overlay holds the keyboard every letter is a command, so a
/// note typed one step early would approve the plan on its first `a`. Each step here is
/// therefore a read, a key, and a read that must show the key landed before the next one goes.
enum GrokPlanGate {
    static let tool = "exit_plan_mode"
    static let planName = "plan.md"
    static let modeName = "plan_mode.json"

    // MARK: Finding the gate

    struct Open: Equatable, Sendable {
        let callID: String
        let plan: String
        /// When grok raised the call, ISO-8601 — `WirePlanGate.startedAt`'s shape.
        let startedAt: String
    }

    /// The open `exit_plan_mode` call and its plan, or nil.
    ///
    /// Two things must agree: the transcript holds an `exit_plan_mode` `tool_call` with no
    /// closing `tool_call_update`, and `plan_mode.json` says `awaiting_plan_approval` — the flag
    /// grok itself keeps for exactly this, which is what keeps a call left open by a crashed
    /// process from standing as a gate for ever. Read on a background executor: a miss widens the
    /// tail.
    nonisolated static func open(transcriptAt url: URL) async -> Open? {
        await Task.detached(priority: .utility) { openSync(transcriptAt: url) }.value
    }

    static func openSync(transcriptAt url: URL) -> Open? {
        guard awaitingApproval(modeFile: GrokSessionFiles.sibling(modeName, of: url)) else { return nil }
        var limit = 64
        var previousCount = -1
        while true {
            let page = TranscriptPager.page(url: url, anchor: .latest, limit: limit)
            let lines = page?.lines ?? []
            if let call = openCall(in: lines) {
                let plan = (try? String(contentsOf: GrokSessionFiles.sibling(planName, of: url), encoding: .utf8)) ?? ""
                return Open(callID: call.id, plan: plan, startedAt: iso(call.at))
            }
            guard page?.hasMore == true, limit < 4096, lines.count > previousCount else { return nil }
            previousCount = lines.count
            limit *= 8
        }
    }

    static func awaitingApproval(modeFile url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return false }
        return root["awaiting_plan_approval"] as? Bool == true
    }

    /// The newest `exit_plan_mode` call with no terminal update after it. A `turn_completed`
    /// ends every call, as `GrokStatusFold` treats it.
    static func openCall(in lines: [SourceLine]) -> (id: String, at: TimeInterval)? {
        var open: (id: String, at: TimeInterval)?
        for line in lines {
            guard let data = line.text.data(using: .utf8),
                  let record = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let params = record["params"] as? [String: Any],
                  let update = params["update"] as? [String: Any],
                  let kind = update["sessionUpdate"] as? String
            else { continue }
            switch kind {
            case "tool_call":
                if GrokTimelineMapper.toolName(update) == tool, let id = update["toolCallId"] as? String {
                    open = (id, record["timestamp"] as? TimeInterval ?? 0)
                }
            case "tool_call_update":
                if let id = update["toolCallId"] as? String, id == open?.id,
                   let status = update["status"] as? String, status == "completed" || status == "failed" {
                    open = nil
                }
            case "turn_completed":
                open = nil
            default:
                break
            }
        }
        return open
    }

    private static func iso(_ seconds: TimeInterval) -> String {
        ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: seconds))
    }

    /// The 1-based line of `plan` a block starts on — grok pins a comment to a plan line, and
    /// numbers the overlay's rows the same way.
    static func line(ofBlock text: String, inPlan plan: String) -> Int? {
        guard let range = plan.range(of: text) else { return nil }
        return plan[plan.startIndex..<range.lowerBound].reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
    }

    // MARK: The screen

    struct Screen: Equatable {
        enum Mode: Equatable {
            /// The overlay holds the keyboard: letters are commands.
            case review
            /// `s` pressed: the prompt holds a note for the revision.
            case requestChanges(draft: String)
            /// `c` pressed: the editor for the comment on this plan line.
            /// `line` is nil when the border that names it was cut off.
            case comment(line: Int?, draft: String)
        }

        let mode: Mode
        /// Saved comments, from the action bar's `comment N ●`; nil when the bar was cut off.
        let comments: Int?
    }

    private static let reviewBorder = "· plan approval ─╯"
    private static let commentBorder = try! NSRegularExpression(pattern: #"· commenting L(\d+) ─╯"#)

    /// The plan overlay on `viewport`, or nil when none is up.
    ///
    /// **Anchored on the left edge, because the right one is not always there.** The phone drives
    /// a tab through a surface that can be narrower than the pty grok drew for: measured live
    /// (2026-11-04), a 222-column grok read back as 93 columns (`plan-review-clipped.live.txt`).
    /// That cuts off the centred action bar and the right-aligned prompt border this used to need,
    /// so the overlay is known by what survives: the key-hint line, which starts at column 2 and
    /// sits under the composer. grok draws those hints only while the overlay holds the keyboard,
    /// and a transcript line quoting one sits above the composer, never below it. What only the
    /// clipped parts carry (the comment count, the line a comment is on) reads as unknown rather
    /// than as a guess.
    static func screen(inViewport viewport: String) -> Screen? {
        let lines = viewport.components(separatedBy: "\n")
        let trimmed = lines.map { $0.trimmingCharacters(in: .whitespaces) }
        // The composer, then the key hints under it: a transcript line quoting a hint sits above it.
        guard let prompt = trimmed.lastIndex(where: { $0.hasPrefix("│ ❯") }),
              let hint = trimmed[(prompt + 1)...].last(where: isOverlayHint)
        else { return nil }
        let bar = lines.last { $0.contains("request changes") && $0.contains("quit plan") }
        let border = lines.lastIndex { $0.contains(reviewBorder) || commentLine(in: $0) != nil }

        let draft = promptText(lines[prompt])
        let mode: Screen.Mode
        if hint.hasPrefix("Enter:save comment") {
            mode = .comment(line: border.flatMap { commentLine(in: lines[$0]) }, draft: draft)
        } else if hint.hasPrefix("Enter:request changes") {
            mode = .requestChanges(draft: draft)
        } else if hint.contains("q:quit plan"), hint.contains("a:approve") || hint.contains("s:send") {
            mode = .review
        } else {
            return nil
        }
        return Screen(mode: mode, comments: bar.map(commentCount(inBar:)))
    }

    private static func isOverlayHint(_ line: String) -> Bool {
        line.hasPrefix("Enter:save comment") || line.hasPrefix("Enter:request changes")
            || (line.contains("q:quit plan") && (line.contains("a:approve") || line.contains("s:send")))
    }

    private static func commentLine(in text: String) -> Int? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = commentBorder.firstMatch(in: text, range: range),
              let digits = Range(match.range(at: 1), in: text) else { return nil }
        return Int(text[digits])
    }

    /// `comment 1 ●` → 1; plain `comment` → 0.
    private static func commentCount(inBar bar: String) -> Int {
        bar.components(separatedBy: "|").first { $0.contains("c comment") }
            .flatMap { $0.split(separator: " ").compactMap { Int($0) }.first } ?? 0
    }

    /// `│ ❯ <text> │` → text. grok's placeholder (`Build anything`) is only drawn while the prompt
    /// does not hold the keyboard, so it is read as a draft only in the two editing modes.
    private static func promptText(_ line: String) -> String {
        var text = line.trimmingCharacters(in: .whitespaces)
        guard text.hasPrefix("│ ❯") else { return "" }
        text.removeFirst(3)
        if text.hasSuffix("│") { text.removeLast() }
        return text.trimmingCharacters(in: .whitespaces)
    }
}

/// Answers a plan review by key, one verified step at a time. See `GrokPlanGate`.
@MainActor
struct GrokPlanDriver {
    enum Action: Equatable {
        case approve
        case requestChanges(String)
        /// `line` nil comments on whichever line the overlay has selected.
        case comment(String, line: Int?)
    }

    let injector: TextInjecting
    /// One repaint's wait, a seam so a test does not sleep.
    var settle: () async -> Void = { try? await Task.sleep(nanoseconds: 120_000_000) }

    /// Extra reads a step waits for the screen to show its key landed — `SessionStore.keyedRereads`'
    /// rule: a read is retried, a key never is.
    static let rereads = 8

    func perform(_ action: Action) async -> Result<Void, TimelineErrorCode> {
        guard let start = read() else { return .failure("unreadable_screen") }
        guard let screen = GrokPlanGate.screen(inViewport: start) else { return .failure("not_waiting") }
        guard screen.mode == .review else { return .failure("unreadable_screen") }
        switch action {
        case .approve: return await approve()
        case .requestChanges(let note): return await requestChanges(note)
        case .comment(let text, let line): return await comment(text, line: line, before: screen.comments)
        }
    }

    private func approve() async -> Result<Void, TimelineErrorCode> {
        injector.sendCharacterKey("a")
        return await expectGone()
    }

    private func requestChanges(_ note: String) async -> Result<Void, TimelineErrorCode> {
        injector.sendCharacterKey("s")
        guard await expect({ if case .requestChanges? = $0?.mode { return true } else { return false } })
        else { return .failure("unreadable_screen") }
        guard await type(note, into: { if case .requestChanges(let draft)? = $0?.mode { return draft } else { return nil } })
        else { return .failure("unreadable_screen") }
        injector.sendReturn()
        return await expectGone()
    }

    /// Opens the editor, moving the selection first when a line is asked for. The selected line is
    /// drawn in colour only, so it is learned the one way the screen states it: open the editor
    /// and read `commenting L<n>`; if that is not the line, back out, move by the difference
    /// (`j`/`k`) and look again.
    private func comment(_ text: String, line target: Int?, before: Int?) async -> Result<Void, TimelineErrorCode> {
        var opened = false
        for _ in 0..<4 {
            injector.sendCharacterKey("c")
            guard await expect({ if case .comment? = $0?.mode { return true } else { return false } }),
                  case .comment(let line, _)? = read().flatMap(GrokPlanGate.screen(inViewport:))?.mode
            else { return .failure("unreadable_screen") }
            guard let target, target != line else { opened = true; break }
            // The border naming the line was cut off: moving blind could comment on the wrong one.
            guard let line else { return .failure("unreadable_screen") }
            injector.sendEscape()
            guard await expect({ $0?.mode == .review }) else { return .failure("unreadable_screen") }
            let key: Character = target > line ? "j" : "k"
            for _ in 0..<abs(target - line) { injector.sendCharacterKey(key) }
            await settle()
        }
        guard opened else { return .failure("unreadable_screen") }
        guard await type(text, into: { if case .comment(_, let draft)? = $0?.mode { return draft } else { return nil } })
        else { return .failure("unreadable_screen") }
        injector.sendReturn()
        // A count that was cut off cannot prove the save, but the editor closing back to the
        // review can: grok only leaves the editor on Return by saving.
        guard await expect({ $0?.mode == .review && ($0?.comments).map { $0 > (before ?? -1) } ?? true })
        else { return .failure("unreadable_screen") }
        return .success(())
    }

    /// Pastes `text` (one line) and waits for the editor to show it. The Return is the caller's,
    /// a settle later: a Return in the paste's burst can be folded into it.
    private func type(_ text: String, into draft: @escaping (GrokPlanGate.Screen?) -> String?) async -> Bool {
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty else { return false }
        injector.sendText(line)
        return await expect { draft($0).map { !$0.isEmpty } ?? false }
    }

    private func read() -> String? { injector.readViewport() }

    private func expect(_ holds: (GrokPlanGate.Screen?) -> Bool) async -> Bool {
        for _ in 0...Self.rereads {
            await settle()
            if let viewport = read(), holds(GrokPlanGate.screen(inViewport: viewport)) { return true }
        }
        return false
    }

    /// The overlay closed: a readable screen with no plan review on it.
    private func expectGone() async -> Result<Void, TimelineErrorCode> {
        await expect({ $0 == nil }) ? .success(()) : .failure("unreadable_screen")
    }
}
