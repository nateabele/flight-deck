import FleetKit
import Foundation
import GuideKit
import IntakeKit

/// What a tab's transcript says of who is being answered.
struct TurnOrigin: Equatable, Sendable {
    /// Which message of the person's came last. Nil when it is too far back to see.
    let person: String?
    /// Whether the gate has written to the agent since.
    let hasFollowUp: Bool
    /// Whether the agent's own stop hook has told it since to state a step only the person can do in one
    /// line and stop.
    var hookAskedForTheStep = false
}

/// The bounds a tab's calls are judged by.
struct GuideWorkspace: Equatable, Sendable {
    /// The tab's project folder in Flight Deck, or the worktree of it the agent works in. **Never the
    /// folder a `.guide/` was found in**: one in the home folder would make everything there the project.
    let root: String
    /// Where the agent works, and what its relative paths start from.
    let directory: String
}

/// What `GuideGate` asks of the app. `StoreGuideGateSeams` is the real one.
@MainActor
protocol GuideGateSeams: AnyObject {
    /// A person's tab in a guided project: not a swarm worker's.
    func isGuidedTab(_ id: UUID) -> Bool
    /// A swarm worker's tab in a guided project. It keeps the command policy and loses the gates.
    func isGuidedWorker(_ id: UUID) -> Bool
    /// The folder holding the `.guide/` this tab works under, for finding its brief and nothing else.
    /// Reads the disk.
    func projectRoot(of id: UUID) -> URL?
    /// What this tab may touch without asking, and where it works. Reads the disk.
    func workspace(of id: UUID) -> GuideWorkspace?
    func agent(of id: UUID) -> AgentID?
    func isIdle(_ id: UUID) -> Bool
    /// Whether a message for this tab is accepted but not typed yet, the gate's own included.
    func hasQueuedPrompt(_ id: UUID) -> Bool
    /// The reply the last turn ended on; nil when it ended on anything else.
    func lastReply(of id: UUID) async -> String?
    /// Nil when the transcript cannot be read.
    func turnOrigin(of id: UUID) async -> TurnOrigin?
    /// The id of the dialog the last status commit found open, from memory. Nil for a dialog that
    /// is not the agent's own question or permission request.
    func openCall(of id: UUID) -> String?
    /// That dialog in words. Reads the disk.
    func openPrompt(of id: UUID) -> OpenPrompt?
    /// See `AgentOpenPromptReader.pendingCalls`.
    func pendingCalls(for open: OpenPrompt, in id: UUID) -> [PendingToolCall]
    /// Whether the answer was accepted. `.deny` on a question dismisses it.
    func answer(_ open: OpenPrompt, _ answer: PromptAnswer, in id: UUID) -> Bool
    /// Whether the message was accepted, typed now or queued.
    func submitFollowUp(_ text: String, to id: UUID) -> Bool
    /// Takes the queued follow-up back. False when none is queued or it is already being typed.
    func withdrawFollowUp(from id: UUID) -> Bool
    /// The gate no longer has this tab's dialog, and the person may still have to answer it. Not
    /// called when the tab left the dialog first.
    func dialogReleased(_ id: UUID)
}

/// Flight Deck's own gate for guided tabs, needing no hook in the agent.
///
/// Once the direction is confirmed, a question put to the person is the agent handing back a choice
/// it was given. So when a guided tab's turn ends on one, the tab gets one message telling the agent
/// to decide; a question dialog is dismissed with the same message; and where the agent has no way
/// to run without permission dialogs, `CommandPolicy` refuses what is worth refusing with a reason,
/// `AutoApproval` approves a short list of commands and the project's own files, and the person gets the rest.
///
/// An agent whose own guide hooks already refused the question or the ending leaves nothing here to
/// do: its next stop is clean, or it is the one line the hook asked for (`TurnOrigin.hookAskedForTheStep`).
@MainActor
final class GuideGate {
    /// Says who is talking, to the agent and to whoever reads the conversation later.
    static let followUpPrefix = "Flight Deck guide: "
    /// Agents whose permission dialogs the policy answers (no dialog-free launch mode). Claude and
    /// codex run under their own reviewers, so a dialog of theirs is one the reviewer chose to put
    /// to the person, and approving it here would overrule that.
    static let policyAnswered: Set<AgentID> = [.grok, .gemini, .opencode]
    /// How often an answer the screen refuses is tried before the dialog is the person's.
    private static let answerAttempts = 3

