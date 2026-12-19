import Foundation

/// Denies a question tool call once the direction is confirmed: the agent decides and records it
/// instead of asking, so a person who cannot judge the options is never handed one. Asking to enter plan
/// mode is the same thing: the person is asked whether to plan, and then to approve the plan.
public enum AskGate {
    public static let planModeReason = "The direction is confirmed, so do not put a plan to the person. Plan it yourself, record the decisions with `fd-guide decide`, and continue. For a change of direction, edit `.guide/direction.md` first: the brief is then unconfirmed, and plan mode opens again."

    public static func decide(_ input: HookInput, agent: HookAgent, brief: BriefState) -> HookDecision {
        guard brief.isConfirmed, let tool = input.toolName else { return .allow }
        if HookCodecs.questionTools(for: agent).contains(tool) { return .deny(TurnJudge.reasons[.question] ?? "") }
        if HookCodecs.planModeTools(for: agent).contains(tool) { return .deny(planModeReason) }
        return .allow
    }
}

/// Blocks a turn that ends on an offer, question, hand-back or click instruction.
public enum StopGate {
    public static func decide(_ input: HookInput, brief: BriefState, raisedNeedThisTurn: Bool) -> HookDecision {
        // One block per turn: a second block would trap an agent whose reply genuinely cannot change.
        guard !input.continuationAfterBlock, brief.isConfirmed,
              let verdict = TurnJudge.judge(finalText: input.lastAssistantMessage ?? "", raisedNeedThisTurn: raisedNeedThisTurn)
        else { return .allow }
        return .block(verdict.reason)
    }
}

public enum HookName: String, Sendable { case askGate = "ask-gate", stopGate = "stop-gate" }

public enum HookRunner {
    /// The whole hook: stdin bytes -> (stdout, exit). Never throws; any failure -> allow, because a
    /// hook that fails closed on its own error would wedge every guided tab.
    public static func run(_ hook: HookName, agent: HookAgent, stdin: Data,
                           environment: [String: String], cwd: URL) -> (stdout: Data, exitCode: Int32) {
        let allow: (stdout: Data, exitCode: Int32) = (Data(), 0)
        // Environment first: every unguided tab runs this hook on every tool call, and none should
        // pay for a directory walk. Workers are guided but not gated: they cannot ask a person,
        // and their `BLOCKED:` route is the way out.
        guard GuideContext.isGuided(environment: environment), !GuideContext.isWorker(environment: environment)
        else { return allow }
        guard let codec = HookCodecs.codec(for: agent) else { return allow }
        let event: HookEvent = hook == .askGate ? .preToolUse : .stop
        guard let input = try? codec.decode(stdin, event: event) else { return allow }
        // The payload's cwd is where the agent is now; the process cwd may be elsewhere.
        let start = input.cwd.map { URL(fileURLWithPath: $0) } ?? cwd
        guard !GuideOffMarker.isOff(environment: environment, cwd: start) else { return allow }
        guard let project = GuideProject.locate(from: start, ceiling: GuideProject.ceiling(environment: environment, cwd: start)) else { return allow }
        let brief = Brief.state(in: project)
        let decision: HookDecision
        switch hook {
        case .askGate: decision = AskGate.decide(input, agent: agent, brief: brief)
        // raisedNeedThisTurn is false until Plan 2 can see the Needs queue.
        case .stopGate: decision = StopGate.decide(input, brief: brief, raisedNeedThisTurn: false)
        }
        return codec.encode(decision, event: event)
    }
}
