import FleetKit
import Foundation
import GuideKit
import IntakeKit

/// What `GuideGate` asks of the app. `StoreGuideGateSeams` is the real one.
@MainActor
protocol GuideGateSeams: AnyObject {
    /// A person's tab in a guided project: not a swarm worker's.
    func isGuidedTab(_ id: UUID) -> Bool
    /// A swarm worker's tab in a guided project. It keeps the command policy and loses the gates.
    func isGuidedWorker(_ id: UUID) -> Bool
    /// The folder holding the `.guide/` this tab works under. Reads the disk.
    func projectRoot(of id: UUID) -> URL?
    func agent(of id: UUID) -> AgentID?
    func isIdle(_ id: UUID) -> Bool
    /// Whether a message for this tab is accepted but not typed yet, the gate's own included.
    func hasQueuedPrompt(_ id: UUID) -> Bool
    /// The reply the last turn ended on; nil when it ended on anything else.
    func lastReply(of id: UUID) async -> String?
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
    func isFollowUpQueued(_ id: UUID) -> Bool
    /// Takes the queued follow-up back. False when none is queued or it is already being typed.
    func withdrawFollowUp(from id: UUID) -> Bool
}

/// Flight Deck's own gate for guided tabs, needing no hook in the agent.
///
/// Once the direction is confirmed, a question put to the person is the agent handing back a choice
/// it was given. So when a guided tab's turn ends on one, the tab gets one message telling the agent
/// to decide; a question dialog is dismissed with the same message; and where the agent has no way
/// to run without permission dialogs, `CommandPolicy` answers them.
///
/// An agent whose own guide hooks already refused the question or the ending leaves nothing here to
/// do: its next stop is clean.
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

    private enum FollowUp { case afterReply, afterDialog }

    private let seams: GuideGateSeams
    private let briefState: (URL) -> BriefState
    private let pause: () async -> Void

    /// Tabs sent a follow-up whose turn has not ended yet. That turn is let off, or an agent that
    /// cannot help asking would be answered for ever.
    private var pendingFollowUp: [UUID: FollowUp] = [:]
    /// Turns the person stopped, where the agent said so before it said the turn was over.
    private var interruptedTurns: Set<UUID> = []
    /// Dialogs already dealt with, by call id. A commit names every tab, changed or not, so the same
    /// open dialog is seen many times.
    private var handledCalls: [UUID: Set<String>] = [:]
    private var judging: [UUID: Task<Void, Never>] = [:]
    private var answering: [UUID: (call: String, task: Task<Void, Never>)] = [:]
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
                if new == .waiting { dialogOpened(id) }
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
        if pendingFollowUp[id] == .afterReply { dropQueuedFollowUp(id) }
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
    }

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
        if pendingFollowUp[id] != nil {
            // Still queued: this is the end of the turn whose dialog was dismissed, and the
            // follow-up's own turn is yet to come.
            if !seams.isFollowUpQueued(id) { pendingFollowUp[id] = nil }
            return
        }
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
        guard briefIsConfirmed(id), let reply = await seams.lastReply(of: id),
              // No Needs queue to ask yet, so no turn counts as having raised one.
              let verdict = TurnJudge.judge(finalText: reply, raisedNeedThisTurn: false),
              // Asked again: the read was off the main actor, and the person may have typed, queued a
              // message, switched guided mode off or begun amending the brief meanwhile.
              !Task.isCancelled, seams.isIdle(id), seams.isGuidedTab(id), briefIsConfirmed(id)
        else { return }
        followUp(verdict.reason, to: id, .afterReply)
    }

    private func forgetTurn(_ id: UUID) {
        turnStarted(id)
        pendingFollowUp[id] = nil
    }

    // MARK: Dialogs

    private func dialogOpened(_ id: UUID) {
        guard let call = seams.openCall(of: id), answering[id]?.call != call,
              handledCalls[id]?.contains(call) != true, let agent = seams.agent(of: id),
              seams.isGuidedTab(id) || (Self.policyAnswered.contains(agent) && seams.isGuidedWorker(id))
        else { return }
        answering[id]?.task.cancel()
        answering[id] = (call, Task { [weak self, pause] in
            for _ in 0..<Self.answerAttempts {
                await pause()
                // Cancelled means the tab left the dialog or moved to another one.
                guard let self, !Task.isCancelled else { return }
                if self.deal(with: call, in: id, agent: agent) { break }
            }
            guard let self else { return }
            self.handledCalls[id, default: []].insert(call)
            self.answering[id] = nil
        })
    }

    /// Whether the dialog is dealt with, which includes leaving it to the person. False means the
    /// answer was refused with nothing sent, as it is while the card is still being drawn.
    ///
    /// Never called again after an accepted answer, landed or not: with several calls open, a second
    /// one could approve the card that replaced the first.
    private func deal(with call: String, in id: UUID, agent: AgentID) -> Bool {
        guard seams.openCall(of: id) == call, briefIsConfirmed(id) else { return true }
        guard let open = seams.openPrompt(of: id), open.callID == call else { return false }
        switch open {
        case .question:
            guard seams.isGuidedTab(id) else { return true }
            guard seams.answer(open, .deny, in: id) else { return false }
            followUp(TurnJudge.reasons[.question] ?? "", to: id, .afterDialog)
            return true
        case .permission:
            guard Self.policyAnswered.contains(agent) else { return true }
            switch Self.decide(seams.pendingCalls(for: open, in: id)) {
            case nil: return true
            case .allow?: return seams.answer(open, .allow, in: id)
            case .deny(let reason)?:
                guard seams.answer(open, .deny, in: id) else { return false }
                followUp(reason, to: id, .afterDialog)
                return true
            }
        case .signIn:
            return true
        }
    }

    /// The policy's answer for a dialog that may be showing any of `calls`, or nil to leave it to the
    /// person: the deny list cannot judge a command it has not seen.
    static func decide(_ calls: [PendingToolCall]) -> PolicyDecision? {
        for call in calls {
            for text in [call.command].compactMap({ $0 }) + call.paths {
                let decision = CommandPolicy.decide(tool: call.tool, summary: text)
                if decision != .allow { return decision }
            }
        }
        let readable = !calls.isEmpty && calls.allSatisfy { $0.command != nil || !$0.runsCommand }
        return readable ? .allow : nil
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
        if seams.submitFollowUp(Self.followUpPrefix + reason, to: id) { pendingFollowUp[id] = kind }
    }

    private func dropQueuedFollowUp(_ id: UUID) {
        guard pendingFollowUp[id] != nil, seams.withdrawFollowUp(from: id) else { return }
        pendingFollowUp[id] = nil
    }
}