    /// Endings whose reason tells the agent to say the step in one line if only the person can do it.
    static let stepRules: Set<TurnVerdict.Rule> = [.clickInstruction, .handback]

    /// How often the policy refuses before an agent that keeps trying is the person's to deal with.
    private static let maxDenials = 3

    private enum FollowUp { case afterReply, afterDialog }

    /// What the gate has done since the person last spoke.
    ///
    /// **By their message, and not by turn.** An agent starts turns of its own: claude wakes on a task
    /// notification, a background task or a scheduled wake, and the follow-up itself is answered in
    /// one. Counted by turn, each of those would bring another redirect, and an agent that cannot
    /// help asking would be answered for ever.
    private struct Tally {
        var person: String?
        /// A dialog dismissed or a message sent. There is one of these for each message of theirs.
        var redirected = false
        var denials = 0
    }

    private enum Outcome { case answered, leftToPerson, refused }

    private let seams: GuideGateSeams
    private let briefState: (URL) -> BriefState
    private let pause: () async -> Void

    private var tallies: [UUID: Tally] = [:]
    /// The last follow-up sent to each tab, for taking it back while it is still queued.
    private var followUps: [UUID: FollowUp] = [:]
    /// Turns the person stopped, where the agent said so before it said the turn was over.
    private var interruptedTurns: Set<UUID> = []
    /// Dialogs already dealt with, by call id. A commit names every tab, changed or not, so the same
    /// open dialog is seen many times.
    private var handledCalls: [UUID: Set<String>] = [:]
    private var judging: [UUID: Task<Void, Never>] = [:]
    /// The dialogs the gate has in hand. The call is nil while a new one has not been named yet.
    private var answering: [UUID: (call: String?, task: Task<Void, Never>)] = [:]
    /// The gate's own message is on its way through `submitPrompt`, which reports every message.
    private var submitting = false

    /// `pause` is the wait between seeing something and acting on it. Three things land just after
    /// the status change they belong to: OpenCode's last reply in its mirror, codex's report that the
    /// person pressed Esc, and grok's and agy's permission card on a screen whose call is already
    /// recorded.
    init(seams: GuideGateSeams,
         briefState: @escaping (URL) -> BriefState = { Brief.state(in: GuideProject(root: $0)) },
         pause: @escaping () async -> Void = { try? await Task.sleep(nanoseconds: 1_500_000_000) }) {
        self.seams = seams
        self.briefState = briefState
        self.pause = pause
    }

    // MARK: What the store reports

    /// One commit's transitions. Runs for every tab on every commit, so nothing here reads the disk:
    /// that waits for a turn end or an open dialog of a guided tab.
    func observe(_ transitions: [StatusTransition]) {
        for transition in transitions {
            let id = transition.id, old = transition.old?.activity, new = transition.new?.activity
            // Switched off with a message still queued.
            if followUps[id] != nil, !seams.isGuidedTab(id), !seams.isGuidedWorker(id) { dropQueuedFollowUp(id) }
            if new != .waiting { answering.removeValue(forKey: id)?.task.cancel() }
            switch new {
            case nil:
                // The agent is gone, and a message kept for it would reach whatever runs here next.
                if old != nil { forgetTurn(id) }
            case .idle:
                if AccountGuardPolicy.turnEnded(old: transition.old, new: transition.new) { turnEnded(id) }
            case .busy, .waiting:
                // Out of `waiting` is the same turn going on, not somebody's new message.
                if old != .busy, old != .waiting { turnStarted(id) }
                if new == .waiting { dialogOpened(id, justNow: old != .waiting) }
            }
        }
    }

