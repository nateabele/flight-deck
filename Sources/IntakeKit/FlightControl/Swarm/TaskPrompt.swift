import Foundation

/// The first prompt a swarm agent gets (spec §4 step 6). Agent-facing text: it names `br`
/// commands verbatim, which is why it is built here and not as UI copy.
public enum TaskPrompt {
    /// Under `PromptText.maxCharacters` (8,000) with room to spare, so the prompt always passes
    /// the gate `SessionStore.submitPrompt` applies to every typed prompt.
    public static let budget = 7_500

    /// How to ask for what unblocks you as fields Flight Deck shows on the task's card
    /// (`BlockerForm`). Part of the instructions, so it is never cut.
    public static let blockerFormRules = """
        When a person can unblock you by answering questions, put a fenced block right after the \
        BLOCKED: line, in the same message: three backticks, `fd-blocked`, then JSON like \
        {"fields":[{"id":"retention","label":"Audit log retention","kind":"choice","options":["1 year","7 years"]}]}, \
        then three backticks to close it. \
        Kinds: choice (pick one of options), multi (any of options), check (a yes/no the person \
        confirms, such as "I sent the request"), text (a short value), longText (a paragraph). \
        Give each field a short, specific label. Never ask for a password, API key or token as a \
        field: use the need form below.
        """

    /// How to stop for another agent's work, which is not a block: no person is asked, and Flight Deck
    /// wakes the agent (`BlockedAgentWaker`). Part of the instructions, so it is never cut.
    public static let waitRules = """
        If another agent or task must finish something first, settle it with them yourself; no person is needed. \
        `br show <task id>` names the assignee, which is also the name of their tab. \
        A question: `flightdeck peer ask "<name>" "<question>"` waits for the answer, then carry on. \
        Work that must land first: `flightdeck peer send "<name>" "<what you need, your task id, and that they tell you when it lands>"`, \
        do what you can without it, then write one line WAITING: <full task id>: <what must land, and the command that shows it>, and stop. \
        Flight Deck wakes you when that task closes, and asks you to look again now and then; their message wakes you too. \
        When what another agent asked you about lands, tell them the same way.
        """

    /// How to mark an outside input (`NeedSignal`): the controller files it as a need, gives the
    /// task back and frees the slot. A decision is not a need, so `approval` is not offered.
    /// Part of the instructions, so it is never cut.
    public static let needRules = """
        Read `br comments <id>` first: an earlier attempt may have left notes. \
        If you cannot go on without something only a person can provide, write one line \
        BLOCKED: need <kind>: <what you need>, then stop. Kinds: credential (key, token, login), \
        infra (a service or environment), access (a permission), outbound (a message someone must \
        send), signoff (a sign-off someone must give). A decision or question for the maintainer \
        is a plain BLOCKED: question, not a need. To add a check, put an fd-blocked block after \
        the line: {"need":{"kind":"infra","what":"Staging database","probe":{"command":"pg_isready","timeout_s":10}}} \
        (a probe may also be {"env":"NAME"}). Commit the work you have finished before you write a need.
        """

    private static let opening = "Your task is "

    /// Whether `prompt` is one this type wrote: Flight Control set the agent to work, not a
    /// person. A transcript may hold it inside the wrapper claude puts around a paste.
    public static func wrote(_ prompt: String) -> Bool {
        prompt.range(of: #"^\s*(<pasted_content[^>]*>\s*)?"# + opening + #"\S+: "#, options: .regularExpression) != nil
    }

    /// What an agent in a lane must know of its checkout. Also in a hand-off's prompt.
    static func rule(of lane: LaneRef) -> String {
        "You are working on the branch \(LockText.shown(lane.branch)) in \(LockText.shownFolder(lane.worktree)). Commit there; "
            + "never switch branches, and never edit files in another checkout of this project."
    }

    static func rule(ofStack stack: String) -> String {
        let stack = LockText.shown(stack)
        return "Before you use the \(stack) stack, run `flightdeck lock add stack:\(stack)`, and release it when you are done."
    }

    /// `stack` is the name of the one stack that all lanes of the project share, if they do. `ownWorktrees`: the
    /// project's agents work in worktrees of their own (`OwnWorktrees`), where no file is locked and no landing
    /// merges for them. Says nothing about an agent in a lane.
    public static func text(for task: TaskDetail, lane: LaneRef? = nil, stack: String? = nil, ownWorktrees: Bool = false) -> String {
        let head = "\(opening)\(task.id): \(clean(task.title))."
        let mergesItself = ownWorktrees && lane == nil
        let locks = mergesItself
            ? "Flight Deck's file locks cover the main checkout only: there, a file is locked when you first edit it and freed when you commit it, "
                + "and a refused edit says who is in that file and what to do. "
                + "For work in a worktree of your own, and for how to merge it, follow this project's own instructions."
            : "Flight Deck locks each file when you first edit it and frees it when you commit it. "
                + "If an edit is refused, another agent is in that file: the message says who, and what to do."
        let tail = """
            \(locks) Commit small and often, and name your files: git commit -m "…" -- <files>.
            When the acceptance criteria hold and your work is committed\(mergesItself ? ", and merged if those instructions ask for that" : ""), run `br close \(task.id)`.
            \(waitRules)
            If only a person can unblock you, say so in one line that starts with BLOCKED:, then stop.
            \(blockerFormRules)
            \(needRules)
            """
        let rules = [
            lane.map(rule),
            stack.map(rule(ofStack:)),
        ].compactMap { $0 }
        var description = clean(task.description).trimmingCharacters(in: .whitespacesAndNewlines)
        var acceptance = clean(task.acceptance).trimmingCharacters(in: .whitespacesAndNewlines)
        let pointer = "… (cut; run `br show \(task.id)` for the rest)"

        func assemble() -> String {
            var parts = [head]
            if !rules.isEmpty { parts.append(rules.joined(separator: "\n")) }
            if !description.isEmpty { parts.append(description) }
            if !acceptance.isEmpty { parts.append("Acceptance criteria:\n" + acceptance) }
            parts.append(tail)
            return parts.joined(separator: "\n\n")
        }

        // Cut the description first (the agent can `br show` it), then the criteria, never the
        // instructions: those are what make the swarm work at all.
        var text = assemble()
        if text.count > budget {
            let over = text.count - budget
            if description.count > over + pointer.count {
                description = String(description.prefix(description.count - over - pointer.count)) + pointer
            } else {
                description = pointer
            }
            text = assemble()
        }
        if text.count > budget {
            let over = text.count - budget
            acceptance = acceptance.count > over + pointer.count
                ? String(acceptance.prefix(acceptance.count - over - pointer.count)) + pointer
                : pointer
            text = assemble()
        }
        return text
    }

    /// CRLF to LF, and every C0 control but newline and tab dropped, with DEL — the set
    /// `PromptText.rejection` refuses. An escape sequence inside a paste can close the bracketed
    /// paste early and turn the rest into keystrokes.
    private static func clean(_ s: String) -> String {
        let normalized = s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        return String(String.UnicodeScalarView(normalized.unicodeScalars.filter { scalar in
            scalar == "\n" || scalar == "\t" || (scalar.value >= 0x20 && scalar.value != 0x7F)
        }))
    }
}