    /// The person stopped the agent. Reported after the turn's end by codex and grok, and before it
    /// by OpenCode.
    func turnAborted(_ id: UUID) {
        guard seams.isIdle(id) else {
            interruptedTurns.insert(id)
            return
        }
        judging.removeValue(forKey: id)?.cancel()
        // Not one sent after a dialog: grok reports the gate's own deny as a cancelled turn, and the
        // agent still has to hear why it was refused.
        if followUps[id] == .afterReply { dropQueuedFollowUp(id) }
    }

    /// A message for this tab was accepted from somewhere else: the phone, the CLI, another agent.
    func promptAccepted(for id: UUID) {
        guard !submitting else { return }
        judging.removeValue(forKey: id)?.cancel()
        dropQueuedFollowUp(id)
    }

    /// A reopened tab takes the closed one's id and its queue, so nothing may be left under either.
    func tabClosed(_ id: UUID) {
        answering.removeValue(forKey: id)?.task.cancel()
        forgetTurn(id)
        handledCalls[id] = nil
        tallies[id] = nil
    }

    /// Whether the gate has this tab's dialog in hand, so telling the person about it can wait. It
    /// ends with `dialogReleased`, or with the tab leaving the dialog.
    func isHandlingDialog(_ id: UUID) -> Bool { answering[id] != nil }

    /// Waits for the work `observe` started. For tests.
    func settle() async {
        for task in Array(judging.values) + answering.values.map(\.task) { await task.value }
    }

    // MARK: Turns

    private func turnStarted(_ id: UUID) {
        interruptedTurns.remove(id)
        judging.removeValue(forKey: id)?.cancel()
        // Still queued, so this turn is not the follow-up's. Typed after the person's own message it
        // would answer a turn that is over.
        dropQueuedFollowUp(id)
    }

    private func turnEnded(_ id: UUID) {
        let interrupted = interruptedTurns.remove(id) != nil
        guard !interrupted, seams.isGuidedTab(id) else { return }
        judging[id]?.cancel()
        judging[id] = Task { [weak self, pause] in
            await pause()
            guard let self, !Task.isCancelled else { return }
            await self.judgeReply(of: id)
            if !Task.isCancelled { self.judging[id] = nil }
        }
    }

    private func judgeReply(of id: UUID) async {
        guard briefIsConfirmed(id), let origin = await seams.turnOrigin(of: id), mayRedirect(id, origin),
              let reply = await seams.lastReply(of: id),
              // No Needs queue to ask yet, so no turn counts as having raised one.
              let verdict = TurnJudge.judge(finalText: reply, raisedNeedThisTurn: false),
              // That line is what the hook asked for. Redirected again, the person would be told twice.
              !(origin.hookAskedForTheStep && Self.stepRules.contains(verdict.rule)),
              // Asked again: the read was off the main actor, and the person may have typed, queued a
              // message, switched guided mode off or begun amending the brief meanwhile.
              !Task.isCancelled, seams.isIdle(id), seams.isGuidedTab(id), briefIsConfirmed(id)
        else { return }
        followUp(verdict.reason, to: id, .afterReply)
    }

    /// Whether the person's last message has not been redirected yet. Unknown counts as no: a redirect
    /// missed costs one question, and one too many never stops.
    private func mayRedirect(_ id: UUID) async -> Bool {
        await seams.turnOrigin(of: id).map { mayRedirect(id, $0) } ?? false
    }

    private func mayRedirect(_ id: UUID, _ origin: TurnOrigin) -> Bool {
        // The transcript remembers what an app that was restarted does not.
        return !origin.hasFollowUp && !tally(id, origin).redirected
    }

    /// The count since the person last spoke, begun again if they have spoken since. Their message
    /// scrolling out of sight in a long turn is not that.
    private func tally(_ id: UUID, _ origin: TurnOrigin) -> Tally {
        var tally = tallies[id] ?? Tally(person: origin.person)
        if let person = origin.person, person != tally.person { tally = Tally(person: person) }
        tallies[id] = tally
        return tally
    }

    private func forgetTurn(_ id: UUID) {
        turnStarted(id)
        followUps[id] = nil
    }

    // MARK: Dialogs

    private func dialogOpened(_ id: UUID, justNow: Bool) {
        guard let agent = seams.agent(of: id), mayAnswer(id, agent) else { return }
        guard let call = seams.openCall(of: id) else {
            // Named a moment later, when the transcript catches up with the status. Held until then, or
            // the person is told about a dialog the gate is about to take.
            guard justNow, answering[id] == nil else { return }
            answering[id] = (nil, Task { [weak self, pause] in
                await pause()
                guard let self, !Task.isCancelled else { return }
                self.release(id)
            })
            return
        }
        guard answering[id]?.call != call, handledCalls[id]?.contains(call) != true else { return }
        answering[id]?.task.cancel()
        answering[id] = (call, Task { [weak self, pause] in
            var outcome = Outcome.refused
            var verdict: PolicyDecision??
            for _ in 0..<Self.answerAttempts where outcome == .refused {
                await pause()
                // Cancelled means the tab left the dialog or moved to another one.
                guard let self, !Task.isCancelled else { return }
                outcome = await self.deal(with: call, in: id, agent: agent, verdict: &verdict)
                guard !Task.isCancelled else { return }
            }
            self?.handledCalls[id, default: []].insert(call)
            // Accepted is not landed: a key can be dropped and a server can refuse. The agent leaving
            // the dialog cancels this, and one still there after a while is the person's after all.
            if outcome == .answered {
                for _ in 0..<2 { await pause() }
            }
            guard let self, !Task.isCancelled else { return }
            self.release(id)
        })
    }

    private func release(_ id: UUID) {
        answering[id] = nil
        seams.dialogReleased(id)
    }

    private func mayAnswer(_ id: UUID, _ agent: AgentID) -> Bool {
        seams.isGuidedTab(id) || (Self.policyAnswered.contains(agent) && seams.isGuidedWorker(id))
    }

    /// `.refused` means nothing was sent, as happens while the card is still being drawn.
    ///
    /// Never called again after an accepted answer, landed or not: with several calls open, a second
    /// one could approve the card that replaced the first.
    ///
    /// `verdict` is kept between tries, because judging can read megabytes of transcript. It cannot go
    /// stale: a call raised since is the newest one, and then `openCall` is no longer this dialog.
    private func deal(with call: String, in id: UUID, agent: AgentID, verdict: inout PolicyDecision??) async -> Outcome {
        guard seams.openCall(of: id) == call, mayAnswer(id, agent), briefIsConfirmed(id) else { return .leftToPerson }
        guard let open = seams.openPrompt(of: id), open.callID == call else { return .refused }
        switch open {
        case .question:
            // The person's own message, waiting for this dialog to close, will answer it better.
            guard seams.isGuidedTab(id), !seams.hasQueuedPrompt(id), await mayRedirect(id),
                  !Task.isCancelled, seams.openCall(of: id) == call, seams.isGuidedTab(id)
            else { return .leftToPerson }
            guard seams.answer(open, .deny, in: id) else { return .refused }
            // Even if the message is refused. Dismissed with nothing said, the agent asks again.
            tallies[id, default: Tally()].redirected = true
            followUp(TurnJudge.reasons[.question] ?? "", to: id, .afterDialog)
            return .answered
        case .permission:
            guard Self.policyAnswered.contains(agent) else { return .leftToPerson }
            if verdict == nil { verdict = .some(await judge(open, in: id)) }
            guard !Task.isCancelled, seams.openCall(of: id) == call, mayAnswer(id, agent) else { return .leftToPerson }
            switch verdict ?? nil {
            case nil:
                return .leftToPerson
            case .allow?:
                return seams.answer(open, .allow, in: id) ? .answered : .refused
            case .deny(let reason)?:
                guard seams.answer(open, .deny, in: id) else { return .refused }
                tallies[id, default: Tally()].denials += 1
                followUp(reason, to: id, .afterDialog)
                return .answered
            }
        case .signIn:
            return .leftToPerson
        }
    }

    private func judge(_ open: OpenPrompt, in id: UUID) async -> PolicyDecision? {
        let calls = seams.pendingCalls(for: open, in: id), workspace = seams.workspace(of: id)
        // Off the main actor: it runs git, and may walk the project for secrets.
        let decision = await Task.detached(priority: .userInitiated) { Self.decide(calls, in: workspace) }.value
        guard case .deny? = decision else { return decision }
        if let origin = await seams.turnOrigin(of: id) { _ = tally(id, origin) }
        // The same refusal a fourth time changes nothing, and the person can.
        return tallies[id]?.denials ?? 0 < Self.maxDenials ? decision : nil
    }

    /// The answer for a dialog that may be showing any of `calls`, or nil to leave it to the person.
    /// Anything found may refuse. To approve, every call has to be of a known shape (`KnownTool`) and
    /// every part of it on `AutoApproval`'s list.
    nonisolated static func decide(_ calls: [PendingToolCall], in workspace: GuideWorkspace?) -> PolicyDecision? {
        for call in calls {
            // An unfinished `/Users/x/.ssh` is the folder too.
            for text in call.commands + call.paths + call.patterns + [call.directory].compactMap({ $0.map { $0 + "/" } }) {
                let decision = CommandPolicy.decide(tool: call.tool, summary: text)
                if decision != .allow { return decision }
            }
        }
        guard !calls.isEmpty, calls.allSatisfy(\.isKnown), let workspace, let rules = AutoApproval(
            projectRoot: workspace.root, readable: [GuidePluginLocation.materializedDirectory.path], git: git) else { return nil }
        return calls.allSatisfy { isSafe($0, in: workspace.directory, by: rules) } ? .allow : nil
    }

    /// A git that hangs leaves the dialog to the person. Without its locks, which would make the agent's own
    /// git fail.
    private nonisolated static func git(_ arguments: [String], in folder: String) -> String? {
        guard let run = try? GitProcess.run(arguments, in: folder, timeout: 5, environment: ["GIT_OPTIONAL_LOCKS": "0"]), run.status == 0 else { return nil }
        return run.output
    }

    private nonisolated static func isSafe(_ call: PendingToolCall, in directory: String, by rules: AutoApproval) -> Bool {
        guard let use = call.use else { return false }
        var here = directory
        if let start = call.directory {
            guard rules.judge(path: start, from: directory, writing: true) == .allow else { return false }
            here = start.hasPrefix("/") ? start : "\(directory)/\(start)"
        }
        guard call.commands.allSatisfy({ rules.judge(command: $0, from: here) == .allow }),
              call.paths.allSatisfy({ rules.judge(path: $0, from: here, writing: use == .write) == .allow }) else { return false }
        let folder = call.paths.first ?? "."
        switch use {
        // A pattern starts from the folder that was named.
        case .list: return call.patterns.allSatisfy { rules.judge(pattern: $0, from: folder.hasPrefix("/") ? folder : "\(here)/\(folder)") == .allow }
        case .search: return rules.judge(searching: folder, patterns: call.patterns, from: here) == .allow
        case .command, .read, .write, .web: return true
        }
    }

    // MARK: Following up

    private func briefIsConfirmed(_ id: UUID) -> Bool {
        seams.projectRoot(of: id).map { briefState($0).isConfirmed } ?? false
    }

    private func followUp(_ reason: String, to id: UUID, _ kind: FollowUp) {
        dropQueuedFollowUp(id)
        guard !seams.hasQueuedPrompt(id) else { return }   // the person's own words come first
        submitting = true
        defer { submitting = false }
        if seams.submitFollowUp(Self.followUpPrefix + reason, to: id) {
            followUps[id] = kind
            tallies[id, default: Tally()].redirected = true
        }
    }

    private func dropQueuedFollowUp(_ id: UUID) {
        guard followUps[id] != nil, seams.withdrawFollowUp(from: id) else { return }
        followUps[id] = nil
    }
}
